<div align="center">

<img src="./Apps/MemosWatchApp/AppIcon1024.png" width="96" height="96" alt="MemosEcho 应用图标" />

# MemosEcho

**面向自建 [Memos](https://github.com/usememos/memos) `26.11+` 的原生极简 iPhone & Apple Watch 语音与闪记客户端。**

抬腕即录、息屏稳录、手机极简闪记与原声跨应用分享，所有数据离线防丢并直连你自己的 Memos 服务，无缝复用原生 AI 语音转写。

<p>
  <a href="https://swift.org"><img src="https://img.shields.io/badge/Swift-6.0-F05138?style=flat-square&logo=swift&logoColor=white" alt="Swift 6.0" /></a>
  <img src="https://img.shields.io/badge/iOS-17%2B-000000?style=flat-square&logo=apple&logoColor=white" alt="iOS 17+" />
  <img src="https://img.shields.io/badge/watchOS-10%2B-000000?style=flat-square&logo=apple&logoColor=white" alt="watchOS 10+" />
  <img src="https://img.shields.io/badge/Memos-26.11%2B-30CF79?style=flat-square" alt="Memos 26.11+" />
  <a href="./LICENSE"><img src="https://img.shields.io/badge/License-MIT-blue?style=flat-square" alt="MIT License" /></a>
</p>

[English](./README.md) | **简体中文**

</div>

---

## 界面预览

### iPhone 端 — 极简闪记、内联语音录入与音频分享

![MemosEcho iPhone 端界面预览](./docs/assets/ios-preview.png)

### Apple Watch 端 — 抬腕盲录、息屏稳录与离线队列

![MemosEcho Apple Watch 端界面预览](./docs/assets/watch-preview.png)

---

## 核心特性

不同于偏重阅读与长文编辑的通用客户端，**MemosEcho** 专注**「零阻力灵感捕捉」**——克制纯粹的 flomo 式黑白灰体验，配合 iPhone + Apple Watch 双端协同，数据 100% 落在你自己的 Memos 服务器：

### iPhone 端 (`MemosWatchIOS`)
- **正宗极简视觉**：约 97% 中性黑白灰（`#F5F5F5` / `#FFFFFF`），品牌绿 `#30CF79` 仅克制地用于主行动按钮与开启状态开关，零花哨渐变与干扰徽章。
- **文字闪记 + 内联语音录入**：底栏直接输入文字并支持 `#` 展开快捷标签；轻点麦克风在同位置平滑展开白底录音面板（实时细声纹、暂停/继续），不打断阅读上下文。
- **音频一键分享到其他应用**：支持通过系统原生分享面板（微信、隔空投送、文件、备忘录、语音备忘录等）分享任意本地留存的原声 `.m4a`，后台线程导出为可读文件名（`memos-yyyyMMdd-HHmm-标签.m4a`）并在分享结束后自动清理临时副本。
- **统一同步队列与手表接力**：自动接收 Apple Watch 经 `WatchConnectivity` 接力传来的原声，支持单条/批量重试、同步后清理缓存，以及将配置与 Keychain 令牌安全同步至手表。

### Apple Watch 端与表盘组件 (`MemosWatchApp` + `MemosWatchWidgets`)
- **表盘一键开录**：支持角落（Corner）、圆形（Circular）、行内（Inline）、矩形（Rectangular）四种 WidgetKit 表盘复杂功能，点击通过 `memoswatch://record` 深链直达自动开录。
- **放腕息屏持续稳录**：基于 `AVAudioSession (.playAndRecord)` + `UIBackgroundModes: audio`，通勤途中抬腕点开始、放腕黑屏走 1～30 分钟不中断，配合开始/暂停/保存差异化触觉反馈，支持全程盲操。
- **蜂窝直传 + iPhone 接力双通道**：优先手表蜂窝/Wi-Fi 独立直传 Memos；无网或直传失败自动通过 `WCSession.transferFile` 交给手机代传，按 UUID 严格去重不重复建卡。
- **人声优化编码与分片上传**：`16 kHz / 32 kbps` 单声道 AAC（`.m4a` / `audio/mp4`），30 分钟录音仅约 7.2 MB；大于等于 1.8 MB 自动切换 `/api/attachments:upload` 1 MB 分片上传。

### Memos `26.11+` 深度适配 (`MemosWatchCore`)
- **零第三方依赖**：纯 Swift 6 + SwiftUI + Foundation 实现，核心包自带 26 个离线单元测试。
- **AI 转写失败优雅降级**：服务端开启 AI 转写时自动调用 `/api/ai:transcribe`（及可选 `/api/ai:suggestTags`）；若未配置 AI、限流或超时，自动降级为「原声附件 + 标签」落库（`仅保存音频`），**绝不丢失任何一段录音**。
- **忠实还原录音时刻**：无论延迟多久才联网同步，Memo 的 `createTime` / `updateTime` 均精确锁定为开口录音的那一刻。

---

## 架构与离线防丢同步流

```mermaid
sequenceDiagram
    participant Watch as Apple Watch (watchOS 10+)
    participant Phone as iPhone 伴生端 (iOS 17+)
    participant Memos as 自建 Memos 26.11+

    Phone->>Memos: GET /api/instance/profile (验证 PAT 与 AI 能力)
    Phone->>Watch: WCSession 上下文 (配置) + userInfo (PAT 存入 Watch Keychain)

    Note over Watch: 点表盘组件 → 抬腕开录/放腕息屏稳录 → .m4a 原子落盘本地 Outbox

    alt 手表蜂窝 / Wi-Fi 直传成功
        Watch->>Memos: 1. 上传 .m4a (直传/分片) → 2. ai:transcribe → 3. POST /api/memos
        Memos-->>Watch: 200 OK (建卡成功)
    else 离线或直传失败
        Watch->>Phone: WCSession.transferFile (.m4a + 元数据)
        Phone->>Memos: 后台上传 → 转写(含降级) → POST /api/memos
        Memos-->>Phone: 200 OK (建卡成功)
        Phone->>Watch: transferUserInfo 回执 (标记已同步)
    end
```

---

## 快速开始（本地构建与安装）

### 环境要求
- **macOS 14+**、**Xcode 16+**、**Swift 6**
- **iPhone**（iOS 17+）与 **Apple Watch**（watchOS 10+，仅用手机端也可独立运行）
- 已部署且启用 **HTTPS** 的 **Memos `26.11+`** 服务

### 1. 克隆项目并配置本地 `.xcconfig`

项目采用标准的 `.xcconfig` 配置分层，公开仓库不含任何个人签名与域名信息，本机一次配置即可长期无感签名构建：

```bash
git clone https://github.com/clawbotai/MemosEcho.git
cd MemosEcho
cp Config/Local.xcconfig.example Config/Local.xcconfig
```

编辑 `Config/Local.xcconfig`（已加入 `.gitignore`，不会提交到 Git）：

```xcconfig
MEMOSWATCH_BUNDLE_PREFIX = com.yourname.memoswatch
MEMOSWATCH_DEVELOPMENT_TEAM = YOUR_APPLE_TEAM_ID
MEMOSWATCH_DEFAULT_SERVER_URL = https:/$()/memos.your-domain.com
```

> **提示**：`.xcconfig` 文件中 `//` 会被当成注释，请保留 `https:/$()/` 写法，Xcode 构建时会自动展开为 `https://`。
> `Config/Base.xcconfig` 会通过 `#include? "Local.xcconfig"` 自动加载本地覆写，一次性联动 iOS App、Watch App、Watch Widgets、`WKCompanionAppBundleIdentifier` 以及 Keychain 服务名。

### 2. 安装到真机

1. 用 Xcode 打开 `MemosWatch.xcodeproj`（或通过命令行 `xcodebuild` 构建）。
2. 选择 `MemosWatchIOS` Scheme 与已解锁的真机 iPhone，点击运行（`⌘R`）。
3. 内嵌的 Apple Watch 应用与表盘组件会自动同步安装到配对的 Apple Watch。
4. 在手表表盘编辑界面添加「语音闪记」组件（支持角落、圆形、行内、矩形位置）。

### 3. 配置 Memos 服务

1. 登录你的 Memos 网页端，在 **设置 → 我的账号** 创建 **个人访问令牌（PAT）**。
2. 打开手机端 App → **设置** → 填入 HTTPS 服务器地址和 PAT → 点击 **测试并保存**。
   - 令牌仅保存在设备本机 Keychain，并通过 `WatchConnectivity` 同步至配对手表。
3. *（可选）* 在 Memos 网页端 **设置 → AI** 中配置语音转写服务商；未配置时也会自动降级为保留原声附件与标签。

---

## 本地测试与工程维护

```bash
# 运行核心包 26 个离线单元测试（接口解析、分片上传、429 限流退避、接力去重等）
(cd Packages/MemosWatchCore && swift test)

# 运行全量验证（单元测试 + iOS / Watch / Widget 三端编译）
bash Scripts/verify.sh
```

若在 `Apps/` 下增删 Swift 源文件，可直接用零依赖脚本重新生成工程文件（无需 `xcodegen`）：

```bash
python3 Scripts/generate_xcodeproj.py
```

---

## 目录结构

```text
MemosEcho/
├── Config/
│   ├── Base.xcconfig                # 公开默认构建配置（自动可选引入 Local.xcconfig）
│   └── Local.xcconfig.example       # 本地签名与默认服务地址配置模板
├── Packages/
│   └── MemosWatchCore/              # Swift 6 共享核心包（模型、Keychain、Outbox、API、同步引擎与单测）
├── Apps/
│   ├── MemosWatchIOS/               # iPhone 端（极简闪记主页、内联录音、同步队列、设置、音频分享）
│   ├── MemosWatchApp/               # Apple Watch 端（息屏 AAC 录音、触觉反馈、蜂窝/接力队列）
│   └── MemosWatchWidgets/           # watchOS WidgetKit 表盘复杂功能
├── Scripts/
│   ├── generate_xcodeproj.py        # 确定性 Xcode 工程生成脚本
│   └── verify.sh                    # 一键单测与构建验证脚本
└── docs/
    ├── IOS_UI_SPEC_V2.md            # iPhone 端 V2 极简界面规范
    ├── UI_SPEC.md                   # 双端视觉基线规范
    ├── PLAN.md                      # 架构设计与协议契约文档
    └── RESEARCH.md                  # Apple Watch 语音记录调研报告
```

---

## 开源协议

基于 [MIT License](./LICENSE) 开源。
