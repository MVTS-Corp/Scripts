<#
.SYNOPSIS
    Sync-DellFirmwareRepo.ps1

.DESCRIPTION
    Builds and refreshes local, Lifecycle Controller compatible firmware
    repositories for a chosen set of Dell PowerEdge models, pulled directly
    from Dell's published catalog on downloads.dell.com.

    For each repository group in the config (for example g14 and g15), the
    script:
      1. Downloads Dell's current catalog (Catalog.xml.gz by default, the
         Lifecycle Controller catalog: BIOS and firmware only).
      2. Keeps only the update packages whose SupportedSystems list one of
         the group's models (matched on the model name Dell displays, for
         example R740 or T640).
      3. Downloads each package into <Destination>\<group>\<path in catalog>,
         skipping files that already exist and pass their hash check.
      4. Verifies every file against the hash in the catalog (SHA256 when the
         catalog provides it, otherwise MD5). A file that fails is deleted
         and retried, never kept.
      5. Writes a filtered Catalog.xml at the group root with baseLocation
         cleared, so Lifecycle Controller, iDRAC, or DSU can use the folder
         as a repository over HTTP, HTTPS, FTP, CIFS, or NFS.

    Why this exists instead of Dell Repository Manager (DRM): DRM is the
    canonical tool and is fine for one-off builds, but it is a GUI, it is
    not installed on every workstation, and it does not run unattended on a
    schedule without extra work. This script produces the same layout and
    can run headless.

    Known limit: Dell removed 9th through 13th generation servers from its
    current catalogs (end of support life). Models from those generations
    will match nothing and are reported as such. Use an archived repo (such
    as the updateyodell.net g13 mirror) for 13G.

    Catalog signature: Dell publishes a .sha512.sign signature beside each
    catalog. This script does NOT verify that signature (it needs GPG and
    Dell's public key). Integrity of each package rests on the hash in a
    catalog fetched over HTTPS from downloads.dell.com, and on the Dell
    signature embedded in each DUP, which Lifecycle Controller checks before
    applying it.

    Exit codes: 0 = success, 1 = config or pre-flight error,
    2 = one or more packages failed to download or verify,
    3 = a configured model matched nothing (warning-level, only when
        FailOnUnmatchedModel is true in the config).

.PARAMETER ConfigPath
    Path to the JSON config. See dell-firmware.example.json.

.PARAMETER ListOnly
    Download the catalog, show what would be fetched (counts and total size
    per group and per model), and stop. Nothing else is downloaded.

.NOTES
    Version : 1.1.0
    Date    : 2026-10-19
    Changes : 1.1.0 - Optional ComponentTypes filter (for example DRVR,
                      APAC) to pull OS drivers and apps from the
                      Enterprise catalog without re-downloading firmware.
              1.0.1 - Unmatched models now list similar model names found
              in the catalog, to catch naming differences or typos.
              1.0.0 - First -ListOnly run against Dell on 2026-10-18
              succeeded (catalog 26.10.15).
    Author  : Mahoning Valley Technology Solutions
    Tested  : Windows PowerShell 5.1 via runme.cmd. 2026-10-18: -ListOnly
              and full download (14 models, 704 packages, 15.43 GB, 0
              failures). 2026-10-19: re-run with 29 models (17.65 GB
              selection, existing files skipped after hash check, 0
              failures, exit 0). Parse-checked with pwsh 7.4.
    Requires: Windows PowerShell 5.1 or PowerShell 7+
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string]$ConfigPath,

    [switch]$ListOnly
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$ProgressPreference    = 'SilentlyContinue'   # Invoke-WebRequest is many times slower with the progress bar on 5.1

# --------------------------------------------------------------------------
# Logging
# --------------------------------------------------------------------------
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
    if ($Bytes -ge 1TB) { return '{0:N2} TB' -f ($Bytes / 1TB) }
    if ($Bytes -ge 1GB) { return '{0:N2} GB' -f ($Bytes / 1GB) }
    if ($Bytes -ge 1MB) { return '{0:N1} MB' -f ($Bytes / 1MB) }
    return '{0:N0} KB' -f ($Bytes / 1KB)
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

