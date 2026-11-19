<#
.SYNOPSIS
    BBS community automation: Login, sign-in, daily tasks browse / like / share,
    and welfare exchange based on a configurable wishlist.
    Persists account/password (shared with other scripts) at the top level of
    a shared JSON store; only the BBS token lives in the bbs_community slot.
    Commander profile and today's score summary are fetched fresh every run.

.NOTES
    Author: WarrenZY
    Requires PowerShell 5.1 or later

    State is stored in gf2-tokens.json:
      gf2-account  = login phone number   (shared with other scripts)
      gf2-password = login password       (shared with other scripts)
      bbs_community.token    = cached BBS JWT
      bbs_community.saved_at = token issue timestamp

    Token rejected (401/403) -> clear bbs_community.token/saved_at only,
                                re-login with the stored credentials.
    Login rejected            -> clear gf2-account / gf2-password / bbs_community,
                                prompt again next run.
#>

# ---------------------------------------------------------------------
# Configuration
# ---------------------------------------------------------------------
# BBS community endpoints
$bbsBaseUri = "https://gf2-bbs-api.exiliumgf.com"
$bbsOrigin  = "https://gf2-bbs.exiliumgf.com"
$bbsReferer = "https://gf2-bbs.exiliumgf.com/"

# AES key/IV used by the frontend, Key equals IV, CBC/PKCS7
$aesKey = "a86a86^oH`$04r6A1"

# ---------------------------------------------------------------------
# Exchange Wishlist
# Map item name to max exchanges per run, integer value.
#   0        = skip this item
#   1, 2, …  = exchange up to N times, capped by server remaining quota
# ---------------------------------------------------------------------
$exchangeConfig = @{
    "情报拼图"   = 2
    "萨狄斯金"   = 1
    "战场报告"   = 1
    "解析图纸"   = 1
    "基原信息核" = 1
}

# API Business Error Code Mapping, shared across BBS endpoints
$codeInfo = @{
    "403"    = "Login state has expired, please log in again"
    "10002"  = "No remaining draw attempts"
    "10003"  = "Activity has ended"
    "10005"  = "Physical reward address cannot be modified again"
    "100000" = "Task does not exist"
    "100001" = "Task is not completed yet, cannot claim reward"
    "100002" = "Task reward already claimed"
    "100003" = "Failed to load match"
}

# Marker used to signal "token invalid / login expired" so callers can
# distinguish auth failures from transient network errors.
$script:AuthErrorCodes = @(401, 403)

# ---------------------------------------------------------------------
# Base Request Headers
# ---------------------------------------------------------------------
$baseHeaders = @{
    "user-agent" = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/152.0.0.0 Safari/537.36"
}

# ---------------------------------------------------------------------
# Session state, memory-only, refetched every run
# ---------------------------------------------------------------------
$script:commanderInfo = $null
$script:todayScore    = $null

# ---------------------------------------------------------------------
# Shared JSON store gf2-tokens.json
#   gf2-account / gf2-password : login credentials, shared with other scripts
#   bbs_community              : { token, saved_at }
# ---------------------------------------------------------------------
$tokenStoreDir  = if ($PSScriptRoot) { $PSScriptRoot } else { (Get-Location).Path }
$tokenStoreFile = Join-Path -Path $tokenStoreDir -ChildPath "gf2-tokens.json"

# ---------------------------------------------------------------------
# Helper: ConvertTo-HashtableDeep
#   ConvertFrom-Json returns PSCustomObject for nested objects; convert
#   recursively so $obj["key"] indexing works at every level.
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
#   Save writes to a temp file and moves it into place, so a partial
#   write never leaves a broken JSON behind. Failures raise.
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

    $json = $Store | ConvertTo-Json -Depth 8
    $tmp  = "$Path.tmp"
    $maxAttempts = 5
    for ($i = 1; $i -le $maxAttempts; $i++) {
        try {
            Set-Content -LiteralPath $tmp -Value $json -Encoding UTF8 -ErrorAction Stop
            Move-Item -LiteralPath $tmp -Destination $Path -Force -ErrorAction Stop
            return
        }
        catch {
            Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
            if ($i -lt $maxAttempts) {
                Start-Sleep -Milliseconds (200 * $i)
                continue
            }
            throw "Failed to write token store '$Path' after $maxAttempts attempts: $($_.Exception.Message)"
        }
    }
}

