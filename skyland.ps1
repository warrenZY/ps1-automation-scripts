#Requires -Version 5.1
<#
.SYNOPSIS
    Skyland multi-board daily automation.
.DESCRIPTION
    Per subscribed board: Board check-in -> Endfield game check-in -> Daily tasks.
.NOTES
    Store layout (skyland-tokens.json):
      {
        "phone": "...",
        "password": "dpapi:...",
        "checkinRewards": { "yyyy-MM-dd": { "gameId": ["..."] } }
      }
#>

[CmdletBinding()]
param(
    [AllowNull()][string]$Phone,
    [AllowNull()][string]$Password,
    [bool]$EnableGameCheckin     = $true,
    [bool]$EnableScoreCheckin    = $true,
    [bool]$EnableShare           = $true,
    [bool]$EnableBrowse          = $true,
    [bool]$EnableLike            = $true,
    [bool]$EnableCancelLike      = $true,
    [int]$LikeCancelDelaySeconds = 2,
    [int]$RequestIntervalMs      = 800
)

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

$Script:WebSession = New-Object Microsoft.PowerShell.Commands.WebRequestSession

# Web protocol parameters (Platform 3 avoids mobile wtoken checks)
$Script:Platform  = '3'
$Script:HmacVName = '1.0.0'
$Script:AppCode   = '4ca99fa6b56cc2ba'
$Script:UaSkland  = 'Mozilla/5.0 (Linux; Android 12; SM-A5560 Build/V417IR; wv) AppleWebKit/537.36 (KHTML, like Gecko) Version/4.0 Chrome/101.0.4951.61 Safari/537.36; SKLand/1.52.1'
$Script:UaMobile  = 'okhttp/4.12.0'
$Script:ZonaiBase = 'https://zonai.skland.com'
$Script:AsBase    = 'https://as.hypergryph.com'
$Script:Did       = ''
$Script:Cred      = ''
$Script:SignToken = ''
$Script:StoreFile = Join-Path -Path $scriptDir -ChildPath 'skyland-tokens.json'

function Get-SklandGameName {
    param([int]$GameId)
    switch ($GameId) {
        1   { return '明日方舟' }
        2   { return '来自星尘' }
        3   { return '明日方舟：终末地' }
        4   { return '泡姆泡姆' }
        100 { return '纳斯特港' }
        101 { return '开拓芯' }
        default { return "gameId=$GameId" }
    }
}

function Get-SklandAppCodeToGameId {
    return @{
        'arknights' = 1
        'exastris'  = 2
        'endfield'  = 3
        'popucom'   = 4
    }
}

function ConvertFrom-SklandResponse {
    param($Response)
    $text = Get-HttpResponseText -Response $Response
    try {
        return @{ Text = $text; Json = ($text | ConvertFrom-Json) }
    } catch {
        $preview = if ($text.Length -gt 200) { $text.Substring(0, 200) + '...' } else { $text }
        Write-Log "Non-JSON response: $preview" 'ERROR'
        throw
    }
}

function Write-SklandApiResult {
    param(
        $Response,
        $Json,
        [string]$RawText = '',
        [Parameter(Mandatory = $true)][string]$Path,
        [string]$ExtraInfo = ''
    )
    $http = if ($Response) { [int]$Response.StatusCode } else { 0 }
    $code = $null
    if ($null -ne $Json.code)       { $code = [int]$Json.code }
    elseif ($null -ne $Json.status) { $code = [int]$Json.status }

    $lvl = if ($null -eq $code -or $code -eq 0) { 'OK' } elseif ($code -eq 10001) { 'WARN' } else { 'ERROR' }
    Show-ApiResponse -UrlOrPath $Path -StatusCode $http -ApiCode $code -Content $RawText -ExtraInfo $ExtraInfo -Level $lvl -MaxBodyLength 600
}

# ---------------------------------------------------------------------
# Credentials & Check-in Reward Cache
# ---------------------------------------------------------------------
function Get-CachedCheckinAward {
    param($Rewards, [string]$Today, [int]$GameId)
    if ($Rewards -isnot [hashtable] -or -not $Rewards.ContainsKey($Today)) { return @() }
    $day = $Rewards[$Today]
    if ($day -isnot [hashtable] -or -not $day.ContainsKey([string]$GameId)) { return @() }
    return @($day[[string]$GameId])
}

function Save-CheckinRewardCache {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][hashtable]$Store,
        [Parameter(Mandatory = $true)][hashtable]$Rewards,
        [Parameter(Mandatory = $true)][string]$Today
    )
    $Store['checkinRewards'] = Prune-DailyCacheHashtable -Cache $Rewards -Today $Today
    $null = Save-JsonStore -Path $Path -Store $Store -PriorityKeys @('phone', 'password', 'checkinRewards')
}

function Get-SklandCredentials {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][hashtable]$Store,
        [AllowNull()][string]$PhoneOverride,
        [AllowNull()][string]$PasswordOverride
    )
    $phone = if (-not [string]::IsNullOrWhiteSpace($PhoneOverride)) { $PhoneOverride.Trim() } else { [string]$Store['phone'] }

    $needsSave   = $false
    $needProtect = $false
    $unprot      = Unprotect-LocalSecret -StoredValue ([string]$Store['password']) -SecretLabel 'password'
    $storedPass  = if (-not $unprot.Corrupted) { $unprot.Value } else { '' }

    if (-not [string]::IsNullOrWhiteSpace($PasswordOverride)) {
        $password = $PasswordOverride
        if ($password -ne $storedPass) {
            $needProtect = $true
            $needsSave   = $true
        }
    } else {
        $password = $storedPass
        if ($unprot.WasPlaintext -and -not [string]::IsNullOrEmpty($password)) {
            $needProtect = $true
            $needsSave   = $true
        }
    }

    $missing = @()
    if ([string]::IsNullOrWhiteSpace($phone))    { $missing += 'phone' }
    if ([string]::IsNullOrWhiteSpace($password)) { $missing += 'password' }

    if ($missing.Count -gt 0) {
        Write-Log "Creds: '$Path' missing $($missing -join ', ')" 'WARN'
        if (-not (Test-IsInteractiveSession)) {
            throw "Missing credentials ($($missing -join ', ')) in non-interactive session."
        }
        Write-Host ''
        Write-Host '  Enter credentials (password saved via Windows DPAPI). Press Enter to abort.'
        if ([string]::IsNullOrWhiteSpace($phone))    { $phone = (Read-Host '  phone').Trim() }
        if ([string]::IsNullOrWhiteSpace($password)) { $password = Read-SecretFromConsole -Prompt '  password' }
        if ([string]::IsNullOrWhiteSpace($phone) -or [string]::IsNullOrWhiteSpace($password)) {
            throw 'Aborted: credentials not provided.'
        }
        $needProtect = $true
        $needsSave   = $true
    }

    if ([string]$Store['phone'] -ne $phone) { $Store['phone'] = $phone; $needsSave = $true }
    if ($needProtect) { $Store['password'] = Protect-LocalSecret -PlainText $password }

    if ($needsSave) {
        if (Save-JsonStore -Path $Path -Store $Store -PriorityKeys @('phone', 'password', 'checkinRewards')) {
            Write-Log "Creds: encrypted credentials saved to $Path" 'OK'
        }
    }
    return @{ Phone = $phone; Password = $password }
}

