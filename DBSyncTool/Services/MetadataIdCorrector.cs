using System.Globalization;
using System.Text.RegularExpressions;
using DBSyncTool.Helpers;
using DBSyncTool.Models;
using Microsoft.Data.SqlClient;

namespace DBSyncTool.Services
{
    /// <summary>
    /// Makes the AxDB schema follow the table IDs in its SQLDICTIONARY after the metadata tables were copied:
    /// the RECID defaults use the sequence of the new ID (SEQ_ + table ID), and the primary and unique keys
    /// (I_ + table ID + index name) carry the new ID. The sequences of the copied metadata tables are raised above
    /// the copied RECIDs, also when the table ID is the same. Works from the current state, so a second call changes nothing.
    /// </summary>
    public sealed class MetadataIdCorrector
    {
        // The values D365FO creates its own record ID sequences with
        private const long FirstRecordId = 5637144576;
        private const int SequenceCacheSize = 1000;

        private const int LockTimeoutMilliseconds = 30_000;

        private const int MaxNamesInWarning = 20;

        private const string ListDefaultsSql = @"
                SELECT t.name, c.name, dc.name, dc.definition
                FROM sys.default_constraints dc
                INNER JOIN sys.tables t ON t.object_id = dc.parent_object_id
                INNER JOIN sys.columns c ON c.object_id = dc.parent_object_id AND c.column_id = dc.parent_column_id
                WHERE t.schema_id = SCHEMA_ID(N'dbo') AND c.name = N'RECID'
                ORDER BY t.name";

        private const string ListKeysSql = @"
                SELECT t.name, k.name
                FROM sys.key_constraints k
                INNER JOIN sys.tables t ON t.object_id = k.parent_object_id
                WHERE t.schema_id = SCHEMA_ID(N'dbo') AND k.name LIKE N'I[_][0-9]%'
                ORDER BY t.name, k.name";

        // A key shares its name space with all objects of the schema and with the indexes of its table
        private const string ListUsedNamesSql = @"
                SELECT N'' AS TableName, name FROM sys.objects WHERE schema_id = SCHEMA_ID(N'dbo')
                UNION ALL
                SELECT t.name, i.name FROM sys.indexes i INNER JOIN sys.tables t ON t.object_id = i.object_id
                WHERE t.schema_id = SCHEMA_ID(N'dbo') AND i.name IS NOT NULL";

        private static readonly Regex SequenceDefault = new(
            @"^\(*\s*NEXT VALUE FOR\s+(?:\[?dbo\]?\.)?\[?SEQ_(\d+)\]?\s*\)*$",
            RegexOptions.IgnoreCase | RegexOptions.CultureInvariant);

        private static readonly Regex KeyName = new(@"^I_(\d+)(.*)$", RegexOptions.IgnoreCase | RegexOptions.CultureInvariant);

        private readonly string _axDbConnectionString;
        private readonly Action<string> _logger;

        private sealed record SequenceDefaultInfo(string TableName, string ColumnName, string ConstraintName, string TableIdText);

        private sealed record KeyRename(string TableName, string OldName, string NewName);

        public MetadataIdCorrector(ConnectionSettings axDbConnection, Action<string> logger)
        {
            _axDbConnectionString = axDbConnection.BuildConnectionString(isAzure: false);
            _logger = logger;
        }

        /// <summary>
        /// Returns what could not be corrected, with the reason; the rest is corrected anyway.
        /// Throws only when the current state cannot be read.
        /// </summary>
        public async Task<IReadOnlyList<string>> CorrectAsync(CancellationToken cancellationToken)
        {
            using var connection = new SqlConnection(_axDbConnectionString);
            await connection.OpenAsync(cancellationToken);
            await ExecuteAsync($"SET LOCK_TIMEOUT {LockTimeoutMilliseconds}", connection, null, cancellationToken);

            var tableIdByName = await ReadTableIdsAsync(connection, null, cancellationToken);
            var errors = new List<string>();
            await CorrectDefaultsAsync(tableIdByName, errors, connection, cancellationToken);
            await CorrectKeyNamesAsync(tableIdByName, errors, connection, cancellationToken);
            return errors;
        }

