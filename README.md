<div align="center">

<img src="A-ear/Assets.xcassets/AppIcon.appiconset/icon_256x256.png" width="104" alt="A-ear 图标" />

# A-ear

**免费替代付费会议纪要：自动监测微信语音 / 腾讯会议 / 飞书 / 钉钉 / Zoom / 浏览器通话**  
戴耳机也能**左轨录「我」、右轨录「对方」**双轨录清，挂断自动整理纪要和待办；不需主持人权限、不弹窗广播「正在录制」，  
所有录音、文字和声纹**100% 只保存在你自己的 Mac 里**，免费开源、无需账号、零云端上传。

<h3>
  🌐 <a href="https://vibeinging.github.io/A-ear/">访问官方网站（在线交互预览 &amp; 一键下载）</a>
  &nbsp;&nbsp;|&nbsp;&nbsp;
  👉 <a href="https://github.com/vibeinging/A-ear/releases">GitHub Releases 下载安装包（已通过 Apple 官方公证）</a>
</h3>

<p>
  <code>macOS 14.0+（Apple Silicon &amp; Intel 原生支持）</code> &nbsp;|&nbsp;
  <a href="https://github.com/vibeinging/A-ear/releases/latest">最新版 v0.1.5（通用版 &amp; Intel 专享版）</a> &nbsp;|&nbsp;
  <code>100% 仅存本机</code> &nbsp;|&nbsp;
  <a href="LICENSE">MIT 免费开源</a>
</p>

