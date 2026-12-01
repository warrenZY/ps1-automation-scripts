#Requires -Version 5.1
<#
.SYNOPSIS
    Standalone launcher for automation scripts in target directories.
#>

[CmdletBinding()]
param(
    [string[]]$TargetDirs = @(),   # Empty = scan current script directory; or set explicit paths
    [string]$LogDir = '',
    [int]$MaxLogFiles = 10,        # 0 = keep all logs; >0 = keep newest N run_*.log files
    [switch]$NoPause
)

$selfPath    = $PSCommandPath
$selfName    = if ($selfPath) { Split-Path -Path $selfPath -Leaf } else { 'run-script.ps1' }
$launcherDir = if ($PSScriptRoot) { $PSScriptRoot } else { (Get-Location).Path }

if ($null -eq $TargetDirs -or $TargetDirs.Count -eq 0) {
    $TargetDirs = @($launcherDir)
}

if ([string]::IsNullOrWhiteSpace($LogDir)) {
    $firstValid = $TargetDirs | Where-Object { Test-Path -LiteralPath $_ -PathType Container } | Select-Object -First 1
    $baseLogDir = if ($firstValid) { $firstValid } else { $launcherDir }
    $LogDir     = Join-Path -Path $baseLogDir -ChildPath 'logs'
}
if (-not (Test-Path -LiteralPath $LogDir)) {
    $null = New-Item -ItemType Directory -Path $LogDir -Force
}

$logFile   = Join-Path -Path $LogDir -ChildPath ("run_{0:yyyyMMdd_HHmmss}.log" -f (Get-Date))
$utf8NoBom = New-Object System.Text.UTF8Encoding($false)
$logWriter = New-Object System.IO.StreamWriter($logFile, $false, $utf8NoBom)
$logWriter.AutoFlush = $true

function Write-RunnerLog {
    param(
        [AllowEmptyString()][string]$Message,
        [string]$Color = ''
    )
    if ([string]::IsNullOrWhiteSpace($Color)) {
        Write-Host $Message
    } else {
        Write-Host $Message -ForegroundColor $Color
    }
    $logWriter.WriteLine($Message)
}

function Test-ValidConsoleColor {
    param($ColorValue)
    if ($null -eq $ColorValue) { return $false }
    try {
        return [System.Enum]::IsDefined([System.ConsoleColor], [System.ConsoleColor]$ColorValue)
    } catch {
        return $false
    }
}

$prevBatchEnv = $env:AUTOSIGN_BATCH
$env:AUTOSIGN_BATCH = '1'
$results   = @()
$hasDirErr = $false

try {
    Write-RunnerLog "[INFO] Log file: $logFile" 'Gray'

    foreach ($dir in $TargetDirs) {
        if (-not (Test-Path -LiteralPath $dir -PathType Container)) {
            Write-RunnerLog "[ERROR] Directory not found: $dir" 'Red'
            $hasDirErr = $true
            continue
        }

        $scripts = @(Get-ChildItem -LiteralPath $dir -Filter '*.ps1' -File | Where-Object {
            $_.FullName -ne $selfPath -and
            $_.Name -ne $selfName -and
            $_.Name -ne 'run-script.ps1' -and
            $_.Name -ne 'Common.ps1' -and
            (-not $_.Name.StartsWith('_'))
        } | Sort-Object Name)

        if ($scripts.Count -eq 0) {
            Write-RunnerLog "[WARN] No runnable scripts in: $dir" 'Yellow'
            continue
        }

        Push-Location -LiteralPath $dir
        try {
            foreach ($sc in $scripts) {
                $sw = [System.Diagnostics.Stopwatch]::StartNew()
                Write-RunnerLog ''
                Write-RunnerLog '========================================'
                Write-RunnerLog "[RUN] $($sc.Name)" 'Cyan'
                Write-RunnerLog '========================================'
                Write-RunnerLog ''

                $global:LASTEXITCODE = 0
                $scriptOk = $true

                try {
                    & $sc.FullName *>&1 | ForEach-Object {
                        if ($_ -is [System.Management.Automation.InformationRecord] -and
                            $_.MessageData -is [System.Management.Automation.HostInformationMessage]) {
                            $text      = $_.MessageData.Message
                            $fg        = $_.MessageData.ForegroundColor
                            $noNewLine = [bool]$_.MessageData.NoNewLine

                            if (Test-ValidConsoleColor -ColorValue $fg) {
                                Write-Host $text -ForegroundColor ([System.ConsoleColor]$fg) -NoNewline:$noNewLine
                            } else {
                                Write-Host $text -NoNewline:$noNewLine
                            }
                            if ($noNewLine) { $logWriter.Write($text) } else { $logWriter.WriteLine($text) }
                        } elseif ($_ -is [System.Management.Automation.ErrorRecord]) {
                            $text = "[ERROR] $($_.ToString())"
                            Write-Host $text -ForegroundColor Red
                            $logWriter.WriteLine($text)
                        } elseif ($_ -is [System.Management.Automation.WarningRecord]) {
                            $text = "[WARN] $($_.Message)"
                            Write-Host $text -ForegroundColor Yellow
                            $logWriter.WriteLine($text)
                        } else {
                            $text = "$_"
                            Write-Host $text
                            $logWriter.WriteLine($text)
                        }
                    }
                    if ($LASTEXITCODE -ne 0) { $scriptOk = $false }
                } catch {
                    $scriptOk = $false
                    Write-RunnerLog "[ERROR] $($sc.Name): $($_.Exception.Message)" 'Red'
                }

                $sw.Stop()
                $results += [PSCustomObject]@{
                    Name    = $sc.Name
                    Status  = if ($scriptOk) { 'PASS' } else { 'FAIL' }
                    Seconds = [Math]::Round($sw.Elapsed.TotalSeconds, 1)
                }
            }
        } finally {
            Pop-Location
        }
    }

    Write-RunnerLog ''
    Write-RunnerLog '========================================'
    Write-RunnerLog '[LAUNCHER SUMMARY]' 'Cyan'
    if ($results.Count -eq 0) {
        Write-RunnerLog '  No scripts executed.' 'Yellow'
    } else {
        foreach ($r in $results) {
            $col = if ($r.Status -eq 'PASS') { 'Green' } else { 'Red' }
            Write-RunnerLog ("  [{0}] {1,-18} ({2:F1}s)" -f $r.Status, $r.Name, $r.Seconds) $col
        }
    }
    Write-RunnerLog '========================================'
} finally {
    if ($null -eq $prevBatchEnv) {
        Remove-Item Env:\AUTOSIGN_BATCH -ErrorAction SilentlyContinue
    } else {
        $env:AUTOSIGN_BATCH = $prevBatchEnv
    }
    $logWriter.Dispose()

    if ($MaxLogFiles -gt 0 -and (Test-Path -LiteralPath $LogDir)) {
        $oldLogs = @(Get-ChildItem -LiteralPath $LogDir -Filter 'run_*.log' -File |
            Sort-Object Name -Descending |
            Select-Object -Skip $MaxLogFiles)
        foreach ($ol in $oldLogs) {
            Remove-Item -LiteralPath $ol.FullName -Force -ErrorAction SilentlyContinue
        }
    }
}

$failedCount = @($results | Where-Object { $_.Status -ne 'PASS' }).Count
if (-not $NoPause -and [Environment]::UserInteractive -and ($Host.Name -ne 'ServerRemoteHost')) {
    Write-Host "`nPress Enter to exit..." -ForegroundColor Gray
    $null = Read-Host
}

if ($hasDirErr -or $failedCount -gt 0) { exit 1 }
exit 0