# ---------------------------------------------------------------------
# Helper: Get-BbsCredentials
#   Reads gf2-account / gf2-password from the shared JSON store. Prompts
#   and saves back when missing, then reads again to verify persistence.
# ---------------------------------------------------------------------
function Get-BbsCredentials {
    param([Parameter(Mandatory = $true)][string]$Path)

    $store = Read-TokenStore -Path $Path

    $account  = [string]$store["gf2-account"]
    $password = [string]$store["gf2-password"]

    $missing = @()
    if ([string]::IsNullOrWhiteSpace($account))  { $missing += "gf2-account"  }
    if ([string]::IsNullOrWhiteSpace($password)) { $missing += "gf2-password" }

    if ($missing.Count -eq 0) {
        return @{ Account = $account; Password = $password }
    }

    Write-Host ""
    Write-Host "[SETUP] '$Path' is missing: $($missing -join ', ')" -ForegroundColor Yellow
    Write-Host "        These keys are required to log in." -ForegroundColor Yellow

    if (-not ([Environment]::UserInteractive -and $Host.Name -ne "ServerRemoteHost")) {
        throw "Missing credentials in '$Path', keys: $($missing -join ', '). Add them and re-run."
    }

    Write-Host ""
    Write-Host "  Enter credentials now, they will be saved to $Path." -ForegroundColor Cyan
    Write-Host "  Press Enter to abort." -ForegroundColor Cyan

    if ([string]::IsNullOrWhiteSpace($account)) {
        $account = Read-Host "  gf2-account  login account"
    }
    if ([string]::IsNullOrWhiteSpace($password)) {
        $sec = Read-Host "  gf2-password login password" -AsSecureString
        $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($sec)
        try   { $password = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr) }
        finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr) }
    }

    if ([string]::IsNullOrWhiteSpace($account) -or [string]::IsNullOrWhiteSpace($password)) {
        throw "Aborted: credentials were not provided."
    }

    $store["gf2-account"]  = $account
    $store["gf2-password"] = $password
    Save-TokenStore -Path $Path -Store $store

    $verify = Read-TokenStore -Path $Path
    if ([string]$verify["gf2-account"] -ne $account -or
        [string]$verify["gf2-password"] -ne $password) {
        throw "Failed to persist credentials to '$Path'. Check file permissions or whether another process holds the file."
    }
    Write-Host "[SETUP] Saved credentials to '$Path'." -ForegroundColor Green

    return @{ Account = $account; Password = $password }
}

# ---------------------------------------------------------------------
# Helper: Set-BbsToken / Clear-BbsToken
#   Both only touch the bbs_community slot. Credentials live at the top
#   level and are never touched here. -Credentials is used to restore
#   gf2-account / gf2-password on write if Read-TokenStore lost them.
# ---------------------------------------------------------------------
function Set-BbsToken {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$Token,
        [Parameter(Mandatory = $true)][string]$Slot = "bbs_community",
        [hashtable]$Credentials = $null
    )

    $store = Read-TokenStore -Path $Path
    if ($Credentials) {
        if ([string]::IsNullOrWhiteSpace([string]$store["gf2-account"]))  { $store["gf2-account"]  = $Credentials.Account  }
        if ([string]::IsNullOrWhiteSpace([string]$store["gf2-password"])) { $store["gf2-password"] = $Credentials.Password }
    }

    $state = $store[$Slot]
    if ($state -isnot [hashtable]) { $state = @{} }

    $state["token"]    = $Token
    $state["saved_at"] = (Get-Date).ToString("o")
    $store[$Slot] = $state
    Save-TokenStore -Path $Path -Store $store
    Write-Host "[INFO] Saved '$Slot' token to $Path"
}

function Clear-BbsToken {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$Slot = "bbs_community",
        [hashtable]$Credentials = $null
    )

    $store = Read-TokenStore -Path $Path
    if ($Credentials) {
        if ([string]::IsNullOrWhiteSpace([string]$store["gf2-account"]))  { $store["gf2-account"]  = $Credentials.Account  }
        if ([string]::IsNullOrWhiteSpace([string]$store["gf2-password"])) { $store["gf2-password"] = $Credentials.Password }
    }

    $state = $store[$Slot]
    if ($state -is [hashtable]) {
        $state.Remove("token")
        $state.Remove("saved_at")
        if ($state.Count -eq 0) { $store.Remove($Slot) } else { $store[$Slot] = $state }
        Save-TokenStore -Path $Path -Store $store
        Write-Host "[INFO] Cleared cached token in '$Slot' (credentials kept)."
    }
    elseif ($Credentials) {
        Save-TokenStore -Path $Path -Store $store
    }
}

# ---------------------------------------------------------------------
# Helper: Clear-BbsCredentials
#   Drops gf2-account / gf2-password / bbs_community from the shared
#   store. Called when the login endpoint rejects the credentials.
# ---------------------------------------------------------------------
function Clear-BbsCredentials {
    param([Parameter(Mandatory = $true)][string]$Path)

    $store = Read-TokenStore -Path $Path

    $changed = $false
    if ($store.ContainsKey("gf2-account"))   { $store.Remove("gf2-account");   $changed = $true }
    if ($store.ContainsKey("gf2-password"))  { $store.Remove("gf2-password");  $changed = $true }
    if ($store.ContainsKey("bbs_community")) { $store.Remove("bbs_community"); $changed = $true }

    if ($changed) {
        Save-TokenStore -Path $Path -Store $store
        Write-Host "[WARN] Cleared gf2-account / gf2-password / bbs_community from '$Path'." -ForegroundColor Yellow
    }
}

# ---------------------------------------------------------------------
# Helper: Get-FieldOrNull
# ---------------------------------------------------------------------
function Get-FieldOrNull {
    param(
        $Object,
        [string[]]$Names
    )

    if ($null -eq $Object) { return $null }
    foreach ($n in $Names) {
        $v = $Object.$n
        if ($null -ne $v -and "$v" -ne "") { return $v }
    }
    return $null
}

# ---------------------------------------------------------------------
# Helper: Get-Md5Hex
# ---------------------------------------------------------------------
function Get-Md5Hex {
    param(
        [Parameter(Mandatory = $true)]
        [string]$PlainText
    )

    $md5 = [System.Security.Cryptography.MD5]::Create()
    $bytes = $md5.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($PlainText))
    return ([System.BitConverter]::ToString($bytes) -replace '-', '').ToLower()
}

