#Requires -Version 5.1
<#
.SYNOPSIS
    森空岛（多板区）每日任务自动完成 - 简洁调试版
.DESCRIPTION
    每个订阅板区按顺序完成：登岛检票 →（终末地）每日签到 → 每日任务
.NOTES
    凭据文件 skyland-tokens.json 结构：
      { "phone": "手机号", "password": "密码", "checkinRewards": { "日期": { "gameId": ["奖励"] } } }
#>

[CmdletBinding()]
param(
    [AllowNull()][string]$Phone,
    [AllowNull()][string]$Password,
    [bool]$EnableGameCheckin   = $true,
    [bool]$EnableScoreCheckin  = $true,
    [bool]$EnableShare         = $true,
    [bool]$EnableBrowse        = $true,
    [bool]$EnableLike          = $true,
    [bool]$EnableCancelLike    = $true,
    [int]$LikeCancelDelaySeconds = 2,
    [int]$RequestIntervalMs    = 800
)

[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
try { Add-Type -AssemblyName System.IO.Compression -ErrorAction Stop } catch { }

# 全局 Cookie 会话维持
$Script:WebSession = New-Object Microsoft.PowerShell.Commands.WebRequestSession

# Web 协议参数（Platform 3 免移动端天网 wtoken 校验）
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

$Script:CanOverwriteLine = $false
try { $Script:CanOverwriteLine = -not [Console]::IsOutputRedirected } catch { }
$Script:LineDirty = $false

$storeDir = if ($PSScriptRoot) { $PSScriptRoot } else { (Get-Location).Path }
$Script:StoreFile = Join-Path -Path $storeDir -ChildPath 'skyland-tokens.json'

# 板区名称映射
function Get-SklandGameName {
    param([int]$GameId)
    switch ($GameId) {
        1   { return '明日方舟' }
        2   { return '来自星尘' }
        3   { return '明日方舟：终末地' }
        4   { return '泡姆泡姆' }
        100 { return '纳斯特港' }
        101 { return '开拓芯' }
        default { return ('gameId=' + $GameId) }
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

function Clear-InlineProgressIfNeeded {
    if ($Script:LineDirty) {
        Write-Host ''
        $Script:LineDirty = $false
    }
}

function Write-InlineProgress {
    param([string]$Text)
    if ($Script:CanOverwriteLine) {
        $padded = $Text.PadRight(68)
        Write-Host -NoNewline ("`r" + $padded)
        $Script:LineDirty = $true
    }
}

function Complete-InlineProgress {
    param([string]$Message, [string]$Level = 'OK')
    $line = '[' + $Level + '] ' + $Message
    if ($Script:CanOverwriteLine -and $Script:LineDirty) {
        $padded = $line.PadRight(68)
        switch ($Level) {
            'ERROR' { Write-Host ("`r" + $padded) -ForegroundColor Red }
            'WARN'  { Write-Host ("`r" + $padded) -ForegroundColor Yellow }
            default { Write-Host ("`r" + $padded) }
        }
        $Script:LineDirty = $false
    } else {
        Write-Log $Message $Level
    }
}

function Write-Log {
    param([string]$Message, [string]$Level = 'INFO')
    Clear-InlineProgressIfNeeded
    $line = '[' + $Level + '] ' + $Message
    switch ($Level) {
        'ERROR' { Write-Host $line -ForegroundColor Red }
        'WARN'  { Write-Host $line -ForegroundColor Yellow }
        default { Write-Host $line }
    }
}

function Write-ApiResult {
    param(
        $Response,
        $Json,
        [Parameter(Mandatory = $true)][string]$Desc,
        [switch]$Quiet
    )
    $http = if ($Response) { $Response.StatusCode } else { '?' }
    $code = $null
    if ($null -ne $Json.code)       { $code = [int]$Json.code }
    elseif ($null -ne $Json.status) { $code = [int]$Json.status }
    $tag = if ($null -eq $code -or $code -eq 0) { 'OK' } else { 'ERROR' }
    Write-Log ($Desc + ' -> HTTP ' + $http + ' | API Code: ' + $code) $tag
    if ((-not $Quiet -or ($null -ne $code -and $code -ne 0)) -and $Response) {
        $text = if ($Response.Content -is [byte[]]) {
            [System.Text.Encoding]::UTF8.GetString($Response.Content)
        } else {
            [string]$Response.Content
        }
        if ($text.Length -gt 600) { $text = $text.Substring(0, 600) + '...' }
        Write-Host $text
    }
}

# 解析 HTTP 异常响应体与状态码
function Read-HttpErrorResponse {
    param($Exception)
    $result = @{
        StatusCode = 0
        Body       = ''
        Json       = $null
    }
    $resp = $Exception.Response
    if ($null -eq $resp) { return $result }
    try { $result.StatusCode = [int]$resp.StatusCode } catch { }
    try {
        $stream = $resp.GetResponseStream()
        if ($null -ne $stream) {
            if ($stream.CanSeek) { $stream.Position = 0 }
            $contentEncoding = ''
            try { $contentEncoding = [string]$resp.ContentEncoding } catch { }
            if ($contentEncoding -match 'gzip') {
                $gzipStream = New-Object System.IO.Compression.GZipStream($stream, [System.IO.Compression.CompressionMode]::Decompress)
                $reader = New-Object System.IO.StreamReader($gzipStream, [System.Text.Encoding]::UTF8)
            } elseif ($contentEncoding -match 'deflate') {
                $defStream = New-Object System.IO.Compression.DeflateStream($stream, [System.IO.Compression.CompressionMode]::Decompress)
                $reader = New-Object System.IO.StreamReader($defStream, [System.Text.Encoding]::UTF8)
            } else {
                $reader = New-Object System.IO.StreamReader($stream, [System.Text.Encoding]::UTF8)
            }
            $result.Body = $reader.ReadToEnd()
            $reader.Dispose()
        }
    } catch { }
    if (-not [string]::IsNullOrWhiteSpace($result.Body)) {
        try { $result.Json = ($result.Body | ConvertFrom-Json) } catch { }
    }
    return $result
}

# 凭据管理
function Read-CredentialStore {
    param([Parameter(Mandatory = $true)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return @{} }
    try {
        $raw = Get-Content -LiteralPath $Path -Raw -Encoding UTF8
        if ([string]::IsNullOrWhiteSpace($raw)) { return @{} }
        $obj = $raw | ConvertFrom-Json
        $store = @{}
        foreach ($p in $obj.PSObject.Properties) { $store[$p.Name] = $p.Value }
        return $store
    } catch {
        Write-Log ('[凭据] 读取失败: ' + $_.Exception.Message) 'WARN'
        return @{}
    }
}

function Save-CredentialStore {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][hashtable]$Store
    )
    try {
        $Store | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $Path -Encoding UTF8
    } catch {
        Write-Log ('[凭据] 保存失败: ' + $_.Exception.Message) 'WARN'
    }
}

function ConvertTo-CheckinRewardsHashtable {
    param($Rewards)
    $result = @{}
    if ($null -eq $Rewards) { return $result }
    $entries = @()
    if ($Rewards -is [System.Collections.IDictionary]) {
        foreach ($k in $Rewards.Keys) { $entries += @{ Key = [string]$k; Value = $Rewards[$k] } }
    } else {
        foreach ($p in $Rewards.PSObject.Properties) { $entries += @{ Key = [string]$p.Name; Value = $p.Value } }
    }
    foreach ($e in $entries) {
        $dayHash = @{}
        $day = $e.Value
        if ($day -is [System.Collections.IDictionary]) {
            foreach ($g in $day.Keys) { $dayHash[[string]$g] = @($day[$g]) }
        } elseif ($null -ne $day) {
            foreach ($gp in $day.PSObject.Properties) { $dayHash[[string]$gp.Name] = @($gp.Value) }
        }
        $result[$e.Key] = $dayHash
    }
    return $result
}

function Get-CachedCheckinAward {
    param([hashtable]$Rewards, [string]$Today, [int]$GameId)
    if ($null -eq $Rewards -or -not $Rewards.ContainsKey($Today)) { return @() }
    $day = $Rewards[$Today]
    if ($null -eq $day -or -not $day.ContainsKey([string]$GameId)) { return @() }
    return @($day[[string]$GameId])
}

function Save-CheckinRewardCache {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][hashtable]$Store,
        [Parameter(Mandatory = $true)][hashtable]$Rewards,
        [Parameter(Mandatory = $true)][string]$Today
    )
    foreach ($k in @($Rewards.Keys)) {
        if ($k -ne $Today) { $Rewards.Remove($k) }
    }
    $Store['checkinRewards'] = $Rewards
    Save-CredentialStore -Path $Path -Store $Store
}