foreach ($req in 'Destination', 'Groups') {
    if (-not ($cfg.PSObject.Properties.Name -contains $req)) {
        Write-Log "Config is missing required key '$req'." 'ERROR'; exit 1
    }
}

$Destination          = [string]$cfg.Destination
$CatalogUrl           = if ($cfg.PSObject.Properties.Name -contains 'CatalogUrl' -and $cfg.CatalogUrl) { [string]$cfg.CatalogUrl } else { 'https://downloads.dell.com/catalog/Catalog.xml.gz' }
$MaxRetries           = if ($cfg.PSObject.Properties.Name -contains 'MaxRetries') { [int]$cfg.MaxRetries } else { 3 }
$TimeoutSec           = if ($cfg.PSObject.Properties.Name -contains 'TimeoutSec') { [int]$cfg.TimeoutSec } else { 600 }
$MinFreeGB            = if ($cfg.PSObject.Properties.Name -contains 'MinFreeGB') { [int]$cfg.MinFreeGB } else { 20 }
$FailOnUnmatchedModel = if ($cfg.PSObject.Properties.Name -contains 'FailOnUnmatchedModel') { [bool]$cfg.FailOnUnmatchedModel } else { $false }
$HeartbeatUrl         = if ($cfg.PSObject.Properties.Name -contains 'HeartbeatUrl') { [string]$cfg.HeartbeatUrl } else { '' }
$ComponentTypes       = @(if ($cfg.PSObject.Properties.Name -contains 'ComponentTypes') { $cfg.ComponentTypes | ForEach-Object { ([string]$_).Trim().ToUpperInvariant() } })

if (-not $CatalogUrl.StartsWith('https://')) {
    Write-Log "CatalogUrl must use HTTPS (fail closed): $CatalogUrl" 'ERROR'; exit 1
}

if (-not (Test-Path -LiteralPath $Destination)) {
    New-Item -ItemType Directory -Path $Destination -Force | Out-Null
}
$logDir = Join-Path $Destination '_logs'
New-Item -ItemType Directory -Path $logDir -Force | Out-Null
$script:LogFile = Join-Path $logDir ('sync-{0}.log' -f (Get-Date -Format 'yyyy-MM-dd_HHmmss'))

Write-Log "Sync-DellFirmwareRepo 1.1.0 starting. Config: $ConfigPath"
Write-Log "Destination: $Destination"
Write-Log "Catalog: $CatalogUrl"
if ($ListOnly) { Write-Log 'ListOnly mode: nothing will be downloaded except the catalog.' }
if ($ComponentTypes.Count) { Write-Log "Component types: $($ComponentTypes -join ', ') (all other types skipped)." }

# Windows PowerShell 5.1 may default to TLS 1.0; downloads.dell.com requires 1.2+.
try {
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
} catch {
    Write-Log "Could not enable TLS 1.2: $($_.Exception.Message)" 'ERROR'; exit 1
}

function Send-Heartbeat {
    param([ValidateSet('up', 'down')][string]$Status, [string]$Msg)
    if (-not $HeartbeatUrl) { return }
    try {
        $sep = if ($HeartbeatUrl.Contains('?')) { '&' } else { '?' }
        $url = '{0}{1}status={2}&msg={3}' -f $HeartbeatUrl, $sep, $Status, [uri]::EscapeDataString($Msg)
        Invoke-WebRequest -Uri $url -UseBasicParsing -TimeoutSec 30 | Out-Null
    } catch {
        Write-Log "Heartbeat failed: $($_.Exception.Message)" 'WARN'
    }
}

