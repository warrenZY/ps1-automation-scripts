<#
.SYNOPSIS
    Yisuyun airport auto check-in: Multi-account discovery, session switching,
    traffic claiming, and quota synchronization.
    Persists credentials and server config at the top level of a shared JSON
    store; records primary and sub-account statuses, roles, and traffic details.

.NOTES
    Author: WarrenZY
    Requires PowerShell 5.1 or later

    State is stored in yisuyun-tokens.json:
      server   = active base URL (optional, probed if missing/unreachable)
      account  = login email
      password = login password
      accounts = per-account check-in status, roles, and remaining quotas

    Credential rejected -> clear account and password, prompt again next run.
    Account '普通'      -> skip check-in to preserve quotas, recorded as SKIP.
#>
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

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

$storeDir  = if ($PSScriptRoot) { $PSScriptRoot } else { (Get-Location).Path }
$storeFile = Join-Path -Path $storeDir -ChildPath "yisuyun-tokens.json"

function Get-UriPath {
    param([string]$Url)
    try { return ([System.Uri]$Url).AbsolutePath } catch { return $Url }
}

# 统一响应日志：JSON 单独一行原样打印，HTML 只打状态行不显示内容
# API Code 自动从 JSON 的 ret 字段提取（无 JSON 或无 ret 时不显示）
function Show-ApiResponse {
    param(
        [Parameter(Mandatory = $true)][string]$Url,
        [Parameter(Mandatory = $true)][int]$StatusCode,
        [string]$Content = "",
        [string]$ExtraInfo = ""
    )
    $path = Get-UriPath -Url $Url

    $apiCode = $null
    if (-not [string]::IsNullOrWhiteSpace($Content)) {
        $trimmed = $Content.TrimStart()
        if ($trimmed.StartsWith("{")) {
            try {
                $obj = $Content | ConvertFrom-Json
                if ($null -ne $obj.ret) { $apiCode = $obj.ret }
            } catch { }
        }
    }

    $parts = @("HTTP $StatusCode")
    if ($null -ne $apiCode) { $parts += "API Code: $apiCode" }
    if ($ExtraInfo)         { $parts += $ExtraInfo }
    $suffix = $parts -join " | "

    Write-Host "[RESPONSE] $path -> $suffix"

    if ([string]::IsNullOrWhiteSpace($Content)) { return }
    $trimmed = $Content.TrimStart()
    if ($trimmed.StartsWith("{") -or $trimmed.StartsWith("[")) {
        Write-Host $Content.TrimEnd()
    }
    # HTML / 其他非 JSON 内容一律不打印
}

function Get-ErrorResponseBody {
    param($Exception)
    try {
        if ($Exception.Response) {
            $stream = $Exception.Response.GetResponseStream()
            if ($stream) {
                $reader = New-Object System.IO.StreamReader($stream)
                return $reader.ReadToEnd()
            }
        }
    } catch { }
    return ""
}

function Read-TokenStore {
    param([Parameter(Mandatory = $true)][string]$Path)

    if (-not (Test-Path -LiteralPath $Path)) { return [ordered]@{} }

    try {
        $raw = Get-Content -LiteralPath $Path -Raw -Encoding UTF8
        if ([string]::IsNullOrWhiteSpace($raw)) { return [ordered]@{} }

        $obj = $raw | ConvertFrom-Json
        $store = [ordered]@{}
        foreach ($p in $obj.PSObject.Properties) { $store[$p.Name] = $p.Value }
        return $store
    }
    catch {
        Write-Host "[WARN] Failed to read token store '$Path': $_"
        return [ordered]@{}
    }
}