function Get-SklandCredentials {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][hashtable]$Store,
        [AllowNull()][string]$PhoneOverride,
        [AllowNull()][string]$PasswordOverride
    )

    $phone    = if (-not [string]::IsNullOrWhiteSpace($PhoneOverride))    { $PhoneOverride }    else { [string]$Store['phone'] }
    $password = if (-not [string]::IsNullOrWhiteSpace($PasswordOverride)) { $PasswordOverride } else { [string]$Store['password'] }

    $missing = @()
    if ([string]::IsNullOrWhiteSpace($phone))    { $missing += 'phone' }
    if ([string]::IsNullOrWhiteSpace($password)) { $missing += 'password' }

    if ($missing.Count -gt 0) {
        Write-Log ('[凭据] ' + $Path + ' 缺少: ' + ($missing -join ', ')) 'WARN'
        if (-not ([Environment]::UserInteractive -and $Host.Name -ne 'ServerRemoteHost')) {
            throw ('缺少凭据: ' + ($missing -join ', ') + '。请手动创建 ' + $Path)
        }
        Write-Host ''
        Write-Host '  交互输入凭据，保存后下次不再询问。直接回车可中止。'
        if ([string]::IsNullOrWhiteSpace($phone)) {
            $phone = Read-Host '  phone    (鹰角通行证手机号)'
        }
        if ([string]::IsNullOrWhiteSpace($password)) {
            $sec = Read-Host '  password (登录密码)' -AsSecureString
            $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($sec)
            try   { $password = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr) }
            finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr) }
        }
        if ([string]::IsNullOrWhiteSpace($phone) -or [string]::IsNullOrWhiteSpace($password)) {
            throw '已中止: 凭据未提供。'
        }
    }

    $changed = $false
    if ([string]$Store['phone']    -ne $phone)    { $Store['phone']    = $phone;    $changed = $true }
    if ([string]$Store['password'] -ne $password) { $Store['password'] = $password; $changed = $true }
    if ($changed) {
        Save-CredentialStore -Path $Path -Store $Store
        Write-Log ('[凭据] 已保存到 ' + $Path) 'OK'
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

function Format-MaskedPhone {
    param([string]$PhoneNumber)
    if ([string]::IsNullOrWhiteSpace($PhoneNumber) -or $PhoneNumber.Length -lt 7) { return $PhoneNumber }
    return $PhoneNumber.Substring(0, 3) + '****' + $PhoneNumber.Substring($PhoneNumber.Length - 4)
}

# 加密原语
function Get-HmacSha256Hex {
    param([string]$Key, [string]$Message)
    $hmac = New-Object System.Security.Cryptography.HMACSHA256
    try {
        $hmac.Key = [System.Text.Encoding]::UTF8.GetBytes($Key)
        $hash = $hmac.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($Message))
        return (($hash | ForEach-Object { $_.ToString('x2') }) -join '')
    } finally { $hmac.Dispose() }
}

function Get-Md5Hex {
    param([string]$Text)
    $md5 = [System.Security.Cryptography.MD5]::Create()
    try {
        $hash = $md5.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($Text))
        return (($hash | ForEach-Object { $_.ToString('x2') }) -join '')
    } finally { $md5.Dispose() }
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