function Test-CredentialErrorMessage {
    param([Parameter(Mandatory = $true)][string]$Message)
    $patterns = @('密码错误','账号或密码','用户名或密码','手机号或密码','incorrect password','invalid credentials','wrong password')
    foreach ($p in $patterns) {
        if ($Message -match [regex]::Escape($p)) { return $true }
    }
    return $false
}

# ---------------------------------------------------------------------
# Crypto & Shumei Web Device ID
# ---------------------------------------------------------------------
function Get-HmacSha256Hex {
    param([string]$Key, [string]$Message)
    $hmac = New-Object System.Security.Cryptography.HMACSHA256
    try {
        $hmac.Key = [System.Text.Encoding]::UTF8.GetBytes($Key)
        $hash = $hmac.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($Message))
        return (($hash | ForEach-Object { $_.ToString('x2') }) -join '')
    } finally { $hmac.Dispose() }
}

function Get-SklandSign {
    param([string]$SignToken, [string]$Payload)
    $hex = Get-HmacSha256Hex -Key $SignToken -Message $Payload
    return Get-Md5Hex -Text $hex
}

function ConvertTo-HexString([byte[]]$bytes) {
    $sb = New-Object System.Text.StringBuilder ($bytes.Length * 2)
    foreach ($b in $bytes) { [void]$sb.Append($b.ToString('x2')) }
    return $sb.ToString()
}

$Script:SmPublicKeyB64 = 'MIGfMA0GCSqGSIb3DQEBAQUAA4GNADCBiQKBgQCmxMNr7n8ZeT0tE1R9j/mPixoinPkeM+k4VGIn/s0k7N5rJAfnZ0eMER+QhwFvshzo0LNmeUkpR8uIlU/GEVr8mN28sKmwd2gpygqj0ePnBmOW4v0ZVwbSYK+izkhVFk2V/doLoMbWy6b+UnA8mkjvg0iYWRByfRsK2gdl7llqCwIDAQAB'
$Script:SmOrganization = 'UWXspnCCJN4sfYlNfqps'
$Script:SmAppId        = 'default'
$Script:SmDeviceUrl    = 'https://fp-it.portal101.cn/deviceprofile/v4'

$Script:SmDesRule = @{
    appId        = @{ is_encrypt=1; key='uy7mzc4h'; obf='xx' }
    box          = @{ is_encrypt=0; obf='jf' }
    canvas       = @{ is_encrypt=1; key='snrn887t'; obf='yk' }
    clientSize   = @{ is_encrypt=1; key='cpmjjgsu'; obf='zx' }
    organization = @{ is_encrypt=1; key='78moqjfc'; obf='dp' }
    os           = @{ is_encrypt=1; key='je6vk6t4'; obf='pj' }
    platform     = @{ is_encrypt=1; key='pakxhcd2'; obf='gm' }
    plugins      = @{ is_encrypt=1; key='v51m3pzl'; obf='kq' }
    pmf          = @{ is_encrypt=1; key='2mdeslu3'; obf='vw' }
    protocol     = @{ is_encrypt=0; obf='protocol' }
    referer      = @{ is_encrypt=1; key='y7bmrjlc'; obf='ab' }
    res          = @{ is_encrypt=1; key='whxqm2a7'; obf='hf' }
    rtype        = @{ is_encrypt=1; key='x8o2h2bl'; obf='lo' }
    sdkver       = @{ is_encrypt=1; key='9q3dcxp2'; obf='sc' }
    status       = @{ is_encrypt=1; key='2jbrxxw4'; obf='an' }
    subVersion   = @{ is_encrypt=1; key='eo3i2puh'; obf='ns' }
    svm          = @{ is_encrypt=1; key='fzj3kaeh'; obf='qr' }
    time         = @{ is_encrypt=1; key='q2t3odsk'; obf='nb' }
    timezone     = @{ is_encrypt=1; key='1uv05lj5'; obf='as' }
    tn           = @{ is_encrypt=1; key='x9nzj1bp'; obf='py' }
    trees        = @{ is_encrypt=1; key='acfs0xo4'; obf='pi' }
    ua           = @{ is_encrypt=1; key='k92crp1t'; obf='bj' }
    url          = @{ is_encrypt=1; key='y95hjkoo'; obf='cf' }
    version      = @{ is_encrypt=0; obf='version' }
    vpw          = @{ is_encrypt=1; key='r9924ab5'; obf='ca' }
}

$Script:SmBrowserEnv = @{
    plugins    = 'MicrosoftEdgePDFPluginPortableDocumentFormatinternal-pdf-viewer1,MicrosoftEdgePDFViewermhjfbmdgcfjbbpaeojofohoefgiehjai1'
    ua         = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/129.0.0.0 Safari/537.36 Edg/129.0.0.0'
    canvas     = '259ffe69'
    timezone   = -480
    platform   = 'Win32'
    url        = 'https://www.skland.com/'
    referer    = ''
    res        = '1920_1080_24_1.25'
    clientSize = '0_0_1080_1920_1920_1080_1920_1080'
    status     = '0011'
}

function Read-Asn1Der {
    param([byte[]]$data, [int]$offset)
    $tag = $data[$offset]; $offset++
    $lenByte = $data[$offset]; $offset++
    if ($lenByte -band 0x80) {
        $numLenBytes = $lenByte -band 0x7F
        $length = 0
        for ($i = 0; $i -lt $numLenBytes; $i++) {
            $length = ($length -shl 8) -bor $data[$offset]; $offset++
        }
    } else {
        $length = $lenByte
    }
    $value = New-Object byte[] $length
    [Array]::Copy($data, $offset, $value, 0, $length)
    $offset += $length
    return @{ Tag = $tag; Value = $value; Offset = $offset }
}

function Get-SmRsaPublicKey {
    $der = [Convert]::FromBase64String($Script:SmPublicKeyB64)
    $spki = Read-Asn1Der $der 0
    $alg = Read-Asn1Der $spki.Value 0
    $bitStr = Read-Asn1Der $spki.Value $alg.Offset
    $rsaKeyDer = New-Object byte[] ($bitStr.Value.Length - 1)
    [Array]::Copy($bitStr.Value, 1, $rsaKeyDer, 0, $rsaKeyDer.Length)
    $rsaKey = Read-Asn1Der $rsaKeyDer 0
    $modInt = Read-Asn1Der $rsaKey.Value 0
    $expInt = Read-Asn1Der $rsaKey.Value $modInt.Offset

    $modBytes = $modInt.Value
    if ($modBytes.Length -gt 1 -and $modBytes[0] -eq 0) { $modBytes = $modBytes[1..($modBytes.Length - 1)] }
    $expBytes = $expInt.Value
    if ($expBytes.Length -gt 1 -and $expBytes[0] -eq 0) { $expBytes = $expBytes[1..($expBytes.Length - 1)] }

    $params = New-Object System.Security.Cryptography.RSAParameters
    $params.Modulus  = $modBytes
    $params.Exponent = $expBytes
    $rsa = New-Object System.Security.Cryptography.RSACryptoServiceProvider
    $rsa.PersistKeyInCsp = $false
    $rsa.ImportParameters($params)
    return $rsa
}

