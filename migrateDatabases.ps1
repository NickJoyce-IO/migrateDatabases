[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)]
    [string]$srcSQLServer,

    [Parameter(Mandatory)]
    [string]$destSQLServer,

    [Parameter(Mandatory)]
    [string]$databaseCSV,

    [string]$LogPath,

    [string[]]$BlockedDestinationServer = @('prodDatabase') # add blocked databases here.
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function ConvertTo-SqlIdentifier {
    param([Parameter(Mandatory)][string]$Value)

    return '[' + $Value.Replace(']', ']]') + ']'
}

function ConvertTo-SqlString {
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Value)

    return "'" + $Value.Replace("'", "''") + "'"
}

function Ensure-Directory {
    param([Parameter(Mandatory)][string]$Path)

    if (-not (Test-Path -LiteralPath $Path)) {
        New-Item -Path $Path -ItemType Directory | Out-Null
    }
}

function Invoke-Sql {
    param(
        [Parameter(Mandatory)][string]$Server,
        [Parameter(Mandatory)][string]$Database,
        [Parameter(Mandatory)][string]$Query
    )

    return Invoke-Sqlcmd -ServerInstance $Server -Database $Database -Query $Query -QueryTimeout 0 -ErrorAction Stop
}

if (-not (Get-Command Invoke-Sqlcmd -ErrorAction SilentlyContinue)) {
    throw 'Invoke-Sqlcmd is required. Install the SqlServer PowerShell module.'
}

if (-not (Test-Path -LiteralPath $databaseCSV)) {
    throw "The CSV file '$databaseCSV' does not exist."
}

$blockedMatch = $BlockedDestinationServer | Where-Object {
    $_ -and ([string]::Equals($_, $destSQLServer, [System.StringComparison]::OrdinalIgnoreCase))
}
if ($blockedMatch) {
    throw "Destination server '$destSQLServer' is blocked by policy."
}

if ([string]::Equals($srcSQLServer, $destSQLServer, [System.StringComparison]::OrdinalIgnoreCase)) {
    throw 'Source and destination SQL servers must be different.'
}

try {
    $databaseRows = @(Import-Csv -LiteralPath $databaseCSV -ErrorAction Stop)
}
catch {
    throw "Unable to read database CSV '$databaseCSV': $($_.Exception.Message)"
}

if ($databaseRows.Count -eq 0) {
    throw "The CSV file '$databaseCSV' contains no databases."
}

if ($databaseRows[0].PSObject.Properties.Name -notcontains 'databases') {
    throw "The CSV file '$databaseCSV' must contain a 'databases' column."
}

$databases = @(
    $databaseRows |
        ForEach-Object { $_.databases } |
        Where-Object { -not [string]::IsNullOrWhiteSpace($_) } |
        ForEach-Object { $_.Trim() } |
        Select-Object -Unique
)

if ($databases.Count -eq 0) {
    throw "The CSV file '$databaseCSV' contains no database names."
}

$confirmation = Read-Host (
    "Restore $($databases.Count) database(s) from '$srcSQLServer' to '$destSQLServer'? " +
    'This replaces existing destination databases. [y/N]'
)
if ($confirmation -notin @('y', 'Y', 'yes', 'Yes', 'YES')) {
    Write-Host 'Operation cancelled.'
    exit 0
}

if ($LogPath) {
    $logDirectory = Split-Path -Parent $LogPath
    if ($logDirectory -and -not (Test-Path -LiteralPath $logDirectory)) {
        New-Item -Path $logDirectory -ItemType Directory -Force | Out-Null
    }
}

$transcriptStarted = $false
if ($LogPath) {
    try {
        Start-Transcript -LiteralPath $LogPath -Append | Out-Null
        $transcriptStarted = $true
    }
    catch {
        throw "Unable to start log at '$LogPath': $($_.Exception.Message)"
    }
}

$backupDir = "\\$srcSQLServer\g$\backup\temp"
$restoreDir = "\\$destSQLServer\g$\backup\temp"
$createdDirectories = [System.Collections.Generic.List[string]]::new()
$migratedDatabases = [System.Collections.Generic.List[string]]::new()