function Save-TokenStore {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][System.Collections.Specialized.IOrderedDictionary]$Store
    )

    $orderedOutput = [ordered]@{}
    if ($Store.Contains("server") -and -not [string]::IsNullOrWhiteSpace($Store["server"])) {
        $orderedOutput["server"] = $Store["server"]
    }
    if ($Store.Contains("account"))  { $orderedOutput["account"]  = $Store["account"] }
    if ($Store.Contains("password")) { $orderedOutput["password"] = $Store["password"] }
    if ($Store.Contains("accounts")) { $orderedOutput["accounts"] = $Store["accounts"] }

    foreach ($k in $Store.Keys) {
        if (-not $orderedOutput.Contains($k)) {
            $orderedOutput[$k] = $Store[$k]
        }
    }

    $jsonContent = $orderedOutput | ConvertTo-Json -Depth 6

    $maxRetries = 3
    for ($i = 1; $i -le $maxRetries; $i++) {
        try {
            [System.IO.File]::WriteAllText($Path, $jsonContent, [System.Text.Encoding]::UTF8)
            return $true
        }
        catch {
            if ($i -lt $maxRetries) {
                Start-Sleep -Milliseconds 200
            } else {
                Write-Host "[WARN] Failed to write token store '$Path': $($_.Exception.Message)" -ForegroundColor Yellow
                return $false
            }
        }
    }
    return $false
}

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

function Get-AccountCredentials {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][System.Collections.Specialized.IOrderedDictionary]$Store
    )

    $account  = [string]$Store["account"]
    $password = [string]$Store["password"]

    $missing = @()
    if ([string]::IsNullOrWhiteSpace($account))  { $missing += "account"  }
    if ([string]::IsNullOrWhiteSpace($password)) { $missing += "password" }

    if ($missing.Count -eq 0) {
        return @{ Account = $account; Password = $password }
    }

    Write-Host "`n[SETUP] '$Path' is missing: $($missing -join ', ')" -ForegroundColor Yellow
    if (-not ([Environment]::UserInteractive -and $Host.Name -ne "ServerRemoteHost")) {
        throw "Missing credentials in '$Path', keys: $($missing -join ', '). Add them and re-run."
    }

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

function Test-ServerReachable {
    param([Parameter(Mandatory = $true)][string]$Url)

    try {
        $null = Invoke-WebRequest -Uri $Url -Method Get -TimeoutSec 5 `
            -UseBasicParsing -ErrorAction Stop
        return $true
    }
    catch {
        if ($_.Exception.Response) { return $true }
    }
    return $false
}

function Get-ServerUrl {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][System.Collections.Specialized.IOrderedDictionary]$Store
    )

    $custom = [string]$Store["server"]
    if (-not [string]::IsNullOrWhiteSpace($custom)) {
        if (-not ($custom -match '^https?://')) { $custom = "https://$custom" }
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

    if (-not ([Environment]::UserInteractive -and $Host.Name -ne "ServerRemoteHost")) {
        throw "No reachable server and interactive input is not available."
    }

    while ($true) {
        $inputUrl = Read-Host "  Enter a reachable server URL (e.g. https://www.yisuyun.xyz)"
        if ([string]::IsNullOrWhiteSpace($inputUrl)) { throw "Aborted: no server URL provided." }
        $inputUrl = $inputUrl.Trim().TrimEnd('/')
        if ($inputUrl -notmatch '^https?://') { $inputUrl = "https://$inputUrl" }

        if (Test-ServerReachable -Url $inputUrl) {
            $Store["server"] = $inputUrl
            Save-TokenStore -Path $Path -Store $Store
            Write-Host "[SETUP] Saved server '$inputUrl' to '$Path'." -ForegroundColor Green
            return $inputUrl
        }
        Write-Host "[WARN] '$inputUrl' is unreachable, try again." -ForegroundColor Yellow
    }
}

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

    $headers = $baseHeaders.Clone()
    $headers["x-requested-with"] = "XMLHttpRequest"
    $headers["accept"]           = "application/json, text/javascript, */*; q=0.01"
    $headers["origin"]           = $BaseUri
    $headers["referer"]          = "$BaseUri/auth/login"

    Write-Host "[REQUEST] POST $uri"
    try {
        $resp = Invoke-WebRequest -Uri $uri -Method Post -WebSession $Session `
            -Headers $headers -Body $body `
            -ContentType "application/x-www-form-urlencoded; charset=UTF-8" `
            -UseBasicParsing -ErrorAction Stop
    }
    catch {
        if ($_.Exception.Response) {
            $errBody = Get-ErrorResponseBody -Exception $_.Exception
            Show-ApiResponse -Url $uri -StatusCode ([int]$_.Exception.Response.StatusCode) -Content $errBody
            throw "Login request failed: HTTP $([int]$_.Exception.Response.StatusCode), body=$errBody"
        }
        Write-Host "[WARN] $(Get-UriPath -Url $uri) -> $($_.Exception.Message)" -ForegroundColor Yellow
        throw "Login request failed: $($_.Exception.Message)"
    }

    Show-ApiResponse -Url $uri -StatusCode ([int]$resp.StatusCode) -Content $resp.Content

    $json = $resp.Content | ConvertFrom-Json
    if ($json.ret -eq 0) {
        $serverMsg = if ($json.msg) { [string]$json.msg } else { "Authentication failed." }
        throw "Login failed: $serverMsg"
    }

    Write-Host "[OK] Logged in as '$Account'." -ForegroundColor Green
}

