#Requires -Version 5.1
<#
.SYNOPSIS
    GF2 BBS community automation: login, normal & special sign-in, repair sign-in, daily tasks, and exchange.
.NOTES
    Store layout (gf2-tokens.json):
      gf2-account            = login phone
      gf2-password           = dpapi:...
      enable_repair          = true/false (consume 150 points per action)
      enable_life_exchange   = true/false (auto-exchange cycle="life" items)
      enable_period_exchange = true/false (auto-exchange cycle="period" items)
      exchange_config        = { "<item_name>": <max_count_per_run> }
      bbs_community.token    = dpapi:...
      bbs_community.saved_at = ISO-8601 timestamp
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
$bbsBaseUri      = 'https://gf2-bbs-api.exiliumgf.com'
$bbsOrigin       = 'https://gf2-bbs.exiliumgf.com'
$bbsReferer      = 'https://gf2-bbs.exiliumgf.com/'
$aesKey          = "a86a86^oH`$04r6A1"
$repairScoreCost = 150

# Defaults initialized into gf2-tokens.json when missing
$defaultEnableRepair         = $true
$defaultEnableLifeExchange   = $true
$defaultEnablePeriodExchange = $true
$defaultExchangeConfig       = [ordered]@{
    '情报拼图'   = 2
    '萨狄斯金'   = 1
    '战场报告'   = 1
    '解析图纸'   = 1
    '基原信息核' = 1
}

$codeInfo = @{
    '403'    = 'Login state expired'
    '10002'  = 'No remaining draw attempts'
    '10003'  = 'Activity has ended'
    '10005'  = 'Address locked'
    '100000' = 'Task does not exist'
    '100001' = 'Task incomplete'
    '100002' = 'Task reward already claimed'
    '100003' = 'Failed to load match'
}

$script:AuthErrorCodes = @(401, 403)
$baseHeaders = @{
    'user-agent' = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/152.0.0.0 Safari/537.36'
}

$tokenStoreFile = Join-Path -Path $scriptDir -ChildPath 'gf2-tokens.json'
$bbsSlotName    = 'bbs_community'
$priorityKeys   = @('gf2-account', 'gf2-password', 'enable_repair', 'enable_life_exchange', 'enable_period_exchange', 'exchange_config', $bbsSlotName)

# Runtime state for summary
$script:commanderInfo        = $null
$script:todayScore           = $null
$script:signInSummary        = 'pending'
$script:specialSignInSummary = 'none'
$script:repairSummary        = 'pending'
$script:browseProgress       = 'N/A'
$script:likeProgress         = 'N/A'
$script:shareSummary         = 'N/A'
$script:exchangeListSnapshot = @()
$script:exchangeThisRun      = @()

# ---------------------------------------------------------------------
# Credentials, Config & Token Storage
# ---------------------------------------------------------------------
function ConvertTo-StrictBool {
    param(
        $Value,
        [bool]$Default = $false
    )
    if ($null -eq $Value) { return $Default }
    if ($Value -is [bool]) { return $Value }
    if ($Value -is [string]) {
        $norm = $Value.Trim().ToLowerInvariant()
        if ($norm -in @('true', '1', 'yes', 'on')) { return $true }
        if ($norm -in @('false', '0', 'no', 'off', '')) { return $false }
    }
    return [bool]$Value
}

function Get-BbsCredentials {
    param([Parameter(Mandatory = $true)][string]$Path)

    $store       = Read-JsonStore -Path $Path
    $account     = [string]$store['gf2-account']
    $needsSave   = $false
    $needProtect = $false

    $unprot   = Unprotect-LocalSecret -StoredValue ([string]$store['gf2-password']) -SecretLabel 'gf2-password'
    $password = if (-not $unprot.Corrupted) { $unprot.Value } else { '' }
    if ($unprot.WasPlaintext -and -not [string]::IsNullOrEmpty($password)) {
        $needProtect = $true
        $needsSave   = $true
    }

    $missing = @()
    if ([string]::IsNullOrWhiteSpace($account))  { $missing += 'gf2-account' }
    if ([string]::IsNullOrWhiteSpace($password)) { $missing += 'gf2-password' }

    if ($missing.Count -gt 0) {
        Write-Log "Creds: '$Path' missing $($missing -join ', ')" 'WARN'
        if (-not (Test-IsInteractiveSession)) {
            throw "Missing credentials ($($missing -join ', ')) in non-interactive session."
        }
        Write-Host ''
        Write-Host '  Enter credentials (password saved via Windows DPAPI). Press Enter to abort.'
        if ([string]::IsNullOrWhiteSpace($account))  { $account = (Read-Host '  gf2-account').Trim() }
        if ([string]::IsNullOrWhiteSpace($password)) { $password = Read-SecretFromConsole -Prompt '  gf2-password' }
        if ([string]::IsNullOrWhiteSpace($account) -or [string]::IsNullOrWhiteSpace($password)) {
            throw 'Aborted: credentials not provided.'
        }
        $needProtect = $true
        $needsSave   = $true
    }

    if ([string]$store['gf2-account'] -ne $account) {
        $store['gf2-account'] = $account
        $needsSave = $true
    }
    if ($needProtect) {
        $store['gf2-password'] = Protect-LocalSecret -PlainText $password
    }

    $slot = $store[$bbsSlotName]
    if ($slot -is [hashtable] -and $slot.ContainsKey('daily_cache')) {
        $slot.Remove('daily_cache')
        $store[$bbsSlotName] = $slot
        $needsSave = $true
    }

    if ($needsSave) {
        if (-not (Save-JsonStore -Path $Path -Store $store -PriorityKeys $priorityKeys)) {
            throw "Failed to save credentials to '$Path'."
        }
        Write-Log "Creds: updated $Path" 'OK'
    }

    return @{ Account = $account; Password = $password }
}

function Get-BbsConfig {
    param([Parameter(Mandatory = $true)][string]$Path)

    $store     = Read-JsonStore -Path $Path
    $needsSave = $false

    if (-not $store.ContainsKey('enable_repair') -or $null -eq $store['enable_repair']) {
        $store['enable_repair'] = $defaultEnableRepair
        $needsSave = $true
        Write-Log "Config: initialized enable_repair=$defaultEnableRepair in $Path" 'INFO'
    }

    if (-not $store.ContainsKey('enable_life_exchange') -or $null -eq $store['enable_life_exchange']) {
        $store['enable_life_exchange'] = $defaultEnableLifeExchange
        $needsSave = $true
        Write-Log "Config: initialized enable_life_exchange=$defaultEnableLifeExchange in $Path" 'INFO'
    }

    if (-not $store.ContainsKey('enable_period_exchange') -or $null -eq $store['enable_period_exchange']) {
        $store['enable_period_exchange'] = $defaultEnablePeriodExchange
        $needsSave = $true
        Write-Log "Config: initialized enable_period_exchange=$defaultEnablePeriodExchange in $Path" 'INFO'
    }

    if (-not $store.ContainsKey('exchange_config') -or -not ($store['exchange_config'] -is [System.Collections.IDictionary])) {
        $store['exchange_config'] = $defaultExchangeConfig
        $needsSave = $true
        Write-Log "Config: initialized exchange_config in $Path" 'INFO'
    }

    if ($needsSave) {
        $null = Save-JsonStore -Path $Path -Store $store -PriorityKeys $priorityKeys
    }

    $repairEnabled         = ConvertTo-StrictBool -Value $store['enable_repair'] -Default $defaultEnableRepair
    $lifeExchangeEnabled   = ConvertTo-StrictBool -Value $store['enable_life_exchange'] -Default $defaultEnableLifeExchange
    $periodExchangeEnabled = ConvertTo-StrictBool -Value $store['enable_period_exchange'] -Default $defaultEnablePeriodExchange

    $exCfg = @{}
    if ($store['exchange_config'] -is [System.Collections.IDictionary]) {
        foreach ($k in $store['exchange_config'].Keys) {
            $exCfg[[string]$k] = [int]$store['exchange_config'][$k]
        }
    }

    return @{
        EnableRepair         = $repairEnabled
        EnableLifeExchange   = $lifeExchangeEnabled
        EnablePeriodExchange = $periodExchangeEnabled
        ExchangeConfig       = $exCfg
    }
}

