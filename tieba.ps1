<#
.SYNOPSIS
    Baidu Tieba auto check-in.

.DESCRIPTION
    Standalone PowerShell port of the aiotieba userscript:
    1. Read BDUSS from tieba-tokens.json at tieba_autosign.bduss.
       Prompt and save if missing.
    2. GET /dc/common/tbs to obtain the tbs signing token.
    3. POST /c/c/forum/msign to check in all followed forums in one shot.
       If the server rate-limits it (errno 340011 / 340016), fall back to
       per-forum check-in.
    4. POST /c/f/forum/forumGuide to page through the follow list and
       collect forums whose is_sign flag is 0.
    5. For each such forum, POST /c/c/forum/sign with the md5 signature
       computed as md5(k=v concatenation + "tiebaclient!!!").
    6. Print a summary.

.NOTES
    Author: warrenZY
    Requires PowerShell 5.1 or later

    How to obtain BDUSS:
      1. Open https://tieba.baidu.com/ in a desktop browser and log in.
      2. Press F12 -> Application/Storage -> Cookies -> https://tieba.baidu.com/.
      3. Copy the value of BDUSS.
      4. Paste it when the script prompts, or write it to tieba-tokens.json
         under tieba_autosign.bduss.

    Only the BDUSS cookie is sent. The JS source this was ported from does
    the same; BDUSS_BFESS carries the same value with a later expiry and is
    not used.

    Automatically extracting BDUSS from a desktop browser's cookie store
    is not implemented: it requires a SQLite reader (not shipped with
    PowerShell 5.1) plus DPAPI + AES-GCM decryption of the cookie value,
    which is fragile across browser versions. The manual copy is a one-time
    step; the script persists it.

    BDUSS is stored in plain text; treat tieba-tokens.json as sensitive.

    tieba-tokens.json layout:
      {
        "tieba_autosign": {
          "bduss":    "the-cookie-value",
          "saved_at": "2026-11-02T08:28:05.2057605+08:00"
        }
      }
#>

# ---------------------------------------------------------------------
# Configuration
# ---------------------------------------------------------------------
$tiebaWebHost       = "https://tieba.baidu.com"
$tiebaAppHost       = "https://tiebac.baidu.com"
$tiebaClientVersion = "12.64.1.1"
$tiebaSignSuffix    = "tiebaclient!!!"
$tiebaMaxRn         = 200
$tiebaSleepMs       = 600

$baseHeaders = @{
    "User-Agent" = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/152.0.0.0 Safari/537.36"
}

$storeDir  = if ($PSScriptRoot) { $PSScriptRoot } else { (Get-Location).Path }
$storeFile = Join-Path -Path $storeDir -ChildPath "tieba-tokens.json"
$storeSlot = "tieba_autosign"

# ---------------------------------------------------------------------
# Helper: ConvertTo-HashtableDeep
# ---------------------------------------------------------------------
function ConvertTo-HashtableDeep {
    param($Object)

    if ($null -eq $Object) { return $null }
    if ($Object -is [hashtable]) { return $Object }
    if ($Object -is [System.Management.Automation.PSCustomObject]) {
        $ht = @{}
        foreach ($p in $Object.PSObject.Properties) {
            $ht[$p.Name] = ConvertTo-HashtableDeep $p.Value
        }
        return $ht
    }
    return $Object
}

# ---------------------------------------------------------------------
# Helper: Read-TokenStore / Save-TokenStore
# ---------------------------------------------------------------------
function Read-TokenStore {
    param([Parameter(Mandatory = $true)][string]$Path)

    if (-not (Test-Path -LiteralPath $Path)) { return @{} }
    try {
        $raw = Get-Content -LiteralPath $Path -Raw -Encoding UTF8
        if ([string]::IsNullOrWhiteSpace($raw)) { return @{} }
        return ConvertTo-HashtableDeep ($raw | ConvertFrom-Json)
    }
    catch {
        Write-Host "[WARN] Failed to read token store '$Path': $_"
        return @{}
    }
}

function Save-TokenStore {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][hashtable]$Store
    )

    try {
        $Store | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $Path -Encoding UTF8
    }
    catch {
        Write-Host "[WARN] Failed to write token store '$Path': $_"
    }
}