function Get-YsyAccounts {
    param(
        [Parameter(Mandatory = $true)][string]$BaseUri,
        [Parameter(Mandatory = $true)][Microsoft.PowerShell.Commands.WebRequestSession]$Session
    )

    $uri = "$BaseUri/user/accounts"
    Write-Host "[REQUEST] GET $uri"

    try {
        $resp = Invoke-WebRequest -Uri $uri -Method Get -WebSession $Session `
            -Headers $baseHeaders -UseBasicParsing -ErrorAction Stop
    }
    catch {
        if ($_.Exception.Response) {
            $errBody = Get-ErrorResponseBody -Exception $_.Exception
            Show-ApiResponse -Url $uri -StatusCode ([int]$_.Exception.Response.StatusCode) -Content $errBody
        }
        throw
    }

    Show-ApiResponse -Url $uri -StatusCode ([int]$resp.StatusCode) -Content $resp.Content

    $accounts = @()
    $blockPattern = '(?s)<div[^>]*onclick="relogin\(''([^'']+)''\)"[^>]*>(.*?)</div>'
    foreach ($m in [regex]::Matches($resp.Content, $blockPattern)) {
        $email   = $m.Groups[1].Value
        $content = $m.Groups[2].Value
        $tag     = [regex]::Match($content, '<span[^>]*class="card-tag[^"]*"[^>]*>([^<]+)</span>')
        $type    = if ($tag.Success) { $tag.Groups[1].Value.Trim() } else { "未知" }

        $accounts += [PSCustomObject]@{ Email = $email; Type = $type }
    }
    return $accounts
}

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

    Write-Host "[REQUEST] POST $uri"
    try {
        $resp = Invoke-WebRequest -Uri $uri -Method Post -WebSession $Session `
            -Headers $headers -Body $body `
            -ContentType "application/x-www-form-urlencoded; charset=UTF-8" `
            -UseBasicParsing -MaximumRedirection 10 -ErrorAction Stop
    }
    catch {
        if ($_.Exception.Response) {
            $errBody = Get-ErrorResponseBody -Exception $_.Exception
            Show-ApiResponse -Url $uri -StatusCode ([int]$_.Exception.Response.StatusCode) -Content $errBody
        }
        throw
    }

    Show-ApiResponse -Url $uri -StatusCode ([int]$resp.StatusCode) -Content $resp.Content

    return $resp.Content
}

function Get-UserDashboardTraffic {
    param([string]$Html)

    if ([string]::IsNullOrWhiteSpace($Html)) { return "" }
    $m = [regex]::Match($Html, 'id="remain"[^>]*>([^<]+)</code>')
    if ($m.Success) {
        return $m.Groups[1].Value.Trim()
    }
    return ""
}

function Get-StoreAccountEntry {
    param($Accounts, [string]$Email)
    if (-not $Accounts) { return $null }
    if ($Accounts -is [System.Collections.IDictionary]) {
        if ($Accounts.Contains($Email)) { return $Accounts[$Email] }
        return $null
    }
    $prop = $Accounts.PSObject.Properties[$Email]
    if ($prop) { return $prop.Value }
    return $null
}

