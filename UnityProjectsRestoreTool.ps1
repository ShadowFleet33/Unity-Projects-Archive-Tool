# ============================================================
# Unity Projects Archive Tool - Restore + Archive Statistics
# ============================================================
# Dot-sourced by UnityProjectsArchiveTool.ps1 (menu: Restore Projects, Archive Statistics;
# the archive health check is opened from Archive Statistics with H).
# Uses the main script's config ($Config) and helpers (Invoke-SevenZip, Read-Checklist, Format-Size...).
#
# How a restore works:
#   1. The project archive is extracted into a staging folder inside the restore folder.
#      Archive paths start with the project's folder name ("My Game\Assets\...").
#   2. If the manifest lists files stored in a shared pool (_SharedAssets_*.7z), those files are
#      extracted from the pool (one 7-Zip run per pool, only the files needed) and copied to their
#      place: manifest Path and PoolPath are both relative to the projects root.
#   3. Sizes of pooled files are checked against the manifest, then the finished folder is moved
#      to <restore folder>\<project name> (never over an existing folder: "_2", "_3"... is added).

if ($MyInvocation.InvocationName -ne ".") {
    Write-Host "This file is part of UnityProjectsArchiveTool.ps1 - run that script and choose 'Restore Projects'." -ForegroundColor Yellow
    return
}

# ============================================================
# Archive catalog (reads the *.7z.manifest.json files)
# ============================================================
function Get-ArchiveFolders {
    # Every folder archives may be in: the configured output folder, or <root>\_Archives per root
    $folders = if ($Config.OutputDir) { @($Config.OutputDir) } else { @((Get-RootPaths) | ForEach-Object { Join-Path $_ "_Archives" }) }
    return , @($folders | Where-Object { $_ -and (Test-Path -LiteralPath $_ -PathType Container) } | Select-Object -Unique)
}

function Get-ArchiveCount {
    # Cheap count for the header: project manifests only (pool manifests start with _SharedAssets_)
    $count = 0
    foreach ($folder in (Get-ArchiveFolders)) {
        foreach ($file in [System.IO.Directory]::EnumerateFiles($folder, "*.7z.manifest.json")) {
            if (-not [System.IO.Path]::GetFileName($file).StartsWith("_SharedAssets_", [System.StringComparison]::OrdinalIgnoreCase)) { $count++ }
        }
    }
    return $count
}

function Get-ManifestValue {
    # Manifests from older versions may miss newer keys; indexer access is StrictMode-safe
    param($Table, [string]$Key, $Default = $null)
    if ($null -ne $Table -and $Table -is [System.Collections.IDictionary] -and $Table.Contains($Key) -and $null -ne $Table[$Key]) { return $Table[$Key] }
    return $Default
}

function ConvertTo-ManifestDate {
    param($Value, [datetime]$Fallback)
    if ($Value -is [datetime]) { return $Value }
    if ($Value -is [datetimeoffset]) { return $Value.LocalDateTime }
    $parsed = [datetime]::MinValue
    if ($Value -and [datetime]::TryParse([string]$Value, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::RoundtripKind, [ref]$parsed)) { return $parsed }
    return $Fallback
}

function Get-ArchiveCatalog {
    # Returns @{ Projects = [...]; Pools = [...] } for every manifest in the archive folders
    $projects = [System.Collections.Generic.List[object]]::new()
    $pools = [System.Collections.Generic.List[object]]::new()

    $manifests = @(foreach ($folder in (Get-ArchiveFolders)) { Get-ChildItem -LiteralPath $folder -Filter "*.7z.manifest.json" -File -ErrorAction SilentlyContinue })
    $done = 0

    foreach ($file in $manifests) {

        $done++
        if ($manifests.Count -gt 5) {
            Write-Progress -Activity "Reading archive manifests" -Status "$done of $($manifests.Count)" -PercentComplete ([int](100 * $done / $manifests.Count))
        }

        try { $m = Get-Content -Raw -LiteralPath $file.FullName | ConvertFrom-Json -AsHashtable }
        catch {
            Write-Host "Unreadable manifest skipped: $($file.Name)" -ForegroundColor DarkYellow
            continue
        }

        $folder = $file.DirectoryName
        $archiveName = Get-ManifestValue $m "ArchiveFile" ($file.Name -replace '\.manifest\.json$', '')
        $archivePath = Join-Path $folder $archiveName
        $archiveFile = [System.IO.FileInfo]::new($archivePath)

        if ((Get-ManifestValue $m "Type") -eq "SharedAssetPool") {
            $pools.Add([PSCustomObject]@{
                    Archive      = $archiveName
                    ArchivePath  = $archivePath
                    Folder       = $folder
                    Exists       = $archiveFile.Exists
                    Created      = ConvertTo-ManifestDate (Get-ManifestValue $m "Created") $file.LastWriteTime
                    Root         = Get-ManifestValue $m "Root" ""
                    FileCount    = [long](Get-ManifestValue $m "FileCount" 0)
                    InputBytes   = [long](Get-ManifestValue $m "InputBytes" 0)
                    SavedBytes   = [long](Get-ManifestValue $m "SavedBytes" 0)
                    ArchiveBytes = if ($archiveFile.Exists) { $archiveFile.Length } else { [long](Get-ManifestValue $m "ArchiveBytes" 0) }
                    Verified     = [bool](Get-ManifestValue $m "Verified" $false)
                    SHA256       = [string](Get-ManifestValue $m "SHA256" "")
                    Health       = $null      # last health check result (see Get-HealthStore)
                    UsedBy       = @(Get-ManifestValue $m "UsedBy" @())
                    Users        = [System.Collections.Generic.List[object]]::new()   # catalog entries that use this pool
                })
            continue
        }

        $shared = Get-ManifestValue $m "SharedPool"
        $pooledFiles = @(Get-ManifestValue $shared "Files" @())
        $inputBytes = [long](Get-ManifestValue $m "InputBytes" 0)
        $pooledBytes = [long](Get-ManifestValue $m "PooledBytes" 0)
        if ($pooledBytes -eq 0 -and $pooledFiles.Count -gt 0) {
            $pooledBytes = [long](($pooledFiles | ForEach-Object { [long](Get-ManifestValue $_ "Size" 0) } | Measure-Object -Sum).Sum)
        }
        $sourcePath = [string](Get-ManifestValue $m "SourcePath" "")

        $projects.Add([PSCustomObject]@{
                Project      = [string](Get-ManifestValue $m "Project" $archiveName)
                # The archive's top folder is the project's folder name
                FolderName   = if ($sourcePath) { Split-Path $sourcePath -Leaf } else { [string](Get-ManifestValue $m "Project" "") }
                SourcePath   = $sourcePath
                Created      = ConvertTo-ManifestDate (Get-ManifestValue $m "Created") $file.LastWriteTime
                Folder       = $folder
                ManifestPath = $file.FullName
                Archive      = $archiveName
                ArchivePath  = $archivePath
                Exists       = $archiveFile.Exists
                ArchiveBytes = if ($archiveFile.Exists) { $archiveFile.Length } else { [long](Get-ManifestValue $m "ArchiveBytes" 0) }
                FileCount    = [long](Get-ManifestValue $m "FileCount" 0)
                InputBytes   = $inputBytes
                PooledBytes  = $pooledBytes
                PooledFiles  = $pooledFiles
                RestoreBytes = $inputBytes + $pooledBytes
                UnityVersion = [string](Get-ManifestValue $m "UnityVersion" "?")
                Pipeline     = [string](Get-ManifestValue $m "RenderPipeline" "?")
                Preset       = [string](Get-ManifestValue $m "Preset" "?")
                Verified     = [bool](Get-ManifestValue $m "Verified" $false)
                SHA256       = [string](Get-ManifestValue $m "SHA256" "")
                Health       = $null
                PoolArchive  = [string](Get-ManifestValue $shared "Archive" "")
                Pool         = $null
            })
    }

    if ($manifests.Count -gt 5) { Write-Progress -Activity "Reading archive manifests" -Completed }

    # Link projects to their pool (same folder + archive name)
    foreach ($p in $projects) {
        if (-not $p.PoolArchive) { continue }
        $p.Pool = $pools | Where-Object { $_.Folder -eq $p.Folder -and $_.Archive -eq $p.PoolArchive } | Select-Object -First 1
        if ($p.Pool) { $p.Pool.Users.Add($p) }
    }

    # Last health check of each archive
    foreach ($group in (@($projects) + @($pools) | Group-Object Folder)) {
        $store = Get-HealthStore -Folder $group.Name
        foreach ($entry in $group.Group) { if ($store.Contains($entry.Archive)) { $entry.Health = $store[$entry.Archive] } }
    }

    return @{ Projects = $projects; Pools = $pools }
}

