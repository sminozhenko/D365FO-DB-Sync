using System.Globalization;
using DBSyncTool.Helpers;
using DBSyncTool.Models;
using Microsoft.Data.SqlClient;

namespace DBSyncTool.Services
{
    /// <summary>
    /// Registers the tables that exist only in AxDB again after the metadata tables were replaced with the Tier2
    /// rows. Without it D365FO does not know them any more: its synchronization fails because they already exist.
    /// Works inside the transaction of <see cref="MetadataTablesCopier"/>, with the rows of its backup.
    /// </summary>
    public sealed class AxDbOnlyTableRegistrar
    {
        private const string TableIds = "TABLEIDTABLE";
        private const string TableAncestors = "SYSANCESTORSTABLE";

        private const string MapTable = "#DBSyncTool_AxDbOnlyTables";

        // sys.columns.system_type_id of timestamp / rowversion
        private const int TimestampTypeId = 189;

        private enum RecIdRule
        {
            /// <summary>Above the highest one; MetadataIdCorrector raises the sequence afterwards.</summary>
            Next,
            TableId,
            /// <summary>As D365FO calculates it: a number above the highest one would belong to a later field or index.</summary>
            IdAndTableId
        }

        private sealed record TableIdColumns(string TableName, string IdColumn, string? ParentColumn = null, RecIdRule RecIdRule = RecIdRule.Next);

        // Every metadata table with rows per table. The RECID rule counts only where the table has a RECID
        private static readonly IReadOnlyList<TableIdColumns> TablesWithTableIds =
        [
            new(MetadataTables.Dictionary, "TABLEID"),
            new(TableIds, "ID", RecIdRule: RecIdRule.TableId),
            new("SYSTABLEIDTABLE", "ID"),
            new("TABLEFIELDIDTABLE", "TABLEID", "ROOTID", RecIdRule.IdAndTableId),
            new("TABLEINDEXIDTABLE", "TABLEID", RecIdRule: RecIdRule.IdAndTableId),
            new("TABLEFULLTEXTIDTABLE", "TABLEID", RecIdRule: RecIdRule.IdAndTableId),
            new(TableAncestors, "TABLEID", "PARENTID"),
            new("TABLEMETADATATABLE", "TABLEID"),
        ];

        /// <summary>RowCount is null for a child table: its rows and columns are in the table of its root.</summary>
        private sealed record AxDbOnlyTable(int OldId, string Name, long? RowCount, int? Tier2Id);

        private readonly SqlConnection _connection;
        private readonly SqlTransaction _transaction;
        private readonly Func<string, string> _backupName;
        private readonly IReadOnlyList<TableIdColumns> _tables;
        private readonly Action<string> _logger;

        /// <param name="copiedTables">The metadata tables that were replaced and have a backup.</param>
        /// <param name="backupName">Quoted name with schema of the backup of a metadata table.</param>
        public AxDbOnlyTableRegistrar(SqlConnection connection, SqlTransaction transaction, IEnumerable<string> copiedTables,
            Func<string, string> backupName, Action<string> logger)
        {
            _connection = connection;
            _transaction = transaction;
            _backupName = backupName;
            _logger = logger;
            var copied = copiedTables.ToHashSet(StringComparer.OrdinalIgnoreCase);
            _tables = TablesWithTableIds.Where(t => copied.Contains(t.TableName)).ToList();
        }

        /// <summary>Throws on any error: the caller rolls back the copy of the metadata tables with it.</summary>
        public async Task RegisterAsync(CancellationToken cancellationToken)
        {
            if (await FindObstacleAsync(cancellationToken) is string obstacle)
            {
                _logger($"[Metadata] WARNING: Tables that exist only in AxDB are not registered again: {obstacle}");
                return;
            }

            var axDbOnlyTables = await FindTablesAsync(cancellationToken);
            if (axDbOnlyTables.Count == 0)
                return;

            var newIdByOldId = ChooseIds(axDbOnlyTables, await ReadUsedIdsAsync(cancellationToken), await ReadHighestBackupIdAsync(cancellationToken));
            await WriteMapAsync(axDbOnlyTables, newIdByOldId, cancellationToken);
            foreach (var table in _tables)
            {
                await DeleteTier2RowsAsync(table, cancellationToken);
                await InsertBackupRowsAsync(table, cancellationToken);
            }
            await ExecuteAsync($"DROP TABLE {MapTable}", cancellationToken);

            LogTables(axDbOnlyTables, newIdByOldId);
        }

