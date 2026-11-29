#Requires -Version 5.1
<#
.SYNOPSIS
    Shared helpers for Windows PowerShell 5.1 automation scripts.
#>

[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
try { Add-Type -AssemblyName System.Security -ErrorAction Stop } catch { }
try { Add-Type -AssemblyName System.IO.Compression -ErrorAction Stop } catch { }

$Script:DpapiPrefix  = 'dpapi:'
$Script:DpapiEntropy = [System.Text.Encoding]::UTF8.GetBytes('AutoSignTools-DPAPI-v1')

$Script:CanOverwriteLine = $false
try {
    $Script:CanOverwriteLine = (-not [Console]::IsOutputRedirected) -and ($env:AUTOSIGN_BATCH -ne '1')
} catch { }
$Script:LineDirty = $false

# ---------------------------------------------------------------------
# Time & Interactive Helpers
# ---------------------------------------------------------------------
function Get-BeijingNow {
    return [DateTimeOffset]::UtcNow.ToOffset([TimeSpan]::FromHours(8))
}

function Get-BeijingDateString {
    return (Get-BeijingNow).ToString('yyyy-MM-dd')
}

function Test-IsInteractiveSession {
    $isRedirected = $false
    try { $isRedirected = [Console]::IsInputRedirected } catch { }
    return ([Environment]::UserInteractive -and ($Host.Name -ne 'ServerRemoteHost') -and (-not $isRedirected))
}

function Read-SecretFromConsole {
    param([Parameter(Mandatory = $true)][string]$Prompt)
    $sec  = Read-Host $Prompt -AsSecureString
    $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($sec)
    try {
        return [Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr)
    } finally {
        [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr)
    }
}

# ---------------------------------------------------------------------
# Logging & API Response Output (Restrained Palette)
# ---------------------------------------------------------------------
function Clear-InlineProgressIfNeeded {
    if ($Script:LineDirty) {
        Write-Host ''
        $Script:LineDirty = $false
    }
}

function Write-InlineProgress {
    param([string]$Text)
    if ($Script:CanOverwriteLine) {
        $padded = $Text.PadRight(72)
        Write-Host -NoNewline ("`r" + $padded)
        $Script:LineDirty = $true
    }
}

function Complete-InlineProgress {
    param(
        [Parameter(Mandatory = $true)][string]$Message,
        [ValidateSet('INFO','OK','SKIP','WARN','ERROR')]
        [string]$Level = 'OK'
    )
    $line = '[' + $Level + '] ' + $Message
    if ($Script:CanOverwriteLine -and $Script:LineDirty) {
        $padded = $line.PadRight(72)
        switch ($Level) {
            'ERROR' { Write-Host ("`r" + $padded) -ForegroundColor Red }
            'WARN'  { Write-Host ("`r" + $padded) -ForegroundColor Yellow }
            default { Write-Host ("`r" + $padded) }
        }
        $Script:LineDirty = $false
    } else {
        Write-Log -Message $Message -Level $Level
    }
}

function Write-Log {
    param(
        [AllowEmptyString()][string]$Message,
        [ValidateSet('INFO','OK','SKIP','WARN','ERROR','FATAL','REQUEST','RESPONSE','CORS','SETUP','DONE')]
        [string]$Level = 'INFO'
    )
    Clear-InlineProgressIfNeeded
    $line = '[' + $Level + '] ' + $Message
    switch ($Level) {
        'ERROR' { Write-Host $line -ForegroundColor Red }
        'FATAL' { Write-Host $line -ForegroundColor Red }
        'WARN'  { Write-Host $line -ForegroundColor Yellow }
        'SETUP' { Write-Host $line -ForegroundColor Yellow }
        'DONE'  { Write-Host $line -ForegroundColor Green }
        default { Write-Host $line }
    }
}

function Write-ScriptBanner {
    param([Parameter(Mandatory = $true)][string]$Title)
    $nowText = (Get-BeijingNow).ToString('yyyy-MM-dd HH:mm:ss')
    Write-Log "=== $Title ($nowText) ===" 'INFO'
    Write-Host ''
}

function Write-SummaryHeader {
    param([Parameter(Mandatory = $true)][string]$Title)
    Clear-InlineProgressIfNeeded
    Write-Host ''
    Write-Host '========================================'
    Write-Host $Title
}

function Write-SummaryFooter {
    param(
        [Parameter(Mandatory = $true)][datetime]$StartTime,
        [bool]$HasError = $false
    )
    $elapsed = ([DateTime]::UtcNow - $StartTime).TotalSeconds
    Write-Host '========================================'
    if ($HasError) {
        Write-Log ("Finished with errors ({0:F1}s)" -f $elapsed) 'WARN'
    } else {
        Write-Log ("Finished ({0:F1}s)" -f $elapsed) 'DONE'
    }
}

function Get-UriPath {
    param([string]$Url)
    try { return ([System.Uri]$Url).AbsolutePath } catch { return $Url }
}

function Show-ApiResponse {
    param(
        [Parameter(Mandatory = $true)][string]$UrlOrPath,
        [Parameter(Mandatory = $true)][int]$StatusCode,
        [AllowNull()]$ApiCode = $null,
        [AllowEmptyString()][string]$Content = '',
        [string]$ExtraInfo = '',
        [ValidateSet('OK','SKIP','WARN','ERROR','RESPONSE')]
        [string]$Level = 'RESPONSE',
        [int]$MaxBodyLength = 600,
        [switch]$SuppressBody
    )
    $path = if ($UrlOrPath -match '^https?://') { Get-UriPath -Url $UrlOrPath } else { $UrlOrPath }

    $parts = @("HTTP $StatusCode")
    if ($null -ne $ApiCode) { $parts += "Code: $ApiCode" }
    if (-not [string]::IsNullOrWhiteSpace($ExtraInfo)) { $parts += $ExtraInfo }

    Write-Log ($path + ' -> ' + ($parts -join ' | ')) $Level

    if ($SuppressBody -or [string]::IsNullOrWhiteSpace($Content)) { return }
    $trimmed = $Content.TrimStart()
    if ($trimmed.StartsWith('{') -or $trimmed.StartsWith('[')) {
        $text = $Content.TrimEnd()
        if ($MaxBodyLength -gt 0 -and $text.Length -gt $MaxBodyLength) {
            $text = $text.Substring(0, $MaxBodyLength) + '...'
        }
        Write-Host $text
    }
}

# ---------------------------------------------------------------------
# HTTP UTF-8 Decoding & Error Body Extraction (PS 5.1)
# ---------------------------------------------------------------------
function Get-HttpResponseText {
    param([Parameter(Mandatory = $true)]$Response)

    if ($Response.Content -is [byte[]]) {
        return [System.Text.Encoding]::UTF8.GetString($Response.Content)
    }

    $contentType = ''
    try {
        if ($Response.Headers -and $Response.Headers['Content-Type']) {
            $contentType = [string]$Response.Headers['Content-Type']
        }
    } catch { }

    if ($contentType -match 'charset\s*=\s*utf-?8') {
        return [string]$Response.Content
    }

    try {
        $stream = $Response.RawContentStream
        if ($null -ne $stream -and $stream.CanRead -and $stream.Length -gt 0) {
            $origPos = if ($stream.CanSeek) { $stream.Position } else { 0 }
            if ($stream.CanSeek) { $stream.Position = 0 }
            $ms = New-Object System.IO.MemoryStream
            try {
                $stream.CopyTo($ms)
                return [System.Text.Encoding]::UTF8.GetString($ms.ToArray())
            } finally {
                $ms.Dispose()
                if ($stream.CanSeek) { $stream.Position = $origPos }
            }
        }
    } catch { }

    $bytes = [System.Text.Encoding]::GetEncoding('iso-8859-1').GetBytes([string]$Response.Content)
    return [System.Text.Encoding]::UTF8.GetString($bytes)
}

function Read-HttpErrorResponse {
    param($Exception)
    $result = @{ StatusCode = 0; Body = ''; Json = $null }
    $resp = $Exception.Response
    if ($null -eq $resp) { return $result }

    try { $result.StatusCode = [int]$resp.StatusCode } catch { }
    try {
        $stream = $resp.GetResponseStream()
        if ($null -ne $stream) {
            if ($stream.CanSeek) { $stream.Position = 0 }
            $enc = ''
            try { $enc = [string]$resp.ContentEncoding } catch { }
            $decomp = $null
            $reader = $null
            try {
                if ($enc -match 'gzip') {
                    $decomp = New-Object System.IO.Compression.GZipStream($stream, [System.IO.Compression.CompressionMode]::Decompress)
                    $reader = New-Object System.IO.StreamReader($decomp, [System.Text.Encoding]::UTF8)
                } elseif ($enc -match 'deflate') {
                    $decomp = New-Object System.IO.Compression.DeflateStream($stream, [System.IO.Compression.CompressionMode]::Decompress)
                    $reader = New-Object System.IO.StreamReader($decomp, [System.Text.Encoding]::UTF8)
                } else {
                    $reader = New-Object System.IO.StreamReader($stream, [System.Text.Encoding]::UTF8)
                }
                $result.Body = $reader.ReadToEnd()
            } finally {
                if ($reader) { $reader.Dispose() }
                elseif ($decomp) { $decomp.Dispose() }
            }
        }
    } catch { }

    if (-not [string]::IsNullOrWhiteSpace($result.Body)) {
        $trimmed = $result.Body.TrimStart()
        if ($trimmed.StartsWith('{') -or $trimmed.StartsWith('[')) {
            try { $result.Json = ($result.Body | ConvertFrom-Json) } catch { }
        }
    }
    return $result
}

# ---------------------------------------------------------------------
# Windows DPAPI Secret Storage
# ---------------------------------------------------------------------
function Test-IsProtectedSecret {
    param([AllowNull()][string]$Value)
    return (-not [string]::IsNullOrEmpty($Value)) -and $Value.StartsWith($Script:DpapiPrefix, [System.StringComparison]::Ordinal)
}

function Protect-LocalSecret {
    param([AllowNull()][string]$PlainText)
    if ([string]::IsNullOrEmpty($PlainText)) { return '' }
    if (Test-IsProtectedSecret -Value $PlainText) { return $PlainText }
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($PlainText)
    $enc   = [System.Security.Cryptography.ProtectedData]::Protect(
        $bytes,
        $Script:DpapiEntropy,
        [System.Security.Cryptography.DataProtectionScope]::CurrentUser
    )
    return $Script:DpapiPrefix + [Convert]::ToBase64String($enc)
}

function Unprotect-LocalSecret {
    param(
        [AllowNull()][string]$StoredValue,
        [string]$SecretLabel = 'secret'
    )
    if ([string]::IsNullOrEmpty($StoredValue)) {
        return @{ Success = $true; Value = ''; WasPlaintext = $false; Corrupted = $false }
    }
    if (-not (Test-IsProtectedSecret -Value $StoredValue)) {
        return @{ Success = $true; Value = $StoredValue; WasPlaintext = $true; Corrupted = $false }
    }
    try {
        $b64 = $StoredValue.Substring($Script:DpapiPrefix.Length)
        $enc = [Convert]::FromBase64String($b64)
        $plainBytes = [System.Security.Cryptography.ProtectedData]::Unprotect(
            $enc,
            $Script:DpapiEntropy,
            [System.Security.Cryptography.DataProtectionScope]::CurrentUser
        )
        return @{
            Success      = $true
            Value        = [System.Text.Encoding]::UTF8.GetString($plainBytes)
            WasPlaintext = $false
            Corrupted    = $false
        }
    } catch {
        Write-Log "Failed to decrypt local '$SecretLabel': $($_.Exception.Message)" 'WARN'
        return @{ Success = $false; Value = ''; WasPlaintext = $false; Corrupted = $true }
    }
}

# ---------------------------------------------------------------------
# Atomic JSON Store & Daily Cache Pruning
# ---------------------------------------------------------------------
function ConvertTo-HashtableDeep {
    param($Object)
    if ($null -eq $Object) { return $null }
    if ($Object -is [System.Collections.IDictionary]) {
        $ht = @{}
        foreach ($k in $Object.Keys) { $ht[[string]$k] = ConvertTo-HashtableDeep $Object[$k] }
        return $ht
    }
    if ($Object -is [System.Management.Automation.PSCustomObject]) {
        $ht = @{}
        foreach ($p in $Object.PSObject.Properties) { $ht[$p.Name] = ConvertTo-HashtableDeep $p.Value }
        return $ht
    }
    if ($Object -is [System.Collections.IEnumerable] -and $Object -isnot [string]) {
        $list = New-Object System.Collections.ArrayList
        foreach ($item in $Object) { [void]$list.Add((ConvertTo-HashtableDeep $item)) }
        return ,$list.ToArray()
    }
    return $Object
}

function Read-JsonStore {
    param([Parameter(Mandatory = $true)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return @{} }
    try {
        $raw = Get-Content -LiteralPath $Path -Raw -Encoding UTF8
        if ([string]::IsNullOrWhiteSpace($raw)) { return @{} }
        $ht = ConvertTo-HashtableDeep ($raw | ConvertFrom-Json)
        if ($ht -is [hashtable]) { return $ht }
        return @{}
    } catch {
        Write-Log "Failed to read '$Path': $($_.Exception.Message)" 'WARN'
        return @{}
    }
}

function Save-JsonStore {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][hashtable]$Store,
        [string[]]$PriorityKeys = @()
    )
    $ordered = [ordered]@{}
    foreach ($pk in $PriorityKeys) {
        if ($Store.ContainsKey($pk) -and $null -ne $Store[$pk]) {
            $ordered[$pk] = $Store[$pk]
        }
    }
    foreach ($k in $Store.Keys) {
        if (-not $ordered.Contains($k)) { $ordered[$k] = $Store[$k] }
    }

    $json      = $ordered | ConvertTo-Json -Depth 10
    $tmp       = "$Path.tmp"
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)

    for ($i = 1; $i -le 5; $i++) {
        try {
            [System.IO.File]::WriteAllText($tmp, $json, $utf8NoBom)
            Move-Item -LiteralPath $tmp -Destination $Path -Force -ErrorAction Stop
            return $true
        } catch {
            Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
            if ($i -lt 5) {
                Start-Sleep -Milliseconds (200 * $i)
                continue
            }
            Write-Log "Failed to write '$Path': $($_.Exception.Message)" 'WARN'
            return $false
        }
    }
    return $false
}