function Set-BbsToken {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$Token,
        [string]$Slot = $bbsSlotName
    )
    $store = Read-JsonStore -Path $Path
    $state = $store[$Slot]
    if ($state -isnot [hashtable]) { $state = @{} }
    $state['token']    = Protect-LocalSecret -PlainText $Token
    $state['saved_at'] = (Get-BeijingNow).ToString('o')
    $store[$Slot]      = $state

    $null = Save-JsonStore -Path $Path -Store $store -PriorityKeys $priorityKeys
    Write-Log "Token: saved ($Slot)" 'OK'
}

function Clear-BbsToken {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [string]$Slot = $bbsSlotName
    )
    $store = Read-JsonStore -Path $Path
    $state = $store[$Slot]
    if ($state -is [hashtable]) {
        $state.Remove('token')
        $state.Remove('saved_at')
        if ($state.Count -eq 0) { $store.Remove($Slot) } else { $store[$Slot] = $state }
        $null = Save-JsonStore -Path $Path -Store $store -PriorityKeys $priorityKeys
        Write-Log "Token: cleared cached token ($Slot)" 'INFO'
    }
}

function Clear-BbsCredentials {
    param([Parameter(Mandatory = $true)][string]$Path)
    $store = Read-JsonStore -Path $Path
    $changed = $false
    foreach ($k in @('gf2-account', 'gf2-password', $bbsSlotName)) {
        if ($store.ContainsKey($k)) { $store.Remove($k); $changed = $true }
    }
    if ($changed) {
        $null = Save-JsonStore -Path $Path -Store $store -PriorityKeys $priorityKeys
        Write-Log "Creds: cleared rejected credentials from $Path" 'WARN'
    }
}

# ---------------------------------------------------------------------
# Crypto & HTTP Helpers
# ---------------------------------------------------------------------
function Get-AesEncryptedString {
    param([Parameter(Mandatory = $true)][string]$PlainText)
    $keyBytes  = [System.Text.Encoding]::UTF8.GetBytes($aesKey)
    $aes       = [System.Security.Cryptography.Aes]::Create()
    $encryptor = $null
    try {
        $aes.Key     = $keyBytes
        $aes.IV      = $keyBytes
        $aes.Mode    = [System.Security.Cryptography.CipherMode]::CBC
        $aes.Padding = [System.Security.Cryptography.PaddingMode]::PKCS7

        $encryptor   = $aes.CreateEncryptor()
        $plainBytes  = [System.Text.Encoding]::UTF8.GetBytes($PlainText)
        $cipherBytes = $encryptor.TransformFinalBlock($plainBytes, 0, $plainBytes.Length)
        return ([Convert]::ToBase64String($cipherBytes)).Replace('+', '-').Replace('/', '_').TrimEnd('=')
    } finally {
        if ($encryptor) { $encryptor.Dispose() }
        $aes.Dispose()
    }
}

function Send-CorsPreflight {
    param(
        [Parameter(Mandatory = $true)][string]$Uri,
        [Parameter(Mandatory = $true)][string[]]$RequestHeaders,
        [string]$Method = 'POST'
    )
    $optionsHeaders = @{
        'accept'                         = '*/*'
        'accept-encoding'                = 'gzip, deflate, br, zstd'
        'accept-language'                = 'en-US,en;q=0.9,zh-Hans;q=0.8,zh;q=0.7'
        'access-control-request-headers' = ($RequestHeaders -join ',')
        'access-control-request-method'  = $Method
        'origin'                         = $bbsOrigin
        'referer'                        = $bbsReferer
        'sec-fetch-dest'                 = 'empty'
        'sec-fetch-mode'                 = 'cors'
        'sec-fetch-site'                 = 'same-site'
        'user-agent'                     = $baseHeaders['user-agent']
    }

    try {
        $resp = Invoke-WebRequest -UseBasicParsing -Uri $Uri -Method OPTIONS -Headers $optionsHeaders -TimeoutSec 30 -ErrorAction Stop
        Write-Log "OPTIONS $(Get-UriPath -Url $Uri) -> HTTP $($resp.StatusCode)" 'CORS'
        if ($resp.StatusCode -ne 204 -and ($resp.StatusCode -lt 200 -or $resp.StatusCode -ge 300)) {
            throw "OPTIONS preflight rejected with HTTP $($resp.StatusCode)"
        }
    } catch {
        $errInfo = Read-HttpErrorResponse -Exception $_.Exception
        if ($errInfo.StatusCode -gt 0) {
            Write-Log "OPTIONS $(Get-UriPath -Url $Uri) -> HTTP $($errInfo.StatusCode)" 'ERROR'
        } else {
            Write-Log "OPTIONS preflight failed: $($_.Exception.Message)" 'ERROR'
        }
        throw
    }
}

function Invoke-BbsApiRequest {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [ValidateSet('GET', 'POST')][string]$Method = 'POST',
        [string]$Body = '{}',
        [string]$Token = $null
    )
    $uri = "$bbsBaseUri$Path"
    $headers = @{
        'accept'             = 'application/json'
        'accept-encoding'    = 'identity'
        'accept-language'    = 'en-US,en;q=0.9,zh-Hans;q=0.8,zh;q=0.7'
        'origin'             = $bbsOrigin
        'referer'            = $bbsReferer
        'sec-ch-ua'          = '"Microsoft Edge";v="152", "Not?A_Brand";v="24", "Chromium";v="152", "Vivaldi";v="8.2"'
        'sec-ch-ua-mobile'   = '?0'
        'sec-ch-ua-platform' = '"Windows"'
        'sec-fetch-dest'     = 'empty'
        'sec-fetch-mode'     = 'cors'
        'sec-fetch-site'     = 'same-site'
        'user-agent'         = $baseHeaders['user-agent']
        'content-type'       = 'application/json'
    }

    if ($Token) {
        $headers['authorization'] = $Token
        $requestHeaders = @('authorization', 'content-type')
    } else {
        $requestHeaders = @('content-type')
    }

    Send-CorsPreflight -Uri $uri -RequestHeaders $requestHeaders -Method $Method
    Start-Sleep -Milliseconds (Get-Random -Minimum 20 -Maximum 50)

    Write-Log "$Method $uri" 'REQUEST'
    try {
        if ($Method -eq 'POST') {
            $resp = Invoke-WebRequest -UseBasicParsing -Uri $uri -Method $Method -Headers $headers -ContentType 'application/json' -Body ([System.Text.Encoding]::UTF8.GetBytes($Body)) -TimeoutSec 30 -ErrorAction Stop
        } else {
            $resp = Invoke-WebRequest -UseBasicParsing -Uri $uri -Method $Method -Headers $headers -TimeoutSec 30 -ErrorAction Stop
        }
        return @{ StatusCode = [int]$resp.StatusCode; Content = (Get-HttpResponseText -Response $resp) }
    } catch {
        $errInfo = Read-HttpErrorResponse -Exception $_.Exception
        if ($errInfo.StatusCode -gt 0) {
            return @{ StatusCode = $errInfo.StatusCode; Content = $errInfo.Body }
        }
        throw
    }
}