# ---------------------------------------------------------------------
# Helper: Get-AesEncryptedString
# ---------------------------------------------------------------------
function Get-AesEncryptedString {
    param(
        [Parameter(Mandatory = $true)]
        [string]$PlainText
    )

    $keyBytes = [System.Text.Encoding]::UTF8.GetBytes($aesKey)

    $aes = [System.Security.Cryptography.Aes]::Create()
    $aes.Key     = $keyBytes
    $aes.IV      = $keyBytes
    $aes.Mode    = [System.Security.Cryptography.CipherMode]::CBC
    $aes.Padding = [System.Security.Cryptography.PaddingMode]::PKCS7

    $encryptor = $aes.CreateEncryptor()
    $plainBytes = [System.Text.Encoding]::UTF8.GetBytes($PlainText)
    $cipherBytes = $encryptor.TransformFinalBlock($plainBytes, 0, $plainBytes.Length)

    $base64 = [Convert]::ToBase64String($cipherBytes)
    $base64 = $base64.Replace('+', '-').Replace('/', '_').TrimEnd('=')

    $encryptor.Dispose()
    $aes.Dispose()

    return $base64
}

# ---------------------------------------------------------------------
# Helper: Send-CorsPreflight
#   Emulates the browser's OPTIONS request before every real call.
# ---------------------------------------------------------------------
function Send-CorsPreflight {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Uri,

        [Parameter(Mandatory = $true)]
        [string[]]$RequestHeaders,

        [string]$Method = "POST"
    )

    $optionsHeaders = @{
        "accept"                         = "*/*"
        "accept-encoding"                = "gzip, deflate, br, zstd"
        "accept-language"                = "en-US,en;q=0.9,zh-Hans;q=0.8,zh;q=0.7"
        "access-control-request-headers" = ($RequestHeaders -join ",")
        "access-control-request-method"  = $Method
        "origin"                         = $bbsOrigin
        "referer"                        = $bbsReferer
        "sec-fetch-dest"                 = "empty"
        "sec-fetch-mode"                 = "cors"
        "sec-fetch-site"                 = "same-site"
        "user-agent"                     = $baseHeaders["user-agent"]
    }

    try {
        $resp = Invoke-WebRequest -UseBasicParsing -Uri $Uri -Method OPTIONS `
            -Headers $optionsHeaders -ErrorAction Stop

        Write-Host "[CORS] OPTIONS $Uri -> HTTP $($resp.StatusCode)"
        if ($resp.StatusCode -ne 204 -and ($resp.StatusCode -lt 200 -or $resp.StatusCode -ge 300)) {
            throw "OPTIONS preflight rejected with HTTP $($resp.StatusCode)"
        }
    }
    catch {
        Write-Host "[ERROR] OPTIONS Preflight Failed for $Uri : $_"
        throw
    }
}

# ---------------------------------------------------------------------
# Helper: Invoke-BbsApiRequest
#   Every call: OPTIONS preflight -> short jitter sleep -> real request.
# ---------------------------------------------------------------------
function Invoke-BbsApiRequest {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Path,

        [ValidateSet("GET", "POST")]
        [string]$Method = "POST",

        [string]$Body = "{}",

        [string]$Token = $null
    )

    $uri = "$bbsBaseUri$Path"
    $headers = @{
        "accept"             = "application/json"
        "accept-encoding"    = "identity"
        "accept-language"    = "en-US,en;q=0.9,zh-Hans;q=0.8,zh;q=0.7"
        "origin"             = $bbsOrigin
        "referer"            = $bbsReferer
        "sec-ch-ua"          = "`"Microsoft Edge`";v=`"152`", `"Not?A_Brand`";v=`"24`", `"Chromium`";v=`"152`", `"Vivaldi`";v=`"8.2`""
        "sec-ch-ua-mobile"   = "?0"
        "sec-ch-ua-platform" = "`"Windows`""
        "sec-fetch-dest"     = "empty"
        "sec-fetch-mode"     = "cors"
        "sec-fetch-site"     = "same-site"
        "user-agent"         = $baseHeaders["user-agent"]
        "content-type"       = "application/json"
    }

    if ($Token) {
        $headers["authorization"] = $Token
        $requestHeaders = @("authorization", "content-type")
    }
    else {
        $requestHeaders = @("content-type")
    }

    Send-CorsPreflight -Uri $uri -RequestHeaders $requestHeaders -Method $Method

    Start-Sleep -Milliseconds (Get-Random -Minimum 20 -Maximum 50)

    Write-Host "[REQUEST] $Method $uri"
    if ($Method -eq "POST") {
        $resp = Invoke-WebRequest -UseBasicParsing -Uri $uri -Method $Method `
            -Headers $headers -ContentType "application/json" -Body $Body
    }
    else {
        $resp = Invoke-WebRequest -UseBasicParsing -Uri $uri -Method $Method -Headers $headers
    }
    return $resp
}

# ---------------------------------------------------------------------
# Helper: Assert-Success
#   Throws UnauthorizedAccessException for HTTP/API 401/403 so callers
#   can trigger a token refresh path.
# ---------------------------------------------------------------------
function Assert-Success {
    param(
        [Parameter(Mandatory = $true)]
        $Response,

        [Parameter(Mandatory = $true)]
        [string]$Context,

        [Parameter(Mandatory = $true)]
        [string]$Path
    )

    if ($Response.StatusCode -ne 200) {
        Write-Host "`n[ERROR] $Context - HTTP $($Response.StatusCode)`nFull Response:"
        Write-Host $Response.Content
        if ($script:AuthErrorCodes -contains [int]$Response.StatusCode) {
            throw [System.UnauthorizedAccessException]::new(
                "$Path HTTP $($Response.StatusCode) - token invalid or expired")
        }
        throw "Non-200 HTTP status encountered."
    }

    $json = $Response.Content | ConvertFrom-Json
    if ($json.Code -ne 0) {
        $errDesc = $codeInfo["$($json.Code)"]
        if (-not $errDesc) { $errDesc = "Unknown API Error" }

        if ($script:AuthErrorCodes -contains [int]$json.Code) {
            throw [System.UnauthorizedAccessException]::new(
                "$Path API Code=$($json.Code) ($errDesc), Message=$($json.Message)")
        }
        throw "$Path API error: Code=$($json.Code) ($errDesc), Message=$($json.Message)"
    }
    return $json
}

