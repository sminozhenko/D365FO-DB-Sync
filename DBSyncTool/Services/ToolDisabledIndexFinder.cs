using DBSyncTool.Helpers;
using DBSyncTool.Models;
using Microsoft.Data.SqlClient;

namespace DBSyncTool.Services
{
    /// <param name="HasMarker">true when the index carries <see cref="StreamIndexSql.MarkerName"/>;
    /// false when only a breadcrumb file names it.</param>
    public sealed record ToolDisabledIndex(string TableName, string IndexName, bool HasMarker, bool IsUnique, long TableRows);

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
                SELECT OBJECT_NAME(i.object_id) AS TableName, i.name AS IndexName, i.is_unique, ISNULL(r.TableRows, 0) AS TableRows
                FROM sys.indexes i
                JOIN sys.tables t ON t.object_id = i.object_id
                LEFT JOIN " + StreamIndexSql.TableRowsSql + @" r ON r.object_id = i.object_id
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

            var found = new List<ToolDisabledIndex>();
            var seen = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            foreach (var index in await ReadIndexesAsync(StreamIndexSql.ListMarkedDisabledSql, hasMarker: true, connection, cancellationToken))
            {
                if (seen.Add(Key(index.TableName, index.IndexName)))
                    found.Add(index);
            }

            var recorded = DisabledIndexStore.ListAll();
            if (recorded.Count == 0)
                return found;

            // Not ToDictionary: tables of two schemas can have the same name
            var disabledNow = new Dictionary<string, ToolDisabledIndex>(StringComparer.OrdinalIgnoreCase);
            foreach (var index in await ReadIndexesAsync(ListAllDisabledSql, hasMarker: false, connection, cancellationToken))
                disabledNow[Key(index.TableName, index.IndexName)] = index;

            foreach (var entry in recorded)
            {
                var stillDisabled = entry.Indexes.Where(ix => disabledNow.ContainsKey(Key(entry.TableName, ix))).ToList();
                if (stillDisabled.Count == 0)
                {
                    DisabledIndexStore.Remove(entry.TableName);
                    continue;
                }

                foreach (string index in stillDisabled)
                {
                    if (seen.Add(Key(entry.TableName, index)))
                        found.Add(disabledNow[Key(entry.TableName, index)]);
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
            return (await ReadIndexesAsync(ListAllDisabledSql, hasMarker: false, connection, cancellationToken)).Count;
        }

        private static async Task<List<ToolDisabledIndex>> ReadIndexesAsync(
            string sql, bool hasMarker, SqlConnection connection, CancellationToken cancellationToken)
        {
            var result = new List<ToolDisabledIndex>();
            using var command = new SqlCommand(sql, connection) { CommandTimeout = QueryTimeoutSeconds };
            using var reader = await command.ExecuteReaderAsync(cancellationToken);
            while (await reader.ReadAsync(cancellationToken))
                result.Add(new ToolDisabledIndex(reader.GetString(0), reader.GetString(1), hasMarker, reader.GetBoolean(2), reader.GetInt64(3)));
            return result;
        }

        private static string Key(string tableName, string indexName) => $"{tableName}|{indexName}";
    }
}