function Get-SmDesCipher([string]$key) {
    $des = [System.Security.Cryptography.DES]::Create()
    $des.Mode    = [System.Security.Cryptography.CipherMode]::ECB
    $des.Padding = [System.Security.Cryptography.PaddingMode]::None
    $des.Key     = [System.Text.Encoding]::UTF8.GetBytes($key)
    return $des
}

function ConvertTo-SmDesEncrypted([string]$plainText, [string]$key) {
    $data   = [System.Text.Encoding]::UTF8.GetBytes($plainText)
    $padLen = 8 - ($data.Length % 8)
    $padded = New-Object byte[] ($data.Length + $padLen)
    [Array]::Copy($data, $padded, $data.Length)
    $des = Get-SmDesCipher -key $key
    try {
        $enc = $des.CreateEncryptor()
        try {
            $cipher = $enc.TransformFinalBlock($padded, 0, $padded.Length)
            return [Convert]::ToBase64String($cipher)
        } finally { $enc.Dispose() }
    } finally { $des.Dispose() }
}

function ConvertTo-SmObfuscated([hashtable]$obj) {
    $result = @{}
    foreach ($key in $obj.Keys) {
        if ($Script:SmDesRule.ContainsKey($key)) {
            $rule = $Script:SmDesRule[$key]
            $value = $obj[$key]
            if ($rule.is_encrypt -eq 1) {
                $value = ConvertTo-SmDesEncrypted -plainText ([string]$value) -key $rule.key
            }
            $result[$rule.obf] = $value
        } else {
            $result[$key] = $obj[$key]
        }
    }
    return $result
}

function Get-SmTn([hashtable]$obj) {
    $sortedKeys = $obj.Keys | Sort-Object -CaseSensitive
    $sb = New-Object System.Text.StringBuilder
    foreach ($key in $sortedKeys) {
        $v = $obj[$key]
        if ($v -is [int] -or $v -is [long] -or $v -is [double]) {
            [void]$sb.Append([string]($v * 10000))
        } elseif ($v -is [hashtable]) {
            [void]$sb.Append((Get-SmTn -obj $v))
        } else {
            [void]$sb.Append([string]$v)
        }
    }
    return $sb.ToString()
}

function Get-SmGzipBytes([hashtable]$obj) {
    $json  = $obj | ConvertTo-Json -Compress -Depth 10
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($json)
    $ms    = New-Object System.IO.MemoryStream
    try {
        $gzip = New-Object System.IO.Compression.GZipStream($ms, [System.IO.Compression.CompressionLevel]::Optimal, $true)
        try { $gzip.Write($bytes, 0, $bytes.Length) } finally { $gzip.Dispose() }
        $gzipBytes = $ms.ToArray()
        if ($gzipBytes.Length -gt 9) { $gzipBytes[9] = 0x00 }
        return $gzipBytes
    } finally { $ms.Dispose() }
}

function Get-SmAesCbcHex([byte[]]$data, [string]$keyText) {
    $aes = [System.Security.Cryptography.Aes]::Create()
    $aes.Mode    = [System.Security.Cryptography.CipherMode]::CBC
    $aes.Padding = [System.Security.Cryptography.PaddingMode]::None
    $aes.Key     = [System.Text.Encoding]::UTF8.GetBytes($keyText)
    $aes.IV      = [System.Text.Encoding]::UTF8.GetBytes('0102030405060708')

    $padLen = 16 - ($data.Length % 16)
    $padded = New-Object byte[] ($data.Length + $padLen)
    [Array]::Copy($data, $padded, $data.Length)
    try {
        $enc = $aes.CreateEncryptor()
        try {
            $cipher = $enc.TransformFinalBlock($padded, 0, $padded.Length)
            return ConvertTo-HexString $cipher
        } finally { $enc.Dispose() }
    } finally { $aes.Dispose() }
}

function Get-Smid {
    $t    = Get-BeijingNow
    $time = '{0}{1:D2}{2:D2}{3:D2}{4:D2}{5:D2}' -f $t.Year, $t.Month, $t.Day, $t.Hour, $t.Minute, $t.Second
    $uid  = [Guid]::NewGuid().ToString()
    $v    = $time + (Get-Md5Hex -Text $uid) + '00'
    $smsk = (Get-Md5Hex -Text ('smsk_web_' + $v)).Substring(0, 14)
    return $v + $smsk + '0'
}

function Get-SklandDeviceId {
    try {
        $uid      = [Guid]::NewGuid().ToString()
        $uidBytes = [System.Text.Encoding]::UTF8.GetBytes($uid)
        $priId    = (Get-Md5Hex -Text $uid).Substring(0, 16)

        $rsa = Get-SmRsaPublicKey
        try {
            $ep = [Convert]::ToBase64String($rsa.Encrypt($uidBytes, [bool]$false))
        } finally { $rsa.Dispose() }

        $now = [long](([DateTime]::UtcNow - [datetime]'1970-01-01T00:00:00Z').TotalMilliseconds)
        $browser = @{}
        foreach ($k in $Script:SmBrowserEnv.Keys) { $browser[$k] = $Script:SmBrowserEnv[$k] }
        $browser['vpw']   = [Guid]::NewGuid().ToString()
        $browser['svm']   = $now
        $browser['trees'] = [Guid]::NewGuid().ToString()
        $browser['pmf']   = $now

        $desTarget = @{}
        foreach ($k in $browser.Keys) { $desTarget[$k] = $browser[$k] }
        $desTarget['protocol']     = 102
        $desTarget['organization'] = $Script:SmOrganization
        $desTarget['appId']        = $Script:SmAppId
        $desTarget['os']           = 'web'
        $desTarget['version']      = '3.0.0'
        $desTarget['sdkver']       = '3.0.0'
        $desTarget['box']          = ''
        $desTarget['rtype']        = 'all'
        $desTarget['smid']         = Get-Smid
        $desTarget['subVersion']   = '1.0.0'
        $desTarget['time']         = 0
        $desTarget['tn']           = Get-Md5Hex -Text (Get-SmTn -obj $desTarget)

        $obfuscated   = ConvertTo-SmObfuscated -obj $desTarget
        $gzipBytes    = Get-SmGzipBytes -obj $obfuscated
        $gzipB64Bytes = [System.Text.Encoding]::ASCII.GetBytes([Convert]::ToBase64String($gzipBytes))
        $encryptedHex = Get-SmAesCbcHex -data $gzipB64Bytes -keyText $priId

        $body = ([ordered]@{
            appId        = 'default'
            compress     = 2
            data         = $encryptedHex
            encode       = 5
            ep           = $ep
            organization = $Script:SmOrganization
            os           = 'web'
        }) | ConvertTo-Json -Compress -Depth 3

        Write-Log "POST $($Script:SmDeviceUrl)" 'REQUEST'
        $webResp = Invoke-WebRequest -Uri $Script:SmDeviceUrl -Method POST -Body $body -ContentType 'application/json' -UseBasicParsing -TimeoutSec 30 -ErrorAction Stop
        $parsed  = ConvertFrom-SklandResponse -Response $webResp
        $resp    = $parsed.Json
        $lvl     = if ($resp.code -eq 1100) { 'OK' } else { 'WARN' }
        Show-ApiResponse -UrlOrPath $Script:SmDeviceUrl -StatusCode ([int]$webResp.StatusCode) -ApiCode $resp.code -Content $parsed.Text -Level $lvl -MaxBodyLength 600
        if ($resp.code -ne 1100) {
            Write-Log "DID: Shumei error code=$($resp.code), msg=$($resp.message)" 'WARN'
            return $null
        }
        return 'B' + $resp.detail.deviceId
    } catch {
        Write-Log "DID: generation failed: $($_.Exception.Message)" 'WARN'
        return $null
    }
}