function Assert-Success {
    param(
        [Parameter(Mandatory = $true)]$Response,
        [Parameter(Mandatory = $true)][string]$Context,
        [Parameter(Mandatory = $true)][string]$Path,
        [int]$MaxBodyLength = 600
    )
    $statusCode = [int]$Response.StatusCode
    $content    = [string]$Response.Content

    if ($statusCode -ne 200) {
        Show-ApiResponse -UrlOrPath $Path -StatusCode $statusCode -Content $content -Level 'ERROR' -MaxBodyLength $MaxBodyLength
        if ($script:AuthErrorCodes -contains $statusCode) {
            throw [System.UnauthorizedAccessException]::new("$Path HTTP $statusCode - token invalid or expired")
        }
        throw "$Context HTTP $statusCode error."
    }

    $json    = $content | ConvertFrom-Json
    $apiCode = if ($null -ne $json.Code) { [int]$json.Code } else { 0 }

    if ($apiCode -ne 0) {
        $errDesc = $codeInfo["$apiCode"]
        if (-not $errDesc) { $errDesc = 'Unknown API Error' }
        $lvl = if ($script:AuthErrorCodes -contains $apiCode) { 'WARN' } else { 'ERROR' }
        Show-ApiResponse -UrlOrPath $Path -StatusCode $statusCode -ApiCode $apiCode -Content $content -Level $lvl -MaxBodyLength $MaxBodyLength

        if ($script:AuthErrorCodes -contains $apiCode) {
            throw [System.UnauthorizedAccessException]::new("$Path API Code=$apiCode ($errDesc), Message=$($json.Message)")
        }
        throw "$Path API error: Code=$apiCode ($errDesc), Message=$($json.Message)"
    }

    Show-ApiResponse -UrlOrPath $Path -StatusCode $statusCode -ApiCode $apiCode -Content $content -Level 'OK' -MaxBodyLength $MaxBodyLength
    return $json
}

# ---------------------------------------------------------------------
# Auth & Token Recovery
# ---------------------------------------------------------------------
function Get-BbsToken {
    param(
        [Parameter(Mandatory = $true)][hashtable]$Credentials,
        [int]$MaxRetries = 1
    )
    for ($attempt = 0; $attempt -le $MaxRetries; $attempt++) {
        if ($attempt -eq 0) {
            $store = Read-JsonStore -Path $tokenStoreFile
            $state = $store[$bbsSlotName]
            if ($state -is [hashtable] -and $state['token']) {
                $unprot = Unprotect-LocalSecret -StoredValue ([string]$state['token']) -SecretLabel 'bbs_community.token'
                if ($unprot.Corrupted -or [string]::IsNullOrWhiteSpace($unprot.Value)) {
                    Clear-BbsToken -Path $tokenStoreFile
                } else {
                    $cachedToken = $unprot.Value
                    if ($unprot.WasPlaintext) { Set-BbsToken -Path $tokenStoreFile -Token $cachedToken }
                    try {
                        Write-Log 'Auth: verifying cached BBS token...' 'INFO'
                        $probeResp = Invoke-BbsApiRequest -Path '/community/member/info' -Method 'POST' -Body '{}' -Token $cachedToken
                        $probeJson = Assert-Success -Response $probeResp -Context '(cached token)' -Path '/community/member/info'
                        $script:commanderInfo = if ($probeJson.data -and $probeJson.data.user) { $probeJson.data.user } else { $null }
                        Write-Log 'Auth: cached token valid, reusing.' 'OK'
                        return $cachedToken
                    } catch [System.UnauthorizedAccessException] {
                        Write-Log "Auth: cached token rejected: $($_.Exception.Message)" 'WARN'
                        Clear-BbsToken -Path $tokenStoreFile
                    }
                }
            }
        }

        $passwdMd5      = Get-Md5Hex -Text $Credentials.Password
        $encAccountName = Get-AesEncryptedString -PlainText $Credentials.Account
        $encPasswd      = Get-AesEncryptedString -PlainText $passwdMd5

        $loginBody = ([ordered]@{
            account_name = $encAccountName
            passwd       = $encPasswd
            source       = 'phone'
        }) | ConvertTo-Json -Compress

        Write-Log "Auth: logging in (attempt $($attempt + 1)/$($MaxRetries + 1))..." 'INFO'
        $resp = Invoke-BbsApiRequest -Path '/login/account' -Method 'POST' -Body $loginBody
        $json = $null
        try { $json = $resp.Content | ConvertFrom-Json } catch { }

        if ($resp.StatusCode -ne 200 -or $null -eq $json -or $json.Code -ne 0) {
            $apiCode = if ($json -and $null -ne $json.Code) { [int]$json.Code } else { $null }
            Show-ApiResponse -UrlOrPath '/login/account' -StatusCode $resp.StatusCode -ApiCode $apiCode -Content $resp.Content -Level 'ERROR' -MaxBodyLength 600
            $errDesc = if ($null -ne $apiCode) { "Code=$apiCode" } else { "HTTP $($resp.StatusCode)" }
            $errMsg  = if ($json -and $json.Message) { $json.Message } else { $resp.Content }
            Clear-BbsCredentials -Path $tokenStoreFile
            throw "BBS login failed: $errDesc, Message=$errMsg"
        }

        Show-ApiResponse -UrlOrPath '/login/account' -StatusCode $resp.StatusCode -ApiCode $json.Code -Content $resp.Content -Level 'OK' -MaxBodyLength 600
        $token = [string]$json.data.account.token
        Write-Log ('Auth: token obtained (' + (Format-MaskedSecret -Text $token) + ')') 'OK'
        Set-BbsToken -Path $tokenStoreFile -Token $token

        try {
            $verifyResp = Invoke-BbsApiRequest -Path '/community/member/info' -Method 'POST' -Body '{}' -Token $token
            $verifyJson = Assert-Success -Response $verifyResp -Context '(new token)' -Path '/community/member/info'
            $script:commanderInfo = if ($verifyJson.data -and $verifyJson.data.user) { $verifyJson.data.user } else { $null }
            return $token
        } catch [System.UnauthorizedAccessException] {
            Write-Log "Auth: fresh token rejected: $($_.Exception.Message)" 'WARN'
            Clear-BbsToken -Path $tokenStoreFile
            if ($attempt -ge $MaxRetries) { throw "Failed to acquire valid BBS token after $($MaxRetries + 1) attempt(s)." }
            Start-Sleep -Seconds 1
        } catch {
            Write-Log "Auth: verification non-auth error, proceeding with issued token: $($_.Exception.Message)" 'WARN'
            return $token
        }
    }
}

function Invoke-WithTokenRecovery {
    param(
        [Parameter(Mandatory = $true)][scriptblock]$Action,
        [Parameter(Mandatory = $true)][ref]$TokenRef,
        [Parameter(Mandatory = $true)][hashtable]$Credentials
    )
    try {
        & $Action
    } catch [System.UnauthorizedAccessException] {
        Write-Log "Auth: token expired mid-run, re-authenticating: $($_.Exception.Message)" 'WARN'
        $script:commanderInfo = $null
        Clear-BbsToken -Path $tokenStoreFile
        $TokenRef.Value = Get-BbsToken -Credentials $Credentials
        & $Action
    }
}

