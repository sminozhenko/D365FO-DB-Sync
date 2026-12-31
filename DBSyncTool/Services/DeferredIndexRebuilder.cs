using DBSyncTool.Models;

namespace DBSyncTool.Services
{
    /// <summary>
    /// Rebuilds, after the last table of a run, the indexes its streamed loads left disabled
    /// (<see cref="AppConfiguration.RebuildIndexesAfterAllTables"/>). Needs AxDB only.
    /// </summary>
    public sealed class DeferredIndexRebuilder
    {
        private const string RepairHint = "use Rebuild Indexes (command line: rebuild-indexes)";

        private readonly ToolDisabledIndexRebuilder _toolDisabledIndexRebuilder;
        private readonly Action<string> _logger;

        public DeferredIndexRebuilder(ConnectionSettings axDbConnection, int maxWorkers, Action<string> logger)
        {
            _toolDisabledIndexRebuilder = new ToolDisabledIndexRebuilder(axDbConnection, maxWorkers, logger);
            _logger = logger;
        }

        /// <summary>
        /// A table with an index that cannot be rebuilt becomes InsertError. After a stop the tables keep
        /// <see cref="TableInfo.IndexRebuildPending"/>: their rows are complete, only indexes are missing.
        /// Throws when AxDB cannot be searched for the indexes, or when an index of a table outside this run failed.
        /// </summary>
        public async Task RebuildAsync(IReadOnlyList<TableInfo> tables, CancellationToken cancellationToken)
        {
            var pendingTables = tables.Where(t => t.IndexRebuildPending).ToList();
            if (pendingTables.Count == 0)
                return;

            IndexRebuildResult? indexRebuildResult = null;
            if (!cancellationToken.IsCancellationRequested)
            {
                _logger("─────────────────────────────────────────────");
                _logger($"Rebuilding the indexes of {pendingTables.Count} loaded table(s), Tier2 is not needed any more...");
                try
                {
                    indexRebuildResult = await _toolDisabledIndexRebuilder.RebuildAllAsync(cancellationToken);
                }
                catch (Exception) when (cancellationToken.IsCancellationRequested)
                {
                    // Stopped during the search: nothing was rebuilt
                }
                catch (Exception ex)
                {
                    throw new InvalidOperationException(
                        $"The indexes disabled for the load could not be rebuilt ({ex.Message}) - {RepairHint}", ex);
                }
            }

            var failuresOutsideRun = new List<IndexRebuildFailure>();
            foreach (var failuresOfTable in (indexRebuildResult?.Failures ?? []).GroupBy(f => f.TableName, StringComparer.OrdinalIgnoreCase))
            {
                var table = tables.FirstOrDefault(t => t.TableName.Equals(failuresOfTable.Key, StringComparison.OrdinalIgnoreCase));
                if (table is null or { Status: TableStatus.Excluded })
                {
                    failuresOutsideRun.AddRange(failuresOfTable);
                    continue;
                }
                // A table that failed earlier keeps its own error
                if (table.Status != TableStatus.Inserted)
                    continue;

                table.Status = TableStatus.InsertError;
                string failureText = string.Join("; ", failuresOfTable.Select(f =>
                    table.DuplicateCheckByIndex.TryGetValue(f.IndexName, out string? duplicateCheck)
                        ? $"{f} (find duplicates with: {duplicateCheck})"
                        : f.ToString()));
                table.Error = $"All rows are loaded, but {failuresOfTable.Count()} index(es) could not be rebuilt and stay DISABLED: " +
                              $"{failureText} - fix the cause, then {RepairHint}";
                _logger($"[AxDB] ERROR: {table.TableName}: {table.Error}");
            }

            if (indexRebuildResult is null or { NotRebuilt: > 0 })
            {
                _logger($"[AxDB] Stopped before all indexes were rebuilt: indexes of the loaded tables stay disabled - {RepairHint} before the next run");
                return;
            }

            if (failuresOutsideRun.Count > 0)
                throw new InvalidOperationException(
                    $"Index(es) left disabled by an earlier run could not be rebuilt: {string.Join("; ", failuresOutsideRun)} - fix the cause, then {RepairHint}");

            foreach (var table in pendingTables)
                table.IndexRebuildPending = false;
            _logger($"[AxDB] Rebuilt {indexRebuildResult.Rebuilt} index(es) after the load" +
                    (indexRebuildResult.Failures.Count > 0 ? $" - {indexRebuildResult.Failures.Count} FAILED" : ""));
        }
    }
}