# ---------------------------------------------------------------------
# Auth Flow
# ---------------------------------------------------------------------
function Get-TokenByPhonePassword {
    param([string]$PhoneNumber, [string]$PasswordText)
    $body    = ([ordered]@{ phone = $PhoneNumber; password = $PasswordText }) | ConvertTo-Json -Compress
    $headers = @{ 'x-devicetype'='1'; 'x-osver'='15'; 'x-devicemodel'='ABR-AL80'; 'x-deviceid'='57aa906fdeb4b32b00798813ce40499c' }
    $url     = $Script:AsBase + '/user/auth/v1/token_by_phone_password'

    Write-Log "POST $url" 'REQUEST'
    try {
        $resp   = Invoke-WebRequest -Uri $url -Method POST -Headers $headers -Body ([System.Text.Encoding]::UTF8.GetBytes($body)) -ContentType 'application/json' -UserAgent $Script:UaMobile -UseBasicParsing -WebSession $Script:WebSession -TimeoutSec 30 -ErrorAction Stop
        $parsed = ConvertFrom-SklandResponse -Response $resp
        Write-SklandApiResult -Response $resp -Json $parsed.Json -RawText $parsed.Text -Path '/user/auth/v1/token_by_phone_password'
        if ($parsed.Json.status -ne 0) { throw "Login failed: $($parsed.Json.msg)" }
        return $parsed.Json.data.token
    } catch {
        $errInfo = Read-HttpErrorResponse -Exception $_.Exception
        if ($errInfo.StatusCode -gt 0) {
            $apiCode = if ($errInfo.Json -and $null -ne $errInfo.Json.status) { [int]$errInfo.Json.status } else { $null }
            Show-ApiResponse -UrlOrPath $url -StatusCode $errInfo.StatusCode -ApiCode $apiCode -Content $errInfo.Body -Level 'ERROR' -MaxBodyLength 600
            if ($errInfo.Json -and $errInfo.Json.msg) { throw "Login failed: $($errInfo.Json.msg)" }
        }
        throw
    }
}

function Get-BasicInfo {
    param([string]$Token)
    $url     = $Script:AsBase + '/user/info/v1/basic?token=' + [System.Uri]::EscapeDataString($Token)
    $safeUrl = $Script:AsBase + '/user/info/v1/basic?token=' + (Format-MaskedSecret -Text $Token)
    $headers = @{ 'x-devicetype'='1'; 'x-osver'='15'; 'x-devicemodel'='ABR-AL80'; 'x-deviceid'='57aa906fdeb4b32b00798813ce40499c' }

    Write-Log "GET $safeUrl" 'REQUEST'
    $resp   = Invoke-WebRequest -Uri $url -Method GET -Headers $headers -UserAgent $Script:UaMobile -UseBasicParsing -WebSession $Script:WebSession -TimeoutSec 30 -ErrorAction Stop
    $parsed = ConvertFrom-SklandResponse -Response $resp
    Write-SklandApiResult -Response $resp -Json $parsed.Json -RawText $parsed.Text -Path '/user/info/v1/basic'
    if ($parsed.Json.status -ne 0) { throw "Basic info failed: $($parsed.Json.msg)" }
    return $parsed.Json.data
}

function Invoke-OAuthGrant {
    param([string]$Token)
    $body    = ([ordered]@{ token = $Token; appCode = $Script:AppCode; type = 0 }) | ConvertTo-Json -Compress
    $headers = @{ 'x-devicetype'='1'; 'x-osver'='15'; 'x-devicemodel'='ABR-AL80'; 'x-deviceid'='57aa906fdeb4b32b00798813ce40499c' }
    $url     = $Script:AsBase + '/user/oauth2/v2/grant'

    Write-Log "POST $url" 'REQUEST'
    $resp   = Invoke-WebRequest -Uri $url -Method POST -Headers $headers -Body ([System.Text.Encoding]::UTF8.GetBytes($body)) -ContentType 'application/json' -UserAgent $Script:UaMobile -UseBasicParsing -WebSession $Script:WebSession -TimeoutSec 30 -ErrorAction Stop
    $parsed = ConvertFrom-SklandResponse -Response $resp
    Write-SklandApiResult -Response $resp -Json $parsed.Json -RawText $parsed.Text -Path '/user/oauth2/v2/grant'
    if ($parsed.Json.status -ne 0) { throw "OAuth grant failed: $($parsed.Json.msg)" }
    return $parsed.Json.data
}

function Invoke-GenerateCredByCode {
    param([string]$Code)
    $body    = ([ordered]@{ kind = 1; code = $Code }) | ConvertTo-Json -Compress
    $headers = @{
        'dId'              = $Script:Did
        'User-Agent'       = $Script:UaSkland
        'X-Requested-With' = 'com.hypergryph.skland'
    }
    $url = $Script:ZonaiBase + '/web/v1/user/auth/generate_cred_by_code'

    Write-Log "POST $url" 'REQUEST'
    try {
        $resp   = Invoke-WebRequest -Uri $url -Method POST -Headers $headers -Body ([System.Text.Encoding]::UTF8.GetBytes($body)) -ContentType 'application/json; charset=UTF-8' -UseBasicParsing -WebSession $Script:WebSession -TimeoutSec 30 -ErrorAction Stop
        $parsed = ConvertFrom-SklandResponse -Response $resp
        Write-SklandApiResult -Response $resp -Json $parsed.Json -RawText $parsed.Text -Path '/web/v1/user/auth/generate_cred_by_code'
        if ($parsed.Json.code -ne 0) { throw "Cred exchange failed: $($parsed.Json.message)" }
        return $parsed.Json.data
    } catch {
        $errInfo = Read-HttpErrorResponse -Exception $_.Exception
        if ($errInfo.StatusCode -gt 0) {
            $apiCode = if ($errInfo.Json -and $null -ne $errInfo.Json.code) { [int]$errInfo.Json.code } else { $null }
            Show-ApiResponse -UrlOrPath $url -StatusCode $errInfo.StatusCode -ApiCode $apiCode -Content $errInfo.Body -Level 'ERROR' -MaxBodyLength 600
        }
        throw
    }
}