# ---------------------------------------------------------------------
# Helper: Get-TiebaBduss
# ---------------------------------------------------------------------
function Get-TiebaBduss {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$Slot
    )

    $store = Read-TokenStore -Path $Path
    $state = $store[$Slot]
    if ($state -isnot [hashtable]) { $state = @{} }

    $bduss = [string]$state["bduss"]
    if (-not [string]::IsNullOrWhiteSpace($bduss)) {
        return $bduss
    }

    Write-Host ""
    Write-Host "[SETUP] '$Path' [$Slot] is missing: bduss" -ForegroundColor Yellow
    Write-Host "        Open https://tieba.baidu.com/ in a browser, log in," -ForegroundColor Yellow
    Write-Host "        then F12 -> Application/Storage -> Cookies -> tieba.baidu.com," -ForegroundColor Yellow
    Write-Host "        and copy the BDUSS value." -ForegroundColor Yellow

    if (-not ([Environment]::UserInteractive -and $Host.Name -ne "ServerRemoteHost")) {
        throw "Missing BDUSS in '$Path' [$Slot]. Add it and re-run."
    }

    Write-Host ""
    Write-Host "  Press Enter to abort." -ForegroundColor Cyan
    $bduss = Read-Host "  BDUSS"
    if ([string]::IsNullOrWhiteSpace($bduss)) {
        throw "Aborted: BDUSS was not provided."
    }
    $bduss = $bduss.Trim()

    $state["bduss"]    = $bduss
    $state["saved_at"] = (Get-Date).ToString("o")
    $store[$Slot] = $state
    Save-TokenStore -Path $Path -Store $store
    Write-Host "[SETUP] Saved BDUSS to '$Path' [$Slot]." -ForegroundColor Green
    return $bduss
}

# ---------------------------------------------------------------------
# Helper: Get-Md5Hex
# ---------------------------------------------------------------------
function Get-Md5Hex {
    param([Parameter(Mandatory = $true)][string]$Text)

    $md5 = [System.Security.Cryptography.MD5]::Create()
    try {
        $hash = $md5.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($Text))
    }
    finally {
        $md5.Dispose()
    }
    return ([System.BitConverter]::ToString($hash) -replace '-', '').ToLower()
}

# ---------------------------------------------------------------------
# Helper: New-TiebaFormBody
#   $Pairs is an array of pairs @(@("k1","v1"), @("k2","v2")).
#   Order is preserved, each value URL-encoded. Matches URLSearchParams.
# ---------------------------------------------------------------------
function New-TiebaFormBody {
    param([Parameter(Mandatory = $true)][object[]]$Pairs)

    $parts = @()
    foreach ($p in $Pairs) {
        $parts += "{0}={1}" -f [System.Net.WebUtility]::UrlEncode([string]$p[0]), [System.Net.WebUtility]::UrlEncode([string]$p[1])
    }
    return ($parts -join "&")
}

# ---------------------------------------------------------------------
# Helper: Invoke-TiebaRequest
#   Non-2xx responses surface the body through the thrown exception.
# ---------------------------------------------------------------------
function Invoke-TiebaRequest {
    param(
        [Parameter(Mandatory = $true)][string]$Url,
        [Parameter(Mandatory = $true)][string]$Method,
        [Parameter(Mandatory = $true)][Microsoft.PowerShell.Commands.WebRequestSession]$Session,
        [string]$Body = $null,
        [hashtable]$ExtraHeaders = @{}
    )

    $headers = $baseHeaders.Clone()
    foreach ($k in $ExtraHeaders.Keys) { $headers[$k] = $ExtraHeaders[$k] }

    $params = @{
        Uri             = $Url
        Method          = $Method
        WebSession      = $Session
        Headers         = $headers
        UseBasicParsing = $true
    }
    if ($Body) {
        $params.Body        = $Body
        $params.ContentType = "application/x-www-form-urlencoded"
    }

    try {
        return Invoke-WebRequest @params
    }
    catch {
        if ($_.Exception.Response) {
            $status = [int]$_.Exception.Response.StatusCode
            $reader = New-Object System.IO.StreamReader($_.Exception.Response.GetResponseStream())
            $text   = $reader.ReadToEnd()
            throw "HTTP $status $Url - $text"
        }
        throw
    }
}

