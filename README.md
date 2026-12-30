# 自动化每日签到脚本集合

基于 **Windows PowerShell 5.1** 的多平台每日签到与任务自动化脚本。所有密码、Token 与 Cookie 均通过 **Windows DPAPI** 加密保存在同级目录 JSON 中。

---

## 一、脚本说明

| 文件 | 说明 |
| :--- | :--- |
| **`run-script.ps1`** | 总启动器。默认扫描自身所在目录（外置时可用 `-TargetDirs` 指定），按序运行顶层 `*.ps1`（自动跳过自身、`Common.ps1` 与 `_*`）；日志存至 `logs\`，默认保留最新 **10** 份（`$MaxLogFiles = 10`）。 |
| **`_check-update.ps1`** | 独立更新工具。基于 GitHub API 比对本地已存在的 `*.ps1`（含自身）与 `README.md`（自动兼容 BOM/CRLF 并修正文件名大小写）；支持 `-CheckOnly` / `-Apply`，更新前自动备份至 `backup\`，不触碰 JSON 与日志。 |
| **`shared\Common.ps1`** | 公共库。封装 DPAPI 本地加解密、原子化 JSON 读写、统一日志与截断 JSON 输出、PS 5.1 UTF-8 及 HTTP 异常体解析。 |
| **`gf2-bbs.ps1`** | 少前2社区：登录与 Token 恢复、常规及限时活动签到（`sign_in_record` / `common_sign_in`）、自动补签（`sign_in_repair`）、浏览/点赞（自动取消）/分享、按心愿单及 `life`/`period` 开关自动兑换、今日积分统计。 |
| **`skyland.ps1`** | 森空岛：数美设备指纹、四步登录、多板区登岛检票、终末地游戏签到及每日浏览/点赞/分享任务。 |
| **`tieba.ps1`** | 百度贴吧：优先一键签到（`msign`），限流后降级逐吧签到，自动跳过已签（`160002`）与异常目录吧（`340006`）。 |
| **`yisuyun.ps1`** | 一速云：节点探测与可用缓存（支持独立 HTTP 代理）、主/子账户发现及切号签到（跳过 `普通` 套餐）、流量统计同步。 |

---

## 二、目录结构

```text
脚本目录\
├── run-script.ps1                 # 总启动器（也可通过桌面快捷方式传参启动）
├── _check-update.ps1              # 更新检查脚本（带 _ 前缀，启动器会自动跳过）
├── README.md
├── shared\Common.ps1              # 公共基础库
├── gf2-bbs.ps1                    # + gf2-tokens.json
├── skyland.ps1                    # + skyland-tokens.json
├── tieba.ps1                      # + tieba-tokens.json
├── yisuyun.ps1                    # + yisuyun-tokens.json
├── logs\                          # 启动器日志（默认最多保留 10 份）
└── backup\                        # 更新前的旧文件备份
```

---

## 三、JSON 配置与数据格式

> **手动创建 / 修改提示**：
> * 标准 JSON **不支持 `//` 注释**，请勿将注释写进 `.json` 文件。
> * 以下标注 **「可填明文」** 的敏感字段，手动创建时直接填原始密码/`BDUSS`，首次运行会自动加密升级为 `dpapi:...`（仅限当前机器与当前 Windows 用户解密）。
> * 标注 **「自动生成」** 的字段在手动建档时**可省略不写**，脚本会在首次运行时自动补全默认值或写入状态。

### 1. `gf2-tokens.json`（少前2社区）
```json
{
  "gf2-account": "13800138000",
  "gf2-password": "dpapi:<自动加密后的密文>",
  "enable_repair": true,
  "enable_life_exchange": true,
  "enable_period_exchange": true,
  "exchange_config": {
    "情报拼图": 2,
    "萨狄斯金": 1,
    "战场报告": 1,
    "解析图纸": 1,
    "基原信息核": 1
  },
  "bbs_community": {
    "token": "dpapi:<自动加密后的密文>",
    "saved_at": "2026-12-03T07:02:23.0000000+08:00"
  }
}
```
* `gf2-account`：登录手机号（**必填**）。
* `gf2-password`：登录密码（**必填，可填明文**）。
* `enable_repair`：是否开启自动补签（**可选修改**，`true` / `false`，缺失时自动初始化为 `true`；需当日签到完成后才执行，每次补签消耗 150 积分）。
* `enable_life_exchange`：是否自动兑换 `cycle="life"` 的一次性物品，如头像框（**可选修改**，缺失时自动初始化为 `true`）。
* `enable_period_exchange`：是否自动兑换 `cycle="period"` 的周期/活动限定物品，如 `泛用链式键`（**可选修改**，缺失时自动初始化为 `true`）。
* `exchange_config`：道具兑换心愿单（**可选修改**，值为单次运行最大兑换次数，设为 `0` 即跳过；缺失时自动写入以上默认列表。**优先级高于 `life`/`period` 总开关**，可用于单独屏蔽或指定某项周期/永久物品）。
* `bbs_community`：缓存的社区登录 JWT 与保存时间（**自动生成**，无需手填）。