# ---------------------------------------------------------------------
# Sign-in, Special Sign-in & Repair Helpers
# ---------------------------------------------------------------------
function Get-BbsCommanderInfo {
    param([Parameter(Mandatory = $true)][string]$Token)
    try {
        $resp = Invoke-BbsApiRequest -Path '/community/member/info' -Method 'POST' -Body '{}' -Token $Token
        $json = Assert-Success -Response $resp -Context '(commander info)' -Path '/community/member/info'
    } catch [System.UnauthorizedAccessException] {
        throw
    } catch {
        Write-Log "Profile: failed to fetch commander info: $($_.Exception.Message)" 'WARN'
        return $null
    }
    if (-not $json.data -or -not $json.data.user) { return $null }
    return $json.data.user
}

function Get-BbsSignInRecord {
    param([Parameter(Mandatory = $true)][string]$Token)
    $resp = Invoke-BbsApiRequest -Path '/community/task/sign_in_record' -Method 'POST' -Body '{}' -Token $Token
    return Assert-Success -Response $resp -Context '(sign_in_record)' -Path '/community/task/sign_in_record'
}

function Get-CalendarDayNumber {
    param($NowTimeText)
    if (-not [string]::IsNullOrWhiteSpace([string]$NowTimeText)) {
        $dt = [DateTime]::MinValue
        if ([DateTime]::TryParseExact(([string]$NowTimeText).Trim(), 'yyyy-MM-dd', $null, [System.Globalization.DateTimeStyles]::None, [ref]$dt)) {
            return $dt.Day
        }
    }
    return (Get-BeijingNow).Day
}

function Get-UnsignedDaySet {
    param($Days)
    $set = @()
    if ($null -eq $Days) { return $set }
    foreach ($d in @($Days)) {
        if ($null -ne $d -and -not [bool]$d.is_signed) { $set += [int]$d.day }
    }
    return $set
}

function Find-NewlySignedDayEntry {
    param(
        $AfterDays,
        [int[]]$UnsignedBeforeDays,
        [switch]$PreferRepair
    )
    if ($null -eq $AfterDays) { return $null }
    $candidates = @($AfterDays) | Where-Object {
        $null -ne $_ -and [bool]$_.is_signed -and ($UnsignedBeforeDays -contains [int]$_.day)
    }
    if ($PreferRepair) {
        $rep = $candidates | Where-Object { [bool]$_.is_repair } | Select-Object -First 1
        if ($rep) { return $rep }
    }
    return ($candidates | Select-Object -First 1)
}

function Test-SpecialSignInActive {
    param($SpecialBlock)
    if (-not $SpecialBlock -or -not $SpecialBlock.detail) { return $false }

    $nowBeijing = Get-BeijingNow
    if (-not [string]::IsNullOrWhiteSpace([string]$SpecialBlock.start_time)) {
        $startDt = [DateTime]::MinValue
        if ([DateTime]::TryParse([string]$SpecialBlock.start_time, [ref]$startDt) -and $nowBeijing -lt $startDt) {
            return $false
        }
    }
    if (-not [string]::IsNullOrWhiteSpace([string]$SpecialBlock.end_time)) {
        $endDt = [DateTime]::MinValue
        if ([DateTime]::TryParse([string]$SpecialBlock.end_time, [ref]$endDt) -and $nowBeijing -gt $endDt) {
            return $false
        }
    }
    return $true
}

function Get-SpecialSignInEntries {
    param($RecordData)
    $entries = @()
    if (-not $RecordData) { return $entries }

    $candidateNames = @('limited')
    if ($RecordData -is [System.Collections.IDictionary]) {
        foreach ($k in $RecordData.Keys) {
            $ks = [string]$k
            if ($ks -notin @('normal', 'limited', 'now_time', 'recommend', 'score') -and $ks -notmatch '_success$') {
                $val = $RecordData[$k]
                if ($val -and ($val.PSObject.Properties.Name -contains 'detail')) {
                    $candidateNames += $ks
                }
            }
        }
    } elseif ($RecordData.PSObject) {
        foreach ($prop in $RecordData.PSObject.Properties) {
            if ($prop.Name -notin @('normal', 'limited', 'now_time', 'recommend', 'score') -and $prop.Name -notmatch '_success$') {
                if ($prop.Value -and ($prop.Value.PSObject.Properties.Name -contains 'detail')) {
                    $candidateNames += $prop.Name
                }
            }
        }
    }

    foreach ($name in $candidateNames) {
        $block = $RecordData.$name
        if (Test-SpecialSignInActive -SpecialBlock $block) {
            $entries += @{ Key = $name; Block = $block }
        }
    }
    return $entries
}

function Format-SpecialSignInReport {
    param(
        $SpecialBlock,
        [int[]]$UnsignedBeforeDays = @(),
        $SuccessFlag = $null,
        [switch]$AlreadyDone
    )
    $detail    = $SpecialBlock.detail
    $signedCnt = if ($null -ne $detail.signed_count) { [int]$detail.signed_count } else { 0 }
    $totalDays = if ($null -ne $detail.total_days)   { [int]$detail.total_days }   else { 0 }

    $entry = $null
    if ($detail.days -and $UnsignedBeforeDays.Count -gt 0) {
        $entry = Find-NewlySignedDayEntry -AfterDays $detail.days -UnsignedBeforeDays $UnsignedBeforeDays
    }
    if (-not $entry -and $detail.days) {
        $entry = @($detail.days) | Where-Object { [bool]$_.is_signed } | Select-Object -Last 1
    }

    if ($entry) {
        $rewardName  = if ($entry.item_name) { [string]$entry.item_name } else { 'unknown' }
        $rewardCount = if ($null -ne $entry.item_count) { [int]$entry.item_count } else { 0 }
        $desc = "$rewardName x$rewardCount (day $($entry.day), total $signedCnt/$totalDays)"
    } else {
        $desc = "total $signedCnt/$totalDays"
    }

    if ($AlreadyDone) {
        return @{ Level = 'SKIP'; Summary = "already ($desc)"; Message = "Special sign-in: already done today ($desc)" }
    }
    if ($SuccessFlag -eq $false) {
        return @{ Level = 'WARN'; Summary = "WARN ($desc)"; Message = "Special sign-in: finished with success=false ($desc)" }
    }
    return @{ Level = 'OK'; Summary = "OK ($desc)"; Message = "Special sign-in: OK ($desc)" }
}