function Get-EntryField {
    param($Entry, [string]$Name)
    if (-not $Entry) { return "" }
    if ($Entry -is [System.Collections.IDictionary]) {
        if ($Entry.Contains($Name)) { return [string]$Entry[$Name] }
        return ""
    }
    $p = $Entry.PSObject.Properties[$Name]
    if ($p) { return [string]$p.Value }
    return ""
}

function Invoke-YsyCheckin {
    param(
        [Parameter(Mandatory = $true)][string]$BaseUri,
        [Parameter(Mandatory = $true)][Microsoft.PowerShell.Commands.WebRequestSession]$Session,
        [string]$FallbackTraffic = ""
    )

    $uri = "$BaseUri/user/checkin"

    $headers = $baseHeaders.Clone()
    $headers["x-requested-with"] = "XMLHttpRequest"
    $headers["accept"]           = "application/json, text/javascript, */*; q=0.01"
    $headers["origin"]           = $BaseUri
    $headers["referer"]          = "$BaseUri/user"

    Write-Host "[REQUEST] POST $uri"
    try {
        $resp = Invoke-WebRequest -Uri $uri -Method Post -WebSession $Session `
            -Headers $headers -Body "" `
            -ContentType "application/x-www-form-urlencoded; charset=UTF-8" `
            -UseBasicParsing -ErrorAction Stop
    }
    catch {
        $errMsg = $_.Exception.Message
        if ($_.Exception.Response) {
            $errBody = Get-ErrorResponseBody -Exception $_.Exception
            Show-ApiResponse -Url $uri -StatusCode ([int]$_.Exception.Response.StatusCode) -Content $errBody
            $errMsg = "HTTP $([int]$_.Exception.Response.StatusCode): $errBody"
        } else {
            Write-Host "[WARN] $(Get-UriPath -Url $uri) -> $errMsg" -ForegroundColor Yellow
        }
        return [PSCustomObject]@{
            Status    = "error"
            Message   = $errMsg
            Gained    = ""
            Remaining = $FallbackTraffic
        }
    }

    Show-ApiResponse -Url $uri -StatusCode ([int]$resp.StatusCode) -Content $resp.Content

    $json = $resp.Content | ConvertFrom-Json
    $msg  = if ($json.msg) { [string]$json.msg } else { "" }

    $remaining = if ($json.trafficInfo -and $json.trafficInfo.unUsedTraffic) {
        [string]$json.trafficInfo.unUsedTraffic
    } else {
        $FallbackTraffic
    }

    $gained = ""
    if ($msg -match '(?i)获得[了]?\s*([0-9.]+\s*(?:KB|MB|GB|TB))') {
        $gained = $matches[1]
    }

    $todayGained = ""
    if ($json.trafficInfo) {
        foreach ($k in @("todayGained", "todayUsedTraffic", "gainedTraffic", "todayTraffic")) {
            $v = $json.trafficInfo.$k
            if ($v) { $todayGained = [string]$v; break }
        }
    }

    if ($json.ret -eq 1) {
        if ([string]::IsNullOrWhiteSpace($gained)) { $gained = $todayGained }
        return [PSCustomObject]@{
            Status    = "success"
            Message   = $msg
            Gained    = $gained
            Remaining = $remaining
        }
    }

    if ($msg -match "签到.*过") {
        return [PSCustomObject]@{
            Status    = "already"
            Message   = "Already signed in today."
            Gained    = $todayGained
            Remaining = $remaining
        }
    }

    return [PSCustomObject]@{
        Status    = "error"
        Message   = $msg
        Gained    = ""
        Remaining = $remaining
    }
}

# 1. Credentials
$store = Read-TokenStore -Path $storeFile
try {
    $creds = Get-AccountCredentials -Path $storeFile -Store $store
}
catch {
    Write-Host "[FATAL] $($_.Exception.Message)" -ForegroundColor Red
    exit 1
}

# 2. Server
try {
    $server = Get-ServerUrl -Path $storeFile -Store $store
}
catch {
    Write-Host "[FATAL] $($_.Exception.Message)" -ForegroundColor Red
    exit 1
}

# 3. Login
$session = New-Object Microsoft.PowerShell.Commands.WebRequestSession
try {
    Invoke-YsyLogin -BaseUri $server -Account $creds.Account -Password $creds.Password -Session $session
}
catch {
    $errMsg = $_.Exception.Message
    Write-Host "[FATAL] $errMsg" -ForegroundColor Red

    if ($errMsg -match '邮箱或?者?密码错误') {
        $store.Remove('account')
        $store.Remove('password')
        Save-TokenStore -Path $storeFile -Store $store
        Write-Host "[INFO] Credentials rejected. Cleared from '$storeFile'." -ForegroundColor Yellow
    }
    exit 1
}

# 4. Account Discovery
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

Write-Host "`n[INFO] Discovered $($accounts.Count) account(s):"
foreach ($a in $accounts) {
    $roleTag = if ($a.Email -eq $creds.Account) { "主账户" } else { "子账户" }
    Write-Host ("  - {0,-28} [{1}] [{2}]" -f $a.Email, $roleTag, $a.Type)
}
Write-Host ""

$accountsRecord = [ordered]@{}
$prevAccounts   = $store["accounts"]
$today          = (Get-Date).ToString("yyyy-MM-dd")

# 5. Check-in Processing
$results = @()
foreach ($a in $accounts) {
    $isPrimary = ($a.Email -eq $creds.Account)
    $roleName  = if ($isPrimary) { "primary" } else { "sub" }

    $prevGained = ""
    $prevEntry  = Get-StoreAccountEntry -Accounts $prevAccounts -Email $a.Email
    if ($prevEntry) {
        $prevDate = Get-EntryField -Entry $prevEntry -Name "last_check_in"
        if ($prevDate -like "$today*") {
            $prevGained = Get-EntryField -Entry $prevEntry -Name "gained_traffic"
        }
    }

    if ($a.Type -eq "普通") {
        Write-Host "[INFO] Skip '$($a.Email)' (role=$roleName, type=普通)"
        $results += [PSCustomObject]@{
            Email     = $a.Email
            Type      = $a.Type
            Role      = $roleName
            Status    = "skipped"
            Message   = "普通套餐不执行签到"
            Gained    = ""
            Remaining = ""
        }
        $accountsRecord[$a.Email] = [ordered]@{
            "role"              = $roleName
            "type"              = $a.Type
            "status"            = "skipped"
            "message"           = "普通套餐不执行签到"
            "gained_traffic"    = ""
            "remaining_traffic" = ""
            "last_check_in"     = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss")
        }
        continue
    }

    try {
        Write-Host "[INFO] Switching to '$($a.Email)' (role=$roleName, type=$($a.Type))..."
        $userHtml = Invoke-YsyRedirect -BaseUri $server -Email $a.Email -Session $session
        Start-Sleep -Milliseconds (Get-Random -Minimum 200 -Maximum 500)

        $dashboardRemain = Get-UserDashboardTraffic -Html $userHtml
        $r = Invoke-YsyCheckin -BaseUri $server -Session $session -FallbackTraffic $dashboardRemain

        $finalGained = if ([string]::IsNullOrWhiteSpace($r.Gained)) { $prevGained } else { $r.Gained }

        $results += [PSCustomObject]@{
            Email     = $a.Email
            Type      = $a.Type
            Role      = $roleName
            Status    = $r.Status
            Message   = $r.Message
            Gained    = $finalGained
            Remaining = $r.Remaining
        }

        $accountsRecord[$a.Email] = [ordered]@{
            "role"              = $roleName
            "type"              = $a.Type
            "status"            = $r.Status
            "message"           = $r.Message
            "gained_traffic"    = $finalGained
            "remaining_traffic" = $r.Remaining
            "last_check_in"     = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss")
        }

        if ($r.Status -eq "success") {
            $extra = if ($r.Remaining) { " (Gained: $finalGained, Remaining: $($r.Remaining))" } else { "" }
            Write-Host "[OK] '$($a.Email)': $($r.Message)$extra" -ForegroundColor Green
        } elseif ($r.Status -eq "already") {
            $extra = if ($finalGained -and $r.Remaining) {
                " (TodayGained: $finalGained, Remaining: $($r.Remaining))"
            } elseif ($r.Remaining) {
                " (Remaining: $($r.Remaining))"
            } else { "" }
            Write-Host "[INFO] '$($a.Email)': $($r.Message)$extra" -ForegroundColor Cyan
        } else {
            Write-Host "[ERROR] '$($a.Email)': $($r.Message)" -ForegroundColor Red
        }
    }
    catch {
        $results += [PSCustomObject]@{
            Email     = $a.Email
            Type      = $a.Type
            Role      = $roleName
            Status    = "error"
            Message   = $_.Exception.Message
            Gained    = $prevGained
            Remaining = ""
        }
        $accountsRecord[$a.Email] = [ordered]@{
            "role"              = $roleName
            "type"              = $a.Type
            "status"            = "error"
            "message"           = $_.Exception.Message
            "gained_traffic"    = $prevGained
            "remaining_traffic" = ""
            "last_check_in"     = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss")
        }
        Write-Host "[ERROR] '$($a.Email)': $($_.Exception.Message)" -ForegroundColor Red
    }

    Start-Sleep -Milliseconds (Get-Random -Minimum 400 -Maximum 900)
}

# 6. Save Store
$store["accounts"] = $accountsRecord
if (Save-TokenStore -Path $storeFile -Store $store) {
    Write-Host "[OK] Successfully updated account statuses to '$storeFile'." -ForegroundColor Green
} else {
    Write-Host "[WARN] Account statuses were not saved due to file lock on '$storeFile'." -ForegroundColor Yellow
}

# 7. Switch Back
if ($creds.Account) {
    try {
        $null = Invoke-YsyRedirect -BaseUri $server -Email $creds.Account -Session $session
        Write-Host "[INFO] Switched back to primary account '$($creds.Account)'."
    }
    catch {
        Write-Host "[WARN] Failed to switch back to primary account: $($_.Exception.Message)" -ForegroundColor Yellow
    }
}

# 8. Summary
$checkedCount = ($results | Where-Object { $_.Status -ne "skipped" }).Count
$skippedCount = ($results | Where-Object { $_.Status -eq "skipped" }).Count

Write-Host "`n========================================"
Write-Host "[SUMMARY] Yisuyun check-in results:"
Write-Host "  - Server      : $server"
Write-Host "  - Total found : $($accounts.Count) account(s)"
Write-Host "  - Processed   : $checkedCount checked, $skippedCount skipped"

Write-Host "`n[ACCOUNTS]"
foreach ($r in $results) {
    $roleTitle = if ($r.Role -eq "primary") { "主账户" } else { "子账户" }
    Write-Host "  [$roleTitle] $($r.Email)"
    Write-Host "    - Type    : $($r.Type)"

    $statusLabel = switch ($r.Status) {
        "success" { "OK (签到成功)" }
        "already" { "DONE (今日已签)" }
        "skipped" { "SKIP (已跳过)" }
        default   { "FAIL (失败)" }
    }
    Write-Host "    - Status  : $statusLabel"

    if ($r.Status -eq "success") {
        if ($r.Gained -and $r.Remaining) {
            Write-Host "    - Traffic : +$($r.Gained) (剩余 $($r.Remaining))"
        } elseif ($r.Remaining) {
            Write-Host "    - Traffic : 剩余 $($r.Remaining)"
        }
    } elseif ($r.Status -eq "already") {
        if ($r.Gained -and $r.Remaining) {
            Write-Host "    - Traffic : 今日获得 $($r.Gained) (剩余 $($r.Remaining))"
        } elseif ($r.Remaining) {
            Write-Host "    - Traffic : 剩余 $($r.Remaining)"
        }
    }

    if ($r.Status -eq "skipped") {
        Write-Host "    - Detail  : $($r.Message)"
    } elseif ($r.Status -eq "error") {
        Write-Host "    - Error   : $($r.Message)"
    }
    Write-Host ""
}

Write-Host "========================================"
Write-Host "[DONE] Script finished successfully."

if (($results | Where-Object { $_.Status -eq "error" }).Count -gt 0) {
    exit 1
}