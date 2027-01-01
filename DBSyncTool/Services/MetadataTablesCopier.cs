using System.Diagnostics;
using System.Text.RegularExpressions;
using DBSyncTool.Helpers;
using DBSyncTool.Models;
using Microsoft.Data.SqlClient;

namespace DBSyncTool.Services
{
    /// <summary>
    /// Replaces the metadata tables (<see cref="MetadataTables"/>) in AxDB with the Tier2 rows, after a backup
    /// inside AxDB. Backup, TRUNCATE and load of all tables are one transaction: after an error, a stop or a
    /// killed process AxDB still has all of its own IDs, never IDs from two environments.
    /// </summary>
    public sealed class MetadataTablesCopier
    {
        /// <summary>Not dbo, so that neither this tool nor D365FO takes a backup for one of its tables.</summary>
        public const string BackupSchema = "DBSyncTool_Backup";

        private const string BackupStampFormat = "yyyyMMdd_HHmmss";

        // D365FO reads these tables all the time; waiting without a limit would look like a hang
        private const int LockTimeoutMilliseconds = 60_000;

        private static readonly Regex BackupStamp = new(@"_(\d{8}_\d{6})$", RegexOptions.CultureInvariant);

        private readonly Tier2DataService _tier2DataService;
        private readonly AxDbDataService _axDbDataService;
        private readonly string _axDbConnectionString;
        private readonly Action<string> _logger;

        public MetadataTablesCopier(Tier2DataService tier2DataService, AxDbDataService axDbDataService, ConnectionSettings axDbConnection, Action<string> logger)
        {
            _tier2DataService = tier2DataService;
            _axDbDataService = axDbDataService;
            _axDbConnectionString = axDbConnection.BuildConnectionString(isAzure: false);
            _logger = logger;
        }

        /// <summary>
        /// Returns the table IDs AxDB has now, by table name. Throws on any error; AxDB is unchanged then.
        /// </summary>
        public async Task<IReadOnlyDictionary<string, int>> CopyAsync(IReadOnlyList<TableInfo> metadataTables, CancellationToken cancellationToken)
        {
            using var connection = new SqlConnection(_axDbConnectionString);
            await connection.OpenAsync(cancellationToken);
            await ExecuteAsync($"SET LOCK_TIMEOUT {LockTimeoutMilliseconds}", connection, null, cancellationToken);

            using var transaction = (SqlTransaction)await connection.BeginTransactionAsync(cancellationToken);
            try
            {
                string backupStamp = await BackUpAsync(metadataTables, connection, transaction, cancellationToken);
                foreach (var table in metadataTables)
                    await ReplaceRowsAsync(table, connection, transaction, cancellationToken);

                var axDbOnlyTableRegistrar = new AxDbOnlyTableRegistrar(connection, transaction, metadataTables.Select(t => t.TableName),
                    tableName => BackupName(tableName, backupStamp), _logger);
                await axDbOnlyTableRegistrar.RegisterAsync(cancellationToken);

                var tableIdByName = await MetadataIdCorrector.ReadTableIdsAsync(connection, transaction, cancellationToken);
                await transaction.CommitAsync(cancellationToken);
                return tableIdByName;
            }
            catch (Exception ex) when (ex is not OperationCanceledException && cancellationToken.IsCancellationRequested)
            {
                // A cancelled command surfaces as SqlException or InvalidOperationException
                throw new OperationCanceledException(cancellationToken);
            }
        }