function Invoke-BbsSignInAndRepair {
    param(
        [Parameter(Mandatory = $true)][string]$Token,
        [Parameter(Mandatory = $true)][bool]$AllowRepair
    )

    Write-Host ''
    Write-Log 'Sign-in: checking daily and special status...' 'INFO'
    $recordJson      = Get-BbsSignInRecord -Token $Token
    $normal          = $recordJson.data.normal
    $todayDay        = Get-CalendarDayNumber -NowTimeText $recordJson.data.now_time
    $specialEntries  = @(Get-SpecialSignInEntries -RecordData $recordJson.data)
    $specialUnsigned = @{}
    foreach ($sp in $specialEntries) {
        $specialUnsigned[$sp.Key] = @(Get-UnsignedDaySet -Days $sp.Block.detail.days)
    }

    $normalAlready  = ($normal -and [bool]$normal.today_signed)
    $specialPending = @($specialEntries | Where-Object { -not [bool]$_.Block.detail.today_signed }).Count -gt 0

    if ($normalAlready -and (-not $specialPending)) {
        $dayInfo = @($normal.days) | Where-Object { [int]$_.day -eq $todayDay -and [bool]$_.is_signed } | Select-Object -First 1
        if (-not $dayInfo) {
            $dayInfo = @($normal.days) | Where-Object { [bool]$_.is_signed -and (-not [bool]$_.is_repair) } | Select-Object -Last 1
        }
        if ($dayInfo) {
            $detail = "$($dayInfo.item_name) x$($dayInfo.item_count) (day $($dayInfo.day), total $($normal.signed_count)/$($normal.total_days))"
            Write-Log "Sign-in: already done today ($detail)" 'SKIP'
            $script:signInSummary = "already ($detail)"
        } else {
            Write-Log "Sign-in: already done today ($($normal.signed_count)/$($normal.total_days)), skipped" 'SKIP'
            $script:signInSummary = "already ($($normal.signed_count)/$($normal.total_days))"
        }

        if ($specialEntries.Count -gt 0) {
            $spParts = @()
            foreach ($sp in $specialEntries) {
                $rep = Format-SpecialSignInReport -SpecialBlock $sp.Block -AlreadyDone
                Write-Log $rep.Message $rep.Level
                $spParts += $rep.Summary
            }
            $script:specialSignInSummary = $spParts -join '; '
        } else {
            $script:specialSignInSummary = 'none'
        }
    } else {
        $unsignedBefore = if ($normal -and $normal.days) { @(Get-UnsignedDaySet -Days $normal.days) } else { @() }

        Write-Log 'Sign-in: executing common sign-in (normal & active special)...' 'INFO'
        Start-Sleep -Milliseconds (Get-Random -Minimum 300 -Maximum 600)
        $respSign = Invoke-BbsApiRequest -Path '/community/task/common_sign_in' -Method 'POST' -Body '{}' -Token $Token
        $jsonSign = Assert-Success -Response $respSign -Context '(common_sign_in)' -Path '/community/task/common_sign_in'

        $d    = $jsonSign.data
        $norm = $d.normal

        if ($normalAlready) {
            $dayInfo = @($norm.days) | Where-Object { [int]$_.day -eq $todayDay -and [bool]$_.is_signed } | Select-Object -First 1
            if ($dayInfo) {
                $detail = "$($dayInfo.item_name) x$($dayInfo.item_count) (day $($dayInfo.day), total $($norm.signed_count)/$($norm.total_days))"
                Write-Log "Sign-in: already done today ($detail)" 'SKIP'
                $script:signInSummary = "already ($detail)"
            } else {
                Write-Log "Sign-in: already done today ($($norm.signed_count)/$($norm.total_days)), skipped" 'SKIP'
                $script:signInSummary = "already ($($norm.signed_count)/$($norm.total_days))"
            }
        } else {
            $reward = $null
            if ($norm -and $norm.days -and $unsignedBefore.Count -gt 0) {
                $reward = Find-NewlySignedDayEntry -AfterDays $norm.days -UnsignedBeforeDays $unsignedBefore
            }
            if (-not $reward -and $norm -and $norm.days) {
                $reward = @($norm.days) | Where-Object { [int]$_.day -eq $todayDay -and [bool]$_.is_signed } | Select-Object -First 1
            }
            if (-not $reward -and $norm -and $norm.next_sign_reward) {
                $reward = $norm.next_sign_reward
            }

            $itemName  = if ($reward -and $reward.item_name)            { [string]$reward.item_name } else { 'unknown' }
            $itemCount = if ($reward -and $null -ne $reward.item_count) { [int]$reward.item_count }   else { 0 }
            $signedCnt = if ($norm -and $null -ne $norm.signed_count)   { [int]$norm.signed_count }   else { 0 }
            $totalDays = if ($norm -and $null -ne $norm.total_days)     { [int]$norm.total_days }     else { 0 }

            $detail = "$itemName x$itemCount (day $todayDay, total $signedCnt/$totalDays)"
            if ($d.normal_success -eq $false) {
                Write-Log "Sign-in: finished with normal_success=false ($detail)" 'WARN'
                $script:signInSummary = "WARN ($detail)"
            } else {
                Write-Log "Sign-in: OK ($detail)" 'OK'
                $script:signInSummary = "OK ($detail)"
            }
        }

        $afterSpecials = @(Get-SpecialSignInEntries -RecordData $d)
        if ($afterSpecials.Count -gt 0) {
            $spParts = @()
            foreach ($sp in $afterSpecials) {
                $beforeDays = if ($specialUnsigned.ContainsKey($sp.Key)) { $specialUnsigned[$sp.Key] } else { @() }
                $flagProp   = "$($sp.Key)_success"
                $flagVal    = if ($d.PSObject.Properties.Name -contains $flagProp) { $d.$flagProp } else { $null }
                $wasSigned  = $false
                foreach ($orig in $specialEntries) {
                    if ($orig.Key -eq $sp.Key) { $wasSigned = [bool]$orig.Block.detail.today_signed; break }
                }
                $rep = Format-SpecialSignInReport -SpecialBlock $sp.Block -UnsignedBeforeDays $beforeDays -SuccessFlag $flagVal -AlreadyDone:$wasSigned
                Write-Log $rep.Message $rep.Level
                $spParts += $rep.Summary
            }
            $script:specialSignInSummary = $spParts -join '; '
        } else {
            $script:specialSignInSummary = 'none'
        }

        # Mimic web refreshRecord after common_sign_in to fetch updated score & repair eligibility
        Start-Sleep -Milliseconds (Get-Random -Minimum 150 -Maximum 350)
        $recordJson = Get-BbsSignInRecord -Token $Token
        $normal     = $recordJson.data.normal
    }

    # 2. Repair Sign-in (must happen after today's normal sign-in, costs 150 score)
    Write-Host ''
    if (-not $AllowRepair) {
        Write-Log 'Repair: disabled in config, skipped' 'SKIP'
        $script:repairSummary = 'disabled'
        return
    }
    if (-not $normal) {
        Write-Log 'Repair: sign-in record unavailable, skipped' 'WARN'
        $script:repairSummary = 'unavailable'
        return
    }
    if (-not [bool]$normal.today_signed) {
        Write-Log 'Repair: today normal sign-in not completed, skipped' 'WARN'
        $script:repairSummary = 'skipped (not signed today)'
        return
    }
    if ([bool]$normal.today_repaired) {
        $repCount  = [int]$normal.repair_count
        $repRemain = [int]$normal.repair_remain
        Write-Log "Repair: already repaired today (used $repCount, remain $repRemain), skipped" 'SKIP'
        $script:repairSummary = "already today (remain $repRemain)"
        return
    }
    if (-not [bool]$normal.can_repair) {
        $repRemain = [int]$normal.repair_remain
        $reason    = if ($repRemain -le 0) { 'no quota left' } else { 'no missed days' }
        Write-Log "Repair: not needed ($reason), skipped" 'SKIP'
        $script:repairSummary = "none ($reason)"
        return
    }

    $currentScore = if ($null -ne $recordJson.data.score) {
        [int]$recordJson.data.score
    } elseif ($script:commanderInfo -and $null -ne $script:commanderInfo.score) {
        [int]$script:commanderInfo.score
    } else {
        0
    }

    if ($currentScore -lt $repairScoreCost) {
        Write-Log "Repair: insufficient score ($currentScore < $repairScoreCost), skipped" 'WARN'
        $script:repairSummary = "skipped (score $currentScore < $repairScoreCost)"
        return
    }

    $unsignedBeforeRepair = if ($normal.days) { @(Get-UnsignedDaySet -Days $normal.days) } else { @() }

    Write-Log "Repair: executing (score $currentScore, cost -$repairScoreCost, remain $($normal.repair_remain))..." 'INFO'
    Start-Sleep -Milliseconds (Get-Random -Minimum 300 -Maximum 600)
    $respRepair = Invoke-BbsApiRequest -Path '/community/task/sign_in_repair' -Method 'POST' -Body '{}' -Token $Token
    $null       = Assert-Success -Response $respRepair -Context '(sign_in_repair)' -Path '/community/task/sign_in_repair'

    # Mimic web refreshRecord immediately after sign_in_repair
    Start-Sleep -Milliseconds (Get-Random -Minimum 150 -Maximum 350)
    $afterRecord = Get-BbsSignInRecord -Token $Token
    $afterNormal = $afterRecord.data.normal

    $repairedDay = $null
    if ($afterNormal -and $afterNormal.days -and $unsignedBeforeRepair.Count -gt 0) {
        $repairedDay = Find-NewlySignedDayEntry -AfterDays $afterNormal.days -UnsignedBeforeDays $unsignedBeforeRepair -PreferRepair
    }

    $repRemainAfter = if ($afterNormal -and $null -ne $afterNormal.repair_remain) { [int]$afterNormal.repair_remain } else { [Math]::Max(0, [int]$normal.repair_remain - 1) }
    $newScore       = if ($null -ne $afterRecord.data.score) { [int]$afterRecord.data.score } else { $currentScore - $repairScoreCost }

    if ($repairedDay) {
        $repDetail = "day $($repairedDay.day): $($repairedDay.item_name) x$($repairedDay.item_count), -$repairScoreCost score, score=$newScore, remain $repRemainAfter"
        Write-Log "Repair: OK ($repDetail)" 'OK'
        $script:repairSummary = "OK (day $($repairedDay.day): $($repairedDay.item_name) x$($repairedDay.item_count), remain $repRemainAfter)"
    } else {
        Write-Log "Repair: OK (-$repairScoreCost score, score=$newScore, remain $repRemainAfter)" 'OK'
        $script:repairSummary = "OK (remain $repRemainAfter)"
    }
}

