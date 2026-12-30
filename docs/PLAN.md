# MemosWatch 架构设计与实施计划

> **项目目录**：`MemosWatch/`  
> **目标设备**：Apple Watch SE 2（蜂窝版，watchOS 10+）+ iPhone 伴生端（iOS 17+）  
> **目标后端**：自建 Memos `26.11.3`（`https://memos.example.com`），直接复用原生 AI 语音转写与标签建议  
> **核心场景**：每天下班通勤时间，抬腕一键盲操录下当天发生的事，放腕息屏稳录不中断，弱网/无网零丢失，蜂窝直传或手机接力同步入库。

---

## 1. 产品设计原则与范围边界

### 1.1 设计原则（参考 flomo Watch 并在通勤场景超越它）
1. **单向极速语音收件箱**：Watch 端只做「极速录入 + 本地队列状态」，不堆砌卡片阅读、搜索与重编辑。
2. **Local-First 永不丢录音**：录音先原子落盘到本地 Outbox（`.m4a` + 元数据 JSON），只有 Memos API 返回 `200 OK` 并拿到 `memo.name` 后才标记同步完成。
3. **放腕息屏稳录 + 盲操触觉反馈**：针对 Apple Watch SE 2 无常亮屏（AOD）的特性，用 `UIBackgroundModes: audio` + `AVAudioSession(.playAndRecord)` 保证抬腕开录、放下手腕黑屏继续录；开始/暂停/保存/报错均配差异化 Haptic 触觉反馈。
4. **蜂窝版双通道智能同步**：
   - **主通道（Watch 独立直连）**：蜂窝/Wi-Fi 可达时，Watch 端直接通过 `URLSession` 上传到 `https://memos.example.com`，不带手机也能独立闭环。
   - **兜底通道（iPhone 蓝牙接力）**：手表无独立信号或直传连续失败时，通过 `WCSession.transferFile` 自动交给 iPhone 伴生 App 后台上传；两端共用确定性 `clientRecordID`（存入本地状态与幂等控制），绝不重复建卡。
5. **AI 转写失败不阻断保存**：先上传 `.m4a` 附件，再调 `POST /api/ai:transcribe`；若服务端未配置 AI 转写或网络/模型超时，**自动降级为“保留原始音频附件 + 默认标签”直接创建 Memo**，标记状态为「仅保存音频」，后续可在网页或手机补转写。

### 1.2 MVP 范围 vs 后续迭代
- **Phase 1（MVP，本次落地）**：
  - `MemosWatchCore` 共享核心包（配置模型、Keychain、Outbox 持久化、Memos `26.11.3` API 客户端、同步引擎 + 完整单元测试）
  - **watchOS App**：一键录音主屏、放腕息屏稳录、暂停/继续、快捷场景标签（可选，不选直接存默认标签）、本地 Outbox 队列（查看状态/手动重试/删除）、蜂窝直传 + `WCSession` 双通道
  - **watchOS WidgetKit 表盘复杂功能**：支持 `accessoryCorner`（角落纯麦克风，参考 flomo）、`accessoryCircular`、`accessoryInline`、`accessoryRectangular`，点击通过 `memoswatch://record` 深链直达并自动开始录音
  - **iOS 伴生 App**：配置 Memos 地址（默认 `https://memos.example.com`）、Personal Access Token（存 Keychain）、默认标签（如 `#通勤复盘`）、自动转写 / AI 标签建议开关、一键「测试连接 & 检查 AI 转写状态」、自动推送配置到手表、接收并代传手表接力录音、查看同步历史与失败重试
- **Phase 2（后续可选增强）**：
  - Watch / iOS 端对历史“仅保存音频”记录一键补跑转写
  - App Intents / 快捷指令与 Siri（“嘿 Siri，用 Memos 记录”）
  - 与 Moss 上 `moss-cola` 联动（每晚自动回顾 `#通勤复盘` 笔记）

---

## 2. 技术规格与协议对齐（Memos `26.11.3`）

