# A-ear

100% 本机离线的全天语音记忆、双轨会议录制、声纹区分与 AI Agent Skill 工具（macOS / iOS / watchOS）。

## 核心特性

- **全天离线语音转写**：macOS 26 原生 CoreAudio 输入采集 + CoreML Silero VAD 人声检测 + Apple 系统离线语音识别（`SpeechTranscriber`），默认自动清理静音录音块。
- **开会双轨分声道**：自动监测腾讯会议、飞书会议、微信语音、FaceTime、Zoom 等通话，左声道录「我」、右声道录「对方」，戴耳机也能录清。
- **本机离线声纹区分**：集成 3D-Speaker `CAM++` CoreML 声纹模型，支持 8 秒示例句引导建档，自动区分「我」与常见联系人，并在时间轴自动过滤旁听闲聊。
- **情景切分、AI 纪要与桌面悬浮待办**：结合日历日程边界与双轨通话启停自动切分场景，情景结束后支持由你自己的大模型（DeepSeek / OpenAI / 豆包 / 本机 Ollama 等，API Key 存系统钥匙串）总结纪要与待办，并在屏幕顶部以 Hover / 固定模式实时同步 Todo List。
- **多端安全接力**：支持 iPhone + Apple Watch（省电表盘隐私模式）通过局域网 TLS-PSK 加密同步或 iCloud 临时中转回传 Mac。
- **原生接入 AI Agent Skill**：一键导出 `a-ear` Skill（`SKILL.md` + 只读 SQLite 查询脚本 `aear_read.py`），供本地 AI Agent 随时检索过往对话、速记与待办。
- **GitHub Releases 自动更新**：App 启动后台巡检与「设置 → 存储与诊断 → 软件更新」一键检查、校验 SHA-256 与开发者签名并自动替换重启。

## 系统要求

- **macOS 26.0+**（Xcode 26+ / Swift 6.2 工具链）
- 可选伴侣端：**iOS 26.0+**、**watchOS 26.0+**

## 下载安装

前往 [GitHub Releases](https://github.com/vibeinging/A-ear/releases) 下载最新的已公证安装包 `A-ear-<version>.dmg`，打开后将 `A-ear.app` 拖入「应用程序」即可使用。

## 从源码构建

```zsh
# 1. 运行核心单元测试
swift test

# 2. 生成 Xcode 工程并运行 macOS 应用（需安装 xcodegen）
xcodegen generate
scripts/app.sh
```

如需构建签名并公证的可分发 DMG：

```zsh
# 可选在 scripts/.env.local（已在 .gitignore）配置本机 DEVELOPMENT_TEAM 与 NOTARY_PROFILE
scripts/release.sh --notarize
```

## 隐私与安全声明

- 所有录音文件、SQLite 索引、192 维声纹特征及转写文本默认**仅保存在你自己的本机设备**，不经任何第三方中间服务器。
- API Key 与局域网配对密钥全部保存在苹果系统钥匙串（Keychain）中。
- 代码仓库不包含任何个人音频、配置数据、团队编号、密钥或设备标识。

## License

[MIT](LICENSE)
