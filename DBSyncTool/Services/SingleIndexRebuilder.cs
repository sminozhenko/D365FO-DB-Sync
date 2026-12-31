using System.Diagnostics;
using DBSyncTool.Helpers;
using Microsoft.Data.SqlClient;

namespace DBSyncTool.Services
{
    /// <summary>
    /// Disables and rebuilds one AxDB index. Every route that disables a nonclustered rowstore index goes
    /// through this class, because SQL Server forgets the compression of a disabled index
    /// (see <see cref="IndexCompressionStore"/>). Which indexes, in which order, and what happens after a
    /// failure is decided by the caller.
    /// </summary>
    public sealed class SingleIndexRebuilder
    {
        // Property changes and DISABLE are short; the limit is for waiting on a lock of another session.
        private const int ShortCommandTimeoutSeconds = 120;

        private readonly Action<string> _logger;

        public SingleIndexRebuilder(Action<string> logger)
        {
            _logger = logger;
        }

        /// <summary>
        /// Stores the compression of a nonclustered rowstore index, then disables the index. The caller has
        /// already recorded the index as disabled by this tool (breadcrumb file or marker).
        /// </summary>
        public async Task DisableAsync(
            string tableName, string indexName, SqlConnection connection, CancellationToken cancellationToken)
        {
            await IndexCompressionStore.RememberAsync(tableName, indexName, connection, ShortCommandTimeoutSeconds, cancellationToken);
            await SqlExecutor.ExecuteNonQueryAsync(StreamIndexSql.Disable(tableName, indexName), connection, null,
                ShortCommandTimeoutSeconds, cancellationToken);
        }

        /// <summary>
        /// Rebuilds the index with the compression <see cref="DisableAsync"/> stored, then removes the stored
        /// value. Also for columnstore indexes (nothing is stored for those). An error of the REBUILD
        /// propagates and leaves the stored value and the marker in place.
        /// </summary>
        /// <param name="logDuration">true: log the statement after it ran, with its duration; false: log it before it runs.</param>
        /// <param name="dropMarker">true for an index that carries <see cref="StreamIndexSql.MarkerName"/>;
        /// a breadcrumb file is left to the caller.</param>
        /// <param name="maxDop">Threads of the REBUILD; null: the setting of the server.</param>
        public async Task RebuildAsync(string tableName, string indexName, SqlConnection connection,
            int timeoutSeconds, bool logDuration, bool dropMarker, CancellationToken cancellationToken, int? maxDop = null)
        {
            var stopwatch = Stopwatch.StartNew();
            string sql = await IndexCompressionStore.GetRebuildSqlAsync(
                StreamIndexSql.Rebuild(tableName, indexName), tableName, indexName, connection, timeoutSeconds, maxDop, cancellationToken);
            if (!logDuration)
                _logger($"[AxDB SQL] {sql}");
            await SqlExecutor.ExecuteNonQueryAsync(sql, connection, null, timeoutSeconds, cancellationToken);
            if (logDuration)
                _logger($"[AxDB SQL] {sql}   ({stopwatch.Elapsed.TotalSeconds:F2}s)");

            await IndexCompressionStore.ForgetAsync(tableName, indexName, connection, ShortCommandTimeoutSeconds, _logger);
            if (dropMarker)
                await DropMarkerAsync(tableName, indexName, connection);
        }

        /// <summary>
        /// Never throws: a marker left on an enabled index is harmless, the next STREAM run of the table removes it.
        /// </summary>
        private async Task DropMarkerAsync(string tableName, string indexName, SqlConnection connection)
        {
            try
            {
                await SqlExecutor.ExecuteNonQueryAsync(StreamIndexSql.DropMarker(tableName, indexName), connection, null,
                    ShortCommandTimeoutSeconds, CancellationToken.None);
            }
            catch (Exception ex)
            {
                _logger($"[AxDB] WARNING: {tableName}: index {indexName} rebuilt, but its marker could not be removed: {ex.Message}");
            }
        }
    }
}