        /// <summary>Why the tables cannot be found completely, null when they can. All of them or none: a root without its child tables would be half a table.</summary>
        private async Task<string?> FindObstacleAsync(CancellationToken cancellationToken)
        {
            var notCopied = new[] { MetadataTables.Dictionary, TableIds, TableAncestors }
                .Except(_tables.Select(t => t.TableName), StringComparer.OrdinalIgnoreCase)
                .ToList();
            if (notCopied.Count > 0)
                return $"not copied: {string.Join(", ", notCopied)}";

            // SQL Server refuses to compare names with different collations, and that would end the whole metadata copy
            using var command = CreateCommand($@"
                SELECT CONCAT(OBJECT_NAME(object_id), '.', name, ' has the collation ', collation_name, ', the database ', CONVERT(sysname, DATABASEPROPERTYEX(DB_NAME(), 'Collation')))
                FROM sys.columns
                WHERE (object_id = OBJECT_ID(N'[dbo].[{MetadataTables.Dictionary}]') AND name IN (N'NAME', N'SQLNAME') OR object_id = OBJECT_ID(N'[dbo].[{TableIds}]') AND name = N'NAME')
                  AND collation_name <> CONVERT(sysname, DATABASEPROPERTYEX(DB_NAME(), 'Collation'))");
            return await command.ExecuteScalarAsync(cancellationToken) as string;
        }

        /// <summary>
        /// Physical tables that the old dictionary knows and the new one does not, with their child tables. The
        /// physical table has the SQL name, the ID tables have the D365FO name.
        /// </summary>
        private async Task<IReadOnlyList<AxDbOnlyTable>> FindTablesAsync(CancellationToken cancellationToken)
        {
            string dictionaryBackup = _backupName(MetadataTables.Dictionary);
            string sql = $@"
                WITH roots AS (
                    SELECT d.TABLEID, d.NAME,
                        (SELECT SUM(p.rows) FROM sys.partitions p WHERE p.object_id = t.object_id AND p.index_id < 2) AS RowsInTable
                    FROM {dictionaryBackup} d
                    INNER JOIN sys.tables t ON t.name = d.SQLNAME AND t.schema_id = SCHEMA_ID(N'dbo')
                    WHERE d.FIELDID = 0
                      AND NOT EXISTS (SELECT 1 FROM [dbo].[{MetadataTables.Dictionary}] n WHERE n.FIELDID = 0 AND n.SQLNAME = d.SQLNAME)),
                axDbOnly AS (
                    SELECT TABLEID, NAME, RowsInTable FROM roots
                    UNION ALL
                    SELECT DISTINCT a.TABLEID, i.NAME, CAST(NULL AS bigint)
                    FROM roots r
                    INNER JOIN {_backupName(TableAncestors)} a ON a.PARENTID = r.TABLEID AND a.TABLEID <> r.TABLEID
                    INNER JOIN {_backupName(TableIds)} i ON i.ID = a.TABLEID)
                SELECT x.TABLEID, x.NAME, x.RowsInTable, tier2.ID
                FROM axDbOnly x
                LEFT JOIN [dbo].[{TableIds}] tier2 ON tier2.NAME = x.NAME
                ORDER BY x.NAME";

            using var command = CreateCommand(sql);
            using var reader = await command.ExecuteReaderAsync(cancellationToken);
            var tables = new List<AxDbOnlyTable>();
            while (await reader.ReadAsync(cancellationToken))
            {
                tables.Add(new AxDbOnlyTable(reader.GetInt32(0), reader.GetString(1),
                    reader.IsDBNull(2) ? null : reader.GetInt64(2),
                    reader.IsDBNull(3) ? null : reader.GetInt32(3)));
            }
            return tables;
        }

        private async Task<HashSet<int>> ReadUsedIdsAsync(CancellationToken cancellationToken)
        {
            var idColumns = _tables.SelectMany(t => new[] { (t.TableName, Column: t.IdColumn), (t.TableName, Column: t.ParentColumn) }).Where(c => c.Column != null);
            using var command = CreateCommand(string.Join(" UNION ", idColumns.Select(c => $"SELECT [{c.Column}] FROM [dbo].[{c.TableName}]")));
            using var reader = await command.ExecuteReaderAsync(cancellationToken);
            var ids = new HashSet<int>();
            while (await reader.ReadAsync(cancellationToken))
                ids.Add(reader.GetInt32(0));
            return ids;
        }

        private async Task<int> ReadHighestBackupIdAsync(CancellationToken cancellationToken)
        {
            using var command = CreateCommand($"SELECT MAX(ID) FROM {_backupName(TableIds)}");
            return await command.ExecuteScalarAsync(cancellationToken) is int id ? id : 0;
        }

        /// <summary>
        /// The ID Tier2 has for the name (a name can have only one), else the own ID when Tier2 does not use it,
        /// else a new one. New IDs start above those of both databases, so that an old ID stored in
        /// data does not point to another of these tables.
        /// </summary>
        private static Dictionary<int, int> ChooseIds(IReadOnlyList<AxDbOnlyTable> tables, IReadOnlySet<int> usedIds, int highestBackupId)
        {
            int nextId = Math.Max(Math.Max(usedIds.Max(), highestBackupId), tables.Max(t => t.OldId)) + 1;
            return tables.ToDictionary(t => t.OldId, t => t.Tier2Id ?? (usedIds.Contains(t.OldId) ? nextId++ : t.OldId));
        }

        private async Task WriteMapAsync(IReadOnlyList<AxDbOnlyTable> tables, IReadOnlyDictionary<int, int> newIdByOldId, CancellationToken cancellationToken)
        {
            await ExecuteAsync($"CREATE TABLE {MapTable} (OldId int NOT NULL PRIMARY KEY, NewId int NOT NULL UNIQUE, InTier2 bit NOT NULL)", cancellationToken);
            foreach (var table in tables)
            {
                string inTier2 = table.Tier2Id == null ? "0" : "1";
                await ExecuteAsync(string.Create(CultureInfo.InvariantCulture, $"INSERT {MapTable} VALUES ({table.OldId}, {newIdByOldId[table.OldId]}, {inTier2})"), cancellationToken);
            }
        }

        /// <summary>
        /// Replaces what Tier2 has for these tables, because field IDs from two databases in one table would
        /// collide. Where the backup has nothing for a table, the rows of Tier2 stay.
        /// </summary>
        private async Task DeleteTier2RowsAsync(TableIdColumns table, CancellationToken cancellationToken)
        {
            await ExecuteAsync($@"
                DELETE x FROM [dbo].[{table.TableName}] x
                WHERE EXISTS (SELECT 1 FROM {MapTable} m
                              WHERE m.InTier2 = 1 AND {BelongsTo("x", "m.NewId")}
                                AND EXISTS (SELECT 1 FROM {_backupName(table.TableName)} b WHERE {BelongsTo("b", "m.OldId")}))", cancellationToken);

            string BelongsTo(string alias, string tableId) =>
                $"({alias}.[{table.IdColumn}] = {tableId}{(table.ParentColumn == null ? "" : $" OR {alias}.[{table.ParentColumn}] = {tableId}")})";
        }

        private async Task InsertBackupRowsAsync(TableIdColumns table, CancellationToken cancellationToken)
        {
            string target = $"[dbo].[{table.TableName}]";
            var columns = await ReadColumnsAsync(table.TableName, cancellationToken);
            var values = columns.Select(column =>
                column.Equals(table.IdColumn, StringComparison.OrdinalIgnoreCase) ? "m.NewId"
                : column.Equals(table.ParentColumn, StringComparison.OrdinalIgnoreCase) ? "parent.NewId"
                : column.Equals("RECID", StringComparison.OrdinalIgnoreCase) ? RecIdExpression(table, target)
                : $"b.{StreamIndexSql.Quote(column)}");
            // Every parent of a child table is in the map too: its root was selected and brought all tables below it
            string parentJoin = table.ParentColumn == null ? "" : $" INNER JOIN {MapTable} parent ON parent.OldId = b.[{table.ParentColumn}]";
            await ExecuteAsync($@"
                INSERT {target} ({string.Join(", ", columns.Select(StreamIndexSql.Quote))})
                SELECT {string.Join(", ", values)}
                FROM {_backupName(table.TableName)} b
                INNER JOIN {MapTable} m ON m.OldId = b.[{table.IdColumn}]{parentJoin}", cancellationToken);
        }

        private static string RecIdExpression(TableIdColumns table, string target) => table.RecIdRule switch
        {
            RecIdRule.TableId => "m.NewId",
            RecIdRule.IdAndTableId => "CAST(b.[ID] AS bigint) * 4294967296 + m.NewId",
            _ => $"(SELECT ISNULL(MAX(RECID), 0) FROM {target}) + ROW_NUMBER() OVER (ORDER BY b.RECID)"
        };

        /// <summary>Without timestamp columns, SQL Server fills them itself.</summary>
        private async Task<IReadOnlyList<string>> ReadColumnsAsync(string tableName, CancellationToken cancellationToken)
        {
            using var command = CreateCommand($"SELECT name FROM sys.columns WHERE object_id = OBJECT_ID(@table) AND system_type_id <> {TimestampTypeId} ORDER BY column_id");
            command.Parameters.AddWithValue("@table", $"[dbo].[{tableName}]");
            using var reader = await command.ExecuteReaderAsync(cancellationToken);
            var columns = new List<string>();
            while (await reader.ReadAsync(cancellationToken))
                columns.Add(reader.GetString(0));
            return columns;
        }

        private void LogTables(IReadOnlyList<AxDbOnlyTable> tables, IReadOnlyDictionary<int, int> newIdByOldId)
        {
            foreach (var table in tables)
            {
                int newId = newIdByOldId[table.OldId];
                string rows = table.RowCount == null ? "child table" : string.Create(CultureInfo.InvariantCulture, $"{table.RowCount} rows");
                _logger($"[Metadata] Only in AxDB, kept: {table.Name} ({rows}), table ID {table.OldId}{(newId == table.OldId ? "" : $" -> {newId}")}");
            }

            int changed = newIdByOldId.Count(pair => pair.Key != pair.Value);
            if (changed > 0)
                _logger($"[Metadata] WARNING: {changed} table(s) that exist only in AxDB have a new table ID, because Tier2 uses the old one or knows the table under another. " +
                        "Data that stores the old ID was not changed. A later copy can change the ID again.");
        }

        private SqlCommand CreateCommand(string sql) => new(sql, _connection, _transaction) { CommandTimeout = 0 };

        private async Task ExecuteAsync(string sql, CancellationToken cancellationToken)
        {
            using var command = CreateCommand(sql);
            await command.ExecuteNonQueryAsync(cancellationToken);
        }
    }
}