# ==================== 数美 Web 端设备指纹动态生成 ====================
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
    if ($modBytes.Length -gt 1 -and $modBytes[0] -eq 0) {
        $modBytes = $modBytes[1..($modBytes.Length - 1)]
    }
    $expBytes = $expInt.Value
    if ($expBytes.Length -gt 1 -and $expBytes[0] -eq 0) {
        $expBytes = $expBytes[1..($expBytes.Length - 1)]
    }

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
        $enc    = $des.CreateEncryptor()
        $cipher = $enc.TransformFinalBlock($padded, 0, $padded.Length)
        return [Convert]::ToBase64String($cipher)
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
    $gzip  = New-Object System.IO.Compression.GZipStream($ms, [System.IO.Compression.CompressionLevel]::Optimal, $true)
    try { $gzip.Write($bytes, 0, $bytes.Length) } finally { $gzip.Dispose() }
    $gzipBytes = $ms.ToArray()
    if ($gzipBytes.Length -gt 9) { $gzipBytes[9] = 0x00 }
    return $gzipBytes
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
        $enc    = $aes.CreateEncryptor()
        $cipher = $enc.TransformFinalBlock($padded, 0, $padded.Length)
        return ConvertTo-HexString $cipher
    } finally { $aes.Dispose() }
}

function Get-Smid {
    $t    = [DateTime]::Now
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
            $epBytes = $rsa.Encrypt($uidBytes, [bool]$false)
            $ep      = [Convert]::ToBase64String($epBytes)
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

        $desTarget['tn'] = Get-Md5Hex -Text (Get-SmTn -obj $desTarget)

        $obfuscated   = ConvertTo-SmObfuscated -obj $desTarget
        $gzipBytes    = Get-SmGzipBytes -obj $obfuscated
        $gzipB64Bytes = [System.Text.Encoding]::ASCII.GetBytes([Convert]::ToBase64String($gzipBytes))
        $encryptedHex = Get-SmAesCbcHex -data $gzipB64Bytes -keyText $priId

        $body = @{
            appId        = 'default'
            compress     = 2
            data         = $encryptedHex
            encode       = 5
            ep           = $ep
            organization = $Script:SmOrganization
            os           = 'web'
        } | ConvertTo-Json -Compress -Depth 3

        $resp = Invoke-RestMethod -Uri $Script:SmDeviceUrl -Method POST -Body $body -ContentType 'application/json' -TimeoutSec 30
        if ($resp.code -ne 1100) {
            Write-Log ("[DID] 数美服务端返回异常: code={0}, message={1}" -f $resp.code, $resp.message) 'WARN'
            return $null
        }
        return 'B' + $resp.detail.deviceId
    } catch {
        Write-Log ("[DID] 生成异常: {0}" -f $_.Exception.Message) 'WARN'
        return $null
    }
}

function ConvertFrom-SklandResponse {
    param($Response)
    if ($Response.Content -is [byte[]]) {
        $text = [System.Text.Encoding]::UTF8.GetString($Response.Content)
    } else {
        $bytes = [System.Text.Encoding]::GetEncoding('iso-8859-1').GetBytes([string]$Response.Content)
        $text  = [System.Text.Encoding]::UTF8.GetString($bytes)
    }
    try { return ($text | ConvertFrom-Json) }
    catch {
        $preview = $text.Substring(0, [Math]::Min(200, $text.Length))
        Write-Log ('响应非 JSON: ' + $preview) 'ERROR'
        throw
    }
}

# 登录
function Get-TokenByPhonePassword {
    param([string]$PhoneNumber, [string]$PasswordText)
    $body = '{"phone":"' + $PhoneNumber + '","password":"' + $PasswordText + '"}'
    $headers = @{ 'x-devicetype'='1'; 'x-osver'='15'; 'x-devicemodel'='ABR-AL80'; 'x-deviceid'='57aa906fdeb4b32b00798813ce40499c' }
    $url = $Script:AsBase + '/user/auth/v1/token_by_phone_password'

    Write-Log ('POST ' + $url) 'REQUEST'
    $resp = Invoke-WebRequest -Uri $url -Method POST -Headers $headers -Body $body -ContentType 'application/json' -UserAgent $Script:UaMobile -UseBasicParsing -WebSession $Script:WebSession -TimeoutSec 30
    $json = ConvertFrom-SklandResponse -Response $resp
    Write-ApiResult -Response $resp -Json $json -Desc '/user/auth/v1/token_by_phone_password' -Quiet
    if ($json.status -ne 0) { throw ('登录失败: ' + $json.msg) }
    return $json.data.token
}

function Get-BasicInfo {
    param([string]$Token)
    $url = $Script:AsBase + '/user/info/v1/basic?token=' + [System.Uri]::EscapeDataString($Token)
    $headers = @{ 'x-devicetype'='1'; 'x-osver'='15'; 'x-devicemodel'='ABR-AL80'; 'x-deviceid'='57aa906fdeb4b32b00798813ce40499c' }

    Write-Log ('GET ' + $url) 'REQUEST'
    $resp = Invoke-WebRequest -Uri $url -Method GET -Headers $headers -UserAgent $Script:UaMobile -UseBasicParsing -WebSession $Script:WebSession -TimeoutSec 30
    $json = ConvertFrom-SklandResponse -Response $resp
    Write-ApiResult -Response $resp -Json $json -Desc '/user/info/v1/basic' -Quiet
    if ($json.status -ne 0) { throw ('basic 失败: ' + $json.msg) }
    return $json.data
}

function Invoke-OAuthGrant {
    param([string]$Token)
    $body = '{"token":"' + $Token + '","appCode":"' + $Script:AppCode + '","type":0}'
    $headers = @{ 'x-devicetype'='1'; 'x-osver'='15'; 'x-devicemodel'='ABR-AL80'; 'x-deviceid'='57aa906fdeb4b32b00798813ce40499c' }
    $url = $Script:AsBase + '/user/oauth2/v2/grant'

    Write-Log ('POST ' + $url) 'REQUEST'
    $resp = Invoke-WebRequest -Uri $url -Method POST -Headers $headers -Body $body -ContentType 'application/json' -UserAgent $Script:UaMobile -UseBasicParsing -WebSession $Script:WebSession -TimeoutSec 30
    $json = ConvertFrom-SklandResponse -Response $resp
    Write-ApiResult -Response $resp -Json $json -Desc '/user/oauth2/v2/grant' -Quiet
    if ($json.status -ne 0) { throw ('grant 失败: ' + $json.msg) }
    return $json.data
}

