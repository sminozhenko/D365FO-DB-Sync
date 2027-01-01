<#
.SYNOPSIS
    Automated tests of the copy logic, run against small local SQL Server databases.

.DESCRIPTION
    Builds the tool into an isolated folder and starts several workers. Each worker has its own
    databases DBSyncToolTest_Src<n> ("Tier2") and DBSyncToolTest_Dst<n> ("AxDB"), SQL login and copy
    of the program, takes the next test that is not taken yet, runs it through the command-line mode
    (dotnet DBSyncTool.dll run ...) and compares source and target row by row afterwards.
    Nothing outside these databases, logins and one backup file is touched. See Tests\README.md.

    Needs: PowerShell 7, the .NET SDK, sqlcmd, and a local SQL Server where the current Windows
    user is sysadmin (a D365FO development VM).

.EXAMPLE
    pwsh Tests\Run-Tests.ps1
    pwsh Tests\Run-Tests.ps1 -Filter '*incremental*'
    pwsh Tests\Run-Tests.ps1 -AppDir .\publish        # test an already built program

.OUTPUTS
    A PASS / FAIL line per test, Tests\out\<time>\results.json, exit code 0 (all passed) or 1.
#>
param(
    [string]$Server = 'localhost',
    [string]$Filter = '*',
    [int]$Rows = 300000,            # rows of the largest test table (at least 250,000: two read chunks)
    [string]$AppDir,                # an already built program; default: build into the output folder
    [string]$OutDir,
    [ValidateRange(1, 8)][int]$Workers = 4,   # tests running at the same time
    [switch]$KeepDatabases,         # leave the test databases and the logins in place afterwards
    # set by the script itself when it starts a worker
    [int]$Worker = 0,
    [string]$BackupFile,
    [switch]$AloneTests
)
$ErrorActionPreference = 'Stop'
if ($Worker -gt 0 -and -not $BackupFile) { throw '-Worker is internal; use -Workers <number>' }
$repo = Split-Path -Parent $PSScriptRoot
if (-not $OutDir) { $OutDir = Join-Path $PSScriptRoot ("out\" + (Get-Date -Format 'yyyyMMdd_HHmmss')) }
New-Item -ItemType Directory -Force $OutDir | Out-Null
$OutDir = (Resolve-Path $OutDir).Path.TrimEnd('\')     # a backslash before the closing quote would break the workers' arguments
Import-Module (Join-Path $PSScriptRoot 'TestLib.psm1') -Force

# ---- program under test ----
if (-not $AppDir) {
    $AppDir = Join-Path $OutDir 'app'
    Write-Host "Building into $AppDir ..."
    $build = & dotnet build (Join-Path $repo 'DBSyncTool\DBSyncTool.csproj') -c Debug -o $AppDir -nologo -v q 2>&1
    if ($LASTEXITCODE -ne 0) { $build | Select-Object -Last 20 | ForEach-Object { Write-Host $_ }; throw 'Build failed' }
}
$AppDir = (Resolve-Path $AppDir).Path.TrimEnd('\')
if (-not (Test-Path (Join-Path $AppDir 'DBSyncTool.dll'))) { throw "DBSyncTool.dll not found in $AppDir" }

$ctx = Initialize-TestContext -Server $Server -AppDir $AppDir -OutDir $OutDir -Rows $Rows -Worker $Worker
$ctx.BackupFile = $BackupFile

$base = $ctx.BaseRecId
$script:SourceDirty = $true      # the databases do not exist yet
$tests = [System.Collections.Generic.List[object]]::new()
function Test([string]$Name, [scriptblock]$Body, [switch]$Alone) {
    # -Alone: the test has to catch a moment of a running copy; it runs after the others, with nothing beside it.
    $tests.Add([pscustomobject]@{ Name = $Name; Body = $Body; Alone = [bool]$Alone; Number = $tests.Count + 1 })
}
function Skip([string]$Why) { throw "SKIP: $Why" }

function Use-Fresh {
    # Identical source and target. The source is only rebuilt when a test changed it.
    if ($script:SourceDirty) { Reset-TestDatabase Both; $script:SourceDirty = $false } else { Reset-TestDatabase Target }
}
function Use-Synced {
    # Fresh databases plus one run, so saved values (timestamps, MaxRecId) exist.
    param([hashtable]$Set = @{})
    Use-Fresh; Set-TestConfig -Set $Set
    $r = Invoke-Tool @('run') 'arrange'
    Assert-RunOk $r
}
function Make-TargetDiffer {
    Invoke-TargetSql @"
DELETE FROM ZZLARGE WHERE RECID % 10 = 0;
UPDATE ZZLARGE SET NAME = 'stale', RECVERSION = RECVERSION + 1000 WHERE RECID % 10 = 1;
DELETE FROM ZZNOROWVER WHERE RECID % 4 = 0;
UPDATE ZZNOROWVER SET QTY = -1, RECVERSION = RECVERSION + 1000 WHERE RECID % 4 = 1;
DELETE FROM ZZCOLSTORE WHERE RECID % 3 = 0;
DELETE FROM ZZCHANGETRACK WHERE RECID % 2 = 0;
UPDATE ZZFKPARENT SET RECVERSION = 5 WHERE RECID % 7 = 0;
UPDATE ZZSMALL SET TXT = 'stale', RECVERSION = RECVERSION + 1 WHERE RECID % 5 = 0;
DELETE FROM ZZSYSTEMTABLE WHERE ID % 3 = 0;
"@
}

# =====================================================================================
# Command line basics
# =====================================================================================
Test 'cli: version, help, usage errors' {
    Set-TestConfig
    $r = Invoke-Tool @('version') -NoConfig -NoOut
    Assert-Equal 0 $r.ExitCode 'version exit code'
    Assert-That (($r.Console -join '') -match '^\d+\.\d+\.\d+\.\d+') "version text '$($r.Console -join '')'"
    $r = Invoke-Tool @('help') -NoConfig -NoOut
    Assert-Equal 0 $r.ExitCode 'help exit code'
    Assert-That (($r.Console -join "`n") -match 'EXIT CODES') 'help lists the exit codes'
    Assert-Equal 2 (Invoke-Tool @('frobnicate') -NoConfig -NoOut).ExitCode 'unknown command'
    Assert-Equal 2 (Invoke-Tool @('run') -NoConfig -NoOut).ExitCode 'run without --config'
    Assert-Equal 2 (Invoke-Tool @('run', '--bogus') -NoOut).ExitCode 'unknown option'
    Assert-Equal 2 (Invoke-Tool @('discover', '--index-workers', '2') -NoOut).ExitCode '--index-workers with another command'
    Assert-Equal 2 (Invoke-Tool @('rebuild-indexes', '--index-workers', '17') -NoOut).ExitCode '--index-workers out of range'
    $r = Invoke-Tool @('run', '--config', 'no_such_configuration') 'missing_config' -NoConfig
    Assert-Equal 2 $r.ExitCode 'missing configuration'
    Assert-Equal 'InvalidConfiguration' $r.Result.outcome 'outcome for a missing configuration'
    $r = Invoke-Tool @('list-configs') -NoConfig -NoOut
    Assert-That ($r.Console -contains 'autotest') 'list-configs shows the test configuration'
}

# =====================================================================================
# The copy routes
# =====================================================================================
Test 'first copy: no saved values, target out of date' {
    Use-Fresh; Make-TargetDiffer; Set-TestConfig
    $r = Invoke-Tool @('run') 'first_copy'
    Assert-RunOk $r
    Assert-Equal 7 $r.Result.summary.copied 'tables copied'
    foreach ($t in 'ZZLARGE', 'ZZCOLSTORE', 'ZZCHANGETRACK', 'ZZFKPARENT', 'ZZSMALL') {
        Assert-That ((Get-SavedValue $t tier2Timestamps) -match '^0x[0-9A-F]{16}$') "Tier2 timestamp saved for $t"
        Assert-That ((Get-SavedValue $t axDBTimestamps) -match '^0x[0-9A-F]{16}$') "AxDB timestamp saved for $t"
    }
    Assert-That ((Get-SavedValue ZZNOROWVER maxTransferredRecIds) -match '^\d+$') 'MaxRecId saved for the table without SysRowVersion'
}

Test 'second run without changes: nothing to do' {
    Use-Synced
    $before = Invoke-TargetSql 'SELECT COUNT(*) FROM ZZLARGE' -Scalar
    $r = Invoke-Tool @('run') 'no_changes'
    Assert-RunOk $r
    Assert-LogContains $r '\[ZZLARGE\] Already in perfect sync' 'incremental route skips an unchanged table'
    Assert-Equal 'OptimizedIncremental' (Get-TableResult $r ZZLARGE).mode 'route of ZZLARGE'
    Assert-Equal 0 (Get-TableResult $r ZZLARGE).recordsFetched 'rows fetched for an unchanged table'
    Assert-Equal $before (Invoke-TargetSql 'SELECT COUNT(*) FROM ZZLARGE' -Scalar) 'row count unchanged'
}

Test 'incremental: changes in the source and in the target' {
    Use-Synced
    $script:SourceDirty = $true
    $max = $base + $Rows
    Invoke-SourceSql @"
UPDATE ZZLARGE SET NAME = 'changed in source', RECVERSION = RECVERSION + 1 WHERE RECID % 1000 = 1;
DELETE FROM ZZLARGE WHERE RECID % 1000 = 2;
INSERT ZZLARGE (RECID, RECVERSION, PARTITION, DATAAREAID, NAME, AMOUNT, MODIFIEDDATETIME, CREATEDDATETIME)
SELECT $max + v.n, 1, 5637144576, 'usmf', CONCAT('New ', v.n), v.n, '2026-02-01', '2026-02-01' FROM (SELECT TOP 30 ROW_NUMBER() OVER (ORDER BY (SELECT NULL)) AS n FROM sys.all_objects) v;
UPDATE ZZNOROWVER SET QTY = QTY + 1, RECVERSION = RECVERSION + 1, MODIFIEDDATETIME = '2026-02-01' WHERE RECID % 500 = 1;
DELETE FROM ZZNOROWVER WHERE RECID % 500 = 2;
INSERT ZZNOROWVER SELECT $max + v.n, 1, 5637144576, 'usmf', CONCAT('N', v.n), v.n, '2026-02-01', '2026-02-01' FROM (SELECT TOP 15 ROW_NUMBER() OVER (ORDER BY (SELECT NULL)) AS n FROM sys.all_objects) v;
UPDATE ZZSMALL SET TXT = 'changed in source', RECVERSION = RECVERSION + 1 WHERE RECID % 50 = 1;
DELETE FROM ZZSYSTEMTABLE WHERE ID % 100 = 1;
UPDATE ZZCOLSTORE SET AMOUNT = AMOUNT + 1, RECVERSION = RECVERSION + 1 WHERE RECID % 2000 = 1;
"@
    Invoke-TargetSql @"
UPDATE ZZLARGE SET NAME = 'local edit', RECVERSION = RECVERSION + 1000 WHERE RECID % 1000 = 3;
DELETE FROM ZZLARGE WHERE RECID % 1000 = 4;
INSERT ZZLARGE (RECID, RECVERSION, PARTITION, DATAAREAID, NAME, AMOUNT, MODIFIEDDATETIME, CREATEDDATETIME)
SELECT $base + 900000000 + v.n, 1, 5637144576, 'usmf', CONCAT('Junk ', v.n), v.n, '2026-02-01', '2026-02-01' FROM (SELECT TOP 20 ROW_NUMBER() OVER (ORDER BY (SELECT NULL)) AS n FROM sys.all_objects) v;
UPDATE ZZNOROWVER SET QTY = -5, RECVERSION = RECVERSION + 1000 WHERE RECID % 500 = 3;
DELETE FROM ZZNOROWVER WHERE RECID % 500 = 4;
UPDATE ZZCOLSTORE SET AMOUNT = -1, RECVERSION = RECVERSION + 1000 WHERE RECID % 2000 = 3;
DELETE FROM ZZCOLSTORE WHERE RECID % 2000 = 4;
"@
    $r = Invoke-Tool @('run') 'incremental'
    Assert-RunOk $r
    $large = Get-TableResult $r ZZLARGE
    Assert-Equal 'OptimizedIncremental' $large.mode 'route of ZZLARGE'
    Assert-That ($large.changes.tier2Changed -ge ($Rows / 1000)) "Tier2 changes detected ($($large.changes.tier2Changed))"
    Assert-That ($large.changes.axDbChanged -ge ($Rows / 1000)) "AxDB changes detected ($($large.changes.axDbChanged))"
    Assert-Equal 'OptimizedIncremental' (Get-TableResult $r ZZCOLSTORE).mode 'route of the columnstore table'
}

Test 'incremental: missing rows that have no SysRowVersion value in the source' {
    # In D365 SYSROWVERSION is a NULLABLE rowversion column, and on a Tier2 (Azure SQL) the rows
    # that were not written since the column was added to their table have no value. A local SQL
    # Server fills existing rows when such a column is added, so the state is built with a plain
    # binary column instead - the tool only reads it. One row in ten carries a value, as if it
    # had been written since (values well below the database's own rowversion counter).
    Use-Fresh; Set-TestConfig
    $script:SourceDirty = $true
    Invoke-SourceSql 'ALTER TABLE ZZSMALL DROP COLUMN SYSROWVERSION; ALTER TABLE ZZSMALL ADD SYSROWVERSION varbinary(8) NULL;'
    Invoke-SourceSql 'UPDATE ZZSMALL SET SYSROWVERSION = CAST(CAST(100 + RECID % 1000 AS bigint) AS binary(8)) WHERE RECID % 10 = 0'
    Assert-Equal 450 (Invoke-SourceSql 'SELECT COUNT(*) FROM ZZSMALL WHERE SYSROWVERSION IS NULL' -Scalar) 'source rows without a SysRowVersion value'
    $r = Invoke-Tool @('run', '--tables', 'ZZSMALL') 'nullrv_first'
    Assert-RunOk $r -Tables ZZSMALL
    Assert-That ((Get-SavedValue ZZSMALL tier2Timestamps) -match '^0x[0-9A-F]{16}$') 'Tier2 timestamp saved (the table goes incremental next time)'

    # Rows go missing in the target: 50 that have a value in the source, 100 that have none
    Invoke-TargetSql 'DELETE FROM ZZSMALL WHERE RECID % 10 IN (0, 3, 4)'
    $r = Invoke-Tool @('run', '--tables', 'ZZSMALL') 'nullrv_missing'
    Assert-RunOk $r -Tables ZZSMALL
    Assert-Equal 'OptimizedIncremental' (Get-TableResult $r ZZSMALL).mode 'route'
    Assert-Equal 150 (Get-TableResult $r ZZSMALL).recordsFetched 'rows inserted: 50 by the timestamp query + 100 by RecId'
    Assert-LogContains $r '\[ZZSMALL\] 100 missing rows not returned by the timestamp query .*: 100 fetched by RecId' 'the rows without a value are read by RecId'

    # Only rows without a value missing: no timestamp query at all (it could only return rows the target already has)
    Invoke-TargetSql 'DELETE FROM ZZSMALL WHERE RECID % 10 = 7'
    $r = Invoke-Tool @('run', '--tables', 'ZZSMALL') 'nullrv_only'
    Assert-RunOk $r -Tables ZZSMALL
    Assert-LogContains $r '\[ZZSMALL\] None of the missing rows has a SysRowVersion value' 'timestamp query skipped'
    Assert-Equal 50 (Get-TableResult $r ZZSMALL).recordsFetched 'rows inserted by RecId'

    $r = Invoke-Tool @('run', '--tables', 'ZZSMALL') 'nullrv_done'
    Assert-RunOk $r -Tables ZZSMALL
    Assert-LogContains $r '\[ZZSMALL\] Already in perfect sync' 'nothing is reported missing any more'
}

Test 'table without SysRowVersion: first copy is streamed, later runs write only the changes' {
    Use-Fresh; Make-TargetDiffer; Set-TestConfig
    $r = Invoke-Tool @('run', '--tables', 'ZZNOROWVER') 'norowver_first'
    Assert-RunOk $r -Tables ZZNOROWVER
    if ($Rows / 5 -ge 50000) { Assert-That ((Get-TableResult $r ZZNOROWVER).strategy -match 'STREAM') 'a first copy of 50,000+ rows is streamed' }
    $script:SourceDirty = $true
    Invoke-SourceSql "UPDATE ZZNOROWVER SET QTY = QTY + 1, RECVERSION = RECVERSION + 1, MODIFIEDDATETIME = '2026-02-01' WHERE RECID IN ($($base + 10), $($base + 20), $($base + 30)); DELETE FROM ZZNOROWVER WHERE RECID = $($base + 40);"
    $r = Invoke-Tool @('run', '--tables', 'ZZNOROWVER') 'norowver_second'
    Assert-RunOk $r -Tables ZZNOROWVER
    $t = Get-TableResult $r ZZNOROWVER
    Assert-That ($t.strategy -notmatch 'STREAM') "a table that was copied before is not reloaded in full (strategy: $($t.strategy))"
    Assert-Equal 'StandardDelta' $t.mode 'route of the second run'
    Assert-Equal 3 $t.comparison.modified 'modified rows found by the delta comparison'
    Assert-Equal 1 $t.comparison.deletedFromAxDb 'deleted rows found by the delta comparison'
}
Test 'comparison first: a table copied before fetches only its changed rows' {
    Use-Synced
    $script:SourceDirty = $true
    $max = $base + [long]($Rows / 5)
    Invoke-SourceSql @"
UPDATE ZZNOROWVER SET QTY = QTY + 1, RECVERSION = RECVERSION + 1, MODIFIEDDATETIME = '2026-02-01' WHERE RECID IN ($($base + 10), $($base + 20), $($base + 30), $($base + 40), $($base + 50));
DELETE FROM ZZNOROWVER WHERE RECID = $($base + 60);
INSERT ZZNOROWVER SELECT $max + v.n, 1, 5637144576, 'usmf', CONCAT('N', v.n), v.n, '2026-02-01', '2026-02-01' FROM (SELECT TOP 2 ROW_NUMBER() OVER (ORDER BY (SELECT NULL)) AS n FROM sys.all_objects) v;
"@
    Invoke-TargetSql @"
UPDATE ZZNOROWVER SET QTY = -5, RECVERSION = RECVERSION + 1000 WHERE RECID IN ($($base + 70), $($base + 80), $($base + 90));
DELETE FROM ZZNOROWVER WHERE RECID IN ($($base + 100), $($base + 110));
INSERT ZZNOROWVER SELECT $base + 900000000, 1, 5637144576, 'usmf', 'JUNK', 1, '2026-02-01', '2026-02-01';
"@
    $r = Invoke-Tool @('run', '--tables', 'ZZNOROWVER') 'delta_first'
    Assert-RunOk $r -Tables ZZNOROWVER
    Assert-LogContains $r '\[ZZNOROWVER\] Comparison first' 'the comparison-first route was taken'
    $t = Get-TableResult $r ZZNOROWVER
    Assert-Equal 8 $t.comparison.modified 'modified rows (5 changed in the source, 3 edited in the target)'
    Assert-Equal 4 $t.comparison.newInTier2 'new rows (2 new in the source, 2 deleted in the target)'
    Assert-Equal 2 $t.comparison.deletedFromAxDb 'rows to delete (1 deleted in the source, 1 junk row in the target)'
    Assert-Equal 12 $t.recordsFetched 'only the modified and new rows were fetched in full'
    Assert-That ((Get-SavedValue ZZNOROWVER maxTransferredRecIds) -eq "$($max + 2)") 'MaxRecId saved from the comparison data'

    # nothing changed: nothing is fetched or written
    $r = Invoke-Tool @('run', '--tables', 'ZZNOROWVER') 'delta_first_unchanged'
    Assert-RunOk $r -Tables ZZNOROWVER
    Assert-LogContains $r 'ZZNOROWVER: All records unchanged' 'unchanged table'
    Assert-Equal 0 (Get-TableResult $r ZZNOROWVER).recordsFetched 'rows fetched for an unchanged table'
}

Test 'comparison first: too many changes fall back to the full reload' {
    Use-Synced
    Invoke-TargetSql 'UPDATE ZZNOROWVER SET QTY = -5, RECVERSION = RECVERSION + 1000 WHERE RECID % 5 < 3'
    $r = Invoke-Tool @('run', '--tables', 'ZZNOROWVER') 'delta_first_fallback'
    Assert-RunOk $r -Tables ZZNOROWVER
    Assert-LogContains $r '\[ZZNOROWVER\] Comparison first: .*% changed >= threshold' 'the threshold sends the table to the full route'
    Assert-LogContains $r 'ZZNOROWVER: Change percentage .* switching to TRUNCATE mode' 'the full route reloads the table'
}

Test 'comparison first: SQL strategy that selects * from its own table' {
    Use-Fresh
    $script:SourceDirty = $true
    $limit = [long]($Rows / 6)
    Invoke-TargetSql 'TRUNCATE TABLE ZZNOROWVER'
    Set-TestConfig -Set @{ strategyOverrides = "ZZNOROWVER|sql:SELECT * FROM ZZNOROWVER WHERE QTY <= $limit" }
    $r = Invoke-Tool @('run', '--tables', 'ZZNOROWVER') 'delta_sql_first'
    Assert-Equal 0 $r.ExitCode 'exit code of the first copy'
    Assert-Synced -Tables ZZNOROWVER -SourceFilter "QTY <= $limit"
    Invoke-SourceSql "UPDATE ZZNOROWVER SET CODE = CONCAT(CODE, 'x'), RECVERSION = RECVERSION + 1, MODIFIEDDATETIME = '2026-02-01' WHERE RECID % 1000 = 5; DELETE FROM ZZNOROWVER WHERE RECID % 1000 = 6;"
    $r = Invoke-Tool @('run', '--tables', 'ZZNOROWVER') 'delta_sql_second'
    Assert-Equal 0 $r.ExitCode 'exit code of the second run'
    Assert-LogContains $r '\[ZZNOROWVER\] Comparison first' 'the comparison-first route was taken for the SQL strategy'
    Assert-That ((Get-TableResult $r ZZNOROWVER).recordsFetched -lt 200) "only changed rows fetched ($((Get-TableResult $r ZZNOROWVER).recordsFetched))"
    Assert-Synced -Tables ZZNOROWVER -SourceFilter "QTY <= $limit"
    Assert-Clean
}
Test 'incremental: change above the threshold switches to TRUNCATE' {
    Use-Synced
    Invoke-TargetSql 'UPDATE ZZLARGE SET RECVERSION = RECVERSION + 1000 WHERE RECID % 5 < 3'
    $r = Invoke-Tool @('run') 'threshold'
    Assert-RunOk $r
    Assert-LogContains $r '\[ZZLARGE\] Using TRUNCATE mode' '60% changed rows'
    Assert-Equal 'OptimizedTruncate' (Get-TableResult $r ZZLARGE).mode 'route of ZZLARGE'
}

Test 'truncate: -truncate flag, Force truncate mode, -notruncate' {
    Use-Synced; Make-TargetDiffer
    Set-TestConfig -KeepSavedValues -Set @{ strategyOverrides = 'ZZLARGE -truncate' }
    $r = Invoke-Tool @('run') 'truncate_flag'
    Assert-RunOk $r
    Assert-That ((Get-TableResult $r ZZLARGE).strategy -match '\bTRUNC\b') '-truncate shown in the strategy'

    Make-TargetDiffer
    Set-TestConfig -KeepSavedValues -Set @{ truncateAllTables = $true; strategyOverrides = 'ZZSMALL -notruncate' }
    $r = Invoke-Tool @('run') 'force_truncate'
    Assert-RunOk $r
    Assert-That ((Get-TableResult $r ZZSMALL).strategy -match 'NO-TRUNC') '-notruncate exempts the table'
    Assert-That ((Get-TableResult $r ZZNOROWVER).strategy -match '\bTRUNC\b') 'Force truncate mode applies to the other tables'
    Assert-Equal 'OptimizedIncremental' (Get-TableResult $r ZZSMALL).mode 'the exempt table keeps its normal route'
}

Test 'partial copy: newest N rows' {
    Use-Fresh
    $script:SourceDirty = $true
    Invoke-TargetSql 'TRUNCATE TABLE ZZLARGE'
    Set-TestConfig -Set @{ strategyOverrides = 'ZZLARGE|100000' }
    $r = Invoke-Tool @('run', '--tables', 'ZZLARGE') 'partial_first'
    Assert-Equal 0 $r.ExitCode 'exit code'
    Assert-Synced -Tables ZZLARGE -SourceFilter "RECID > $($base + $Rows - 100000)"
    # the window moves: 10 new rows, plus changes inside and outside the window
    Invoke-SourceSql @"
INSERT ZZLARGE (RECID, RECVERSION, PARTITION, DATAAREAID, NAME, AMOUNT, MODIFIEDDATETIME, CREATEDDATETIME)
SELECT $($base + $Rows) + v.n, 1, 5637144576, 'usmf', CONCAT('New ', v.n), v.n, '2026-02-01', '2026-02-01' FROM (SELECT TOP 10 ROW_NUMBER() OVER (ORDER BY (SELECT NULL)) AS n FROM sys.all_objects) v;
UPDATE ZZLARGE SET NAME = 'changed', RECVERSION = RECVERSION + 1 WHERE RECID % 500 = 7;
"@
    $r = Invoke-Tool @('run', '--tables', 'ZZLARGE') 'partial_second'
    Assert-Equal 0 $r.ExitCode 'exit code of the second run'
    Assert-Equal 'OptimizedIncremental' (Get-TableResult $r ZZLARGE).mode 'route of the second run'
    Assert-Synced -Tables ZZLARGE -SourceFilter "RECID > $($base + $Rows + 10 - 100000)"
    Assert-Clean
}

Test 'SQL strategy with and without @sysRowVersionFilter' {
    Use-Fresh
    $script:SourceDirty = $true
    Invoke-TargetSql 'TRUNCATE TABLE ZZLARGE; TRUNCATE TABLE ZZNOROWVER'
    Set-TestConfig -Set @{ strategyOverrides = "ZZLARGE|sql:SELECT * FROM ZZLARGE WHERE AMOUNT < 150000 AND @sysRowVersionFilter ORDER BY RecId DESC`r`nZZNOROWVER|sql:SELECT * FROM ZZNOROWVER WHERE QTY <= 1000" }
    $r = Invoke-Tool @('run', '--tables', 'ZZLARGE,ZZNOROWVER') 'sql_first'
    Assert-Equal 0 $r.ExitCode 'exit code'
    Assert-Synced -Tables ZZLARGE -SourceFilter 'AMOUNT < 150000'
    Assert-Synced -Tables ZZNOROWVER -SourceFilter 'QTY <= 1000'
    Invoke-SourceSql "UPDATE ZZLARGE SET NAME = 'changed', RECVERSION = RECVERSION + 1 WHERE RECID % 300 = 5; DELETE FROM ZZLARGE WHERE RECID % 300 = 6; UPDATE ZZNOROWVER SET CODE = CONCAT(CODE, 'x'), RECVERSION = RECVERSION + 1, MODIFIEDDATETIME = '2026-02-01' WHERE RECID % 100 = 5;"
    $r = Invoke-Tool @('run', '--tables', 'ZZLARGE,ZZNOROWVER') 'sql_second'
    Assert-Equal 0 $r.ExitCode 'exit code of the second run'
    Assert-Equal 'OptimizedIncremental' (Get-TableResult $r ZZLARGE).mode 'SQL strategy with the placeholder runs incrementally'
    Assert-Synced -Tables ZZLARGE -SourceFilter 'AMOUNT < 150000'
    Assert-Synced -Tables ZZNOROWVER -SourceFilter 'QTY <= 1000'
    Assert-Clean
}

Test 'system tables: full copy, missing table, different columns' {
    Use-Synced
    $script:SourceDirty = $true
    Invoke-SourceSql "DELETE FROM ZZSYSTEMTABLE WHERE ID % 50 = 1; UPDATE ZZSYSTEMTABLE SET NAME = 'changed' WHERE ID % 50 = 2;"
    Invoke-TargetSql 'DELETE FROM ZZSYSTEMTABLE WHERE ID % 3 = 0'
    $r = Invoke-Tool @('run', '--tables', 'ZZSYSTEMTABLE') 'system'
    Assert-RunOk $r -Tables ZZSYSTEMTABLE
    Assert-Equal 'System' (Get-TableResult $r ZZSYSTEMTABLE).mode 'route'

    # listed, present in the source, missing in the target: an error row, never created by the tool
    Invoke-SourceSql 'CREATE TABLE ZZSYSMISSING (ID int NOT NULL, NAME nvarchar(20) NOT NULL); INSERT ZZSYSMISSING VALUES (1, N''a'');'
    Set-TestConfig -KeepSavedValues -Set @{ systemTables = "ZZSYSTEMTABLE`r`nZZSYSMISSING" }
    $r = Invoke-Tool @('run', '--tables', 'ZZSYSMISSING') 'system_missing'
    Assert-Equal 1 $r.ExitCode 'exit code when the table is missing in the target'
    Assert-That ([bool](Get-TableResult $r ZZSYSMISSING).error) 'error reported for the missing table'
    Assert-That ($null -eq (Invoke-TargetSql "SELECT OBJECT_ID('dbo.ZZSYSMISSING')" -Scalar) -or (Invoke-TargetSql "SELECT OBJECT_ID('dbo.ZZSYSMISSING')" -Scalar) -is [DBNull]) 'the tool does not create tables'

    # same name, different columns: refused
    Invoke-TargetSql 'CREATE TABLE ZZSYSMISSING (ID int NOT NULL, OTHERNAME nvarchar(20) NOT NULL);'
    $r = Invoke-Tool @('run', '--tables', 'ZZSYSMISSING') 'system_schema'
    Assert-Equal 1 $r.ExitCode 'exit code when the columns differ'
    Assert-That ((Get-TableResult $r ZZSYSMISSING).error -match 'OTHERNAME|NAME') 'the differing columns are named'
}

# =====================================================================================
# Metadata tables: copied together, then the schema follows the new table IDs
# =====================================================================================
$metadataConfig = @{ tablesToInclude = "ZZ*`r`nSQLDICTIONARY"; copyMetadataTables = $true }

function Use-DifferentTableIds {
    # The same tables have other IDs in the source: ZZLARGE and ZZSMALL swapped, ZZNOROWVER without a sequence
    # in the target, ZZEMPTY with an ID below 100. ZZDEVONLY exists only in the target.
    Use-Fresh
    $script:SourceDirty = $true
    $both = @"
CREATE TABLE ZZEMPTY (RECID bigint NOT NULL, TXT nvarchar(10) NOT NULL CONSTRAINT ZZEMPTY_TXT DEFAULT (''), CONSTRAINT I_90007RECID PRIMARY KEY (RECID));
INSERT SQLDICTIONARY VALUES (90007, 0, 'ZZEMPTY', 'ZZEMPTY'), (90007, 1, 'RECID', 'RECID'), (90007, 2, 'TXT', 'TXT');
CREATE TABLE TABLEIDTABLE (ID int NOT NULL, NAME nvarchar(40) NOT NULL);
INSERT TABLEIDTABLE SELECT TABLEID, NAME FROM SQLDICTIONARY WHERE FIELDID = 0;
"@
    Invoke-SourceSql $both
    Invoke-TargetSql $both
    Invoke-SourceSql @"
UPDATE SQLDICTIONARY SET TABLEID = CASE TABLEID WHEN 90001 THEN 90006 WHEN 90006 THEN 90001 WHEN 90002 THEN 90016 ELSE 45 END WHERE TABLEID IN (90001, 90006, 90002, 90007);
DELETE TABLEIDTABLE; INSERT TABLEIDTABLE SELECT TABLEID, NAME FROM SQLDICTIONARY WHERE FIELDID = 0;
"@
    Invoke-TargetSql @"
CREATE SEQUENCE SEQ_90007 AS bigint START WITH 5637144577; CREATE SEQUENCE SEQ_90050 AS bigint START WITH 5637144577;
CREATE TABLE ZZDEVONLY (RECID bigint NOT NULL CONSTRAINT ZZDEVONLY_RECID DEFAULT (NEXT VALUE FOR [SEQ_90050]));
ALTER TABLE ZZLARGE ADD CONSTRAINT ZZLARGE_RECID DEFAULT (NEXT VALUE FOR [SEQ_90001]) FOR RECID;
ALTER TABLE ZZSMALL ADD CONSTRAINT ZZSMALL_RECID DEFAULT (NEXT VALUE FOR [SEQ_90006]) FOR RECID;
ALTER TABLE ZZNOROWVER ADD CONSTRAINT ZZNOROWVER_RECID DEFAULT (NEXT VALUE FOR [SEQ_90002]) FOR RECID;
ALTER TABLE ZZFKPARENT ADD CONSTRAINT ZZFKPARENT_RECID DEFAULT (NEXT VALUE FOR [SEQ_90005]) FOR RECID;
ALTER TABLE ZZEMPTY ADD CONSTRAINT ZZEMPTY_RECID DEFAULT (NEXT VALUE FOR [SEQ_90007]) FOR RECID;
"@
}
function Get-TargetTableId([string]$Table) { Invoke-TargetSql "SELECT TABLEID FROM SQLDICTIONARY WHERE FIELDID = 0 AND NAME = '$Table'" -Scalar }
function Get-RecIdDefault([string]$Table) { Invoke-TargetSql "SELECT definition FROM sys.default_constraints WHERE name = '$($Table)_RECID'" -Scalar }
function Get-KeyName([string]$Table) { Invoke-TargetSql "SELECT name FROM sys.key_constraints WHERE parent_object_id = OBJECT_ID('dbo.$Table')" -Scalar }
function Get-BackupStamps { @(Invoke-TestSql -Database (Get-TestContext).Target -Query "SELECT DISTINCT RIGHT(name, 15) AS stamp FROM sys.tables WHERE schema_id = SCHEMA_ID('DBSyncTool_Backup') ORDER BY stamp" | ForEach-Object { $_.stamp }) }
function Assert-MetadataUntouched {
    Assert-Equal 90006 (Get-TargetTableId ZZSMALL) 'the target keeps its own table ID'
    Assert-Equal 90006 (Invoke-TargetSql "SELECT ID FROM TABLEIDTABLE WHERE NAME = 'ZZSMALL'" -Scalar) 'the target keeps its own TABLEIDTABLE'
    Assert-Equal '(NEXT VALUE FOR [SEQ_90006])' (Get-RecIdDefault ZZSMALL) 'default untouched'
    Assert-Equal 'I_90006RECID' (Get-KeyName ZZSMALL) 'key name untouched'
    Assert-Equal 0 @(Get-BackupStamps).Count 'no backup left behind'
}
function Assert-SchemaFollowsTableIds {
    foreach ($t in @(@('ZZLARGE', '90006'), @('ZZSMALL', '90001'), @('ZZNOROWVER', '90016'), @('ZZFKPARENT', '90005'), @('ZZEMPTY', '45'))) {
        Assert-Equal $t[1] (Get-TargetTableId $t[0]) "table ID of $($t[0]) taken over from the source"
        Assert-Equal "(NEXT VALUE FOR [SEQ_$($t[1])])" (Get-RecIdDefault $t[0]) "RECID default of $($t[0])"
    }
    Assert-Equal 'I_90006RECID' (Get-KeyName ZZLARGE) 'key of ZZLARGE'
    Assert-Equal 'I_90001RECID' (Get-KeyName ZZSMALL) 'key of ZZSMALL'
    Assert-Equal 'I_045RECID' (Get-KeyName ZZEMPTY) 'key with a table ID below 100'
    Assert-Equal 'I_90005RECID' (Get-KeyName ZZFKPARENT) 'key of a table with the same ID'
    # A new record gets a number above every copied one
    foreach ($t in 'ZZLARGE', 'ZZSMALL', 'ZZNOROWVER') {
        $next = Invoke-TargetSql "DECLARE @s nvarchar(200) = (SELECT 'SELECT ' + REPLACE(REPLACE(definition, '(', ''), ')', '') FROM sys.default_constraints WHERE name = '$($t)_RECID'); EXEC (@s)" -Scalar
        Assert-That ([long]$next -gt [long](Invoke-TargetSql "SELECT MAX(RECID) FROM $t" -Scalar)) "next RECID of $t ($next) is above the highest one"
    }
    Assert-Equal 5637144576 (Get-SequenceValue SEQ_45) 'sequence created for the empty table'
}

Test 'metadata: source table IDs, schema corrected, second run changes nothing, two backups' {
    Use-DifferentTableIds
    Set-TestConfig -Set $metadataConfig
    $r = Invoke-Tool @('run') 'metadata_first'
    Assert-RunOk $r
    Assert-Synced -Tables SQLDICTIONARY, TABLEIDTABLE
    Assert-Equal 'Metadata' (Get-TableResult $r SQLDICTIONARY).mode 'route'
    Assert-SchemaFollowsTableIds
    Assert-Equal '(NEXT VALUE FOR [SEQ_90050])' (Get-RecIdDefault ZZDEVONLY) 'a table that exists only in the target is not changed'
    Assert-LogContains $r 'WARNING: 1 AxDB table\(s\) are not in the copied SQLDICTIONARY.*ZZDEVONLY'
    $first = @(Get-BackupStamps)
    Assert-Equal 1 $first.Count 'one backup'
    Assert-Equal 90006 (Invoke-TargetSql "SELECT TABLEID FROM DBSyncTool_Backup.[SQLDICTIONARY_$($first[0])] WHERE FIELDID = 0 AND NAME = 'ZZSMALL'" -Scalar) 'the backup has the own table ID'

    foreach ($run in 'second', 'third') {
        $r = Invoke-Tool @('run') "metadata_$run"
        Assert-RunOk $r
        Assert-SchemaFollowsTableIds
        Assert-LogContains $r 'RECID defaults set to the sequence of the new table ID: 0' $run
        Assert-LogContains $r 'Key names changed to the new table ID: 0' $run
    }
    $stamps = @(Get-BackupStamps)
    Assert-Equal 2 $stamps.Count 'oldest and newest backup kept'
    Assert-Equal $first[0] $stamps[0] 'the first backup is still there'
}

function Use-TargetOnlyTables {
    # Registered tables that only the target has. ZZKEEPID: ID free in the source. ZZPLAN (SQL name ZZPLAN_): ID 45 is ZZEMPTY
    # in the source, so its key blocks the key of ZZEMPTY. ZZTAKEN: ID used in TABLEIDTABLE only. ZZROOT with the child table
    # ZZCHILD (no table of its own): the source still knows both names, with other table and field IDs. ZZPARENT: ID free, but the
    # source uses the one of its child ZZNEWCHILD, and the one of its grandchild ZZGRANDCHILD as a ROOTID only.
    Use-DifferentTableIds
    $both = @"
ALTER TABLE TABLEIDTABLE ADD CONSTRAINT PK_ZZTABLEID PRIMARY KEY (NAME), CONSTRAINT UQ_ZZTABLEID UNIQUE (ID);
CREATE TABLE SYSTABLEIDTABLE (ID int NOT NULL UNIQUE, NAME nvarchar(40) NOT NULL, RECID bigint NOT NULL UNIQUE, SYSROWVERSION timestamp NOT NULL);
CREATE TABLE TABLEFIELDIDTABLE (ROOTID int NOT NULL, TABLEID int NOT NULL, ID int NOT NULL, NAME nvarchar(40) NOT NULL, RECID bigint NOT NULL UNIQUE, PRIMARY KEY (ROOTID, NAME), UNIQUE (ROOTID, ID));
CREATE TABLE SYSANCESTORSTABLE (TABLEID int NOT NULL, PARENTID int NOT NULL);
CREATE TABLE TABLEINDEXIDTABLE (TABLEID int NOT NULL, ID int NOT NULL, NAME nvarchar(40) NOT NULL, RECID bigint NOT NULL UNIQUE, UNIQUE (TABLEID, ID));
CREATE TABLE TABLEFULLTEXTIDTABLE (TABLEID int NOT NULL, ID int NOT NULL, NAME nvarchar(40) NOT NULL, RECID bigint NOT NULL UNIQUE, UNIQUE (TABLEID, ID));
CREATE TABLE TABLEMETADATATABLE (TABLEID int NOT NULL UNIQUE, TABLEGROUP int NOT NULL);
INSERT TABLEINDEXIDTABLE VALUES (90005, 1, 'IDX', 4294967296 + 90005); INSERT TABLEFULLTEXTIDTABLE VALUES (90005, 1, 'IDX', 4294967296 + 90005); INSERT TABLEMETADATATABLE VALUES (90005, 1);
"@
    # Last, after the rows are there: RECID as in D365FO
    $recIds = @"
ALTER TABLE TABLEIDTABLE ADD RECID bigint NULL; ALTER TABLE SQLDICTIONARY ADD RECID bigint NULL;
EXEC ('UPDATE TABLEIDTABLE SET RECID = ID; WITH d AS (SELECT RECID, ROW_NUMBER() OVER (ORDER BY TABLEID, FIELDID) AS n FROM SQLDICTIONARY) UPDATE d SET RECID = n;
CREATE UNIQUE INDEX UQ_ZZIDRECID ON TABLEIDTABLE (RECID); CREATE UNIQUE INDEX UQ_ZZDICTRECID ON SQLDICTIONARY (RECID)');
"@
    Invoke-SourceSql $both
    Invoke-TargetSql $both
    Invoke-SourceSql @"
INSERT TABLEIDTABLE VALUES (90072, 'ZZVIEWONLY'), (90073, 'ZZVIEWONLY2'), (90085, 'ZZROOT'), (90086, 'ZZCHILD');
INSERT SYSTABLEIDTABLE (ID, NAME, RECID) VALUES (90001, 'ZZSMALL', 500), (90085, 'ZZROOT', 501);
INSERT TABLEFIELDIDTABLE SELECT ROOTID, TABLEID, ID, NAME, ID * 4294967296 + TABLEID FROM (VALUES (90001, 90001, 1, 'TXT'), (90085, 90085, 1, 'B'), (90085, 90085, 2, 'A'), (90085, 90086, 3, 'C'), (90091, 90001, 9, 'LEFTOVER')) v (ROOTID, TABLEID, ID, NAME);
INSERT SYSANCESTORSTABLE VALUES (90001, 90001), (90085, 90085), (90086, 90086), (90086, 90085);
$recIds
"@
    Invoke-TargetSql @"
CREATE SEQUENCE SEQ_90070 AS bigint START WITH 1000; CREATE SEQUENCE SEQ_45 AS bigint START WITH 5637144576; CREATE SEQUENCE SEQ_90072 AS bigint START WITH 1000; CREATE SEQUENCE SEQ_90080 AS bigint START WITH 1000;
CREATE TABLE ZZKEEPID (RECID bigint NOT NULL CONSTRAINT ZZKEEPID_RECID DEFAULT (NEXT VALUE FOR [SEQ_90070]), CONSTRAINT I_90070RECID PRIMARY KEY (RECID));
CREATE TABLE ZZPLAN_ (RECID bigint NOT NULL CONSTRAINT ZZPLAN__RECID DEFAULT (NEXT VALUE FOR [SEQ_45]), CONSTRAINT I_045RECID PRIMARY KEY (RECID));
CREATE TABLE ZZTAKEN (RECID bigint NOT NULL CONSTRAINT ZZTAKEN_RECID DEFAULT (NEXT VALUE FOR [SEQ_90072]), CONSTRAINT I_90072RECID PRIMARY KEY (RECID));
CREATE TABLE ZZROOT (RECID bigint NOT NULL CONSTRAINT ZZROOT_RECID DEFAULT (NEXT VALUE FOR [SEQ_90080]), A int NULL, B int NULL, C int NULL, CONSTRAINT I_90080RECID PRIMARY KEY (RECID));
CREATE SEQUENCE SEQ_90090 AS bigint START WITH 1000;
CREATE TABLE ZZPARENT (RECID bigint NOT NULL CONSTRAINT ZZPARENT_RECID DEFAULT (NEXT VALUE FOR [SEQ_90090]), CONSTRAINT I_90090RECID PRIMARY KEY (RECID));
INSERT ZZKEEPID VALUES (1), (2); INSERT ZZPLAN_ VALUES (3), (6000000000000); INSERT ZZTAKEN VALUES (5); INSERT ZZROOT VALUES (6, 1, 2, 3);
INSERT SQLDICTIONARY VALUES (90070, 0, 'ZZKEEPID', 'ZZKEEPID'), (90070, 1, 'RECID', 'RECID'), (45, 0, 'ZZPLAN', 'ZZPLAN_'), (45, 1, 'RECID', 'RECID'),
    (90072, 0, 'ZZTAKEN', 'ZZTAKEN'), (90072, 1, 'RECID', 'RECID'), (90080, 0, 'ZZROOT', 'ZZROOT'), (90080, 1, 'A', 'A'), (90080, 2, 'B', 'B'), (90080, 3, 'C', 'C'), (90090, 0, 'ZZPARENT', 'ZZPARENT'), (90090, 1, 'RECID', 'RECID');
INSERT TABLEIDTABLE VALUES (90070, 'ZZKEEPID'), (45, 'ZZPLAN'), (90072, 'ZZTAKEN'), (90080, 'ZZROOT'), (90081, 'ZZCHILD'), (90090, 'ZZPARENT'), (90073, 'ZZNEWCHILD'), (90091, 'ZZGRANDCHILD');
INSERT SYSTABLEIDTABLE (ID, NAME, RECID) VALUES (90070, 'ZZKEEPID', 501), (45, 'ZZPLAN', 502);
INSERT TABLEFIELDIDTABLE SELECT ROOTID, TABLEID, ID, NAME, ID * 4294967296 + TABLEID FROM (VALUES (45, 45, 1, 'X'), (90080, 90080, 1, 'A'), (90080, 90080, 2, 'B'), (90080, 90081, 3, 'C'), (90090, 90073, 1, 'D'), (90090, 90091, 2, 'E')) v (ROOTID, TABLEID, ID, NAME);
INSERT SYSANCESTORSTABLE VALUES (90070, 90070), (45, 45), (90072, 90072), (90080, 90080), (90081, 90081), (90081, 90080), (90090, 90090), (90073, 90073), (90073, 90090), (90091, 90091), (90091, 90073), (90091, 90090);
INSERT TABLEINDEXIDTABLE VALUES (45, 1, 'IDX', 4294967296 + 45); INSERT TABLEFULLTEXTIDTABLE VALUES (45, 1, 'IDX', 4294967296 + 45); INSERT TABLEMETADATATABLE VALUES (45, 7);
$recIds
"@
}
function Get-TargetList([string]$Query) { @(Invoke-TestSql -Database (Get-TestContext).Target -Query $Query | ForEach-Object { $_.v }) -join ' ' }

Test 'metadata: target-only tables stay registered, also after a second run' {
    Use-TargetOnlyTables
    Set-TestConfig -Set $metadataConfig
    foreach ($run in 'first', 'second') {
        $r = Invoke-Tool @('run') "metadata_targetonly_$run"
        # Exit code 0: the key of ZZPLAN no longer blocks the one of ZZEMPTY
        Assert-Equal 0 $r.ExitCode "exit code of the $run run ($($r.Result.message))"
        Assert-SchemaFollowsTableIds
        foreach ($t in @(@('ZZKEEPID', 'ZZKEEPID', 90070), @('ZZPLAN', 'ZZPLAN_', 90094), @('ZZTAKEN', 'ZZTAKEN', 90095), @('ZZROOT', 'ZZROOT', 90085), @('ZZPARENT', 'ZZPARENT', 90090))) {
            Assert-Equal $t[2] (Get-TargetTableId $t[0]) "$run run: table ID of $($t[0])"
            Assert-Equal $t[2] (Invoke-TargetSql "SELECT ID FROM TABLEIDTABLE WHERE NAME = '$($t[0])'" -Scalar) "$run run: TABLEIDTABLE of $($t[0])"
            Assert-Equal "(NEXT VALUE FOR [SEQ_$($t[2])])" (Get-RecIdDefault $t[1]) "$run run: RECID default of $($t[0])"
            Assert-Equal "I_$($t[2])RECID" (Get-KeyName $t[1]) "$run run: key of $($t[0])"
        }
        Assert-Equal '3 6000000000000' (Get-TargetList 'SELECT CAST(RECID AS varchar(20)) AS v FROM ZZPLAN_ ORDER BY RECID') "$run run: the rows are still there"
        Assert-Equal '0:ZZROOT 1:A 2:B 3:C' (Get-TargetList "SELECT CONCAT(FIELDID, ':', NAME) AS v FROM SQLDICTIONARY WHERE TABLEID = 90085 ORDER BY FIELDID") "$run run: dictionary fields of ZZROOT"
        Assert-Equal '90085:1:A 90085:2:B 90086:3:C' (Get-TargetList "SELECT CONCAT(TABLEID, ':', ID, ':', NAME) AS v FROM TABLEFIELDIDTABLE WHERE ROOTID = 90085 ORDER BY ID") "$run run: one set of field IDs, the one of the target"
        Assert-Equal '90085:90085 90086:90085 90086:90086' (Get-TargetList "SELECT CONCAT(TABLEID, ':', PARENTID) AS v FROM SYSANCESTORSTABLE WHERE TABLEID IN (90085, 90086) ORDER BY TABLEID, PARENTID") "$run run: child table under the new ID of its parent"
        Assert-Equal 90086 (Invoke-TargetSql "SELECT ID FROM TABLEIDTABLE WHERE NAME = 'ZZCHILD'" -Scalar) "$run run: table ID of the child table"
        Assert-Equal '90090:90090 90092:90090 90092:90092 90092:90093 90093:90090 90093:90093' (Get-TargetList "SELECT CONCAT(TABLEID, ':', PARENTID) AS v FROM SYSANCESTORSTABLE WHERE TABLEID IN (90090, 90092, 90093) ORDER BY TABLEID, PARENTID") "$run run: child and grandchild with a new ID"
        Assert-Equal '90093:1:D 90092:2:E' (Get-TargetList "SELECT CONCAT(TABLEID, ':', ID, ':', NAME) AS v FROM TABLEFIELDIDTABLE WHERE ROOTID = 90090 ORDER BY ID") "$run run: fields of child and grandchild"
        foreach ($t in 'TABLEFIELDIDTABLE', 'TABLEINDEXIDTABLE', 'TABLEFULLTEXTIDTABLE') { Assert-Equal 0 (Invoke-TargetSql "SELECT COUNT(*) FROM $t WHERE RECID <> ID * 4294967296 + TABLEID" -Scalar) "$run run: RECID in $t as D365FO calculates it" }
        Assert-Equal 0 (Invoke-TargetSql 'SELECT COUNT(*) FROM TABLEIDTABLE WHERE RECID <> ID OR RECID IS NULL' -Scalar) "$run run: RECID in TABLEIDTABLE"
        Assert-Equal 0 (Invoke-TargetSql 'SELECT COUNT(*) FROM SQLDICTIONARY WHERE RECID IS NULL' -Scalar) "$run run: RECID in SQLDICTIONARY"
        Assert-Equal '90005:1 90094:7' (Get-TargetList "SELECT CONCAT(TABLEID, ':', TABLEGROUP) AS v FROM TABLEMETADATATABLE ORDER BY TABLEID") "$run run: TABLEMETADATATABLE"
        foreach ($t in 'TABLEINDEXIDTABLE', 'TABLEFULLTEXTIDTABLE') { Assert-Equal '90005 90094' (Get-TargetList "SELECT CAST(TABLEID AS varchar(9)) AS v FROM $t ORDER BY TABLEID") "$run run: $t" }
        Assert-Equal '45:0 90001:1 90070:1 90085:1 90094:1' (Get-TargetList "SELECT CONCAT(i.ID, ':', (SELECT COUNT(*) FROM SYSTABLEIDTABLE s WHERE s.ID = i.ID)) AS v FROM TABLEIDTABLE i WHERE i.ID IN (45, 90001, 90070, 90085, 90094) ORDER BY i.ID") "$run run: SYSTABLEIDTABLE"
        Assert-Equal 'ZZVIEWONLY' (Invoke-TargetSql 'SELECT NAME FROM TABLEIDTABLE WHERE ID = 90072' -Scalar) "$run run: the source entry with the old ID of ZZTAKEN"
        Assert-LogContains $r 'Only in AxDB, kept: ZZKEEPID \(2 rows\), table ID 90070' $run
        if ($run -eq 'first') { Assert-LogContains $r 'Only in AxDB, kept: ZZPLAN \(2 rows\), table ID 45 -> 90094' }
    }
}

Test 'metadata: an error while a target-only table is registered again changes nothing' {
    Use-TargetOnlyTables
    # A bulk copy does not fire triggers: only the restored rows do
    Invoke-TargetSql "CREATE TRIGGER ZZFAIL ON TABLEFIELDIDTABLE AFTER INSERT AS THROW 50000, 'ZZFAIL', 1"
    Set-TestConfig -Set $metadataConfig
    $r = Invoke-Tool @('run') 'metadata_targetonly_failed'
    Assert-Equal 1 $r.ExitCode 'exit code'
    Assert-That ((Get-TableResult $r SQLDICTIONARY).error -match 'No metadata table was changed: .*ZZFAIL') 'the error says what failed'
    Assert-MetadataUntouched
    Assert-Equal 45 (Get-TargetTableId ZZPLAN) 'the target-only table keeps its ID'
    Invoke-TargetSql 'DROP TRIGGER ZZFAIL'
    Assert-Equal 0 (Invoke-Tool @('run', '--failed-from', (Join-Path $r.Dir 'result.json')) 'metadata_targetonly_repair').ExitCode 'exit code of the repeated run'
    Assert-SchemaFollowsTableIds
}

Test 'metadata: target-only tables are left out with a warning when the names cannot be compared' {
    Use-DifferentTableIds
    Set-TestConfig -Set $metadataConfig
    $r = Invoke-Tool @('run') 'metadata_targetonly_incomplete'
    Assert-RunOk $r
    Assert-LogContains $r 'WARNING: Tables that exist only in AxDB are not registered again: not copied: SYSANCESTORSTABLE'

    Invoke-SourceSql 'CREATE TABLE SYSANCESTORSTABLE (TABLEID int NOT NULL, PARENTID int NOT NULL)'
    Invoke-TargetSql 'CREATE TABLE SYSANCESTORSTABLE (TABLEID int NOT NULL, PARENTID int NOT NULL); ALTER TABLE SQLDICTIONARY ALTER COLUMN SQLNAME nvarchar(128) COLLATE Latin1_General_100_CI_AS_KS NOT NULL'
    $r = Invoke-Tool @('run') 'metadata_targetonly_collation'
    Assert-Equal 0 $r.ExitCode "exit code ($($r.Result.message))"
    Assert-LogContains $r 'are not registered again: SQLDICTIONARY\.SQLNAME has the collation Latin1_General_100_CI_AS_KS, the database '
    Assert-SchemaFollowsTableIds
}

Test 'metadata off: excluded although named, older configurations keep copying' {
    Use-DifferentTableIds
    $lists = @{ tablesToInclude = '*'; systemExcludedTables = ''; systemTables2 = "SQLDICTIONARY`r`nTABLEIDTABLE"; copySystemTables2 = $true }
    Set-TestConfig -Set ($lists + @{ copyMetadataTables = $false })
    $r = Invoke-Tool @('run') 'metadata_off'
    Assert-RunOk $r
    Assert-MetadataUntouched
    Assert-That (($r.Result.warnings -join ' ') -match 'Not copied: SQLDICTIONARY, TABLEIDTABLE\..*use Copy metadata') 'the warning recommends Copy metadata'

    # A single table named in Tables to Copy
    $r = Invoke-Tool @('run', '--tables', 'ZZSMALL,TABLEIDTABLE') 'metadata_off_single'
    Assert-Equal 1 $r.ExitCode 'a requested table was not copied'
    Assert-That (($r.Result.warnings -join ' ') -match 'Not copied: TABLEIDTABLE.*use Copy metadata') 'warning for the single table'
    Assert-That (($r.Result.warnings -join ' ') -match 'TABLEIDTABLE was requested with --tables but is a metadata table') 'the reason is not that the table was not found'
    Assert-MetadataUntouched

    # Saved before the switch existed: SQLDICTIONARY excluded = it was not copied
    $lists.systemExcludedTables = 'SQL*'; Set-TestConfig -Set $lists
    Assert-RunOk (Invoke-Tool @('run') 'metadata_old_excluded')
    Assert-MetadataUntouched

    $lists.systemExcludedTables = ''; Set-TestConfig -Set $lists
    Assert-RunOk (Invoke-Tool @('run') 'metadata_old_listed')
    Assert-SchemaFollowsTableIds
}

Test 'metadata: a run limited to other tables leaves it alone, SQLDICTIONARY stands for the list' {
    Use-DifferentTableIds
    Set-TestConfig -Set $metadataConfig
    Assert-RunOk (Invoke-Tool @('run', '--tables', 'ZZSMALL') 'metadata_not_named') -Tables ZZSMALL
    Assert-MetadataUntouched
    $r = Invoke-Tool @('run', '--tables', 'SQLDICTIONARY') 'metadata_named'
    Assert-RunOk $r -Tables SQLDICTIONARY, TABLEIDTABLE
    Assert-SchemaFollowsTableIds
}

Test 'metadata: different columns need an answer before anything is copied' {
    Use-DifferentTableIds; Make-TargetDiffer
    Invoke-SourceSql 'ALTER TABLE TABLEIDTABLE ADD SOURCECOL int NULL'
    Invoke-TargetSql 'ALTER TABLE TABLEIDTABLE ADD TARGETCOL int NULL; CREATE TABLE ENUMIDTABLE (ID int NOT NULL);'
    Set-TestConfig -Set $metadataConfig
    $r = Invoke-Tool @('run') 'metadata_differs'
    Assert-Equal 3 $r.ExitCode 'exit code without the answer'
    foreach ($text in 'TABLEIDTABLE: only in Tier2, not copied: SOURCECOL', 'TABLEIDTABLE: only in AxDB, left empty: TARGETCOL', 'ENUMIDTABLE: not in Tier2') { Assert-LogContains $r $text }
    Assert-MetadataUntouched
    Assert-That (-not (Compare-TestTable ZZSMALL).Equal) 'no other table was copied either'

    $r = Invoke-Tool @('run', '--accept-metadata-differences') 'metadata_accepted'
    Assert-RunOk $r
    Assert-SchemaFollowsTableIds
    Assert-Equal 90001 (Invoke-TargetSql "SELECT ID FROM TABLEIDTABLE WHERE NAME = 'ZZSMALL'" -Scalar) 'common columns copied'
}

Test 'metadata: one table fails, all keep their own rows, --failed-from copies and corrects' {
    Use-DifferentTableIds
    Invoke-TargetSql "ALTER TABLE TABLEIDTABLE ALTER COLUMN NAME nvarchar(13) NOT NULL"
    Invoke-SourceSql "INSERT TABLEIDTABLE VALUES (1, 'LONGER THAN THE TARGET COLUMN')"
    Set-TestConfig -Set $metadataConfig
    $r = Invoke-Tool @('run') 'metadata_failed'
    Assert-Equal 1 $r.ExitCode 'exit code'
    Assert-MetadataUntouched
    Assert-Synced
    Assert-That ((Get-TableResult $r SQLDICTIONARY).error -match 'No metadata table was changed: TABLEIDTABLE') 'the error names the table that failed'

    Invoke-TargetSql "ALTER TABLE TABLEIDTABLE ALTER COLUMN NAME nvarchar(40) NOT NULL"
    $r = Invoke-Tool @('run', '--failed-from', (Join-Path $r.Dir 'result.json')) 'metadata_repair'
    Assert-RunOk $r -Tables SQLDICTIONARY, TABLEIDTABLE
    Assert-SchemaFollowsTableIds
}

Test 'metadata: program killed in the middle of the copy' {
    Use-DifferentTableIds
    Set-TestConfig -Set $metadataConfig
    # TABLEIDTABLE comes after SQLDICTIONARY: its TRUNCATE waits for this transaction
    $blocker = Open-TestTransaction $ctx.Target 'UPDATE TABLEIDTABLE SET NAME = NAME'
    try {
        $run = Start-ToolInBackground @('run', '--tables', 'SQLDICTIONARY') 'metadata_killed'
        $waiting = Wait-ForBlockedSession $blocker
        $run.Process.Kill(); $run.Process.WaitForExit()
    } finally { Close-TestTransaction $blocker }
    Assert-That $waiting 'the copy was waiting for TABLEIDTABLE when the program was killed'
    Assert-That ((Get-Content (Join-Path $run.Dir 'run.log') -Raw) -match '\[Metadata\] SQLDICTIONARY: ') 'SQLDICTIONARY was already replaced in the open transaction'
    Assert-MetadataUntouched
    Assert-RunOk (Invoke-Tool @('run') 'metadata_after_kill')
    Assert-SchemaFollowsTableIds
}

Test 'metadata: key name already used, post-transfer actions do not run' {
    Use-DifferentTableIds
    Invoke-TargetSql 'CREATE TABLE ZZOTHER (ID int NOT NULL CONSTRAINT I_045RECID PRIMARY KEY)'
    Set-TestConfig -Set ($metadataConfig + @{ executePostTransferActions = $true; executePostTransferAuto = $true; postTransferSqlScripts = 'DELETE FROM ZZSMALL' })
    $r = Invoke-Tool @('run', '--post-actions') 'metadata_key_used'
    Assert-Equal 4 $r.ExitCode 'exit code'
    Assert-That ($r.Result.message -match 'I_90007RECID -> I_045RECID') 'the message names the key'
    Assert-Equal 'I_90006RECID' (Get-KeyName ZZSMALL) 'no key was renamed'
    Assert-Equal '(NEXT VALUE FOR [SEQ_90001])' (Get-RecIdDefault ZZSMALL) 'the defaults are corrected anyway'
    Assert-Synced -Tables ZZSMALL

    # The next start finds the open correction in AxDB, also when it copies only another table
    $r = Invoke-Tool @('run', '--tables', 'ZZNOROWVER', '--post-actions') 'metadata_key_still_used'
    Assert-Equal 4 $r.ExitCode 'exit code of the next run'
    Assert-Synced -Tables ZZSMALL
    Invoke-TargetSql 'DROP TABLE ZZOTHER'
    Assert-RunOk (Invoke-Tool @('run', '--tables', 'ZZNOROWVER') 'metadata_key_free') -Tables ZZNOROWVER
    Assert-SchemaFollowsTableIds
}

Test 'metadata: sequence of a metadata table that has the same ID in both databases' {
    Use-DifferentTableIds
    foreach ($side in 'Source', 'Target') {
        & "Invoke-$($side)Sql" "ALTER TABLE TABLEIDTABLE ADD RECID bigint NULL; INSERT SQLDICTIONARY VALUES (90070, 0, 'TABLEIDTABLE', 'TABLEIDTABLE'), (90070, 1, 'RECID', 'RECID');"
    }
    Invoke-SourceSql "UPDATE TABLEIDTABLE SET RECID = $base + 500 + ID"
    Invoke-TargetSql "CREATE SEQUENCE SEQ_90070 AS bigint START WITH $($base + 1); ALTER TABLE TABLEIDTABLE ADD CONSTRAINT TABLEIDTABLE_RECID DEFAULT (NEXT VALUE FOR [SEQ_90070]) FOR RECID;"
    Set-TestConfig -Set $metadataConfig
    Assert-RunOk (Invoke-Tool @('run') 'metadata_sequence_first')
    $sequence = [long](Get-SequenceValue SEQ_90070); $highest = [long](Invoke-TargetSql 'SELECT MAX(RECID) FROM TABLEIDTABLE' -Scalar)
    Assert-Equal ($highest + 10000) $sequence 'sequence raised above the copied RECIDs'
    Assert-Equal '(NEXT VALUE FOR [SEQ_90070])' (Get-RecIdDefault TABLEIDTABLE) 'default unchanged'
    $r = Invoke-Tool @('run') 'metadata_sequence_second'
    Assert-RunOk $r
    # SQL Server takes one number per loaded row, although the rows bring their own RECID. A second raise would
    # set the same value as the first
    Assert-That ([long](Get-SequenceValue SEQ_90070) -gt $sequence) 'a sequence that is high enough is not set again'
    Assert-Equal 0 @($r.Log | Select-String 'SEQ_90070 raised').Count 'nothing raised in the second run'
}

Test 'metadata: stopped during the copy, and after it while indexes are disabled' {
    Use-DifferentTableIds
    Set-TestConfig -Set $metadataConfig
    $lock = Open-TestTransaction $ctx.Target 'UPDATE TABLEIDTABLE SET NAME = NAME'
    try {
        $run = Start-ToolInBackground @('run', '--tables', 'SQLDICTIONARY') 'metadata_stopped'
        Assert-That (Wait-ForBlockedSession $lock) 'the copy waits for TABLEIDTABLE'
        New-Item -ItemType File (Join-Path $run.Dir 'stop') | Out-Null
        $r = Complete-BackgroundTool $run 60
    } finally { Close-TestTransaction $lock }
    Assert-Equal 130 $r.ExitCode 'exit code, stopped during the copy'
    Assert-MetadataUntouched

    # ZZLARGE is loaded and waits for its indexes while the metadata tables are copied; ZZNOROWVER fails and is retried
    Invoke-TargetSql 'DELETE FROM ZZNOROWVER; ALTER TABLE ZZNOROWVER ADD EXTRACOL int NOT NULL'
    Set-TestConfig -Set ($metadataConfig + @{ truncateAllTables = $true })
    $lock = Open-TestTransaction $ctx.Target 'UPDATE TABLEIDTABLE SET NAME = NAME'; $lockLarge = $null
    try {
        $run = Start-ToolInBackground @('run', '--tables', 'ZZLARGE,ZZNOROWVER,SQLDICTIONARY', '--max-failures', '10', '--retry-failed', '1') 'metadata_stopped_rebuild'
        Assert-That (Wait-ForBlockedSession $lock) 'the copy waits for TABLEIDTABLE'
        $lockLarge = Open-TestTransaction $ctx.Target 'UPDATE TOP (1) ZZLARGE SET NAME = NAME'
        Close-TestTransaction $lock; $lock = $null
        Assert-That (Wait-ForBlockedSession $lockLarge) 'the rebuild of ZZLARGE runs'
        New-Item -ItemType File (Join-Path $run.Dir 'stop') | Out-Null
        $r = Complete-BackgroundTool $run 60
    } finally { foreach ($open in @($lock, $lockLarge)) { if ($open) { Close-TestTransaction $open } } }
    Assert-Equal 130 $r.ExitCode 'exit code, stopped during the rebuild'
    Assert-That ($r.Result.message -match 'not checked and corrected.*indexes are still disabled') "the message names the open correction: $($r.Result.message)"
    Assert-Equal 90001 (Get-TargetTableId ZZSMALL) 'the metadata tables are replaced'
    Assert-Equal 'I_90006RECID' (Get-KeyName ZZSMALL) 'no key renamed while indexes are disabled'
    Assert-Equal 1 @($r.Result.retries).Count 'the failed table was retried after the metadata copy'
    Assert-Equal 0 (Invoke-Tool @('rebuild-indexes') 'metadata_rebuild').ExitCode 'rebuild-indexes'
    Invoke-TargetSql 'ALTER TABLE ZZNOROWVER DROP COLUMN EXTRACOL'

    # The correction is still open: Discover Tables and a run without the answer must not make it
    Assert-Equal 0 (Invoke-Tool @('discover') 'metadata_open_discover').ExitCode 'discover'
    Assert-Equal 'I_90006RECID' (Get-KeyName ZZSMALL) 'discover changes nothing'
    Invoke-SourceSql 'ALTER TABLE TABLEIDTABLE ADD SOURCECOL int NULL'
    Assert-Equal 3 (Invoke-Tool @('run') 'metadata_open_declined').ExitCode 'exit code without the answer'
    Assert-Equal 'I_90006RECID' (Get-KeyName ZZSMALL) 'a run without the answer changes nothing'

    Assert-RunOk (Invoke-Tool @('run', '--tables', 'ZZNOROWVER') 'metadata_after_rebuild') -Tables ZZNOROWVER
    Assert-SchemaFollowsTableIds
}

Test 'metadata: column and table that only the copied SQLDICTIONARY knows' {
    Use-DifferentTableIds
    Invoke-SourceSql @"
ALTER TABLE ZZSMALL ADD SOURCECOL int NULL; INSERT SQLDICTIONARY VALUES (90001, 99, 'SOURCECOL', 'SOURCECOL');
CREATE TABLE ZZSOURCEONLY (RECID bigint NOT NULL); INSERT ZZSOURCEONLY VALUES (1);
INSERT SQLDICTIONARY VALUES (90060, 0, 'ZZSOURCEONLY', 'ZZSOURCEONLY'), (90060, 1, 'RECID', 'RECID');
"@
    Set-TestConfig -Set ($metadataConfig + @{ truncateAllTables = $true })
    foreach ($run in 'first', 'second') {
        $r = Invoke-Tool @('run') "metadata_physical_$run"
        Assert-Equal 0 $r.ExitCode "exit code of the $run run ($($r.Result.message))"
        Assert-Equal 0 (Invoke-TestSql -Scalar -Query "SELECT COUNT(*) FROM (SELECT RECID, TXT FROM $((Get-TestContext).Source).dbo.ZZSMALL EXCEPT SELECT RECID, TXT FROM $((Get-TestContext).Target).dbo.ZZSMALL) x") "ZZSMALL after the $run run"
    }
    Assert-LogContains $r 'ZZSOURCEONLY is in the AxDB SQLDICTIONARY but does not exist in AxDB'
}

Test 'special tables in a full reload: columnstore, change tracking, foreign key, trigger' {
    Use-Fresh; Make-TargetDiffer
    Set-TestConfig -Set @{ truncateAllTables = $true }
    $r = Invoke-Tool @('run') 'special_tables'
    Assert-RunOk $r     # includes: no disabled index or trigger, the foreign key still enabled and trusted
    Assert-Equal 7 $r.Result.summary.copied 'tables copied'
    $trusted = Invoke-TargetSql "SELECT COUNT(*) FROM sys.foreign_keys WHERE name = 'FK_ZZFKCHILDKEEP_PARENT' AND is_disabled = 0 AND is_not_trusted = 0" -Scalar
    Assert-Equal 1 $trusted 'foreign key enabled and trusted'
    Assert-Equal 1 (Invoke-TargetSql "SELECT COUNT(*) FROM sys.change_tracking_tables WHERE object_id = OBJECT_ID('dbo.ZZCHANGETRACK')" -Scalar) 'change tracking still enabled'
    $sequence = [long](Invoke-TargetSql "SELECT CAST(current_value AS bigint) FROM sys.sequences WHERE name = 'SEQ_90001'" -Scalar)
    Assert-That ($sequence -gt ($base + $Rows)) "sequence moved above the highest RecId ($sequence)"
}

function Get-SequenceValue([string]$Name) { [long](Invoke-TargetSql "SELECT CAST(current_value AS bigint) FROM sys.sequences WHERE name = '$Name'" -Scalar) }

Test 'shared sequences are raised above the source after the last table' {
    Use-Fresh
    $script:SourceDirty = $true
    Invoke-SourceSql @'
CREATE SEQUENCE SEQ_TRANSID AS bigint START WITH 5000; CREATE SEQUENCE SEQ_DBLOG AS int START WITH 100;
CREATE SEQUENCE SEQ_SESSIONS AS int START WITH 700; CREATE SEQUENCE WORKFLOWTRACKINGTABLESEQUENCE AS bigint START WITH 670000000533603853;
CREATE SEQUENCE ZZSEQ_NOROOM AS bigint START WITH 3000000000; CREATE SEQUENCE ZZSEQ_SOURCEONLY AS bigint START WITH 9; CREATE SEQUENCE SEQ_12345 AS bigint START WITH 9000;
'@
    Invoke-TargetSql @'
CREATE SEQUENCE SEQ_TRANSID AS bigint START WITH 100; CREATE SEQUENCE SEQ_DBLOG AS int START WITH 5000;
CREATE SEQUENCE SEQ_SESSIONS AS int START WITH 700; CREATE SEQUENCE WORKFLOWTRACKINGTABLESEQUENCE AS bigint START WITH 1;
CREATE SEQUENCE ZZSEQ_NOROOM AS int START WITH 8; CREATE SEQUENCE ZZSEQ_TARGETONLY AS bigint START WITH 9; CREATE SEQUENCE SEQ_12345 AS bigint START WITH 5;
'@
    $expected = [ordered]@{
        SEQ_TRANSID = 5001; WORKFLOWTRACKINGTABLESEQUENCE = 670000000533603854   # lower than the source
        SEQ_SESSIONS = 701            # equal: the next number is the same one
        SEQ_DBLOG = 5000              # higher: never lowered
        ZZSEQ_NOROOM = 8              # int, the source value is above its maximum
        ZZSEQ_TARGETONLY = 9; SEQ_12345 = 5   # not in the source; a record ID sequence
    }
    Set-TestConfig
    foreach ($run in 'first', 'second') {
        $r = Invoke-Tool @('run', '--tables', 'ZZSMALL') "shared_sequences_$run"
        Assert-RunOk $r -Tables ZZSMALL
        foreach ($name in $expected.Keys) { Assert-Equal $expected[$name] (Get-SequenceValue $name) "$name after the $run run" }
        Assert-LogContains $r 'WARNING: ZZSEQ_NOROOM is too low' 'the sequence without room'
    }
}

Test 'shared sequences: failed table, failed raise, source login without the permission' {
    Use-Fresh
    $script:SourceDirty = $true
    Invoke-SourceSql 'CREATE SEQUENCE SEQ_TRANSID AS bigint START WITH 5000; CREATE SEQUENCE SEQ_DBLOG AS bigint START WITH 6000'
    Invoke-TargetSql 'CREATE SEQUENCE SEQ_TRANSID AS bigint START WITH 100; CREATE SEQUENCE SEQ_DBLOG AS bigint START WITH 100'

    # a reader as in README.md, without VIEW DEFINITION, sees no sequence: a warning, not a silent success
    Invoke-SourceSql "ALTER ROLE db_owner DROP MEMBER [$($ctx.Login)]; ALTER ROLE db_datareader ADD MEMBER [$($ctx.Login)]; GRANT VIEW DATABASE PERFORMANCE STATE TO [$($ctx.Login)]"
    Set-TestConfig
    $r = Invoke-Tool @('run', '--tables', 'ZZSMALL') 'sequences_not_visible'
    Assert-RunOk $r -Tables ZZSMALL
    Assert-LogContains $r 'WARNING: The login sees no shared sequences.*SEQ_DBLOG, SEQ_TRANSID' 'the missing permission'
    Assert-Equal 100 (Get-SequenceValue SEQ_TRANSID) 'SEQ_TRANSID without a source value'
    Invoke-SourceSql "GRANT VIEW DEFINITION TO [$($ctx.Login)]"

    # one sequence cannot be raised: the other one is, the indexes are rebuilt, no post-transfer action, exit code 4
    Invoke-TargetSql "CREATE TRIGGER REFUSE_TRANSID ON DATABASE FOR ALTER_SEQUENCE AS IF EVENTDATA().value('(/EVENT_INSTANCE/ObjectName)[1]', 'sysname') = 'SEQ_TRANSID' THROW 50001, 'refused by the test', 1;"
    Set-TestConfig -Set @{ truncateAllTables = $true; executePostTransferActions = $true; executePostTransferAuto = $true; postTransferSqlScripts = "UPDATE ZZSMALL SET TXT = 'post-transfer' WHERE RECID = $($base + 1)" }
    $r = Invoke-Tool @('run', '--tables', 'ZZLARGE,ZZSMALL', '--post-actions') 'sequence_refused'
    Assert-Equal 4 $r.ExitCode 'exit code when a sequence cannot be raised'
    Assert-That ($r.Result.message -like '*SEQ_TRANSID: *refused by the test*') "the error names the sequence: $($r.Result.message)"
    Assert-Equal 6001 (Get-SequenceValue SEQ_DBLOG) 'the other sequence is raised'
    Assert-LogContains $r 'Rebuilt \d+ index\(es\) after the load' 'the indexes are rebuilt all the same'
    Assert-Equal 0 (Invoke-TargetSql "SELECT COUNT(*) FROM ZZSMALL WHERE TXT = 'post-transfer'" -Scalar) 'no post-transfer action'
    Assert-Clean

    # a run with a failed table raises them too, and keeps its exit code
    Invoke-TargetSql 'DROP TRIGGER REFUSE_TRANSID ON DATABASE; DELETE FROM ZZNOROWVER; ALTER TABLE ZZNOROWVER ADD EXTRACOL int NOT NULL;'
    Set-TestConfig
    $r = Invoke-Tool @('run', '--tables', 'ZZNOROWVER,ZZSMALL', '--max-failures', '10') 'sequences_failed_table'
    Assert-Equal 1 $r.ExitCode 'exit code with a failed table'
    Assert-Equal 5001 (Get-SequenceValue SEQ_TRANSID) 'SEQ_TRANSID after a run with a failed table'
}

Test 'shared sequences: source lost after the last table' {
    Use-Fresh
    $script:SourceDirty = $true
    Invoke-SourceSql 'CREATE SEQUENCE SEQ_TRANSID AS bigint START WITH 5000'; Invoke-TargetSql 'CREATE SEQUENCE SEQ_TRANSID AS bigint START WITH 100'
    Set-TestConfig -Set @{ truncateAllTables = $true; executePostTransferActions = $true; executePostTransferAuto = $true; postTransferSqlScripts = "UPDATE ZZSMALL SET TXT = 'post-transfer' WHERE RECID = $($base + 1)" }
    foreach ($comesBack in $false, $true) {
        $when = if ($comesBack) { 'back for the second try' } else { 'gone' }
        # ZZSMALL is read from the source, its load is held in the target until the source is offline
        $lock = Open-TestTransaction $ctx.Target 'SELECT TOP 1 RECID FROM ZZSMALL WITH (TABLOCKX, HOLDLOCK)'
        try {
            $run = Start-ToolInBackground @('run', '--tables', 'ZZSMALL', '--post-actions') "source_lost_$comesBack"
            Assert-That (Wait-ForBlockedSession $lock) 'the load of ZZSMALL waits'
            Invoke-TestSql -NonQuery -Query "ALTER DATABASE [$($ctx.Source)] SET OFFLINE WITH ROLLBACK IMMEDIATE" | Out-Null
            Close-TestTransaction $lock; $lock = $null
            if ($comesBack) {
                $logFile = Join-Path $run.Dir 'run.log'; $sw = [Diagnostics.Stopwatch]::StartNew()
                while (-not (Select-String -Path $logFile -SimpleMatch 'retrying once' -Quiet) -and $sw.Elapsed.TotalSeconds -lt 60) { Start-Sleep -Milliseconds 100 }
                Invoke-TestSql -NonQuery -Query "ALTER DATABASE [$($ctx.Source)] SET ONLINE" | Out-Null
            }
            $r = Complete-BackgroundTool $run
        } finally {
            if ($lock) { Close-TestTransaction $lock }
            Invoke-TestSql -NonQuery -Query "ALTER DATABASE [$($ctx.Source)] SET ONLINE" | Out-Null
        }
        Assert-Equal 0 $r.ExitCode "exit code, source $when"
        Assert-LogContains $r 'retrying once in 5s' "second try, source $when"
        if (-not $comesBack) { Assert-LogContains $r 'WARNING: The shared sequences could not be read' 'warning when the source is gone' }
        Assert-Equal $(if ($comesBack) { 5001 } else { 100 }) (Get-SequenceValue SEQ_TRANSID) "SEQ_TRANSID, source $when"
        Assert-Equal 1 (Invoke-TargetSql "SELECT COUNT(*) FROM ZZSMALL WHERE TXT = 'post-transfer'" -Scalar) "post-transfer action, source $when"
    }
}

# =====================================================================================
# Failures, stopping, recovery
# =====================================================================================
Test 'failed table: auto-stop, --max-failures, --retry-failed, --failed-from' {
    Use-Fresh; Make-TargetDiffer
    Invoke-TargetSql 'DELETE FROM ZZNOROWVER; ALTER TABLE ZZNOROWVER ADD EXTRACOL int NOT NULL;'
    Set-TestConfig -Set @{ parallelWorkers = 2 }
    $r = Invoke-Tool @('run') 'fail_default'
    Assert-Equal 1 $r.ExitCode 'exit code with a failed table'
    $failed = $r.Result.failedTables | Where-Object { $_.table -eq 'ZZNOROWVER' }
    Assert-That ([bool]$failed) 'the failing table is listed in failedTables'
    Assert-That ($failed.error -match 'EXTRACOL') "the SQL error is reported ($($failed.error))"
    Assert-That (@($failed.log).Count -gt 0) 'the log lines of the failed table are in result.json'
    Assert-Clean

    $r = Invoke-Tool @('run', '--max-failures', '10', '--retry-failed', '1') 'fail_continue'
    Assert-Equal 1 $r.ExitCode 'exit code with --max-failures'
    Assert-Equal 1 $r.Result.summary.failed 'only the bad table failed'
    Assert-Equal 6 $r.Result.summary.copied 'the other tables were copied'
    Assert-Equal 1 @($r.Result.retries).Count 'one retry, then no progress'
    Assert-Synced -Tables ZZLARGE, ZZCOLSTORE, ZZCHANGETRACK, ZZFKPARENT, ZZSMALL, ZZSYSTEMTABLE

    Invoke-TargetSql 'ALTER TABLE ZZNOROWVER DROP COLUMN EXTRACOL'
    $r2 = Invoke-Tool @('run', '--failed-from', (Join-Path $r.Dir 'result.json')) 'fail_resume'
    Assert-Equal 0 $r2.ExitCode 'exit code after the fix'
    Assert-Equal 'ZZNOROWVER' (@($r2.Result.tables | ForEach-Object table) -join ',') 'only the unfinished table was processed'
    Assert-Synced; Assert-Clean
}

Test 'stop file: clean stop, then a repairing run' {
    Use-Fresh; Make-TargetDiffer
    Set-TestConfig -Set @{ truncateAllTables = $true }
    # another session holds the target table, so the load waits until the stop arrives
    $lock = Open-TestTransaction $ctx.Target 'SELECT TOP 1 RECID FROM ZZLARGE WITH (TABLOCKX, HOLDLOCK)'
    try {
        $run = Start-ToolInBackground @('run', '--tables', 'ZZLARGE')
        $waiting = Wait-ForBlockedSession $lock
        Set-Content (Join-Path $run.Dir 'stop') 'stop'
        $r = Complete-BackgroundTool $run -TimeoutSeconds 120
    } finally { Close-TestTransaction $lock }
    Assert-That $waiting 'the load was waiting for the table when the stop came'
    Assert-Equal 130 $r.ExitCode 'exit code of a stopped run'
    Assert-Equal 'Cancelled' $r.Result.outcome 'outcome'
    Assert-Clean
    $r = Invoke-Tool @('run') 'after_stop'
    Assert-RunOk $r
}

Test 'indexes left disabled: run is blocked until rebuild-indexes' {
    Use-Fresh
    Set-TestConfig
    # what a killed load leaves behind: a disabled index plus its breadcrumb file ...
    Invoke-TargetSql 'ALTER INDEX I_90001NAMEIDX ON ZZLARGE DISABLE'
    $crumbs = Join-Path $ctx.AppDir 'Config\DisabledIndexes'; New-Item -ItemType Directory -Force $crumbs | Out-Null
    [ordered]@{ ConfigName = 'autotest'; TableName = 'ZZLARGE'; Database = $ctx.Target; Server = $ctx.Server; Indexes = @('I_90001NAMEIDX'); DisabledAtUtc = [DateTime]::UtcNow } |
        ConvertTo-Json | Set-Content (Join-Path $crumbs 'autotest_ZZLARGE.json') -Encoding utf8
    # ... or a disabled index carrying the marker of the streamed load
    Invoke-TargetSql "EXEC sys.sp_addextendedproperty @name = N'DBSyncTool_DisabledForLoad', @value = N'test', @level0type = N'SCHEMA', @level0name = N'dbo', @level1type = N'TABLE', @level1name = N'ZZFKPARENT', @level2type = N'INDEX', @level2name = N'I_90005OTHERIDX'; ALTER INDEX I_90005OTHERIDX ON ZZFKPARENT DISABLE;"
    $r = Invoke-Tool @('run') 'blocked'
    Assert-Equal 3 $r.ExitCode 'exit code of a blocked run'
    Assert-Equal 'Blocked' $r.Result.outcome 'outcome'
    $r = Invoke-Tool @('rebuild-indexes') 'rebuild'
    Assert-Equal 0 $r.ExitCode 'rebuild-indexes exit code'
    Assert-Clean
    Assert-That (-not (Test-Path (Join-Path $crumbs 'autotest_ZZLARGE.json'))) 'breadcrumb file removed'
    $r = Invoke-Tool @('run') 'after_rebuild'
    Assert-RunOk $r
}

Test 'rebuild-indexes: one index fails, the others are rebuilt, a second start repairs the rest' {
    Use-Fresh
    Set-TestConfig
    # left behind by killed streamed loads; I_90002RECID cannot be rebuilt because of a duplicate. Larger tables
    # come first, inside a table the unique indexes, so there is an index before and one after it
    Invoke-TargetSql 'CREATE INDEX I_90002AFTER ON ZZNOROWVER (QTY)'
    foreach ($ix in @('ZZLARGE.I_90001NAMEIDX', 'ZZNOROWVER.I_90002RECID', 'ZZNOROWVER.I_90002AFTER')) {
        $table, $index = $ix.Split('.')
        Invoke-TargetSql "EXEC sys.sp_addextendedproperty @name = N'DBSyncTool_DisabledForLoad', @value = N'test', @level0type = N'SCHEMA', @level0name = N'dbo', @level1type = N'TABLE', @level1name = N'$table', @level2type = N'INDEX', @level2name = N'$index'; ALTER INDEX $index ON $table DISABLE;"
    }
    Invoke-TargetSql "INSERT ZZNOROWVER SELECT TOP 1 RECID, RECVERSION, PARTITION, DATAAREAID, 'DUPLICATE', QTY, MODIFIEDDATETIME, CREATEDDATETIME FROM ZZNOROWVER"
    $r = Invoke-Tool @('rebuild-indexes') 'rebuild_one_fails'
    Assert-Equal 4 $r.ExitCode 'exit code when an index cannot be rebuilt'
    Assert-That ($r.Result.message -like '*1 index(es) could not be rebuilt - ZZNOROWVER.I_90002RECID:*') "the message names the failed index: $($r.Result.message)"
    $left = (Get-TargetLeftovers | ForEach-Object { "$($_.kind) $($_.name)" } | Sort-Object) -join '; '
    Assert-Equal 'disabled index ZZNOROWVER.I_90002RECID; marker left on index ZZNOROWVER.I_90002RECID' $left 'only the failed index is left, with its marker'
    $order = @($r.Log | Select-String 'done: (\S+)' | ForEach-Object { $_.Matches[0].Groups[1].Value }) -join ' '
    Assert-Equal 'ZZLARGE.I_90001NAMEIDX ZZNOROWVER.I_90002RECID ZZNOROWVER.I_90002AFTER' $order 'large table first, then the unique index although its name comes later'

    Invoke-TargetSql "DELETE ZZNOROWVER WHERE CODE = 'DUPLICATE'"
    $r = Invoke-Tool @('rebuild-indexes') 'rebuild_second_start'
    Assert-Equal 0 $r.ExitCode 'exit code after the duplicate is gone'
    Assert-Clean

    # an index disabled by somebody else (no marker, no breadcrumb file) is reported and left alone
    Invoke-TargetSql 'ALTER INDEX I_90001NAMEIDX ON ZZLARGE DISABLE'
    $r = Invoke-Tool @('rebuild-indexes') 'rebuild_not_ours'
    Assert-Equal 0 $r.ExitCode 'exit code when only an index of somebody else is disabled'
    Assert-That ($r.Result.message -like '*AxDB has 1 disabled index(es) this tool did not disable*') "the message counts it: $($r.Result.message)"
    Assert-Equal 1 (Invoke-TargetSql "SELECT CONVERT(int, is_disabled) FROM sys.indexes WHERE object_id = OBJECT_ID('ZZLARGE') AND name = 'I_90001NAMEIDX'" -Scalar) 'the index is still disabled'
}

Test 'rebuild-indexes: connection to the target lost' {
    Use-Fresh
    Set-TestConfig
    $leaveDisabled = {
        foreach ($ix in @('ZZLARGE.I_90001NAMEIDX', 'ZZNOROWVER.I_90002RECID')) {
            $table, $index = $ix.Split('.')
            Invoke-TargetSql "EXEC sys.sp_addextendedproperty @name = N'DBSyncTool_DisabledForLoad', @value = N'test', @level0type = N'SCHEMA', @level0name = N'dbo', @level1type = N'TABLE', @level1name = N'$table', @level2type = N'INDEX', @level2name = N'$index'; ALTER INDEX $index ON $table DISABLE;"
        }
    }
    # an open transaction on ZZLARGE holds its REBUILD, so the tool can be caught there
    $lockLarge = { Open-TestTransaction $ctx.Target 'UPDATE TOP (1) ZZLARGE SET NAME = NAME' }

    # lost once: the same index is tried again
    & $leaveDisabled
    $lock = & $lockLarge
    try {
        $run = Start-ToolInBackground @('rebuild-indexes') 'rebuild_lost_once'
        Assert-That (Stop-BlockedSession $lock) 'the rebuild waits for the transaction'
    } finally { Close-TestTransaction $lock }
    $r = Complete-BackgroundTool $run
    Assert-Equal 0 $r.ExitCode 'exit code after one lost connection'
    Assert-That ($r.Result.message -eq 'Rebuilt 2 index(es)') "all indexes rebuilt: $($r.Result.message)"
    Assert-Clean

    # lost again during the second attempt: that index is reported, the next one is still rebuilt
    & $leaveDisabled
    $lock = & $lockLarge
    try {
        $run = Start-ToolInBackground @('rebuild-indexes') 'rebuild_lost_twice'
        Assert-That (Stop-BlockedSession $lock) 'the rebuild waits for the transaction'
        Assert-That (Stop-BlockedSession $lock) 'the second attempt waits for the transaction'
        $r = Complete-BackgroundTool $run
    } finally { Close-TestTransaction $lock }
    Assert-Equal 4 $r.ExitCode 'exit code when the second attempt fails too'
    Assert-That ($r.Result.message -like '*1 index(es) could not be rebuilt - ZZLARGE.I_90001NAMEIDX:*') "the message names the failed index: $($r.Result.message)"
    $left = (Get-TargetLeftovers | ForEach-Object { "$($_.kind) $($_.name)" } | Sort-Object) -join '; '
    Assert-Equal 'disabled index ZZLARGE.I_90001NAMEIDX; marker left on index ZZLARGE.I_90001NAMEIDX' $left 'only the failed index is left, with its marker'

    # lost during the search after the last rebuild: everything is rebuilt, so the command succeeds.
    # The uncommitted marker is a row that this search has to read.
    $lock = & $lockLarge; $lockSearch = $null
    try {
        $run = Start-ToolInBackground @('rebuild-indexes') 'rebuild_lost_last_search'
        Assert-That (Wait-ForBlockedSession $lock) 'the rebuild waits for the transaction'
        $lockSearch = Open-TestTransaction $ctx.Target "EXEC sys.sp_addextendedproperty @name = N'DBSyncTool_DisabledForLoad', @value = N'test', @level0type = N'SCHEMA', @level0name = N'dbo', @level1type = N'TABLE', @level1name = N'ZZFKPARENT', @level2type = N'INDEX', @level2name = N'I_90005OTHERIDX'; ALTER INDEX I_90005OTHERIDX ON ZZFKPARENT DISABLE;"
        Close-TestTransaction $lock; $lock = $null
        Assert-That (Stop-BlockedSession $lockSearch) 'the last search waits for the transaction'
    } finally { foreach ($open in @($lock, $lockSearch)) { if ($open) { Close-TestTransaction $open } } }
    $r = Complete-BackgroundTool $run
    Assert-Equal 0 $r.ExitCode 'exit code when only the last search fails'
    Assert-That ($r.Result.message -eq 'Rebuilt 1 index(es)') "the message counts the rebuilt index: $($r.Result.message)"
    Assert-That ([bool]($r.Log | Select-String -SimpleMatch 'WARNING: could not check' -Quiet)) 'the log has a warning about the search'
    Assert-Clean
}

Test 'rebuild-indexes: several tables at the same time, clean stop' {
    Use-Fresh
    Set-TestConfig
    Invoke-TargetSql 'CREATE INDEX I_90001ASECOND ON ZZLARGE (RECVERSION)'
    $leaveDisabled = {
        foreach ($ix in @('ZZLARGE.I_90001NAMEIDX', 'ZZLARGE.I_90001ASECOND', 'ZZNOROWVER.I_90002RECID', 'ZZFKPARENT.I_90005OTHERIDX')) {
            $table, $index = $ix.Split('.')
            Invoke-TargetSql "EXEC sys.sp_addextendedproperty @name = N'DBSyncTool_DisabledForLoad', @value = N'test', @level0type = N'SCHEMA', @level0name = N'dbo', @level1type = N'TABLE', @level1name = N'$table', @level2type = N'INDEX', @level2name = N'$index'; ALTER INDEX $index ON $table DISABLE;"
        }
    }
    $lockLarge = { Open-TestTransaction $ctx.Target 'UPDATE TOP (1) ZZLARGE SET NAME = NAME' }

    # one table is held by a transaction: the other tables are finished meanwhile, its second index has to wait.
    # The number of workers comes from the configuration file here
    Set-TestConfig -Set @{ indexRebuildWorkers = 3 }
    & $leaveDisabled
    Invoke-TargetSql "EXEC sys.sp_addextendedproperty @name = N'DBSyncTool_IndexCompression', @value = N'PAGE', @level0type = N'SCHEMA', @level0name = N'dbo', @level1type = N'TABLE', @level1name = N'ZZFKPARENT', @level2type = N'INDEX', @level2name = N'I_90005OTHERIDX'"
    $lock = & $lockLarge
    try {
        $run = Start-ToolInBackground @('rebuild-indexes') 'rebuild_parallel'
        Assert-That (Wait-ForBlockedSession $lock) 'the rebuild of ZZLARGE waits for the transaction'
        $logFile = Join-Path $run.Dir 'run.log'; $sw = [Diagnostics.Stopwatch]::StartNew()
        while (-not (Select-String -Path $logFile -SimpleMatch '2 of 4 index(es) done' -Quiet) -and $sw.Elapsed.TotalSeconds -lt 60) { Start-Sleep -Milliseconds 100 }
        $statements = @(Select-String -Path $logFile -Pattern '\[AxDB SQL\] ALTER INDEX' | ForEach-Object Line)
    } finally { Close-TestTransaction $lock }
    $r = Complete-BackgroundTool $run
    Assert-LogContains $r '2 of 4 index\(es\) done' 'the other tables were rebuilt'
    Assert-Equal 3 $statements.Count 'rebuilds started while ZZLARGE was held, one per table'
    Assert-Equal 2 @($statements -like '*REBUILD WITH (MAXDOP = 1)*').Count 'rebuilds with one thread'
    Assert-Equal 1 @($statements -like '*ZZFKPARENT* REBUILD WITH (DATA_COMPRESSION = PAGE, MAXDOP = 1)*').Count 'one thread and the stored compression'
    Assert-Equal 0 $r.ExitCode 'exit code'
    Assert-Equal 'Rebuilt 4 index(es)' $r.Result.message 'message'
    Assert-Clean

    # stop file while two rebuilds run and one index has already failed: the two are rolled back, the failed one
    # is named. The duplicate makes ZZNOROWVER the larger of the two small tables, so it comes before ZZFKPARENT
    Set-TestConfig
    & $leaveDisabled
    Invoke-TargetSql "INSERT ZZNOROWVER SELECT TOP 1 RECID, RECVERSION, PARTITION, DATAAREAID, 'DUPLICATE', QTY, MODIFIEDDATETIME, CREATEDDATETIME FROM ZZNOROWVER"
    # known from a breadcrumb file instead of a marker: the file must survive the stop
    Invoke-TargetSql "EXEC sys.sp_dropextendedproperty @name = N'DBSyncTool_DisabledForLoad', @level0type = N'SCHEMA', @level0name = N'dbo', @level1type = N'TABLE', @level1name = N'ZZLARGE', @level2type = N'INDEX', @level2name = N'I_90001ASECOND'"
    $crumbs = Join-Path $ctx.AppDir 'Config\DisabledIndexes'; New-Item -ItemType Directory -Force $crumbs | Out-Null
    $crumb = Join-Path $crumbs 'autotest_ZZLARGE.json'
    [ordered]@{ ConfigName = 'autotest'; TableName = 'ZZLARGE'; Database = $ctx.Target; Server = $ctx.Server; Indexes = @('I_90001ASECOND'); DisabledAtUtc = [DateTime]::UtcNow } |
        ConvertTo-Json | Set-Content $crumb -Encoding utf8
    $lock = & $lockLarge; $lockParent = Open-TestTransaction $ctx.Target 'UPDATE TOP (1) ZZFKPARENT SET RECVERSION = RECVERSION'
    try {
        $run = Start-ToolInBackground @('rebuild-indexes', '--index-workers', '2') 'rebuild_stopped'
        Assert-That (Wait-ForBlockedSession $lock) 'the rebuild of ZZLARGE runs'
        Assert-That (Wait-ForBlockedSession $lockParent) 'the rebuild of ZZFKPARENT runs'
        New-Item -ItemType File (Join-Path $run.Dir 'stop') | Out-Null
        $r = Complete-BackgroundTool $run 60
    } finally { Close-TestTransaction $lock; Close-TestTransaction $lockParent }
    Assert-Equal 130 $r.ExitCode 'exit code of a stopped rebuild'
    Assert-Equal 'Cancelled' $r.Result.outcome 'outcome'
    Assert-That ($r.Result.message -like 'Stopped: Rebuilt 0 index(es), 3 left to do*1 index(es) could not be rebuilt - ZZNOROWVER.I_90002RECID:*') "message of a stopped rebuild: $($r.Result.message)"
    Assert-Equal 7 @(Get-TargetLeftovers).Count 'four disabled indexes, three of them with a marker'
    Assert-That (Test-Path $crumb) 'the breadcrumb file of ZZLARGE stays'
    Invoke-TargetSql "DELETE ZZNOROWVER WHERE CODE = 'DUPLICATE'"
    $r = Invoke-Tool @('rebuild-indexes') 'rebuild_after_stop'
    Assert-Equal 0 $r.ExitCode 'exit code of the next start'
    Assert-That (-not (Test-Path $crumb)) 'breadcrumb file removed'
    Assert-Equal 0 @($r.Log -like '*MAXDOP*').Count 'a single worker leaves the threads to the server'
    Assert-Clean
}

Test 'indexes are rebuilt after the last table, or per table when that is switched off' {
    function Get-Position($Run, [string]$Pattern) { @($Run.Log | Select-String $Pattern | ForEach-Object LineNumber) }
    $loaded = 'Completed ZZ'; $rebuild = '\[AxDB SQL\] ALTER INDEX .* REBUILD'
    # one worker: the tables are loaded one after the other. The setting is not in the file: on by default
    Use-Fresh; Make-TargetDiffer
    Set-TestConfig -Set @{ truncateAllTables = $true; parallelWorkers = 1; indexRebuildWorkers = 3 }
    $r = Invoke-Tool @('run') 'after_all_tables'
    Assert-RunOk $r
    $rebuilds = Get-Position $r $rebuild
    Assert-That ($rebuilds.Count -ge 4) "indexes of several tables rebuilt ($($rebuilds.Count))"
    Assert-That ($rebuilds[0] -gt (Get-Position $r $loaded)[-1]) 'the first rebuild starts after the last table'
    Assert-LogContains $r 'Rebuilding with 3 workers' 'the configured number of workers'

    Set-TestConfig -Set @{ truncateAllTables = $true; parallelWorkers = 1; rebuildIndexesAfterAllTables = $false }
    $r = Invoke-Tool @('run') 'after_each_table'
    Assert-RunOk $r
    Assert-That ((Get-Position $r $rebuild)[0] -lt (Get-Position $r $loaded)[-1]) 'the first rebuild does not wait for the last table'
    Assert-Equal 0 @(Get-Position $r 'Rebuilding the indexes of').Count 'nothing left for the end'

    # an index that cannot be rebuilt: its table is reported as failed, the others are finished, no post-transfer action
    Invoke-TargetSql 'TRUNCATE TABLE ZZLARGE; CREATE UNIQUE INDEX I_90001DUPLICATE ON ZZLARGE (DATAAREAID)'
    Set-TestConfig -Set @{ truncateAllTables = $true; executePostTransferActions = $true; executePostTransferAuto = $true; postTransferSqlScripts = "UPDATE ZZSMALL SET TXT = 'post-transfer' WHERE RECID = $($base + 1)" }
    $r = Invoke-Tool @('run', '--index-workers', '2', '--post-actions') 'after_all_tables_duplicate'
    Assert-Equal 1 $r.ExitCode 'exit code when an index cannot be rebuilt'
    Assert-LogContains $r 'Rebuilding with 2 workers' 'the number of workers from the command line'
    Assert-Equal 'ZZLARGE' (@($r.Result.failedTables | ForEach-Object table) -join ',') 'only the table with the duplicates failed'
    $tableError = (Get-TableResult $r ZZLARGE).error
    Assert-That ($tableError -match '(?s)I_90001DUPLICATE.*find duplicates with: SELECT') "the error names the index and the query for the duplicates: $tableError"
    Assert-Equal 0 (Invoke-TargetSql "SELECT COUNT(*) FROM ZZSMALL WHERE TXT = 'post-transfer'" -Scalar) 'no post-transfer action'
    Assert-Synced
    $left = (Get-TargetLeftovers | ForEach-Object { "$($_.kind) $($_.name)" } | Sort-Object) -join '; '
    Assert-Equal 'disabled index ZZLARGE.I_90001DUPLICATE; marker left on index ZZLARGE.I_90001DUPLICATE' $left 'only that index is left'

    # a run that fails: the tables loaded before the failure get their indexes back
    Invoke-TargetSql 'DROP INDEX I_90001DUPLICATE ON ZZLARGE; DELETE FROM ZZNOROWVER; ALTER TABLE ZZNOROWVER ADD EXTRACOL int NOT NULL;'
    Set-TestConfig -Set @{ truncateAllTables = $true; parallelWorkers = 1 }
    $r = Invoke-Tool @('run', '--max-failures', '10') 'after_all_tables_failed'
    Assert-Equal 1 $r.ExitCode 'exit code with a failed table'
    Assert-Equal 'ZZNOROWVER' (@($r.Result.failedTables | ForEach-Object table) -join ',') 'only the bad table failed'
    Assert-That ((Get-Position $r $rebuild)[-1] -gt (Get-Position $r $loaded)[-1]) 'the indexes were rebuilt after the last table'
    Assert-Clean
}

Test 'stop before and during the rebuild after the last table' {
    Use-Fresh
    $script:SourceDirty = $true
    Invoke-SourceSql 'CREATE SEQUENCE SEQ_TRANSID AS bigint START WITH 5000'; Invoke-TargetSql 'CREATE SEQUENCE SEQ_TRANSID AS bigint START WITH 100'
    Set-TestConfig -Set @{ truncateAllTables = $true }
    foreach ($during in $false, $true) {
        $when = if ($during) { 'during' } else { 'before' }
        # ZZSMALL is held until ZZLARGE is loaded
        $lock = Open-TestTransaction $ctx.Target 'SELECT TOP 1 RECID FROM ZZSMALL WITH (TABLOCKX, HOLDLOCK)'; $lockLarge = $null
        try {
            $run = Start-ToolInBackground @('run', '--tables', 'ZZLARGE,ZZSMALL') "stop_$when"
            $logFile = Join-Path $run.Dir 'run.log'; $sw = [Diagnostics.Stopwatch]::StartNew()
            while (-not ((Test-Path $logFile) -and (Select-String -Path $logFile -SimpleMatch 'Completed ZZLARGE' -Quiet)) -and $sw.Elapsed.TotalSeconds -lt 60) { Start-Sleep -Milliseconds 100 }
            Assert-That (Wait-ForBlockedSession $lock) 'the load of ZZSMALL waits'
            if ($during) {
                $lockLarge = Open-TestTransaction $ctx.Target 'UPDATE TOP (1) ZZLARGE SET NAME = NAME'
                Close-TestTransaction $lock; $lock = $null
                Assert-That (Wait-ForBlockedSession $lockLarge) 'the rebuild of ZZLARGE runs'
            }
            New-Item -ItemType File (Join-Path $run.Dir 'stop') | Out-Null
            if (-not $during) {
                # the stopped load of ZZSMALL needs its table once more, to switch the triggers on again
                while (-not (Select-String -Path $logFile -SimpleMatch 'Stop requested (stop file)' -Quiet) -and $sw.Elapsed.TotalSeconds -lt 60) { Start-Sleep -Milliseconds 100 }
                Close-TestTransaction $lock; $lock = $null
            }
            $r = Complete-BackgroundTool $run 60
        } finally { if ($lock) { Close-TestTransaction $lock }; if ($lockLarge) { Close-TestTransaction $lockLarge } }
        Assert-Equal 130 $r.ExitCode "exit code, stopped $when the rebuild"
        Assert-Equal 5001 (Get-SequenceValue SEQ_TRANSID) "shared sequence raised for the loaded table, stopped $when the rebuild"
        Assert-That ($r.Result.message -like '*indexes are still disabled - run rebuild-indexes') "message, stopped $when the rebuild: $($r.Result.message)"
        Assert-Equal 'Inserted' (Get-TableResult $r ZZLARGE).status 'ZZLARGE is loaded and is not loaded again'
        Assert-Equal 4 @(Get-TargetLeftovers).Count 'both indexes of ZZLARGE disabled, with their marker'
        Assert-Equal 3 (Invoke-Tool @('run') "blocked_after_stop_$when").ExitCode 'the next run is blocked'
        Assert-Equal 0 (Invoke-Tool @('rebuild-indexes') "rebuild_after_stop_$when").ExitCode 'rebuild-indexes finishes the work'
        Assert-Clean
    }
}

Test 'compressed indexes keep their compression after a large load' {
    function Assert-Compression([string]$When) {
        $found = Invoke-TargetSql "SELECT STRING_AGG(CONCAT(i.name COLLATE DATABASE_DEFAULT, '=', p.data_compression_desc COLLATE DATABASE_DEFAULT), ' ') WITHIN GROUP (ORDER BY i.name) FROM sys.indexes i JOIN sys.partitions p ON p.object_id = i.object_id AND p.index_id = i.index_id WHERE i.object_id = OBJECT_ID('ZZLARGE') AND i.name IN ('I_90001NAMEIDX', 'dboZZLARGESYSROWVERSION')" -Scalar
        Assert-Equal 'dboZZLARGESYSROWVERSION=ROW I_90001NAMEIDX=PAGE' $found "index compression $When"
        Assert-Equal 0 (Invoke-TargetSql "SELECT COUNT(*) FROM sys.extended_properties WHERE name = N'DBSyncTool_IndexCompression'" -Scalar) "stored compression removed $When"
    }
    Use-Fresh
    Invoke-TargetSql 'ALTER INDEX I_90001NAMEIDX ON ZZLARGE REBUILD WITH (DATA_COMPRESSION = PAGE); ALTER INDEX dboZZLARGESYSROWVERSION ON ZZLARGE REBUILD WITH (DATA_COMPRESSION = ROW);'
    Set-TestConfig
    $r = Invoke-Tool @('run') 'compression_stream'
    Assert-RunOk $r
    Assert-LogContains $r 'ALTER INDEX \[I_90001NAMEIDX\] ON \[dbo\]\.\[ZZLARGE\] REBUILD' 'the streamed load rebuilt the index'
    Assert-Compression 'after a streamed load'

    Invoke-TargetSql 'UPDATE ZZLARGE SET RECVERSION = RECVERSION + 1000 WHERE RECID % 5 < 3'
    $r = Invoke-Tool @('run') 'compression_inmemory'
    Assert-RunOk $r
    Assert-Equal 'OptimizedTruncate' (Get-TableResult $r ZZLARGE).mode 'route of ZZLARGE'
    Assert-LogContains $r 'ALTER INDEX \[I_90001NAMEIDX\] ON \[dbo\]\.\[ZZLARGE\] REBUILD WITH \(DATA_COMPRESSION = PAGE\)' 'the in-memory reload rebuilt the index'
    Assert-Compression 'after an in-memory reload'

    # what a killed streamed load leaves behind: marker and stored compression on a disabled index
    $target = "@level0type = N'SCHEMA', @level0name = N'dbo', @level1type = N'TABLE', @level1name = N'ZZLARGE', @level2type = N'INDEX', @level2name = N'I_90001NAMEIDX'"
    Invoke-TargetSql "EXEC sys.sp_addextendedproperty @name = N'DBSyncTool_DisabledForLoad', @value = N'test', $target; EXEC sys.sp_addextendedproperty @name = N'DBSyncTool_IndexCompression', @value = N'PAGE', $target; ALTER INDEX I_90001NAMEIDX ON ZZLARGE DISABLE;"
    $r = Invoke-Tool @('rebuild-indexes') 'compression_repair'
    Assert-Equal 0 $r.ExitCode 'rebuild-indexes exit code'
    Assert-Clean
    Assert-Compression 'after rebuild-indexes'
}

# =====================================================================================
# Consistency of the saved timestamps (a later incremental run must not miss a change)
# =====================================================================================
Test -Alone 'consistency: row changed in the source while the table is being copied' {
    Use-Fresh
    $script:SourceDirty = $true
    Set-TestConfig
    $early = $base + 1; $late = $base + $Rows
    $run = Start-ToolInBackground @('run', '--tables', 'ZZLARGE')
    $seen = Wait-ForTargetRows -Table ZZLARGE -Min ([long]($Rows / 3)) -BelowFirst ([long]($Rows / 4)) -TimeoutSeconds 60
    if ($seen -gt 0 -and $seen -lt $Rows) {
        # an already copied row changes, then a row that is still to be copied is touched
        Invoke-SourceSql "UPDATE ZZLARGE SET NAME = 'CHANGED-EARLY', RECVERSION = RECVERSION + 1 WHERE RECID = $early; UPDATE ZZLARGE SET RECVERSION = RECVERSION WHERE RECID = $late;"
    }
    $r = Complete-BackgroundTool $run
    Assert-Equal 0 $r.ExitCode 'exit code of the first copy'
    if ($seen -le 0 -or $seen -ge $Rows) { Skip 'the copy was not observed in progress (it is not loaded in batches on this route, or it finished too fast)' }
    $r = Invoke-Tool @('run', '--tables', 'ZZLARGE') 'consistency_stream_second'
    Assert-Equal 0 $r.ExitCode 'exit code of the incremental run'
    Assert-Synced -Tables ZZLARGE
}

Test 'consistency: source transaction still open during the copy' {
    Use-Synced
    $script:SourceDirty = $true
    $rowA = $base + 100; $rowB = $base + 200
    $open = Open-TestTransaction $ctx.Source "UPDATE ZZLARGE SET NAME = 'CHANGED-IN-OPEN-TRAN', RECVERSION = RECVERSION + 1 WHERE RECID = $rowA"
    try {
        Invoke-SourceSql "UPDATE ZZLARGE SET NAME = 'CHANGED-COMMITTED', RECVERSION = RECVERSION + 1 WHERE RECID = $rowB"
        $r = Invoke-Tool @('run', '--tables', 'ZZLARGE') 'consistency_tran_first'     # sees row B, not yet row A
    } finally { Close-TestTransaction $open -Commit }
    Assert-Equal 0 $r.ExitCode 'exit code while the transaction is open'
    $r = Invoke-Tool @('run', '--tables', 'ZZLARGE') 'consistency_tran_second'
    Assert-Equal 0 $r.ExitCode 'exit code after the commit'
    Assert-Synced -Tables ZZLARGE
}

Test -Alone 'source connection lost in the middle of a streamed copy' {
    Use-Fresh
    Set-TestConfig -Set @{ truncateAllTables = $true }
    $run = Start-ToolInBackground @('run', '--tables', 'ZZLARGE')
    $seen = Wait-ForTargetRows -Table ZZLARGE -Min ([long]($Rows / 4)) -BelowFirst ([long]($Rows / 5)) -TimeoutSeconds 60
    $killed = 0
    if ($seen -gt 0 -and $seen -lt $Rows) {
        $sessions = Invoke-TestSql -Query "SELECT s.session_id FROM sys.dm_exec_sessions s WHERE s.database_id = DB_ID('$($ctx.Source)') AND s.login_name = '$($ctx.Login)' AND s.session_id <> @@SPID"
        foreach ($s in $sessions) { try { Invoke-TestSql -NonQuery -Query "KILL $($s.session_id)" | Out-Null; $killed++ } catch { } }
    }
    $r = Complete-BackgroundTool $run
    if ($killed -eq 0) { Skip 'the copy was not observed in progress (not a streamed load, or it finished too fast)' }
    if (-not ($r.Log | Select-String -Pattern 'resume \d+/' -Quiet)) { Skip 'the killed session was idle at that moment' }
    Assert-Equal 0 $r.ExitCode 'exit code after the resume'
    Assert-Synced -Tables ZZLARGE; Assert-Clean
}

# =====================================================================================
# The other commands
# =====================================================================================
Test 'discover, get-sql, clear-saved, unknown table name' {
    Use-Synced
    $rows = Invoke-TargetSql 'SELECT COUNT(*) FROM ZZLARGE' -Scalar
    Invoke-TargetSql 'DELETE FROM ZZLARGE WHERE RECID % 10 = 0'
    $r = Invoke-Tool @('discover') 'discover'
    Assert-Equal 0 $r.ExitCode 'discover exit code'
    Assert-Equal 7 $r.Result.summary.notProcessed 'tables found'
    Assert-That ((Invoke-TargetSql 'SELECT COUNT(*) FROM ZZLARGE' -Scalar) -lt $rows) 'discover copies nothing'

    $r = Invoke-Tool @('get-sql', '--tables', 'ZZLARGE,ZZSMALL') 'get_sql'
    Assert-Equal 0 $r.ExitCode 'get-sql exit code'
    $sql = Join-Path $r.Dir 'sql\ZZLARGE.sql'
    Assert-That (Test-Path $sql) 'SQL preview file written'
    Assert-That ((Get-Content $sql -Raw) -match 'ZZLARGE') 'the preview is about the table'

    $r = Invoke-Tool @('run', '--tables', 'ZZSMALL,ZZTYPO') 'unknown_table'
    Assert-Equal 1 $r.ExitCode 'a requested table that does not exist fails the run'
    Assert-That (@($r.Result.warnings).Count -eq 1 -and $r.Result.warnings[0] -match 'ZZTYPO') 'the warning names the table'

    Assert-Equal 0 (Invoke-Tool @('clear-saved', '--tables', 'ZZLARGE') 'clear_one').ExitCode 'clear-saved exit code'
    Assert-Equal '' (Get-SavedValue ZZLARGE tier2Timestamps) 'saved timestamp of the table cleared'
    Assert-That ((Get-SavedValue ZZSMALL tier2Timestamps) -ne '') 'other tables keep their saved values'
    Assert-Equal 0 (Invoke-Tool @('clear-saved', '--all') 'clear_all').ExitCode 'clear-saved --all exit code'
    Assert-Equal '' ([string](Get-TestConfig).tier2Timestamps) 'all saved timestamps cleared'
    Assert-Equal '' ([string](Get-TestConfig).maxTransferredRecIds) 'all saved MaxRecIds cleared'
}

Test 'post-transfer actions run only with --post-actions' {
    Use-Synced -Set @{ executePostTransferActions = $true; executePostTransferAuto = $true; postTransferSqlScripts = "UPDATE ZZSMALL SET TXT = 'post-transfer' WHERE RECID = $($base + 1)" }
    Assert-Equal 0 (Invoke-TargetSql "SELECT COUNT(*) FROM ZZSMALL WHERE TXT = 'post-transfer'" -Scalar) 'not executed without the option (first run)'
    $r = Invoke-Tool @('run') 'post_off'
    Assert-Equal 0 $r.ExitCode 'exit code'
    Assert-LogContains $r 'NOT executed' 'the log says the actions were skipped'
    Assert-Equal 0 (Invoke-TargetSql "SELECT COUNT(*) FROM ZZSMALL WHERE TXT = 'post-transfer'" -Scalar) 'not executed without the option'
    $r = Invoke-Tool @('run', '--post-actions') 'post_on'
    Assert-Equal 0 $r.ExitCode 'exit code with --post-actions'
    Assert-Equal 'ok' $r.Result.postActions.sqlScripts 'post-transfer SQL result'
    Assert-Equal 1 (Invoke-TargetSql "SELECT COUNT(*) FROM ZZSMALL WHERE TXT = 'post-transfer'" -Scalar) 'executed with the option'
}

Test 'PowerShell post-transfer action: backup off, on and failed' {
    $script = Join-Path $OutDir 'post-transfer script.ps1'
    $called = Join-Path $OutDir 'post-transfer script.called'
    Set-Content $script @"
param([string]`$BackupFilePath)
Set-Content '$called' "called with [`$BackupFilePath]"
'a normal output line'
Write-Host 'a host line'
"@
    $on = @{ executePostTransferActions = $true; powerShellAutoExecute = $true; powerShellScriptPath = $script; lastBackupPath = 'C:\old\earlier.bak' }
    Use-Synced -Set $on
    Assert-That (-not (Test-Path $called)) 'not executed without --post-actions'

    $r = Invoke-Tool @('run', '--tables', 'ZZSMALL', '--post-actions') 'script_backup_off'
    Assert-Equal 0 $r.ExitCode 'exit code, backup off'
    Assert-Equal 'ok' $r.Result.postActions.powerShell 'script result, backup off'
    Assert-Equal 'called with []' (Get-Content $called) 'no path of an earlier backup is passed'
    Assert-LogContains $r '^a normal output line$' 'normal output'
    Assert-LogContains $r '^a host line$' 'Write-Host'

    Remove-Item $called
    $ctx = Get-TestContext
    $backup = Join-Path (Split-Path $ctx.BackupFile) "$($ctx.Target)_PostTransfer.bak"     # the SQL Server service can write there
    Set-TestConfig -KeepSavedValues -Set ($on + @{ backupDatabaseEnabled = $true; backupPathPattern = $backup })
    $r = Invoke-Tool @('run', '--tables', 'ZZSMALL', '--post-actions') 'script_backup_on'
    Assert-Equal 0 $r.ExitCode "exit code, backup on: $($r.Result.postActions.backup)"
    Assert-Equal "called with [$backup]" (Get-Content $called) 'the path of the new backup is passed'
    Remove-Item $called
    Invoke-TestSql -NonQuery -Query "EXEC master.sys.xp_delete_files N'$backup'" | Out-Null

    Set-TestConfig -KeepSavedValues -Set ($on + @{ backupDatabaseEnabled = $true; backupPathPattern = 'Q:\no such folder\x.bak' })
    $r = Invoke-Tool @('run', '--tables', 'ZZSMALL', '--post-actions') 'script_backup_failed'
    Assert-Equal 5 $r.ExitCode 'exit code, backup failed'
    Assert-Equal 'not run' $r.Result.postActions.powerShell 'script result, backup failed'
    Assert-LogContains $r 'PowerShell script skipped: the backup failed'

    Set-TestConfig -KeepSavedValues -Set ($on + @{ backupDatabaseEnabled = $true })
    $r = Invoke-Tool @('run', '--tables', 'ZZSMALL', '--post-actions') 'script_backup_without_path'
    Assert-Equal 'not run' $r.Result.postActions.powerShell 'script result, backup without a path'
    Assert-LogContains $r 'PowerShell script skipped: the backup is switched on but has no path'

    Set-TestConfig -KeepSavedValues -Set ($on + @{ executePostTransferAuto = $true; postTransferSqlScripts = 'SELECT * FROM ZZ_NO_SUCH_TABLE' })
    $r = Invoke-Tool @('run', '--tables', 'ZZSMALL', '--post-actions') 'script_sql_failed'
    Assert-Equal 5 $r.ExitCode 'exit code, SQL script failed'
    Assert-LogContains $r 'PowerShell script skipped: the SQL scripts failed'
    Assert-That (-not (Test-Path $called)) 'the script did not start after a failed step'

    foreach ($case in @{ Name = 'exit_code'; Text = 'exit 3' }, @{ Name = 'throw'; Text = "throw 'broken'" },
                      @{ Name = 'mandatory'; Text = 'param([Parameter(Mandatory)][string]$BackupFilePath)' }) {
        Set-Content $script $case.Text
        Set-TestConfig -KeepSavedValues -Set $on
        $r = Invoke-Tool @('run', '--tables', 'ZZSMALL', '--post-actions') "script_$($case.Name)"
        Assert-Equal 5 $r.ExitCode "exit code, script with $($case.Name)"
        Assert-That ($r.Result.postActions.powerShell -like 'failed:*') "script result, $($case.Name)"
    }
}

Test 'saved values: ten workers finishing tables at the same time' {
    # No database involved: TimestampManager and MaxRecIdManager are driven the way the copy
    # workers drive them (set a table's values, save all values), with tables being added all
    # the time as on a first copy. In a child process, so the program's assembly is not loaded here.
    if ([Environment]::Version.Major -lt 9) { Skip 'needs PowerShell 7.5 or later (.NET 9) to load DBSyncTool.dll' }
    $out = @(& pwsh -NoProfile -File (Join-Path $PSScriptRoot 'SavedValuesRace.ps1') -Dll (Join-Path $AppDir 'DBSyncTool.dll') -Seconds 10 2>&1)
    $line = [string]($out | Select-Object -Last 1)
    Assert-That ($line -like 'PASS*') "no worker failed and every saved value is in the configuration: $($out -join ' ')"
}

Test 'ui-snapshot: every tab rendered to a PNG' {
    $dir = Join-Path $OutDir 'ui'
    $r = Invoke-Tool @('ui-snapshot', '--out', $dir, '--quiet') -NoConfig -NoOut
    Assert-Equal 0 $r.ExitCode 'ui-snapshot exit code'
    $files = @(Get-ChildItem $dir -Filter *.png)
    Assert-That ($files.Count -ge 5) "one PNG per tab ($($files.Count) files)"
    Assert-That (@($files | Where-Object { $_.Length -lt 5000 }).Count -eq 0) 'no empty image'
}

# =====================================================================================
# Run
# =====================================================================================
$selected = @($tests | Where-Object { $_.Name -like $Filter })
$resultDir = Join-Path $OutDir 'results'

if ($Worker -gt 0) {
    # ---- a worker: take tests until none is left ----
    $ctx.AppDir = $AppDir = Join-Path $OutDir "w$Worker\app"
    $ctx.OutDir = $OutDir = Join-Path $OutDir $(if ($AloneTests) { 'alone' } else { "w$Worker" })     # never a folder of an earlier worker process
    Initialize-TestLogin
    foreach ($test in $selected | Where-Object Alone -eq ([bool]$AloneTests)) {
        $file = Join-Path $resultDir ("{0:d3}" -f $test.Number)
        try { [IO.File]::Open("$file.taken", 'CreateNew').Dispose() } catch [IO.IOException] { continue }   # another worker has it
        $sw = [Diagnostics.Stopwatch]::StartNew(); $status = 'PASS'; $message = ''
        try { & $test.Body }
        catch {
            $message = $_.Exception.Message
            if ($message -like 'SKIP:*') { $status = 'SKIP'; $message = $message.Substring(5).Trim() } else { $status = 'FAIL' }
        }
        $seconds = [math]::Round($sw.Elapsed.TotalSeconds, 1)
        [pscustomobject]@{ test = $test.Name; status = $status; seconds = $seconds; worker = $Worker; message = $message } | ConvertTo-Json | Set-Content "$file.json" -Encoding utf8
        $color = switch ($status) { 'PASS' { 'Green' } 'SKIP' { 'Yellow' } default { 'Red' } }
        Write-Host ("{0}  {1}  ({2}s){3}" -f $status, $test.Name, $seconds, $(if ($message) { "`n      $message" })) -ForegroundColor $color
    }
    exit 0
}

# ---- the main process: build the test data, start the workers, collect the results ----
if (-not $selected) { throw "No test matches the filter '$Filter'" }
if (Test-Path $resultDir) { throw "$OutDir already holds the results of a test run" }
New-Item -ItemType Directory $resultDir | Out-Null
$workerCount = [math]::Max(1, [math]::Min($Workers, @($selected | Where-Object { -not $_.Alone }).Count))
Write-Host "Running $($selected.Count) of $($tests.Count) test(s) against $Server with $workerCount worker(s) (largest table: $Rows rows). Output: $OutDir"
$total = [Diagnostics.Stopwatch]::StartNew()
$processes = [System.Collections.Generic.List[object]]::new()

function Start-Worker([int]$Number, [switch]$Alone) {
    $options = @('-NoProfile', '-File', "`"$PSCommandPath`"", '-Worker', $Number, '-Server', "`"$Server`"", '-Filter', "`"$Filter`"", '-Rows', $Rows,
        '-AppDir', "`"$AppDir`"", '-OutDir', "`"$OutDir`"", '-BackupFile', "`"$($ctx.BackupFile)`"")
    if ($Alone) { $options += '-AloneTests' }
    Start-Process pwsh -ArgumentList $options -NoNewWindow -PassThru
}

try {
    New-TestBackup
    foreach ($n in 1..$workerCount) {
        # its own copy of the program, because the configuration is in the program's folder
        $copy = New-Item -ItemType Directory (Join-Path $OutDir "w$n\app")
        Get-ChildItem $AppDir -Exclude Config, Logs | Copy-Item -Destination $copy -Recurse
    }
    if ($selected | Where-Object { -not $_.Alone }) {
        foreach ($n in 1..$workerCount) { $processes.Add((Start-Worker $n)) }
        $processes | Wait-Process
    }
    if ($selected | Where-Object Alone) {
        $processes.Add((Start-Worker 1 -Alone))
        $processes | Where-Object { -not $_.HasExited } | Wait-Process
    }
} finally {
    $processes | Where-Object { -not $_.HasExited } | ForEach-Object { $_.Kill($true) }     # only after Ctrl+C or an error
    try { Remove-TestBackup } catch { Write-Host "Could not remove the test backup: $($_.Exception.Message)" }
    if (-not $KeepDatabases) {
        foreach ($n in 1..8) {     # all possible workers: an earlier run may have left more of them behind
            [void](Initialize-TestContext -Server $Server -AppDir $AppDir -OutDir $OutDir -Rows $Rows -Worker $n)
            try { Remove-WorkerDatabases } catch { Write-Host "Could not remove the databases of worker ${n}: $($_.Exception.Message)" }
            Remove-Item (Join-Path $OutDir "w$n\app") -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}

$results = @(foreach ($test in $selected) {
    $file = Join-Path $resultDir ("{0:d3}.json" -f $test.Number)
    if (Test-Path $file) { Get-Content $file -Raw | ConvertFrom-Json }
    else {
        Write-Host "FAIL  $($test.Name)`n      no result: its worker ended early" -ForegroundColor Red
        [pscustomobject]@{ test = $test.Name; status = 'FAIL'; seconds = 0; worker = 0; message = 'no result: its worker ended early' }
    }
})
$failed = @($results | Where-Object status -eq 'FAIL').Count
$summary = [ordered]@{
    startedLocal = (Get-Date).AddSeconds(-$total.Elapsed.TotalSeconds).ToString('s'); seconds = [math]::Round($total.Elapsed.TotalSeconds, 1)
    server = $Server; rows = $Rows; workers = $workerCount; appDir = $AppDir
    passed = @($results | Where-Object status -eq 'PASS').Count; failed = $failed; skipped = @($results | Where-Object status -eq 'SKIP').Count
    tests = $results
}
$summary | ConvertTo-Json -Depth 5 | Set-Content (Join-Path $OutDir 'results.json') -Encoding utf8
Write-Host ("`n{0} passed, {1} failed, {2} skipped in {3}s. Details: {4}" -f $summary.passed, $failed, $summary.skipped, $summary.seconds, (Join-Path $OutDir 'results.json'))
exit $(if ($failed -gt 0) { 1 } else { 0 })