# ---------------------------------------------------------------------
# Signed API Client
# ---------------------------------------------------------------------
function Invoke-SklandSignedApi {
    param(
        [Parameter(Mandatory = $true)][string]$Method,
        [Parameter(Mandatory = $true)][string]$Path,
        [AllowNull()][AllowEmptyString()]$Query = $null,
        [AllowNull()][AllowEmptyString()][string]$Body = $null,
        [string]$ContentType = 'application/json; charset=UTF-8',
        [hashtable]$ExtraHeaders = $null,
        [string]$ExtraInfo = '',
        [switch]$Silent
    )
    if ($Method -eq 'GET') {
        if ($null -eq $Query)          { $url = $Script:ZonaiBase + $Path;                $bodyForSign = '' }
        elseif ([string]$Query -eq '') { $url = $Script:ZonaiBase + $Path + '?';          $bodyForSign = '' }
        else                           { $url = $Script:ZonaiBase + $Path + '?' + $Query; $bodyForSign = [string]$Query }
    } else {
        $url = $Script:ZonaiBase + $Path
        $bodyForSign = if ($null -eq $Body) { '' } else { $Body }
    }

    $reqLine = "$Method $url"
    if (-not $Silent) { Write-Log $reqLine 'REQUEST' }

    $ts      = [string]([DateTimeOffset]::UtcNow.ToUnixTimeSeconds() - 2)
    $hJson   = '{"platform":"' + $Script:Platform + '","timestamp":"' + $ts + '","dId":"' + $Script:Did + '","vName":"' + $Script:HmacVName + '"}'
    $payload = $Path + $bodyForSign + $ts + $hJson
    $sign    = Get-SklandSign -SignToken $Script:SignToken -Payload $payload

    $headers = @{
        'cred'             = $Script:Cred
        'platform'         = $Script:Platform
        'dId'              = $Script:Did
        'timestamp'        = $ts
        'vName'            = $Script:HmacVName
        'sign'             = $sign
        'User-Agent'       = $Script:UaSkland
        'X-Requested-With' = 'com.hypergryph.skland'
    }
    if ($ExtraHeaders) {
        foreach ($k in $ExtraHeaders.Keys) { $headers[$k] = $ExtraHeaders[$k] }
    }

    $params = @{
        Uri             = $url
        Method          = $Method
        Headers         = $headers
        UseBasicParsing = $true
        WebSession      = $Script:WebSession
        TimeoutSec      = 30
        ErrorAction     = 'Stop'
    }
    if ($Method -ne 'GET') {
        $params['Body'] = [System.Text.Encoding]::UTF8.GetBytes($bodyForSign)
        $params['ContentType'] = $ContentType
    }

    try {
        $resp    = Invoke-WebRequest @params
        $parsed  = ConvertFrom-SklandResponse -Response $resp
        $json    = $parsed.Json
        $apiCode = if ($null -ne $json.code) { [int]$json.code } else { 0 }

        if ($Silent -and $apiCode -ne 0) {
            Write-Log $reqLine 'REQUEST'
            Write-SklandApiResult -Response $resp -Json $json -RawText $parsed.Text -Path $Path -ExtraInfo $ExtraInfo
        } elseif (-not $Silent) {
            Write-SklandApiResult -Response $resp -Json $json -RawText $parsed.Text -Path $Path -ExtraInfo $ExtraInfo
        }
        return $json
    } catch {
        if ($Silent) { Write-Log $reqLine 'REQUEST' }
        $errInfo = Read-HttpErrorResponse -Exception $_.Exception
        $apiCode = if ($errInfo.Json -and $null -ne $errInfo.Json.code) { [int]$errInfo.Json.code } else { $null }
        $level   = if ($apiCode -eq 10001) { 'WARN' } else { 'ERROR' }

        if ($errInfo.StatusCode -gt 0) {
            Show-ApiResponse -UrlOrPath $Path -StatusCode $errInfo.StatusCode -ApiCode $apiCode -Content $errInfo.Body -ExtraInfo $ExtraInfo -Level $level -MaxBodyLength 600
        } else {
            Write-Log "$Path -> $($_.Exception.Message)" 'ERROR'
        }

        $ex = New-Object System.Exception ($_.Exception.Message)
        $ex.Data['StatusCode'] = $errInfo.StatusCode
        $ex.Data['Body']       = $errInfo.Body
        $ex.Data['Json']       = $errInfo.Json
        throw $ex
    }
}

# ---------------------------------------------------------------------
# Business Endpoints
# ---------------------------------------------------------------------
function Get-SklandUserConfig {
    return Invoke-SklandSignedApi -Method GET -Path '/api/v1/user/config' -Query $null
}

function Get-SklandGameCateMap {
    $map = @{}
    try {
        $resp = Invoke-SklandSignedApi -Method GET -Path '/api/v1/game' -Query $null
        foreach ($entry in @($resp.data.list)) {
            $gid = [int]$entry.game.gameId
            $rec = @($entry.cates) | Where-Object { $_.name -eq '推荐' } | Select-Object -First 1
            if ($rec) { $map[$gid] = [int]$rec.id }
        }
    } catch {
        Write-Log "Boards: failed to fetch cate map: $($_.Exception.Message)" 'WARN'
    }
    return $map
}

function Get-SklandBindings {
    return Invoke-SklandSignedApi -Method GET -Path '/api/v1/game/player/binding' -Query ''
}

function Invoke-EndfieldGameCheckin {
    param([string]$Uid, [string]$RoleId, [string]$ServerId)
    $body = ([ordered]@{
        uid      = $Uid
        gameId   = 3
        roleId   = $RoleId
        serverId = $ServerId
    }) | ConvertTo-Json -Compress
    try {
        $resp = Invoke-SklandSignedApi -Method POST -Path '/api/v1/game/endfield/attendance' -Body $body
        return @{ Status='OK'; Code=$resp.code; Message=$resp.message; Data=$resp.data; Already=($resp.code -eq 10001) }
    } catch {
        $statusCode = if ($_.Exception.Data['StatusCode']) { [int]$_.Exception.Data['StatusCode'] } else { 0 }
        $errJson    = $_.Exception.Data['Json']
        $apiCode    = if ($errJson -and $null -ne $errJson.code) { [int]$errJson.code } else { $null }
        $apiMsg     = if ($errJson -and $errJson.message) { [string]$errJson.message } else { $_.Exception.Message }

        if ($apiCode -eq 10001) {
            return @{ Status='OK'; Code=10001; Message=$apiMsg; Data=$null; Already=$true }
        }
        return @{ Status='ERROR'; Code=$statusCode; ApiCode=$apiCode; Message=$apiMsg; Already=$false }
    }
}

function Get-SklandScoreIsCheckin {
    return Invoke-SklandSignedApi -Method GET -Path '/api/v1/score/ischeckin' -Query $null
}

function Invoke-SklandScoreCheckin {
    param([int]$GameId)
    $body = ([ordered]@{ gameId = $GameId }) | ConvertTo-Json -Compress
    try {
        $resp = Invoke-SklandSignedApi -Method POST -Path '/api/v1/score/checkin' -Body $body -ExtraInfo "gameId=$GameId"
        return @{ Status='OK'; Code=$resp.code; Message=$resp.message; Already=($resp.code -eq 10001) }
    } catch {
        $statusCode = if ($_.Exception.Data['StatusCode']) { [int]$_.Exception.Data['StatusCode'] } else { 0 }
        $errJson    = $_.Exception.Data['Json']
        $apiCode    = if ($errJson -and $null -ne $errJson.code) { [int]$errJson.code } else { $null }
        $apiMsg     = if ($errJson -and $errJson.message) { [string]$errJson.message } else { $_.Exception.Message }

        if ($apiCode -eq 10001) {
            return @{ Status='OK'; Code=10001; Message=$apiMsg; Already=$true }
        }
        return @{ Status='ERROR'; Code=$statusCode; ApiCode=$apiCode; Message=$apiMsg; Already=$false }
    }
}