# ---------------------------------------------------------------------
# Helper: Write-ResponseInfo
# ---------------------------------------------------------------------
function Write-ResponseInfo {
    param(
        [Parameter(Mandatory = $true)]
        [Microsoft.PowerShell.Commands.WebResponseObject]$Response,

        [Parameter(Mandatory = $true)]
        [int]$Code,

        [Parameter(Mandatory = $true)]
        [string]$Prefix,

        [Parameter(Mandatory = $true)]
        [string]$Description
    )

    Write-Host "$Prefix$Description -> HTTP $($Response.StatusCode) | API Code: $Code"
    Write-Host "$($Response.Content)"
}

# ---------------------------------------------------------------------
# Helper: Get-BbsToken
#   Returns a usable BBS token (cached and validated, or freshly issued).
#   Probes /community/member/info since that endpoint truly requires auth.
# ---------------------------------------------------------------------
function Get-BbsToken {
    param(
        [Parameter(Mandatory = $true)]
        [hashtable]$Credentials,

        [int]$MaxRetries = 1
    )

    $slot = "bbs_community"

    for ($attempt = 0; $attempt -le $MaxRetries; $attempt++) {

        # --- 1. Try cached token ---
        if ($attempt -eq 0) {
            $store = Read-TokenStore -Path $tokenStoreFile
            $state = $store[$slot]
            if ($state -is [hashtable] -and $state["token"]) {
                try {
                    $probeResp = Invoke-BbsApiRequest -Path "/community/member/info" -Method "POST" -Body "{}" -Token $state["token"]
                    $null = Assert-Success $probeResp "(cached BBS token)" "/community/member/info"
                    Write-Host "[INFO] Cached BBS token is valid, reusing.`n"
                    return [string]$state["token"]
                }
                catch [System.UnauthorizedAccessException] {
                    Write-Host "[WARN] Cached BBS token rejected, clearing token only: $($_.Exception.Message)"
                    Clear-BbsToken -Path $tokenStoreFile -Slot $slot -Credentials $Credentials
                }
                catch {
                    Write-Host "[ERROR] Cached BBS token probe failed (network): $($_.Exception.Message)"
                    throw
                }
            }
        }

        # --- 2. Login with account/password ---
        $passwdMd5      = Get-Md5Hex -PlainText $Credentials.Password
        $encAccountName = Get-AesEncryptedString -PlainText $Credentials.Account
        $encPasswd      = Get-AesEncryptedString -PlainText $passwdMd5

        $loginBody = @{
            account_name = $encAccountName
            passwd       = $encPasswd
            source       = "phone"
        } | ConvertTo-Json -Compress

        Write-Host "`n[INFO] Logging into BBS community API to obtain token (attempt $($attempt + 1))..."
        Write-Host "[DEBUG] Encrypted account_name: $encAccountName"
        Write-Host "[DEBUG] Encrypted passwd      : $encPasswd"

        $resp = Invoke-BbsApiRequest -Path "/login/account" -Method "POST" -Body $loginBody
        $json = $resp.Content | ConvertFrom-Json

        if ($resp.StatusCode -ne 200 -or $json.Code -ne 0) {
            $errDesc = if ($json.Code) { "Code=$($json.Code)" } else { "HTTP $($resp.StatusCode)" }
            $errMsg  = "BBS login failed: $errDesc, Message=$($json.Message)"

            # Login endpoint: any failure means the credentials are wrong.
            # Clear gf2-account / gf2-password / bbs_community so the next
            # run prompts for credentials again.
            Clear-BbsCredentials -Path $tokenStoreFile
            throw $errMsg
        }

        $token = $json.data.account.token
        Write-Host "[OK] BBS token obtained successfully:`n$token`n"

        Set-BbsToken -Path $tokenStoreFile -Slot $slot -Token $token -Credentials $Credentials

        # --- 3. Sanity-verify the freshly issued token ---
        try {
            $verifyResp = Invoke-BbsApiRequest -Path "/community/member/info" -Method "POST" -Body "{}" -Token $token
            $null = Assert-Success $verifyResp "(new BBS token)" "/community/member/info"
            return $token
        }
        catch [System.UnauthorizedAccessException] {
            Write-Host "[WARN] Freshly issued token rejected by server: $($_.Exception.Message)"
            Clear-BbsToken -Path $tokenStoreFile -Slot $slot -Credentials $Credentials
            if ($attempt -ge $MaxRetries) {
                throw "Failed to obtain a working BBS token after $($MaxRetries + 1) attempt(s)."
            }
            Start-Sleep -Seconds 1
            continue
        }
        catch {
            Write-Host "[WARN] Post-login verification had a network issue, using issued token: $($_.Exception.Message)"
            return $token
        }
    }
}