function Get-ArchiveIssue {
    # Why an archive cannot be (fully) restored, or "" if it can
    param($Entry)
    if (-not $Entry.Exists) { return "archive file missing" }
    if ($Entry.PoolArchive -and -not $Entry.Pool) { return "pool manifest missing" }
    if ($Entry.PoolArchive -and -not $Entry.Pool.Exists) { return "pool archive missing" }
    return ""
}

# ============================================================
# Restore
# ============================================================
function Get-RestoreDirText {
    if ($Config.RestoreDir) { return $Config.RestoreDir }
    return "(not set)"
}

function Get-RestoredCount {
    # Cheap count for the header: Unity projects (Assets + ProjectSettings) directly in the restore folder
    $dir = $Config.RestoreDir
    if (-not $dir -or -not [System.IO.Directory]::Exists($dir)) { return 0 }
    $count = 0
    foreach ($sub in [System.IO.Directory]::EnumerateDirectories($dir)) {
        if ([System.IO.Directory]::Exists((Join-Path $sub "Assets")) -and [System.IO.Directory]::Exists((Join-Path $sub "ProjectSettings"))) { $count++ }
    }
    return $count
}

function Get-RestoreParent {
    # Folder the project is restored into: the restore folder, or the folder it was archived from
    param($Entry, [string]$Destination, [switch]$ToOriginal)
    if (-not $ToOriginal) { return $Destination }
    if (-not $Entry.SourcePath) { return $null }
    return (Split-Path $Entry.SourcePath -Parent)
}

function Test-RestoreParent {
    # "" if a project can be restored into $Parent (missing folders are created, a missing drive is not)
    param([string]$Parent)
    if (-not $Parent) { return "original location unknown (old manifest)" }
    $driveRoot = [System.IO.Path]::GetPathRoot($Parent)
    if (-not $driveRoot -or -not [System.IO.Directory]::Exists($driveRoot)) { return "drive $driveRoot not available" }
    return ""
}

function Test-RestoreDir {
    # The restore folder must not be one of the projects root folders. Returns an error text or "".
    param([string]$Path)
    if (-not $Path) { return "No restore folder is set." }
    try { $normal = ConvertTo-NormalPath $Path } catch { return "Not a valid path: $Path" }
    foreach ($root in (Get-RootPaths)) {
        if ($normal -ieq (ConvertTo-NormalPath $root)) { return "The restore folder must be different from the projects root folders." }
    }
    return ""
}

function Set-RestoreDir {
    # Asks for a restore folder, validates and saves it. Returns $true if one was set.
    $path = Read-FolderPath -Description "Folder where restored projects are written" -Current (Get-RestoreDirText)
    if (-not $path) { return $false }

    $problem = Test-RestoreDir $path
    if ($problem) { Write-Host $problem -ForegroundColor Red; Start-Sleep -Seconds 2; return $false }

    $Config.RestoreDir = ConvertTo-NormalPath $path
    Save-ToolConfig
    return $true
}

function Get-UniqueFolderPath {
    # <dir>\<name>, or <dir>\<name>_2, _3... if taken (also by a folder reserved earlier in this run)
    param([string]$Directory, [string]$Name, [System.Collections.Generic.HashSet[string]]$Reserved)
    $candidate = Join-Path $Directory $Name
    $suffix = 1
    while ((Test-Path -LiteralPath $candidate) -or ($Reserved -and $Reserved.Contains($candidate))) {
        $suffix++
        $candidate = Join-Path $Directory "$($Name)_$suffix"
    }
    if ($Reserved) { [void]$Reserved.Add($candidate) }
    return $candidate
}

