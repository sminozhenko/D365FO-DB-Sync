using System.Text.RegularExpressions;
using DBSyncTool.Helpers;
using DBSyncTool.Models;
using Microsoft.Data.SqlClient;

namespace DBSyncTool.Services
{
    /// <summary>
    /// Raises the AxDB sequences that several tables share (SEQ_TRANSID, SEQ_DBLOG, ...) above their Tier2
    /// value. The copied rows hold numbers Tier2 has handed out, so a lower AxDB sequence hands them out again.
    /// The record ID sequences (SEQ_ + table ID) are not touched here: each table raises its own after its load.
    /// </summary>
    public sealed class SharedSequenceRaiser
    {
        // Catalog queries and ALTER SEQUENCE; the limit is for waiting on a lock of another session.
        private const int CommandTimeoutSeconds = 30;

        private const int Tier2RetryDelaySeconds = 5;

        // The values are sql_variant: a sequence that does not fit bigint is left out
        private const string ListSequencesSql = @"
                SELECT s.SchemaName, s.SequenceName, s.CurrentValue, s.MaximumValue
                FROM (SELECT SCHEMA_NAME(schema_id) AS SchemaName, name AS SequenceName,
                             TRY_CAST(current_value AS bigint) AS CurrentValue,
                             TRY_CAST(maximum_value AS bigint) AS MaximumValue,
                             TRY_CAST(increment AS bigint) AS IncrementValue
                      FROM sys.sequences) s
                WHERE s.CurrentValue IS NOT NULL AND s.MaximumValue IS NOT NULL AND s.IncrementValue > 0
                ORDER BY s.SchemaName, s.SequenceName";

        private static readonly Regex RecordIdSequenceName = new(@"^SEQ_[0-9]+$", RegexOptions.IgnoreCase | RegexOptions.CultureInvariant);

        private readonly string _tier2ConnectionString;
        private readonly string _axDbConnectionString;
        private readonly Action<string> _logger;

        private sealed record SharedSequence(string SchemaName, string SequenceName, long CurrentValue, long MaximumValue)
        {
            public string Key => $"{SchemaName}.{SequenceName}";
        }

        public SharedSequenceRaiser(ConnectionSettings tier2Connection, ConnectionSettings axDbConnection, Action<string> logger)
        {
            _tier2ConnectionString = tier2Connection.BuildConnectionString(isAzure: true);
            _axDbConnectionString = axDbConnection.BuildConnectionString(isAzure: false);
            _logger = logger;
        }

        /// <summary>
        /// Call it after the last table: only then is the Tier2 value above every number in the copied rows.
        /// Never lowers a sequence. Returns the sequences that could not be raised, with the reason.
        /// Throws only when the sequences of one of the databases cannot be read.
        /// </summary>
        public async Task<IReadOnlyList<string>> RaiseAsync(CancellationToken cancellationToken)
        {
            using var axDbConnection = new SqlConnection(_axDbConnectionString);
            await axDbConnection.OpenAsync(cancellationToken);
            var axDbSequences = await ReadSharedSequencesAsync(axDbConnection, cancellationToken);
            if (axDbSequences.Count == 0)
                return [];

            var tier2Sequences = (await ReadTier2SequencesAsync(cancellationToken))
                .ToDictionary(s => s.Key, StringComparer.OrdinalIgnoreCase);

            // sys.sequences lists only what the login may see, db_datareader alone sees nothing
            if (tier2Sequences.Count == 0)
            {
                _logger("[Tier2] WARNING: The login sees no shared sequences (it needs VIEW DEFINITION): " +
                        $"{string.Join(", ", axDbSequences.Select(s => s.SequenceName))} were not compared and can be too low");
                return [];
            }

            int compared = 0;
            int raised = 0;
            var errors = new List<string>();
            foreach (var axDbSequence in axDbSequences)
            {
                if (!tier2Sequences.TryGetValue(axDbSequence.Key, out var tier2Sequence))
                    continue;

                compared++;
                if (axDbSequence.CurrentValue > tier2Sequence.CurrentValue)
                    continue;

                if (tier2Sequence.CurrentValue >= axDbSequence.MaximumValue)
                {
                    _logger($"[AxDB] WARNING: {axDbSequence.SequenceName} is too low ({axDbSequence.CurrentValue}, Tier2 {tier2Sequence.CurrentValue}) " +
                            $"but was not raised: its maximum is {axDbSequence.MaximumValue}");
                    continue;
                }

                // RESTART WITH sets the next number, and Tier2 has already used its current one
                long newValue = tier2Sequence.CurrentValue + 1;
                try
                {
                    await RestartSequenceAsync(axDbSequence, newValue, axDbConnection, cancellationToken);
                    raised++;
                    _logger($"[AxDB] {axDbSequence.SequenceName}: raised from {axDbSequence.CurrentValue} to {newValue} (Tier2 {tier2Sequence.CurrentValue})");
                }
                catch (Exception ex)
                {
                    _logger($"[AxDB] ERROR: {axDbSequence.SequenceName}: {ex.Message}");
                    errors.Add($"{axDbSequence.SequenceName}: {ex.Message}");
                }
            }

            _logger($"[AxDB] Shared sequences: {compared} compared with Tier2, {raised} raised");
            return errors;
        }

        /// <summary>One retry, so that a single lost connection does not leave the sequences too low.</summary>
        private async Task<List<SharedSequence>> ReadTier2SequencesAsync(CancellationToken cancellationToken)
        {
            for (int attempt = 1; ; attempt++)
            {
                try
                {
                    using var tier2Connection = new SqlConnection(_tier2ConnectionString);
                    await tier2Connection.OpenAsync(cancellationToken);
                    return await ReadSharedSequencesAsync(tier2Connection, cancellationToken);
                }
                catch (SqlException ex) when (attempt == 1 && !cancellationToken.IsCancellationRequested)
                {
                    _logger($"[Tier2] Reading the shared sequences failed ({ex.Message}) - retrying once in {Tier2RetryDelaySeconds}s");
                    await Task.Delay(TimeSpan.FromSeconds(Tier2RetryDelaySeconds), cancellationToken);
                }
            }
        }

        private static async Task<List<SharedSequence>> ReadSharedSequencesAsync(SqlConnection connection, CancellationToken cancellationToken)
        {
            using var command = new SqlCommand(ListSequencesSql, connection) { CommandTimeout = CommandTimeoutSeconds };
            using var reader = await command.ExecuteReaderAsync(cancellationToken);
            var sharedSequences = new List<SharedSequence>();
            while (await reader.ReadAsync(cancellationToken))
            {
                var sequence = new SharedSequence(reader.GetString(0), reader.GetString(1), reader.GetInt64(2), reader.GetInt64(3));
                if (!RecordIdSequenceName.IsMatch(sequence.SequenceName))
                    sharedSequences.Add(sequence);
            }
            return sharedSequences;
        }

        private async Task RestartSequenceAsync(SharedSequence sequence, long newValue, SqlConnection connection, CancellationToken cancellationToken)
        {
            string sql = $"ALTER SEQUENCE {StreamIndexSql.Quote(sequence.SchemaName)}.{StreamIndexSql.Quote(sequence.SequenceName)} RESTART WITH {newValue}";
            _logger($"[AxDB SQL] {sql}");
            using var command = new SqlCommand(sql, connection) { CommandTimeout = CommandTimeoutSeconds };
            await command.ExecuteNonQueryAsync(cancellationToken);
        }
    }
}