# ---------------------------------------------------------------------
# Helper: Get-BbsCommanderInfo
# ---------------------------------------------------------------------
function Get-BbsCommanderInfo {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Token
    )

    try {
        $resp = Invoke-BbsApiRequest -Path "/community/member/info" -Method "POST" -Body "{}" -Token $Token
        $json = Assert-Success $resp "(commander info)" "/community/member/info"
    }
    catch [System.UnauthorizedAccessException] {
        throw
    }
    catch {
        Write-Host "[WARN] Failed to fetch commander info: $_"
        return $null
    }

    if (-not $json.data -or -not $json.data.user) { return $null }
    return $json.data.user
}

# ---------------------------------------------------------------------
# Helper: Invoke-BbsSignIn
# ---------------------------------------------------------------------
function Invoke-BbsSignIn {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Token
    )

    Write-Host "[INFO] Checking BBS community sign-in status..."
    $respStatus = Invoke-BbsApiRequest -Path "/community/task/get_current_sign_in_status" -Method "GET" -Token $Token
    $jsonStatus = Assert-Success $respStatus "(BBS sign status)" "/community/task/get_current_sign_in_status"
    $hasSignIn = $jsonStatus.data.has_sign_in
    Write-ResponseInfo -Response $respStatus -Code $jsonStatus.Code -Prefix "[OK] " `
        -Description "/community/task/get_current_sign_in_status has_sign_in=$hasSignIn"

    if ($hasSignIn) {
        Write-Host "[INFO] BBS community already signed in today, skipping."
        return
    }

    Write-Host "[INFO] BBS community not signed in yet, executing /community/task/sign_in..."
    Start-Sleep -Milliseconds (Get-Random -Minimum 300 -Maximum 600)
    $respSign = Invoke-BbsApiRequest -Path "/community/task/sign_in" -Method "POST" -Body "{}" -Token $Token
    $jsonSign = Assert-Success $respSign "(BBS sign_in)" "/community/task/sign_in"

    $data = $jsonSign.data
    $rewardDesc = "EXP +$($data.get_exp), Item: $($data.get_item_name) x$($data.get_item_count), Score +$($data.get_score)"
    Write-ResponseInfo -Response $respSign -Code $jsonSign.Code -Prefix "[OK] " `
        -Description "/community/task/sign_in $rewardDesc"
}

# ---------------------------------------------------------------------
# Helper: Invoke-BbsDailyBrowseAndLike
# ---------------------------------------------------------------------
function Invoke-BbsDailyBrowseAndLike {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Token
    )

    Write-Host "`n[INFO] Querying BBS daily task progress..."
    $respTasks = Invoke-BbsApiRequest -Path "/community/task/get_current_task_list" -Method "GET" -Token $Token
    $jsonTasks = Assert-Success $respTasks "(daily tasks)" "/community/task/get_current_task_list"

    $browseTask = $jsonTasks.data.daily_task | Where-Object { $_.task_name -eq "浏览帖子" }
    $likeTask   = $jsonTasks.data.daily_task | Where-Object { $_.task_name -eq "点赞帖子" }

    $browseDone = if ($browseTask) { [int]$browseTask.complete_count } else { 0 }
    $likeDone   = if ($likeTask)   { [int]$likeTask.complete_count }   else { 0 }

    $browseNeeded = [Math]::Max(0, 3 - $browseDone)
    $likeNeeded   = [Math]::Max(0, 3 - $likeDone)

    Write-Host "[INFO] Browse task: $browseDone/3, need $browseNeeded more"
    Write-Host "[INFO] Like task  : $likeDone/3, need $likeNeeded more"

    if ($browseNeeded -eq 0 -and $likeNeeded -eq 0) {
        Write-Host "[INFO] Both browse and like tasks already completed, skipping."
        return
    }

    $pinnedIds = @()
    Write-Host "`n[INFO] Fetching pinned announcement posts from category_id=1..."
    $respTop = Invoke-BbsApiRequest -Path "/community/top?category_id=1" -Method "GET" -Token $Token
    $jsonTop = Assert-Success $respTop "(top)" "/community/top"
    foreach ($item in $jsonTop.data) {
        $tid = [int]$item.topic_id
        if ($tid -gt 0 -and $pinnedIds -notcontains $tid) { $pinnedIds += $tid }
    }
    Write-Host "[INFO] Pinned announcement topic IDs: $($pinnedIds -join ', ')"

    $candidateIds = @($pinnedIds)
    if ($browseNeeded -gt 0 -and $candidateIds.Count -lt $browseNeeded) {
        Write-Host "[INFO] Pulling additional topics from list for browsing..."
        $listPath = "/community/topic/list?sort_type=1&category_id=1&query_type=1&theme_id=0" +
                    "&pub_time=0&reply_time=0&update_time=0&hot_value=0&last_tid=0&is_new_mark=0"
        $respList = Invoke-BbsApiRequest -Path $listPath -Method "GET" -Token $Token
        $jsonList = Assert-Success $respList "(topic list)" "/community/topic/list"
        foreach ($item in $jsonList.data.list) {
            $tid = [int]$item.topic_id
            if ($tid -gt 0 -and $candidateIds -notcontains $tid) { $candidateIds += $tid }
            if ($candidateIds.Count -ge $browseNeeded + 2) { break }
        }
    }

    $browsed = 0
    $likedAttempted = 0

    $pinnedTarget = @($pinnedIds | Select-Object -First 3)
    if ($pinnedTarget.Count -eq 0) {
        Write-Host "[WARN] No pinned announcement topics found."
    }

    foreach ($tid in $pinnedTarget) {
        try {
            $detailPath = "/community/topic/{0}" -f $tid
            $respDetail = Invoke-BbsApiRequest -Path $detailPath -Method "GET" -Token $Token
            $jsonDetail = Assert-Success $respDetail "(topic $tid)" "/community/topic"
        }
        catch {
            Write-Host "[WARN] Failed to load topic $tid : $_"
            continue
        }

        $title  = $jsonDetail.data.title
        $isLike = [bool]$jsonDetail.data.is_like

        if ($browsed -lt $browseNeeded) {
            $browsed++
            Write-Host "[OK] Browsed topic $tid '$title' -> $browsed/$browseNeeded"
            Start-Sleep -Milliseconds (Get-Random -Minimum 800 -Maximum 1500)
        }

        if ($likeNeeded -gt 0) {
            $likePath = "/community/topic/like/{0}?id={0}" -f $tid

            if ($isLike) {
                try {
                    Invoke-BbsApiRequest -Path $likePath -Method "GET" -Token $Token | Out-Null
                    Write-Host "[INFO] Topic $tid was already liked, cancelled first."
                    Start-Sleep -Milliseconds (Get-Random -Minimum 700 -Maximum 1200)
                }
                catch {
                    Write-Host "[WARN] Pre-cleanup failed for topic $tid : $_"
                }
            }

            try {
                Invoke-BbsApiRequest -Path $likePath -Method "GET" -Token $Token | Out-Null
                $likedAttempted++
                Write-Host "[OK] Liked topic $tid '$title' -> attempted $likedAttempted/$($pinnedTarget.Count)"
                Start-Sleep -Milliseconds (Get-Random -Minimum 800 -Maximum 1500)
            }
            catch {
                Write-Host "[WARN] Like failed for topic $tid : $_"
                continue
            }

            try {
                Invoke-BbsApiRequest -Path $likePath -Method "GET" -Token $Token | Out-Null
                Write-Host "[OK] Un-liked topic $tid, state restored to not-liked."
                Start-Sleep -Milliseconds (Get-Random -Minimum 700 -Maximum 1200)
            }
            catch {
                Write-Host "[WARN] Un-like failed for topic $tid : $_"
            }
        }
    }

    if ($browsed -lt $browseNeeded) {
        foreach ($tid in $candidateIds) {
            if ($browsed -ge $browseNeeded) { break }
            if ($pinnedTarget -contains $tid) { continue }

            try {
                $detailPath = "/community/topic/{0}" -f $tid
                $respDetail = Invoke-BbsApiRequest -Path $detailPath -Method "GET" -Token $Token
                $jsonDetail = Assert-Success $respDetail "(topic $tid)" "/community/topic"
            }
            catch {
                Write-Host "[WARN] Failed to load topic $tid : $_"
                continue
            }

            $browsed++
            $title = $jsonDetail.data.title
            Write-Host "[OK] Browsed topic $tid '$title' -> $browsed/$browseNeeded"
            Start-Sleep -Milliseconds (Get-Random -Minimum 800 -Maximum 1500)
        }
    }

    Write-Host "`n[INFO] Browsed $browsed topic entries, attempted $likedAttempted like on pinned topics."
}

