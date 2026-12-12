<#
.SYNOPSIS
    Get-DellExtras.ps1

.DESCRIPTION
    Downloads standalone Dell files that are not in the update catalogs
    (Server Update Utility ISO, Windows driver pack ISO, Dell Repository
    Manager, Dell System Update, and storage, switch and chassis firmware
    from the product support pages) and verifies existing copies.

    For each entry in the config's Items list:
      1. Skips the download if the target file already exists and its
         SHA256 matches.
      2. Otherwise downloads over HTTPS only (fail closed) to a .partial
         file, using BITS when available, falling back to
         Invoke-WebRequest.
      3. Verifies SHA256 against the value in the config: the one Dell
         publishes on the driver details page, or, for the few files where
         Dell publishes none, one pinned by MVTS from an independent
         download (marked in the item Name). A mismatch deletes the file
         and retries; a file is never kept unverified.

    For each entry in the config's VerifyExisting list, hashes a file that
    is already on disk (for example an older SUU ISO on the NAS) and reports
    OK or MISMATCH. Nothing is changed.

    Exit codes: 0 = success, 1 = config or pre-flight error,
    2 = one or more downloads or verifications failed.

.PARAMETER ConfigPath
    Path to the JSON config. See dell-extras.json.

.PARAMETER ListOnly
    Show each item, its expected size from the server, and whether it is
    already present. Downloads and hashes nothing.

.NOTES
    Version  : 1.1.0
    Date     : 2026-10-19
    Author   : Mahoning Valley Technology Solutions
    Changes  : 1.1.0 - File names are URL-decoded (%20 in a URL becomes a
               space on disk). Remote size falls back to a .NET HEAD
               request because PowerShell 7 drops Content-Length from
               Invoke-WebRequest HEAD responses.
               1.0.0 - Initial release.
    Tested   : 1.0.0 ran on Windows PowerShell 5.1 via runme-extras.cmd on
               2026-10-19 (5 items, 23.3 GB, 3 NAS ISOs verified, exit 0).
               1.1.0 smoke-tested with pwsh 7.4 in a Linux container
               (verified download, bad-hash rejection, rerun skip, list
               sizes against downloads.dell.com). Not yet run on Windows.
    Requires : Windows PowerShell 5.1 or PowerShell 7+
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string]$ConfigPath,

    [switch]$ListOnly
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$ProgressPreference    = 'SilentlyContinue'

$script:LogFile = $null

function Write-Log {
    param(
        [Parameter(Mandatory = $true)][string]$Message,
        [ValidateSet('INFO', 'WARN', 'ERROR', 'OK')][string]$Level = 'INFO'
    )
    $stamp = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
    $tz    = if ((Get-Date).IsDaylightSavingTime()) { 'EDT' } else { 'EST' }
    $line  = "$stamp $tz [$Level] $Message"
    switch ($Level) {
        'ERROR' { Write-Host $line -ForegroundColor Red }
        'WARN'  { Write-Host $line -ForegroundColor Yellow }
        'OK'    { Write-Host $line -ForegroundColor Green }
        default { Write-Host $line }
    }
    if ($script:LogFile) { Add-Content -LiteralPath $script:LogFile -Value $line -Encoding UTF8 }
}

function Format-Size {
    param([double]$Bytes)
    if ($Bytes -ge 1GB) { return '{0:N2} GB' -f ($Bytes / 1GB) }
    if ($Bytes -ge 1MB) { return '{0:N1} MB' -f ($Bytes / 1MB) }
    return '{0:N0} KB' -f ($Bytes / 1KB)
}

function Get-Sha256 {
    param([string]$Path)
    return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToUpperInvariant()
}

function Get-RemoteSize {
    param([string]$Url)
    try {
        $r = Invoke-WebRequest -Uri $Url -Method Head -UseBasicParsing -TimeoutSec 60
        $len = $r.Headers['Content-Length']
        if ($len -is [array]) { $len = $len[0] }
        if ($len) { return [double]$len }
    } catch {
        Write-Log "Could not read size for $Url : $($_.Exception.Message)" 'WARN'
    }
    # PowerShell 7 drops Content-Length from HEAD responses; ask .NET directly.
    try {
        $req = [System.Net.HttpWebRequest]::Create($Url)
        $req.Method  = 'HEAD'
        $req.Timeout = 60000
        $resp = $req.GetResponse()
        try { if ($resp.ContentLength -gt 0) { return [double]$resp.ContentLength } } finally { $resp.Close() }
    } catch { }
    return $null
}