### 2.1 音频录制编码规格
参考实测 flomo Watch 参数（44.1kHz / 58.6kbps），针对人声转写进一步优化压缩率与传输速度：
- **容器 / 编码**：MPEG-4 Audio (`.m4a`, `kAudioFormatMPEG4AAC`)
- **声道 / 采样率 / 码率**：单声道（Mono）、**24,000 Hz**、**48 kbps**（高质量人声，Whisper / Gemini / OpenAI 识别零损耗）
- **MIME Type**：严格使用 **`audio/mp4`**（已核实 `Memos 26.11.3` `supportedTranscriptionContentTypes` 白名单）
- **体积估算**：约 **360 KB / 分钟**（5 分钟通勤口述仅 ~1.8 MB，10 分钟 ~3.6 MB，远低于 Memos 25 MiB 转写上限与 Nginx 50 MB 上传上限）

### 2.2 Memos `26.11.3` REST API 精确契约
所有认证请求统一携带 `Authorization: Bearer <PAT>`：

| 步骤 | 接口 | 关键字段与行为 |
| :--- | :--- | :--- |
| **0. 连接与 AI 能力探测** | `GET /api/instance/profile` | 返回 `version`、`admin`（验证 Token 有效）、`aiFeatures.transcription`、`aiFeatures.tagSuggestions` |
| **1. 上传音频附件** | `< 1.8 MB`：`POST /api/attachments`<br/>`>= 1.8 MB`：`POST /api/attachments:upload`（1 MB 分片） | `filename`（`watch_yyyyMMdd_HHmmss.m4a`）、`type: "audio/mp4"`、`content`（Base64），返回 `name: "attachments/xxx"` |
| **2. AI 语音转文字** *(开关开启且服务端就绪时)* | `POST /api/ai:transcribe` | Body: `{"audio":{"content":"<base64>","filename":"...","contentType":"audio/mp4"}}`；返回 `{"text":"..."}`。失败/超时不阻断主流程 |
| **3. AI 标签建议** *(可选开关，仅在转写有正文时)* | `POST /api/ai:suggestTags` | Body: `{"content":"<转写正文>"}`；返回 `{"tags":["..."]}`，与默认标签去重合并 |
| **4. 创建 Memo** | `POST /api/memos` | `content`（默认标签 + AI 推荐标签 + 转写正文）、`visibility: "PRIVATE"`、`createTime` & `updateTime`（**精确锁定手表开始录音时刻**，UTC RFC3339）、`attachments: [{"name": "attachments/xxx"}]` |
| **限流容错** | HTTP `429` | 自动解析 `Retry-After` / `retry_after_seconds` 退避重试 |

### 2.3 双端配置与防丢同步流

```mermaid
sequenceDiagram
    participant iOS as iPhone 伴生端
    participant Watch as Apple Watch SE 2 (蜂窝)
    participant Memos as Memos 26.11.3 (Moss)

    iOS->>Memos: GET /api/instance/profile (测试 Token & AI 状态)
    Memos-->>iOS: 200 OK (transcription: true/false)
    iOS->>Watch: WCSession updateApplicationContext (URL + 标签 + 开关) + transferUserInfo (Token 同步入 Watch Keychain)

    Note over Watch: 下班通勤：点表盘麦克风 → 抬腕开录 → 放腕息屏稳录 → 停止保存
    Watch->>Watch: 写入 Outbox (.m4a + recordedAt + UUID)

    alt Watch 蜂窝/Wi-Fi 可用
        Watch->>Memos: 1. 上传 .m4a → 2. ai:transcribe → 3. (可选) suggestTags → 4. POST /api/memos
        Memos-->>Watch: 200 OK (memos/xxx)
        Watch->>Watch: 标记 synced，可选清理本地大文件
    else Watch 离线 / 直传失败
        Watch->>iOS: WCSession.transferFile(.m4a + metadata)
        iOS->>iOS: 写入 iPhone Outbox（按 UUID 幂等去重）
        iOS->>Memos: 后台 URLSession 执行 1→2→3→4
        Memos-->>iOS: 200 OK (memos/xxx)
        iOS->>Watch: transferUserInfo 回传 synced 状态 (UUID + memoName)
    end
```

---

## 3. 项目目录与工程结构

