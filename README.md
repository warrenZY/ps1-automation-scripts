# 自动化每日签到脚本集合

基于 **Windows PowerShell 5.1** 的多平台每日签到与日常任务自动化脚本集合，采用“公共基础库 + 独立任务脚本”结构，所有敏感凭据均通过 **Windows DPAPI** 加密保存在同级目录的 JSON 文件中。

---

## 一、脚本功能介绍

| 文件名 | 类型 | 主要功能 |
| :--- | :--- | :--- |
| **`shared\Common.ps1`** | 公共基础库 | 封装 TLS 1.2 初始化、北京时间计算、统一日志与截断 JSON 响应输出、PS 5.1 UTF-8 响应/异常体解析、Windows DPAPI 本地加解密、原子化 JSON 读写与按日缓存清理。 |
| **`gf2-bbs.ps1`** | 少前2社区 | 登录少女前线2社区（支持 Token 缓存与 HTTP 401/403 自动重登恢复）、每日签到、浏览/点赞（自动取消还原）/分享任务、按心愿单兑换道具，以及今日积分收支统计。 |
| **`skyland.ps1`** | 森空岛 | 动态生成数美 Web 设备指纹、完成鹰角四步认证；自动遍历订阅板区，按序完成登岛检票、终末地游戏签到以及浏览/分享/点赞（自动取消还原）每日任务。 |
| **`tieba.ps1`** | 百度贴吧 | 读取加密存储的 `BDUSS` Cookie 获取 `tbs`，优先执行一键签到（`msign`）；若触发限流则拉取关注列表并逐吧签到，跳过 `160002` 已签与 `340006` 异常目录贴吧。 |
| **`yisuyun.ps1`** | 一速云 | 支持自定义节点与可用节点缓存探测、账号登录、自动发现主/子账户并切换签到领取流量（跳过 `普通` 套餐），同步剩余流量并在结束后切回主账户。 |
| **`run-script.ps1`** | 可选启动器 | **仓库未直接提供，可按需在本地任意位置自建**（代码见下文）。用于一键顺序执行目标目录下所有 `*.ps1` 脚本并保存运行日志。 |

---

## 二、目录结构

```text
仓库脚本目录\
├── shared\
│   └── Common.ps1                 # 公共库（亦支持直接放同级目录或上级 shared\）
├── gf2-bbs.ps1                    # + gf2-tokens.json
├── skyland.ps1                    # + skyland-tokens.json
├── tieba.ps1                      # + tieba-tokens.json
├── yisuyun.ps1                    # + yisuyun-tokens.json
└── logs\                          # 使用启动器后自动生成的日志目录

任意位置（如桌面，可选自建）\
└── run-script.ps1                 # 总启动器（代码见第四节）
```

---

## 三、JSON 数据格式说明

各脚本会在**自身所在目录**读写对应的 `*-tokens.json`。所有密码、Token 与 Cookie 字段在落盘时均自动加密为 `dpapi:...` 格式（仅限当前 Windows 用户在本机解密）。若存在旧版明文 JSON，首次运行时会自动迁移加密，无需手动修改。

### 1. `gf2-tokens.json`（`gf2-bbs.ps1`）

```json
{
  "gf2-account": "13800138000",
  "gf2-password": "dpapi:<Base64密文>",
  "bbs_community": {
    "token": "dpapi:<Base64密文>",
    "saved_at": "2026-11-29T11:33:51.0000000+08:00",
    "daily_cache": {
      "2026-11-29": {
        "sign_in": {
          "exp": 10,
          "item_name": "萨狄斯金",
          "item_count": 500,
          "score": 40,
          "signed_at": "2026-11-29 07:50:37"
        }
      }
    }
  }
}
```
* `daily_cache` 仅保留当天首次签到返回的奖励信息，跨日自动清理旧日期数据。

### 2. `skyland-tokens.json`（`skyland.ps1`）

```json
{
  "phone": "13800138000",
  "password": "dpapi:<Base64密文>",
  "checkinRewards": {
    "2026-11-29": {
      "3": [
        "折金票 x2000"
      ]
    }
  }
}
```
* `checkinRewards` 保存当天终末地首次签到获取的奖励列表，同日复跑返回 `10001` 时自动从缓存回显，跨日自动清理。

### 3. `tieba-tokens.json`（`tieba.ps1`）

```json
{
  "tieba_autosign": {
    "bduss": "dpapi:<Base64密文>",
    "saved_at": "2026-11-29T11:48:48.0000000+08:00",
    "daily_cache": {
      "2026-11-29": {
        "msign_used": false,
        "msign_info_cnt": 0,
        "signed_count": 31,
        "bonus_total": 124,
        "last_run_at": "2026-11-29 11:48:49"
      }
    }
  }
}
```
* `daily_cache` 仅记录当日签到计数与累计经验加成，跨日自动清理。

### 4. `yisuyun-tokens.json`（`yisuyun.ps1`）

