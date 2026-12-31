using System.Data;
using System.Diagnostics;
using DBSyncTool.Helpers;
using DBSyncTool.Models;
using Microsoft.Data.SqlClient;

namespace DBSyncTool.Services
{
    public sealed record IndexRebuildFailure(string TableName, string IndexName, string Error)
    {
        public override string ToString() => $"{TableName}.{IndexName}: {Error}";
    }

    /// <param name="NotRebuilt">Indexes left to do because the rebuild was stopped; 0 when it ran to its end.</param>
    /// <param name="Failures">Index and error of every rebuild that failed; those indexes stay disabled too.</param>
    public sealed record IndexRebuildResult(int Rebuilt, int NotRebuilt, IReadOnlyList<IndexRebuildFailure> Failures)
    {
        public string FailureText => $"{Failures.Count} index(es) could not be rebuilt - {string.Join("; ", Failures)}";
    }

    /// <summary>
    /// Rebuilds the indexes this tool left disabled, and nothing else. Used by the Rebuild Indexes button
    /// and the rebuild-indexes command, and at the end of a run (<see cref="DeferredIndexRebuilder"/>).
    /// </summary>
    public sealed class ToolDisabledIndexRebuilder
    {
        private readonly string _connectionString;
        private readonly int _timeoutSeconds;
        private readonly int _maxWorkers;
        private readonly Action<string> _logger;
        private readonly ToolDisabledIndexFinder _toolDisabledIndexFinder;
        private readonly SingleIndexRebuilder _singleIndexRebuilder;

        /// <param name="maxWorkers">Tables whose indexes are rebuilt at the same time.</param>
        public ToolDisabledIndexRebuilder(ConnectionSettings axDbConnection, int maxWorkers, Action<string> logger)
        {
            _connectionString = axDbConnection.BuildConnectionString(isAzure: false);
            _timeoutSeconds = StreamIndexSql.LongCommandTimeoutSeconds(axDbConnection.CommandTimeout);
            _maxWorkers = maxWorkers;
            _logger = logger;
            _toolDisabledIndexFinder = new ToolDisabledIndexFinder(axDbConnection);
            _singleIndexRebuilder = new SingleIndexRebuilder(logger);
        }

        /// <summary>
        /// Every index is attempted, once more when the connection was lost; the result names those that could
        /// not be rebuilt. Cancelling rolls back the running rebuilds: those indexes stay disabled and marked,
        /// and the next call rebuilds them.
        /// </summary>
        public async Task<IndexRebuildResult> RebuildAllAsync(CancellationToken cancellationToken)
        {
            var indexes = await _toolDisabledIndexFinder.FindAsync(cancellationToken);
            var indexRebuildQueue = new IndexRebuildQueue(indexes);
            int workers = Math.Min(_maxWorkers, indexRebuildQueue.TableCount);
            // Side by side, one thread per index; a single worker keeps the setting of the server
            int? maxDop = workers > 1 ? 1 : null;
            if (workers > 1)
                _logger($"[AxDB] Rebuilding with {workers} workers, one table each");

            var sync = new object();
            int rebuilt = 0;
            var failures = new List<IndexRebuildFailure>();

            async Task RunWorkerAsync()
            {
                using var connection = new SqlConnection(_connectionString);
                while (indexRebuildQueue.TryTakeTable(out var tableIndexes))
                {
                    foreach (var index in tableIndexes)
                    {
                        if (cancellationToken.IsCancellationRequested)
                            return;

                        var stopwatch = Stopwatch.StartNew();
                        string? error = await TryRebuildAsync(index, connection, maxDop, cancellationToken);
                        // A cancelled command ends with an ordinary SQL error: not a failure of the index
                        if (error != null && cancellationToken.IsCancellationRequested)
                            return;

                        lock (sync)
                        {
                            if (error == null)
                                rebuilt++;
                            else
                                failures.Add(new IndexRebuildFailure(index.TableName, index.IndexName, error));
                            _logger($"[AxDB] {rebuilt + failures.Count} of {indexes.Count} index(es) done: " +
                                    $"{index.TableName}.{index.IndexName} {(error == null ? "rebuilt" : "FAILED")} ({stopwatch.Elapsed.TotalSeconds:F1}s)");
                        }
                    }
                }
            }

            await Task.WhenAll(Enumerable.Range(0, workers).Select(_ => Task.Run(RunWorkerAsync, CancellationToken.None)));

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

            return new IndexRebuildResult(rebuilt, indexes.Count - rebuilt - failures.Count, failures);
        }

        /// <summary>
        /// Returns null when the index was rebuilt, otherwise the error. Opens the connection when it is not
        /// open: before the first index and after a lost connection.
        /// </summary>
        private async Task<string?> TryRebuildAsync(
            ToolDisabledIndex index, SqlConnection connection, int? maxDop, CancellationToken cancellationToken)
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
                        logDuration: false, dropMarker: index.HasMarker, cancellationToken, maxDop);
                    return null;
                }
                catch (Exception ex) when (cancellationToken.IsCancellationRequested)
                {
                    _logger($"[AxDB] REBUILD of {index.TableName}.{index.IndexName} stopped, the index stays disabled ({ex.Message})");
                    return ex.Message;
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