---

### 2. `skyland-tokens.json`（森空岛）
```json
{
  "phone": "13800138000",
  "password": "dpapi:<自动加密后的密文>",
  "endfield_checkin": {
    "date": "2026-12-03",
    "rewards": [
      "中级作战记录 x2"
    ]
  }
}
```
* `phone`：鹰角通行证手机号（**必填**）。
* `password`：登录密码（**必填，可填明文**）。
* `endfield_checkin`：当日终末地签到奖励缓存，用于同日重跑回显（**自动生成**，无需手填）。

---

### 3. `tieba-tokens.json`（百度贴吧）
```json
{
  "tieba_autosign": {
    "bduss": "dpapi:<自动加密后的密文>",
    "saved_at": "2026-12-03T07:02:48.0000000+08:00"
  }
}
```
* `tieba_autosign.bduss`：百度贴吧 Cookie 中的 `BDUSS` 值（**必填，可填明文**；浏览器登录 `tieba.baidu.com` 后按 `F12 -> Application -> Cookies` 获取）。
* `tieba_autosign.saved_at`：保存时间（**自动生成**）。

---

### 4. `yisuyun-tokens.json`（一速云）
```json
{
  "server": "https://www.yisuyun.sbs",
  "cached_server": "https://www.yisuyun.sbs",
  "proxy": "",
  "account": "user@example.com",
  "password": "dpapi:<自动加密后的密文>",
  "accounts": {
    "user@example.com": {
      "role": "primary",
      "type": "不限时",
      "status": "already",
      "message": "Already signed in today",
      "gained_traffic": "1489MB",
      "remaining_traffic": "1.01TB",
      "last_check_in": "2026-12-03 07:02:55"
    }
  }
}
```
* `server`：手动指定的可用域名（**可选填**，不填或不可达时会自动探测内置节点）。
* `cached_server`：自动探测出的最近可用节点（**自动生成**）。
* `proxy`：可选 HTTP 代理地址（**可选修改**，缺失时自动初始化为 `""` 跟随系统代理；直连受限时可填如 `"http://127.0.0.1:7891"`，PS 5.1 仅支持 `http://`，不支持 `socks5://`）。
* `account` / `password`：主账户登录邮箱与密码（**必填，密码可填明文**）。
* `accounts`：各主/子账户最近一次签到状态与流量同步结果（**自动生成**）。

---

## 四、使用方式

1. **环境要求**：Windows 10/11 + Windows PowerShell 5.1；所有 `.ps1` 文件请使用 **UTF-8 with BOM** 编码保存。
2. **首次运行**：在脚本目录直接运行 `run-script.ps1`，未配置凭据时按终端提示输入即可自动加密保存：
   ```powershell
   powershell -ExecutionPolicy Bypass -File "脚本目录\run-script.ps1"
   ```
3. **通过桌面快捷方式传参运行（推荐）**：桌面只放一个快捷方式即可，无需复制脚本副本，也不影响脚本更新：
   * 桌面右键 → **新建** → **快捷方式**。
   * **请键入对象的位置** 填入以下内容（若 `run-script.ps1` 就在目标目录内，`-TargetDirs` 可省略）：
     ```text
     powershell.exe -NoProfile -ExecutionPolicy Bypass -File "启动器路径\run-script.ps1" -TargetDirs "脚本目录"
     ```
     示例：
     ```text
     powershell.exe -NoProfile -ExecutionPolicy Bypass -File "D:\Game\少女前线2网页活动脚本\run-script.ps1" -TargetDirs "D:\Game\少女前线2网页活动脚本"
     ```
   * 下一步命名为 `每日自动签到` 完成创建，之后直接双击运行即可。
4. **计划任务（无人值守）**：加上 `-NoPause` 参数，跑完不等待回车：
   ```powershell
   powershell.exe -NoProfile -ExecutionPolicy Bypass -File "脚本目录\run-script.ps1" -NoPause
   ```
5. **检查与更新脚本**（若 `_check-update.ps1` 放在外部目录，需传入 `-TargetDir "脚本目录"`）：
   ```powershell
   powershell -ExecutionPolicy Bypass -File "脚本目录\_check-update.ps1"            # 检查并交互确认更新
   powershell -ExecutionPolicy Bypass -File "脚本目录\_check-update.ps1" -CheckOnly # 仅检查不修改
   powershell -ExecutionPolicy Bypass -File "脚本目录\_check-update.ps1" -Apply     # 自动备份并应用更新
   ```
6. **临时停用某个脚本**：在文件名前加下划线（如 `_tieba.ps1`），启动器会自动跳过。

---

## 五、免责声明

1. 本仓库脚本仅供个人学习与自动化效率研究使用，请勿用于商业用途或违反对应平台的服务条款。
2. 第三方接口随时可能调整或限流，脚本不对稳定性及账号状态作任何担保。
3. 使用本脚本产生的任何后果由使用者自行承担；请妥善保管本地 `*-tokens.json`，切勿上传至公开仓库或分享给他人。
