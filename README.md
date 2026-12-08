<div align="center">

<img src="A-ear/Assets.xcassets/AppIcon.appiconset/icon_256x256.png" width="108" alt="A-ear App Icon" />

# A-ear

**100% 本机离线的全天语音记忆、双轨会议录制、声纹区分与 AI Agent Skill 工具**  
原生支持 **macOS 26+**（菜单栏守护 + 桌面悬浮待办）、**iOS 26+** 与 **watchOS 26+**

[![Platform](https://img.shields.io/badge/Platform-macOS%2026%2B%20%7C%20iOS%2026%2B%20%7C%20watchOS%2026%2B-0A84FF?style=flat-square)](https://github.com/vibeinging/A-ear)
[![Swift](https://img.shields.io/badge/Swift-6.2%20(Swift%205%20Mode)-F05138?style=flat-square)](https://swift.org)
[![Release](https://img.shields.io/github/v/release/vibeinging/A-ear?style=flat-square&color=16A34A)](https://github.com/vibeinging/A-ear/releases)
[![License](https://img.shields.io/badge/License-MIT-blue.svg?style=flat-square)](LICENSE)
[![Local First](https://img.shields.io/badge/Privacy-100%25%20Local--First-10B981?style=flat-square)](#隐私与安全设计)

[核心特性](#核心特性全景) · [系统架构](#系统架构) · [快速开始](#快速开始) · [AI Agent 接入](#ai-agent-skill-接入指南) · [从源码构建](#从源码构建测试与发版) · [常见问题](#常见问题)

</div>

---

## 为什么做 A-ear？

日常办公、开会与沟通中，大量重要信息转瞬即逝；但传统录音工具或云端 AI 硬件往往存在**隐私顾虑、耳机通话录不到对方、开放工位杂音污染、无法接入本地 AI Agent 工作流**等问题。A-ear 用纯原生 Apple 端侧技术栈，为你打造了一套**默认数据不出本机**的全天语音记忆中枢。

| 对比维度 | 传统云端录音转写 / 硬件录音笔 | A-ear |
| :--- | :--- | :--- |
| **隐私与长期成本** | 音频上传云端处理，按分钟/月订阅付费 | **100% 本机离线运行**，Apple 离线 ASR + CoreML VAD + CoreML 声纹模型零订阅费 |
| **戴耳机开线上会** | 只能录到你自己，系统声与对方声音缺失 | **CoreAudio Process Tap 双轨分声道**：左声道录「我」、右声道录「对方」 |
| **开放工位多人串音** | 隔壁组聊天全混进纪要，生成一堆无关待办 | **CAM++ 192 维声纹 + 「我在场」门控**：自动标记并跳过未发言的「旁听」闲聊 |
| **语音与 Agent 打通** | 导出繁琐、数据锁在厂商 App 内 | 一键导出只读 **`a-ear` Agent Skill**，让 Claude / Codex / OpenClaw 直接检索回溯 |
| **待办沉淀与回听** | 总结完就沉底，找不到当时原话 | **桌面顶部 Hover / 固定悬浮待办条**，点击待办直达对话总结与 **`▶ 原声回听`** |

---

## 核心特性全景

### 1. 全天本机离线采集与语音转写
- **输入稳态采集（CoreAudio `AUHAL`）**：采用纯输入端 CoreAudio Audio Unit 采集麦克风，热插拔外接麦克风与暂停/恢复稳定，不抢占蓝牙音频输出通道。
- **两级人声检测（VAD）**：先由 **CoreML Silero VAD** 过滤键盘敲击、风扇底噪与环境杂音，配合 `vDSP` 能量检查；支持「转写后自动删除纯静音块」，长期守护不占空间。
- **系统离线 ASR**：调用 macOS 26 原生 `SpeechTranscriber`（自动回退 `DictationTranscriber`）与实时流式转写引擎，录音结束即可看字，同时写入 `live.json` 供外部 Agent 感知「正在说的内容」。
- **定时守护 & 存储容灾**：支持按工作日/自定义时段自动开启与暂停；支持外接磁盘目录配置，空间不足或拔盘时自动暂存本机 Staging 并在恢复后自动迁回。

### 2. 通话自动感知与双轨分声道录制
- **主流会议全自动监测**：自动探测 **腾讯会议、飞书/Lark、微信语音、企业微信、FaceTime（`avconferenced`）、Zoom、Teams、钉钉、QQ、Slack、Discord** 及任意活跃全双工通话状态。
- **立体声分轨隔离**：通电或佩戴蓝牙耳机开会时，自动开启 Apple `CATapDescription` 系统音频采集——左声道固定为「我」（麦克风）、右声道固定为「对方」（系统音频），双方同时插话也不串音。

### 3. 本机离线声纹区分（3D-Speaker CAM++）
- **8 秒快速建档**：首次引导与时间轴顶部支持念一段简短自然语句（约 8 秒）提取 **192 维 `CAM++` CoreML 声纹**，计算后自动回溯匹配今天及历史未标注句子。
- **开放办公区旁听过滤**：当你已录入个人声纹后，无日历关联、无双轨通话且全程未检测到「我」发言的背景讨论，会在时间轴标为淡灰色 **`旁听`**，自动跳过 AI 纪要与待办提取，避免隔壁组事务污染你的清单。

### 4. 多信号情景切分、AI 纪要与桌面悬浮待办
- **4 信号融合情景切分**：结合**本地日历会议边界**（背靠背会议强制切开、同会议长暂停不拆散）、**双轨通话启停**、**5 分钟静音间隔**与**跨设备切换（2 分钟阈值）**，把全天对话切分成清晰的「情景卡片」。
- **省 Token 收口总结（BYOK / 本机代理）**：支持 DeepSeek、OpenAI、OpenAI-Compatible 接口或本机 Ollama / 本地 OpenAI 兼容网关（API Key 存 macOS Keychain，本机回环地址免 Key）；仅在通话挂断、日历会议结束或对话安静 5 分钟且内容达标时触发一次总结，严格按「宁缺毋滥」原则提取可执行待办。
- **桌面顶部悬浮待办（Hover / 固定双模式）**：
  - **Hover 模式**：平时缩成屏幕顶部居中极简胶囊（`● A-ear 待办 · N`），鼠标滑过自动丝滑展开；
  - **固定模式（Pin）**：一键固定并支持全屏幕自由拖动；
  - **高效闭环**：支持快速新增、删除线勾选完成、底部一键切「待办 / 已完成」、点击任意待办**就地钻取所属对话完整总结**及一键回听当时原话。

### 5. 多端安全接力（Mac + iPhone + Apple Watch）
- **Watch 端省电单会话录制**：支持标准表盘与**纯黑极简时间隐蔽模式**（双击打标记、长按 0.8s 结束），连续分段写入 16 kHz `.m4a` 不中断后台会话。
- **端到端加密局域网同步 + iCloud 临时中转**：
  - 同 Wi-Fi 下通过 Bonjour 发现与扫码 **128-bit 配对码**建立 **TLS-PSK（`TLS_PSK_WITH_AES_256_GCM_SHA384`）+ HMAC-SHA256 防重放**加密传输；
  - 外出离开 Mac 时可暂投递至 iCloud「临时邮局」，Mac 上线拉取后**立即删云端临时文件**；
  - 多设备同时录到同一场对话时，自动按 **60% 时间区间重叠算法**去重并可选由大模型融合互补词句。

### 6. 快捷速记 & 原生 GitHub Releases 更新器
- **全局快捷键**：`⌥⌘N` 随时弹出悬浮速记框（支持与时间戳对话关联并参与总结），`⌥⌘R` 一键切换录音状态（基于 Carbon 注册，**无需辅助功能权限**）。
- **安全自动更新**：启动后台每 12 小时静默检查 GitHub Releases，或于「设置 → 存储与诊断 → 软件更新」手动检查；严格校验 GitHub 官方域名、`SHA-256` 摘要、Apple `codesign --verify --deep --strict` 与开发者 `TeamID` 一致性后原子替换重启。

---

## 系统架构

```mermaid
flowchart LR
    subgraph Capture["1. 多端音频与上下文采集"]
        MAC["Mac 麦克风 (CoreAudio AUHAL)"]
        SYS["系统通话音频 (CATap 双轨)"]
        IOS["iPhone / Apple Watch (TLS-PSK / iCloud)"]
        CAL["本地日历 EventKit + ⌥⌘N 速记"]
    end

    subgraph Engine["2. 本机离线音频与 ML 流水线"]
        VAD["Silero VAD + vDSP 静音过滤"]
        ASR["Apple SpeechTranscriber 离线识别"]
        VP["CAM++ 192 维 CoreML 声纹匹配"]
        GRP["多信号情景切分 (日历/通话/静音/旁听门控)"]
    end

    subgraph Storage["3. 纯本机持久化"]
        DB["aear.sqlite3 (chunks / segments / voiceprints / summaries / notes)"]
        MD["每日 Markdown 备份 (transcripts/YYYY-MM-DD/transcript.md)"]
        LIVE["live.json 实时流"]
    end

    subgraph Consumers["4. 消费与智能协作"]
        UI["Mac 时间轴 / 桌面悬浮 Todo / 音频回听"]
        LLM["可选 BYOK 或本机大模型 (融合纠错 + 纪要 + 待办)"]
        SKILL["a-ear Agent Skill (SKILL.md + 只读 aear_read.py)"]
    end

    MAC & SYS & IOS --> VAD --> ASR --> VP --> GRP
    CAL --> GRP
    GRP --> DB & MD
    ASR --> LIVE
    DB & LIVE --> UI & LLM & SKILL
```

---

## 快速开始

### 系统要求
- **macOS 26.0+**（必需；离线 `SpeechTranscriber` 与 `CATapDescription` 依赖新系统能力）
- 可选伴侣端：**iOS 26.0+**、**watchOS 26.0+**

### 方式一：直接下载已公证安装包（推荐）
1. 前往 [**GitHub Releases**](https://github.com/vibeinging/A-ear/releases) 下载最新的 `A-ear-<version>.dmg`（已通过 Apple Developer ID 签名与 Apple 公证，双击拖入「应用程序」即可运行）。
2. 首次启动会打开 **新手引导**：
   - **Step 1 权限与基础模型**：授权「麦克风」与「语音识别」、下载系统离线中文语言包，顺手完成 8 秒「我的声音」声纹建档。
   - **Step 2 开会与日常增强**：建议保持开启「通话/开会时自动录制系统声音」、授权本地日历关联会议标题、开启登录自启。
   - **Step 3 接入 AI 大模型（可选）**：填写你自己的 API Key 或本机代理地址（如本地 Ollama），不填也可 100% 离线录音转写。
   - **Step 4 手机/手表配对（可选）**：扫描设置页二维码即可与 iOS/watchOS 端加密直连。

### 常用快捷键
- `⌥⌘R`：快速开始 / 暂停录音（可在设置中自定义）
- `⌥⌘N`：在任意桌面随时呼出悬浮**速记**输入框

---

## AI Agent Skill 接入指南

在 A-ear 界面点击右上角 **「导出 Skill」**，即可把标准目录导出到你的本地 Agent 技能目录（自动生成 `SKILL.md` 与零第三方依赖的只读 Python 脚本 `scripts/aear_read.py`，使用 SQLite `mode=ro` 模式读取数据）。

`SKILL.md` 已内置**防 Prompt 注入红线**与**离线 ASR 听音辨意容错指令**，外部 AI 助手在回答时会自动结合上下文与读音修正同音错字，并在引用结论或待办时附上精确 `[HH:MM:SS]` 时间戳方便你回听。

也可以在终端直接调用只读脚本验证数据：

```sh
python3 scripts/aear_read.py read                     # 读取今天完整对话（含 [实时] 正在说的内容）
python3 scripts/aear_read.py read 2026-12-08          # 读取指定日期（加 --json 输出结构化数据）
python3 scripts/aear_read.py recent --hours 2         # 读取最近 2 小时对话与速记
python3 scripts/aear_read.py search "关键词" --days 7  # 关键词检索（--days 0 查全部）
python3 scripts/aear_read.py days                     # 列出所有有记录的日期与句数
python3 scripts/aear_read.py status                   # 查看待转写块数与当前数据路径
```

> 导出后即可直接对你的 AI 助手提问：*“帮我看看今天下午开会说了什么，整理一下我的待办并标注时间点”* 或 *“搜一下上周关于发布方案的讨论原文”*。

---

## 项目目录结构

```text
A-ear/
├── Package.swift              # Swift Package 定义（Swift 5 语言模式，依赖 FluidAudio 0.18.5）
├── project.yml                # XcodeGen 工程模板（macOS + iOS + watchOS 多端目标）
├── Info.plist                 # macOS 主程序 Info.plist（含权限声明与版本/更新仓库占位符）
├── Sources/
│   ├── AearCore/              # 纯核心逻辑层：SQLite 存储、录音策略、情景切分、日导出、Skill 导出、LLM 客户端、局域网安全、iCloud 收件箱、ReleaseUpdater
│   ├── AearAudio/             # 音视频与端侧 ML：CoreAudio AUHAL、SystemAudioTap、MeetingDetector、NeuralVAD (Silero)、CAM++ 声纹、SpeechEngine、LanSyncServer
│   └── aearctl/               # 命令行诊断与离线批处理工具（transcribe / voiceprints 等）
├── A-ear/                     # macOS 菜单栏常驻 App UI、时间轴、桌面悬浮待办、设置与自更新安装器
├── A-ear-iOS/                 # iPhone 伴侣 App（后台录音、离线转写、扫码配对、Watch 中继）
├── A-ear-Watch/               # Apple Watch 端（标准表盘 + 纯黑隐蔽钟表模式连续录制）
├── Tests/                     # XCTest 单元测试套件（AearCoreTests + AearAudioTests，共 175 项）
└── scripts/
    ├── app.sh                 # 本地开发一键生成工程、编译并经 LaunchServices 启动 macOS App
    ├── ios.sh                 # 真机编译安装 A-ear-iOS（含内嵌 Watch App）与数据库日志核验
    ├── cli.sh                 # 构建带独立 Bundle ID 授权的 aearctl CLI
    └── release.sh             # Developer ID 签名、DMG 打包、Apple 公证装订、SHA-256 与 GitHub Release 发布
```

---

## 从源码构建、测试与发版

### 开发环境准备
- **macOS 26.0+** & **Xcode 26+**（Swift 6.2 工具链）
- 安装 [XcodeGen](https://github.com/yonaskopen/XcodeGen)：`brew install xcodegen`
- 如需一键发版至 GitHub Releases：安装 [GitHub CLI](https://cli.github.com/)（`brew install gh`）

### 运行单元测试

```zsh
swift test
```

### 运行 macOS / iOS 应用

```zsh
# 编译并启动 macOS App（使用 LaunchServices 启动以确保 TCC 麦克风权限归属正确）
scripts/app.sh

# 只构建不运行
scripts/app.sh --build-only

# 连接 iPhone 真机后编译并安装 iOS + watchOS 伴侣端
scripts/ios.sh
```

### 打包、Apple 公证与 GitHub Release 发布

维护者可在本地创建不入库的 `scripts/.env.local`（已在 `.gitignore` 中排除）：

```zsh
DEVELOPMENT_TEAM="<你的 Apple Developer Team ID>"
NOTARY_PROFILE="A-ear-Notary"
```

首次配置一次 Apple 公证钥匙串凭证：

```zsh
xcrun notarytool store-credentials "A-ear-Notary" \
  --apple-id "<你的 Apple ID 邮箱>" \
  --team-id "<你的 Team ID>" \
  --password "<App 专用密码>"
```

执行编译、签名、公证、生成 `SHA-256` 并一键发布新版 GitHub Release：

```zsh
# 仅本地构建与公证 DMG + .sha256
VERSION=0.2.0 scripts/release.sh --notarize

# 额外自动创建 GitHub Release 并上传资产（用户端 App 将自动收到更新提示）
VERSION=0.2.0 scripts/release.sh --notarize --publish
```

---

## 隐私与安全设计

- **数据主权完全归你**：所有 `.m4a` 音频、SQLite 索引、192 维声纹特征向量、速记与每日 Markdown 备份均默认保存在你自己的电脑 `~/Library/Application Support/A-ear/`（或你指定的本地外接盘目录）中。
- **凭据最小暴露**：大模型 API Key、在线声纹接口 Key 与 128-bit 局域网配对码全部加密保存在系统 **Keychain** 中，不落明文配置。
- **Agent 与大模型安全边界**：`SKILL.md` 与 `LLMClient` Prompt 均显式包裹 `<transcript_data>` 并将环境语音标记为被动原始资料，防止恶意录音触发命令执行或越权操作。
- **更新安全校验**：内置更新器强制校验 HTTPS GitHub 官方域名、`SHA-256` 完整哈希、Apple 严格代码签名以及同开发者 `TeamID`，校验不过绝不替换本地程序。

---

## 常见问题

<details>
<summary><b>1. 为什么在办公室里有时不会自动生成 AI 纪要？</b></summary>

当你录入了「我的声音」声纹后，如果某段无日历关联的线下对话里「我」从头到尾没有发言，系统会将其判定为周边小组的 **「旁听」** 背景讨论并跳过自动总结，以防止无关待办混入清单。如需查看旁听对话的总结，在时间轴该卡片右上角手动点一下 `✨` 即可。

</details>

<details>
<summary><b>2. 为什么之前设置了某个参数后又没看到触发总结？</b></summary>

为了避免每录 1 分钟就反复请求大模型造成 Token 浪费，A-ear 采用**情景收口后仅总结 1 次**策略：会在双轨通话挂断、日历会议结束满 1 分钟，或普通对话安静满 5 分钟且达到有效信息量（非几句寒暄）时自动触发。

</details>

<details>
<summary><b>3. 使用本机代理（如本地启动的大模型网关 / Ollama）需要填写 API Key 吗？</b></summary>

不需要。A-ear 会自动识别指向 `127.0.0.1`、`localhost` 或 `::1` 的本机回环地址，直接免填 API Key 即可使用。

</details>

<details>
<summary><b>4. 如何从旧版本直接更新？</b></summary>

打开菜单栏 A-ear（出现新版本提示条时可直接跳转），或进入 **设置 → 存储与诊断 → 软件更新 → 检查更新 → 下载并更新**，软件会自动完成校验、替换与重启。

</details>

---

## License

本项目基于 [MIT License](LICENSE) 开源。
