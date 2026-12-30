using DBSyncTool.Helpers;
using DBSyncTool.Models;
using Microsoft.Data.SqlClient;

namespace DBSyncTool.Services
{
    /// <param name="HasMarker">true when the index carries <see cref="StreamIndexSql.MarkerName"/>;
    /// false when only a breadcrumb file names it.</param>
    public sealed record ToolDisabledIndex(string TableName, string IndexName, bool HasMarker);

    /// <summary>
    /// Finds the indexes THIS TOOL disabled that are still disabled in AxDB.
    ///
    /// Ownership comes from the breadcrumb files (<see cref="DisabledIndexStore"/>) and from the
    /// <see cref="StreamIndexSql.MarkerName"/> extended property, never from sys.indexes alone: a D365FO
    /// database normally has disabled indexes that have nothing to do with this tool, and touching them
    /// would be wrong. The STREAM route and the columnstore guard use the marker, the in-memory
    /// TRUNCATE route the breadcrumb files.
    /// </summary>
    public sealed class ToolDisabledIndexFinder
    {
        // Short catalog queries; the limit is for waiting on a schema lock of another session.
        private const int QueryTimeoutSeconds = 120;

        private const string ListAllDisabledSql = @"
                SELECT OBJECT_NAME(i.object_id) AS TableName, i.name AS IndexName
                FROM sys.indexes i
                JOIN sys.tables t ON t.object_id = i.object_id
                WHERE i.is_disabled = 1
                  AND i.name IS NOT NULL
                ORDER BY TableName, IndexName";

        private readonly string _connectionString;

        public ToolDisabledIndexFinder(ConnectionSettings axDbConnection)
        {
            _connectionString = axDbConnection.BuildConnectionString(isAzure: false);
        }

        /// <summary>
        /// Always connects: marker-owned indexes are only known to AxDB. An index we recorded in a
        /// breadcrumb file but that is enabled again (rebuilt by hand, or we were killed before the ALTER
        /// ran) drops out here, and a breadcrumb with nothing left disabled is deleted as we go.
        /// </summary>
        public async Task<IReadOnlyList<ToolDisabledIndex>> FindAsync(CancellationToken cancellationToken)
        {
            using var connection = new SqlConnection(_connectionString);
            await connection.OpenAsync(cancellationToken);
            return await FindAsync(connection, cancellationToken);
        }

        /// <inheritdoc cref="FindAsync(CancellationToken)"/>
        internal async Task<IReadOnlyList<ToolDisabledIndex>> FindAsync(
            SqlConnection connection, CancellationToken cancellationToken)
        {
            var found = new List<ToolDisabledIndex>();
            var seen = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            foreach (var (table, index) in await ReadIndexesAsync(StreamIndexSql.ListMarkedDisabledSql, connection, cancellationToken))
            {
                if (seen.Add(Key(table, index)))
                    found.Add(new ToolDisabledIndex(table, index, HasMarker: true));
            }

            var recorded = DisabledIndexStore.ListAll();
            if (recorded.Count == 0)
                return found;

            var disabledNow = (await ReadIndexesAsync(ListAllDisabledSql, connection, cancellationToken))
                .Select(d => Key(d.TableName, d.IndexName))
                .ToHashSet(StringComparer.OrdinalIgnoreCase);

            foreach (var entry in recorded)
            {
                var stillDisabled = entry.Indexes.Where(ix => disabledNow.Contains(Key(entry.TableName, ix))).ToList();
                if (stillDisabled.Count == 0)
                {
                    DisabledIndexStore.Remove(entry.TableName);
                    continue;
                }

                foreach (string index in stillDisabled)
                {
                    if (seen.Add(Key(entry.TableName, index)))
                        found.Add(new ToolDisabledIndex(entry.TableName, index, HasMarker: false));
                }
            }

            return found;
        }

        /// <summary>
        /// Number of disabled indexes in the database, whoever disabled them. D365FO itself leaves plenty
        /// of indexes disabled, so this is only for telling the user what is there.
        /// </summary>
        public async Task<int> CountAllDisabledAsync(CancellationToken cancellationToken)
        {
            using var connection = new SqlConnection(_connectionString);
            await connection.OpenAsync(cancellationToken);
            return (await ReadIndexesAsync(ListAllDisabledSql, connection, cancellationToken)).Count;
        }

        private static async Task<List<(string TableName, string IndexName)>> ReadIndexesAsync(
            string sql, SqlConnection connection, CancellationToken cancellationToken)
        {
            var result = new List<(string, string)>();
            using var command = new SqlCommand(sql, connection) { CommandTimeout = QueryTimeoutSeconds };
            using var reader = await command.ExecuteReaderAsync(cancellationToken);
            while (await reader.ReadAsync(cancellationToken))
                result.Add((reader.GetString(0), reader.GetString(1)));
            return result;
        }

        private static string Key(string tableName, string indexName) => $"{tableName}|{indexName}";
    }
}
