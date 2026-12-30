#Requires -Version 5.1
<#
.SYNOPSIS
    Yisuyun multi-account auto check-in and traffic sync.
.NOTES
    Store layout (yisuyun-tokens.json):
      server        = custom server URL (optional)
      cached_server = auto-probed working server URL (cached)
      proxy         = optional HTTP proxy URL, e.g. "http://127.0.0.1:7891" ("" = system default)
      account       = login email
      password      = dpapi:...
      accounts      = per-account status, role, type, gained/remaining traffic
#>

$scriptDir = if ($PSScriptRoot) { $PSScriptRoot } else { (Get-Location).Path }
$commonCandidates = @(
    (Join-Path $scriptDir 'shared\Common.ps1'),
    (Join-Path $scriptDir 'Common.ps1'),
    (Join-Path (Split-Path $scriptDir -Parent) 'shared\Common.ps1')
)
$commonPath = $commonCandidates | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
if (-not $commonPath) {
    Write-Host '[FATAL] Missing Common.ps1 in shared\ or script directory.' -ForegroundColor Red
    exit 1
}
. $commonPath

# ---------------------------------------------------------------------
# Config
# ---------------------------------------------------------------------
$defaultServers = @(
    'https://www.1suyun.cc',
    'https://www.yisuyun.cv',
    'https://www.yisuyun.mom',
    'https://www.yisuyun.pro',
    'https://www.yisuyun.sbs'
)

$baseHeaders = @{
    'user-agent' = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/152.0.0.0 Safari/537.36'
}

$storeFile    = Join-Path -Path $scriptDir -ChildPath 'yisuyun-tokens.json'
$priorityKeys = @('server', 'cached_server', 'proxy', 'account', 'password', 'accounts')

# ---------------------------------------------------------------------
# Credentials, Proxy & Server Probing
# ---------------------------------------------------------------------
function ConvertTo-FormBody {
    param([Parameter(Mandatory = $true)][hashtable]$Data)
    $pairs = @()
    foreach ($k in $Data.Keys) {
        $ek = [System.Net.WebUtility]::UrlEncode([string]$k)
        $ev = [System.Net.WebUtility]::UrlEncode([string]$Data[$k])
        $pairs += "$ek=$ev"
    }
    return ($pairs -join '&')
}

function Get-ProxyParams {
    param([AllowNull()][string]$ProxyUrl)
    if ([string]::IsNullOrWhiteSpace($ProxyUrl)) { return @{} }
    return @{ Proxy = $ProxyUrl.Trim() }
}

function Get-AccountCredentials {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][hashtable]$Store
    )
    $account     = [string]$Store['account']
    $needsSave   = $false
    $needProtect = $false

    $unprot   = Unprotect-LocalSecret -StoredValue ([string]$Store['password']) -SecretLabel 'password'
    $password = if (-not $unprot.Corrupted) { $unprot.Value } else { '' }
    if ($unprot.WasPlaintext -and -not [string]::IsNullOrEmpty($password)) {
        $needProtect = $true
        $needsSave   = $true
    }

    if (-not $Store.ContainsKey('proxy') -or $null -eq $Store['proxy']) {
        $Store['proxy'] = ''
        $needsSave      = $true
    }

    $missing = @()
    if ([string]::IsNullOrWhiteSpace($account))  { $missing += 'account' }
    if ([string]::IsNullOrWhiteSpace($password)) { $missing += 'password' }

    if ($missing.Count -gt 0) {
        Write-Log "Creds: '$Path' missing $($missing -join ', ')" 'WARN'
        if (-not (Test-IsInteractiveSession)) {
            throw "Missing credentials ($($missing -join ', ')) in non-interactive session."
        }
        Write-Host ''
        Write-Host '  Enter credentials (password saved via Windows DPAPI). Press Enter to abort.'
        if ([string]::IsNullOrWhiteSpace($account))  { $account = (Read-Host '  account (email)').Trim() }
        if ([string]::IsNullOrWhiteSpace($password)) { $password = Read-SecretFromConsole -Prompt '  password' }
        if ([string]::IsNullOrWhiteSpace($account) -or [string]::IsNullOrWhiteSpace($password)) {
            throw 'Aborted: credentials not provided.'
        }
        $needProtect = $true
        $needsSave   = $true
    }

    if ([string]$Store['account'] -ne $account) {
        $Store['account'] = $account
        $needsSave        = $true
    }
    if ($needProtect) {
        $Store['password'] = Protect-LocalSecret -PlainText $password
    }

    if ($needsSave) {
        if (Save-JsonStore -Path $Path -Store $Store -PriorityKeys $priorityKeys) {
            Write-Log "Creds: updated $Path" 'OK'
        }
    }
    return @{
        Account  = $account
        Password = $password
        Proxy    = [string]$Store['proxy']
    }
}

