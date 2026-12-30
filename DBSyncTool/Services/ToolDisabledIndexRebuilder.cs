using DBSyncTool.Models;
using Microsoft.Data.SqlClient;

namespace DBSyncTool.Services
{
    /// <summary>
    /// Rebuilds the indexes this tool left disabled, and nothing else. Used by the Rebuild Indexes button
    /// and the rebuild-indexes command after the program was killed mid-load.
    /// </summary>
    public sealed class ToolDisabledIndexRebuilder
    {
        private readonly string _connectionString;
        private readonly int _timeoutSeconds;
        private readonly Action<string> _logger;
        private readonly ToolDisabledIndexFinder _toolDisabledIndexFinder;
        private readonly SingleIndexRebuilder _singleIndexRebuilder;

        public ToolDisabledIndexRebuilder(ConnectionSettings axDbConnection, Action<string> logger)
        {
            _connectionString = axDbConnection.BuildConnectionString(isAzure: false);
            _timeoutSeconds = axDbConnection.CommandTimeout;
            _logger = logger;
            _toolDisabledIndexFinder = new ToolDisabledIndexFinder(axDbConnection);
            _singleIndexRebuilder = new SingleIndexRebuilder(logger);
        }

        /// <summary>
        /// Returns the number of rebuilt indexes. Every index is attempted; throws at the end when one or
        /// more could not be rebuilt, naming them.
        /// </summary>
        public async Task<int> RebuildAllAsync(CancellationToken cancellationToken)
        {
            using var connection = new SqlConnection(_connectionString);
            await connection.OpenAsync(cancellationToken);

            int rebuilt = 0;
            var failures = new List<string>();
            foreach (var index in await _toolDisabledIndexFinder.FindAsync(connection, cancellationToken))
            {
                try
                {
                    await _singleIndexRebuilder.RebuildAsync(index.TableName, index.IndexName, connection, _timeoutSeconds,
                        logDuration: false, dropMarker: index.HasMarker, cancellationToken);
                    rebuilt++;
                }
                catch (Exception ex)
                {
                    failures.Add($"{index.TableName}.{index.IndexName}: {ex.Message}");
                    _logger($"[AxDB] REBUILD of {index.TableName}.{index.IndexName} FAILED - {ex.Message}");
                }
            }

            // Searching again deletes the breadcrumb files of every table that is clean again
            await _toolDisabledIndexFinder.FindAsync(connection, CancellationToken.None);

            if (failures.Count > 0)
                throw new Exception($"{failures.Count} index(es) could not be rebuilt - " + string.Join("; ", failures));

            return rebuilt;
        }
    }
}
