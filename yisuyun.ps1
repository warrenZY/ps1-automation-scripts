<#
.SYNOPSIS
    Yisuyun airport auto check-in.
.DESCRIPTION
    1. Read account/password (and optional custom server) from yisuyun-tokens.json.
       Prompt interactively to create or fill missing keys.
    2. Pick a reachable server: custom server from the JSON if present,
       otherwise probe the 5 built-in mirrors. When all mirrors fail,
       prompt the user for a new server URL and persist it to the JSON.
    3. Log in via POST /auth/login (form-urlencoded, email/passwd).
       SSPanel returns {"ret":2,"msg":"µ«¬º≥…π¶"} on success and
       {"ret":0,"msg":"” œ‰ªÚ’ﬂ√‹¬Î¥ÌŒÛ"} on credential failure.
       On a credential failure, account and password are both removed
       from the JSON so the next run restarts the setup flow from scratch.
    4. Fetch /user/accounts, parse every relogin('...') block, and for each
       account whose type is not "∆’Õ®", POST /user/redirect to switch
       sessions, then POST /user/checkin to claim the daily reward.
    5. Switch back to the primary account and print a summary.

.NOTES
    Author: WarrenZY
    Requires PowerShell 5.1 or later

    Credentials are read from yisuyun-tokens.json:
      account  = login email
      password = login password, plain text
      server   = optional custom base URL, e.g. https://www.yisuyun.xyz
    If account/password are missing, the script prompts for them and
    saves them back to the same file. If the server rejects the password,
    both account and password are cleared so the next run prompts for
    them again just like a first-time setup.
#>

# Force TLS 1.2 so PowerShell 5.1 can talk to HTTPS servers.
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

# ---------------------------------------------------------------------
# Configuration
# ---------------------------------------------------------------------
$defaultServers = @(
    "https://www.1suyun.cc",
    "https://www.yisuyun.cv",
    "https://www.yisuyun.mom",
    "https://www.yisuyun.pro",
    "https://www.yisuyun.sbs"
)

$baseHeaders = @{
    "user-agent" = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/152.0.0.0 Safari/537.36"
}

# Known SSPanel credential-rejection messages. Matching is exact-ish so
# unrelated failures (captcha, rate limit, maintenance) do NOT wipe creds.
$credentialErrorPatterns = @(
    '” œ‰ªÚ’ﬂ√‹¬Î¥ÌŒÛ',
    '” œ‰ªÚ√‹¬Î¥ÌŒÛ',
    '”√ªß√˚ªÚ√‹¬Î¥ÌŒÛ',
    '’À∫≈ªÚ√‹¬Î¥ÌŒÛ',
    'é§ÃñªÚ√‹¥aÂe’`',
    'incorrect password',
    'invalid credentials'
)

# ---------------------------------------------------------------------
# Shared JSON store yisuyun-tokens.json
# ---------------------------------------------------------------------
$storeDir  = if ($PSScriptRoot) { $PSScriptRoot } else { (Get-Location).Path }
$storeFile = Join-Path -Path $storeDir -ChildPath "yisuyun-tokens.json"

# ---------------------------------------------------------------------
# Helper: Read-TokenStore / Save-TokenStore
# ---------------------------------------------------------------------
function Read-TokenStore {
    param([Parameter(Mandatory = $true)][string]$Path)

    if (-not (Test-Path -LiteralPath $Path)) { return @{} }

    try {
        $raw = Get-Content -LiteralPath $Path -Raw -Encoding UTF8
        if ([string]::IsNullOrWhiteSpace($raw)) { return @{} }

        $obj = $raw | ConvertFrom-Json
        $store = @{}
        foreach ($p in $obj.PSObject.Properties) { $store[$p.Name] = $p.Value }
        return $store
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
        $Store | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $Path -Encoding UTF8
    }
    catch {
        Write-Host "[WARN] Failed to write token store '$Path': $_"
    }
}

# ---------------------------------------------------------------------
# Helper: ConvertTo-FormBody
#   Invoke-WebRequest does NOT url-encode hashtable bodies in PS 5.1,
#   so we build "k=v&k2=v2" with proper escaping ourselves.
# ---------------------------------------------------------------------
function ConvertTo-FormBody {
    param([Parameter(Mandatory = $true)][hashtable]$Data)

    $pairs = @()
    foreach ($k in $Data.Keys) {
        $ek = [System.Net.WebUtility]::UrlEncode([string]$k)
        $ev = [System.Net.WebUtility]::UrlEncode([string]$Data[$k])
        $pairs += "$ek=$ev"
    }
    return ($pairs -join "&")
}

