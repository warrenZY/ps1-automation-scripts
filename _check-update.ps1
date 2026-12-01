#Requires -Version 5.1
<#
.SYNOPSIS
    Checks and updates locally existing *.ps1 scripts and README.md against GitHub.
.DESCRIPTION
    Compares local files against https://github.com/warrenZY/ps1-automation-scripts.
    Detects both content changes and filename casing mismatches (e.g. readme.md vs README.md),
    and safely updates files while preserving GitHub canonical casing on Windows NTFS.
#>

[CmdletBinding()]
param(
    [string]$TargetDir = '',   # Empty = current directory; or pass explicit directory
    [string]$RepoOwner = 'warrenZY',
    [string]$RepoName  = 'ps1-automation-scripts',
    [string]$Branch    = 'main',
    [string[]]$Exclude = @(),
    [switch]$Apply,
    [switch]$CheckOnly
)

if ([string]::IsNullOrWhiteSpace($TargetDir)) {
    $TargetDir = if ($PSScriptRoot) { $PSScriptRoot } else { (Get-Location).Path }
}

[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

$apiBase = "https://api.github.com/repos/$RepoOwner/$RepoName"
$rawBase = "https://raw.githubusercontent.com/$RepoOwner/$RepoName/$Branch"

function Write-UpdaterLog {
    param(
        [string]$Message,
        [ValidateSet('INFO','OK','UPDATE','WARN','ERROR','DONE')]
        [string]$Level = 'INFO'
    )
    $line = "[$Level] $Message"
    switch ($Level) {
        'ERROR'  { Write-Host $line -ForegroundColor Red }
        'WARN'   { Write-Host $line -ForegroundColor Yellow }
        'UPDATE' { Write-Host $line -ForegroundColor Yellow }
        'DONE'   { Write-Host $line -ForegroundColor Green }
        default  { Write-Host $line }
    }
}

function Invoke-GitHubJson {
    param([Parameter(Mandatory = $true)][string]$Url)
    $headers = @{
        'User-Agent' = 'ps1-automation-updater/1.0'
        'Accept'     = 'application/vnd.github+json'
    }
    return Invoke-RestMethod -Uri $Url -Method Get -Headers $headers -TimeoutSec 20 -ErrorAction Stop
}

function Get-RemoteRawBytes {
    param([Parameter(Mandatory = $true)][string]$Url)
    $wc = New-Object System.Net.WebClient
    try {
        $wc.Headers.Add('User-Agent', 'ps1-automation-updater/1.0')
        return $wc.DownloadData($Url)
    } finally {
        $wc.Dispose()
    }
}

function Get-GitBlobSha1 {
    param([Parameter(Mandatory = $true)][byte[]]$Bytes)
    $header = [System.Text.Encoding]::ASCII.GetBytes("blob $($Bytes.Length)`0")
    $sha1   = [System.Security.Cryptography.SHA1]::Create()
    try {
        $buf = New-Object byte[] ($header.Length + $Bytes.Length)
        [Array]::Copy($header, 0, $buf, 0, $header.Length)
        [Array]::Copy($Bytes, 0, $buf, $header.Length, $Bytes.Length)
        $hash = $sha1.ComputeHash($buf)
        return ([System.BitConverter]::ToString($hash) -replace '-', '').ToLowerInvariant()
    } finally {
        $sha1.Dispose()
    }
}

function Test-LocalMatchesRemoteSha {
    param(
        [Parameter(Mandatory = $true)][string]$LocalPath,
        [Parameter(Mandatory = $true)][string]$RemoteSha
    )
    $rawBytes = [System.IO.File]::ReadAllBytes($LocalPath)
    if ((Get-GitBlobSha1 -Bytes $rawBytes) -eq $RemoteSha) { return $true }

    $hasBom = ($rawBytes.Length -ge 3 -and $rawBytes[0] -eq 0xEF -and $rawBytes[1] -eq 0xBB -and $rawBytes[2] -eq 0xBF)
    $noBomBytes = if ($hasBom) {
        $b = New-Object byte[] ($rawBytes.Length - 3)
        [Array]::Copy($rawBytes, 3, $b, 0, $b.Length)
        $b
    } else {
        $rawBytes
    }
    if ($hasBom -and (Get-GitBlobSha1 -Bytes $noBomBytes) -eq $RemoteSha) { return $true }

    $textNoBom = [System.Text.Encoding]::UTF8.GetString($noBomBytes)
    $lfBytes   = [System.Text.Encoding]::UTF8.GetBytes($textNoBom.Replace("`r`n", "`n"))
    if ((Get-GitBlobSha1 -Bytes $lfBytes) -eq $RemoteSha) { return $true }

    if ($hasBom) {
        $bomLf = New-Object byte[] (3 + $lfBytes.Length)
        $bomLf[0] = 0xEF; $bomLf[1] = 0xBB; $bomLf[2] = 0xBF
        [Array]::Copy($lfBytes, 0, $bomLf, 3, $lfBytes.Length)
        if ((Get-GitBlobSha1 -Bytes $bomLf) -eq $RemoteSha) { return $true }
    }
    return $false
}

function Save-FileBytesAtomicWithCase {
    param(
        [Parameter(Mandatory = $true)][string]$CurrentPath,
        [Parameter(Mandatory = $true)][string]$CanonicalPath,
        [Parameter(Mandatory = $true)][byte[]]$Bytes,
        [bool]$EnsureUtf8Bom = $false
    )
    $outBytes = $Bytes
    if ($EnsureUtf8Bom) {
        $hasBom = ($Bytes.Length -ge 3 -and $Bytes[0] -eq 0xEF -and $Bytes[1] -eq 0xBB -and $Bytes[2] -eq 0xBF)
        if (-not $hasBom) {
            $outBytes = New-Object byte[] (3 + $Bytes.Length)
            $outBytes[0] = 0xEF; $outBytes[1] = 0xBB; $outBytes[2] = 0xBF
            [Array]::Copy($Bytes, 0, $outBytes, 3, $Bytes.Length)
        }
    }

    $parentDir = Split-Path -Path $CanonicalPath -Parent
    if (-not (Test-Path -LiteralPath $parentDir)) {
        $null = New-Item -ItemType Directory -Path $parentDir -Force
    }

    $tmp = "$CanonicalPath.tmp"
    [System.IO.File]::WriteAllBytes($tmp, $outBytes)

    if (Test-Path -LiteralPath $CurrentPath) {
        # Intermediate rename to defeat NTFS directory tunneling case restoration
        $tempHold = "$CurrentPath.casetmp_$([Guid]::NewGuid().ToString('N'))"
        Move-Item -LiteralPath $CurrentPath -Destination $tempHold -Force
        try {
            Move-Item -LiteralPath $tmp -Destination $CanonicalPath -Force
        } catch {
            Move-Item -LiteralPath $tempHold -Destination $CurrentPath -Force -ErrorAction SilentlyContinue
            throw
        } finally {
            Remove-Item -LiteralPath $tempHold -Force -ErrorAction SilentlyContinue
        }
    } else {
        Move-Item -LiteralPath $tmp -Destination $CanonicalPath -Force
    }
}

# ---------------------------------------------------------------------
# Main Flow
# ---------------------------------------------------------------------
Write-UpdaterLog "=== Script Update Check ($RepoOwner/$RepoName@$Branch) ===" 'INFO'
Write-UpdaterLog "Target: $TargetDir" 'INFO'
Write-Host ''

if (-not (Test-Path -LiteralPath $TargetDir -PathType Container)) {
    Write-UpdaterLog "Target directory not found: $TargetDir" 'ERROR'
    exit 1
}

$targetDirFull = (Resolve-Path -LiteralPath $TargetDir).Path.TrimEnd('\')

$localFiles = @(Get-ChildItem -LiteralPath $targetDirFull -File -Recurse | Where-Object {
    $rel = $_.FullName.Substring($targetDirFull.Length + 1)
    ($_.Extension -ieq '.ps1' -or $_.Name -ieq 'README.md') -and
    ($rel -notlike 'logs\*') -and
    ($rel -notlike 'backup\*') -and
    ($rel -notlike '.git\*')
} | Sort-Object FullName)

if ($localFiles.Count -eq 0) {
    Write-UpdaterLog 'No trackable local files (*.ps1 / README.md) found.' 'WARN'
    exit 0
}

try {
    $commitInfo = Invoke-GitHubJson -Url "$apiBase/commits/$Branch"
    $shortSha   = ([string]$commitInfo.sha).Substring(0, [Math]::Min(7, ([string]$commitInfo.sha).Length))
    $commitDate = ([DateTimeOffset]$commitInfo.commit.committer.date).ToOffset([TimeSpan]::FromHours(8)).ToString('yyyy-MM-dd HH:mm')
    $commitMsg  = (([string]$commitInfo.commit.message) -split "`r?`n")[0]
    Write-UpdaterLog "Latest commit: $shortSha ($commitDate) - $commitMsg" 'INFO'

    $treeResp = Invoke-GitHubJson -Url "$apiBase/git/trees/$Branch`?recursive=1"
    if ($treeResp.truncated) { Write-UpdaterLog 'GitHub tree response was truncated.' 'WARN' }

    $remoteMap = New-Object System.Collections.Hashtable ([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($entry in @($treeResp.tree)) {
        if ($entry.type -eq 'blob') {
            $p = [string]$entry.path
            if ($p.EndsWith('.ps1', [System.StringComparison]::OrdinalIgnoreCase) -or $p -ieq 'README.md') {
                $remoteMap[$p] = @{
                    Path = $p
                    Sha  = ([string]$entry.sha).ToLowerInvariant()
                }
            }
        }
    }
} catch {
    Write-UpdaterLog "Failed to query GitHub: $($_.Exception.Message)" 'ERROR'
    exit 1
}

Write-Host ''
$pendingUpdates = @()
$upToDateCount  = 0

foreach ($lf in $localFiles) {
    $relWin = $lf.FullName.Substring($targetDirFull.Length + 1)
    $relGit = $relWin -replace '\\', '/'

    if ($Exclude -contains $relGit -or $Exclude -contains $lf.Name) { continue }
    if (-not $remoteMap.ContainsKey($relGit)) {
        Write-UpdaterLog "  [LOCAL]  $relGit (not in remote repo, skipped)" 'INFO'
        continue
    }

    $remoteEntry   = $remoteMap[$relGit]
    $matchesSha    = Test-LocalMatchesRemoteSha -LocalPath $lf.FullName -RemoteSha $remoteEntry.Sha
    $relLocalExact = $relWin -replace '\\', '/'
    $caseMatches   = ($relLocalExact -ceq $remoteEntry.Path)

    if ($matchesSha -and $caseMatches) {
        Write-UpdaterLog "  [OK]     $($remoteEntry.Path)" 'INFO'
        $upToDateCount++
    } elseif ($matchesSha -and (-not $caseMatches)) {
        Write-UpdaterLog "  [CASE]   $($remoteEntry.Path) (case fix '$relLocalExact' -> '$($remoteEntry.Path)')" 'UPDATE'
        $pendingUpdates += [PSCustomObject]@{
            RemotePath = $remoteEntry.Path
            Sha        = $remoteEntry.Sha
            LocalPath  = $lf.FullName
            Reason     = 'CASE'
        }
    } else {
        $tag = if (-not $caseMatches) { "(update + case fix '$relLocalExact' -> '$($remoteEntry.Path)')" } else { "(update available)" }
        Write-UpdaterLog "  [DIFF]   $($remoteEntry.Path) $tag" 'UPDATE'
        $pendingUpdates += [PSCustomObject]@{
            RemotePath = $remoteEntry.Path
            Sha        = $remoteEntry.Sha
            LocalPath  = $lf.FullName
            Reason     = 'DIFF'
        }
    }
}

Write-Host ''
Write-UpdaterLog "Summary: $upToDateCount up to date, $($pendingUpdates.Count) update(s) available." 'INFO'

if ($pendingUpdates.Count -eq 0) {
    Write-UpdaterLog 'All matching local files are up to date.' 'DONE'
    exit 0
}

if ($CheckOnly) { exit 0 }

$shouldApply = [bool]$Apply
if (-not $shouldApply) {
    $isInteractive = [Environment]::UserInteractive -and ($Host.Name -ne 'ServerRemoteHost')
    if (-not $isInteractive) {
        Write-UpdaterLog 'Non-interactive session without -Apply; check only.' 'WARN'
        exit 0
    }
    $ans = Read-Host 'Apply updates now? Existing files will be backed up to backup\ [y/N]'
    $shouldApply = ($ans -match '^(y|yes)$')
}

if (-not $shouldApply) {
    Write-UpdaterLog 'Update skipped by user.' 'INFO'
    exit 0
}

$backupRoot = Join-Path -Path $targetDirFull -ChildPath ("backup\{0:yyyyMMdd_HHmmss}" -f (Get-Date))
$failed     = 0
$updated    = 0

Write-Host ''
foreach ($item in $pendingUpdates) {
    $escapedPath = (($item.RemotePath -split '/') | ForEach-Object { [System.Uri]::EscapeDataString($_) }) -join '/'
    $rawUrl      = "$rawBase/$escapedPath"

    try {
        $bytes     = Get-RemoteRawBytes -Url $rawUrl
        $actualSha = Get-GitBlobSha1 -Bytes $bytes
        if ($actualSha -ne $item.Sha) {
            throw "SHA mismatch (expected $($item.Sha), got $actualSha)"
        }

        # Backup current local file
        $bakPath = Join-Path -Path $backupRoot -ChildPath ($item.RemotePath -replace '/', '\')
        $bakDir  = Split-Path -Path $bakPath -Parent
        if (-not (Test-Path -LiteralPath $bakDir)) {
            $null = New-Item -ItemType Directory -Path $bakDir -Force
        }
        Copy-Item -LiteralPath $item.LocalPath -Destination $bakPath -Force -ErrorAction Stop

        $canonicalPath = Join-Path -Path $targetDirFull -ChildPath ($item.RemotePath -replace '/', '\')
        $isPs1         = $item.RemotePath.EndsWith('.ps1', [System.StringComparison]::OrdinalIgnoreCase)

        Save-FileBytesAtomicWithCase -CurrentPath $item.LocalPath -CanonicalPath $canonicalPath -Bytes $bytes -EnsureUtf8Bom:$isPs1
        $updated++
        Write-UpdaterLog "Updated: $($item.RemotePath)" 'OK'
    } catch {
        $failed++
        Write-UpdaterLog "Failed: $($item.RemotePath) -> $($_.Exception.Message)" 'ERROR'
    }
}

Write-Host ''
if ($updated -gt 0 -and (Test-Path -LiteralPath $backupRoot)) {
    Write-UpdaterLog "Backup saved to: $backupRoot" 'INFO'
}
if ($failed -gt 0) {
    Write-UpdaterLog "Update finished with $failed error(s)." 'ERROR'
    exit 1
}
Write-UpdaterLog "Successfully applied $updated update(s)." 'DONE'
exit 0