try {
    if (-not (Test-Path -LiteralPath $backupDir)) {
        Ensure-Directory -Path $backupDir
        $createdDirectories.Add($backupDir)
        Write-Host "Created source temporary directory '$backupDir'."
    }

    if (-not (Test-Path -LiteralPath $restoreDir)) {
        Ensure-Directory -Path $restoreDir
        $createdDirectories.Add($restoreDir)
        Write-Host "Created destination temporary directory '$restoreDir'."
    }

    Write-Host "Beginning migration of $($databases.Count) database(s)."

    foreach ($database in $databases) {
        $sourceFile = Join-Path $backupDir "$database.bak"
        $destinationFile = Join-Path $restoreDir "$database.bak"
        $databaseId = ConvertTo-SqlIdentifier -Value $database
        $sourceFileSql = ConvertTo-SqlString -Value $sourceFile
        $destinationFileSql = ConvertTo-SqlString -Value $destinationFile

        Write-Host "Processing '$database'."

        try {
            if ($PSCmdlet.ShouldProcess($database, 'Back up and restore database')) {
                Invoke-Sql -Server $srcSQLServer -Database 'master' -Query (
                    "BACKUP DATABASE $databaseId TO DISK = $sourceFileSql WITH INIT, CHECKSUM, STATS = 10"
                ) | Out-Null
                Write-Host "Backed up '$database' to '$sourceFile'."

                Copy-Item -LiteralPath $sourceFile -Destination $destinationFile -Force -ErrorAction Stop
                Write-Host "Copied backup to '$destinationFile'."

                $fileList = @(
                    Invoke-Sql -Server $destSQLServer -Database 'master' -Query (
                        "RESTORE FILELISTONLY FROM DISK = $destinationFileSql"
                    )
                )
                if ($fileList.Count -eq 0) {
                    throw 'SQL Server did not return any files for the restore.'
                }

                $destinationPaths = Invoke-Sql -Server $destSQLServer -Database 'master' -Query @"
SELECT
    COALESCE(CONVERT(nvarchar(4000), SERVERPROPERTY('InstanceDefaultDataPath')), N'') AS DataPath,
    COALESCE(CONVERT(nvarchar(4000), SERVERPROPERTY('InstanceDefaultLogPath')), N'') AS LogPath
"@
                $dataPath = [string]$destinationPaths.DataPath
                $logPath = [string]$destinationPaths.LogPath
                if (-not $dataPath) {
                    throw 'SQL Server returned no default data path.'
                }
                if (-not $logPath) {
                    throw 'SQL Server returned no default log path.'
                }

                $moveClauses = [System.Collections.Generic.List[string]]::new()
                $fileIndex = 0
                foreach ($backupFile in $fileList) {
                    $extension = [System.IO.Path]::GetExtension([string]$backupFile.PhysicalName)
                    if (-not $extension) {
                        $extension = if ([string]$backupFile.Type -eq 'L') { '.ldf' } else { '.mdf' }
                    }

                    $targetPath = if ([string]$backupFile.Type -eq 'L') { $logPath } else { $dataPath }
                    $targetName = if ($fileIndex -eq 0) {
                        "$database$extension"
                    }
                    else {
                        "$database_$fileIndex$extension"
                    }
                    $targetFile = [System.IO.Path]::Combine($targetPath, $targetName)
                    $logicalNameSql = ConvertTo-SqlString -Value ([string]$backupFile.LogicalName)
                    $targetFileSql = ConvertTo-SqlString -Value $targetFile
                    $moveClauses.Add("MOVE $logicalNameSql TO $targetFileSql")
                    $fileIndex++
                }

                Invoke-Sql -Server $destSQLServer -Database 'master' -Query (
                    "ALTER DATABASE $databaseId SET OFFLINE WITH ROLLBACK IMMEDIATE"
                ) | Out-Null

                try {
                    $restoreQuery = (
                        "RESTORE DATABASE $databaseId FROM DISK = $destinationFileSql " +
                        "WITH REPLACE, CHECKSUM, $($moveClauses -join ', ')"
                    )
                    Invoke-Sql -Server $destSQLServer -Database 'master' -Query $restoreQuery | Out-Null
                    $migratedDatabases.Add($database)
                    Write-Host "Restored '$database' to '$destSQLServer'."
                }
                catch {
                    try {
                        Invoke-Sql -Server $destSQLServer -Database 'master' -Query (
                            "ALTER DATABASE $databaseId SET ONLINE"
                        ) | Out-Null
                    }
                    catch {
                        Write-Warning "Could not bring '$database' back online automatically."
                    }
                    throw
                }
            }
        }
        catch {
            throw "Failed to migrate '$database': $($_.Exception.Message)"
        }
        finally {
            if (Test-Path -LiteralPath $sourceFile) {
                try {
                    Remove-Item -LiteralPath $sourceFile -Force -ErrorAction Stop
                    Write-Host "Removed source backup '$sourceFile'."
                }
                catch {
                    Write-Warning "Could not remove source backup '$sourceFile': $($_.Exception.Message)"
                }
            }

            if (Test-Path -LiteralPath $destinationFile) {
                try {
                    Remove-Item -LiteralPath $destinationFile -Force -ErrorAction Stop
                    Write-Host "Removed destination backup '$destinationFile'."
                }
                catch {
                    Write-Warning "Could not remove destination backup '$destinationFile': $($_.Exception.Message)"
                }
            }
        }
    }

    Write-Host "Migration completed. $($migratedDatabases.Count) database(s) migrated."
}
finally {
    foreach ($directory in $createdDirectories) {
        if (Test-Path -LiteralPath $directory) {
            try {
                Remove-Item -LiteralPath $directory -Force -ErrorAction Stop
            }
            catch {
                Write-Warning "Could not remove temporary directory '$directory': $($_.Exception.Message)"
            }
        }
    }

    if ($transcriptStarted) {
        Stop-Transcript | Out-Null
    }
}