function Invoke-BbsDailyTasks {
    param([Parameter(Mandatory = $true)][string]$Token)

    Write-Host ''
    Write-Log 'Tasks: querying daily task progress...' 'INFO'
    $respTasks = Invoke-BbsApiRequest -Path '/community/task/get_current_task_list' -Method 'GET' -Token $Token
    $jsonTasks = Assert-Success -Response $respTasks -Context '(daily tasks)' -Path '/community/task/get_current_task_list'

    $browseTask = $jsonTasks.data.daily_task | Where-Object { $_.task_name -eq '浏览帖子' } | Select-Object -First 1
    $likeTask   = $jsonTasks.data.daily_task | Where-Object { $_.task_name -eq '点赞帖子' } | Select-Object -First 1
    $shareTask  = $jsonTasks.data.daily_task | Where-Object { $_.task_name -eq '分享帖子' } | Select-Object -First 1

    $browseDone   = if ($browseTask) { [int]$browseTask.complete_count } else { 0 }
    $likeDone     = if ($likeTask)   { [int]$likeTask.complete_count }   else { 0 }
    $shareDone    = if ($shareTask)  { [int]$shareTask.complete_count }  else { 0 }
    $browseNeeded = [Math]::Max(0, 3 - $browseDone)
    $likeNeeded   = [Math]::Max(0, 3 - $likeDone)

    Write-Log "Tasks: browse $browseDone/3 (need $browseNeeded) | like $likeDone/3 (need $likeNeeded) | share $shareDone/1" 'INFO'

    $pinnedIds = @()
    if ($browseNeeded -gt 0 -or $likeNeeded -gt 0 -or $shareDone -lt 1) {
        Write-Log 'Tasks: fetching pinned topics (category_id=1)...' 'INFO'
        $respTop = Invoke-BbsApiRequest -Path '/community/top?category_id=1' -Method 'GET' -Token $Token
        $jsonTop = Assert-Success -Response $respTop -Context '(top)' -Path '/community/top'
        foreach ($item in @($jsonTop.data)) {
            $tid = [int]$item.topic_id
            if ($tid -gt 0 -and $pinnedIds -notcontains $tid) { $pinnedIds += $tid }
        }
    }

    if ($browseNeeded -eq 0 -and $likeNeeded -eq 0) {
        Write-Log 'Tasks: browse and like already maxed, skipped' 'SKIP'
        $script:browseProgress = "$browseDone/3 (maxed)"
        $script:likeProgress   = "$likeDone/3 (maxed)"
    } else {
        $candidateIds = @($pinnedIds)
        if ($browseNeeded -gt 0 -and $candidateIds.Count -lt $browseNeeded) {
            $listPath = '/community/topic/list?sort_type=1&category_id=1&query_type=1&theme_id=0' +
                        '&pub_time=0&reply_time=0&update_time=0&hot_value=0&last_tid=0&is_new_mark=0'
            $respList = Invoke-BbsApiRequest -Path $listPath -Method 'GET' -Token $Token
            $jsonList = Assert-Success -Response $respList -Context '(topic list)' -Path '/community/topic/list'
            foreach ($item in @($jsonList.data.list)) {
                $tid = [int]$item.topic_id
                if ($tid -gt 0 -and $candidateIds -notcontains $tid) { $candidateIds += $tid }
                if ($candidateIds.Count -ge ($browseNeeded + 2)) { break }
            }
        }

        $browsed      = 0
        $likedOk      = 0
        $unlikedOk    = 0
        $pinnedTarget = @($pinnedIds | Select-Object -First 3)

        foreach ($tid in $pinnedTarget) {
            try {
                $detailPath = "/community/topic/{0}" -f $tid
                $respDetail = Invoke-BbsApiRequest -Path $detailPath -Method 'GET' -Token $Token
                $jsonDetail = Assert-Success -Response $respDetail -Context "(topic $tid)" -Path $detailPath
            } catch [System.UnauthorizedAccessException] {
                throw
            } catch {
                Write-Log "Tasks: failed to load topic $tid : $($_.Exception.Message)" 'WARN'
                continue
            }

            $title  = [string]$jsonDetail.data.title
            $isLike = [bool]$jsonDetail.data.is_like

            if ($browsed -lt $browseNeeded) {
                $browsed++
                Write-Log "Tasks: browsed $tid '$title' ($browsed/$browseNeeded)" 'OK'
                Start-Sleep -Milliseconds (Get-Random -Minimum 800 -Maximum 1500)
            }

            if ($likeNeeded -gt 0) {
                $likePath = "/community/topic/like/{0}?id={0}" -f $tid

                if ($isLike) {
                    try {
                        $respPre = Invoke-BbsApiRequest -Path $likePath -Method 'GET' -Token $Token
                        $null = Assert-Success -Response $respPre -Context "(pre-unlike $tid)" -Path $likePath
                        Write-Log "Tasks: pre-unliked topic $tid" 'INFO'
                        Start-Sleep -Milliseconds (Get-Random -Minimum 700 -Maximum 1200)
                    } catch [System.UnauthorizedAccessException] {
                        throw
                    } catch {
                        Write-Log "Tasks: pre-unlike failed ($tid): $($_.Exception.Message)" 'WARN'
                    }
                }

                try {
                    $respLike = Invoke-BbsApiRequest -Path $likePath -Method 'GET' -Token $Token
                    $null = Assert-Success -Response $respLike -Context "(like $tid)" -Path $likePath
                    $likedOk++
                    Write-Log "Tasks: liked $tid ($likedOk/$($pinnedTarget.Count))" 'OK'
                    Start-Sleep -Milliseconds (Get-Random -Minimum 800 -Maximum 1500)
                } catch [System.UnauthorizedAccessException] {
                    throw
                } catch {
                    Write-Log "Tasks: like failed ($tid): $($_.Exception.Message)" 'WARN'
                    continue
                }

                try {
                    $respUnlike = Invoke-BbsApiRequest -Path $likePath -Method 'GET' -Token $Token
                    $null = Assert-Success -Response $respUnlike -Context "(unlike $tid)" -Path $likePath
                    $unlikedOk++
                    Write-Log "Tasks: unliked $tid" 'OK'
                    Start-Sleep -Milliseconds (Get-Random -Minimum 700 -Maximum 1200)
                } catch [System.UnauthorizedAccessException] {
                    throw
                } catch {
                    Write-Log "Tasks: unlike failed ($tid): $($_.Exception.Message)" 'WARN'
                }
            }
        }

        if ($browsed -lt $browseNeeded) {
            foreach ($tid in $candidateIds) {
                if ($browsed -ge $browseNeeded) { break }
                if ($pinnedTarget -contains $tid) { continue }
                try {
                    $detailPath = "/community/topic/{0}" -f $tid
                    $respDetail = Invoke-BbsApiRequest -Path $detailPath -Method 'GET' -Token $Token
                    $jsonDetail = Assert-Success -Response $respDetail -Context "(topic $tid)" -Path $detailPath
                    $browsed++
                    Write-Log "Tasks: browsed $tid '$($jsonDetail.data.title)' ($browsed/$browseNeeded)" 'OK'
                    Start-Sleep -Milliseconds (Get-Random -Minimum 800 -Maximum 1500)
                } catch [System.UnauthorizedAccessException] {
                    throw
                } catch {
                    Write-Log "Tasks: failed to load topic $tid : $($_.Exception.Message)" 'WARN'
                }
            }
        }

        $script:browseProgress = if ($browseNeeded -eq 0) { "$browseDone/3 (maxed)" } else { "$browseDone -> $([Math]::Min(3, $browseDone + $browsed))/3" }
        $script:likeProgress   = if ($likeNeeded -eq 0) { "$likeDone/3 (maxed)" } else { "$likeDone -> $([Math]::Min(3, $likeDone + $likedOk))/3 (unliked: $unlikedOk)" }
    }

    Write-Host ''
    if ($shareDone -ge 1) {
        Write-Log "Share: already done ($shareDone/1), skipped" 'SKIP'
        $script:shareSummary = "$shareDone/1 (maxed)"
        return
    }

    $shareTid = if ($pinnedIds.Count -gt 0) { [int]$pinnedIds[0] } else { 0 }
    if ($shareTid -le 0) { throw 'No pinned topic found for share task.' }

    $sharePath = "/community/topic/share/{0}?id={0}" -f $shareTid
    Write-Log "Share: sharing topic $shareTid..." 'INFO'
    $respShare = Invoke-BbsApiRequest -Path $sharePath -Method 'GET' -Token $Token
    $jsonShare = Assert-Success -Response $respShare -Context '(share)' -Path $sharePath
    $script:shareSummary = "0 -> 1/1 (topic $shareTid)"
    Write-Log "Share: OK ($($jsonShare.data.title))" 'OK'
}