# --------------------------------------------------------------------------
# Helpers
# --------------------------------------------------------------------------
function Invoke-Download {
    param([string]$Url, [string]$OutFile)
    for ($i = 1; $i -le $MaxRetries; $i++) {
        try {
            Invoke-WebRequest -Uri $Url -OutFile $OutFile -UseBasicParsing -TimeoutSec $TimeoutSec
            return $true
        } catch {
            Write-Log "Download attempt $i of $MaxRetries failed for $Url : $($_.Exception.Message)" 'WARN'
            if (Test-Path -LiteralPath $OutFile) { Remove-Item -LiteralPath $OutFile -Force }
            if ($i -lt $MaxRetries) { Start-Sleep -Seconds ([math]::Min(60, 5 * $i * $i)) }
        }
    }
    return $false
}

function Test-FileHash {
    param([string]$Path, [string]$Algorithm, [string]$Expected)
    if (-not (Test-Path -LiteralPath $Path)) { return $false }
    if (-not $Expected) { return $false }   # fail closed: no hash, no trust
    $actual = (Get-FileHash -LiteralPath $Path -Algorithm $Algorithm).Hash
    return ($actual -ieq $Expected)
}

function Get-ComponentHash {
    # Prefer SHA256 from <Cryptography><Hash algorithm="SHA256">, fall back to the hashMD5 attribute.
    param([System.Xml.XmlElement]$Component)
    $sha = $Component.SelectSingleNode("Cryptography/Hash[translate(@algorithm,'sha','SHA')='SHA256']")
    if ($sha -and $sha.InnerText.Trim()) { return @{ Algorithm = 'SHA256'; Value = $sha.InnerText.Trim() } }
    $md5 = $Component.GetAttribute('hashMD5')
    if ($md5) { return @{ Algorithm = 'MD5'; Value = $md5 } }
    return $null
}

function Get-ModelNames {
    # Returns the display names of every model a node supports or targets.
    param([System.Xml.XmlNode]$Node, [string]$XPath)
    $names = @()
    foreach ($d in $Node.SelectNodes($XPath)) { $names += $d.InnerText.Trim().ToUpperInvariant() }
    return $names
}

# --------------------------------------------------------------------------
# Catalog
# --------------------------------------------------------------------------
$catDir = Join-Path $Destination '_catalog'
New-Item -ItemType Directory -Path $catDir -Force | Out-Null
$catGz  = Join-Path $catDir 'Catalog.xml.gz'
$catXml = Join-Path $catDir 'Catalog.xml'

Write-Log 'Downloading Dell catalog...'
if (-not (Invoke-Download -Url $CatalogUrl -OutFile $catGz)) {
    Write-Log 'Could not download the catalog. Stopping.' 'ERROR'
    Send-Heartbeat -Status down -Msg 'Catalog download failed'
    exit 1
}

try {
    $in  = [IO.File]::OpenRead($catGz)
    $gz  = New-Object IO.Compression.GZipStream($in, [IO.Compression.CompressionMode]::Decompress)
    $out = [IO.File]::Create($catXml)
    $gz.CopyTo($out)
} finally {
    if ($out) { $out.Dispose() }
    if ($gz)  { $gz.Dispose() }
    if ($in)  { $in.Dispose() }
}

$catalog = New-Object Xml.XmlDocument
$catalog.PreserveWhitespace = $false
$catalog.Load($catXml)
$manifest = $catalog.DocumentElement
if ($manifest.LocalName -ne 'Manifest') {
    Write-Log "Unexpected catalog root element '$($manifest.LocalName)'. Stopping." 'ERROR'; exit 1
}

$baseLocation = $manifest.GetAttribute('baseLocation')
if (-not $baseLocation) { $baseLocation = 'downloads.dell.com' }
$baseUrl = if ($baseLocation -match '^https?://') { $baseLocation -replace '^http://', 'https://' } else { "https://$baseLocation" }
$baseUrl = $baseUrl.TrimEnd('/')