[界面预览](#界面预览) · [它能帮你做什么](#它能帮你做什么) · [3 步轻松上手](#3-步轻松上手) · [隐私安全吗](#隐私安全吗) · [常见问题](#常见问题)

</div>

---

## 界面预览

### 1. 双栏记录阅读器与自动纪要
每天说过的话自动按场次整理：左侧清晰列出每场通话与面谈，自动折叠环境零碎片段；右侧把 **AI 纪要与待办置顶**，下方展示带说话人标签的逐字稿——点击任意一句右侧蓝色时间立刻**回听当时原声**，随时按 **`⌘K`** 秒搜历史记忆。

<p align="center">
  <img src="assets/screenshots/mac-timeline.png" width="820" alt="A-ear Mac 双栏记录阅读器与对话总结界面" />
</p>

### 2. 待办清单 & 桌面顶部悬浮条
聊完答应要做的事会自动收进「待办清单」，还能在屏幕最上方开启极简小条——**鼠标滑过去自动展开**，点「固定」就能拖到顺手的位置，**点击任何待办都能直接看到当时那场对话的完整总结**。

<table>
  <tr>
    <td width="64%" align="center">
      <img src="assets/screenshots/mac-todos.png" alt="Mac 待办清单页面" />
      <br /><sub><b>主窗口 · 待办清单汇总页</b>（支持筛选、一键复制、回听原话）</sub>
    </td>
    <td width="36%" align="center">
      <img src="assets/screenshots/mac-floating-todo.png" width="320" alt="Mac 桌面顶部悬浮待办条" />
      <br /><sub><b>桌面顶部悬浮待办条</b>（Hover 展开 / 固定常驻 / 点击看总结）</sub>
    </td>
  </tr>
</table>

### 3. 两种录音模式：按需「仅通话自动录」或「全天持续记忆」
- **📞 仅通话 / 开会时自动录（推荐隐私党）**：平时静默待命、几乎零 CPU 占用且不开麦；一旦检测到微信语音、腾讯会议、飞书、Zoom、FaceTime 或浏览器通话开始，自动切入双轨录音并实时显示 **「我 / 对方」双轨电平**，同时自动排除音乐、视频、提示音与空闲浏览器杂音，挂断自动停录并在 30 秒后出纪要；菜单栏采用极简三段式 **「全天录 / 仅通话 / 暂停」**，并可随时一键打开 **「电脑声」** 录线上直播或课程。
- **🕰️ 全天持续记忆（可选伴侣端）**：平时记录身边面谈讨论，Mac 端完全独立可用；若需离开电脑续录，可自行用 Xcode 编译安装开源的 iPhone / Apple Watch 伴侣端（Watch 支持**纯黑时钟隐蔽模式**，`DEVELOPMENT_TEAM=<你的TeamID> scripts/ios.sh`），回 Mac 局域网加密自动汇聚。

<table>
  <tr>
    <td width="34%" align="center">
      <img src="assets/screenshots/ios-timeline.png" width="240" alt="iPhone 端时间轴界面" />
      <br /><sub><b>iPhone 伴侣端</b>（可选自编译 · 本机离线转写 + 自动同步给 Mac）</sub>
    </td>
    <td width="66%" align="center">
      <img src="assets/screenshots/watch-modes.png" alt="Apple Watch 待机、录音中与纯黑息屏界面" />
      <br /><sub><b>Apple Watch 端</b>（可选自编译 · 省电录制 · 一键打标记 · 垂腕纯黑隐蔽模式）</sub>
    </td>
  </tr>
</table>

---

## 它能帮你做什么？

- **🎧 免费替代收费会议纪要，戴耳机也能双轨录清双方**  
  无需主持人权限、不装虚拟声卡、不向参会方弹窗广播：打开微信语音、腾讯会议、飞书、钉钉、Zoom、Teams、FaceTime 或浏览器 WebRTC 会议时自动监测，左声道录「我」、右声道录「对方」，在菜单栏实时看到双方波形，挂断自动停止并出总结。
- **🔇 极简三段式「全天录 / 仅通话 / 暂停」一键切换 + 智能音乐/视频隔离**  
  菜单栏一排直达 **「全天录」「仅通话」「暂停」**，随时一键勾选 **「电脑声」** 补录直播/网课；平时听歌（网易云 / QQ 音乐 / Apple Music / Spotify）或看视频自动跳过、不降蓝牙音质、不把伴奏录进纪要。
- **💻 全面支持 Apple Silicon（M1–M4）与 Intel Mac（macOS 14.0+）**  
  全面兼容 **macOS 14 Sonoma / macOS 15 Sequoia / macOS 26 Tahoe** 及以上系统；同时提供 **Universal 通用安装包** 与体积更精简的 **Intel 专享安装包（`x86_64`）**，Intel 芯片自动无缝切换苹果原生语音识别与流式实时字幕。
- **🗣️ 8 秒记住你的声音，办公室串音 / 外放回声自动净化**  
  创建本机声纹后，平时没有你参与的同事闲聊自动标为「**旁听**」；线上双轨开会时，自动按「本人声纹 + 近讲音量」剔除旁人串音与全向麦外放回声，并支持通话中一键 **「闭麦听会（仅电脑声）」** 及麦克风硬件静音键自动联动。
- **✨ 挂断自动总结要点和待办（省心不乱花钱）**  
  接入你自己的 AI 模型（支持 DeepSeek、OpenAI、豆包，或本机免费运行的 Ollama / ModelDock）后，通话挂断 30 秒或线下对话结束安静几分钟后才总结 1 次，不乱消耗 Token。
- **📝 想到什么随手记（`⌥⌘N`）& `⌘K` 全局秒搜 & AI Agent 记忆导出**  
  任意界面按 `Option + Command + N` 快速批注，会自动归入正在进行的通话总结；主窗口按 `⌘K` 全局检索任意历史对话；一键导出 `a-ear` Agent Skill 还能让你的 AI 助手直接只读翻阅历史会议与原话。

---

## 3 步轻松上手

1. **下载安装**：前往 [官方网站](https://vibeinging.github.io/A-ear/) 或 [GitHub Releases](https://github.com/vibeinging/A-ear/releases) 下载最新安装包（均已通过 Apple 官方签名和公证），双击后把 **A-ear** 拖进「应用程序」：
   - **通用版（推荐 M1–M4 / Intel 通用）**：`A-ear-0.1.5.dmg`（12.4 MB）
   - **Intel 专享轻量版（仅 `x86_64`）**：`A-ear-0.1.5-intel-x86_64.dmg`（7.4 MB）
2. **点几下完成授权**：首次打开跟着窗口提示操作——允许**麦克风**、点一下**「授权 / 测试」放行「仅系统音频录制」**（用来录微信/腾讯会议等对方声音，无需屏幕画面录制权限）、再选你喜欢的模式（**「仅通话/开会时自动录」** 或 **「全天持续录音」**）。
3. **打一通语音试试**：接通微信语音或会议后，菜单栏和侧边栏会实时显示 **「我 / 对方」双轨电平**；挂断后自动停止并生成纪要与悬浮待办，点击蓝色时间即可回听原声。
   - **常用快捷键**：`⌘K` 全局搜索 · `⌥⌘R` 开始/暂停录音 · `⌥⌘N` 随时记一笔速记
   - **后续升级**：应用会自动按芯片架构静默检测更新，也可在「设置 → 存储与更新 → 软件更新」一键升级重启。

---

## 隐私安全吗？

- **数据只存在你的电脑里**：录音文件、转写文字、声纹和待办全部默认保存在你自己的电脑本地，没有任何云端账号或中间服务器。
- **不用注册、没有月费**：开源免费使用；如果连接外部大模型做总结，你的 API Key 也会安全加密存在苹果系统钥匙串里，且本机部署的开源模型不需要填 Key。
- **随时一键删除**：静音片段默认自动清理，录音音频可按保留天数（例如 7 天 / 30 天）自动过期删掉，只留占空间极小的文字记录。

---

## 常见问题

<details>
<summary><b>1. 戴蓝牙耳机开会、听歌会被影响音质吗？</b></summary>

不会。Mac 版在采集音频时只走麦克风输入与系统音频回环，不会把蓝牙耳机强制切成低音质通话模式；只有软件里明确开启电脑系统声音录制或自动检测到线上会议时才会采集系统声。

</details>

<details>
<summary><b>2. 办公室周围人说话很多，怎么防止别人讨论的事情变成我的待办？</b></summary>

打开主窗口时间轴顶部，跟着提示花 8 秒录一下「我的声音」即可。以后只要是没有「我」发言、也没有关联日历会议的环境聊天，系统会自动标为「旁听」，跳过自动总结与待办提取。

</details>

<details>
<summary><b>3. 需要电脑是什么系统？Intel 芯片的 Mac 支持吗？需要付费买大模型吗？</b></summary>

支持 **macOS 14.0（Sonoma）、macOS 15（Sequoia）、macOS 26（Tahoe）及以上版本**，原生兼容 **Apple Silicon（M1–M4）与 Intel（`x86_64`）全系 Mac**（其中无虚拟声卡的双轨系统音频通话录制需 macOS 14.2+）。  
最核心的**录音、语音转文字、实时字幕、全文搜索、声纹区分和原声回听完全免费**；只有“自动总结纪要和提炼待办”才需要接一个大模型（可以用本机免费的 Ollama / ModelDock，也可以接按量计费极便宜的 API）。

</details>

<details>
<summary><b>4. iPhone 和 Apple Watch 伴侣端在哪里下载？必须安装吗？</b></summary>

**不是必须的**——Mac 版完全独立可用。iPhone 与 Apple Watch 是可选的开源伴侣端，暂未上架 App Store，需克隆仓库后用 Xcode 自签名编译安装到自己的真机（`DEVELOPMENT_TEAM=<你的TeamID> scripts/ios.sh`）。

</details>

---

<details>
<summary><b>🛠️ 开发者文档（目录结构 / 本地编译 / 测试 / 公证发版 / Agent Skill CLI）</b></summary>

### 目录结构
- `Sources/AearCore/`：纯核心业务层（WAL 双连接 SQLite 存储、情景切分、日导出、Skill 导出、LLM 客户端、局域网安全、iCloud 中转、按架构匹配的 `ReleaseUpdater`）
- `Sources/AearAudio/`：音频与端侧 ML（CoreAudio `AUHAL`、`SystemAudioTap`、`MeetingDetector`、缓冲写盘 `ChunkWriter`、CoreML Silero VAD、`CAM++` 声纹、多引擎 `SpeechEngine`、`LiveTranscriber`、`LanSyncServer`）
- `Sources/aearctl/`：命令行批处理与演示数据工具（`probe` / `demo-seed` / `transcribe` / `drain` / `export-skill`）
- `A-ear/`：macOS 菜单栏 App、双栏记录阅读器、待办清单、桌面悬浮待办条与自动更新控制器
- `A-ear-iOS/` & `A-ear-Watch/`：iPhone 与 Apple Watch 可选开源伴侣端
- `website/`：官方网站源码（通过 `.github/workflows/pages.yml` 自动部署到 GitHub Pages）
- `Tests/`：XCTest 单元测试（`AearCoreTests` + `AearAudioTests`，共 185 项测试）
- `scripts/`：开发构建（`app.sh`）、真机调试（`ios.sh`）、CLI（`cli.sh`）与公证发版脚本（`release.sh`）

### 环境要求与常用命令

需要 Xcode 16+ / 26+、`xcodegen`（`brew install xcodegen`）和 `gh`（发布时用）。

```zsh
# 运行全部单元测试（185 项）
swift test

# 生成 Xcode 工程并运行 macOS App（经 LaunchServices 启动以确保 TCC 权限归属正确）
scripts/app.sh

# 编译安装 iPhone + Apple Watch 伴侣端到已连接真机
DEVELOPMENT_TEAM=<你的TeamID> scripts/ios.sh

# 同时构建并公证 Universal 通用包与纯 Intel (x86_64) 包（可选加 --publish 自动发布 GitHub Release）
scripts/release.sh --notarize --also-intel
```

### Agent Skill 命令行工具

导出后的 `scripts/aear_read.py` 仅依赖 Python 3 标准库并以只读模式打开数据库：

```sh
python3 scripts/aear_read.py read                     # 读取今天完整对话（含 [实时] 内容）
python3 scripts/aear_read.py recent --hours 2         # 读取最近 2 小时对话与速记
python3 scripts/aear_read.py search "关键词" --days 7  # 关键词检索（--days 0 查全部）
python3 scripts/aear_read.py status                   # 查看待转写数量与数据路径
```

</details>

<div align="center">
  <br />
  <sub>基于 <a href="LICENSE">MIT License</a> 开源</sub>
</div>