        internal static async Task<IReadOnlyDictionary<string, int>> ReadTableIdsAsync(SqlConnection connection, SqlTransaction? transaction, CancellationToken cancellationToken)
        {
            var rows = await ReadRowsAsync("SELECT SQLNAME, CAST(TABLEID AS nvarchar(20)) FROM [dbo].[SQLDICTIONARY] WHERE FIELDID = 0", connection, transaction, cancellationToken);
            var tableIdByName = new Dictionary<string, int>(StringComparer.OrdinalIgnoreCase);
            foreach (string[] row in rows)
                tableIdByName.TryAdd(row[0], int.Parse(row[1], CultureInfo.InvariantCulture));
            return tableIdByName;
        }

        private async Task CorrectDefaultsAsync(IReadOnlyDictionary<string, int> tableIdByName, List<string> errors, SqlConnection connection, CancellationToken cancellationToken)
        {
            int changed = 0;
            var unknownTables = new List<string>();
            foreach (string[] row in await ReadRowsAsync(ListDefaultsSql, connection, null, cancellationToken))
            {
                var match = SequenceDefault.Match(row[3]);
                if (!match.Success)
                    continue;

                var sequenceDefault = new SequenceDefaultInfo(row[0], row[1], row[2], match.Groups[1].Value);
                if (!tableIdByName.TryGetValue(sequenceDefault.TableName, out int tableId))
                {
                    unknownTables.Add(sequenceDefault.TableName);
                    continue;
                }
                bool defaultUsesOwnSequence = sequenceDefault.TableIdText == tableId.ToString(CultureInfo.InvariantCulture);
                // The copy of every other table raises its sequence itself
                if (defaultUsesOwnSequence && !MetadataTables.Contains(sequenceDefault.TableName))
                    continue;

                try
                {
                    if (defaultUsesOwnSequence)
                    {
                        await RaiseSequenceAsync(sequenceDefault, $"SEQ_{tableId}", connection, cancellationToken);
                    }
                    else
                    {
                        await CorrectDefaultAsync(sequenceDefault, tableId, connection, cancellationToken);
                        changed++;
                    }
                }
                catch (Exception ex) when (!cancellationToken.IsCancellationRequested)
                {
                    string subject = $"RECID {(defaultUsesOwnSequence ? "sequence" : "default")} of {sequenceDefault.TableName}";
                    _logger($"[AxDB] ERROR: {subject}: {ex.Message}");
                    errors.Add($"{subject}: {ex.Message}");
                }
            }

            _logger($"[Metadata] RECID defaults set to the sequence of the new table ID: {changed}");
            if (unknownTables.Count > 0)
            {
                string more = unknownTables.Count > MaxNamesInWarning ? ", ..." : "";
                _logger($"[Metadata] WARNING: {unknownTables.Count} AxDB table(s) are not in the copied SQLDICTIONARY and were not changed: " +
                        string.Join(", ", unknownTables.Take(MaxNamesInWarning)) + more);
            }
        }

        private async Task RaiseSequenceAsync(SequenceDefaultInfo sequenceDefault, string sequence, SqlConnection connection, CancellationToken cancellationToken)
        {
            using var transaction = (SqlTransaction)await connection.BeginTransactionAsync(cancellationToken);
            object? currentValue = await ReadSequenceValueAsync(sequence, connection, transaction, cancellationToken);
            long? raisedTo = await RaiseAboveMaxRecIdAsync(sequenceDefault, sequence, currentValue, connection, transaction, cancellationToken);
            await transaction.CommitAsync(cancellationToken);
            if (raisedTo != null)
                _logger($"[AxDB] {sequenceDefault.TableName}: {sequence} raised to {raisedTo}");
        }

        /// <summary>Never lowers the sequence. Returns the new value, null when it was high enough.</summary>
        private static async Task<long?> RaiseAboveMaxRecIdAsync(SequenceDefaultInfo sequenceDefault, string sequence, object? currentValue,
            SqlConnection connection, SqlTransaction transaction, CancellationToken cancellationToken)
        {
            object? maxRecId = await ReadScalarAsync(
                $"SELECT MAX({StreamIndexSql.Quote(sequenceDefault.ColumnName)}) FROM [dbo].{StreamIndexSql.Quote(sequenceDefault.TableName)}",
                connection, transaction, cancellationToken);
            if (maxRecId is not long max || Convert.ToInt64(currentValue, CultureInfo.InvariantCulture) > max)
                return null;

            long newValue = max + AxDbDataService.SEQUENCE_GAP;
            await ExecuteAsync($"ALTER SEQUENCE [dbo].[{sequence}] RESTART WITH {newValue}", connection, transaction, cancellationToken);
            return newValue;
        }