```text
MemosWatch/
├── README.md                                       # 构建、Xcode 签名配置、真机调试与使用说明
├── docs/
│   ├── PLAN.md                                     # 本架构与实施计划
│   └── RESEARCH.md                                 # flomo Apple Watch 调研与竞品分析报告
├── Scripts/
│   ├── generate_xcodeproj.py                       # 确定性生成 MemosWatch.xcodeproj（零外部依赖，无需 xcodegen）
│   └── verify.sh                                   # 一键验收：swift test + iOS/watchOS 模拟器编译
├── MemosWatch.xcodeproj/                           # 标准 Xcode 16 工程（3 个 Target：iOS App + Watch App + Watch Widget）
├── Packages/
│   └── MemosWatchCore/                             # Swift 6 跨平台核心包 (iOS 17+ / watchOS 10+ / macOS 14+ 测试)
│       ├── Package.swift
│       ├── Sources/MemosWatchCore/
│       │   ├── Models/
│       │   │   ├── AppConfig.swift                 # 配置、默认标签、同步与转写开关、预设快捷标签
│       │   │   └── RecordingItem.swift             # Outbox 条目模型、状态机（pending/uploading/relayed/synced/failed）
│       │   ├── Storage/
│       │   │   ├── KeychainStore.swift             # Security.framework 封装（iOS & watchOS 通用，仅存本机）
│       │   │   └── OutboxStore.swift               # 线程安全 actor 持久化队列与音频文件生命周期管理
│       │   ├── API/
│       │   │   └── MemosAPIClient.swift            # Memos 26.11.3 全接口 + 分片上传 + 429 重试
│       │   └── Sync/
│       │       └── SyncEngine.swift                # 上传→转写(含降级)→标签建议→建 Memo 全流程编排
│       └── Tests/MemosWatchCoreTests/
│           └── MemosWatchCoreTests.swift           # 单元测试（URLProtocol Mock，覆盖所有分支）
└── Apps/
    ├── MemosWatchIOS/                              # iOS 17+ 轻量伴生 App
    │   ├── Info.plist
    │   ├── MemosWatchIOSApp.swift
    │   ├── Connectivity/PhoneConnectivityManager.swift
    │   └── Views/
    │       ├── ContentView.swift
    │       ├── SettingsView.swift                  # URL/Token/默认标签/AI 状态检测/一键同步配置到手表
    │       └── OutboxView.swift                    # 接力队列查看、转写预览、失败重试、清理缓存
    ├── MemosWatchApp/                              # watchOS 10+ 独立录音 App (Apple Watch SE 2)
    │   ├── Info.plist                              # UIBackgroundModes: audio, NSMicrophoneUsageDescription, URL Scheme
    │   ├── MemosWatchApp.swift                     # memoswatch://record 深链拉起自动开录
    │   ├── Audio/WatchAudioRecorder.swift          # AVAudioSession 放腕息屏稳录 + 电平监测 + 触觉反馈
    │   ├── Connectivity/WatchConnectivityManager.swift
    │   └── Views/
    │       ├── RecorderView.swift                  # 极简大按钮主屏：录音/暂停/保存 + 快捷标签 + 待同步角标
    │       └── WatchOutboxView.swift               # 手表端本地队列与手动重传
    └── MemosWatchWidgets/                          # watchOS WidgetKit 表盘复杂功能
        ├── Info.plist
        └── MemosWatchWidgets.swift                 # Corner / Circular / Inline / Rectangular，点击直达录音
```

---

## 4. 分阶段实施步骤与验收标准

### 阶段 1：`MemosWatchCore` 核心包与单元测试
- 实现 `AppConfig`、`RecordingItem`、`KeychainStore`、`OutboxStore`、`MemosAPIClient`、`SyncEngine`。
- 编写 `MemosWatchCoreTests`，覆盖：
  - `GET /api/instance/profile` 解析（含 `aiFeatures`）
  - 小音频直传 `/api/attachments` 与大音频分片 `/api/attachments:upload`
  - 正常链路（上传 → 转写 → 标签建议 → 建 Memo，验证 `createTime` 精确等于 `recordedAt`）
  - **降级链路**：转写返回 `FailedPrecondition` / 超时时仍成功上传音频并创建 Memo，记录降级提示
  - HTTP `429` 限流退避重试
  - Outbox 持久化读写、状态流转与幂等防重
- **验收**：`cd Packages/MemosWatchCore && swift test` 全部通过（0 warning / 0 failure）。

