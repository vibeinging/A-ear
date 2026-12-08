<div align="center">

<img src="A-ear/Assets.xcassets/AppIcon.appiconset/icon_256x256.png" width="104" alt="A-ear 图标" />

# A-ear

**帮你记住每天聊过的事，自动整理纪要和待办**  
所有录音、文字和声纹**只保存在你自己的电脑里**，免费开源、无需账号、零云端上传。

<h3>👉 <a href="https://github.com/vibeinging/A-ear/releases">点这里前往下载 Mac 安装包（已通过苹果官方公证）</a></h3>

[![适用系统](https://img.shields.io/badge/支持系统-macOS%2026%2B%20%7C%20iPhone%20%7C%20Apple%20Watch-0A84FF?style=flat-square)](#3-步轻松上手)
[![最新版本](https://img.shields.io/github/v/release/vibeinging/A-ear?label=最新版本&style=flat-square&color=16A34A)](https://github.com/vibeinging/A-ear/releases)
[![隐私安全](https://img.shields.io/badge/隐私-100%25%20仅存本机-10B981?style=flat-square)](#隐私安全吗)
[![开源协议](https://img.shields.io/badge/开源协议-MIT-blue.svg?style=flat-square)](LICENSE)

[界面预览](#界面预览) · [它能帮你做什么](#它能帮你做什么) · [3 步轻松上手](#3-步轻松上手) · [隐私安全吗](#隐私安全吗) · [常见问题](#常见问题)

</div>

---

## 界面预览

### 1. 时间轴与自动纪要
每天说过的话自动按场景整理成卡片：谁说的清清楚楚，聊完自动出总结和要点；点击任意一句右边的蓝色时间，立刻**回听当时原声**。

<p align="center">
  <img src="assets/screenshots/mac-timeline.png" width="820" alt="A-ear Mac 时间轴与对话总结界面" />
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

### 3. 离开电脑也能记：iPhone & Apple Watch
出门开会、路上想到什么，手表和手机随时悄悄录（Apple Watch 支持**纯黑时钟隐蔽模式**，省电不亮眼），回到 Mac 边上通过局域网加密传回电脑整理。

<table>
  <tr>
    <td width="34%" align="center">
      <img src="assets/screenshots/ios-timeline.png" width="240" alt="iPhone 端时间轴界面" />
      <br /><sub><b>iPhone 伴侣端</b>（本机离线转写 + 自动同步给 Mac）</sub>
    </td>
    <td width="66%" align="center">
      <img src="assets/screenshots/watch-modes.png" alt="Apple Watch 待机、录音中与纯黑息屏界面" />
      <br /><sub><b>Apple Watch 端</b>（省电录制 · 一键打标记 · 垂腕纯黑隐蔽模式）</sub>
    </td>
  </tr>
</table>

---

## 它能帮你做什么？

- **🎧 戴耳机开会也能录清双方**  
  打开腾讯会议、飞书、微信语音、Zoom 或 FaceTime 时会自动察觉并双轨录制——电脑里的声音和你的麦克风分开记录，再也不怕戴着耳机录不到对方说话。
- **🗣️ 8 秒记住你的声音，不怕办公室旁人吵**  
  对着电脑自然念一句 8 秒小短句后，A-ear 就会记住你的声音。旁边其他同事聊天、没有你参与的对话会自动标为「**旁听**」，不会生成一堆别人的待办塞进你的清单里。
- **✨ 聊完自动总结要点和待办（省心不乱花钱）**  
  接入你自己的 AI 模型（支持 DeepSeek、OpenAI、豆包，或你自己电脑里免费跑的本机模型）后，只有在一场通话挂断或对话彻底结束并安静几分钟后才会总结一次，平时闲聊不乱发请求、不浪费额度。
- **📝 想到什么随手记（`⌥⌘N`）**  
  在电脑任何界面按下 `Option + Command + N`，都会弹出一个轻量输入框，记下来的灵感会自动贴在对应的那场对话上，一起进入总结。
- **🤖 随时让你的 AI 助手翻看历史记忆**  
  点一下右上角「导出 Skill」，以后直接问你的 AI 助手：*“帮我看看今天下午开会说了什么，我答应了哪些事、在几点说的？”* 它就能自己翻阅当天和历史记录回答你。

---

## 3 步轻松上手

1. **下载安装**：前往 [GitHub Releases](https://github.com/vibeinging/A-ear/releases) 下载最新 `A-ear-xxx.dmg`（已通过苹果官方签名和公证），双击后把 **A-ear** 拖进「应用程序」。
2. **点几下完成引导**：首次打开跟着窗口提示操作——允许麦克风与语音识别、下载苹果系统自带的免费离线中文语音包、再自然念一句 8 秒小短句让它记住你的声音。
3. **平时不用管它**：之后它会安静停在屏幕最上方菜单栏里，按你设定的工作时间自动开始/暂停，录完的纯静音片段会自动删掉节省硬盘空间。
   - **常用快捷键**：`⌥⌘R` 开始/暂停录音 · `⌥⌘N` 随时记一笔速记
   - **后续升级**：在「设置 → 存储与诊断 → 软件更新」点「检查更新」即可一键升级重启。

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
<summary><b>3. 需要电脑是什么系统？需要付费买大模型吗？</b></summary>

需要 **macOS 26.0 及以上版本**（用到了苹果最新的离线语音识别和系统音采集能力）。最核心的**录音、转文字、搜索、声纹区分和原声回听完全免费且离线可用**；只有“自动总结纪要和提炼待办”才需要接一个大模型（可以用自己电脑本地部署的模型，也可以接按量计费极便宜的 API）。

</details>

---

<details>
<summary><b>🛠️ 开发者文档（目录结构 / 本地编译 / 测试 / 公证发版 / Agent Skill CLI）</b></summary>

### 目录结构
- `Sources/AearCore/`：纯核心业务层（SQLite 存储、情景切分、日导出、Skill 导出、LLM 客户端、局域网安全、iCloud 中转、`ReleaseUpdater`）
- `Sources/AearAudio/`：音频与端侧 ML（CoreAudio `AUHAL`、`SystemAudioTap`、`MeetingDetector`、CoreML Silero VAD、`CAM++` 声纹、`SpeechEngine`、`LanSyncServer`）
- `Sources/aearctl/`：命令行批处理与演示数据工具（`demo-seed` / `transcribe` / `voiceprints`）
- `A-ear/`：macOS 菜单栏 App、时间轴、待办清单、桌面悬浮待办条与自动更新控制器
- `A-ear-iOS/` & `A-ear-Watch/`：iPhone 与 Apple Watch 伴侣端
- `Tests/`：XCTest 单元测试（`AearCoreTests` + `AearAudioTests`）
- `scripts/`：开发构建（`app.sh`）、真机调试（`ios.sh`）、CLI（`cli.sh`）与公证发版脚本（`release.sh`）

### 环境要求与常用命令

需要 Xcode 26+、`xcodegen`（`brew install xcodegen`）和 `gh`（发布时用）。

```zsh
# 运行全部单元测试
swift test

# 生成 Xcode 工程并运行 macOS App（经 LaunchServices 启动以确保 TCC 权限归属正确）
scripts/app.sh

# 编译安装 iPhone + Apple Watch 伴侣端到已连接真机
scripts/ios.sh

# 打包、Apple 公证、生成 SHA-256 并发布 GitHub Release（可选在 scripts/.env.local 配置 DEVELOPMENT_TEAM / NOTARY_PROFILE）
VERSION=0.2.0 scripts/release.sh --notarize --publish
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