$allComponents = @($manifest.SelectNodes('SoftwareComponent'))
$allBundles    = @($manifest.SelectNodes('SoftwareBundle'))

# Every distinct model name in the catalog, used to suggest near matches for unmatched models
$allModelNames = @($manifest.SelectNodes('SoftwareComponent/SupportedSystems/Brand/Model/Display') |
    ForEach-Object { $_.InnerText.Trim().ToUpperInvariant() } | Sort-Object -Unique)
Write-Log ("Catalog version {0}, released {1}: {2} components, {3} bundles." -f `
    $manifest.GetAttribute('version'), $manifest.GetAttribute('releaseID'), $allComponents.Count, $allBundles.Count)

# --------------------------------------------------------------------------
# Per group
# --------------------------------------------------------------------------
$failures   = 0
$unmatched  = @()
$grandBytes = 0

foreach ($groupProp in $cfg.Groups.PSObject.Properties) {
    $groupName = $groupProp.Name
    $models    = @($groupProp.Value | ForEach-Object { ([string]$_).Trim().ToUpperInvariant() })
    $groupDir  = Join-Path $Destination $groupName
    Write-Log "=== Group $groupName : $($models -join ', ') ==="

    $selected   = @()
    $perModel   = @{}
    foreach ($m in $models) { $perModel[$m] = 0 }

    foreach ($c in $allComponents) {
        if ($ComponentTypes.Count) {
            $ctNode = $c.SelectSingleNode('ComponentType')
            $ct = if ($ctNode) { $ctNode.GetAttribute('value').ToUpperInvariant() } else { '' }
            if ($ComponentTypes -notcontains $ct) { continue }
        }
        $supported = Get-ModelNames -Node $c -XPath 'SupportedSystems/Brand/Model/Display'
        $hits = @($supported | Where-Object { $models -contains $_ })
        if ($hits.Count -gt 0) {
            $selected += $c
            foreach ($h in ($hits | Select-Object -Unique)) { $perModel[$h]++ }
        }
    }

    foreach ($m in $models) {
        if ($perModel[$m] -eq 0) {
            $digits  = ($m -replace '[^0-9]', '')
            $similar = @($allModelNames | Where-Object { $digits -and $_.Contains($digits) })
            $hint    = if ($similar.Count) { "Similar names in catalog: $($similar -join ', ')" } else { 'No similar names in catalog (end of support, or the model name may not exist).' }
            Write-Log "Model $m matched no packages in the current catalog. $hint" 'WARN'
            $unmatched += "$groupName/$m"
        } else {
            Write-Log ("Model {0}: {1} packages" -f $m, $perModel[$m])
        }
    }

    $groupBytes = ($selected | ForEach-Object { [double]$_.GetAttribute('size') } | Measure-Object -Sum).Sum
    if (-not $groupBytes) { $groupBytes = 0 }
    $grandBytes += $groupBytes
    Write-Log ("Group {0}: {1} unique packages, {2} total." -f $groupName, $selected.Count, (Format-Size $groupBytes))

    if ($ListOnly -or $selected.Count -eq 0) { continue }

    # Free space check against what this group still needs
    $drive = (Get-Item -LiteralPath $Destination).PSDrive
    if ($drive -and $drive.Free -ne $null) {
        $needGB = [math]::Ceiling($groupBytes / 1GB) + $MinFreeGB
        if (($drive.Free / 1GB) -lt $needGB) {
            Write-Log ("Not enough free space on {0}: {1} free, need about {2} GB. Stopping." -f $drive.Name, (Format-Size $drive.Free), $needGB) 'ERROR'
            Send-Heartbeat -Status down -Msg "Low disk space for $groupName"
            exit 1
        }
    }

    $done = 0; $skipped = 0; $fetched = 0
    foreach ($c in $selected) {
        $done++
        $relPath = $c.GetAttribute('path')
        $hash    = Get-ComponentHash -Component $c
        if (-not $relPath) { Write-Log 'Component with no path attribute, skipped.' 'WARN'; continue }
        if (-not $hash) {
            Write-Log "No hash in catalog for $relPath. Refusing to download unverifiable file (fail closed)." 'ERROR'
            $failures++; continue
        }

        $localPath = Join-Path $groupDir ($relPath -replace '/', '\')
        $localDir  = Split-Path -Parent $localPath
        if (-not (Test-Path -LiteralPath $localDir)) { New-Item -ItemType Directory -Path $localDir -Force | Out-Null }

        if (Test-FileHash -Path $localPath -Algorithm $hash.Algorithm -Expected $hash.Value) {
            $skipped++; continue
        }

        $partial = "$localPath.partial"
        $url     = "$baseUrl/$relPath"
        $ok      = $false
        for ($attempt = 1; $attempt -le $MaxRetries -and -not $ok; $attempt++) {
            if (Invoke-Download -Url $url -OutFile $partial) {
                if (Test-FileHash -Path $partial -Algorithm $hash.Algorithm -Expected $hash.Value) {
                    Move-Item -LiteralPath $partial -Destination $localPath -Force
                    $ok = $true
                } else {
                    Write-Log "Hash mismatch ($($hash.Algorithm)) on $relPath, attempt $attempt. Deleting." 'WARN'
                    Remove-Item -LiteralPath $partial -Force -ErrorAction SilentlyContinue
                }
            }
        }
        if ($ok) {
            $fetched++
            Write-Log ("[{0}/{1}] {2}" -f $done, $selected.Count, $relPath) 'OK'
        } else {
            $failures++
            Write-Log "FAILED after $MaxRetries attempts: $relPath" 'ERROR'
        }
    }
    Write-Log ("Group {0} done: {1} downloaded, {2} already current, {3} failures so far overall." -f $groupName, $fetched, $skipped, $failures)

    # Filtered, LC-ready catalog at the group root
    $groupCat = $catalog.Clone()
    $gm       = $groupCat.DocumentElement
    $keep     = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    foreach ($c in $selected) { [void]$keep.Add($c.GetAttribute('path')) }

    foreach ($c in @($gm.SelectNodes('SoftwareComponent'))) {
        if (-not $keep.Contains($c.GetAttribute('path'))) { [void]$gm.RemoveChild($c) }
    }
    foreach ($b in @($gm.SelectNodes('SoftwareBundle'))) {
        $targets = Get-ModelNames -Node $b -XPath 'TargetSystems/Brand/Model/Display'
        if (-not (@($targets | Where-Object { $models -contains $_ }).Count)) { [void]$gm.RemoveChild($b) }
    }
    $gm.SetAttribute('baseLocation', '')
    $gm.SetAttribute('baseLocationAccessProtocols', 'HTTP,HTTPS,FTP,CIFS,NFS')
    $groupCat.Save((Join-Path $groupDir 'Catalog.xml'))
    Write-Log "Wrote $groupDir\Catalog.xml"
}

# --------------------------------------------------------------------------
# Summary
# --------------------------------------------------------------------------
Write-Log ("All groups: {0} total in catalog selection." -f (Format-Size $grandBytes))
if ($unmatched.Count) { Write-Log ("Unmatched models: {0}" -f ($unmatched -join ', ')) 'WARN' }

if ($ListOnly) {
    Write-Log 'ListOnly complete.' 'OK'
    exit 0
}

if ($failures -gt 0) {
    Write-Log "$failures package(s) failed. Re-run to retry; completed files are kept and skipped." 'ERROR'
    Send-Heartbeat -Status down -Msg "$failures package(s) failed"
    exit 2
}

if ($unmatched.Count -and $FailOnUnmatchedModel) {
    Send-Heartbeat -Status down -Msg "Unmatched models: $($unmatched -join ', ')"
    exit 3
}

Write-Log 'Sync complete, all packages verified.' 'OK'
Send-Heartbeat -Status up -Msg 'OK'
exit 0