# ---------------------------------------------------------------------
# Helper: Get-AccountCredentials
# ---------------------------------------------------------------------
function Get-AccountCredentials {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][hashtable]$Store
    )

    $account  = [string]$Store["account"]
    $password = [string]$Store["password"]

    $missing = @()
    if ([string]::IsNullOrWhiteSpace($account))  { $missing += "account"  }
    if ([string]::IsNullOrWhiteSpace($password)) { $missing += "password" }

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
        $account = Read-Host "  account  (login email)"
    }
    if ([string]::IsNullOrWhiteSpace($password)) {
        $sec = Read-Host "  password (login password)" -AsSecureString
        $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($sec)
        try   { $password = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr) }
        finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr) }
    }

    if ([string]::IsNullOrWhiteSpace($account) -or [string]::IsNullOrWhiteSpace($password)) {
        throw "Aborted: credentials were not provided."
    }

    $Store["account"]  = $account
    $Store["password"] = $password
    Save-TokenStore -Path $Path -Store $Store
    Write-Host "[SETUP] Saved credentials to '$Path'." -ForegroundColor Green

    return @{ Account = $account; Password = $password }
}

# ---------------------------------------------------------------------
# Helper: Test-ServerReachable
#   Any HTTP response (including 4xx/5xx) counts as reachable.
# ---------------------------------------------------------------------
function Test-ServerReachable {
    param([Parameter(Mandatory = $true)][string]$Url)

    foreach ($method in @("Head", "Get")) {
        try {
            $null = Invoke-WebRequest -Uri $Url -Method $method -TimeoutSec 5 `
                -UseBasicParsing -ErrorAction Stop
            return $true
        }
        catch {
            if ($_.Exception.Response) { return $true }
        }
    }
    return $false
}

# ---------------------------------------------------------------------
# Helper: Get-ServerUrl
#   Priority: custom server in JSON > 5 defaults > interactive input.
# ---------------------------------------------------------------------
function Get-ServerUrl {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][hashtable]$Store
    )

    $custom = [string]$Store["server"]
    if (-not [string]::IsNullOrWhiteSpace($custom)) {
        if (Test-ServerReachable -Url $custom) {
            Write-Host "[INFO] Using custom server from store: $custom"
            return $custom.TrimEnd('/')
        }
        Write-Host "[WARN] Stored server '$custom' is unreachable, probing defaults..." -ForegroundColor Yellow
    }

    foreach ($s in $defaultServers) {
        Write-Host "[INFO] Probing $s ..."
        if (Test-ServerReachable -Url $s) {
            Write-Host "[OK] Reachable: $s" -ForegroundColor Green
            return $s
        }
        Write-Host "[WARN] Unreachable: $s" -ForegroundColor DarkYellow
    }

    Write-Host ""
    Write-Host "[SETUP] All default servers are unreachable." -ForegroundColor Yellow

    if (-not ([Environment]::UserInteractive -and $Host.Name -ne "ServerRemoteHost")) {
        throw "No reachable server and interactive input is not available."
    }

    while ($true) {
        $inputUrl = Read-Host "  Enter a reachable server URL (e.g. https://www.yisuyun.xyz)"
        if ([string]::IsNullOrWhiteSpace($inputUrl)) {
            throw "Aborted: no server URL provided."
        }
        $inputUrl = $inputUrl.Trim().TrimEnd('/')
        if ($inputUrl -notmatch '^https?://') { $inputUrl = "https://$inputUrl" }

        if (Test-ServerReachable -Url $inputUrl) {
            $Store["server"] = $inputUrl
            Save-TokenStore -Path $Path -Store $Store
            Write-Host "[SETUP] Saved server '$inputUrl' to '$Path'." -ForegroundColor Green
            return $inputUrl
        }
        Write-Host "[WARN] '$inputUrl' is also unreachable, try again." -ForegroundColor Yellow
    }
}

# ---------------------------------------------------------------------
# Helper: Test-CredentialErrorMessage
# ---------------------------------------------------------------------
function Test-CredentialErrorMessage {
    param([Parameter(Mandatory = $true)][string]$Message)

    foreach ($p in $credentialErrorPatterns) {
        if ($Message -match [regex]::Escape($p)) { return $true }
    }
    return $false
}

# ---------------------------------------------------------------------
# Helper: Invoke-YsyLogin
#   SSPanel success : {"ret":2,"msg":"µ«¬º≥…π¶"}
#   SSPanel failure : {"ret":0,"msg":"” œ‰ªÚ’ﬂ√‹¬Î¥ÌŒÛ"}
#   Some forks may use ret=1 or ret=true on success.
# ---------------------------------------------------------------------
function Invoke-YsyLogin {
    param(
        [Parameter(Mandatory = $true)][string]$BaseUri,
        [Parameter(Mandatory = $true)][string]$Account,
        [Parameter(Mandatory = $true)][string]$Password,
        [Parameter(Mandatory = $true)][Microsoft.PowerShell.Commands.WebRequestSession]$Session
    )

    $uri  = "$BaseUri/auth/login"
    $body = ConvertTo-FormBody -Data @{
        email       = $Account
        passwd      = $Password
        code        = ""
        remember_me = "week"
    }

    # Headers copied from the browser HAR, minus the cookie header
    # (the WebRequestSession injects cookies automatically).
    $headers = $baseHeaders.Clone()
    $headers["x-requested-with"] = "XMLHttpRequest"
    $headers["accept"]           = "application/json, text/javascript, */*; q=0.01"
    $headers["origin"]           = $BaseUri
    $headers["referer"]          = "$BaseUri/auth/login"

    Write-Host "[REQUEST] POST $uri (email=$Account)"
    try {
        $resp = Invoke-WebRequest -Uri $uri -Method Post -WebSession $Session `
            -Headers $headers -Body $body `
            -ContentType "application/x-www-form-urlencoded; charset=UTF-8" `
            -UseBasicParsing -ErrorAction Stop
    }
    catch {
        if ($_.Exception.Response) {
            $stream = $_.Exception.Response.GetResponseStream()
            $reader = New-Object System.IO.StreamReader($stream)
            $text   = $reader.ReadToEnd()
            throw "Login request failed: HTTP $([int]$_.Exception.Response.StatusCode), body=$text"
        }
        throw "Login request failed: $($_.Exception.Message)"
    }

    try {
        $json = $resp.Content | ConvertFrom-Json
    }
    catch {
        throw "Login response is not valid JSON: $($resp.Content)"
    }

    # Explicit failure branch first, so ret=0 is never mistaken for success
    # even if a future fork adds a non-empty msg.
    if ($null -ne $json.ret -and ($json.ret -eq 0 -or $json.ret -eq $false)) {
        $serverMsg = if ($json.msg) { [string]$json.msg } else { "ret=$($json.ret)" }
        throw "Login failed: $serverMsg"
    }

    # Success: ret 1, ret 2, ret true, or msg contains µ«¬º≥…π¶.
    $isSuccess = ($json.ret -eq 1) -or ($json.ret -eq 2) -or ($json.ret -eq $true) -or
                 ([string]$json.msg -match 'µ«¬º≥…π¶')
    if (-not $isSuccess) {
        $serverMsg = if ($json.msg) { [string]$json.msg } else { "ret=$($json.ret)" }
        throw "Login failed: $serverMsg"
    }
    Write-Host "[OK] Logged in as '$Account'." -ForegroundColor Green
}

# ---------------------------------------------------------------------
# Helper: Get-YsyAccounts
#   Parse /user/accounts into an array of { Email, Type }.
#   Each block looks like:
#     <div class="list-item ..." onclick="relogin('X')">
#       ...
#       <span class="card-tag ...">TYPE</span>
#     </div>
# ---------------------------------------------------------------------
function Get-YsyAccounts {
    param(
        [Parameter(Mandatory = $true)][string]$BaseUri,
        [Parameter(Mandatory = $true)][Microsoft.PowerShell.Commands.WebRequestSession]$Session
    )

    $uri = "$BaseUri/user/accounts"
    Write-Host "[REQUEST] GET $uri"

    $resp = Invoke-WebRequest -Uri $uri -Method Get -WebSession $Session `
        -Headers $baseHeaders -UseBasicParsing -ErrorAction Stop
    $html = $resp.Content

    $accounts = @()
    $blockPattern = '(?s)<div[^>]*onclick="relogin\(''([^'']+)''\)"[^>]*>(.*?)</div>'
    foreach ($m in [regex]::Matches($html, $blockPattern)) {
        $email   = $m.Groups[1].Value
        $content = $m.Groups[2].Value

        $tag  = [regex]::Match($content, '<span[^>]*class="card-tag[^"]*"[^>]*>([^<]+)</span>')
        $type = if ($tag.Success) { $tag.Groups[1].Value.Trim() } else { "" }

        $accounts += [PSCustomObject]@{ Email = $email; Type = $type }
    }
    return $accounts
}

# ---------------------------------------------------------------------
# Helper: Invoke-YsyRedirect
#   POST /user/redirect with email; the server replies 302 /user and
#   sets new uid/email/key/ip/expire_in cookies. Invoke-WebRequest with
#   -WebSession follows the redirect and updates the session automatically.
# ---------------------------------------------------------------------
function Invoke-YsyRedirect {
    param(
        [Parameter(Mandatory = $true)][string]$BaseUri,
        [Parameter(Mandatory = $true)][string]$Email,
        [Parameter(Mandatory = $true)][Microsoft.PowerShell.Commands.WebRequestSession]$Session
    )

    $uri  = "$BaseUri/user/redirect"
    $body = ConvertTo-FormBody -Data @{ email = $Email }

    $headers = $baseHeaders.Clone()
    $headers["origin"]  = $BaseUri
    $headers["referer"] = "$BaseUri/user/accounts"

    Write-Host "[REQUEST] POST $uri (email=$Email)"
    $null = Invoke-WebRequest -Uri $uri -Method Post -WebSession $Session `
        -Headers $headers -Body $body `
        -ContentType "application/x-www-form-urlencoded; charset=UTF-8" `
        -UseBasicParsing -MaximumRedirection 10 -ErrorAction Stop
}

# ---------------------------------------------------------------------
# Helper: Invoke-YsyCheckin
#   Response shape: { "ret": true, "msg": "...", "trafficInfo": {...} }
#   So success is "ret is truthy", same as the browser-side `if (data.ret)`.
# ---------------------------------------------------------------------
function Invoke-YsyCheckin {
    param(
        [Parameter(Mandatory = $true)][string]$BaseUri,
        [Parameter(Mandatory = $true)][Microsoft.PowerShell.Commands.WebRequestSession]$Session
    )

    $uri = "$BaseUri/user/checkin"
    Write-Host "[REQUEST] POST $uri"

    $headers = $baseHeaders.Clone()
    $headers["x-requested-with"] = "XMLHttpRequest"
    $headers["accept"]           = "application/json, text/javascript, */*; q=0.01"
    $headers["origin"]           = $BaseUri
    $headers["referer"]          = "$BaseUri/user"

    try {
        $resp = Invoke-WebRequest -Uri $uri -Method Post -WebSession $Session `
            -Headers $headers -Body "" `
            -ContentType "application/x-www-form-urlencoded; charset=UTF-8" `
            -UseBasicParsing -ErrorAction Stop
    }
    catch {
        if ($_.Exception.Response) {
            $stream = $_.Exception.Response.GetResponseStream()
            $reader = New-Object System.IO.StreamReader($stream)
            $text   = $reader.ReadToEnd()
            return [PSCustomObject]@{
                Status  = "error"
                Message = "HTTP $([int]$_.Exception.Response.StatusCode): $text"
            }
        }
        return [PSCustomObject]@{ Status = "error"; Message = $_.Exception.Message }
    }

    $json = $resp.Content | ConvertFrom-Json
    $msg  = if ($json.msg) { $json.msg } elseif ($json.message) { $json.message } else { "Check-in complete." }

    # Match the frontend: `if (data.ret) { success } else { failure }`
    if ([bool]$json.ret) {
        return [PSCustomObject]@{ Status = "success"; Message = $msg }
    }
    if ($msg -match "“—.*«©µΩ|«©µΩ.*π˝") {
        return [PSCustomObject]@{ Status = "already"; Message = "Already signed in today." }
    }
    return [PSCustomObject]@{ Status = "error"; Message = $msg }
}

# =====================================================================
# Main Execution Pipeline
# =====================================================================

# 1. Load credentials from the shared JSON store, prompting if needed.
$store = Read-TokenStore -Path $storeFile
try {
    $creds = Get-AccountCredentials -Path $storeFile -Store $store
}
catch {
    Write-Host ""
    Write-Host "[FATAL] $($_.Exception.Message)" -ForegroundColor Red
    Write-Host ""
    Write-Host "  To create '$storeFile' manually, run this once in PowerShell:" -ForegroundColor Cyan
    Write-Host "  -------------------------------------------------------------" -ForegroundColor DarkGray
    Write-Host "  @{ 'account' = 'your-email'; 'password' = 'your-password' } |" -ForegroundColor DarkGray
    Write-Host "      ConvertTo-Json | Set-Content -LiteralPath '$storeFile' -Encoding UTF8" -ForegroundColor DarkGray
    Write-Host "  -------------------------------------------------------------" -ForegroundColor DarkGray
    exit 1
}

# 2. Resolve a reachable server.
try {
    $server = Get-ServerUrl -Path $storeFile -Store $store
}
catch {
    Write-Host ""
    Write-Host "[FATAL] $($_.Exception.Message)" -ForegroundColor Red
    exit 1
}

# 3. Log in. On credential rejection, account and password are both
#    cleared so the next run restarts the setup flow from scratch,
#    identical to a first-time initialisation.
$session = New-Object Microsoft.PowerShell.Commands.WebRequestSession
try {
    Invoke-YsyLogin -BaseUri $server -Account $creds.Account -Password $creds.Password -Session $session
}
catch {
    $errMsg = $_.Exception.Message
    Write-Host ""
    Write-Host "[FATAL] $errMsg" -ForegroundColor Red

    if (Test-CredentialErrorMessage -Message $errMsg) {
        $store.Remove('account')
        $store.Remove('password')
        Save-TokenStore -Path $storeFile -Store $store
        Write-Host "[INFO] Credentials rejected. Cleared 'account' and 'password' in '$storeFile'." -ForegroundColor Yellow
        Write-Host "       Re-run to enter the account and password again, same as first-time setup." -ForegroundColor Yellow
    }
    exit 1
}

# 4. Fetch the account list.
try {
    $accounts = @(Get-YsyAccounts -BaseUri $server -Session $session)
}
catch {
    Write-Host "[FATAL] Failed to fetch /user/accounts: $($_.Exception.Message)" -ForegroundColor Red
    exit 1
}

if ($accounts.Count -eq 0) {
    Write-Host "[ERROR] No accounts found on /user/accounts page." -ForegroundColor Red
    exit 1
}

Write-Host ""
Write-Host "[INFO] Discovered $($accounts.Count) account(s):"
foreach ($a in $accounts) {
    Write-Host ("  - {0,-32} [{1}]" -f $a.Email, $a.Type)
}
Write-Host ""

# 5. Check in on every account whose type is not "∆’Õ®".
$results = @()
foreach ($a in $accounts) {
    if ($a.Type -eq "∆’Õ®") {
        Write-Host "[INFO] Skip '$($a.Email)' (type=∆’Õ®)"
        $results += [PSCustomObject]@{
            Email   = $a.Email
            Type    = $a.Type
            Status  = "skipped"
            Message = "Type is ∆’Õ®, skipped."
        }
        continue
    }

    try {
        Write-Host "[INFO] Switching to '$($a.Email)' (type=$($a.Type))..."
        Invoke-YsyRedirect -BaseUri $server -Email $a.Email -Session $session
        Start-Sleep -Milliseconds (Get-Random -Minimum 200 -Maximum 500)

        $r = Invoke-YsyCheckin -BaseUri $server -Session $session
        $results += [PSCustomObject]@{
            Email   = $a.Email
            Type    = $a.Type
            Status  = $r.Status
            Message = $r.Message
        }
        if ($r.Status -eq "success") {
            Write-Host "[OK] '$($a.Email)': $($r.Message)" -ForegroundColor Green
        } elseif ($r.Status -eq "already") {
            Write-Host "[INFO] '$($a.Email)': $($r.Message)" -ForegroundColor Cyan
        } else {
            Write-Host "[ERROR] '$($a.Email)': $($r.Message)" -ForegroundColor Red
        }
    }
    catch {
        $results += [PSCustomObject]@{
            Email   = $a.Email
            Type    = $a.Type
            Status  = "error"
            Message = $_.Exception.Message
        }
        Write-Host "[ERROR] '$($a.Email)': $($_.Exception.Message)" -ForegroundColor Red
    }

    Start-Sleep -Milliseconds (Get-Random -Minimum 400 -Maximum 900)
}

# 6. Switch back to the primary account so the session stays consistent.
if ($creds.Account) {
    try {
        Invoke-YsyRedirect -BaseUri $server -Email $creds.Account -Session $session
        Write-Host "[INFO] Switched back to primary account '$($creds.Account)'."
    }
    catch {
        Write-Host "[WARN] Failed to switch back to primary account: $($_.Exception.Message)" -ForegroundColor Yellow
    }
}

# 7. Summary.
Write-Host ""
Write-Host "========================================"
Write-Host "[SUMMARY] Yisuyun check-in results:"
foreach ($r in $results) {
    $statusText = switch ($r.Status) {
        "success" { "OK    " }
        "already" { "DONE  " }
        "skipped" { "SKIP  " }
        default   { "FAIL  " }
    }
    Write-Host ("  {0} {1,-32} [{2}] {3}" -f $statusText, $r.Email, $r.Type, $r.Message)
}
Write-Host "========================================"
Write-Host "[DONE] Script finished."

if (($results | Where-Object { $_.Status -eq "error" }).Count -gt 0) {
    exit 1
}