function Invoke-SklandScoreShare {
    param([int]$GameId)
    $body = ([ordered]@{ gameId = $GameId }) | ConvertTo-Json -Compress
    try {
        $resp = Invoke-SklandSignedApi -Method POST -Path '/api/v1/score/share' -Body $body -ExtraInfo "gameId=$GameId"
        return @{ Status='OK'; Code=$resp.code; Message=$resp.message }
    } catch {
        $statusCode = if ($_.Exception.Data['StatusCode']) { [int]$_.Exception.Data['StatusCode'] } else { 0 }
        return @{ Status='ERROR'; Code=$statusCode; Message=$_.Exception.Message }
    }
}

function Get-SklandScoreTasks {
    return Invoke-SklandSignedApi -Method GET -Path '/api/v1/score/tasks' -Query ''
}

function Get-SklandDailyTask {
    param([int]$GameId, [switch]$Silent)
    return Invoke-SklandSignedApi -Method GET -Path '/api/v1/score/daily-task' -Query "gameId=$GameId" -ExtraInfo "gameId=$GameId" -Silent:$Silent
}

function Get-TaskDefByName {
    param($TaskDefList, [string]$Name)
    return @($TaskDefList) | Where-Object { $_.name -eq $Name } | Select-Object -First 1
}

function Get-TaskCountById {
    param($TaskResp, [int]$TaskId)
    $item = @($TaskResp.data.list) | Where-Object { [int]$_.id -eq $TaskId } | Select-Object -First 1
    if ($null -eq $item) { return 0 }
    return [int]$item.count
}

function Get-SklandRecommendItems {
    param([int]$GameId, [int]$CateId, [int]$PageSize = 20)
    $listId = [guid]::NewGuid().ToString()
    $query  = "gameId=$GameId&cateId=$CateId&sortType=1&pageToken=&pageSize=$PageSize&list_id=$listId"
    return Invoke-SklandSignedApi -Method GET -Path '/api/v1/rec/index' -Query $query -ExtraInfo "gameId=$GameId cateId=$CateId" -Silent
}

function Invoke-SklandGetItemDetail {
    param([string]$ItemId)
    return Invoke-SklandSignedApi -Method GET -Path '/api/v1/item' -Query "id=$ItemId&teenager=0" -ExtraInfo "item=$ItemId" -Silent
}

function Invoke-SklandLikeItem {
    param([string]$ItemId)
    $body = ([ordered]@{ itemId = $ItemId }) | ConvertTo-Json -Compress
    return Invoke-SklandSignedApi -Method POST -Path '/api/v1/action/item/like' -Body $body -ExtraInfo "item=$ItemId" -Silent
}

function Invoke-SklandCancelLikeItem {
    param([string]$ItemId)
    $body = ([ordered]@{ itemId = $ItemId }) | ConvertTo-Json -Compress
    return Invoke-SklandSignedApi -Method POST -Path '/api/v1/action/item/cancel-like' -Body $body -ExtraInfo "item=$ItemId" -Silent
}