### 阶段 2：iOS 伴生 App + watchOS 录音 App + WidgetKit 表盘组件
- **Watch App**：实现 `WatchAudioRecorder`（`AVAudioSession(.playAndRecord)` + 息屏持续录制 + `WKInterfaceDevice.current().play(...)` 触觉反馈）、`RecorderView`（主屏极简大圆按钮 + 计时 + 轻量电平指示 + 暂停/完成 + 可选快捷标签）、`WatchOutboxView`、`WatchConnectivityManager`（蜂窝直传优先 + 失败转 `transferFile`）。
- **Watch Widgets**：实现 4 种表盘家族组件（默认纯麦克风风格，无多余信息干扰），点击触发 `memoswatch://record` 深链自动开录。
- **iOS Companion App**：实现 `SettingsView`（URL 默认 `https://memos.example.com`、SecureField Token、默认标签 `#通勤复盘`、快捷标签配置、AI 开关、一键测试连接并展示服务端 `transcription` / `tagSuggestions` 就绪状态、手表连接与配置同步状态）、`OutboxView`、`PhoneConnectivityManager`（下发配置 + 接收手表 `transferFile` 代传并回传同步结果）。

### 阶段 3：Xcode 工程生成与双端模拟器编译验收
- 编写 `Scripts/generate_xcodeproj.py` 生成标准 `MemosWatch.xcodeproj`（正确绑定 iOS App → Embed Watch Content → Watch App → Embed App Extensions → Watch Widget Extension，并关联本地 Swift Package `MemosWatchCore`）。
- 编写 `Scripts/verify.sh` 执行全量验证：
  1. `swift test`（`MemosWatchCore` 单元测试）
  2. `xcodebuild -project MemosWatch.xcodeproj -scheme MemosWatchIOS -destination 'generic/platform=iOS Simulator' CODE_SIGNING_ALLOWED=NO build`
  3. `xcodebuild -project MemosWatch.xcodeproj -scheme MemosWatchApp -destination 'generic/platform=watchOS Simulator' CODE_SIGNING_ALLOWED=NO build`
- **验收**：全部单元测试通过 + iOS 与 watchOS（含 WidgetKit）模拟器零报错构建通过。

### 阶段 4：真机安装与联调指引（交由你一键跑通）
- 在 Xcode 打开 `MemosWatch.xcodeproj`，为 3 个 Target 选上你的 Apple Team（自动签名），Bundle ID 统一前缀（如 `com.example.memoswatch`）。
- 在 https://memos.example.com → **设置 → AI** 配好语音转写服务商（或先不配，测试纯音频降级模式也能跑通）。
- 连上 iPhone & Apple Watch SE 2 真机运行，添加表盘角落麦克风组件，实测：**点击表盘 → 放腕息屏走 1 分钟 → 抬腕结束 → 检查 Memos 网页出现带音频与转写文本的 `#通勤复盘` 笔记**。

---

## 5. 潜在风险与应对

| 风险点 | 应对策略 |
| :--- | :--- |
| **Apple Watch SE 2 放腕息屏录音被系统挂起** | `Info.plist` 声明 `UIBackgroundModes: ["audio"]`；必须在前台激活 `AVAudioSession(.playAndRecord)` 并启动 `AVAudioRecorder`；息屏状态下降低 UI 刷新频率，避免触发 watchOS 看门狗 |
| **手表蜂窝网络切换 / 地铁隧道断网** | 音频先写死本地 Outbox；Watch 蜂窝直传超时或断网时自动回退 `WCSession.transferFile` 交由 iPhone 后台代传，网络恢复自动续传 |
| **手表与 iPhone 同时触发导致重复创建 Memo** | 每条录音生成唯一 `UUID`（`recordingId`），iPhone 接力接收后立即接管所有权并在完成后通过 `transferUserInfo` 回执通知 Watch 标记已同步 |
| **Memos 服务端未配 AI 或单次转写失败** | 探测 `/api/instance/profile` 的 `aiFeatures.transcription`；即使开启转写，调用失败时自动降级为「仅附件 + 默认标签」落库，绝不丢录音 |
| **免费 Apple ID 真机签名 7 天过期** | 工程默认配置 Automatic Signing，如有付费开发者账号可全年有效或走 TestFlight；若为免费账号，Xcode 定期重新点一次 Run 即可刷新签名 |