function Invoke-GenerateCredByCode {
    param([string]$Code)
    $body = '{"kind":1,"code":"' + $Code + '"}'
    $headers = @{
        'dId'              = $Script:Did
        'User-Agent'       = $Script:UaSkland
        'X-Requested-With' = 'com.hypergryph.skland'
    }
    $url = $Script:ZonaiBase + '/web/v1/user/auth/generate_cred_by_code'

    Write-Log ('POST ' + $url) 'REQUEST'
    try {
        $resp = Invoke-WebRequest -Uri $url -Method POST -Headers $headers -Body $body -ContentType 'application/json; charset=UTF-8' -UseBasicParsing -WebSession $Script:WebSession -TimeoutSec 30
        $json = ConvertFrom-SklandResponse -Response $resp
        Write-ApiResult -Response $resp -Json $json -Desc '/web/v1/user/auth/generate_cred_by_code' -Quiet
        if ($json.code -ne 0) { throw ('generate_cred 失败: ' + $json.message) }
        return $json.data
    } catch {
        $errInfo = Read-HttpErrorResponse -Exception $_.Exception
        if ($errInfo.StatusCode -gt 0) {
            Write-Log ('/web/v1/user/auth/generate_cred_by_code -> HTTP ' + $errInfo.StatusCode) 'ERROR'
            if (-not [string]::IsNullOrWhiteSpace($errInfo.Body)) { Write-Host $errInfo.Body }
        }
        throw
    }
}

# 签名请求函数（支持 -Silent 批量静默，失败时自动补全请求与简洁响应输出）
function Invoke-SklandSignedApi {
    param(
        [Parameter(Mandatory = $true)][string]$Method,
        [Parameter(Mandatory = $true)][string]$Path,
        [AllowNull()][AllowEmptyString()]$Query = $null,
        [AllowNull()][AllowEmptyString()][string]$Body = $null,
        [string]$ContentType = 'application/json; charset=UTF-8',
        [hashtable]$ExtraHeaders = $null,
        [string]$Description = '',
        [switch]$Quiet,
        [switch]$Silent
    )
    if ($Method -eq 'GET') {
        if ($null -eq $Query)          { $url = $Script:ZonaiBase + $Path;                 $bodyForSign = '' }
        elseif ([string]$Query -eq '') { $url = $Script:ZonaiBase + $Path + '?';           $bodyForSign = '' }
        else                           { $url = $Script:ZonaiBase + $Path + '?' + $Query;  $bodyForSign = [string]$Query }
    } else {
        $url = $Script:ZonaiBase + $Path
        $bodyForSign = if ($null -eq $Body) { '' } else { $Body }
    }

    $reqLine  = $Method + ' ' + $url
    $descText = if ($Description) { $Path + ' ' + $Description } else { $Path }

    if (-not $Silent) {
        Write-Log $reqLine 'REQUEST'
    }

    $ts = [string]([DateTimeOffset]::UtcNow.ToUnixTimeSeconds() - 2)
    $hJson = '{"platform":"' + $Script:Platform + '","timestamp":"' + $ts + '","dId":"' + $Script:Did + '","vName":"' + $Script:HmacVName + '"}'
    $payload = $Path + $bodyForSign + $ts + $hJson
    $sign = Get-SklandSign -SignToken $Script:SignToken -Payload $payload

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
    }
    if ($Method -ne 'GET') {
        $params['Body'] = [System.Text.Encoding]::UTF8.GetBytes($bodyForSign)
        $params['ContentType'] = $ContentType
    }

    try {
        $resp = Invoke-WebRequest @params
        $json = ConvertFrom-SklandResponse -Response $resp
        $apiCode = if ($null -ne $json.code) { [int]$json.code } else { 0 }

        if ($Silent -and $apiCode -ne 0) {
            Write-Log $reqLine 'REQUEST'
            Write-ApiResult -Response $resp -Json $json -Desc $descText
        } elseif (-not $Silent) {
            Write-ApiResult -Response $resp -Json $json -Desc $descText -Quiet:$Quiet
        }
        return $json
    } catch {
        if ($Silent) {
            Write-Log $reqLine 'REQUEST'
        }
        $errInfo  = Read-HttpErrorResponse -Exception $_.Exception
        $apiCode  = if ($errInfo.Json -and $null -ne $errInfo.Json.code) { [int]$errInfo.Json.code } else { $null }
        $codeText = if ($null -ne $apiCode) { $apiCode } else { 'N/A' }
        $level    = if ($apiCode -eq 10001) { 'WARN' } else { 'ERROR' }

        Write-Log ($descText + ' -> HTTP ' + $errInfo.StatusCode + ' | API Code: ' + $codeText) $level
        if (-not [string]::IsNullOrWhiteSpace($errInfo.Body)) {
            $bodyPreview = if ($errInfo.Body.Length -gt 600) { $errInfo.Body.Substring(0, 600) + '...' } else { $errInfo.Body }
            Write-Host $bodyPreview
        } else {
            Write-Host $_.Exception.Message
        }

        $ex = New-Object System.Exception ($_.Exception.Message)
        $ex.Data['StatusCode'] = $errInfo.StatusCode
        $ex.Data['Body']       = $errInfo.Body
        $ex.Data['Json']       = $errInfo.Json
        throw $ex
    }
}

# 业务接口
function Get-SklandUserConfig {
    return Invoke-SklandSignedApi -Method GET -Path '/api/v1/user/config' -Query $null -Description 'user config' -Quiet
}

function Get-SklandGameCateMap {
    $map = @{}
    try {
        $resp = Invoke-SklandSignedApi -Method GET -Path '/api/v1/game' -Query $null -Description 'game list' -Quiet
        foreach ($entry in @($resp.data.list)) {
            $gid = [int]$entry.game.gameId
            $cates = @($entry.cates)
            $rec = $cates | Where-Object { $_.name -eq '推荐' } | Select-Object -First 1
            if ($rec) { $map[$gid] = [int]$rec.id }
        }
    } catch {
        Write-Log ('[板区] 获取 cate 映射失败: ' + $_.Exception.Message) 'WARN'
    }
    return $map
}