```json
{
  "server": "https://www.yisuyun.sbs",
  "cached_server": "https://www.yisuyun.sbs",
  "account": "user@example.com",
  "password": "dpapi:<Base64密文>",
  "accounts": {
    "user@example.com": {
      "role": "primary",
      "type": "不限时",
      "status": "already",
      "message": "Already signed in today",
      "gained_traffic": "1490MB",
      "remaining_traffic": "1017.46GB",
      "last_check_in": "2026-11-29 11:34:05"
    }
  }
}
```
* `server` 为手动指定的节点（可选）；`cached_server` 为自动探测后缓存的最近可用节点；`accounts` 记录各主/子账户的最近签到状态与流量信息。

---

## 四、使用指南

### 1. 运行环境要求
* **操作系统**：Windows 10 / Windows 11（依赖 Windows DPAPI 与 .NET Framework 4.x）。
* **PowerShell 版本**：Windows PowerShell 5.1。
* **文件编码**：所有 `.ps1` 文件请保持 **UTF-8 with BOM（带签名 UTF-8）** 编码，避免中文字符串或路径解析异常。

### 2. 单独运行某个脚本
直接在 PowerShell 中运行需要的脚本即可（可只保留自己需要的脚本文件，无需全部使用）：
```powershell
powershell -ExecutionPolicy Bypass -File "D:\你的脚本目录\skyland.ps1"
```
**首次凭据初始化**：若对应 `*-tokens.json` 中尚无凭据，脚本会在交互终端引导输入账号、密码或 `BDUSS`，并自动通过 DPAPI 加密存盘；后续运行无需再输入。
* 贴吧 `BDUSS` 获取方式：浏览器登录 `https://tieba.baidu.com/` → 按 `F12` → `Application/存储` → `Cookies` → 复制 `BDUSS` 的值。

### 3. 可选：自建批量启动器（`run-script.ps1`）
如果你希望一键执行目录下的所有脚本并保留完整日志文件，可在桌面或任意位置新建 `run-script.ps1`（保存为 **UTF-8 with BOM**，并将 `$TargetDirs` 改为你的实际脚本目录）：