function Test-ServerReachable {
    param(
        [Parameter(Mandatory = $true)][string]$Url,
        [AllowNull()][string]$ProxyUrl = ''
    )
    $proxyParams = Get-ProxyParams -ProxyUrl $ProxyUrl
    try {
        $null = Invoke-WebRequest -Uri $Url -Method Get -Headers $baseHeaders -TimeoutSec 12 -UseBasicParsing @proxyParams -ErrorAction Stop
        return $true
    } catch {
        if ($_.Exception.Response) { return $true }
        Write-Log "Server: unreachable $Url ($($_.Exception.Message))" 'WARN'
    }
    return $false
}

function Get-ServerUrl {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][hashtable]$Store,
        [AllowNull()][string]$ProxyUrl = ''
    )
    $tested = @{}

    $custom = [string]$Store['server']
    if (-not [string]::IsNullOrWhiteSpace($custom)) {
        if (-not ($custom -match '^https?://')) { $custom = "https://$custom" }
        $custom = $custom.TrimEnd('/')
        $tested[$custom] = $true
        if (Test-ServerReachable -Url $custom -ProxyUrl $ProxyUrl) {
            Write-Log "Server: using custom server $custom" 'INFO'
            return $custom
        }
        Write-Log "Server: custom server '$custom' unreachable, falling back..." 'WARN'
    }

    $cachedServer = [string]$Store['cached_server']
    if (-not [string]::IsNullOrWhiteSpace($cachedServer)) {
        $cachedServer = $cachedServer.TrimEnd('/')
        if (-not $tested.ContainsKey($cachedServer)) {
            $tested[$cachedServer] = $true
            if (Test-ServerReachable -Url $cachedServer -ProxyUrl $ProxyUrl) {
                Write-Log "Server: using cached server $cachedServer" 'OK'
                return $cachedServer
            }
            Write-Log "Server: cached server '$cachedServer' unreachable, probing defaults..." 'WARN'
        }
    }

    foreach ($s in $defaultServers) {
        if ($tested.ContainsKey($s)) { continue }
        $tested[$s] = $true
        Write-Log "Server: probing $s ..." 'INFO'
        if (Test-ServerReachable -Url $s -ProxyUrl $ProxyUrl) {
            Write-Log "Server: reachable $s" 'OK'
            $Store['cached_server'] = $s
            $null = Save-JsonStore -Path $Path -Store $Store -PriorityKeys $priorityKeys
            return $s
        }
    }

    if (-not (Test-IsInteractiveSession)) {
        throw 'No reachable server in non-interactive session.'
    }

    while ($true) {
        $inputUrl = Read-Host '  Enter reachable server URL (e.g. https://www.yisuyun.xyz)'
        if ([string]::IsNullOrWhiteSpace($inputUrl)) { throw 'Aborted: no server URL provided.' }
        $inputUrl = $inputUrl.Trim().TrimEnd('/')
        if ($inputUrl -notmatch '^https?://') { $inputUrl = "https://$inputUrl" }

        if (Test-ServerReachable -Url $inputUrl -ProxyUrl $ProxyUrl) {
            $Store['server'] = $inputUrl
            $null = Save-JsonStore -Path $Path -Store $Store -PriorityKeys $priorityKeys
            Write-Log "Server: saved custom server '$inputUrl'" 'OK'
            return $inputUrl
        }
        Write-Log "Server: '$inputUrl' unreachable, try again." 'WARN'
    }
}