function Get-SklandBindings {
    return Invoke-SklandSignedApi -Method GET -Path '/api/v1/game/player/binding' -Query '' -Description 'bindings' -Quiet
}

function Invoke-EndfieldGameCheckin {
    param([string]$Uid, [string]$RoleId, [string]$ServerId)
    $body = '{"uid": "' + $Uid + '","gameId": 3,"roleId": "' + $RoleId + '","serverId": "' + $ServerId + '"}'
    try {
        $resp = Invoke-SklandSignedApi -Method POST -Path '/api/v1/game/endfield/attendance' -Body $body -Description 'attendance'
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
    return Invoke-SklandSignedApi -Method GET -Path '/api/v1/score/ischeckin' -Query $null -Description 'ischeckin' -Quiet
}

function Invoke-SklandScoreCheckin {
    param([int]$GameId)
    $body = '{"gameId":' + $GameId + '}'
    try {
        $resp = Invoke-SklandSignedApi -Method POST -Path '/api/v1/score/checkin' -Body $body -Description ('gameId=' + $GameId)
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
    $body = '{"gameId":' + $GameId + '}'
    try {
        $resp = Invoke-SklandSignedApi -Method POST -Path '/api/v1/score/share' -Body $body -Description ('gameId=' + $GameId)
        return @{ Status='OK'; Code=$resp.code; Message=$resp.message }
    } catch {
        $statusCode = if ($_.Exception.Data['StatusCode']) { [int]$_.Exception.Data['StatusCode'] } else { 0 }
        return @{ Status='ERROR'; Code=$statusCode; Message=$_.Exception.Message }
    }
}

function Get-SklandScoreTasks {
    return Invoke-SklandSignedApi -Method GET -Path '/api/v1/score/tasks' -Query '' -Description 'score tasks' -Quiet
}

function Get-SklandDailyTask {
    param([int]$GameId, [switch]$Silent)
    return Invoke-SklandSignedApi -Method GET -Path '/api/v1/score/daily-task' -Query ('gameId=' + $GameId) -Description ('daily-task gameId=' + $GameId) -Quiet -Silent:$Silent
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
    $query = 'gameId=' + $GameId + '&cateId=' + $CateId + '&sortType=1&pageToken=&pageSize=' + $PageSize + '&list_id=' + $listId
    return Invoke-SklandSignedApi -Method GET -Path '/api/v1/rec/index' -Query $query -Description ('gameId=' + $GameId + ' cateId=' + $CateId) -Quiet -Silent
}

function Invoke-SklandGetItemDetail {
    param([string]$ItemId)
    return Invoke-SklandSignedApi -Method GET -Path '/api/v1/item' -Query ('id=' + $ItemId + '&teenager=0') -Description ('item=' + $ItemId) -Silent
}

function Invoke-SklandLikeItem {
    param([string]$ItemId)
    return Invoke-SklandSignedApi -Method POST -Path '/api/v1/action/item/like' -Body ('{"itemId":"' + $ItemId + '"}') -Description ('item=' + $ItemId) -Silent
}

function Invoke-SklandCancelLikeItem {
    param([string]$ItemId)
    return Invoke-SklandSignedApi -Method POST -Path '/api/v1/action/item/cancel-like' -Body ('{"itemId":"' + $ItemId + '"}') -Description ('item=' + $ItemId) -Silent
}

# 主流程
function Invoke-MainFlow {
    Write-Log '=== 森空岛每日任务开始 ===' 'INFO'

    $boardGameIds = @()
    $cateMap      = @{}
    $isCheckinMap = @{}
    $roleInfoMap  = @{}
    $boardResults = @{}

    # 1. 凭据
    Write-Log ('读取凭据文件 ' + $Script:StoreFile) 'INFO'
    $store = Read-CredentialStore -Path $Script:StoreFile
    try {
        $creds = Get-SklandCredentials -Path $Script:StoreFile -Store $store -PhoneOverride $Phone -PasswordOverride $Password
    } catch {
        Write-Log ('[凭据] ' + $_.Exception.Message) 'ERROR'
        throw
    }
    Write-Log ('[凭据] phone=' + (Format-MaskedPhone -PhoneNumber $creds.Phone)) 'OK'
    Write-Host ''

    $today = (Get-Date).ToString('yyyy-MM-dd')
    $checkinRewards = ConvertTo-CheckinRewardsHashtable -Rewards $store['checkinRewards']

    # 2. 动态生成数美 Web 设备 ID
    Write-Log '[DID] 正在向数美请求动态 Web 设备 ID...' 'INFO'
    $Script:Did = Get-SklandDeviceId
    if (-not $Script:Did) {
        throw '生成设备指纹失败，请检查网络连接！'
    }
    Write-Log ('[DID] 生成成功: ' + $Script:Did) 'OK'
    Write-Host ''

    # 3. 登录
    Write-Log '[登录 1/4] 手机号密码换 token' 'INFO'
    try {
        $loginToken = Get-TokenByPhonePassword -PhoneNumber $creds.Phone -PasswordText $creds.Password
    } catch {
        if (Test-CredentialErrorMessage -Message $_.Exception.Message) {
            $store.Remove('password')
            Save-CredentialStore -Path $Script:StoreFile -Store $store
            Write-Log '[凭据] 登录被拒，已清除 password' 'WARN'
        }
        throw
    }
    Write-Log ('[登录 1/4] token=' + $loginToken.Substring(0, [Math]::Min(8, $loginToken.Length)) + '...') 'OK'
    Write-Host ''

    Write-Log '[登录 2/4] 验证用户信息' 'INFO'
    $basic = Get-BasicInfo -Token $loginToken
    Write-Log ('[登录 2/4] hgId=' + [string]$basic.hgId) 'OK'
    Write-Host ''

    Write-Log '[登录 3/4] oauth grant 换 code' 'INFO'
    $grant = Invoke-OAuthGrant -Token $loginToken
    Write-Log ('[登录 3/4] uid=' + $grant.uid) 'OK'
    Write-Host ''

    Write-Log '[登录 4/4] code 换 cred + signToken (Web 协议)' 'INFO'
    $credInfo = Invoke-GenerateCredByCode -Code $grant.code
    $Script:Cred = $credInfo.cred
    $Script:SignToken = $credInfo.token
    Write-Log ('[登录 4/4] cred=' + $Script:Cred + ' userId=' + $credInfo.userId + ' signToken=' + $Script:SignToken.Substring(0, [Math]::Min(8, $Script:SignToken.Length)) + '...') 'OK'
    Write-Host ''

    # 4. 角色绑定
    Write-Log '[绑定] 查询游戏角色' 'INFO'
    $bindingResp = Get-SklandBindings
    $appCodeMap = Get-SklandAppCodeToGameId
    foreach ($entry in @($bindingResp.data.list)) {
        $ac = [string]$entry.appCode
        if (-not $appCodeMap.ContainsKey($ac)) { continue }
        $gid = [int]$appCodeMap[$ac]
        $b0 = @($entry.bindingList) | Select-Object -First 1
        if ($null -eq $b0) { continue }
        $dr = $b0.defaultRole
        if ($null -eq $dr) { continue }
        $roleInfoMap[$gid] = @{
            Nickname = [string]$dr.nickname
            RoleId   = [string]$dr.roleId
            Uid      = [string]$b0.uid
            ServerId = [string]$dr.serverId
        }
    }
    foreach ($gid in $roleInfoMap.Keys) {
        $r = $roleInfoMap[$gid]
        Write-Log ('  - ' + (Get-SklandGameName -GameId $gid) + ' (' + $r.Nickname + ', UID:' + $r.RoleId + ')') 'OK'
    }
    Write-Host ''

    # 5. 板区列表
    Write-Log '[板区] 查询订阅板区列表' 'INFO'
    try {
        $userConfig = Get-SklandUserConfig
        if ($userConfig.code -eq 0 -and $userConfig.data -and $userConfig.data.subscription -and $userConfig.data.subscription.gameIds) {
            $boardGameIds = @($userConfig.data.subscription.gameIds | ForEach-Object { [int]$_ })
        }
    } catch {
        Write-Log ('[板区] 读取失败: ' + $_.Exception.Message) 'WARN'
    }
    if ($boardGameIds.Count -eq 0) {
        Write-Log '[板区] 无法读取订阅列表，回退为仅终末地 (gameId=3)' 'WARN'
        $boardGameIds = @(3)
    }
    $boardDesc = ($boardGameIds | ForEach-Object { 'gameId=' + $_ + ' (' + (Get-SklandGameName -GameId $_) + ')' }) -join ', '
    Write-Log ('[板区] 共 ' + $boardGameIds.Count + ' 个: ' + $boardDesc) 'OK'

    # 6. 推荐 cate 映射
    Write-Log '[板区] 获取各板区推荐 cateId' 'INFO'
    $cateMap = Get-SklandGameCateMap
    foreach ($gid in $boardGameIds) {
        if ($cateMap.ContainsKey($gid)) {
            Write-Log ('  - gameId=' + $gid + ' ' + (Get-SklandGameName -GameId $gid) + '  cateId=' + $cateMap[$gid]) 'INFO'
        } else {
            Write-Log ('  - gameId=' + $gid + ' ' + (Get-SklandGameName -GameId $gid) + '  未找到推荐 cateId，每日任务将跳过') 'WARN'
        }
    }
    Write-Host ''

    # 7. 各板区签到状态
    Write-Log '[登岛检票] 查询各板区今日签到状态' 'INFO'
    try {
        $isCheckin = Get-SklandScoreIsCheckin
        foreach ($row in @($isCheckin.data.list)) {
            $isCheckinMap[[int]$row.gameId] = ([int]$row.checked -eq 1)
        }
        foreach ($gid in $boardGameIds) {
            $name = Get-SklandGameName -GameId $gid
            $checked = if ($isCheckinMap.ContainsKey([int]$gid)) { $isCheckinMap[[int]$gid] } else { $false }
            $status  = if ($checked) { '已签' } else { '未签' }
            Write-Log ('  - gameId=' + $gid + ' ' + $name + '  ' + $status) 'INFO'
        }
    } catch {
        Write-Log ('[登岛检票] 查询状态失败: ' + $_.Exception.Message) 'WARN'
    }
    Write-Host ''

    # 8. 任务定义
    $allTaskDefs = @{}
    try {
        $scoreTasks = Get-SklandScoreTasks
        if ($scoreTasks.code -eq 0) {
            foreach ($entry in @($scoreTasks.data.list)) {
                $gid = [int]$entry.gameId
                $allTaskDefs[$gid] = @($entry.tasks)
            }
        }
    } catch {
        Write-Log ('[任务] 查询任务定义失败: ' + $_.Exception.Message) 'WARN'
    }

    # 9. 板区循环
    $boardIdx = 0
    foreach ($gid in $boardGameIds) {
        $boardIdx++
        $boardName = Get-SklandGameName -GameId $gid
        $cateId = if ($cateMap.ContainsKey($gid)) { $cateMap[$gid] } else { $null }

        Write-Log ('[板区 ' + $boardIdx + '/' + $boardGameIds.Count + '] ' + $boardName + ' (gameId=' + $gid + ')') 'INFO'

        $aStatus = 'N/A'
        $bStatus = 'pending'
        $browseBefore = 0; $browseAfter = 0
        $likeBefore   = 0; $likeAfter   = 0
        $shareBefore  = 0; $shareAfter  = 0
        $cancelLikeCount = 0
        $browseDone = 'N/A'; $likeDone = 'N/A'; $shareDone = 'N/A'

        # 登岛检票
        if ($EnableScoreCheckin) {
            $alreadyChecked = $isCheckinMap.ContainsKey([int]$gid) -and $isCheckinMap[[int]$gid]
            if ($alreadyChecked) {
                Write-Log '  登岛检票       : 今日已签，跳过' 'OK'
                $bStatus = '今日已签'
            } else {
                $checkinB = Invoke-SklandScoreCheckin -GameId $gid
                switch ($checkinB.Status) {
                    'OK' {
                        if ($checkinB.Already) {
                            Write-Log '  登岛检票       : 今日已签' 'OK'
                            $bStatus = '今日已签'
                        } else {
                            Write-Log '  登岛检票       : 成功' 'OK'
                            $bStatus = '成功'
                        }
                    }
                    default {
                        Write-Log ('  登岛检票       : 失败 code=' + $checkinB.Code + ' msg=' + $checkinB.Message) 'ERROR'
                        $bStatus = '失败'
                    }
                }
            }
        } else {
            Write-Log '  登岛检票       : 已关闭' 'WARN'
            $bStatus = '已关闭'
        }

        # 每日签到（仅终末地）
        if ($gid -eq 3) {
            if (-not $EnableGameCheckin) {
                Write-Log '  每日签到       : 已关闭' 'WARN'
                $aStatus = '已关闭'
            } elseif (-not $roleInfoMap.ContainsKey(3)) {
                Write-Log '  每日签到       : 未找到终末地角色绑定，跳过' 'WARN'
                $aStatus = '无绑定'
            } else {
                $r3 = $roleInfoMap[3]
                $checkinA = Invoke-EndfieldGameCheckin -Uid $r3.Uid -RoleId $r3.RoleId -ServerId $r3.ServerId
                switch ($checkinA.Status) {
                    'OK' {
                        if ($checkinA.Already) {
                            $cachedAwards = Get-CachedCheckinAward -Rewards $checkinRewards -Today $today -GameId 3
                            $cachedSuffix = if ($cachedAwards -and $cachedAwards.Count -gt 0) { '（' + ($cachedAwards -join '，') + '）' } else { '' }
                            Write-Log ('  每日签到       : 今日已签' + $cachedSuffix) 'OK'
                            $aStatus = '今日已签' + $cachedSuffix
                        } else {
                            $awards = @()
                            if ($checkinA.Data -and $checkinA.Data.awardIds) {
                                foreach ($a in @($checkinA.Data.awardIds)) {
                                    $aid = $null
                                    if ($a -is [string]) { $aid = [string]$a }
                                    elseif ($null -ne $a.id) { $aid = [string]$a.id }
                                    if (-not $aid) { continue }
                                    $info = $null
                                    if ($checkinA.Data.resourceInfoMap) { $info = $checkinA.Data.resourceInfoMap.$aid }
                                    if ($info -and $info.name) {
                                        $awards += (([string]$info.name).Trim() + ' x' + $info.count)
                                    } else {
                                        $awards += ('awardId=' + $aid)
                                    }
                                }
                            }
                            $awardSuffix = if ($awards.Count -gt 0) { '（' + ($awards -join '，') + '）' } else { '' }
                            Write-Log ('  每日签到       : 成功' + $awardSuffix) 'OK'
                            $aStatus = '成功' + $awardSuffix

                            if (-not $checkinRewards.ContainsKey($today)) { $checkinRewards[$today] = @{} }
                            $checkinRewards[$today]['3'] = @($awards)
                            Save-CheckinRewardCache -Path $Script:StoreFile -Store $store -Rewards $checkinRewards -Today $today
                        }
                    }
                    default {
                        Write-Log ('  每日签到       : 失败 code=' + $checkinA.Code + ' msg=' + $checkinA.Message) 'ERROR'
                        $aStatus = '失败'
                    }
                }
            }
        } else {
            Write-Log '  每日签到       : 该板区无每日签到，跳过' 'INFO'
            $aStatus = 'N/A'
        }

        # 每日任务
        if ($null -eq $cateId) {
            Write-Log '  每日任务       : 缺少推荐 cateId，跳过' 'WARN'
        } else {
            $taskDefList = if ($allTaskDefs.ContainsKey($gid)) { $allTaskDefs[$gid] } else { @() }
            $browseDef = Get-TaskDefByName -TaskDefList $taskDefList -Name '浏览内容'
            $likeDef   = Get-TaskDefByName -TaskDefList $taskDefList -Name '点赞'
            $shareDef  = Get-TaskDefByName -TaskDefList $taskDefList -Name '分享'

            if (-not $browseDef -and -not $likeDef -and -not $shareDef) {
                Write-Log '  每日任务       : 该板区无浏览/点赞/分享任务' 'INFO'
            } else {
                try {
                    $taskBefore = Get-SklandDailyTask -GameId $gid -Silent
                    if ($browseDef) { $browseBefore = Get-TaskCountById -TaskResp $taskBefore -TaskId ([int]$browseDef.id) }
                    if ($likeDef)   { $likeBefore   = Get-TaskCountById -TaskResp $taskBefore -TaskId ([int]$likeDef.id) }
                    if ($shareDef)  { $shareBefore  = Get-TaskCountById -TaskResp $taskBefore -TaskId ([int]$shareDef.id) }
                } catch {
                    Write-Log ('  每日任务       : 初始进度查询失败 ' + $_.Exception.Message) 'WARN'
                }

                # 浏览（单行动态进度，静默请求）
                if ($EnableBrowse -and $browseDef) {
                    if ($browseBefore -lt [int]$browseDef.maxCount) {
                        $needBrowse = [int]$browseDef.maxCount - $browseBefore
                        try {
                            $rec = Get-SklandRecommendItems -GameId $gid -CateId $cateId -PageSize 20
                            $browseItems = @($rec.data.list) | Select-Object -First $needBrowse
                            $i = 0; $okCount = 0
                            if (-not $Script:CanOverwriteLine) {
                                Write-Log ('  浏览           : 开始 (需 ' + $needBrowse + ' 篇)') 'INFO'
                            }
                            foreach ($it in $browseItems) {
                                $i++; $itemId = [string]$it.item.id
                                Write-InlineProgress ('[INFO]   浏览           : ' + $i + '/' + $needBrowse + ' (item=' + $itemId + ')')
                                try {
                                    $detail = Invoke-SklandGetItemDetail -ItemId $itemId
                                    if ($detail.code -eq 0) { $okCount++ }
                                } catch { }
                                Start-Sleep -Milliseconds $RequestIntervalMs
                            }
                            $lvl = if ($okCount -eq $browseItems.Count) { 'OK' } else { 'WARN' }
                            Complete-InlineProgress ('  浏览           : 完成 (' + $okCount + '/' + $browseItems.Count + ')') $lvl
                        } catch {
                            Write-Log ('  浏览           : 列表查询失败 ' + $_.Exception.Message) 'WARN'
                        }
                    } else {
                        Write-Log '  浏览           : 今日已满，跳过' 'OK'
                    }
                }

                # 分享
                if ($EnableShare -and $shareDef) {
                    if ($shareBefore -lt [int]$shareDef.maxCount) {
                        try {
                            $shareResp = Invoke-SklandScoreShare -GameId $gid
                            if ($shareResp.Status -eq 'OK') {
                                Write-Log '  分享           : 成功' 'OK'
                            } else {
                                Write-Log '  分享           : 失败' 'WARN'
                            }
                        } catch {
                            Write-Log ('  分享           : 异常 ' + $_.Exception.Message) 'WARN'
                        }
                    } else {
                        Write-Log '  分享           : 今日已满，跳过' 'OK'
                    }
                }

                # 点赞 + 取消点赞（单行动态进度，静默请求，异常时中断刷新打印详情）
                if ($EnableLike -and $likeDef) {
                    if ($likeBefore -lt [int]$likeDef.maxCount) {
                        $needLike = [int]$likeDef.maxCount - $likeBefore
                        try {
                            $recLike = Get-SklandRecommendItems -GameId $gid -CateId $cateId -PageSize 20
                            $likeCandidates = @($recLike.data.list) | Where-Object { $_.itemRel.like -ne $true } | Select-Object -First $needLike
                            $i = 0; $likeOkCount = 0
                            if (-not $Script:CanOverwriteLine) {
                                $tip = if ($EnableCancelLike) { '，含自动取消' } else { '' }
                                Write-Log ('  点赞           : 开始 (需 ' + $needLike + ' 个' + $tip + ')') 'INFO'
                            }
                            foreach ($it in $likeCandidates) {
                                $i++; $itemId = [string]$it.item.id
                                Write-InlineProgress ('[INFO]   点赞           : ' + $i + '/' + $needLike + ' (item=' + $itemId + ')')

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
                            $cancelText = if ($EnableCancelLike) { '，取消 ' + $cancelLikeCount + '/' + $likeOkCount } else { '' }
                            $lvl = if ($likeOkCount -eq $likeCandidates.Count) { 'OK' } else { 'WARN' }
                            Complete-InlineProgress ('  点赞           : 完成 (' + $likeOkCount + '/' + $likeCandidates.Count + $cancelText + ')') $lvl
                        } catch {
                            Write-Log ('  点赞           : 列表查询失败 ' + $_.Exception.Message) 'WARN'
                        }
                    } else {
                        Write-Log '  点赞           : 今日已满，跳过' 'OK'
                    }
                }

                # 最终进度
                try {
                    $taskAfter = Get-SklandDailyTask -GameId $gid -Silent
                    if ($browseDef) { $browseAfter = Get-TaskCountById -TaskResp $taskAfter -TaskId ([int]$browseDef.id) }
                    if ($likeDef)   { $likeAfter   = Get-TaskCountById -TaskResp $taskAfter -TaskId ([int]$likeDef.id) }
                    if ($shareDef)  { $shareAfter  = Get-TaskCountById -TaskResp $taskAfter -TaskId ([int]$shareDef.id) }
                } catch { }

                if ($browseDef) { $browseDone = $browseBefore.ToString() + ' -> ' + $browseAfter.ToString() + ' (' + $browseDef.maxCount + ')' }
                if ($likeDef)   { $likeDone   = $likeBefore.ToString() + ' -> ' + $likeAfter.ToString() + ' (' + $likeDef.maxCount + ')' }
                if ($shareDef)  { $shareDone  = $shareBefore.ToString() + ' -> ' + $shareAfter.ToString() + ' (' + $shareDef.maxCount + ')' }
            }
        }

        $boardResults[[int]$gid] = @{
            A = $aStatus
            B = $bStatus
            Browse = $browseDone
            Like   = $likeDone
            Share  = $shareDone
            Cancel = $cancelLikeCount
        }

        Write-Host ''
    }

    # 10. SUMMARY
    Write-Log '=== SUMMARY ===' 'INFO'
    foreach ($gid in $boardGameIds) {
        $r = $boardResults[[int]$gid]
        if (-not $r) { continue }
        $boardName = Get-SklandGameName -GameId $gid

        if ($roleInfoMap.ContainsKey([int]$gid)) {
            $ri = $roleInfoMap[[int]$gid]
            Write-Log ('  - ' + $boardName + ' (' + $ri.Nickname + ', UID:' + $ri.RoleId + ')') 'INFO'
        } else {
            Write-Log ('  - ' + $boardName) 'INFO'
        }

        Write-Log ('      登岛检票       : ' + $r.B) 'INFO'
        Write-Log ('      每日签到       : ' + $r.A) 'INFO'
        if ($r.Browse -ne 'N/A') { Write-Log ('      浏览           : ' + $r.Browse) 'INFO' }
        if ($r.Like   -ne 'N/A') { Write-Log ('      点赞           : ' + $r.Like)   'INFO' }
        if ($r.Share  -ne 'N/A') { Write-Log ('      分享           : ' + $r.Share)  'INFO' }
        if ($r.Cancel -gt 0)     { Write-Log ('      取消点赞       : ' + $r.Cancel + ' 个') 'INFO' }
    }

    Write-Log '脚本执行完成。' 'DONE'
}

# 执行
try {
    Invoke-MainFlow
} catch {
    Write-Log ('主流程异常: ' + $_.Exception.Message) 'ERROR'
    Write-Log ($_.ScriptStackTrace) 'ERROR'
    try { [Console]::Out.Flush() } catch { }
    Start-Sleep -Milliseconds 300
    exit 1
}