```powershell
#Requires -Version 5.1
<#
.SYNOPSIS
    Standalone launcher for automation scripts in target directories.
#>

[CmdletBinding()]
param(
    [string[]]$TargetDirs = @(
        'D:\Game\少女前线2网页活动脚本'
    ),
    [string]$LogDir = '',
    [switch]$NoPause
)

$selfPath    = $PSCommandPath
$launcherDir = if ($PSScriptRoot) { $PSScriptRoot } else { (Get-Location).Path }

if ([string]::IsNullOrWhiteSpace($LogDir)) {
    $firstValid = $TargetDirs | Where-Object { Test-Path -LiteralPath $_ -PathType Container } | Select-Object -First 1
    $baseLogDir = if ($firstValid) { $firstValid } else { $launcherDir }
    $LogDir     = Join-Path -Path $baseLogDir -ChildPath 'logs'
}
if (-not (Test-Path -LiteralPath $LogDir)) {
    $null = New-Item -ItemType Directory -Path $LogDir -Force
}

$logFile   = Join-Path -Path $LogDir -ChildPath ("run_{0:yyyyMMdd_HHmmss}.log" -f (Get-Date))
$utf8NoBom = New-Object System.Text.UTF8Encoding($false)
$logWriter = New-Object System.IO.StreamWriter($logFile, $false, $utf8NoBom)
$logWriter.AutoFlush = $true

function Write-RunnerLog {
    param(
        [AllowEmptyString()][string]$Message,
        [string]$Color = ''
    )
    if ([string]::IsNullOrWhiteSpace($Color)) {
        Write-Host $Message
    } else {
        Write-Host $Message -ForegroundColor $Color
    }
    $logWriter.WriteLine($Message)
}

function Test-ValidConsoleColor {
    param($ColorValue)
    if ($null -eq $ColorValue) { return $false }
    try {
        return [System.Enum]::IsDefined([System.ConsoleColor], [System.ConsoleColor]$ColorValue)
    } catch {
        return $false
    }
}

$prevBatchEnv = $env:AUTOSIGN_BATCH
$env:AUTOSIGN_BATCH = '1'
$results   = @()
$hasDirErr = $false

try {
    Write-RunnerLog "[INFO] Log file: $logFile" 'Gray'

    foreach ($dir in $TargetDirs) {
        if (-not (Test-Path -LiteralPath $dir -PathType Container)) {
            Write-RunnerLog "[ERROR] Directory not found: $dir" 'Red'
            $hasDirErr = $true
            continue
        }

        $scripts = @(Get-ChildItem -LiteralPath $dir -Filter '*.ps1' -File | Where-Object {
            $_.FullName -ne $selfPath -and
            $_.Name -ne 'Common.ps1' -and
            (-not $_.Name.StartsWith('_'))
        } | Sort-Object Name)

        if ($scripts.Count -eq 0) {
            Write-RunnerLog "[WARN] No runnable scripts in: $dir" 'Yellow'
            continue
        }

        Push-Location -LiteralPath $dir
        try {
            foreach ($sc in $scripts) {
                $sw = [System.Diagnostics.Stopwatch]::StartNew()
                Write-RunnerLog ''
                Write-RunnerLog '========================================'
                Write-RunnerLog "[RUN] $($sc.Name)" 'Cyan'
                Write-RunnerLog '========================================'
                Write-RunnerLog ''

                $global:LASTEXITCODE = 0
                $scriptOk = $true

                try {
                    & $sc.FullName *>&1 | ForEach-Object {
                        if ($_ -is [System.Management.Automation.InformationRecord] -and
                            $_.MessageData -is [System.Management.Automation.HostInformationMessage]) {
                            $text      = $_.MessageData.Message
                            $fg        = $_.MessageData.ForegroundColor
                            $noNewLine = [bool]$_.MessageData.NoNewLine

                            if (Test-ValidConsoleColor -ColorValue $fg) {
                                Write-Host $text -ForegroundColor ([System.ConsoleColor]$fg) -NoNewline:$noNewLine
                            } else {
                                Write-Host $text -NoNewline:$noNewLine
                            }
                            if ($noNewLine) { $logWriter.Write($text) } else { $logWriter.WriteLine($text) }
                        } elseif ($_ -is [System.Management.Automation.ErrorRecord]) {
                            $text = "[ERROR] $($_.ToString())"
                            Write-Host $text -ForegroundColor Red
                            $logWriter.WriteLine($text)
                        } elseif ($_ -is [System.Management.Automation.WarningRecord]) {
                            $text = "[WARN] $($_.Message)"
                            Write-Host $text -ForegroundColor Yellow
                            $logWriter.WriteLine($text)
                        } else {
                            $text = "$_"
                            Write-Host $text
                            $logWriter.WriteLine($text)
                        }
                    }
                    if ($LASTEXITCODE -ne 0) { $scriptOk = $false }
                } catch {
                    $scriptOk = $false
                    Write-RunnerLog "[ERROR] $($sc.Name): $($_.Exception.Message)" 'Red'
                }

                $sw.Stop()
                $results += [PSCustomObject]@{
                    Name    = $sc.Name
                    Status  = if ($scriptOk) { 'PASS' } else { 'FAIL' }
                    Seconds = [Math]::Round($sw.Elapsed.TotalSeconds, 1)
                }
            }
        } finally {
            Pop-Location
        }
    }

    Write-RunnerLog ''
    Write-RunnerLog '========================================'
    Write-RunnerLog '[LAUNCHER SUMMARY]' 'Cyan'
    if ($results.Count -eq 0) {
        Write-RunnerLog '  No scripts executed.' 'Yellow'
    } else {
        foreach ($r in $results) {
            $col = if ($r.Status -eq 'PASS') { 'Green' } else { 'Red' }
            Write-RunnerLog ("  [{0}] {1,-18} ({2:F1}s)" -f $r.Status, $r.Name, $r.Seconds) $col
        }
    }
    Write-RunnerLog '========================================'
} finally {
    if ($null -eq $prevBatchEnv) {
        Remove-Item Env:\AUTOSIGN_BATCH -ErrorAction SilentlyContinue
    } else {
        $env:AUTOSIGN_BATCH = $prevBatchEnv
    }
    $logWriter.Dispose()
}

$failedCount = @($results | Where-Object { $_.Status -ne 'PASS' }).Count
if (-not $NoPause -and [Environment]::UserInteractive -and ($Host.Name -ne 'ServerRemoteHost')) {
    Write-Host "`nPress Enter to exit..." -ForegroundColor Gray
    $null = Read-Host
}

if ($hasDirErr -or $failedCount -gt 0) { exit 1 }
exit 0
```

#### 常用操作与定时任务
* **新增脚本**：直接将新的 `.ps1` 放到 `$TargetDirs` 目录下，下次运行启动器会自动纳入执行队列。
* **临时禁用某个脚本**：在文件名前加下划线（例如改为 `_tieba.ps1`），启动器会自动跳过。
* **Windows 计划任务无人值守运行**：添加 `-NoPause` 参数，避免执行结束后等待回车阻塞进程：
  ```powershell
  powershell.exe -NoProfile -ExecutionPolicy Bypass -File "C:\你的路径\run-script.ps1" -NoPause
  ```
* **换机或切换 Windows 用户**：由于 DPAPI 密文绑定当前系统用户与设备，迁移至新电脑或新用户后原密文无法解密，脚本会自动提示重新输入凭据（非交互环境下会报错中止）。

---

## 五、免责声明

1. 本项目脚本仅供个人学习、技术交流与自动化效率研究使用，请勿用于任何商业用途或违反相关平台服务条款的行为。
2. 自动化请求涉及网络通信与第三方接口协议变更，脚本不对接口稳定性、账号状态及服务可用性作任何明示或暗示的担保。
3. 使用本脚本所产生的任何后果（包括但不限于账号风控、限流、数据异常等）均由使用者自行承担；使用前请妥善保管本地 `*-tokens.json` 配置文件，切勿将其上传至公共代码仓库或与他人共享。