# ---------------------------------------------------------------------
# API Operations
# ---------------------------------------------------------------------
function Invoke-YsyLogin {
    param(
        [Parameter(Mandatory = $true)][string]$BaseUri,
        [Parameter(Mandatory = $true)][string]$Account,
        [Parameter(Mandatory = $true)][string]$Password,
        [Parameter(Mandatory = $true)][Microsoft.PowerShell.Commands.WebRequestSession]$Session,
        [AllowNull()][string]$ProxyUrl = ''
    )
    $uri  = "$BaseUri/auth/login"
    $body = ConvertTo-FormBody -Data @{
        email       = $Account
        passwd      = $Password
        code        = ''
        remember_me = 'week'
    }

    $headers = $baseHeaders.Clone()
    $headers['x-requested-with'] = 'XMLHttpRequest'
    $headers['accept']           = 'application/json, text/javascript, */*; q=0.01'
    $headers['origin']           = $BaseUri
    $headers['referer']          = "$BaseUri/auth/login"
    $proxyParams = Get-ProxyParams -ProxyUrl $ProxyUrl

    Write-Log "POST $uri" 'REQUEST'
    try {
        $resp = Invoke-WebRequest -Uri $uri -Method Post -WebSession $Session -Headers $headers -Body $body `
            -ContentType 'application/x-www-form-urlencoded; charset=UTF-8' -UseBasicParsing -TimeoutSec 30 @proxyParams -ErrorAction Stop
    } catch {
        $errInfo = Read-HttpErrorResponse -Exception $_.Exception
        if ($errInfo.StatusCode -gt 0) {
            Show-ApiResponse -UrlOrPath $uri -StatusCode $errInfo.StatusCode -Content $errInfo.Body -Level 'ERROR' -MaxBodyLength 600
            throw "Login request failed: HTTP $($errInfo.StatusCode), body=$($errInfo.Body)"
        }
        throw "Login request failed: $($_.Exception.Message)"
    }

    $text = Get-HttpResponseText -Response $resp
    $json = $text | ConvertFrom-Json
    $lvl  = if ($json.ret -eq 0) { 'ERROR' } else { 'OK' }
    Show-ApiResponse -UrlOrPath $uri -StatusCode ([int]$resp.StatusCode) -ApiCode $json.ret -Content $text -Level $lvl -MaxBodyLength 600

    if ($json.ret -eq 0) {
        $serverMsg = if ($json.msg) { [string]$json.msg } else { 'Authentication failed.' }
        throw "Login failed: $serverMsg"
    }

    Write-Log "Auth: logged in as $Account" 'OK'
}

function Get-YsyAccounts {
    param(
        [Parameter(Mandatory = $true)][string]$BaseUri,
        [Parameter(Mandatory = $true)][Microsoft.PowerShell.Commands.WebRequestSession]$Session,
        [AllowNull()][string]$ProxyUrl = ''
    )
    $uri         = "$BaseUri/user/accounts"
    $proxyParams = Get-ProxyParams -ProxyUrl $ProxyUrl
    Write-Log "GET $uri" 'REQUEST'

    try {
        $resp = Invoke-WebRequest -Uri $uri -Method Get -WebSession $Session -Headers $baseHeaders -UseBasicParsing -TimeoutSec 30 @proxyParams -ErrorAction Stop
    } catch {
        $errInfo = Read-HttpErrorResponse -Exception $_.Exception
        if ($errInfo.StatusCode -gt 0) {
            Show-ApiResponse -UrlOrPath $uri -StatusCode $errInfo.StatusCode -Content $errInfo.Body -Level 'ERROR'
        }
        throw
    }

    $text = Get-HttpResponseText -Response $resp
    Show-ApiResponse -UrlOrPath $uri -StatusCode ([int]$resp.StatusCode) -Content $text -Level 'OK'

    $accounts = @()
    $blockPattern = '(?s)<div[^>]*onclick="relogin\(''([^'']+)''\)"[^>]*>(.*?)</div>'
    foreach ($m in [regex]::Matches($text, $blockPattern)) {
        $email   = $m.Groups[1].Value
        $content = $m.Groups[2].Value
        $tag     = [regex]::Match($content, '<span[^>]*class="card-tag[^"]*"[^>]*>([^<]+)</span>')
        $type    = if ($tag.Success) { $tag.Groups[1].Value.Trim() } else { '未知' }
        $accounts += [PSCustomObject]@{ Email = $email; Type = $type }
    }
    return $accounts
}

function Invoke-YsyRedirect {
    param(
        [Parameter(Mandatory = $true)][string]$BaseUri,
        [Parameter(Mandatory = $true)][string]$Email,
        [Parameter(Mandatory = $true)][Microsoft.PowerShell.Commands.WebRequestSession]$Session,
        [AllowNull()][string]$ProxyUrl = ''
    )
    $uri  = "$BaseUri/user/redirect"
    $body = ConvertTo-FormBody -Data @{ email = $Email }

    $headers = $baseHeaders.Clone()
    $headers['origin']  = $BaseUri
    $headers['referer'] = "$BaseUri/user/accounts"
    $proxyParams = Get-ProxyParams -ProxyUrl $ProxyUrl

    Write-Log "POST $uri (email=$Email)" 'REQUEST'
    try {
        $resp = Invoke-WebRequest -Uri $uri -Method Post -WebSession $Session -Headers $headers -Body $body `
            -ContentType 'application/x-www-form-urlencoded; charset=UTF-8' -UseBasicParsing -MaximumRedirection 10 -TimeoutSec 30 @proxyParams -ErrorAction Stop
    } catch {
        $errInfo = Read-HttpErrorResponse -Exception $_.Exception
        if ($errInfo.StatusCode -gt 0) {
            Show-ApiResponse -UrlOrPath $uri -StatusCode $errInfo.StatusCode -Content $errInfo.Body -Level 'ERROR'
        }
        throw
    }

    $text = Get-HttpResponseText -Response $resp
    Show-ApiResponse -UrlOrPath $uri -StatusCode ([int]$resp.StatusCode) -Content $text -Level 'OK'
    return $text
}