function Invoke-BbsDailyExchange {
    param(
        [Parameter(Mandatory = $true)][string]$Token,
        [Parameter(Mandatory = $true)][hashtable]$ExchangeConfig,
        [Parameter(Mandatory = $true)][bool]$EnableLifeExchange,
        [Parameter(Mandatory = $true)][bool]$EnablePeriodExchange
    )

    Write-Host ''
    Write-Log 'Exchange: fetching exchange list...' 'INFO'
    $respList = Invoke-BbsApiRequest -Path '/community/item/exchange_list' -Method 'GET' -Token $Token
    $jsonList = Assert-Success -Response $respList -Context '(exchange list)' -Path '/community/item/exchange_list'

    $items = if ($jsonList.data -and $jsonList.data.list) { @($jsonList.data.list) } else { @() }
    $script:exchangeListSnapshot = $items
    if ($items.Count -eq 0) {
        Write-Log 'Exchange: no items available' 'INFO'
        return
    }

    foreach ($it in $items) {
        $remain = [int]$it.max_exchange_count - [int]$it.exchange_count
        $name   = [string]$it.item_name
        $cycle  = ([string]$it.cycle).ToLowerInvariant()
        $wish   = if ($ExchangeConfig.ContainsKey($name)) {
            $ExchangeConfig[$name]
        } elseif ($cycle -eq 'life') {
            if ($EnableLifeExchange) { 'life' } else { 'life(off)' }
        } elseif ($cycle -eq 'period') {
            if ($EnablePeriodExchange) { 'period' } else { 'period(off)' }
        } else {
            '-'
        }
        Write-Host ("  - id={0,-3} {1,-8} x{2,-4} cost={3,-4} cycle={4,-6} done={5}/{6} rem={7} wish={8}" -f `
            $it.exchange_id, $it.item_name, $it.item_count, $it.use_score, $it.cycle, `
            $it.exchange_count, $it.max_exchange_count, $remain, $wish)
    }

    $thisRun = @()

    foreach ($it in $items) {
        $id      = [int]$it.exchange_id
        $name    = [string]$it.item_name
        $cycle   = ([string]$it.cycle).ToLowerInvariant()
        $maxCnt  = [int]$it.max_exchange_count
        $doneCnt = [int]$it.exchange_count
        $remain  = $maxCnt - $doneCnt

        # Explicit entry in exchange_config takes precedence over cycle switches
        $toExchange = 0
        if ($ExchangeConfig.ContainsKey($name)) {
            $targetCount = [int]$ExchangeConfig[$name]
            if ($targetCount -le 0) {
                Write-Log "Exchange: skip '$name' (disabled)" 'SKIP'
                continue
            }
            if ($remain -le 0) {
                Write-Log "Exchange: skip '$name' (quota full $doneCnt/$maxCnt)" 'SKIP'
                continue
            }
            $toExchange = [Math]::Min($targetCount, $remain)
            $planNote   = "wish $targetCount, rem $remain"
        } elseif ($cycle -eq 'life') {
            if (-not $EnableLifeExchange) {
                Write-Log "Exchange: skip life item '$name' (enable_life_exchange=false)" 'SKIP'
                continue
            }
            if ($remain -le 0) {
                Write-Log "Exchange: skip life item '$name' (quota full $doneCnt/$maxCnt)" 'SKIP'
                continue
            }
            $toExchange = $remain
            $planNote   = "life, rem $remain"
        } elseif ($cycle -eq 'period') {
            if (-not $EnablePeriodExchange) {
                Write-Log "Exchange: skip period item '$name' (enable_period_exchange=false)" 'SKIP'
                continue
            }
            if ($remain -le 0) {
                Write-Log "Exchange: skip period item '$name' (quota full $doneCnt/$maxCnt)" 'SKIP'
                continue
            }
            $toExchange = $remain
            $planNote   = "period, rem $remain"
        } else {
            continue
        }

        Write-Log "Exchange: '$name' x$toExchange ($planNote)" 'INFO'

        $okTimes = 0
        for ($i = 1; $i -le $toExchange; $i++) {
            try {
                $body   = ([ordered]@{ exchange_id = $id }) | ConvertTo-Json -Compress
                $respEx = Invoke-BbsApiRequest -Path '/community/item/exchange' -Method 'POST' -Body $body -Token $Token
                $null   = Assert-Success -Response $respEx -Context "(exchange $name #$i)" -Path '/community/item/exchange'
                $okTimes++
                Write-Log "Exchange: '$name' x$($it.item_count) ($i/$toExchange) OK" 'OK'
                Start-Sleep -Milliseconds (Get-Random -Minimum 700 -Maximum 1200)
            } catch [System.UnauthorizedAccessException] {
                throw
            } catch {
                Write-Log "Exchange: '$name' failed ($i/$toExchange): $($_.Exception.Message)" 'WARN'
                break
            }
        }
        if ($okTimes -gt 0) {
            $thisRun += "$name x$($it.item_count) (x$okTimes)"
        }
    }
    $script:exchangeThisRun = $thisRun

    if ($thisRun.Count -gt 0) {
        Write-Log 'Exchange: refreshing list...' 'INFO'
        $respList2 = Invoke-BbsApiRequest -Path '/community/item/exchange_list' -Method 'GET' -Token $Token
        $jsonList2 = Assert-Success -Response $respList2 -Context '(exchange list refresh)' -Path '/community/item/exchange_list'
        $script:exchangeListSnapshot = if ($jsonList2.data -and $jsonList2.data.list) { @($jsonList2.data.list) } else { @() }
        foreach ($it in $script:exchangeListSnapshot) {
            $c = ([string]$it.cycle).ToLowerInvariant()
            if ($ExchangeConfig.ContainsKey([string]$it.item_name) -or ($c -eq 'life' -and $EnableLifeExchange) -or ($c -eq 'period' -and $EnablePeriodExchange)) {
                $remain = [int]$it.max_exchange_count - [int]$it.exchange_count
                Write-Host ("  - {0,-8} done={1}/{2} rem={3}" -f $it.item_name, $it.exchange_count, $it.max_exchange_count, $remain)
            }
        }
    }
}

