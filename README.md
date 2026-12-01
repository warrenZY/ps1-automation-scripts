# 自动化每日签到脚本集合

基于 **Windows PowerShell 5.1** 的多平台每日签到与任务自动化脚本。所有密码、Token 与 Cookie 均通过 **Windows DPAPI** 加密保存在同级目录 JSON 中。

---

## 一、脚本说明

| 文件 | 说明 |
| :--- | :--- |
| **`run-script.ps1`** | 总启动器。默认扫描自身所在目录（外置时可通过 `-TargetDirs` 指定目标目录），按序运行顶层 `*.ps1`（自动跳过自身、`Common.ps1` 与 `_*`）；日志存至 `logs\`，默认保留最新 **10** 份（`$MaxLogFiles = 10`）。 |
| **`_check-update.ps1`** | 独立更新工具。基于 GitHub API 比对本地已存在的同名 `*.ps1` 是否有更新（自动兼容 BOM/CRLF）；支持 `-CheckOnly` / `-Apply`，更新前自动备份至 `backup\`，不触碰 JSON 与日志。 |
| **`shared\Common.ps1`** | 公共库。封装 DPAPI 本地加解密、原子化 JSON 读写、统一日志与截断 JSON 输出、PS 5.1 UTF-8 及 HTTP 异常体解析。 |
| **`gf2-bbs.ps1`** | 少前2社区：登录与 Token 恢复、签到（`sign_in_record` / `common_sign_in`）、浏览/点赞（自动取消）/分享、按 `gf2-tokens.json` 心愿单兑换、今日积分统计。 |
| **`skyland.ps1`** | 森空岛：数美设备指纹、四步登录、多板区登岛检票、终末地游戏签到及每日浏览/点赞/分享任务。 |
| **`tieba.ps1`** | 百度贴吧：优先一键签到（`msign`），限流后降级逐吧签到，自动跳过已签（`160002`）与异常目录吧（`340006`）。 |
| **`yisuyun.ps1`** | 一速云：节点探测与可用缓存、主/子账户发现及切号签到（跳过 `普通` 套餐）、流量统计同步。 |

---

## 二、目录结构

```text
脚本目录\
├── run-script.ps1                 # 总启动器（也可另存一份到桌面并传入 -TargetDirs）
├── _check-update.ps1              # 更新检查脚本（带 _ 前缀，启动器会自动跳过）
├── shared\Common.ps1              # 公共基础库
├── gf2-bbs.ps1                    # + gf2-tokens.json
├── skyland.ps1                    # + skyland-tokens.json
├── tieba.ps1                      # + tieba-tokens.json
├── yisuyun.ps1                    # + yisuyun-tokens.json
├── logs\                          # 启动器日志（最多保留 10 份）
└── backup\                        # 更新前的旧脚本备份
```

---

## 三、JSON 数据格式

敏感字段自动以 `dpapi:` 密文保存（仅限当前机器与当前 Windows 用户解密），旧版明文首次运行时自动迁移。

### 1. `gf2-tokens.json`
```json
{
  "gf2-account": "13800138000",
  "gf2-password": "dpapi:...",
  "exchange_config": {
    "情报拼图": 2,
    "萨狄斯金": 1,
    "战场报告": 1,
    "解析图纸": 1,
    "基原信息核": 1
  },
  "bbs_community": {
    "token": "dpapi:...",
    "saved_at": "2026-12-01T13:18:41+08:00"
  }
}
```
* `exchange_config` 缺失时首次运行自动写入默认值，后续可在 JSON 中直接修改兑换上限（设为 `0` 即跳过），脚本更新不受影响。

### 2. `skyland-tokens.json`
```json
{
  "phone": "13800138000",
  "password": "dpapi:...",
  "endfield_checkin": {
    "date": "2026-12-01",
    "rewards": ["中级作战记录 x2"]
  }
}
```
* `endfield_checkin` 仅缓存当日终末地签到奖励，供同日复跑回显。

### 3. `tieba-tokens.json`
```json
{
  "tieba_autosign": {
    "bduss": "dpapi:...",
    "saved_at": "2026-12-01T11:48:48+08:00"
  }
}
```

### 4. `yisuyun-tokens.json`
```json
{
  "server": "https://www.yisuyun.sbs",
  "cached_server": "https://www.yisuyun.sbs",
  "account": "user@example.com",
  "password": "dpapi:...",
  "accounts": {
    "user@example.com": {
      "role": "primary",
      "type": "不限时",
      "status": "already",
      "message": "Already signed in today",
      "gained_traffic": "1489MB",
      "remaining_traffic": "1.01TB",
      "last_check_in": "2026-12-01 13:19:06"
    }
  }
}
```

---

## 四、使用方式

1. **环境要求**：Windows 10/11 + Windows PowerShell 5.1；所有 `.ps1` 文件请使用 **UTF-8 with BOM** 编码保存。
2. **首次运行**：在脚本目录直接运行 `run-script.ps1`，缺少凭据时按提示输入即可自动加密保存（贴吧 `BDUSS` 需在浏览器登录 `tieba.baidu.com` 后从 `F12 -> Application -> Cookies` 复制）。
   ```powershell
   powershell -ExecutionPolicy Bypass -File "脚本目录\run-script.ps1"
   ```
3. **通过桌面快捷方式传参运行（推荐）**：无需在桌面复制脚本，也无需修改源码即可保持与仓库一致：
   * 在桌面空白处右键 → **新建** → **快捷方式**。
   * **请键入对象的位置** 填入以下内容（若 `run-script.ps1` 本身就在 `脚本目录` 内，也可省略后面的 `-TargetDirs` 参数）：
     ```text
     powershell.exe -NoProfile -ExecutionPolicy Bypass -File "启动器路径\run-script.ps1" -TargetDirs "脚本目录"
     ```
     示例：
     ```text
     powershell.exe -NoProfile -ExecutionPolicy Bypass -File "D:\Game\少女前线2网页活动脚本\run-script.ps1" -TargetDirs "D:\Game\少女前线2网页活动脚本"
     ```
   * 点击 **下一步**，命名为 `每日自动签到` 完成创建；后续直接双击桌面快捷方式即可运行。
4. **计划任务（无人值守）**：加上 `-NoPause` 参数，跑完不等待回车：
   ```powershell
   powershell.exe -NoProfile -ExecutionPolicy Bypass -File "脚本目录\run-script.ps1" -NoPause
   ```
5. **检查更新**（若 `_check-update.ps1` 放在外部目录，请同时传入 `-TargetDir "脚本目录"`）：
   ```powershell
   powershell -ExecutionPolicy Bypass -File "脚本目录\_check-update.ps1"          # 交互确认更新
   powershell -ExecutionPolicy Bypass -File "脚本目录\_check-update.ps1" -Apply   # 直接备份并更新
   ```
6. **临时停用某个脚本**：在文件名前加下划线（如 `_tieba.ps1`），启动器会自动跳过。

---

## 五、免责声明

1. 本仓库脚本仅供个人学习与自动化效率研究使用，请勿用于商业用途或违反对应平台的服务条款。
2. 第三方接口随时可能调整或限流，脚本不对稳定性及账号状态作任何担保。
3. 使用本脚本产生的任何后果由使用者自行承担；请妥善保管本地 `*-tokens.json`，切勿上传至公开仓库或分享给他人。