function Invoke-Download {
    param([string]$Url, [string]$OutFile, [int]$TimeoutSec)
    if (Test-Path -LiteralPath $OutFile) { Remove-Item -LiteralPath $OutFile -Force }
    $bits = Get-Command -Name Start-BitsTransfer -ErrorAction SilentlyContinue
    if ($bits) {
        try {
            Start-BitsTransfer -Source $Url -Destination $OutFile -DisplayName 'Get-DellExtras' -ErrorAction Stop
            return
        } catch {
            Write-Log "BITS failed ($($_.Exception.Message)); falling back to Invoke-WebRequest." 'WARN'
            if (Test-Path -LiteralPath $OutFile) { Remove-Item -LiteralPath $OutFile -Force }
        }
    }
    Invoke-WebRequest -Uri $Url -OutFile $OutFile -UseBasicParsing -TimeoutSec $TimeoutSec
}

# --------------------------------------------------------------------------
# Config and pre-flight
# --------------------------------------------------------------------------
if (-not (Test-Path -LiteralPath $ConfigPath)) {
    Write-Log "Config not found: $ConfigPath" 'ERROR'; exit 1
}
try {
    $cfg = Get-Content -LiteralPath $ConfigPath -Raw | ConvertFrom-Json
} catch {
    Write-Log "Config is not valid JSON: $($_.Exception.Message)" 'ERROR'; exit 1
}
if (-not ($cfg.PSObject.Properties.Name -contains 'Destination')) {
    Write-Log "Config is missing required key 'Destination'." 'ERROR'; exit 1
}

$Destination    = [string]$cfg.Destination
$MaxRetries     = if ($cfg.PSObject.Properties.Name -contains 'MaxRetries') { [int]$cfg.MaxRetries } else { 3 }
$TimeoutSec     = if ($cfg.PSObject.Properties.Name -contains 'TimeoutSec') { [int]$cfg.TimeoutSec } else { 7200 }
$MinFreeGB      = if ($cfg.PSObject.Properties.Name -contains 'MinFreeGB') { [int]$cfg.MinFreeGB } else { 20 }
$Items          = if ($cfg.PSObject.Properties.Name -contains 'Items') { @($cfg.Items) } else { @() }
$VerifyExisting = if ($cfg.PSObject.Properties.Name -contains 'VerifyExisting') { @($cfg.VerifyExisting) } else { @() }

if (-not (Test-Path -LiteralPath $Destination)) {
    New-Item -ItemType Directory -Path $Destination -Force | Out-Null
}
$logDir = Join-Path $Destination '_logs'
New-Item -ItemType Directory -Path $logDir -Force | Out-Null
$script:LogFile = Join-Path $logDir ('extras-{0}.log' -f (Get-Date -Format 'yyyy-MM-dd_HHmmss'))

Write-Log "Get-DellExtras 1.1.0 starting. Config: $ConfigPath"
Write-Log "Destination: $Destination"
if ($ListOnly) { Write-Log 'ListOnly mode: nothing will be downloaded or hashed.' }

try {
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
} catch { }

# Validate every item before doing anything (fail closed)
$bad = 0
foreach ($it in $Items) {
    foreach ($k in 'Name', 'Url', 'Sha256', 'SubFolder') {
        if (-not ($it.PSObject.Properties.Name -contains $k) -or -not $it.$k) {
            Write-Log "Item is missing '$k': $($it | ConvertTo-Json -Compress)" 'ERROR'; $bad++
        }
    }
    if ($it.PSObject.Properties.Name -contains 'Url' -and $it.Url -and -not ([string]$it.Url).StartsWith('https://')) {
        Write-Log "Item URL must use HTTPS (fail closed): $($it.Url)" 'ERROR'; $bad++
    }
    if ($it.PSObject.Properties.Name -contains 'Sha256' -and $it.Sha256 -and ([string]$it.Sha256) -notmatch '^[0-9a-fA-F]{64}$') {
        Write-Log "Item SHA256 is not 64 hex characters: $($it.Name)" 'ERROR'; $bad++
    }
}
foreach ($v in $VerifyExisting) {
    if (-not $v.Path -or ([string]$v.Sha256) -notmatch '^[0-9a-fA-F]{64}$') {
        Write-Log "VerifyExisting entry needs Path and a 64-hex Sha256: $($v | ConvertTo-Json -Compress)" 'ERROR'; $bad++
    }
}
if ($bad) { Write-Log "$bad config problem(s). Stopping." 'ERROR'; exit 1 }