function Get-ProjectRelativePath {
    # Manifest paths are relative to the projects root ("My Game\Assets\x.png"): drop the project folder
    param([string]$Path)
    $normal = $Path.Replace("/", "\")
    $cut = $normal.IndexOf("\")
    if ($cut -lt 0) { return $normal }
    return $normal.Substring($cut + 1)
}

function Expand-PoolFiles {
    # Extracts only the listed pool paths from a pool archive into $Destination. Returns $true on success.
    param($Pool, [string[]]$PoolPaths, [string]$Destination)

    New-Item -ItemType Directory -Path $Destination -Force | Out-Null
    $listPath = Join-Path $Destination ".poolfiles.tmp"
    try {
        [System.IO.File]::WriteAllLines($listPath, $PoolPaths, [System.Text.UTF8Encoding]::new($false))
        $exitCode = Invoke-SevenZip -WorkingDirectory $Destination -Arguments @(
            "x", $Pool.ArchivePath, "-o$Destination", "@$listPath", "-scsUTF-8", "-y", "-bso0", "-bsp1")
        if ($exitCode -ne 0) { Write-Host "7-Zip could not extract the shared pool (exit code $exitCode)." -ForegroundColor Red }
        return ($exitCode -eq 0)
    }
    finally {
        if (Test-Path -LiteralPath $listPath) { Remove-Item -LiteralPath $listPath -Force -ErrorAction SilentlyContinue }
    }
}

function Restore-ArchivedProjects {
    # Non-interactive core: restores the catalog entries into $Destination, or with -ToOriginal into the
    # folder each project was archived from (SourcePath's parent; "_2" is added if the project is still there).
    # $SkipPool restores projects whose pool is missing without their pooled files.
    # Returns one result per entry: Project, Target, Status (OK / Incomplete / Failed), Message, Bytes.
    param([object[]]$Entries, [string]$Destination, [switch]$SkipPool, [switch]$ToOriginal)

    if (-not (Resolve-SevenZip)) { throw "7-Zip was not found." }

    $results = [System.Collections.Generic.List[object]]::new()
    $reserved = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)

    # One staging folder per target folder: it stays on the target drive, so finished projects are moved, not copied
    $stagings = [ordered]@{}
    $stagingSuffix = [System.IO.Path]::GetRandomFileName().Replace('.', '')
    function Get-Staging([string]$Parent) {
        if (-not $stagings.Contains($Parent)) {
            $path = Join-Path $Parent ".uat_restore_$stagingSuffix"
            New-Item -ItemType Directory -Path $path -Force | Out-Null
            $stagings[$Parent] = $path
        }
        return $stagings[$Parent]
    }

    try {
        # --- 1. Extract each project archive into staging ---
        $index = 0
        $jobs = foreach ($entry in $Entries) {

            $index++
            $result = [PSCustomObject]@{ Project = $entry.Project; Entry = $entry; Target = $null; Status = "Failed"; Message = ""; Bytes = [long]0; Stage = $null }
            $results.Add($result)

            if (-not $entry.Exists) { $result.Message = "archive file missing"; continue }

            $parent = Get-RestoreParent -Entry $entry -Destination $Destination -ToOriginal:$ToOriginal
            $problem = Test-RestoreParent $parent
            if ($problem) { $result.Message = $problem; Write-Host "Skipping $($entry.Project): $problem" -ForegroundColor Red; continue }
            $result | Add-Member -NotePropertyName Parent -NotePropertyValue $parent

            $stage = Join-Path (Get-Staging $parent) "p$index"
            New-Item -ItemType Directory -Path $stage -Force | Out-Null

            Write-Host ""
            Write-Host "[$index/$($Entries.Count)] Extracting $($entry.Archive) ($(Format-Size $entry.ArchiveBytes))" -ForegroundColor Yellow
            $exitCode = Invoke-SevenZip -WorkingDirectory $stage -Arguments @("x", $entry.ArchivePath, "-o$stage", "-y", "-bso0", "-bsp1")
            if ($exitCode -ne 0) {
                $result.Message = "7-Zip failed (exit code $exitCode)"
                Write-Host $result.Message -ForegroundColor Red
                continue
            }

            # The archive's top folder is the project's folder name; fall back to the only folder there
            $top = Join-Path $stage $entry.FolderName
            if (-not $entry.FolderName -or -not (Test-Path -LiteralPath $top -PathType Container)) {
                $dirs = @(Get-ChildItem -LiteralPath $stage -Directory -Force)
                if ($dirs.Count -ne 1) { $result.Message = "unexpected archive layout (no single project folder)"; continue }
                $top = $dirs[0].FullName
            }
            $result.Stage = $top
            $result
        }
        $jobs = @($jobs)

        # --- 2. Shared pool files: one 7-Zip run per pool with every file the selected projects need ---
        foreach ($poolGroup in @($jobs | Where-Object { $_.Entry.PooledFiles.Count -gt 0 } | Group-Object { $_.Entry.Folder + "|" + $_.Entry.PoolArchive })) {

            $groupJobs = @($poolGroup.Group)
            $pool = $groupJobs[0].Entry.Pool

            if (-not $pool -or -not $pool.Exists) {
                foreach ($job in $groupJobs) {
                    if ($SkipPool) { $job.Message = "shared pool missing - $($job.Entry.PooledFiles.Count) pooled files NOT restored"; $job.Status = "Incomplete" }
                    else { $job.Message = "shared pool $($job.Entry.PoolArchive) missing"; $job.Stage = $null }
                }
                continue
            }

            # How often each pool file is used in this run (the last use moves it instead of copying)
            $uses = [System.Collections.Generic.Dictionary[string, int]]::new([System.StringComparer]::OrdinalIgnoreCase)
            foreach ($job in $groupJobs) {
                foreach ($f in $job.Entry.PooledFiles) { $key = ([string]$f["PoolPath"]).Replace("/", "\"); $uses[$key] = 1 + $(if ($uses.ContainsKey($key)) { $uses[$key] } else { 0 }) }
            }

            $poolStage = Join-Path (Get-Staging $groupJobs[0].Parent) "pool_$([System.IO.Path]::GetFileNameWithoutExtension($pool.Archive))"
            Write-Host ""
            Write-Host "Extracting $($uses.Count) shared files from $($pool.Archive)" -ForegroundColor Yellow
            if (-not (Expand-PoolFiles -Pool $pool -PoolPaths @($uses.Keys) -Destination $poolStage)) {
                foreach ($job in $groupJobs) { $job.Message = "could not extract the shared pool"; $job.Stage = $null }
                continue
            }

            $activity = "Placing shared files"
            $total = ($groupJobs | ForEach-Object { $_.Entry.PooledFiles.Count } | Measure-Object -Sum).Sum
            $done = 0
            try {
                foreach ($job in $groupJobs) {
                    $problems = 0
                    foreach ($f in $job.Entry.PooledFiles) {
                        $done++
                        if ($done % 25 -eq 0) { Write-Progress -Activity $activity -Status "$done of $total" -PercentComplete ([int](100 * $done / $total)) }

                        $poolKey = ([string]$f["PoolPath"]).Replace("/", "\")
                        $source = Join-Path $poolStage $poolKey
                        $target = Join-Path $job.Stage (Get-ProjectRelativePath ([string]$f["Path"]))
                        $uses[$poolKey]--

                        if (-not [System.IO.File]::Exists($source)) { $problems++; continue }
                        [System.IO.Directory]::CreateDirectory([System.IO.Path]::GetDirectoryName($target)) | Out-Null
                        if ($uses[$poolKey] -le 0) { [System.IO.File]::Move($source, $target, $true) }
                        else { [System.IO.File]::Copy($source, $target, $true); [System.IO.File]::SetLastWriteTimeUtc($target, [System.IO.File]::GetLastWriteTimeUtc($source)) }

                        $expected = [long](Get-ManifestValue $f "Size" (-1))
                        if ($expected -ge 0 -and ([System.IO.FileInfo]::new($target)).Length -ne $expected) { $problems++ }
                    }
                    if ($problems -gt 0) { $job.Status = "Incomplete"; $job.Message = "$problems pooled file(s) missing or with the wrong size" }
                }
            }
            finally { Write-Progress -Activity $activity -Completed }

            Remove-FolderQuietly -Path $poolStage
        }

        # --- 3. Move finished projects to the restore folder ---
        foreach ($job in $jobs) {
            if (-not $job.Stage) { continue }
            $job.Target = Get-UniqueFolderPath -Directory $job.Parent -Name $job.Entry.FolderName -Reserved $reserved
            [System.IO.Directory]::Move($job.Stage, $job.Target)
            if ($job.Status -ne "Incomplete") { $job.Status = "OK" }
            $job.Bytes = [long]((Get-ChildItem -LiteralPath $job.Target -File -Recurse -Force -ErrorAction SilentlyContinue | Measure-Object Length -Sum).Sum)
        }
    }
    finally {
        foreach ($staging in $stagings.Values) {
            if (-not (Test-Path -LiteralPath $staging)) { continue }
            try { Remove-FolderQuietly -Path $staging }
            catch { Write-Host "Could not remove the staging folder $staging : $($_.Exception.Message)" -ForegroundColor DarkYellow }
        }
    }

    return , $results
}

function Show-RestoreProjects {

    Write-Title "RESTORE PROJECTS"

    if (-not (Resolve-SevenZip)) { Wait-ReturnOrExit; return }

    $catalog = Get-ArchiveCatalog
    $entries = @($catalog.Projects | Where-Object { $_.Exists } | Sort-Object Project, @{ Expression = "Created"; Descending = $true })

    if ($entries.Count -eq 0) {
        Write-Host "No archived projects found in: $(ConvertTo-ListText (Get-ArchiveFolders) '(no archive folder exists yet)')" -ForegroundColor Red
        Wait-ReturnOrExit
        return
    }

    # --- 1. Archives ---
    $nameWidth = [Math]::Min(40, (@($entries | ForEach-Object { $_.Project.Length }) | Measure-Object -Maximum).Maximum)
    $items = foreach ($e in $entries) {
        $issue = Get-ArchiveIssue $e
        $poolNote = if ($issue) { "  [$($issue.ToUpper())]" } elseif ($e.PoolArchive) { "  (+ shared pool)" } else { "" }
        @{ Label = "{0} {1:yyyy-MM-dd HH:mm} {2,10} -> ~{3,-10} {4}{5}" -f $e.Project.PadRight($nameWidth), $e.Created, (Format-Size $e.ArchiveBytes), (Format-Size $e.RestoreBytes), $e.UnityVersion, $poolNote; Checked = $false }
    }

    $selection = Read-Checklist -Title "Select archives to restore (name, created, archive size -> restored size, Unity version)" -Items @($items)
    if ($null -eq $selection -or $selection.Count -eq 0) { return }
    $selected = @($selection | ForEach-Object { $entries[$_] })

    # --- 2. Options + plan ---
    $skipPool = $false
    $toOriginal = $false
    while ($true) {

        Clear-Host
        Write-Title "RESTORE OPTIONS"

        $restoreDir = $Config.RestoreDir
        $problem = if ($toOriginal) { "" } else { Test-RestoreDir $restoreDir }
        $reserved = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)

        if ($toOriginal) {
            Write-Host "Restore to     : ORIGINAL LOCATION (the folder each project was archived from)" -ForegroundColor White
            Write-Host "                 A project that is still there is restored next to it as <name>_2." -ForegroundColor DarkGray
        }
        else {
            Write-Host "Restore to     : restore folder $(Get-RestoreDirText)" -ForegroundColor White
            if ($problem) { Write-Host "  $problem" -ForegroundColor Red }
        }
        Write-Host ""

        $missingPool = @($selected | Where-Object { $_.PoolArchive -and (Get-ArchiveIssue $_) })
        $selected | Format-Table -AutoSize -Property Project,
        @{ Name = "Created"; Expression = { $_.Created.ToString("yyyy-MM-dd HH:mm") } },
        @{ Name = "Archive"; Expression = { Format-Size $_.ArchiveBytes }; Alignment = "Right" },
        @{ Name = "Restored"; Expression = { "~" + (Format-Size $_.RestoreBytes) }; Alignment = "Right" },
        @{ Name = "Shared files"; Expression = { if ($_.PooledFiles.Count) { "$($_.PooledFiles.Count) ($(Format-Size $_.PooledBytes))" } else { "-" } }; Alignment = "Right" },
        @{ Name = "Preset"; Expression = { $_.Preset } },
        @{ Name = "Restores to"; Expression = {
                if ($problem) { return "-" }
                $parent = Get-RestoreParent -Entry $_ -Destination $restoreDir -ToOriginal:$toOriginal
                $parentProblem = Test-RestoreParent $parent
                if ($parentProblem) { return "CANNOT: $parentProblem" }
                Get-UniqueFolderPath -Directory $parent -Name $_.FolderName -Reserved $reserved
            }
        } | Out-Host

        $needed = [long](($selected | Measure-Object RestoreBytes -Sum).Sum)
        Write-Host "Total restored size: ~$(Format-Size $needed)" -ForegroundColor Yellow
        if (-not $problem) {
            # Free space per target drive
            $byDrive = @{}
            foreach ($e in $selected) {
                $parent = Get-RestoreParent -Entry $e -Destination $restoreDir -ToOriginal:$toOriginal
                if (Test-RestoreParent $parent) { continue }
                $driveRoot = [System.IO.Path]::GetPathRoot((ConvertTo-NormalPath $parent))
                $byDrive[$driveRoot] = [long]$byDrive[$driveRoot] + $e.RestoreBytes
            }
            foreach ($driveRoot in $byDrive.Keys) {
                try {
                    $drive = [System.IO.DriveInfo]::new($driveRoot)
                    Write-Host "Free space on $($drive.Name): $(Format-Size $drive.AvailableFreeSpace) (~$(Format-Size $byDrive[$driveRoot]) will be written)" -ForegroundColor Gray
                    if ($drive.AvailableFreeSpace -lt $byDrive[$driveRoot]) { Write-Host "WARNING: not enough free space on $($drive.Name) for the restored projects." -ForegroundColor Red }
                }
                catch { Write-Host "Drive not available: $driveRoot" -ForegroundColor Red }
            }
        }

        $notRestorable = @($selected | Where-Object { $_.Preset -ne $Presets["Restorable"].Label })
        if ($notRestorable.Count -gt 0) {
            Write-Host "Not made with the 'Restorable project' preset (may not open in Unity as is): $(ConvertTo-ListText @($notRestorable.Project))" -ForegroundColor DarkYellow
        }
        if ($missingPool.Count -gt 0) {
            Write-Host "Shared pool missing for: $(ConvertTo-ListText @($missingPool.Project))" -ForegroundColor Red
            $poolText = if ($skipPool) { "restore them WITHOUT their pooled files (incomplete)" } else { "skip them" }
            Write-Host "  -> will $poolText" -ForegroundColor Red
        }

        Write-Host ""
        Write-Host "Enter - Start restoring" -ForegroundColor Green
        Write-Host "O     - Restore to: $(if ($toOriginal) { 'restore folder (switch back)' } else { 'original location (where each project was archived from)' })" -ForegroundColor Cyan
        Write-Host "D     - Change restore folder" -ForegroundColor Cyan
        if ($missingPool.Count -gt 0) { Write-Host "M     - Missing pool: skip those projects / restore them incomplete" -ForegroundColor Cyan }
        Write-Host "Esc   - Cancel" -ForegroundColor DarkGray

        Clear-KeyBuffer
        $key = Read-KeyPress
        switch ($key.Key) {
            "D" { [void](Set-RestoreDir) }
            "O" { $toOriginal = -not $toOriginal }
            "M" { $skipPool = -not $skipPool }
            "Escape" { return }
        }
        if ($key.Key -eq "Enter") {
            if ($problem) { [void](Set-RestoreDir); continue }
            break
        }
    }

    $toRestore = @($selected | Where-Object { $skipPool -or -not ($_.PoolArchive -and (Get-ArchiveIssue $_)) })
    if ($toRestore.Count -eq 0) {
        Write-Host "Nothing to restore." -ForegroundColor DarkYellow
        Wait-ReturnOrExit
        return
    }

    # --- 3. Restore ---
    $started = Get-Date
    try {
        $results = Restore-ArchivedProjects -Entries $toRestore -Destination $Config.RestoreDir -SkipPool:$skipPool -ToOriginal:$toOriginal
    }
    catch {
        Write-Host "Restore failed: $($_.Exception.Message)" -ForegroundColor Red
        Wait-ReturnOrExit
        return
    }
    Clear-ProjectCache

    # --- 4. Summary ---
    Write-Title "RESTORE SUMMARY"
    $results | Format-Table -AutoSize -Property Project, Status,
    @{ Name = "Size"; Expression = { if ($_.Bytes) { Format-Size $_.Bytes } else { "-" } }; Alignment = "Right" },
    @{ Name = "Folder"; Expression = { if ($_.Target) { $_.Target } else { "-" } } },
    Message | Out-Host

    $ok = @($results | Where-Object { $_.Status -eq "OK" }).Count
    Write-Host "$ok of $($results.Count) restored completely in $(Format-Duration ((Get-Date) - $started).TotalSeconds)." -ForegroundColor $(if ($ok -eq $results.Count) { "Green" } else { "DarkYellow" })
    Write-Host "Unity rebuilds the Library folder the first time a restored project is opened." -ForegroundColor DarkGray
    Wait-ReturnOrExit
}

# ============================================================
# Saved duplicate reports (DuplicateAssets_*.json, written by Duplicate Assets > E)
# ============================================================
function Get-DuplicateReports {
    # Newest first
    $files = foreach ($folder in (Get-ArchiveFolders)) { Get-ChildItem -LiteralPath $folder -Filter "DuplicateAssets_*.json" -File -ErrorAction SilentlyContinue }
    return , @($files | Sort-Object LastWriteTime -Descending)
}

function Import-DuplicateReport {
    # Loads a report into the same shape Find-DuplicateFiles returns, so Write-DuplicateGroups can show it
    param([string]$Path)

    $r = Get-Content -Raw -LiteralPath $Path | ConvertFrom-Json -AsHashtable
    # Longest project path first, so "D:\P\Game 2" is not matched by "D:\P\Game"
    $projectPaths = @(@(Get-ManifestValue $r "Projects" @()) | Sort-Object Length -Descending)

    $groups = foreach ($g in @(Get-ManifestValue $r "Groups" @())) {
        $files = foreach ($full in @(Get-ManifestValue $g "Files" @())) {
            $projectPath = $projectPaths | Where-Object { $full.StartsWith("$_\", [System.StringComparison]::OrdinalIgnoreCase) } | Select-Object -First 1
            if (-not $projectPath) { $projectPath = Split-Path $full -Parent }
            [PSCustomObject]@{ Project = Split-Path $projectPath -Leaf; ProjectPath = $projectPath; Root = Split-Path $projectPath -Parent; FullName = $full }
        }
        $files = @($files)
        [PSCustomObject]@{
            Name         = [string](Get-ManifestValue $g "Name" ([System.IO.Path]::GetFileName([string]$files[0].FullName)))
            SHA256       = [string](Get-ManifestValue $g "SHA256" "")
            Category     = [string](Get-ManifestValue $g "Category" "Other")
            Length       = [long](Get-ManifestValue $g "Bytes" 0)
            Copies       = [int](Get-ManifestValue $g "Copies" $files.Count)
            Wasted       = [long](Get-ManifestValue $g "Wasted" 0)
            ProjectCount = @($files | ForEach-Object { $_.ProjectPath } | Select-Object -Unique).Count
            Files        = $files
        }
    }

    return [PSCustomObject]@{
        Path        = $Path
        Created     = ConvertTo-ManifestDate (Get-ManifestValue $r "Created") (Get-Item -LiteralPath $Path).LastWriteTime
        MinBytes    = [long](Get-ManifestValue $r "MinBytes" 0)
        Projects    = $projectPaths
        WastedBytes = [long](Get-ManifestValue $r "WastedBytes" 0)
        Groups      = @($groups | Sort-Object Wasted -Descending)
    }
}

function Show-DuplicateReport {
    # Shows a saved duplicate report, with what happened to each project since (archived / still on disk)
    param($Catalog)

    $reports = Get-DuplicateReports
    if ($reports.Count -eq 0) {
        Write-Host ""
        Write-Host "No saved duplicate report. Create one with Duplicate Assets > E (Export)." -ForegroundColor DarkYellow
        Start-Sleep -Seconds 2
        return
    }

    $file = $reports[0]
    while ($true) {

        Clear-Host
        Write-Title "DUPLICATE REPORT"
        Write-Host "Loading $($file.Name)..." -ForegroundColor DarkCyan
        try { $report = Import-DuplicateReport -Path $file.FullName }
        catch {
            Write-Host "Could not read the report: $($_.Exception.Message)" -ForegroundColor Red
            Wait-ReturnOrExit
            return
        }

        # Archived = a manifest's SourcePath is this project folder
        $archived = @{}
        foreach ($p in $Catalog.Projects) { if ($p.SourcePath -and $p.Exists) { $archived[$p.SourcePath.TrimEnd("\")] = $p } }
        $statusOf = {
            param($projectPath)
            $a = $archived[$projectPath.TrimEnd("\")]
            $onDisk = Test-Path -LiteralPath $projectPath -PathType Container
            if ($a) { "archived$(if ($a.PoolArchive) { ' + pool' })$(if ($onDisk) { ', still on disk' })" }
            elseif ($onDisk) { "on disk, not archived" }
            else { "gone (not archived)" }
        }.GetNewClosure()

        Clear-Host
        Write-Title "DUPLICATE REPORT"
        $archivedCount = @($report.Projects | Where-Object { $archived.ContainsKey($_.TrimEnd("\")) }).Count
        $extraCopies = [long](($report.Groups | ForEach-Object { $_.Copies - 1 } | Measure-Object -Sum).Sum)
        Write-Host "Report            : $($file.FullName)" -ForegroundColor Gray
        Write-Host "Created           : $($report.Created.ToString('yyyy-MM-dd HH:mm'))  (files of $(Format-Size $report.MinBytes) or more)" -ForegroundColor White
        Write-Host "Projects compared : $($report.Projects.Count)  ($archivedCount archived since)" -ForegroundColor White
        Write-Host "Duplicate groups  : $($report.Groups.Count)  ($extraCopies extra copies)" -ForegroundColor White
        Write-Host "Wasted space      : $(Format-Size $report.WastedBytes)  (at the time of the report)" -ForegroundColor Yellow

        if ($report.Groups.Count -gt 0) {
            $multiRoot = @($report.Projects | ForEach-Object { Split-Path $_ -Parent } | Select-Object -Unique).Count -gt 1
            Write-DuplicateGroups -Groups $report.Groups -MultiRoot:$multiRoot -ProjectStatus { & $statusOf $_.ProjectPath }.GetNewClosure()
        }

        Write-Host ""
        if ($report.Groups.Count -gt 0) { Write-Host "D - Show every copy of one duplicate" -ForegroundColor Cyan }
        if ($reports.Count -gt 1) { Write-Host "R - Open another report ($($reports.Count) saved)" -ForegroundColor Cyan }
        Write-Host "Enter / Esc - Back to statistics" -ForegroundColor DarkGray

        while ($true) {
            Clear-KeyBuffer
            $key = Read-KeyPress
            if ($key.Key -eq "D" -and $report.Groups.Count -gt 0) { Show-DuplicateGroupPicker -Groups $report.Groups; break }
            if ($key.Key -eq "R" -and $reports.Count -gt 1) {
                $items = foreach ($r in $reports) { @{ Label = "{0}  {1,10}" -f $r.Name, (Format-Size $r.Length) } }
                $pick = Read-Checklist -Title "Pick a duplicate report" -Items @($items) -Single -Cursor ([Array]::IndexOf($reports, $file))
                if ($null -ne $pick) { $file = $reports[$pick[0]] }
                break
            }
            if ($key.Key -in @("Enter", "Escape")) { return }
        }
    }
}

# ============================================================
# Archive health check
# ============================================================
# Archives can go bad over the years (bad sectors on an old hard drive, a failed copy). The check
# reads every archive and compares its SHA256 with the one written to the manifest when the archive
# was created and verified. Same hash = the file is bit for bit what was verified, so it will restore.
# "Full" also test-extracts it with 7-Zip (much slower, needed for archives without a recorded hash).
# Results are kept in <archive folder>\.uat\health.json: { "<archive file>": { Checked, Mode, Result, Message } }.

$HealthRecheckDays = 90   # archives not checked for this long are preselected

function Get-HealthStorePath {
    param([string]$Folder)
    return (Join-Path (Join-Path $Folder ".uat") "health.json")
}

function Get-HealthStore {
    param([string]$Folder)
    $path = Get-HealthStorePath $Folder
    if (-not (Test-Path -LiteralPath $path)) { return [ordered]@{} }
    try {
        $store = Get-Content -Raw -LiteralPath $path | ConvertFrom-Json -AsHashtable
        if ($store -is [System.Collections.IDictionary]) { return $store }
    }
    catch { Write-Host "Health check results could not be read ($path) - they will be rewritten." -ForegroundColor DarkYellow }
    return [ordered]@{}
}

function Save-HealthResult {
    # Writes one archive's result right away, so an interrupted check keeps what it finished
    param($Entry, [System.Collections.IDictionary]$Result)
    $store = Get-HealthStore -Folder $Entry.Folder
    $store[$Entry.Archive] = $Result
    $path = Get-HealthStorePath $Entry.Folder
    New-Item -ItemType Directory -Path (Split-Path $path -Parent) -Force | Out-Null
    $store | ConvertTo-Json -Depth 3 | Set-Content -LiteralPath $path -Encoding utf8
    $Entry.Health = $Result
}

function Get-HealthText {
    # Short text for the statistics status column, or "" if never checked
    param($Entry)
    $h = $Entry.Health
    if ($null -eq $h) { return "" }
    $date = (ConvertTo-ManifestDate $h["Checked"] ([datetime]::MinValue)).ToString("yyyy-MM-dd")
    return "$($h["Result"]) ($date)"
}

function Test-HealthDue {
    param($Entry)
    $h = $Entry.Health
    if ($null -eq $h -or $h["Result"] -ne "OK") { return $true }
    $checked = ConvertTo-ManifestDate $h["Checked"] ([datetime]::MinValue)
    return ((Get-Date) - $checked).TotalDays -ge $HealthRecheckDays
}

function Test-EscapePressed {
    # Esc while a long check runs = stop after the current archive
    try {
        while ([Console]::KeyAvailable) { if ([Console]::ReadKey($true).Key -eq "Escape") { return $true } }
    }
    catch { }
    return $false
}

function Get-FileSha256 {
    # SHA256 of a file with a progress bar. $Progress tracks the bytes of the whole run (for overall % and time left).
    param([string]$Path, $Progress)

    $sha = [System.Security.Cryptography.SHA256]::Create()
    $buffer = [byte[]]::new(4MB)
    $stream = [System.IO.FileStream]::new($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::Read, 4MB, [System.IO.FileOptions]::SequentialScan)
    $name = [System.IO.Path]::GetFileName($Path)
    $lastUpdate = [datetime]::MinValue
    try {
        while (($read = $stream.Read($buffer, 0, $buffer.Length)) -gt 0) {
            [void]$sha.TransformBlock($buffer, 0, $read, $null, 0)
            $Progress.Done += $read
            if (((Get-Date) - $lastUpdate).TotalMilliseconds -ge 500) {
                $lastUpdate = Get-Date
                $seconds = [Math]::Max(0.001, ((Get-Date) - $Progress.Started).TotalSeconds)
                $speed = $Progress.Done / $seconds
                $left = if ($speed -gt 0) { Format-Duration (($Progress.Total - $Progress.Done) / $speed) } else { "?" }
                $percent = [int](100 * $Progress.Done / [Math]::Max([long]1, $Progress.Total))
                Write-Progress -Activity "Archive health check ($(Format-Size $speed)/s, about $left left - Esc stops after this archive)" `
                    -Status "$name  ($(Format-Size $stream.Position) of $(Format-Size $stream.Length))" -PercentComplete ([Math]::Min(100, $percent))
            }
        }
        [void]$sha.TransformFinalBlock($buffer, 0, 0)
        return [System.BitConverter]::ToString($sha.Hash).Replace("-", "")
    }
    finally {
        $stream.Dispose()
        $sha.Dispose()
    }
}

function Test-ArchiveHealth {
    # Non-interactive core: checks the entries (catalog projects and pools), saves and returns the results.
    # $Full also test-extracts with 7-Zip. Stops early (Cancelled = $true) when Esc is pressed.
    param([object[]]$Entries, [switch]$Full)

    if ($Full -and -not (Resolve-SevenZip)) { throw "7-Zip was not found." }

    $progress = [PSCustomObject]@{ Done = [long]0; Total = [long](($Entries | Where-Object { $_.Exists } | Measure-Object ArchiveBytes -Sum).Sum); Started = Get-Date }
    $results = [System.Collections.Generic.List[object]]::new()
    $cancelled = $false
    $index = 0

    try {
        foreach ($entry in $Entries) {

            if (Test-EscapePressed) { $cancelled = $true; break }
            $index++
            $name = if ($entry.PSObject.Properties["Project"]) { $entry.Project } else { "[Shared pool] $($entry.Archive)" }
            Write-Host "[$index/$($Entries.Count)] $name ($(Format-Size $entry.ArchiveBytes))" -ForegroundColor Yellow

            $result = [ordered]@{ Checked = (Get-Date).ToString("o"); Mode = $(if ($Full) { "Full" } else { "Quick" }); Result = "OK"; Message = "" }
            $notes = [System.Collections.Generic.List[string]]::new()

            if (-not $entry.Exists) {
                $result.Result = "MISSING"
                $notes.Add("the archive file is not in $($entry.Folder)")
            }
            else {
                try {
                    if ($entry.SHA256) {
                        $hash = Get-FileSha256 -Path $entry.ArchivePath -Progress $progress
                        if ($hash -ne $entry.SHA256) {
                            $result.Result = "CHANGED"
                            $notes.Add("SHA256 differs from the manifest: the file was damaged or replaced since it was archived")
                        }
                    }
                    else {
                        $progress.Done += $entry.ArchiveBytes
                        if (-not $Full) { $result.Result = "NO HASH"; $notes.Add("the manifest has no SHA256 - use a full check") }
                    }

                    if ($Full) {
                        Write-Host "  Test-extracting with 7-Zip..." -ForegroundColor DarkCyan
                        $exitCode = Invoke-SevenZip -WorkingDirectory $entry.Folder -Arguments @("t", $entry.ArchivePath, "-bso0", "-bsp1")
                        if ($exitCode -ne 0) {
                            $result.Result = "TEST FAILED"
                            $notes.Add("7-Zip test failed (exit code $exitCode): the archive cannot be fully extracted")
                        }
                        elseif ($result.Result -eq "CHANGED") { $notes.Add("but 7-Zip can still extract it") }
                        elseif ($result.Result -eq "OK" -and -not $entry.SHA256) { $notes.Add("7-Zip test passed (no hash to compare)") }
                    }
                }
                catch {
                    $result.Result = "UNREADABLE"
                    $notes.Add($_.Exception.Message)
                }
            }

            $result.Message = $notes -join "; "
            Save-HealthResult -Entry $entry -Result $result
            $results.Add([PSCustomObject]@{ Name = $name; Entry = $entry; Result = $result.Result; Message = $result.Message })

            $color = if ($result.Result -eq "OK") { "Green" } else { "Red" }
            Write-Host "  $($result.Result)$(if ($result.Message) { ': ' + $result.Message })" -ForegroundColor $color
        }
    }
    finally { Write-Progress -Activity "Archive health check" -Completed }

    return [PSCustomObject]@{ Results = $results; Cancelled = $cancelled; Seconds = ((Get-Date) - $progress.Started).TotalSeconds; Bytes = $progress.Done }
}

function Show-HealthCheck {

    param($Catalog)

    $entries = @(@($Catalog.Pools) + @($Catalog.Projects | Sort-Object Project))
    if ($entries.Count -eq 0) { return }

    # --- 1. Archives (preselected: never checked, last check not OK, or older than $HealthRecheckDays days) ---
    $nameWidth = [Math]::Min(45, (@($entries | ForEach-Object { if ($_.PSObject.Properties["Project"]) { $_.Project.Length } else { $_.Archive.Length + 16 } }) | Measure-Object -Maximum).Maximum)
    $items = foreach ($e in $entries) {
        $name = if ($e.PSObject.Properties["Project"]) { $e.Project } else { "[Shared pool] $($e.Archive)" }
        $last = Get-HealthText $e
        if (-not $last) { $last = "never checked" }
        if (-not $e.Exists) { $last = "ARCHIVE MISSING" }
        @{ Label = "{0} {1,10}  {2}" -f $name.PadRight($nameWidth).Substring(0, $nameWidth), (Format-Size $e.ArchiveBytes), $last; Checked = (Test-HealthDue $e) }
    }
    $selection = Read-Checklist -Title "Archives to check (preselected: never checked, problems, or not checked for $HealthRecheckDays days)" -Items @($items)
    if ($null -eq $selection -or $selection.Count -eq 0) { return }
    $selected = @($selection | ForEach-Object { $entries[$_] })

    # --- 2. Mode ---
    $total = [long](($selected | Where-Object { $_.Exists } | Measure-Object ArchiveBytes -Sum).Sum)
    $modeItems = @(
        @{ Label = "Quick - compare each archive's SHA256 with its manifest (reads $(Format-Size $total) once; finds any damage or change)" }
        @{ Label = "Full  - also test-extract with 7-Zip (much slower; also checks archives that have no recorded hash)" }
    )
    $mode = Read-Checklist -Title "Health check mode" -Items $modeItems -Single
    if ($null -eq $mode) { return }
    $full = $mode[0] -eq 1

    # --- 3. Check ---
    Clear-Host
    Write-Title "ARCHIVE HEALTH CHECK"
    Write-Host "$($selected.Count) archive(s), $(Format-Size $total). Press Esc to stop after the current archive." -ForegroundColor Gray
    Write-Host ""

    try { $run = Test-ArchiveHealth -Entries $selected -Full:$full }
    catch {
        Write-Host "Health check failed: $($_.Exception.Message)" -ForegroundColor Red
        Wait-ReturnOrExit
        return
    }

    # --- 4. Summary ---
    Write-Title "HEALTH CHECK SUMMARY"
    $run.Results | Format-Table -AutoSize -Property Name,
    @{ Name = "Size"; Expression = { Format-Size $_.Entry.ArchiveBytes }; Alignment = "Right" },
    Result, Message | Out-Host

    $problems = @($run.Results | Where-Object { $_.Result -ne "OK" })
    if ($run.Cancelled) { Write-Host "Stopped early: $($run.Results.Count) of $($selected.Count) archives checked." -ForegroundColor DarkYellow }
    Write-Host "Read $(Format-Size $run.Bytes) in $(Format-Duration $run.Seconds) ($(Format-Size ($run.Bytes / [Math]::Max(0.001, $run.Seconds)))/s)." -ForegroundColor Gray

    if ($problems.Count -eq 0) {
        Write-Host "All checked archives are healthy." -ForegroundColor Green
    }
    else {
        Write-Host "$($problems.Count) archive(s) have problems." -ForegroundColor Red
        Write-Host "If the original project still exists, archive it again. If you keep another copy of the archive" -ForegroundColor DarkYellow
        Write-Host "(another drive, a backup), copy it back over the damaged one and run the check again." -ForegroundColor DarkYellow
        $damagedPools = @($problems | Where-Object { -not $_.Entry.PSObject.Properties["Project"] })
        foreach ($p in $damagedPools) {
            Write-Host "Pool $($p.Entry.Archive) is used by $($p.Entry.Users.Count) archive(s): their shared files may not restore." -ForegroundColor Red
        }
    }
    Write-Host "Results are saved in <archive folder>\.uat\health.json and shown in Archive Statistics." -ForegroundColor DarkGray
    Wait-ReturnOrExit
}

# ============================================================
# Archive statistics
# ============================================================
function Get-UnityMajorVersion {
    # "6000.3.19f1" -> 6000, "2023.2.22f1" -> 2023; 0 if unknown
    param([string]$Version)
    $major = 0
    [void][int]::TryParse(([string]$Version -split '\.')[0], [ref]$major)
    return $major
}

function Get-UnityVersionColor {
    # Unity 6 (6000+) green, 2021-2023 yellow, older red
    param([string]$Version)
    $major = Get-UnityMajorVersion $Version
    if ($major -ge 6000) { return "Green" }
    if ($major -ge 2021) { return "Yellow" }
    if ($major -gt 0) { return "Red" }
    return "Gray"
}

function Format-UnityVersion {
    # Colored text for table cells (Format-Table measures the width without the color codes)
    param([string]$Version)
    return "$($PSStyle.Foreground.($(Get-UnityVersionColor $Version)))$Version$($PSStyle.Reset)"
}

function Get-PipelineShortName {
    param([string]$Pipeline)
    switch ($Pipeline) {
        "Built-in" { return "BIRP" }
        "" { return "?" }
        default { return $Pipeline }
    }
}

function Show-ArchiveStatistics {

    $sortModes = @("Size", "Name", "Date", "Pooled")
    $sortIndex = 0

    Write-Title "ARCHIVE STATISTICS"
    $catalog = Get-ArchiveCatalog
    $projects = @($catalog.Projects)
    $pools = @($catalog.Pools)

    if ($projects.Count -eq 0 -and $pools.Count -eq 0) {
        Write-Host "No archives found in: $(ConvertTo-ListText (Get-ArchiveFolders) '(no archive folder exists yet)')" -ForegroundColor DarkYellow
        Wait-ReturnOrExit
        return
    }

    # Each project's share of its pool archive: pool size split by how many pooled bytes each user takes from it
    foreach ($p in $projects) {
        $share = [long]0
        if ($p.Pool -and $p.Pool.Exists) {
            $refBytes = [long](($p.Pool.Users | Measure-Object PooledBytes -Sum).Sum)
            if ($refBytes -gt 0) { $share = [long]($p.Pool.ArchiveBytes * $p.PooledBytes / $refBytes) }
        }
        $p | Add-Member -NotePropertyName PoolShareBytes -NotePropertyValue $share -Force
        $p | Add-Member -NotePropertyName EffectiveBytes -NotePropertyValue ($p.ArchiveBytes + $share) -Force
        $p | Add-Member -NotePropertyName PooledPercent -NotePropertyValue ($p.PooledBytes / [Math]::Max([long]1, $p.RestoreBytes)) -Force
    }

    while ($true) {

        Clear-Host
        Write-Title "ARCHIVE STATISTICS"

        $presentProjects = @($projects | Where-Object { $_.Exists })
        $presentPools = @($pools | Where-Object { $_.Exists })
        $projectArchiveBytes = [long](($presentProjects | Measure-Object ArchiveBytes -Sum).Sum)
        $poolArchiveBytes = [long](($presentPools | Measure-Object ArchiveBytes -Sum).Sum)
        $onDisk = $projectArchiveBytes + $poolArchiveBytes
        $restoreTotal = [long](($presentProjects | Measure-Object RestoreBytes -Sum).Sum)
        $compressedInput = [long](($presentProjects | Measure-Object InputBytes -Sum).Sum) + [long](($presentPools | Measure-Object InputBytes -Sum).Sum)
        $uniqueNames = @($presentProjects | Group-Object Project)
        $olderCopies = @($uniqueNames | Where-Object { $_.Count -gt 1 } | ForEach-Object { $_.Group | Sort-Object Created -Descending | Select-Object -Skip 1 })

        Write-Host "Archive folders   : $(ConvertTo-ListText (Get-ArchiveFolders))" -ForegroundColor Gray
        Write-Host ("Projects          : {0} archives of {1} projects{2}" -f $presentProjects.Count, $uniqueNames.Count, $(if ($olderCopies.Count) { " ($($olderCopies.Count) older copies, $(Format-Size (($olderCopies | Measure-Object ArchiveBytes -Sum).Sum)))" } else { "" })) -ForegroundColor White
        Write-Host "Shared pools      : $($presentPools.Count) ($(Format-Size $poolArchiveBytes))" -ForegroundColor White
        Write-Host "Size on disk      : $(Format-Size $onDisk)  (project archives $(Format-Size $projectArchiveBytes) + pools $(Format-Size $poolArchiveBytes))" -ForegroundColor White
        Write-Host "Restored size     : $(Format-Size $restoreTotal)  (all archives restored, without Library)" -ForegroundColor White
        if ($restoreTotal -gt 0) {
            Write-Host ("Space saved       : {0}  (archives are {1:P0} of the restored size)" -f (Format-Size ($restoreTotal - $onDisk)), ($onDisk / $restoreTotal)) -ForegroundColor Green
        }
        if ($restoreTotal -gt $compressedInput) {
            Write-Host "Saved by pools    : $(Format-Size ($restoreTotal - $compressedInput)) of duplicate files stored once" -ForegroundColor Green
        }
        # Newest version first, each colored by age
        Write-Host "Unity versions    : " -ForegroundColor Gray -NoNewline
        $versionGroups = @($presentProjects | Group-Object { Get-UnityMajorVersion $_.UnityVersion } | Sort-Object { [int]$_.Name } -Descending)
        for ($i = 0; $i -lt $versionGroups.Count; $i++) {
            $g = $versionGroups[$i]
            $label = if ([int]$g.Name -gt 0) { $g.Name } else { "?" }
            Write-Host "$label x$($g.Count)" -ForegroundColor (Get-UnityVersionColor $g.Name) -NoNewline
            if ($i -lt $versionGroups.Count - 1) { Write-Host ", " -ForegroundColor Gray -NoNewline }
        }
        Write-Host ""
        $pipelines = ($presentProjects | Group-Object { Get-PipelineShortName $_.Pipeline } | Sort-Object Count -Descending | ForEach-Object { "$($_.Name) x$($_.Count)" }) -join ", "
        Write-Host "Render pipelines  : $pipelines" -ForegroundColor Gray
        $reports = Get-DuplicateReports
        $reportText = if ($reports.Count) { "$($reports.Count) saved (latest $($reports[0].LastWriteTime.ToString('yyyy-MM-dd HH:mm'))) - press D to view" } else { "none (Duplicate Assets > E saves one)" }
        Write-Host "Duplicate reports : $reportText" -ForegroundColor Gray
        $allEntries = @($projects) + @($pools)
        $healthProblems = @($allEntries | Where-Object { $_.Health -and $_.Health["Result"] -ne "OK" }).Count
        $neverChecked = @($allEntries | Where-Object { -not $_.Health }).Count
        $due = @($allEntries | Where-Object { Test-HealthDue $_ }).Count
        $checkedDates = @($allEntries | Where-Object { $_.Health } | ForEach-Object { ConvertTo-ManifestDate $_.Health["Checked"] ([datetime]::MinValue) })
        $healthText = if ($checkedDates.Count -eq 0) { "never run - press H to check all $($allEntries.Count) archives" }
        else { "$($checkedDates.Count - $healthProblems) OK, $healthProblems with problems, $neverChecked never checked; oldest check $((($checkedDates | Measure-Object -Minimum).Minimum).ToString('yyyy-MM-dd')) ($due due) - press H" }
        Write-Host "Health check      : $healthText" -ForegroundColor $(if ($healthProblems) { "Red" } elseif ($due) { "DarkYellow" } else { "Gray" })

        $sorted = switch ($sortModes[$sortIndex]) {
            "Size" { $projects | Sort-Object EffectiveBytes -Descending }
            "Name" { $projects | Sort-Object Project, Created }
            "Date" { $projects | Sort-Object Created -Descending }
            "Pooled" { $projects | Sort-Object PooledPercent -Descending }
        }

        Write-Host ""
        Write-Host "Projects (sorted by $($sortModes[$sortIndex].ToLower())). Pool share = this project's part of its pool archive; Ratio = (archive + pool share) / restored size" -ForegroundColor Cyan
        @($sorted) | Format-Table -AutoSize -Property Project,
        @{ Name = "Created"; Expression = { $_.Created.ToString("yyyy-MM-dd") } },
        @{ Name = "Unity"; Expression = { Format-UnityVersion $_.UnityVersion } },
        @{ Name = "Pipeline"; Expression = { Get-PipelineShortName $_.Pipeline } },
        @{ Name = "Archive"; Expression = { Format-Size $_.ArchiveBytes }; Alignment = "Right" },
        @{ Name = "Restored"; Expression = { Format-Size $_.RestoreBytes }; Alignment = "Right" },
        @{ Name = "In pool"; Expression = { if ($_.PooledBytes) { "{0:P0}" -f $_.PooledPercent } else { "-" } }; Alignment = "Right" },
        @{ Name = "Pool share"; Expression = { if ($_.PoolShareBytes) { Format-Size $_.PoolShareBytes } else { "-" } }; Alignment = "Right" },
        @{ Name = "Ratio"; Expression = { "{0:P0}" -f ($_.EffectiveBytes / [Math]::Max([long]1, $_.RestoreBytes)) }; Alignment = "Right" },
        @{ Name = "Status"; Expression = {
                $issue = Get-ArchiveIssue $_
                if ($issue) { return $issue.ToUpper() }
                if ($_.Pool -and $_.Pool.Health -and $_.Pool.Health["Result"] -ne "OK") { return "POOL $($_.Pool.Health["Result"])" }
                $health = Get-HealthText $_
                if ($health) { return $health }
                if (-not $_.Verified) { return "not verified" }
                "OK"
            }
        } | Out-Host

        if ($pools.Count -gt 0) {
            Write-Host "Shared pools" -ForegroundColor Cyan
            $pools | Format-Table -AutoSize -Property Archive,
            @{ Name = "Root"; Expression = { $_.Root } },
            @{ Name = "Files"; Expression = { "{0:N0}" -f $_.FileCount }; Alignment = "Right" },
            @{ Name = "Original"; Expression = { Format-Size $_.InputBytes }; Alignment = "Right" },
            @{ Name = "Archive"; Expression = { Format-Size $_.ArchiveBytes }; Alignment = "Right" },
            @{ Name = "Used by"; Expression = { "$($_.Users.Count) of $($_.UsedBy.Count) archives" } },
            @{ Name = "Status"; Expression = {
                    if (-not $_.Exists) { return "ARCHIVE MISSING" }
                    $health = Get-HealthText $_
                    $usage = if ($_.Users.Count -lt $_.UsedBy.Count) { "some users deleted, " } else { "" }
                    if ($health) { return "$usage$health" }
                    if (-not $_.Verified) { return "$($usage)not verified" }
                    "$($usage)OK"
                }
            } | Out-Host
        }

        Write-Host "S - Sort by: $($sortModes[($sortIndex + 1) % $sortModes.Count].ToLower()) (next)    D - Duplicate report    H - Health check    Enter - Back    Esc - Exit" -ForegroundColor DarkGray

        Clear-KeyBuffer
        $key = Read-KeyPress
        switch ($key.Key) {
            "S" { $sortIndex = ($sortIndex + 1) % $sortModes.Count }
            "D" { Show-DuplicateReport -Catalog $catalog }
            "H" { Show-HealthCheck -Catalog $catalog }
            "Enter" { return }
            "Escape" { Exit-Tool }
        }
    }
}