function Prune-DailyCacheHashtable {
    param(
        $Cache,
        [Parameter(Mandatory = $true)][string]$Today
    )
    $ht = if ($Cache -is [hashtable]) { $Cache } else { ConvertTo-HashtableDeep $Cache }
    if ($ht -isnot [hashtable]) { return @{} }

    foreach ($k in @($ht.Keys)) {
        if ($k -ne $Today) { $ht.Remove($k) }
    }
    return $ht
}

# ---------------------------------------------------------------------
# Hash & Masking Helpers
# ---------------------------------------------------------------------
function Get-Md5Hex {
    param([Parameter(Mandatory = $true)][string]$Text)
    $md5 = [System.Security.Cryptography.MD5]::Create()
    try {
        $hash = $md5.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($Text))
        return ([System.BitConverter]::ToString($hash) -replace '-', '').ToLowerInvariant()
    } finally {
        $md5.Dispose()
    }
}

function Format-MaskedSecret {
    param(
        [AllowNull()][string]$Text,
        [int]$PrefixLen = 6,
        [int]$SuffixLen = 4
    )
    if ([string]::IsNullOrEmpty($Text)) { return '' }
    if ($Text.Length -le ($PrefixLen + $SuffixLen + 3)) {
        if ($Text.Length -le 4) { return '****' }
        return $Text.Substring(0, 2) + '***' + $Text.Substring($Text.Length - 2)
    }
    return $Text.Substring(0, $PrefixLen) + '...' + $Text.Substring($Text.Length - $SuffixLen)
}

function Format-MaskedPhone {
    param([AllowNull()][string]$PhoneNumber)
    if ([string]::IsNullOrWhiteSpace($PhoneNumber) -or $PhoneNumber.Length -lt 7) { return [string]$PhoneNumber }
    return $PhoneNumber.Substring(0, 3) + '****' + $PhoneNumber.Substring($PhoneNumber.Length - 4)
}