        /// <summary>
        /// Keeps two backups: the oldest one holds the IDs this AxDB had before the first copy, the new one the
        /// IDs before this copy. The ones between are dropped, otherwise every run would add one. Returns the stamp of the new one.
        /// </summary>
        private async Task<string> BackUpAsync(IReadOnlyList<TableInfo> metadataTables, SqlConnection connection, SqlTransaction transaction, CancellationToken cancellationToken)
        {
            await ExecuteAsync($"IF SCHEMA_ID(N'{BackupSchema}') IS NULL EXEC (N'CREATE SCHEMA [{BackupSchema}]')", connection, transaction, cancellationToken);

            var earlierBackups = await ReadBackupsAsync(connection, transaction, cancellationToken);
            string? oldestStamp = earlierBackups.Min(b => b.Stamp);
            foreach (var backup in earlierBackups.Where(b => b.Stamp != oldestStamp))
                await ExecuteAsync($"DROP TABLE [{BackupSchema}].{StreamIndexSql.Quote(backup.TableName)}", connection, transaction, cancellationToken);

            string stamp = DateTime.Now.ToString(BackupStampFormat, System.Globalization.CultureInfo.InvariantCulture);
            foreach (var table in metadataTables)
            {
                await ExecuteAsync($"SELECT * INTO {BackupName(table.TableName, stamp)} FROM [dbo].{StreamIndexSql.Quote(table.TableName)}", connection, transaction, cancellationToken);
            }
            _logger($"[Metadata] Backup of {metadataTables.Count} table(s) in AxDB: [{BackupSchema}].[<table>_{stamp}]" +
                    (oldestStamp == null ? "" : $", first backup: {oldestStamp}"));
            return stamp;
        }

        private static string BackupName(string tableName, string stamp) => $"[{BackupSchema}].{StreamIndexSql.Quote($"{tableName}_{stamp}")}";

        private static async Task<List<(string TableName, string Stamp)>> ReadBackupsAsync(SqlConnection connection, SqlTransaction transaction, CancellationToken cancellationToken)
        {
            using var command = new SqlCommand($"SELECT name FROM sys.tables WHERE schema_id = SCHEMA_ID(N'{BackupSchema}')", connection, transaction);
            using var reader = await command.ExecuteReaderAsync(cancellationToken);
            var backups = new List<(string, string)>();
            while (await reader.ReadAsync(cancellationToken))
            {
                string tableName = reader.GetString(0);
                var match = BackupStamp.Match(tableName);
                if (match.Success)
                    backups.Add((tableName, match.Groups[1].Value));
            }
            return backups;
        }

        private async Task ReplaceRowsAsync(TableInfo table, SqlConnection connection, SqlTransaction transaction, CancellationToken cancellationToken)
        {
            try
            {
                var truncateStopwatch = Stopwatch.StartNew();
                await _axDbDataService.TruncateWithFallbackAsync(table.TableName, connection, transaction, cancellationToken);
                table.DeleteTimeSeconds = (decimal)truncateStopwatch.Elapsed.TotalSeconds;

                var loadStopwatch = Stopwatch.StartNew();
                using var source = await _tier2DataService.OpenStreamReaderAsync(table.TableName, table.FetchSql, cancellationToken);
                using var rows = new StreamingDataReader(source.Reader, cancellationToken);
                using var bulkCopy = new SqlBulkCopy(connection, SqlBulkCopyOptions.TableLock, transaction)
                {
                    DestinationTableName = $"[dbo].{StreamIndexSql.Quote(table.TableName)}",
                    BatchSize = 0,
                    BulkCopyTimeout = 0,
                    EnableStreaming = true
                };
                foreach (string column in table.CopyableFields)
                    bulkCopy.ColumnMappings.Add(column, column);
                await bulkCopy.WriteToServerAsync(rows, cancellationToken);
                source.Completed = true;
                table.InsertTimeSeconds = (decimal)loadStopwatch.Elapsed.TotalSeconds;

                // Without the dictionary D365FO and this tool know no table at all
                if (rows.RowCount == 0 && table.TableName.Equals(MetadataTables.Dictionary, StringComparison.OrdinalIgnoreCase))
                    throw new InvalidOperationException("no rows in Tier2");

                table.RecordsFetched = (int)rows.RowCount;
                table.RecordsToCopy = rows.RowCount;
                _logger($"[Metadata] {table.TableName}: {rows.RowCount:N0} rows in {table.InsertTimeSeconds:F2}s");
            }
            catch (Exception ex) when (!cancellationToken.IsCancellationRequested)
            {
                throw new InvalidOperationException($"{table.TableName}: {ex.Message}", ex);
            }
        }

        private static async Task ExecuteAsync(string sql, SqlConnection connection, SqlTransaction? transaction, CancellationToken cancellationToken)
        {
            // No command timeout: LOCK_TIMEOUT limits the waiting, the work itself may take its time
            using var command = new SqlCommand(sql, connection, transaction) { CommandTimeout = 0 };
            await command.ExecuteNonQueryAsync(cancellationToken);
        }
    }
}
