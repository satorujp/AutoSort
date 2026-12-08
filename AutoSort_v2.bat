@echo off
setlocal DisableDelayedExpansion
set "AUTOSORT_SELF=%~f0"
powershell.exe -NoLogo -NoProfile -Command "$p=$env:AUTOSORT_SELF; $lines=[IO.File]::ReadAllLines($p); $i=[Array]::IndexOf($lines,'# POWERSHELL_PAYLOAD'); if($i -lt 0){throw 'Missing script payload'}; & ([scriptblock]::Create(($lines[($i+1)..($lines.Length-1)] -join [Environment]::NewLine)))"
set "AUTOSORT_EXIT=%ERRORLEVEL%"
echo.
pause
exit /b %AUTOSORT_EXIT%
# POWERSHELL_PAYLOAD
$ErrorActionPreference = 'Stop'
$self = [IO.Path]::GetFullPath($env:AUTOSORT_SELF)
$root = [IO.Path]::GetDirectoryName($self)
$history = Join-Path $root '.autosort-history'

function Get-Existing([string]$path) {
    Get-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
}
function Is-Link($item) {
    return ($null -ne $item -and ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0)
}
function Assert-Folder([string]$path, [bool]$create) {
    $item = Get-Existing $path
    if ($null -eq $item -and $create) {
        [void][IO.Directory]::CreateDirectory($path)
        $item = Get-Item -LiteralPath $path -Force
    }
    if ($null -ne $item -and (-not $item.PSIsContainer -or (Is-Link $item))) {
        throw "Not a regular folder: $path"
    }
    if ($create -and $null -eq $item) { throw "Cannot create folder: $path" }
}
function Is-SafeName([string]$name) {
    return (-not [string]::IsNullOrWhiteSpace($name) -and $name -notin @('.', '..') -and
        $name.IndexOfAny([IO.Path]::GetInvalidFileNameChars()) -eq -1 -and
        $name -eq [IO.Path]::GetFileName($name) -and -not $name.EndsWith('.') -and -not $name.EndsWith(' '))
}
function Matches-File($item, $record) {
    return ($null -ne $item -and -not $item.PSIsContainer -and -not (Is-Link $item) -and
        [string]$item.Length -eq [string]$record.bytes -and
        [string]$item.LastWriteTimeUtc.Ticks -eq [string]$record.ticks)
}
function Add-Event([string]$log, $event) {
    $line = $event | ConvertTo-Json -Compress -Depth 5
    Add-Content -LiteralPath $log -Value $line -Encoding UTF8 -ErrorAction Stop
}
function New-Plan {
    $items = @(Get-ChildItem -LiteralPath $root -File | Sort-Object Name)
    $reserved = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $plan = New-Object 'System.Collections.Generic.List[object]'
    $skipped = 0
    foreach ($file in $items) {
        if ($file.FullName -ieq $self -or [string]::IsNullOrEmpty($file.Extension) -or (Is-Link $file)) { continue }
        try {
            $folder = $file.Extension.ToLowerInvariant()
            if (-not (Is-SafeName $folder) -or -not (Is-SafeName $file.Name)) { throw 'Unsupported file name' }
            $dir = Join-Path $root $folder
            Assert-Folder $dir $false
            $name = $file.Name
            $stem = [IO.Path]::GetFileNameWithoutExtension($file.Name)
            $n = 0
            while ($true) {
                $target = Join-Path $dir $name
                if ($null -eq (Get-Existing $target) -and -not $reserved.Contains($target)) { break }
                $n++
                if ($n -gt 100000) { throw 'Too many filename conflicts' }
                $name = '{0} ({1}){2}' -f $stem, $n, $file.Extension
            }
            [void]$reserved.Add($target)
            $plan.Add([pscustomobject]@{id=[guid]::NewGuid().ToString('N'); event='plan'; source=$file.Name; folder=$folder; destination=$name; bytes=[string]$file.Length; ticks=[string]$file.LastWriteTimeUtc.Ticks})
        } catch {
            $skipped++
            Write-Host ("[SKIP] {0}: {1}" -f $file.Name,$_.Exception.Message) -ForegroundColor Yellow
        }
    }
    return [pscustomobject]@{items=$plan.ToArray(); skipped=$skipped}
}
function Show-Plan($plan) {
    Write-Host "`nPreview (no files changed):" -ForegroundColor Cyan
    foreach ($record in $plan.items) {
        Write-Host ('  {0} -> {1}\{2}' -f $record.source,$record.folder,$record.destination)
    }
    Write-Host ("`nPlanned: {0} | Skipped due to errors: {1}" -f $plan.items.Count,$plan.skipped)
}
function Organize($plan) {
    if ($plan.items.Count -eq 0) { Write-Host 'Nothing to organize.'; return }
    if ((Read-Host 'Type YES to move these files') -cne 'YES') { Write-Host 'Cancelled. No files moved.'; return }
    Assert-Folder $history $true
    $log = Join-Path $history (([DateTime]::UtcNow.ToString('yyyyMMdd-HHmmss-fffffff')) + '-' + [guid]::NewGuid().ToString('N') + '.jsonl')
    # Create a fresh journal before any file is moved.
    $stream = [IO.File]::Open($log,[IO.FileMode]::CreateNew,[IO.FileAccess]::Write,[IO.FileShare]::Read)
    $stream.Dispose()
    $ok = 0; $failed = 0; $uncertain = 0
    foreach ($record in $plan.items) {
        $source = Join-Path $root $record.source
        $dir = Join-Path $root $record.folder
        $target = Join-Path $dir $record.destination
        try {
            if (-not (Matches-File (Get-Existing $source) $record)) { throw 'Source changed or disappeared after preview' }
            Assert-Folder $dir $true
            if ($null -ne (Get-Existing $target)) { throw 'Destination now exists; rerun preview' }
        } catch {
            $failed++; Write-Host ("[ERROR] {0}: {1}" -f $record.source,$_.Exception.Message) -ForegroundColor Red; continue
        }
        try { Add-Event $log $record } catch {
            $failed++; Write-Host 'Journal write failed; stopping before the next move.' -ForegroundColor Red; break
        }
        try {
            # The two-argument File.Move never replaces an existing file.
            [IO.File]::Move($source,$target)
        } catch {
            $failed++
            Write-Host ("[ERROR] {0}: {1}" -f $record.source,$_.Exception.Message) -ForegroundColor Red
            try { Add-Event $log @{event='failed';id=$record.id} } catch { Write-Host 'Journal write failed; stopping.' -ForegroundColor Red; break }
            continue
        }
        try { Add-Event $log @{event='moved';id=$record.id} } catch {
            $uncertain++; Write-Host "Moved but could not record completion: $target. Keep the journal for manual recovery." -ForegroundColor Red; break
        }
        $ok++; Write-Host ("[OK] {0} -> {1}\{2}" -f $record.source,$record.folder,$record.destination) -ForegroundColor Green
    }
    Write-Host ("`nRecorded moves: {0} | Errors: {1} | Unconfirmed moves: {2} | Not attempted: {3}" -f $ok,$failed,$uncertain,($plan.items.Count-$ok-$failed-$uncertain))
    Write-Host "Undo journal: $log"
}
function Find-Undo {
    Assert-Folder $history $false
    if ($null -eq (Get-Existing $history)) { return }
    $logs = @(Get-ChildItem -LiteralPath $history -Filter '*.jsonl' -File | Sort-Object Name -Descending)
    foreach ($log in $logs) {
        if (Is-Link $log) { Write-Host "Skipping linked journal: $($log.Name)" -ForegroundColor Yellow; continue }
        $plans = @{}; $status = @{}
        $order = New-Object 'System.Collections.Generic.List[string]'
        try {
            foreach ($line in (Get-Content -LiteralPath $log.FullName -Encoding UTF8)) {
                if ([string]::IsNullOrWhiteSpace($line)) { continue }
                $event = $line | ConvertFrom-Json -ErrorAction Stop
                if ($event.event -eq 'plan') {
                    $plans[$event.id] = $event; $status[$event.id] = 'plan'; $order.Add([string]$event.id)
                } elseif ($plans.ContainsKey($event.id) -and $event.event -in @('moved','failed','undone')) {
                    $status[$event.id] = $event.event
                }
            }
        } catch {
            Write-Host "Cannot read journal $($log.Name). Undo stopped to avoid acting on incomplete history." -ForegroundColor Red
            return
        }
        $active = New-Object 'System.Collections.Generic.List[object]'
        for ($i = $order.Count-1; $i -ge 0; $i--) {
            $id = $order[$i]
            if ($status[$id] -eq 'plan') {
                Write-Host ("Unconfirmed operation in {0}: {1}. Check the journal and files manually." -f $log.Name,$plans[$id].source) -ForegroundColor Yellow
            } elseif ($status[$id] -eq 'moved') { $active.Add($plans[$id]) }
        }
        if ($active.Count -gt 0) { return [pscustomobject]@{log=$log.FullName;items=$active.ToArray()} }
    }
}
function Undo-Latest {
    $session = Find-Undo
    if ($null -eq $session) { Write-Host 'No recorded moves available to undo.'; return }
    Write-Host "`nUndo preview (latest session with outstanding moves):" -ForegroundColor Cyan
    foreach ($record in $session.items) { Write-Host ('  {0}\{1} -> {2}' -f $record.folder,$record.destination,$record.source) }
    if ((Read-Host 'Type YES to restore these files') -cne 'YES') { Write-Host 'Cancelled.'; return }
    $ok = 0; $failed = 0; $uncertain = 0
    foreach ($record in $session.items) {
        try {
            if (-not (Is-SafeName $record.source) -or -not (Is-SafeName $record.folder) -or -not (Is-SafeName $record.destination)) { throw 'Invalid journal path' }
            if ([IO.Path]::GetExtension($record.source) -ine $record.folder -or [IO.Path]::GetExtension($record.destination) -ine $record.folder) { throw 'Invalid journal extension' }
            $source = Join-Path $root $record.source
            $dir = Join-Path $root $record.folder
            $target = Join-Path $dir $record.destination
            if ($source -ieq $self) { throw 'Cannot restore over the running script' }
            Assert-Folder $dir $false
            if ($null -ne (Get-Existing $source)) { throw 'Original name is occupied; no overwrite performed' }
            if (-not (Matches-File (Get-Existing $target) $record)) { throw 'Organized file missing, changed, or linked; skipped for safety' }
            [IO.File]::Move($target,$source)
        } catch {
            $failed++; Write-Host ("[SKIP] {0}: {1}" -f $record.source,$_.Exception.Message) -ForegroundColor Yellow; continue
        }
        try { Add-Event $session.log @{event='undone';id=$record.id} } catch {
            $uncertain++; Write-Host "Restored $source but journal update failed; stopping." -ForegroundColor Red; break
        }
        $ok++; Write-Host "[RESTORED] $($record.source)" -ForegroundColor Green
    }
    Write-Host ("`nRestored: {0} | Skipped/errors: {1} | Unconfirmed: {2} | Not attempted: {3}" -f $ok,$failed,$uncertain,($session.items.Count-$ok-$failed-$uncertain))
    Write-Host 'Folders are retained; no folders or files are deleted.'
}

try {
    Write-Host 'AutoSort v2.0 - Windows File Organizer' -ForegroundColor Cyan
    Write-Host "Target folder: $root"
    Write-Host 'Only visible, top-level files with extensions are included. The running script and links are excluded.'
    do {
        Write-Host "`n1. Preview only`n2. Preview and organize`n3. Undo latest recorded session`n4. Exit"
        $choice = Read-Host 'Select 1-4'
        switch ($choice) {
            '1' { $plan = New-Plan; Show-Plan $plan }
            '2' { $plan = New-Plan; Show-Plan $plan; Organize $plan }
            '3' { Undo-Latest }
            '4' { Write-Host 'Exiting AutoSort.' }
            default { Write-Host 'Please select 1, 2, 3, or 4.' -ForegroundColor Yellow }
        }
    } while ($choice -ne '4')
} catch {
    Write-Host ("[FATAL] {0}" -f $_.Exception.Message) -ForegroundColor Red
    exit 1
}
