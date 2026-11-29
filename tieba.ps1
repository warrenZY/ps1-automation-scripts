#Requires -Version 5.1
<#
.SYNOPSIS
    Baidu Tieba auto check-in.
.NOTES
    Store layout (tieba-tokens.json):
      tieba_autosign.bduss       = dpapi:...
      tieba_autosign.saved_at    = ISO-8601 timestamp
      tieba_autosign.daily_cache = today's compact check-in stats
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
$tiebaWebHost       = 'https://tieba.baidu.com'
$tiebaAppHost       = 'https://tiebac.baidu.com'
$tiebaClientVersion = '12.64.1.1'
$tiebaSignSuffix    = 'tiebaclient!!!'
$tiebaMaxRn         = 200
$tiebaSleepMs       = 600

$baseHeaders = @{
    'User-Agent' = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/152.0.0.0 Safari/537.36'
}

$storeFile = Join-Path -Path $scriptDir -ChildPath 'tieba-tokens.json'
$storeSlot = 'tieba_autosign'

# ---------------------------------------------------------------------
# Credentials & Daily Cache
# ---------------------------------------------------------------------
function Get-TiebaBduss {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$Slot
    )
    $store = Read-JsonStore -Path $Path
    $state = $store[$Slot]
    if ($state -isnot [hashtable]) { $state = @{} }

    $needsSave = $false
    $unprot    = Unprotect-LocalSecret -StoredValue ([string]$state['bduss']) -SecretLabel 'BDUSS'
    $bduss     = if (-not $unprot.Corrupted) { $unprot.Value } else { '' }
    if ($unprot.WasPlaintext -and -not [string]::IsNullOrWhiteSpace($bduss)) { $needsSave = $true }

    if ([string]::IsNullOrWhiteSpace($bduss)) {
        Write-Log "Creds: '$Path' [$Slot] missing valid BDUSS" 'WARN'
        Write-Host '        Copy BDUSS cookie from https://tieba.baidu.com/ (F12 -> Application -> Cookies).'

        if (-not (Test-IsInteractiveSession)) {
            throw "Missing BDUSS in '$Path' [$Slot] in non-interactive session."
        }
        Write-Host ''
        $bduss = (Read-SecretFromConsole -Prompt '  BDUSS (Enter to abort)').Trim()
        if ([string]::IsNullOrWhiteSpace($bduss)) { throw 'Aborted: BDUSS not provided.' }
        $needsSave = $true
    }

    if ($needsSave) {
        $state['bduss']    = Protect-LocalSecret -PlainText $bduss
        $state['saved_at'] = (Get-BeijingNow).ToString('o')
        $store[$Slot]      = $state
        if (Save-JsonStore -Path $Path -Store $store -PriorityKeys @($Slot)) {
            Write-Log "Creds: encrypted BDUSS saved to $Path [$Slot]" 'OK'
        }
    }
    return $bduss
}

function Get-TiebaDailyCache {
    param([Parameter(Mandatory = $true)][string]$Today)
    $store = Read-JsonStore -Path $storeFile
    $state = $store[$storeSlot]
    if ($state -isnot [hashtable]) { return @{} }
    $cache = Prune-DailyCacheHashtable -Cache $state['daily_cache'] -Today $Today
    if ($cache.ContainsKey($Today) -and $cache[$Today] -is [hashtable]) { return $cache[$Today] }
    return @{}
}

function Save-TiebaDailyCache {
    param(
        [Parameter(Mandatory = $true)][string]$Today,
        [Parameter(Mandatory = $true)][hashtable]$DayData
    )
    $store = Read-JsonStore -Path $storeFile
    $state = $store[$storeSlot]
    if ($state -isnot [hashtable]) { $state = @{} }
    $cache = Prune-DailyCacheHashtable -Cache $state['daily_cache'] -Today $Today
    $cache[$Today]        = $DayData
    $state['daily_cache'] = $cache
    $store[$storeSlot]    = $state
    $null = Save-JsonStore -Path $storeFile -Store $store -PriorityKeys @($storeSlot)
}

