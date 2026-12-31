using System.Collections.Concurrent;
using System.Diagnostics.CodeAnalysis;

namespace DBSyncTool.Services
{
    /// <summary>
    /// Hands out the indexes to rebuild one whole table at a time, so that two workers never rebuild indexes
    /// of the same table: SQL Server would make one wait for the other. Largest table first, so that no worker
    /// starts a large one when the others are nearly done. Inside a table the unique indexes come first.
    /// </summary>
    public sealed class IndexRebuildQueue
    {
        private readonly ConcurrentQueue<IReadOnlyList<ToolDisabledIndex>> _tables;

        public IndexRebuildQueue(IEnumerable<ToolDisabledIndex> indexes)
        {
            _tables = new ConcurrentQueue<IReadOnlyList<ToolDisabledIndex>>(indexes
                .GroupBy(index => index.TableName, StringComparer.OrdinalIgnoreCase)
                .OrderByDescending(table => table.Max(index => index.TableRows))
                .ThenBy(table => table.Key, StringComparer.OrdinalIgnoreCase)
                .Select(table => table
                    .OrderByDescending(index => index.IsUnique)
                    .ThenBy(index => index.IndexName, StringComparer.OrdinalIgnoreCase)
                    .ToList()));
        }

        public int TableCount => _tables.Count;

        public bool TryTakeTable([NotNullWhen(true)] out IReadOnlyList<ToolDisabledIndex>? tableIndexes) =>
            _tables.TryDequeue(out tableIndexes);
    }
}