        /// <summary>
        /// The new sequence may have belonged to another table, or be missing: it is brought above the highest
        /// RECID before the default uses it. Never lowered.
        /// </summary>
        private async Task CorrectDefaultAsync(SequenceDefaultInfo sequenceDefault, int tableId, SqlConnection connection, CancellationToken cancellationToken)
        {
            string table = $"[dbo].{StreamIndexSql.Quote(sequenceDefault.TableName)}";
            string column = StreamIndexSql.Quote(sequenceDefault.ColumnName);
            string constraint = StreamIndexSql.Quote(sequenceDefault.ConstraintName);
            string sequence = $"SEQ_{tableId}";

            using var transaction = (SqlTransaction)await connection.BeginTransactionAsync(cancellationToken);

            object? currentValue = await ReadSequenceValueAsync(sequence, connection, transaction, cancellationToken);
            bool created = currentValue == null;
            if (created)
            {
                await ExecuteAsync($"CREATE SEQUENCE [dbo].[{sequence}] AS bigint START WITH {FirstRecordId} INCREMENT BY 1 MINVALUE {FirstRecordId} CACHE {SequenceCacheSize}",
                    connection, transaction, cancellationToken);
                currentValue = FirstRecordId;
            }

            long? raisedTo = await RaiseAboveMaxRecIdAsync(sequenceDefault, sequence, currentValue, connection, transaction, cancellationToken);

            // Sequence without schema, as D365FO writes it: the definition is stored as text
            await ExecuteAsync($"ALTER TABLE {table} DROP CONSTRAINT {constraint}", connection, transaction, cancellationToken);
            await ExecuteAsync($"ALTER TABLE {table} ADD CONSTRAINT {constraint} DEFAULT (NEXT VALUE FOR [{sequence}]) FOR {column}", connection, transaction, cancellationToken);
            await transaction.CommitAsync(cancellationToken);
            _logger($"[AxDB] {sequenceDefault.TableName}: RECID default SEQ_{sequenceDefault.TableIdText} -> {sequence}{(created ? " (created)" : "")}{(raisedTo == null ? "" : $", raised to {raisedTo}")}");
        }

        /// <summary>
        /// All or nothing, through temporary names: the new name of one key is often the old name of another.
        /// </summary>
        private async Task CorrectKeyNamesAsync(IReadOnlyDictionary<string, int> tableIdByName, List<string> errors, SqlConnection connection, CancellationToken cancellationToken)
        {
            var renames = new List<KeyRename>();
            foreach (string[] row in await ReadRowsAsync(ListKeysSql, connection, null, cancellationToken))
            {
                if (!tableIdByName.TryGetValue(row[0], out int tableId))
                    continue;
                var match = KeyName.Match(row[1]);
                // D365FO pads table IDs to three digits
                string newName = $"I_{tableId.ToString("D3", CultureInfo.InvariantCulture)}{match.Groups[2].Value}";
                if (!newName.Equals(row[1], StringComparison.OrdinalIgnoreCase))
                    renames.Add(new KeyRename(row[0], row[1], newName));
            }

            if (renames.Count > 0)
            {
                try
                {
                    var conflicts = await FindNameConflictsAsync(renames, connection, cancellationToken);
                    if (conflicts.Count > 0)
                        throw new InvalidOperationException($"the new name is already used by another object: {string.Join(", ", conflicts)}");
                    await RenameKeysAsync(renames, connection, cancellationToken);
                }
                catch (Exception ex) when (!cancellationToken.IsCancellationRequested)
                {
                    _logger($"[AxDB] ERROR: Key names with an old table ID, none was changed: {ex.Message}");
                    errors.Add($"{renames.Count} key name(s) with an old table ID: {ex.Message}");
                    return;
                }
            }
            _logger($"[Metadata] Key names changed to the new table ID: {renames.Count}");
        }

