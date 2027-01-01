using System.Collections.Concurrent;
using System.Diagnostics;
using DBSyncTool.Models;

namespace DBSyncTool.Services
{
    /// <summary>
    /// The metadata tables of a run (<see cref="MetadataTables"/>): selected by one switch, copied after the last
    /// other table, then the AxDB schema is corrected to the new table IDs.
    /// </summary>
    public partial class CopyOrchestrator
    {
        // A few hundred renames and defaults take seconds, MAX(RECID) of a large table without a RECID index can take minutes
        private static readonly TimeSpan MetadataIdCorrectionTimeLimit = TimeSpan.FromMinutes(30);

        private IReadOnlyList<string> _metadataDifferences = [];
        private string? _confirmedMetadataDifferences;

        // From the copy to CorrectMetadataIdsAsync, over all retries. Process Selected handles one table after the
        // other: the first metadata table copies all of them
        private bool _metadataCopiedInThisOperation;

        /// <summary>
        /// Asked before anything is copied when the metadata tables have different columns in Tier2 and AxDB.
        /// Gets the differences, returns true to copy the common columns. Not set = no.
        /// </summary>
        public Func<string, bool>? AskAboutMetadataDifferences { get; set; }

        /// <summary>True when the last operation did not start because the differences were not accepted.</summary>
        public bool MetadataDifferencesDeclined { get; private set; }

        /// <summary>
        /// True from the start of a copy with the switch on until <see cref="CorrectMetadataIdsAsync"/> found or made
        /// everything right. Not only after a copy of the metadata tables: an earlier run may have been killed or
        /// failed between that copy and the correction, and only AxDB itself shows it.
        /// </summary>
        public bool HasPendingMetadataIdCorrection { get; private set; }

        /// <summary>
        /// Set by Discover Tables when the settings name single metadata tables that are not copied. null = none.
        /// </summary>
        public string? MetadataWarning { get; private set; }

        /// <summary>
        /// A configuration from before the switch copied SQLDICTIONARY only when an enabled System list named it
        /// and no exclusion matched: it keeps doing so.
        /// </summary>
        public static bool IsMetadataCopyEnabled(AppConfiguration config)
        {
            if (config.CopyMetadataTables is bool enabled)
                return enabled;

            return EnabledSystemListEntries(config).Contains(MetadataTables.Dictionary, StringComparer.OrdinalIgnoreCase) &&
                   !MatchesAnyPattern(MetadataTables.Dictionary,
                       GetPatterns(CombineExclusionPatterns(config.TablesToExclude, config.SystemExcludedTables)));
        }

        private static IEnumerable<string> EnabledSystemListEntries(AppConfiguration config) =>
            new[]
            {
                (Enabled: config.CopySystemTables, List: config.SystemTables),
                (Enabled: config.CopySystemTables2, List: config.SystemTables2),
                (Enabled: config.CopySystemTables3, List: config.SystemTables3)
            }
            .Where(group => group.Enabled)
            .SelectMany(group => GetPatterns(group.List));

        /// <summary>
        /// The exclusions do not apply (the default ones contain SQL*), Tables to Copy does: a run limited to
        /// other tables must not replace the IDs. SQLDICTIONARY stands for the whole list there.
        /// </summary>
        private bool IsMetadataSelected(List<string> inclusionPatterns) =>
            IsMetadataCopyEnabled(_config) && MatchesAnyPattern(MetadataTables.Dictionary, inclusionPatterns);

        /// <summary>A single metadata table would leave AxDB with IDs from two environments, so it is refused and explained.</summary>
        private void WarnAboutSingleMetadataTables(List<string> inclusionPatterns)
        {
            bool enabled = IsMetadataCopyEnabled(_config);
            // With the switch on, names left in the System lists are copied by the switch or by choice not in this run
            var namedTables = inclusionPatterns
                .Concat(enabled ? [] : EnabledSystemListEntries(_config))
                .Where(MetadataTables.Contains)
                .Select(name => name.ToUpperInvariant())
                .Distinct()
                .ToList();
            if (namedTables.Count == 0)
                return;

            MetadataWarning = $"Not copied: {string.Join(", ", namedTables)}. Metadata tables hold the IDs of tables, fields, classes and enums and " +
                              "belong together, so they are not copied one by one. " +
                              (enabled
                                  ? $"To copy all of them, name {MetadataTables.Dictionary} in Tables to Copy."
                                  : $"To copy all of them and correct AxDB to the new IDs, use Copy metadata on the System tab " +
                                    $"(Tables to Copy must include {MetadataTables.Dictionary}).");
            _logger($"[Metadata] WARNING: {MetadataWarning}");
        }