# ---------------------------------------------------------------------
# Helper: Get-TiebaTbs
# ---------------------------------------------------------------------
function Get-TiebaTbs {
    param([Parameter(Mandatory = $true)][Microsoft.PowerShell.Commands.WebRequestSession]$Session)

    Write-Host "[INFO] Getting tbs..."
    $resp = Invoke-TiebaRequest -Url "$tiebaWebHost/dc/common/tbs" -Method "GET" -Session $Session
    $json = $resp.Content | ConvertFrom-Json
    if (-not ($json.is_login -eq 1 -and $json.tbs)) {
        throw "Failed to get tbs: BDUSS may be invalid or expired."
    }
    Write-Host "[OK] tbs obtained"
    return [string]$json.tbs
}

# ---------------------------------------------------------------------
# Helper: Invoke-TiebaMultiSign
#   Returns $true on success; $false when rate-limited so the caller can
#   fall back to per-forum check-in.
# ---------------------------------------------------------------------
function Invoke-TiebaMultiSign {
    param([Parameter(Mandatory = $true)][Microsoft.PowerShell.Commands.WebRequestSession]$Session)

    Write-Host "[INFO] Trying one-shot multi-sign..."
    $body = New-TiebaFormBody -Pairs @(
        @("_client_version", $tiebaClientVersion),
        @("subapp_type",     "hybrid")
    )
    $resp = Invoke-TiebaRequest -Url "$tiebaWebHost/c/c/forum/msign" -Method "POST" -Session $Session `
        -Body $body -ExtraHeaders @{ "Subapp-Type" = "hybrid" }
    $json = $resp.Content | ConvertFrom-Json

    $errorCode = if ($null -eq $json.error_code) { 0 } else { [int]$json.error_code }
    if ($errorCode -ne 0) {
        throw "Multi-sign failed: $($json.error_msg) (code=$errorCode)"
    }

    $errno = if ($json.error -and $null -ne $json.error.errno) { [int]$json.error.errno } else { 0 }
    if ($errno -ne 0) {
        $msg = if ($json.error.errmsg) { $json.error.errmsg } elseif ($json.error.usermsg) { $json.error.usermsg } else { "unknown" }
        if ($errno -eq 340011 -or $errno -eq 340016) {
            Write-Host "[WARN] Multi-sign rate-limited (errno=$errno, $msg). Falling back to per-forum."
            return $false
        }
        throw "Multi-sign failed: $msg (errno=$errno)"
    }
    Write-Host "[OK] Multi-sign completed"
    return $true
}

# ---------------------------------------------------------------------
# Helper: Get-TiebaUnsignedForums
#   Pages through /c/f/forum/forumGuide and returns forum names with
#   is_sign = 0.
# ---------------------------------------------------------------------
function Get-TiebaUnsignedForums {
    param(
        [Parameter(Mandatory = $true)][Microsoft.PowerShell.Commands.WebRequestSession]$Session,
        [Parameter(Mandatory = $true)][string]$Tbs
    )

    $unsigned = @()
    for ($page = 1; $page -lt 9999; $page++) {
        $body = New-TiebaFormBody -Pairs @(
            @("tbs",       $Tbs),
            @("sort_type", "3"),
            @("call_from", "3"),
            @("page_no",   [string]$page),
            @("res_num",   [string]$tiebaMaxRn)
        )
        $resp = Invoke-TiebaRequest -Url "$tiebaWebHost/c/f/forum/forumGuide" -Method "POST" -Session $Session `
            -Body $body -ExtraHeaders @{ "Subapp-Type" = "hybrid" }
        $json = $resp.Content | ConvertFrom-Json

        $errorCode = if ($null -eq $json.error_code) { 0 } else { [int]$json.error_code }
        if ($errorCode -ne 0) {
            throw "Get follow forums failed: $($json.error_msg) (code=$errorCode)"
        }

        $forums = @($json.like_forum) | Where-Object { $null -ne $_ }
        if ($forums.Count -eq 0) { break }

        $added = 0
        foreach ($f in $forums) {
            if ([int]$f.is_sign -eq 0) {
                $unsigned += [string]$f.forum_name
                $added++
            }
        }
        Write-Host "[INFO] Page $page : $($forums.Count) forums, $added unsigned"

        $hasMore = if ($null -eq $json.like_forum_has_more) { 0 } else { [int]$json.like_forum_has_more }
        if ($hasMore -eq 0) { break }
        Start-Sleep -Milliseconds 200
    }
    return $unsigned
}