# ---------------------------------------------------------------------
# Main Flow
# ---------------------------------------------------------------------
function Invoke-MainFlow {
    $startTime = [DateTime]::UtcNow
    Write-ScriptBanner -Title 'Skyland Daily Tasks'

    $boardGameIds = @()
    $cateMap      = @{}
    $isCheckinMap = @{}
    $roleInfoMap  = @{}
    $boardResults = @{}
    $hasError     = $false

    # 1. Credentials & Cache
    $store = Read-JsonStore -Path $Script:StoreFile
    $creds = Get-SklandCredentials -Path $Script:StoreFile -Store $store -PhoneOverride $Phone -PasswordOverride $Password
    Write-Log ("Creds: account " + (Format-MaskedPhone -PhoneNumber $creds.Phone)) 'OK'

    $today          = Get-BeijingDateString
    $checkinRewards = Prune-DailyCacheHashtable -Cache $store['checkinRewards'] -Today $today

    # 2. Shumei DID
    Write-Host ''
    Write-Log 'DID: requesting Shumei device ID...' 'INFO'
    $Script:Did = Get-SklandDeviceId
    if (-not $Script:Did) { throw 'Failed to generate Shumei device ID.' }
    Write-Log ('DID: ready (' + (Format-MaskedSecret -Text $Script:Did -PrefixLen 8 -SuffixLen 6) + ')') 'OK'

    # 3. 4-Step Auth
    Write-Host ''
    Write-Log 'Auth 1/4: phone/password -> token' 'INFO'
    try {
        $loginToken = Get-TokenByPhonePassword -PhoneNumber $creds.Phone -PasswordText $creds.Password
    } catch {
        if (Test-CredentialErrorMessage -Message $_.Exception.Message) {
            $store.Remove('password')
            $null = Save-JsonStore -Path $Script:StoreFile -Store $store -PriorityKeys @('phone', 'password', 'checkinRewards')
            Write-Log 'Creds: auth rejected, cleared stored password.' 'WARN'
        }
        throw
    }
    Write-Log ('Auth 1/4: token=' + (Format-MaskedSecret -Text $loginToken)) 'OK'

    Write-Log 'Auth 2/4: verify basic info' 'INFO'
    $basic = Get-BasicInfo -Token $loginToken
    Write-Log "Auth 2/4: hgId=$($basic.hgId)" 'OK'

    Write-Log 'Auth 3/4: OAuth grant -> code' 'INFO'
    $grant = Invoke-OAuthGrant -Token $loginToken
    Write-Log "Auth 3/4: uid=$($grant.uid)" 'OK'

    Write-Log 'Auth 4/4: exchange code -> cred + signToken' 'INFO'
    $credInfo = Invoke-GenerateCredByCode -Code $grant.code
    $Script:Cred      = $credInfo.cred
    $Script:SignToken = $credInfo.token
    Write-Log ("Auth 4/4: userId=$($credInfo.userId) cred=" + (Format-MaskedSecret -Text $Script:Cred) + ' signToken=' + (Format-MaskedSecret -Text $Script:SignToken)) 'OK'

    # 4. Bindings
    Write-Host ''
    Write-Log 'Bind: querying game bindings...' 'INFO'
    $bindingResp = Get-SklandBindings
    $appCodeMap  = Get-SklandAppCodeToGameId
    foreach ($entry in @($bindingResp.data.list)) {
        $ac = [string]$entry.appCode
        if (-not $appCodeMap.ContainsKey($ac)) { continue }
        $gid = [int]$appCodeMap[$ac]
        $b0 = @($entry.bindingList) | Select-Object -First 1
        if ($null -eq $b0 -or $null -eq $b0.defaultRole) { continue }
        $dr = $b0.defaultRole
        $roleInfoMap[$gid] = @{
            Nickname = [string]$dr.nickname
            RoleId   = [string]$dr.roleId
            Uid      = [string]$b0.uid
            ServerId = [string]$dr.serverId
        }
    }
    foreach ($gid in $roleInfoMap.Keys) {
        $r = $roleInfoMap[$gid]
        Write-Log ("  - $(Get-SklandGameName -GameId $gid) ($($r.Nickname), UID:$($r.RoleId))") 'OK'
    }

    # 5. Subscribed Boards & Cates
    Write-Host ''
    Write-Log 'Boards: querying subscribed boards...' 'INFO'
    try {
        $userConfig = Get-SklandUserConfig
        if ($userConfig.code -eq 0 -and $userConfig.data.subscription.gameIds) {
            $boardGameIds = @($userConfig.data.subscription.gameIds | ForEach-Object { [int]$_ })
        }
    } catch {
        Write-Log "Boards: failed to fetch user config: $($_.Exception.Message)" 'WARN'
    }
    if ($boardGameIds.Count -eq 0) {
        Write-Log 'Boards: fallback to 明日方舟：终末地 (gameId=3)' 'WARN'
        $boardGameIds = @(3)
    }
    $boardDesc = ($boardGameIds | ForEach-Object { "$($_) ($(Get-SklandGameName -GameId $_))" }) -join ', '
    Write-Log "Boards: active ($($boardGameIds.Count)): $boardDesc" 'OK'

    $cateMap = Get-SklandGameCateMap
    foreach ($gid in $boardGameIds) {
        if (-not $cateMap.ContainsKey($gid)) {
            Write-Log "Boards: no recommend cateId for gameId=$gid; daily tasks skipped" 'WARN'
        }
    }

    # 6. Check-in Status & Task Definitions
    Write-Host ''
    Write-Log 'Checkin: querying board check-in status...' 'INFO'
    try {
        $isCheckin = Get-SklandScoreIsCheckin
        foreach ($row in @($isCheckin.data.list)) {
            $isCheckinMap[[int]$row.gameId] = ([int]$row.checked -eq 1)
        }
    } catch {
        Write-Log "Checkin: status query failed: $($_.Exception.Message)" 'WARN'
    }

    $allTaskDefs = @{}
    try {
        $scoreTasks = Get-SklandScoreTasks
        if ($scoreTasks.code -eq 0) {
            foreach ($entry in @($scoreTasks.data.list)) {
                $allTaskDefs[[int]$entry.gameId] = @($entry.tasks)
            }
        }
    } catch {
        Write-Log "Tasks: task definitions query failed: $($_.Exception.Message)" 'WARN'
    }

    # 7. Per-Board Loop
    $boardIdx = 0
    foreach ($gid in $boardGameIds) {
        $boardIdx++
        $boardName = Get-SklandGameName -GameId $gid
        $cateId    = if ($cateMap.ContainsKey($gid)) { $cateMap[$gid] } else { $null }

        Write-Host ''
        Write-Log "--- [$boardIdx/$($boardGameIds.Count)] $boardName (gameId=$gid) ---" 'INFO'

        $aStatus = 'N/A'
        $bStatus = 'pending'
        $browseBefore = 0; $browseAfter = 0
        $likeBefore   = 0; $likeAfter   = 0
        $shareBefore  = 0; $shareAfter  = 0
        $cancelLikeCount = 0
        $browseDone = 'N/A'; $likeDone = 'N/A'; $shareDone = 'N/A'

        # Board score check-in
        if ($EnableScoreCheckin) {
            $alreadyChecked = $isCheckinMap.ContainsKey([int]$gid) -and $isCheckinMap[[int]$gid]
            if ($alreadyChecked) {
                Write-Log '  Board check-in : already done' 'SKIP'
                $bStatus = 'already'
            } else {
                $checkinB = Invoke-SklandScoreCheckin -GameId $gid
                if ($checkinB.Status -eq 'OK') {
                    if ($checkinB.Already) {
                        Write-Log '  Board check-in : already done' 'SKIP'
                        $bStatus = 'already'
                    } else {
                        Write-Log '  Board check-in : OK' 'OK'
                        $bStatus = 'OK'
                    }
                } else {
                    Write-Log "  Board check-in : FAIL code=$($checkinB.Code) msg=$($checkinB.Message)" 'ERROR'
                    $bStatus  = 'FAIL'
                    $hasError = $true
                }
            }
        } else {
            Write-Log '  Board check-in : disabled' 'SKIP'
            $bStatus = 'disabled'
        }

        # Endfield game attendance
        if ($gid -eq 3) {
            if (-not $EnableGameCheckin) {
                Write-Log '  Game check-in  : disabled' 'SKIP'
                $aStatus = 'disabled'
            } elseif (-not $roleInfoMap.ContainsKey(3)) {
                Write-Log '  Game check-in  : no role bound' 'WARN'
                $aStatus = 'no binding'
            } else {
                $r3 = $roleInfoMap[3]
                $checkinA = Invoke-EndfieldGameCheckin -Uid $r3.Uid -RoleId $r3.RoleId -ServerId $r3.ServerId
                if ($checkinA.Status -eq 'OK') {
                    if ($checkinA.Already) {
                        $cachedAwards = Get-CachedCheckinAward -Rewards $checkinRewards -Today $today -GameId 3
                        $suffix = if ($cachedAwards.Count -gt 0) { ' (' + ($cachedAwards -join ', ') + ')' } else { '' }
                        Write-Log "  Game check-in  : already done$suffix" 'SKIP'
                        $aStatus = "already$suffix"
                    } else {
                        $awards = @()
                        if ($checkinA.Data -and $checkinA.Data.awardIds) {
                            foreach ($a in @($checkinA.Data.awardIds)) {
                                $aid = if ($a -is [string]) { [string]$a } elseif ($null -ne $a.id) { [string]$a.id } else { $null }
                                if (-not $aid) { continue }
                                $info = if ($checkinA.Data.resourceInfoMap) { $checkinA.Data.resourceInfoMap.$aid } else { $null }
                                if ($info -and $info.name) {
                                    $awards += (([string]$info.name).Trim() + ' x' + $info.count)
                                } else {
                                    $awards += "awardId=$aid"
                                }
                            }
                        }
                        $suffix = if ($awards.Count -gt 0) { ' (' + ($awards -join ', ') + ')' } else { '' }
                        Write-Log "  Game check-in  : OK$suffix" 'OK'
                        $aStatus = "OK$suffix"

                        if (-not $checkinRewards.ContainsKey($today) -or $checkinRewards[$today] -isnot [hashtable]) {
                            $checkinRewards[$today] = @{}
                        }
                        $checkinRewards[$today]['3'] = @($awards)
                        Save-CheckinRewardCache -Path $Script:StoreFile -Store $store -Rewards $checkinRewards -Today $today
                    }
                } else {
                    Write-Log "  Game check-in  : FAIL code=$($checkinA.Code) msg=$($checkinA.Message)" 'ERROR'
                    $aStatus  = 'FAIL'
                    $hasError = $true
                }
            }
        } else {
            Write-Log '  Game check-in  : N/A' 'SKIP'
        }

        # Daily Tasks
        if ($null -eq $cateId) {
            Write-Log '  Daily tasks    : skipped (missing cateId)' 'WARN'
        } else {
            $taskDefList = if ($allTaskDefs.ContainsKey($gid)) { $allTaskDefs[$gid] } else { @() }
            $browseDef = Get-TaskDefByName -TaskDefList $taskDefList -Name '浏览内容'
            $likeDef   = Get-TaskDefByName -TaskDefList $taskDefList -Name '点赞'
            $shareDef  = Get-TaskDefByName -TaskDefList $taskDefList -Name '分享'

            if (-not $browseDef -and -not $likeDef -and -not $shareDef) {
                Write-Log '  Daily tasks    : none for this board' 'INFO'
            } else {
                try {
                    $taskBefore = Get-SklandDailyTask -GameId $gid
                    if ($browseDef) { $browseBefore = Get-TaskCountById -TaskResp $taskBefore -TaskId ([int]$browseDef.id) }
                    if ($likeDef)   { $likeBefore   = Get-TaskCountById -TaskResp $taskBefore -TaskId ([int]$likeDef.id) }
                    if ($shareDef)  { $shareBefore  = Get-TaskCountById -TaskResp $taskBefore -TaskId ([int]$shareDef.id) }
                } catch {
                    Write-Log "  Daily tasks    : initial query failed ($($_.Exception.Message))" 'WARN'
                }

                if ($EnableBrowse -and $browseDef) {
                    if ($browseBefore -lt [int]$browseDef.maxCount) {
                        $needBrowse = [int]$browseDef.maxCount - $browseBefore
                        try {
                            $rec = Get-SklandRecommendItems -GameId $gid -CateId $cateId -PageSize 20
                            $browseItems = @($rec.data.list) | Select-Object -First $needBrowse
                            $i = 0; $okCount = 0
                            if (-not $Script:CanOverwriteLine) {
                                Write-Log "  Browse         : start ($needBrowse needed)" 'INFO'
                            }
                            foreach ($it in $browseItems) {
                                $i++; $itemId = [string]$it.item.id
                                Write-InlineProgress "[INFO]   Browse         : $i/$needBrowse (item=$itemId)"
                                try {
                                    $detail = Invoke-SklandGetItemDetail -ItemId $itemId
                                    if ($detail.code -eq 0) { $okCount++ }
                                } catch { }
                                Start-Sleep -Milliseconds $RequestIntervalMs
                            }
                            $lvl = if ($okCount -eq $browseItems.Count) { 'OK' } else { 'WARN' }
                            Complete-InlineProgress "  Browse         : done ($okCount/$($browseItems.Count))" $lvl
                        } catch {
                            Write-Log "  Browse         : list failed ($($_.Exception.Message))" 'WARN'
                        }
                    } else {
                        Write-Log '  Browse         : already maxed' 'SKIP'
                    }
                }

                if ($EnableShare -and $shareDef) {
                    if ($shareBefore -lt [int]$shareDef.maxCount) {
                        try {
                            $shareResp = Invoke-SklandScoreShare -GameId $gid
                            if ($shareResp.Status -eq 'OK') {
                                Write-Log '  Share          : OK' 'OK'
                            } else {
                                Write-Log '  Share          : FAIL' 'WARN'
                            }
                        } catch {
                            Write-Log "  Share          : error ($($_.Exception.Message))" 'WARN'
                        }
                    } else {
                        Write-Log '  Share          : already maxed' 'SKIP'
                    }
                }

                if ($EnableLike -and $likeDef) {
                    if ($likeBefore -lt [int]$likeDef.maxCount) {
                        $needLike = [int]$likeDef.maxCount - $likeBefore
                        try {
                            $recLike = Get-SklandRecommendItems -GameId $gid -CateId $cateId -PageSize 20
                            $likeCandidates = @($recLike.data.list) | Where-Object { $_.itemRel.like -ne $true } | Select-Object -First $needLike
                            $i = 0; $likeOkCount = 0
                            if (-not $Script:CanOverwriteLine) {
                                Write-Log "  Like           : start ($needLike needed)" 'INFO'
                            }
                            foreach ($it in $likeCandidates) {
                                $i++; $itemId = [string]$it.item.id
                                Write-InlineProgress "[INFO]   Like           : $i/$needLike (item=$itemId)"

                                $likeOk = $false
                                try {
                                    $likeResp = Invoke-SklandLikeItem -ItemId $itemId
                                    if ($likeResp.code -eq 0) { $likeOk = $true; $likeOkCount++ }
                                } catch { }

                                if ($likeOk -and $EnableCancelLike) {
                                    Start-Sleep -Seconds $LikeCancelDelaySeconds
                                    try {
                                        $cancelResp = Invoke-SklandCancelLikeItem -ItemId $itemId
                                        if ($cancelResp.code -eq 0) { $cancelLikeCount++ }
                                    } catch { }
                                }
                                Start-Sleep -Milliseconds $RequestIntervalMs
                            }
                            $cancelText = if ($EnableCancelLike) { ", unliked $cancelLikeCount/$likeOkCount" } else { '' }
                            $lvl = if ($likeOkCount -eq $likeCandidates.Count) { 'OK' } else { 'WARN' }
                            Complete-InlineProgress "  Like           : done ($likeOkCount/$($likeCandidates.Count)$cancelText)" $lvl
                        } catch {
                            Write-Log "  Like           : list failed ($($_.Exception.Message))" 'WARN'
                        }
                    } else {
                        Write-Log '  Like           : already maxed' 'SKIP'
                    }
                }

                try {
                    $taskAfter = Get-SklandDailyTask -GameId $gid -Silent
                    if ($browseDef) { $browseAfter = Get-TaskCountById -TaskResp $taskAfter -TaskId ([int]$browseDef.id) }
                    if ($likeDef)   { $likeAfter   = Get-TaskCountById -TaskResp $taskAfter -TaskId ([int]$likeDef.id) }
                    if ($shareDef)  { $shareAfter  = Get-TaskCountById -TaskResp $taskAfter -TaskId ([int]$shareDef.id) }
                } catch { }

                if ($browseDef) { $browseDone = "$browseBefore -> $browseAfter / $($browseDef.maxCount)" }
                if ($likeDef)   { $likeDone   = "$likeBefore -> $likeAfter / $($likeDef.maxCount)" }
                if ($shareDef)  { $shareDone  = "$shareBefore -> $shareAfter / $($shareDef.maxCount)" }
            }
        }

        $boardResults[[int]$gid] = @{
            A      = $aStatus
            B      = $bStatus
            Browse = $browseDone
            Like   = $likeDone
            Share  = $shareDone
            Cancel = $cancelLikeCount
        }
    }

    # 8. Summary
    Write-SummaryHeader -Title '[SUMMARY] Skyland'
    foreach ($gid in $boardGameIds) {
        $r = $boardResults[[int]$gid]
        if (-not $r) { continue }
        $boardName = Get-SklandGameName -GameId $gid
        if ($roleInfoMap.ContainsKey([int]$gid)) {
            $ri = $roleInfoMap[[int]$gid]
            Write-Host "  - $boardName ($($ri.Nickname), UID:$($ri.RoleId))"
        } else {
            Write-Host "  - $boardName"
        }
        Write-Host "      Board  : $($r.B)"
        Write-Host "      Game   : $($r.A)"
        if ($r.Browse -ne 'N/A') { Write-Host "      Browse : $($r.Browse)" }
        if ($r.Like   -ne 'N/A') { Write-Host "      Like   : $($r.Like)" }
        if ($r.Share  -ne 'N/A') { Write-Host "      Share  : $($r.Share)" }
        if ($r.Cancel -gt 0)     { Write-Host "      Unlike : $($r.Cancel)" }
    }
    Write-SummaryFooter -StartTime $startTime -HasError $hasError

    if ($hasError) { exit 1 }
    exit 0
}

try {
    Invoke-MainFlow
} catch {
    Write-Log "Fatal: $($_.Exception.Message)" 'FATAL'
    Write-Log ($_.ScriptStackTrace) 'ERROR'
    exit 1
}