        /// <summary>Returns the number of tables added to the list.</summary>
        private async Task<int> AddMetadataTablesAsync()
        {
            var tier2Info = await _tier2Service.GetSystemTablesInfoAsync(MetadataTables.Names);
            var tier2Columns = await _tier2Service.GetTablesColumnsAsync(MetadataTables.Names);
            var axDbColumns = await _axDbService.GetTablesColumnsAsync(MetadataTables.Names);

            var metadataTables = new List<TableInfo>();
            var differences = new List<string>();
            foreach (string tableName in MetadataTables.Names)
            {
                bool inTier2 = tier2Columns.TryGetValue(tableName, out var sourceColumns);
                bool inAxDb = axDbColumns.TryGetValue(tableName, out var targetColumns);
                if (!inTier2 && !inAxDb)
                {
                    _logger($"[Metadata] {tableName}: in neither database, skipped");
                    continue;
                }
                if (!inTier2 || !inAxDb)
                {
                    differences.Add($"{tableName}: not in {(inTier2 ? "AxDB" : "Tier2")}, it will not be copied");
                    continue;
                }

                var commonColumns = sourceColumns!.Intersect(targetColumns!, StringComparer.OrdinalIgnoreCase).ToList();
                var onlyTier2 = sourceColumns!.Except(commonColumns, StringComparer.OrdinalIgnoreCase).ToList();
                var onlyAxDb = targetColumns!.Except(commonColumns, StringComparer.OrdinalIgnoreCase).ToList();
                if (onlyTier2.Count > 0)
                    differences.Add($"{tableName}: only in Tier2, not copied: {string.Join(", ", onlyTier2)}");
                if (onlyAxDb.Count > 0)
                    differences.Add($"{tableName}: only in AxDB, left empty: {string.Join(", ", onlyAxDb)}");

                var (rowCount, sizeGB, bytesPerRow) = tier2Info.GetValueOrDefault(tableName);
                metadataTables.Add(new TableInfo
                {
                    TableName = tableName,
                    StrategyType = CopyStrategyType.System,
                    IsMetadata = true,
                    UseTruncate = true,
                    Status = TableStatus.Pending,
                    Tier2RowCount = rowCount,
                    Tier2SizeGB = sizeGB,
                    BytesPerRow = bytesPerRow,
                    RecordsToCopy = rowCount,
                    EstimatedSizeMB = sizeGB * 1024m,
                    CopyableFields = commonColumns,
                    FetchSql = $"SELECT {string.Join(", ", commonColumns.Select(c => $"[{c}]"))} FROM [{tableName}]"
                });
            }

            foreach (string difference in differences)
                _logger($"[Metadata] WARNING: Different in Tier2 and AxDB - {difference}");
            _metadataDifferences = differences;
            lock (_tablesLock) _tables.AddRange(metadataTables);
            _logger($"[Metadata] {metadataTables.Count} table(s) will be replaced after the last other table");
            return metadataTables.Count;
        }

        /// <summary>
        /// Asked at the start and not when the metadata tables are reached, so that a run does not wait for an
        /// answer after hours. The same differences are asked once.
        /// </summary>
        private bool ConfirmMetadataDifferences(IReadOnlyList<TableInfo> tablesToProcess)
        {
            MetadataDifferencesDeclined = false;
            if (_metadataDifferences.Count == 0 || !tablesToProcess.Any(t => t.IsMetadata))
                return true;

            string differences = string.Join(Environment.NewLine, _metadataDifferences);
            if (differences == _confirmedMetadataDifferences)
                return true;

            if (AskAboutMetadataDifferences?.Invoke(differences) == true)
            {
                _confirmedMetadataDifferences = differences;
                _logger("[Metadata] The differences were accepted: the common columns are copied");
                return true;
            }

            MetadataDifferencesDeclined = true;
            _logger("[Metadata] The metadata tables differ between Tier2 and AxDB and this was not accepted - nothing was copied");
            OnStatusUpdated("Not started: the metadata tables differ");
            return false;
        }

        /// <summary>Called when a copy starts; Discover Tables must not change AxDB and does not call it.</summary>
        private void RequireMetadataIdCheck()
        {
            if (IsMetadataCopyEnabled(_config))
                HasPendingMetadataIdCorrection = true;
        }

