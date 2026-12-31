using System.Data;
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
        /// Returns the number of rebuilt indexes. Every index is attempted, once more when the connection
        /// was lost; throws at the end when one or more could not be rebuilt, naming them.
        /// </summary>
        public async Task<int> RebuildAllAsync(CancellationToken cancellationToken)
        {
            using var connection = new SqlConnection(_connectionString);

            int rebuilt = 0;
            var failures = new List<string>();
            foreach (var index in await _toolDisabledIndexFinder.FindAsync(cancellationToken))
            {
                string? error = await TryRebuildAsync(index, connection, cancellationToken);
                if (error == null)
                    rebuilt++;
                else
                    failures.Add($"{index.TableName}.{index.IndexName}: {error}");
            }

            // Searching again deletes the breadcrumb files of every table that is clean again. A file that stays
            // is harmless: the next search deletes it.
            try
            {
                await _toolDisabledIndexFinder.FindAsync(CancellationToken.None);
            }
            catch (Exception ex)
            {
                _logger($"[AxDB] WARNING: could not check for disabled indexes after the rebuild: {ex.Message}");
            }

            if (failures.Count > 0)
                throw new Exception($"{failures.Count} index(es) could not be rebuilt - " + string.Join("; ", failures));

            return rebuilt;
        }

        /// <summary>
        /// Returns null when the index was rebuilt, otherwise the error. Opens the connection when it is not
        /// open: before the first index and after a lost connection.
        /// </summary>
        private async Task<string?> TryRebuildAsync(
            ToolDisabledIndex index, SqlConnection connection, CancellationToken cancellationToken)
        {
            for (int attempt = 1; ; attempt++)
            {
                try
                {
                    if (connection.State != ConnectionState.Open)
                    {
                        await connection.CloseAsync();
                        await connection.OpenAsync(cancellationToken);
                    }

                    await _singleIndexRebuilder.RebuildAsync(index.TableName, index.IndexName, connection, _timeoutSeconds,
                        logDuration: false, dropMarker: index.HasMarker, cancellationToken);
                    return null;
                }
                catch (Exception ex) when (attempt == 1 && connection.State != ConnectionState.Open)
                {
                    _logger($"[AxDB] {index.TableName}.{index.IndexName}: no connection for the REBUILD ({ex.Message}) - trying once more on a new connection");
                }
                catch (Exception ex)
                {
                    _logger($"[AxDB] REBUILD of {index.TableName}.{index.IndexName} FAILED - {ex.Message}");
                    return ex.Message;
                }
            }
        }
    }
}