# ---------------------------------------------------------------------
# Helper: Invoke-BbsDailyShare
# ---------------------------------------------------------------------
function Invoke-BbsDailyShare {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Token
    )

    Write-Host "`n[INFO] Checking BBS daily share task status..."
    $respTasks = Invoke-BbsApiRequest -Path "/community/task/get_current_task_list" -Method "GET" -Token $Token
    $jsonTasks = Assert-Success $respTasks "(daily tasks)" "/community/task/get_current_task_list"

    $shareTask = $jsonTasks.data.daily_task | Where-Object { $_.task_name -eq "分享帖子" }
    $shareDone = if ($shareTask) { [int]$shareTask.complete_count } else { 0 }

    Write-Host "[INFO] Share task: $shareDone/1"

    if ($shareDone -ge 1) {
        Write-Host "[INFO] Share task already completed today, skipping."
        return
    }

    $respTop = Invoke-BbsApiRequest -Path "/community/top?category_id=1" -Method "GET" -Token $Token
    $jsonTop = Assert-Success $respTop "(top)" "/community/top"

    $shareTid = 0
    if ($jsonTop.data -and $jsonTop.data.Count -gt 0) {
        $shareTid = [int]$jsonTop.data[0].topic_id
    }
    if ($shareTid -le 0) {
        throw "Cannot find any pinned announcement topic for the share task."
    }

    $sharePath = "/community/topic/share/{0}?id={0}" -f $shareTid
    Write-Host "[INFO] Executing share for topic $shareTid..."
    $respShare = Invoke-BbsApiRequest -Path $sharePath -Method "GET" -Token $Token
    $jsonShare = Assert-Success $respShare "(share)" "/community/topic/share"

    Write-ResponseInfo -Response $respShare -Code $jsonShare.Code -Prefix "[OK] " `
        -Description "/community/topic/share/$shareTid author=$($jsonShare.data.author), title=$($jsonShare.data.title)"
}

# ---------------------------------------------------------------------
# Helper: Invoke-BbsDailyExchange
#   Wishlist value is the max number of exchanges per run, capped by the
#   server-side remaining quota.
# ---------------------------------------------------------------------
function Invoke-BbsDailyExchange {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Token
    )

    Write-Host "`n[INFO] Fetching BBS community exchange list..."
    $respList = Invoke-BbsApiRequest -Path "/community/item/exchange_list" -Method "GET" -Token $Token
    $jsonList = Assert-Success $respList "(exchange list)" "/community/item/exchange_list"

    $items = $jsonList.data.list
    if (-not $items -or $items.Count -eq 0) {
        Write-Host "[INFO] No exchange items available."
        return
    }

    Write-Host "[INFO] Current exchange list, server-side:"
    foreach ($it in $items) {
        $remain = [int]$it.max_exchange_count - [int]$it.exchange_count
        $wish   = if ($exchangeConfig.ContainsKey([string]$it.item_name)) { $exchangeConfig[[string]$it.item_name] } else { "-" }
        Write-Host ("  - exchange_id={0}, name='{1}', count={2}, use_score={3}, cycle={4}, exchanged={5}/{6}, remaining={7}, wish={8}" -f `
            $it.exchange_id, $it.item_name, $it.item_count, $it.use_score, $it.cycle, `
            $it.exchange_count, $it.max_exchange_count, $remain, $wish)
    }

    Write-Host "`n[INFO] Processing wishlist..."

    foreach ($it in $items) {
        $id      = [int]$it.exchange_id
        $name    = [string]$it.item_name
        $maxCnt  = [int]$it.max_exchange_count
        $doneCnt = [int]$it.exchange_count
        $remain  = $maxCnt - $doneCnt

        if (-not $exchangeConfig.ContainsKey($name)) {
            Write-Host "[INFO] Skip '$name', not in exchange wishlist."
            continue
        }

        $targetCount = [int]$exchangeConfig[$name]
        if ($targetCount -le 0) {
            Write-Host "[INFO] Skip '$name', disabled in wishlist."
            continue
        }
        if ($remain -le 0) {
            Write-Host "[INFO] Skip '$name', already exchanged $doneCnt/$maxCnt."
            continue
        }

        $toExchange = [Math]::Min($targetCount, $remain)
        if ($toExchange -lt $targetCount) {
            Write-Host "[INFO] '$name' wishlist wants $targetCount, server allows only $remain, will exchange $toExchange."
        }
        else {
            Write-Host "[INFO] '$name' will exchange $toExchange time entries, remaining quota $remain/$maxCnt."
        }

        for ($i = 1; $i -le $toExchange; $i++) {
            $body = @{ exchange_id = $id } | ConvertTo-Json -Compress
            Write-Host "[REQUEST] POST $bbsBaseUri/community/item/exchange exchange_id=$id, name='$name', count=$($it.item_count), attempt $i/$toExchange"
            $respEx = Invoke-BbsApiRequest -Path "/community/item/exchange" -Method "POST" -Body $body -Token $Token
            $jsonEx = Assert-Success $respEx "(exchange)" "/community/item/exchange"
            Write-ResponseInfo -Response $respEx -Code $jsonEx.Code -Prefix "[OK] " `
                -Description "/community/item/exchange exchange_id=$id, name='$name', attempt $i/$toExchange"

            Start-Sleep -Milliseconds (Get-Random -Minimum 700 -Maximum 1200)
        }
    }

    Write-Host "`n[INFO] Refreshing exchange list after operations..."
    $respList2 = Invoke-BbsApiRequest -Path "/community/item/exchange_list" -Method "GET" -Token $Token
    $jsonList2 = Assert-Success $respList2 "(exchange list refresh)" "/community/item/exchange_list"

    Write-Host "[INFO] Updated exchange list, server-side:"
    foreach ($it in $jsonList2.data.list) {
        $remain = [int]$it.max_exchange_count - [int]$it.exchange_count
        Write-Host ("  - exchange_id={0}, name='{1}', exchanged={2}/{3}, remaining={4}" -f `
            $it.exchange_id, $it.item_name, $it.exchange_count, $it.max_exchange_count, $remain)
    }
}

# ---------------------------------------------------------------------
# Helper: Get-BbsTodayScoreSummary
# ---------------------------------------------------------------------
function Get-BbsTodayScoreSummary {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Token
    )

    $summary = @{
        Gained  = 0
        Spent   = 0
        Entries = @()
    }

    try {
        $resp = Invoke-BbsApiRequest -Path "/community/member/score_log?page_num=1&page_size=50" -Method "GET" -Token $Token
        $json = Assert-Success $resp "(score log)" "/community/member/score_log"
    }
    catch [System.UnauthorizedAccessException] {
        throw
    }
    catch {
        Write-Host "[WARN] Failed to fetch score log: $_"
        return $summary
    }

    if (-not $json.data -or -not $json.data.list) { return $summary }

    $today = (Get-Date).ToString("yyyy-MM-dd")
    foreach ($item in $json.data.list) {
        $logTime = [string]$item.log_time
        if (-not $logTime.StartsWith($today)) { continue }

        $score = [int]$item.score
        $summary.Entries += $item
        if ($score -ge 0) { $summary.Gained += $score }
        else              { $summary.Spent  += [Math]::Abs($score) }
    }

    return $summary
}

# ---------------------------------------------------------------------
# Helper: Invoke-WithTokenRecovery
#   On auth error: clear token only, re-login with stored credentials, retry once.
# ---------------------------------------------------------------------
function Invoke-WithTokenRecovery {
    param(
        [Parameter(Mandatory = $true)]
        [scriptblock]$Action,

        [Parameter(Mandatory = $true)]
        [ref]$TokenRef,

        [Parameter(Mandatory = $true)]
        [hashtable]$Credentials
    )

    try {
        & $Action
    }
    catch [System.UnauthorizedAccessException] {
        Write-Host "[WARN] Token rejected during operation, re-authenticating: $($_.Exception.Message)"
        Clear-BbsToken -Path $tokenStoreFile -Slot "bbs_community" -Credentials $Credentials
        $TokenRef.Value = Get-BbsToken -Credentials $Credentials
        & $Action
    }
}

# ---------------------------------------------------------------------
# Main Execution Pipeline
# ---------------------------------------------------------------------

# 1. Load credentials from gf2-account / gf2-password; prompt and save if missing.
try {
    $bbsCredentials = Get-BbsCredentials -Path $tokenStoreFile
    Write-Host "[INFO] Loaded credentials for account '$($bbsCredentials.Account)' from $tokenStoreFile"
}
catch {
    Write-Host ""
    Write-Host "[FATAL] $($_.Exception.Message)" -ForegroundColor Red
    Write-Host ""
    Write-Host "  To create '$tokenStoreFile' manually, run this once in PowerShell:" -ForegroundColor Cyan
    Write-Host "  -------------------------------------------------------------" -ForegroundColor DarkGray
    Write-Host "  @{ 'gf2-account' = 'your-phone'; 'gf2-password' = 'your-password' } |" -ForegroundColor DarkGray
    Write-Host "      ConvertTo-Json | Set-Content -LiteralPath '$tokenStoreFile' -Encoding UTF8" -ForegroundColor DarkGray
    Write-Host "  -------------------------------------------------------------" -ForegroundColor DarkGray
    exit 1
}

# 2. Obtain a dedicated BBS token (reuse cached if valid, else re-login).
$bbsToken = Get-BbsToken -Credentials $bbsCredentials

# 3. Run the workload, one auto-recovery on 401/403.
Invoke-WithTokenRecovery -TokenRef ([ref]$bbsToken) -Credentials $bbsCredentials -Action {
    $script:commanderInfo = Get-BbsCommanderInfo -Token $bbsToken
    Invoke-BbsSignIn -Token $bbsToken
    Invoke-BbsDailyBrowseAndLike -Token $bbsToken
    Invoke-BbsDailyShare -Token $bbsToken
    Invoke-BbsDailyExchange -Token $bbsToken
}

# 4. Pull today's score log after all operations so this run is included.
$script:todayScore = Get-BbsTodayScoreSummary -Token $bbsToken

# 5. Summary
Write-Host "`n========================================"
Write-Host "[SUMMARY] BBS community tasks processed:"
Write-Host "  - Login       : success"
Write-Host "  - Sign-in     : completed"
Write-Host "  - Daily tasks : browse + like auto-reverted + share"
Write-Host "  - Exchange    : wishlist processed"

# --- Commander profile ---
Write-Host ""
Write-Host "[COMMANDER]"
if ($script:commanderInfo) {
    $u = $script:commanderInfo

    $bbsNick    = $u.nick_name
    $bbsUid     = $u.uid
    $bbsLevel   = $u.level
    $bbsExp     = $u.exp
    $bbsNextExp = $u.next_lv_exp
    $bbsScore   = $u.score
    $ipLoc      = if ($u.ip_location) { ([string]$u.ip_location).Trim() } else { $null }

    $showGame   = [bool]$u.show_game
    $gameNick   = $u.game_nick_name
    $gameUid    = $u.game_uid
    $gameLevel  = $u.game_commander_level

    Write-Host "  [BBS]"
    if ($bbsNick)  { Write-Host "    - Nickname   : $bbsNick" }
    if ($bbsUid)   { Write-Host "    - UID        : $bbsUid" }
    if ($bbsLevel) {
        if ($bbsExp -and $bbsNextExp) {
            Write-Host "    - Level      : $bbsLevel, EXP $bbsExp/$bbsNextExp"
        } else {
            Write-Host "    - Level      : $bbsLevel"
        }
    }
    if ($null -ne $bbsScore) { Write-Host "    - Score      : $bbsScore" }
    if ($ipLoc)    { Write-Host "    - IP location: $ipLoc" }

    Write-Host "  [Game]"
    if (-not $showGame) {
        Write-Host "    hidden by user show_game setting"
    }
    else {
        if ($gameNick)  { Write-Host "    - Nickname   : $gameNick" }
        if ($gameUid)   { Write-Host "    - UID        : $gameUid" }
        if ($gameLevel) { Write-Host "    - Level      : $gameLevel" }

        if (-not ($gameNick -or $gameUid -or $gameLevel)) {
            Write-Host "    game profile not returned by the API"
        }
    }
}
else {
    Write-Host "  profile info not available from the API"
}

# --- Today's score accounting ---
Write-Host ""
Write-Host "[TODAY'S SCORE]"
if ($script:todayScore) {
    Write-Host ("  - Gained     : +{0}" -f $script:todayScore.Gained)
    Write-Host ("  - Spent      : -{0}" -f $script:todayScore.Spent)
    Write-Host ("  - Net change : {0}"  -f ($script:todayScore.Gained - $script:todayScore.Spent))

    if ($script:todayScore.Entries.Count -gt 0) {
        Write-Host "  - Detail:"
        foreach ($e in $script:todayScore.Entries) {
            $s    = [int]$e.score
            $scoreText = if ($s -ge 0) { "+$s" } else { "$s" }
            Write-Host ("      {0}  {1,5}  {2}" -f $e.log_time, $scoreText, $e.reason)
        }
    }
    else {
        Write-Host "  no entries logged today yet"
    }
}
else {
    Write-Host "  score log unavailable"
}

Write-Host "========================================"
Write-Host "[DONE] Script finished successfully."