# ---------------------------------------------------------------------
# Request & API Calls
# ---------------------------------------------------------------------
function New-TiebaFormBody {
    param([Parameter(Mandatory = $true)][object[]]$Pairs)
    $parts = @()
    foreach ($p in $Pairs) {
        $parts += "{0}={1}" -f [System.Net.WebUtility]::UrlEncode([string]$p[0]), [System.Net.WebUtility]::UrlEncode([string]$p[1])
    }
    return ($parts -join '&')
}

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
        TimeoutSec      = 30
        ErrorAction     = 'Stop'
    }
    if ($Body) {
        $params.Body        = $Body
        $params.ContentType = 'application/x-www-form-urlencoded'
    }

    Write-Log "$Method $Url" 'REQUEST'
    try {
        $resp = Invoke-WebRequest @params
        return @{ StatusCode = [int]$resp.StatusCode; Content = (Get-HttpResponseText -Response $resp) }
    } catch {
        $errInfo = Read-HttpErrorResponse -Exception $_.Exception
        if ($errInfo.StatusCode -gt 0) {
            Show-ApiResponse -UrlOrPath $Url -StatusCode $errInfo.StatusCode -Content $errInfo.Body -Level 'ERROR' -MaxBodyLength 600
            throw "HTTP $($errInfo.StatusCode) $Url - $($errInfo.Body)"
        }
        throw
    }
}

function Get-TiebaTbs {
    param([Parameter(Mandatory = $true)][Microsoft.PowerShell.Commands.WebRequestSession]$Session)

    Write-Log 'Auth: fetching tbs token...' 'INFO'
    $resp    = Invoke-TiebaRequest -Url "$tiebaWebHost/dc/common/tbs" -Method 'GET' -Session $Session
    $json    = $resp.Content | ConvertFrom-Json
    $isLogin = if ($null -ne $json.is_login) { [int]$json.is_login } else { 0 }
    $lvl     = if ($isLogin -eq 1 -and $json.tbs) { 'OK' } else { 'ERROR' }
    Show-ApiResponse -UrlOrPath '/dc/common/tbs' -StatusCode $resp.StatusCode -ApiCode $isLogin -Content $resp.Content -ExtraInfo "is_login=$isLogin" -Level $lvl -MaxBodyLength 600

    if (-not ($isLogin -eq 1 -and $json.tbs)) {
        throw 'Failed to get tbs: BDUSS may be invalid or expired.'
    }
    Write-Log 'Auth: tbs obtained' 'OK'
    return [string]$json.tbs
}