function Get-UserDashboardTraffic {
    param([string]$Html)
    if ([string]::IsNullOrWhiteSpace($Html)) { return '' }
    $m = [regex]::Match($Html, 'id="remain"[^>]*>([^<]+)</code>')
    if ($m.Success) { return $m.Groups[1].Value.Trim() }
    return ''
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
    if (-not $Entry) { return '' }
    if ($Entry -is [System.Collections.IDictionary]) {
        if ($Entry.Contains($Name)) { return [string]$Entry[$Name] }
        return ''
    }
    $p = $Entry.PSObject.Properties[$Name]
    if ($p) { return [string]$p.Value }
    return ''
}

function Invoke-YsyCheckin {
    param(
        [Parameter(Mandatory = $true)][string]$BaseUri,
        [Parameter(Mandatory = $true)][Microsoft.PowerShell.Commands.WebRequestSession]$Session,
        [string]$FallbackTraffic = '',
        [AllowNull()][string]$ProxyUrl = ''
    )
    $uri = "$BaseUri/user/checkin"
    $headers = $baseHeaders.Clone()
    $headers['x-requested-with'] = 'XMLHttpRequest'
    $headers['accept']           = 'application/json, text/javascript, */*; q=0.01'
    $headers['origin']           = $BaseUri
    $headers['referer']          = "$BaseUri/user"
    $proxyParams = Get-ProxyParams -ProxyUrl $ProxyUrl

    Write-Log "POST $uri" 'REQUEST'
    try {
        $resp = Invoke-WebRequest -Uri $uri -Method Post -WebSession $Session -Headers $headers -Body '' `
            -ContentType 'application/x-www-form-urlencoded; charset=UTF-8' -UseBasicParsing -TimeoutSec 30 @proxyParams -ErrorAction Stop
    } catch {
        $errInfo = Read-HttpErrorResponse -Exception $_.Exception
        $errMsg  = $_.Exception.Message
        if ($errInfo.StatusCode -gt 0) {
            Show-ApiResponse -UrlOrPath $uri -StatusCode $errInfo.StatusCode -Content $errInfo.Body -Level 'ERROR' -MaxBodyLength 600
            $errMsg = "HTTP $($errInfo.StatusCode): $($errInfo.Body)"
        } else {
            Write-Log "$(Get-UriPath -Url $uri) -> $errMsg" 'WARN'
        }
        return [PSCustomObject]@{ Status = 'error'; Message = $errMsg; Gained = ''; Remaining = $FallbackTraffic }
    }

    $text = Get-HttpResponseText -Response $resp
    $json = $text | ConvertFrom-Json
    $ret  = if ($null -ne $json.ret) { [int]$json.ret } else { $null }
    $msg  = if ($json.msg) { [string]$json.msg } else { '' }

    $lvl = if ($ret -eq 1) { 'OK' } elseif ($msg -match '签到.*过') { 'SKIP' } else { 'ERROR' }
    Show-ApiResponse -UrlOrPath $uri -StatusCode ([int]$resp.StatusCode) -ApiCode $ret -Content $text -Level $lvl -MaxBodyLength 600

    $remaining = if ($json.trafficInfo -and $json.trafficInfo.unUsedTraffic) {
        [string]$json.trafficInfo.unUsedTraffic
    } else {
        $FallbackTraffic
    }

    $gained = ''
    if ($msg -match '(?i)获得[了]?\s*([0-9.]+\s*(?:KB|MB|GB|TB))') { $gained = $matches[1] }

    $todayGained = ''
    if ($json.trafficInfo) {
        foreach ($k in @('todayGained', 'todayUsedTraffic', 'gainedTraffic', 'todayTraffic')) {
            $v = $json.trafficInfo.$k
            if ($v) { $todayGained = [string]$v; break }
        }
    }

    if ($ret -eq 1) {
        if ([string]::IsNullOrWhiteSpace($gained)) { $gained = $todayGained }
        return [PSCustomObject]@{ Status = 'success'; Message = $msg; Gained = $gained; Remaining = $remaining }
    }
    if ($msg -match '签到.*过') {
        return [PSCustomObject]@{ Status = 'already'; Message = 'Already signed in today'; Gained = $todayGained; Remaining = $remaining }
    }
    return [PSCustomObject]@{ Status = 'error'; Message = $msg; Gained = ''; Remaining = $remaining }
}

# ---------------------------------------------------------------------
# Main Flow
# ---------------------------------------------------------------------
$startTime = [DateTime]::UtcNow
Write-ScriptBanner -Title 'Yisuyun Auto Check-in'

try {
    $store    = Read-JsonStore -Path $storeFile
    $creds    = Get-AccountCredentials -Path $storeFile -Store $store
    $proxyUrl = $creds.Proxy
    if (-not [string]::IsNullOrWhiteSpace($proxyUrl)) {
        Write-Log "Proxy: using $proxyUrl" 'INFO'
    }
    $server = Get-ServerUrl -Path $storeFile -Store $store -ProxyUrl $proxyUrl

    Write-Host ''
    $session = New-Object Microsoft.PowerShell.Commands.WebRequestSession
    try {
        Invoke-YsyLogin -BaseUri $server -Account $creds.Account -Password $creds.Password -Session $session -ProxyUrl $proxyUrl
    } catch {
        if ($_.Exception.Message -match '邮箱或?者?密码错误') {
            $store.Remove('account')
            $store.Remove('password')
            $null = Save-JsonStore -Path $storeFile -Store $store -PriorityKeys $priorityKeys
            Write-Log "Creds: auth rejected, cleared credentials from $storeFile" 'WARN'
        }
        throw
    }

    Write-Host ''
    $accounts = @(Get-YsyAccounts -BaseUri $server -Session $session -ProxyUrl $proxyUrl)
    if ($accounts.Count -eq 0) { throw 'No accounts found on /user/accounts.' }

    Write-Log "Accounts: found $($accounts.Count) account(s):" 'INFO'
    foreach ($a in $accounts) {
        $roleTag = if ($a.Email -eq $creds.Account) { '主账户' } else { '子账户' }
        Write-Host ("  - {0,-28} [{1}] [{2}]" -f $a.Email, $roleTag, $a.Type)
    }

    $accountsRecord = [ordered]@{}
    $prevAccounts   = $store['accounts']
    $today          = Get-BeijingDateString
    $results        = @()

    foreach ($a in $accounts) {
        Write-Host ''
        $isPrimary = ($a.Email -eq $creds.Account)
        $roleName  = if ($isPrimary) { 'primary' } else { 'sub' }

        $prevGained = ''
        $prevEntry  = Get-StoreAccountEntry -Accounts $prevAccounts -Email $a.Email
        if ($prevEntry) {
            $prevDate = Get-EntryField -Entry $prevEntry -Name 'last_check_in'
            if ($prevDate -like "$today*") {
                $prevGained = Get-EntryField -Entry $prevEntry -Name 'gained_traffic'
            }
        }

        if ($a.Type -eq '普通') {
            Write-Log "Skip '$($a.Email)' (role=$roleName, type=普通)" 'SKIP'
            $results += [PSCustomObject]@{
                Email = $a.Email; Type = $a.Type; Role = $roleName
                Status = 'skipped'; Message = '普通套餐不执行签到'; Gained = ''; Remaining = ''
            }
            $accountsRecord[$a.Email] = [ordered]@{
                'role'              = $roleName
                'type'              = $a.Type
                'status'            = 'skipped'
                'message'           = '普通套餐不执行签到'
                'gained_traffic'    = ''
                'remaining_traffic' = ''
                'last_check_in'     = (Get-BeijingNow).ToString('yyyy-MM-dd HH:mm:ss')
            }
            continue
        }

        try {
            Write-Log "Switch: $($a.Email) ($roleName, $($a.Type))" 'INFO'
            $userHtml = Invoke-YsyRedirect -BaseUri $server -Email $a.Email -Session $session -ProxyUrl $proxyUrl
            Start-Sleep -Milliseconds (Get-Random -Minimum 200 -Maximum 500)

            $dashboardRemain = Get-UserDashboardTraffic -Html $userHtml
            $r               = Invoke-YsyCheckin -BaseUri $server -Session $session -FallbackTraffic $dashboardRemain -ProxyUrl $proxyUrl

            $finalGained = if ([string]::IsNullOrWhiteSpace($r.Gained)) { $prevGained } else { $r.Gained }

            $results += [PSCustomObject]@{
                Email = $a.Email; Type = $a.Type; Role = $roleName
                Status = $r.Status; Message = $r.Message; Gained = $finalGained; Remaining = $r.Remaining
            }
            $accountsRecord[$a.Email] = [ordered]@{
                'role'              = $roleName
                'type'              = $a.Type
                'status'            = $r.Status
                'message'           = $r.Message
                'gained_traffic'    = $finalGained
                'remaining_traffic' = $r.Remaining
                'last_check_in'     = (Get-BeijingNow).ToString('yyyy-MM-dd HH:mm:ss')
            }

            if ($r.Status -eq 'success') {
                Write-Log "Checkin '$($a.Email)': +$finalGained (rem: $($r.Remaining))" 'OK'
            } elseif ($r.Status -eq 'already') {
                $tip = if ($finalGained) { "today +$finalGained, rem: $($r.Remaining)" } else { "rem: $($r.Remaining)" }
                Write-Log "Checkin '$($a.Email)': already signed ($tip)" 'SKIP'
            } else {
                Write-Log "Checkin '$($a.Email)': $($r.Message)" 'ERROR'
            }
        } catch {
            $results += [PSCustomObject]@{
                Email = $a.Email; Type = $a.Type; Role = $roleName
                Status = 'error'; Message = $_.Exception.Message; Gained = $prevGained; Remaining = ''
            }
            $accountsRecord[$a.Email] = [ordered]@{
                'role'              = $roleName
                'type'              = $a.Type
                'status'            = 'error'
                'message'           = $_.Exception.Message
                'gained_traffic'    = $prevGained
                'remaining_traffic' = ''
                'last_check_in'     = (Get-BeijingNow).ToString('yyyy-MM-dd HH:mm:ss')
            }
            Write-Log "Checkin '$($a.Email)': $($_.Exception.Message)" 'ERROR'
        }

        Start-Sleep -Milliseconds (Get-Random -Minimum 400 -Maximum 900)
    }

    Write-Host ''
    $store['accounts'] = $accountsRecord
    if (Save-JsonStore -Path $storeFile -Store $store -PriorityKeys $priorityKeys) {
        Write-Log "Store: saved to $storeFile" 'OK'
    }

    if ($creds.Account) {
        try {
            $null = Invoke-YsyRedirect -BaseUri $server -Email $creds.Account -Session $session -ProxyUrl $proxyUrl
            Write-Log "Switch: restored primary account $($creds.Account)" 'INFO'
        } catch {
            Write-Log "Switch: failed to restore primary account: $($_.Exception.Message)" 'WARN'
        }
    }

    $checkedCount = @($results | Where-Object { $_.Status -ne 'skipped' }).Count
    $skippedCount = @($results | Where-Object { $_.Status -eq 'skipped' }).Count
    $errorCount   = @($results | Where-Object { $_.Status -eq 'error' }).Count

    Write-SummaryHeader -Title '[SUMMARY] Yisuyun'
    Write-Host "  - Server   : $server"
    Write-Host "  - Accounts : $($accounts.Count) found ($checkedCount processed, $skippedCount skipped)"
    Write-Host ''
    Write-Host '[ACCOUNTS]'
    foreach ($r in $results) {
        $roleTitle = if ($r.Role -eq 'primary') { '主账户' } else { '子账户' }
        $statusLabel = switch ($r.Status) {
            'success' { 'OK' }
            'already' { 'DONE (already)' }
            'skipped' { 'SKIP' }
            default   { 'FAIL' }
        }
        Write-Host "  [$roleTitle] $($r.Email) ($($r.Type))"
        Write-Host "    - Status  : $statusLabel"
        if ($r.Status -eq 'success' -or $r.Status -eq 'already') {
            $gText = if ($r.Gained) { "+$($r.Gained)" } else { 'N/A' }
            $rText = if ($r.Remaining) { $r.Remaining } else { 'N/A' }
            Write-Host "    - Traffic : gained $gText | remaining $rText"
        } elseif ($r.Status -eq 'skipped') {
            Write-Host "    - Detail  : $($r.Message)"
        } else {
            Write-Host "    - Error   : $($r.Message)"
        }
    }
    Write-SummaryFooter -StartTime $startTime -HasError ($errorCount -gt 0)

    if ($errorCount -gt 0) { exit 1 }
    exit 0
} catch {
    Write-Log "Fatal: $($_.Exception.Message)" 'FATAL'
    exit 1
}