function Get-BbsTodayScoreSummary {
    param(
        [Parameter(Mandatory = $true)][string]$Token,
        [Parameter(Mandatory = $true)][string]$Today
    )
    Write-Host ''
    $summary = @{ Gained = 0; Spent = 0; Entries = @() }
    try {
        $resp = Invoke-BbsApiRequest -Path '/community/member/score_log?page_num=1&page_size=50' -Method 'GET' -Token $Token
        $json = Assert-Success -Response $resp -Context '(score log)' -Path '/community/member/score_log'
    } catch [System.UnauthorizedAccessException] {
        throw
    } catch {
        Write-Log "Score: failed to fetch score log: $($_.Exception.Message)" 'WARN'
        return $summary
    }

    if (-not $json.data -or -not $json.data.list) { return $summary }
    foreach ($item in $json.data.list) {
        if (-not ([string]$item.log_time).StartsWith($Today)) { continue }
        $score = [int]$item.score
        $summary.Entries += $item
        if ($score -ge 0) { $summary.Gained += $score }
        else              { $summary.Spent  += [Math]::Abs($score) }
    }
    return $summary
}

# ---------------------------------------------------------------------
# Main Flow
# ---------------------------------------------------------------------
$startTime = [DateTime]::UtcNow
Write-ScriptBanner -Title 'GF2 BBS Daily Tasks'

try {
    $today          = Get-BeijingDateString
    $bbsCredentials = Get-BbsCredentials -Path $tokenStoreFile
    $bbsConfig      = Get-BbsConfig -Path $tokenStoreFile
    $exchangeConfig = $bbsConfig.ExchangeConfig

    Write-Log ('Creds: ' + (Format-MaskedPhone -PhoneNumber $bbsCredentials.Account)) 'INFO'

    $bbsToken = Get-BbsToken -Credentials $bbsCredentials

    Invoke-WithTokenRecovery -TokenRef ([ref]$bbsToken) -Credentials $bbsCredentials -Action {
        if ($null -eq $script:commanderInfo) {
            $script:commanderInfo = Get-BbsCommanderInfo -Token $bbsToken
        }
        Invoke-BbsSignInAndRepair -Token $bbsToken -AllowRepair $bbsConfig.EnableRepair
        Invoke-BbsDailyTasks -Token $bbsToken
        Invoke-BbsDailyExchange -Token $bbsToken -ExchangeConfig $exchangeConfig -EnableLifeExchange $bbsConfig.EnableLifeExchange -EnablePeriodExchange $bbsConfig.EnablePeriodExchange
    }

    $script:todayScore = Get-BbsTodayScoreSummary -Token $bbsToken -Today $today

    Write-SummaryHeader -Title '[SUMMARY] GF2 BBS'
    Write-Host "  - Sign-in  : $script:signInSummary"
    Write-Host "  - Special  : $script:specialSignInSummary"
    Write-Host "  - Repair   : $script:repairSummary"
    Write-Host "  - Browse   : $script:browseProgress"
    Write-Host "  - Like     : $script:likeProgress"
    Write-Host "  - Share    : $script:shareSummary"
    if ($script:exchangeThisRun.Count -gt 0) {
        Write-Host ("  - Exchange : " + ($script:exchangeThisRun -join ', '))
    } elseif ($script:exchangeListSnapshot.Count -gt 0) {
        $quotaDesc = ($script:exchangeListSnapshot | Where-Object {
            $c = ([string]$_.cycle).ToLowerInvariant()
            $exchangeConfig.ContainsKey([string]$_.item_name) -or ($c -eq 'life' -and $bbsConfig.EnableLifeExchange) -or ($c -eq 'period' -and $bbsConfig.EnablePeriodExchange)
        } | ForEach-Object {
            "$($_.item_name) $($_.exchange_count)/$($_.max_exchange_count)"
        }) -join ', '
        Write-Host "  - Exchange : $quotaDesc"
    } else {
        Write-Host '  - Exchange : none'
    }

    Write-Host ''
    Write-Host '[COMMANDER]'
    if ($script:commanderInfo) {
        $u = $script:commanderInfo
        Write-Host '  [BBS]'
        if ($u.nick_name) { Write-Host "    - Nickname : $($u.nick_name)" }
        if ($u.uid)       { Write-Host "    - UID      : $($u.uid)" }
        if ($u.level) {
            if ($u.exp -and $u.next_lv_exp) {
                Write-Host "    - Level    : $($u.level) (EXP $($u.exp)/$($u.next_lv_exp))"
            } else {
                Write-Host "    - Level    : $($u.level)"
            }
        }
        if ($null -ne $u.score) { Write-Host "    - Score    : $($u.score)" }
        if ($u.ip_location)     { Write-Host "    - IP Loc   : $([string]$u.ip_location)" }

        Write-Host '  [Game]'
        if (-not [bool]$u.show_game) {
            Write-Host '    hidden by show_game setting'
        } else {
            if ($u.game_nick_name)       { Write-Host "    - Nickname : $($u.game_nick_name)" }
            if ($u.game_uid)             { Write-Host "    - UID      : $($u.game_uid)" }
            if ($u.game_commander_level) { Write-Host "    - Level    : $($u.game_commander_level)" }
        }
    } else {
        Write-Host '  profile unavailable'
    }

    Write-Host ''
    Write-Host "[TODAY'S SCORE]"
    if ($script:todayScore) {
        Write-Host ("  - Gained : +{0}" -f $script:todayScore.Gained)
        Write-Host ("  - Spent  : -{0}" -f $script:todayScore.Spent)
        Write-Host ("  - Net    : {0}"  -f ($script:todayScore.Gained - $script:todayScore.Spent))
        if ($script:todayScore.Entries.Count -gt 0) {
            Write-Host '  - Detail :'
            foreach ($e in $script:todayScore.Entries) {
                $s = [int]$e.score
                $scoreText = if ($s -ge 0) { "+$s" } else { "$s" }
                Write-Host ("      {0}  {1,5}  {2}" -f $e.log_time, $scoreText, $e.reason)
            }
        } else {
            Write-Host '  no entries today'
        }
    }
    Write-SummaryFooter -StartTime $startTime -HasError $false
    exit 0
} catch {
    Write-Log "Fatal: $($_.Exception.Message)" 'FATAL'
    exit 1
}