function Invoke-TiebaMultiSign {
    param([Parameter(Mandatory = $true)][Microsoft.PowerShell.Commands.WebRequestSession]$Session)

    Write-Host ''
    Write-Log 'MultiSign: trying one-shot multi-sign...' 'INFO'
    $body = New-TiebaFormBody -Pairs @(
        @('_client_version', $tiebaClientVersion),
        @('subapp_type',     'hybrid')
    )
    $resp = Invoke-TiebaRequest -Url "$tiebaWebHost/c/c/forum/msign" -Method 'POST' -Session $Session `
        -Body $body -ExtraHeaders @{ 'Subapp-Type' = 'hybrid' }
    $json = $resp.Content | ConvertFrom-Json

    $errorCode = if ($null -eq $json.error_code) { 0 } else { [int]$json.error_code }
    $errno     = if ($json.error -and $null -ne $json.error.errno) { [int]$json.error.errno } else { 0 }

    if ($errorCode -ne 0) {
        Show-ApiResponse -UrlOrPath '/c/c/forum/msign' -StatusCode $resp.StatusCode -ApiCode $errorCode -Content $resp.Content -Level 'ERROR' -MaxBodyLength 600
        throw "Multi-sign failed: $($json.error_msg) (code=$errorCode)"
    }
    if ($errno -ne 0) {
        $msg = if ($json.error.errmsg) { $json.error.errmsg } elseif ($json.error.usermsg) { $json.error.usermsg } else { 'unknown' }
        if ($errno -eq 340011 -or $errno -eq 340016) {
            Show-ApiResponse -UrlOrPath '/c/c/forum/msign' -StatusCode $resp.StatusCode -ApiCode $errno -Content $resp.Content -Level 'WARN' -MaxBodyLength 600
            Write-Log "MultiSign: rate-limited (errno=$errno), falling back to per-forum." 'WARN'
            return @{ Success = $false; InfoCount = 0 }
        }
        Show-ApiResponse -UrlOrPath '/c/c/forum/msign' -StatusCode $resp.StatusCode -ApiCode $errno -Content $resp.Content -Level 'ERROR' -MaxBodyLength 600
        throw "Multi-sign failed: $msg (errno=$errno)"
    }

    $infoCount = if ($json.info) { @($json.info).Count } else { 0 }
    Show-ApiResponse -UrlOrPath '/c/c/forum/msign' -StatusCode $resp.StatusCode -ApiCode $errorCode -Content $resp.Content -ExtraInfo "infoCount=$infoCount" -Level 'OK' -MaxBodyLength 600
    Write-Log 'MultiSign: completed' 'OK'
    return @{ Success = $true; InfoCount = $infoCount }
}

function Get-TiebaFollowSummary {
    param(
        [Parameter(Mandatory = $true)][Microsoft.PowerShell.Commands.WebRequestSession]$Session,
        [Parameter(Mandatory = $true)][string]$Tbs
    )
    Write-Host ''
    $unsigned = @()
    $total    = 0
    $already  = 0

    for ($page = 1; $page -lt 9999; $page++) {
        $body = New-TiebaFormBody -Pairs @(
            @('tbs',       $Tbs),
            @('sort_type', '3'),
            @('call_from', '3'),
            @('page_no',   [string]$page),
            @('res_num',   [string]$tiebaMaxRn)
        )
        $resp = Invoke-TiebaRequest -Url "$tiebaWebHost/c/f/forum/forumGuide" -Method 'POST' -Session $Session `
            -Body $body -ExtraHeaders @{ 'Subapp-Type' = 'hybrid' }
        $json = $resp.Content | ConvertFrom-Json

        $errorCode = if ($null -eq $json.error_code) { 0 } else { [int]$json.error_code }
        $lvl = if ($errorCode -eq 0) { 'OK' } else { 'ERROR' }
        Show-ApiResponse -UrlOrPath '/c/f/forum/forumGuide' -StatusCode $resp.StatusCode -ApiCode $errorCode -Content $resp.Content -ExtraInfo "page=$page" -Level $lvl -MaxBodyLength 600

        if ($errorCode -ne 0) {
            throw "Failed to get follow list: $($json.error_msg) (code=$errorCode)"
        }

        $forums = @($json.like_forum) | Where-Object { $null -ne $_ }
        if ($forums.Count -eq 0) { break }

        $added = 0
        foreach ($f in $forums) {
            $total++
            if ([int]$f.is_sign -eq 0) {
                $unsigned += [string]$f.forum_name
                $added++
            } else {
                $already++
            }
        }
        Write-Log "Forums: page $page -> $($forums.Count) forums, $added unsigned" 'INFO'

        $hasMore = if ($null -eq $json.like_forum_has_more) { 0 } else { [int]$json.like_forum_has_more }
        if ($hasMore -eq 0) { break }
        Start-Sleep -Milliseconds 200
    }

    return @{
        TotalCount         = $total
        AlreadySignedCount = $already
        Unsigned           = $unsigned
    }
}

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
        @('BDUSS',           $Bduss),
        @('_client_version', $tiebaClientVersion),
        @('kw',              $ForumName),
        @('tbs',             $Tbs),
        @('sign',            $sign)
    )

    $resp = Invoke-TiebaRequest -Url "$tiebaAppHost/c/c/forum/sign" -Method 'POST' -Session $Session -Body $body
    $json = $resp.Content | ConvertFrom-Json

    $errorCode = if ($null -eq $json.error_code) { 0 } else { [int]$json.error_code }
    if ($errorCode -ne 0) {
        $lvl = if ($errorCode -eq 160002) { 'SKIP' } elseif ($errorCode -eq 340006) { 'WARN' } else { 'ERROR' }
        Show-ApiResponse -UrlOrPath '/c/c/forum/sign' -StatusCode $resp.StatusCode -ApiCode $errorCode -Content $resp.Content -ExtraInfo "kw=$ForumName" -Level $lvl -MaxBodyLength 600
        throw "$($json.error_msg) (code=$errorCode)"
    }

    $bonus = if ($json.user_info -and $null -ne $json.user_info.sign_bonus_point) { [int]$json.user_info.sign_bonus_point } else { 0 }
    $cont  = if ($json.user_info -and $null -ne $json.user_info.cont_sign_num)    { [int]$json.user_info.cont_sign_num }    else { 0 }

    $lvl = if ($bonus -gt 0) { 'OK' } else { 'WARN' }
    Show-ApiResponse -UrlOrPath '/c/c/forum/sign' -StatusCode $resp.StatusCode -ApiCode $errorCode -Content $resp.Content -ExtraInfo "kw=$ForumName, bonus=+$bonus" -Level $lvl -MaxBodyLength 600

    if ($bonus -eq 0) { throw 'sign_bonus_point=0 (duplicate or rate-limited)' }

    return @{ BonusPoint = $bonus; ContSignNum = $cont }
}