        private static async Task<IReadOnlyList<string>> FindNameConflictsAsync(IReadOnlyList<KeyRename> renames, SqlConnection connection, CancellationToken cancellationToken)
        {
            // Key = table + name; the empty table stands for the whole schema
            var usedNames = new HashSet<(string, string)>();
            foreach (string[] row in await ReadRowsAsync(ListUsedNamesSql, connection, null, cancellationToken))
                usedNames.Add((row[0].ToUpperInvariant(), row[1].ToUpperInvariant()));
            foreach (var rename in renames)
            {
                usedNames.Remove(("", rename.OldName.ToUpperInvariant()));
                usedNames.Remove((rename.TableName.ToUpperInvariant(), rename.OldName.ToUpperInvariant()));
            }

            return renames
                .Where(r => !usedNames.Add(("", r.NewName.ToUpperInvariant())) ||
                            usedNames.Contains((r.TableName.ToUpperInvariant(), r.NewName.ToUpperInvariant())))
                .Select(r => $"{r.OldName} -> {r.NewName}")
                .ToList();
        }

        private async Task RenameKeysAsync(IReadOnlyList<KeyRename> renames, SqlConnection connection, CancellationToken cancellationToken)
        {
            using var transaction = (SqlTransaction)await connection.BeginTransactionAsync(cancellationToken);
            for (int i = 0; i < renames.Count; i++)
                await RenameObjectAsync(renames[i].OldName, TemporaryName(i), connection, transaction, cancellationToken);
            for (int i = 0; i < renames.Count; i++)
                await RenameObjectAsync(TemporaryName(i), renames[i].NewName, connection, transaction, cancellationToken);
            await transaction.CommitAsync(cancellationToken);
            foreach (var rename in renames)
                _logger($"[AxDB] {rename.TableName}: key {rename.OldName} -> {rename.NewName}");

            static string TemporaryName(int i) => $"DBSyncTool_Rename_{i}";
        }

        private static async Task RenameObjectAsync(string oldName, string newName, SqlConnection connection, SqlTransaction transaction, CancellationToken cancellationToken)
        {
            using var command = new SqlCommand("sys.sp_rename", connection, transaction)
            {
                CommandType = System.Data.CommandType.StoredProcedure,
                CommandTimeout = 0
            };
            command.Parameters.AddWithValue("@objname", $"[dbo].{StreamIndexSql.Quote(oldName)}");
            command.Parameters.AddWithValue("@newname", newName);
            command.Parameters.AddWithValue("@objtype", "OBJECT");
            await command.ExecuteNonQueryAsync(cancellationToken);
        }

        /// <summary>Null when the sequence does not exist.</summary>
        private static async Task<object?> ReadSequenceValueAsync(string sequence, SqlConnection connection, SqlTransaction transaction, CancellationToken cancellationToken) =>
            await ReadScalarAsync($"SELECT CAST(current_value AS bigint) FROM sys.sequences WHERE schema_id = SCHEMA_ID(N'dbo') AND name = N'{sequence}'", connection, transaction, cancellationToken);

        private static async Task<object?> ReadScalarAsync(string sql, SqlConnection connection, SqlTransaction transaction, CancellationToken cancellationToken)
        {
            using var command = new SqlCommand(sql, connection, transaction) { CommandTimeout = 0 };
            return await command.ExecuteScalarAsync(cancellationToken);
        }

        /// <summary>Every column as text. Read completely, because the caller writes on the same connection.</summary>
        private static async Task<List<string[]>> ReadRowsAsync(string sql, SqlConnection connection, SqlTransaction? transaction, CancellationToken cancellationToken)
        {
            using var command = new SqlCommand(sql, connection, transaction) { CommandTimeout = 0 };
            using var reader = await command.ExecuteReaderAsync(cancellationToken);
            var rows = new List<string[]>();
            while (await reader.ReadAsync(cancellationToken))
            {
                var row = new string[reader.FieldCount];
                for (int i = 0; i < row.Length; i++)
                    row[i] = reader.GetString(i);
                rows.Add(row);
            }
            return rows;
        }

        private static async Task ExecuteAsync(string sql, SqlConnection connection, SqlTransaction? transaction, CancellationToken cancellationToken)
        {
            // No command timeout: LOCK_TIMEOUT and the time limit of the caller end a wait
            using var command = new SqlCommand(sql, connection, transaction) { CommandTimeout = 0 };
            await command.ExecuteNonQueryAsync(cancellationToken);
        }
    }
}