# ---------------------------------------------------------------------
# Helper: Invoke-TiebaSignOne
#   Signature = md5(k=v concatenation + "tiebaclient!!!"), using raw
#   values (not URL-encoded). Body sends the same values URL-encoded,
#   followed by the sign parameter.
# ---------------------------------------------------------------------
function Invoke-TiebaSignOne {
    param(
        [Parameter(Mandatory = $true)][Microsoft.PowerShell.Commands.WebRequestSession]$Session,
        [Parameter(Mandatory = $true)][string]$Bduss,
        [Parameter(Mandatory = $true)][string]$Tbs,
        [Parameter(Mandatory = $true)][string]$ForumName
    )

    $signSource = "BDUSS=$Bduss" +
                  "_client_version=$tiebaClientVersion" +
                  "kw=$ForumName" +
                  "tbs=$Tbs"
    $sign = Get-Md5Hex -Text ($signSource + $tiebaSignSuffix)

    $body = New-TiebaFormBody -Pairs @(
        @("BDUSS",           $Bduss),
        @("_client_version", $tiebaClientVersion),
        @("kw",              $ForumName),
        @("tbs",             $Tbs),
        @("sign",            $sign)
    )

    $resp = Invoke-TiebaRequest -Url "$tiebaAppHost/c/c/forum/sign" -Method "POST" -Session $Session -Body $body
    $json = $resp.Content | ConvertFrom-Json

    $errorCode = if ($null -eq $json.error_code) { 0 } else { [int]$json.error_code }
    if ($errorCode -ne 0) {
        throw "$($json.error_msg) (code=$errorCode)"
    }

    $bonus = if ($json.user_info -and $null -ne $json.user_info.sign_bonus_point) {
        [int]$json.user_info.sign_bonus_point
    } else { 0 }
    if ($bonus -eq 0) {
        throw "sign_bonus_point=0 (duplicate or rate-limited)"
    }
}

# =====================================================================
# Main Execution Pipeline
# =====================================================================

# 1. Load BDUSS from store; prompt and save if missing.
try {
    $bduss = Get-TiebaBduss -Path $storeFile -Slot $storeSlot
    Write-Host "[INFO] Loaded BDUSS from $storeFile"
}
catch {
    Write-Host ""
    Write-Host "[FATAL] $($_.Exception.Message)" -ForegroundColor Red
    exit 1
}

# 2. Session carrying BDUSS as a .baidu.com cookie.
#    Only BDUSS is set, matching the original userscript.
$session = New-Object Microsoft.PowerShell.Commands.WebRequestSession
$session.Cookies.Add((New-Object System.Net.Cookie("BDUSS", $bduss, "/", ".baidu.com")))

try {
    # 3. Get tbs.
    $tbs = Get-TiebaTbs -Session $session

    # 4. One-shot multi-sign; rate-limit falls through to per-forum.
    $null = Invoke-TiebaMultiSign -Session $session

    # 5. Collect unsigned forums.
    $unsigned = @(Get-TiebaUnsignedForums -Session $session -Tbs $tbs)
    Write-Host "[INFO] Found $($unsigned.Count) unsigned forum(s)"
    Write-Host ""

    # 6. Per-forum check-in.
    $success = 0
    $skipped = 0
    $failed  = 0
    foreach ($fname in $unsigned) {
        Start-Sleep -Milliseconds $tiebaSleepMs
        try {
            Invoke-TiebaSignOne -Session $session -Bduss $bduss -Tbs $tbs -ForumName $fname
            $success++
            Write-Host "[OK] Signed: $fname" -ForegroundColor Green
        }
        catch {
            $msg = "$($_.Exception.Message)"
            if ($msg -match '160002|重复|sign_bonus_point') {
                $skipped++
                Write-Host "[INFO] Already signed: $fname ($msg)" -ForegroundColor Cyan
            } else {
                $failed++
                Write-Host "[ERROR] Failed: $fname ($msg)" -ForegroundColor Red
            }
        }
    }

    # 7. Summary.
    Write-Host ""
    Write-Host "========================================"
    Write-Host "[SUMMARY] Tieba check-in results:"
    Write-Host ("  - Success : {0}" -f $success)
    Write-Host ("  - Skipped : {0}" -f $skipped)
    Write-Host ("  - Failed  : {0}" -f $failed)
    Write-Host "========================================"
    Write-Host "[DONE] Script finished."

    if ($failed -gt 0) { exit 1 }
}
catch {
    Write-Host ""
    Write-Host "[FATAL] $($_.Exception.Message)" -ForegroundColor Red
    exit 1
}