$failures = 0

# --------------------------------------------------------------------------
# Verify existing files
# --------------------------------------------------------------------------
foreach ($v in $VerifyExisting) {
    $path = [string]$v.Path
    $want = ([string]$v.Sha256).ToUpperInvariant()
    if (-not (Test-Path -LiteralPath $path)) {
        Write-Log "VERIFY MISSING: $path" 'ERROR'; $failures++; continue
    }
    $size = (Get-Item -LiteralPath $path).Length
    if ($ListOnly) { Write-Log ("VERIFY (list only): {0} ({1})" -f $path, (Format-Size $size)); continue }
    Write-Log ("Hashing {0} ({1})..." -f $path, (Format-Size $size))
    $got = Get-Sha256 -Path $path
    if ($got -eq $want) {
        Write-Log "VERIFY OK: $path" 'OK'
    } else {
        Write-Log "VERIFY MISMATCH: $path expected $want got $got" 'ERROR'; $failures++
    }
}

# --------------------------------------------------------------------------
# Items
# --------------------------------------------------------------------------
$total = 0
foreach ($it in $Items) {
    $url      = [string]$it.Url
    $want     = ([string]$it.Sha256).ToUpperInvariant()
    $fileName = [Uri]::UnescapeDataString([IO.Path]::GetFileName(([Uri]$url).AbsolutePath))
    $dir      = Join-Path $Destination ([string]$it.SubFolder)
    $target   = Join-Path $dir $fileName

    if (Test-Path -LiteralPath $target) {
        if ($ListOnly) { Write-Log ("PRESENT (not re-hashed in list mode): {0}" -f $target); continue }
        if ((Get-Sha256 -Path $target) -eq $want) {
            Write-Log "Already current: $($it.Name) -> $target" 'OK'; continue
        }
        Write-Log "Existing file failed hash check, re-downloading: $target" 'WARN'
    }

    $remote = Get-RemoteSize -Url $url
    if ($remote) { $total += $remote }
    $sizeText = if ($remote) { Format-Size $remote } else { 'size unknown' }

    if ($ListOnly) {
        Write-Log ("WOULD DOWNLOAD: {0} ({1}) -> {2}" -f $it.Name, $sizeText, $target)
        continue
    }

    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }

    $root = [IO.Path]::GetPathRoot((Resolve-Path -LiteralPath $dir).Path)
    $drive = Get-PSDrive -Name $root.Substring(0, 1) -ErrorAction SilentlyContinue
    if ($drive -and $remote -and ($drive.Free - $remote) -lt ($MinFreeGB * 1GB)) {
        Write-Log ("Not enough free space for {0} ({1}) while keeping {2} GB free. Skipping." -f $it.Name, $sizeText, $MinFreeGB) 'ERROR'
        $failures++; continue
    }

    $partial = "$target.partial"
    $ok = $false
    for ($attempt = 1; $attempt -le $MaxRetries -and -not $ok; $attempt++) {
        try {
            Write-Log ("Downloading {0} ({1}), attempt {2} of {3}..." -f $it.Name, $sizeText, $attempt, $MaxRetries)
            Invoke-Download -Url $url -OutFile $partial -TimeoutSec $TimeoutSec
            $got = Get-Sha256 -Path $partial
            if ($got -ne $want) { throw "SHA256 mismatch: expected $want got $got" }
            if (Test-Path -LiteralPath $target) { Remove-Item -LiteralPath $target -Force }
            Move-Item -LiteralPath $partial -Destination $target
            $ok = $true
            Write-Log "Verified and saved: $target" 'OK'
        } catch {
            Write-Log "Attempt $attempt failed for $($it.Name): $($_.Exception.Message)" 'WARN'
            if (Test-Path -LiteralPath $partial) { Remove-Item -LiteralPath $partial -Force }
            if ($attempt -lt $MaxRetries) { Start-Sleep -Seconds (15 * $attempt) }
        }
    }
    if (-not $ok) { Write-Log "FAILED: $($it.Name)" 'ERROR'; $failures++ }
}

if ($ListOnly -and $total) { Write-Log ("Total to download: {0}" -f (Format-Size $total)) }

if ($failures) {
    Write-Log "$failures item(s) failed. Re-run to retry; verified files are kept and skipped." 'ERROR'
    exit 2
}
if ($ListOnly) { Write-Log 'List complete. Nothing was downloaded or hashed.' 'OK'; exit 0 }
Write-Log 'Done, everything verified.' 'OK'
exit 0