# ---------------------------------------------------------------------
# Main Flow
# ---------------------------------------------------------------------
$startTime = [DateTime]::UtcNow
Write-ScriptBanner -Title 'Baidu Tieba Check-in'

try {
    $today = Get-BeijingDateString
    $bduss = Get-TiebaBduss -Path $storeFile -Slot $storeSlot
    Write-Log ('Creds: BDUSS loaded (' + (Format-MaskedSecret -Text $bduss) + ')') 'INFO'

    Write-Host ''
    $session = New-Object Microsoft.PowerShell.Commands.WebRequestSession
    $session.Cookies.Add((New-Object System.Net.Cookie('BDUSS', $bduss, '/', '.baidu.com')))

    $tbs      = Get-TiebaTbs -Session $session
    $msignRes = Invoke-TiebaMultiSign -Session $session

    $follow   = Get-TiebaFollowSummary -Session $session -Tbs $tbs
    $unsigned = @($follow.Unsigned)
    Write-Log "Forums: total=$($follow.TotalCount), signed=$($follow.AlreadySignedCount), unsigned=$($unsigned.Count)" 'INFO'

    $dayCache   = Get-TiebaDailyCache -Today $today
    $runSuccess = 0
    $runAlready = 0
    $runWarned  = 0
    $runFailed  = 0
    $runBonus   = 0

    if ($unsigned.Count -gt 0) { Write-Host '' }
    foreach ($fname in $unsigned) {
        Start-Sleep -Milliseconds $tiebaSleepMs
        try {
            $res = Invoke-TiebaSignOne -Session $session -Bduss $bduss -Tbs $tbs -ForumName $fname
            $runSuccess++
            $runBonus += [int]$res.BonusPoint
            Write-Log "Sign: $fname (+$($res.BonusPoint) EXP, streak $($res.ContSignNum)d)" 'OK'
        } catch {
            $msg = "$($_.Exception.Message)"
            if ($msg -match '160002|重复|sign_bonus_point') {
                $runAlready++
                Write-Log "Sign: already signed $fname ($msg)" 'SKIP'
            } elseif ($msg -match 'code=340006') {
                $runWarned++
                Write-Log "Sign: skipped $fname ($msg)" 'WARN'
            } else {
                $runFailed++
                Write-Log "Sign: failed $fname ($msg)" 'ERROR'
            }
        }
    }

    $todaySignedCount = [int]$dayCache['signed_count'] + $runSuccess
    $todayBonusTotal  = [int]$dayCache['bonus_total']  + $runBonus
    $prevMsignUsed    = [bool]$dayCache['msign_used']

    $newDayData = @{
        msign_used     = ($prevMsignUsed -or $msignRes.Success)
        msign_info_cnt = [Math]::Max([int]$dayCache['msign_info_cnt'], [int]$msignRes.InfoCount)
        signed_count   = $todaySignedCount
        bonus_total    = $todayBonusTotal
        last_run_at    = (Get-BeijingNow).ToString('yyyy-MM-dd HH:mm:ss')
    }
    Save-TiebaDailyCache -Today $today -DayData $newDayData

    $currentTotalSigned = $follow.AlreadySignedCount + $runSuccess + $runAlready

    Write-SummaryHeader -Title '[SUMMARY] Tieba'
    Write-Host ("  - Followed    : {0}" -f $follow.TotalCount)
    Write-Host ("  - Signed Now  : {0}/{1}" -f $currentTotalSigned, $follow.TotalCount)
    Write-Host ("  - Multi-Sign  : {0}" -f $(if ($msignRes.Success) { "OK (items: $($msignRes.InfoCount))" } else { 'rate-limited -> per-forum' }))
    Write-Host ("  - This Run    : {0} OK | {1} already | {2} warn | {3} failed" -f $runSuccess, $runAlready, $runWarned, $runFailed)
    if ($todaySignedCount -gt 0) {
        Write-Host ("  - Today Cache : {0} forum(s) signed via per-forum, +{1} EXP" -f $todaySignedCount, $todayBonusTotal)
    } elseif ($newDayData['msign_used']) {
        Write-Host '  - Today Cache : completed via multi-sign'
    }
    Write-SummaryFooter -StartTime $startTime -HasError ($runFailed -gt 0)

    if ($runFailed -gt 0) { exit 1 }
    exit 0
} catch {
    Write-Log "Fatal: $($_.Exception.Message)" 'FATAL'
    exit 1
}