        /// <summary>
        /// All tables in one transaction, so all of them end with the same status. Returns false when they were not
        /// copied; they stay Pending when the run was stopped before their turn.
        /// </summary>
        private async Task<bool> ProcessMetadataTablesAsync(IReadOnlyList<TableInfo> metadataTables, CancellationToken cancellationToken)
        {
            if (metadataTables.Count == 0 || cancellationToken.IsCancellationRequested)
                return false;

            // Through the same gate as every table, because it renews credentials that are about to expire
            if (await NextTableAsync(new ConcurrentQueue<TableInfo>([metadataTables[0]]), cancellationToken) == null)
                return false;

            var stopwatch = Stopwatch.StartNew();
            try
            {
                OnStatusUpdated("Replacing the metadata tables...");
                SetMetadataStatus(metadataTables, TableStatus.Inserting, string.Empty);

                var metadataTablesCopier = new MetadataTablesCopier(_tier2Service, _axDbService, _config.AxDbConnection, _logger);
                var tableIdByName = await metadataTablesCopier.CopyAsync(metadataTables, cancellationToken);
                _metadataCopiedInThisOperation = true;

                // A table processed later raises the sequence of this ID
                foreach (var table in GetTables().Where(t => t.AxDbTableId != 0))
                {
                    if (tableIdByName.TryGetValue(table.TableName, out int tableId))
                        table.AxDbTableId = tableId;
                }

                SetMetadataStatus(metadataTables, TableStatus.Inserted, string.Empty);
                _logger($"[Metadata] {metadataTables.Count} table(s) replaced in {stopwatch.Elapsed.TotalSeconds:F1}s");
                return true;
            }
            catch (OperationCanceledException)
            {
                SetMetadataStatus(metadataTables, TableStatus.FetchError, "Cancelled");
                _logger("[Metadata] Cancelled, AxDB keeps its own metadata tables");
                throw;
            }
            catch (Exception ex)
            {
                SetMetadataStatus(metadataTables, TableStatus.InsertError, $"No metadata table was changed: {ex.Message}");
                _logger($"ERROR: The metadata tables were not copied, AxDB keeps its own: {ex.Message}");
                return false;
            }
            finally
            {
                _renewalGate.Exit();
            }
        }

        private void SetMetadataStatus(IReadOnlyList<TableInfo> metadataTables, TableStatus status, string error)
        {
            foreach (var table in metadataTables)
            {
                table.Status = status;
                table.Error = error;
                table.TotalTimeSeconds = table.DeleteTimeSeconds + table.InsertTimeSeconds;
            }
            OnTablesUpdated();
        }

        /// <summary>Process Selected on one metadata table copies all of them.</summary>
        private async Task ProcessSelectedMetadataAsync(TableInfo selectedTable)
        {
            // Selected together with others of the list: they were all copied with the first one
            if (_metadataCopiedInThisOperation)
                return;

            if (!IsMetadataCopyEnabled(_config))
            {
                _logger($"{selectedTable.TableName}: Copy metadata is off, not processed");
                return;
            }

            var metadataTables = GetTables().Where(t => t.IsMetadata).ToList();
            if (!ConfirmMetadataDifferences(metadataTables))
                return;

            RequireMetadataIdCheck();
            _cancellationTokenSource = new CancellationTokenSource();
            try
            {
                _logger($"{selectedTable.TableName}: the metadata tables are copied together ({metadataTables.Count})");
                bool copied = await ProcessMetadataTablesAsync(metadataTables, _cancellationTokenSource.Token);
                OnStatusUpdated(copied ? "Completed: metadata tables" : "Failed: metadata tables");
            }
            catch (OperationCanceledException)
            {
                OnStatusUpdated("Cancelled");
            }
        }

        /// <summary>
        /// Last step of a run, after <see cref="RebuildDeferredIndexesAsync"/>: an index is found again by its name,
        /// and this renames keys. Runs after a failed or stopped run too, because this or an earlier run may have
        /// replaced the metadata tables. Returns the error when something could not be corrected, never throws.
        /// </summary>
        public async Task<string?> CorrectMetadataIdsAsync()
        {
            // Declined = nothing in AxDB changes, also not what an earlier copy left open; that stays pending
            if (!HasPendingMetadataIdCorrection || MetadataDifferencesDeclined)
                return null;
            bool metadataCopied = _metadataCopiedInThisOperation;
            _metadataCopiedInThisOperation = false;
            if (HasPendingIndexRebuild)
            {
                const string blocked = "AxDB was not checked and corrected to the table IDs in its SQLDICTIONARY, because indexes are still disabled: " +
                                       "rebuild the indexes, then copy any table with Copy metadata on";
                _logger($"WARNING: {blocked}");
                // Without a copy of the metadata tables the disabled indexes are the only news
                return metadataCopied ? blocked : null;
            }

            if (metadataCopied)
                OnStatusUpdated("Correcting table IDs...");
            // Its own limit instead of the token of the run, which is already cancelled after a stop
            using var timeLimit = new CancellationTokenSource(MetadataIdCorrectionTimeLimit);
            try
            {
                var metadataIdCorrector = new MetadataIdCorrector(_config.AxDbConnection, _logger);
                var errors = await metadataIdCorrector.CorrectAsync(timeLimit.Token);
                if (errors.Count > 0)
                    return $"Table ID correction incomplete, fix the cause and copy any table with Copy metadata on: {string.Join("; ", errors)}";

                HasPendingMetadataIdCorrection = false;
                if (metadataCopied)
                    OnStatusUpdated("Table IDs corrected");
                return null;
            }
            catch (Exception ex)
            {
                string cause = timeLimit.IsCancellationRequested ? $"not finished after {MetadataIdCorrectionTimeLimit.TotalMinutes:0} minutes" : ex.Message;
                _logger($"ERROR: Table ID correction failed: {cause}");
                return $"Table ID correction failed, fix the cause and copy any table with Copy metadata on: {cause}";
            }
        }
    }
}
