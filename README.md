<div align="center">

<img src="./Apps/MemosWatchApp/AppIcon1024.png" width="96" height="96" alt="MemosEcho App Icon" />

# MemosEcho

**Minimalist native iOS & Apple Watch voice and flash-note client for self-hosted [Memos](https://github.com/usememos/memos) `26.11+`.**

Raise your wrist to capture thoughts offline, write or record effortlessly on iPhone, share audio anywhere, and sync reliably to your own Memos server with native AI transcription.

<p>
  <a href="https://swift.org"><img src="https://img.shields.io/badge/Swift-6.0-F05138?style=flat-square&logo=swift&logoColor=white" alt="Swift 6.0" /></a>
  <img src="https://img.shields.io/badge/iOS-17%2B-000000?style=flat-square&logo=apple&logoColor=white" alt="iOS 17+" />
  <img src="https://img.shields.io/badge/watchOS-10%2B-000000?style=flat-square&logo=apple&logoColor=white" alt="watchOS 10+" />
  <img src="https://img.shields.io/badge/Memos-26.11%2B-30CF79?style=flat-square" alt="Memos 26.11+" />
  <a href="./LICENSE"><img src="https://img.shields.io/badge/License-MIT-blue?style=flat-square" alt="MIT License" /></a>
</p>

**English** | [简体中文](./README.zh-CN.md)

</div>

---

## Preview

### iPhone — Minimalist Flash Notes, Inline Voice & Audio Sharing

![MemosEcho iPhone UI Preview](./docs/assets/ios-preview.png)

### Apple Watch — Wrist-Raise Voice Capture & Offline Queue

![MemosEcho Apple Watch UI Preview](./docs/assets/watch-preview.png)

---

## Why MemosEcho?

Most mobile clients focus on browsing and editing long notes. **MemosEcho** is built strictly around **zero-friction capture** across both iPhone and Apple Watch — inspired by the calm, restrained minimalism of flomo, backed 100% by your own self-hosted Memos instance:

### iPhone App (`MemosWatchIOS`)
- **Calm, distraction-free UI**: ~97% neutral monochrome canvas (`#F5F5F5` / `#FFFFFF`) with `#30CF79` reserved strictly for primary actions and active toggles.
- **Instant text & inline voice capture**: Type quick notes with expandable `#tag` shortcuts, or switch smoothly into an inline voice recorder with live waveform and pause/resume — without leaving the feed.
- **One-tap audio sharing to other apps**: Export any locally retained `.m4a` recording via the native iOS Share Sheet (AirDrop, WeChat, Files, Notes, Voice Memos) with clean human-readable filenames (`memos-yyyyMMdd-HHmm-tag.m4a`) and automatic temporary file cleanup.
- **Unified sync queue & Watch relay**: Automatically receives recordings relayed from Apple Watch via `WatchConnectivity`, retries failed uploads, and synchronizes server settings & Keychain PAT securely to the watch.

### Apple Watch App & Complications (`MemosWatchApp` + `MemosWatchWidgets`)
- **Watch face one-tap launch**: Native WidgetKit complications (`Corner`, `Circular`, `Inline`, `Rectangular`) deep-linking via `memoswatch://record` to start recording immediately.
- **Screen-off continuous recording**: Uses `AVAudioSession (.playAndRecord)` + `UIBackgroundModes: audio` so you can tap record, lower your wrist (screen off), talk for 1–30 minutes on a commute, and raise your wrist to finish — with distinct haptic feedback.
- **Dual-channel cellular + iPhone relay**: Uploads directly over Watch Cellular/Wi-Fi first; if offline or direct upload fails, seamlessly hands off via `WCSession.transferFile` to iPhone with UUID-based deduplication.
- **Voice-optimized AAC encoding**: `16 kHz / 32 kbps` Mono AAC (`.m4a`, `audio/mp4`) keeps a 30-minute voice log around ~7.2 MB with chunked upload (`/api/attachments:upload`) for files ≥ 1.8 MB.

### Native Memos `26.11+` Integration (`MemosWatchCore`)
- **Zero third-party dependencies**: Pure Swift 6 + SwiftUI + Foundation (`MemosWatchCore` Swift Package with 26 offline unit tests).
- **Resilient AI transcription fallback**: Calls `/api/ai:transcribe` and optional `/api/ai:suggestTags` when enabled on your Memos server. If AI is unconfigured, rate-limited, or times out, MemosEcho still saves your original audio attachment + tags as a private memo (`.syncedAudioOnly`) — **never losing a recording**.
- **True recording timestamps**: Preserves the exact moment you started speaking (`createTime` / `updateTime`), even if synced hours later.

---

## Architecture & Sync Flow

```mermaid
sequenceDiagram
    participant Watch as Apple Watch (watchOS 10+)
    participant Phone as iPhone Companion (iOS 17+)
    participant Memos as Self-Hosted Memos 26.11+

    Phone->>Memos: GET /api/instance/profile (verify PAT & AI features)
    Phone->>Watch: WCSession context (config) + userInfo (PAT → Keychain)

    Note over Watch: Tap complication → record screen-off → persist local .m4a Outbox

    alt Watch Cellular / Wi-Fi direct sync
        Watch->>Memos: 1. Upload .m4a (direct or chunked) → 2. ai:transcribe → 3. POST /api/memos
        Memos-->>Watch: 200 OK (memo created)
    else Offline or direct upload failed
        Watch->>Phone: WCSession.transferFile (.m4a + metadata)
        Phone->>Memos: Background upload → transcribe (with fallback) → POST /api/memos
        Memos-->>Phone: 200 OK (memo created)
        Phone->>Watch: transferUserInfo receipt (mark synced)
    end
```

---

## Quick Start (Build & Install)

### Requirements
- **macOS 14+**, **Xcode 16+**, **Swift 6**
- **iPhone** running iOS 17+ and **Apple Watch** running watchOS 10+ (optional if using iPhone only)
- A self-hosted **Memos `26.11+`** instance accessible over **HTTPS**

### 1. Clone & Configure Local Signing (`.xcconfig`)

Personal signing settings are intentionally separated via Xcode `.xcconfig` layering so you can build locally without polluting Git:

```bash
git clone https://github.com/clawbotai/MemosEcho.git
cd MemosEcho
cp Config/Local.xcconfig.example Config/Local.xcconfig
```

Edit `Config/Local.xcconfig` (already in `.gitignore`):

```xcconfig
MEMOSWATCH_BUNDLE_PREFIX = com.yourname.memoswatch
MEMOSWATCH_DEVELOPMENT_TEAM = YOUR_APPLE_TEAM_ID
MEMOSWATCH_DEFAULT_SERVER_URL = https:/$()/memos.your-domain.com
```

> **Tip**: In `.xcconfig` files, `//` starts a comment — keep `https:/$()/` so Xcode expands it cleanly into `https://`.
> `Config/Base.xcconfig` automatically loads `Local.xcconfig` via `#include? "Local.xcconfig"`, wiring Bundle IDs across `MemosWatchIOS`, `MemosWatchApp`, `MemosWatchWidgets`, `WKCompanionAppBundleIdentifier`, and Keychain service names automatically.

### 2. Run on Device

1. Open `MemosWatch.xcodeproj` in Xcode (or build via `xcodebuild`).
2. Select the `MemosWatchIOS` scheme targeting your connected & unlocked iPhone, then click **Run (`⌘R`)**.
3. The embedded Apple Watch app and WidgetKit complications install automatically onto your paired Apple Watch.
4. On Apple Watch, edit your watch face and add the **语音闪记** complication to any corner, circular, inline, or rectangular slot.

### 3. Configure Memos Server

1. In your Memos web UI, create a **Personal Access Token (PAT)** under **Settings → My Account**.
2. Open the app on iPhone → **Settings** → enter your HTTPS server URL and PAT → tap **测试并保存** (*Test & Save*).
   - Your PAT is stored strictly in iOS/watchOS **Keychain** (device-only) and synced to your paired Watch via `WatchConnectivity`.
3. *(Optional)* In Memos web UI → **Settings → AI**, configure a speech transcription provider for automatic audio-to-text. Without it, MemosEcho automatically falls back to saving audio attachments with tags.

---

## Testing & Verification

Run the Swift Package unit tests and full 3-target Xcode build check:

```bash
# Core unit tests (26 offline tests covering API, chunked upload, 429 retry, outbox dedup)
(cd Packages/MemosWatchCore && swift test)

# Full verification script (Core tests + iOS / Watch / Widget build)
bash Scripts/verify.sh
```

If you add or remove Swift source files under `Apps/`, regenerate `MemosWatch.xcodeproj` deterministically (no external tools like `xcodegen` required):

```bash
python3 Scripts/generate_xcodeproj.py
```

---

## Project Structure

```text
MemosEcho/
├── Config/
│   ├── Base.xcconfig                # Sanitized public defaults + optional Local.xcconfig include
│   └── Local.xcconfig.example       # Template for personal Team ID, Bundle ID & default server URL
├── Packages/
│   └── MemosWatchCore/              # Shared Swift 6 core (Models, Keychain, Outbox, Memos API, SyncEngine, Tests)
├── Apps/
│   ├── MemosWatchIOS/               # iPhone app (minimal flomo-style feed, inline recorder, queue, settings, audio share)
│   ├── MemosWatchApp/               # Apple Watch app (screen-off AAC recorder, haptics, cellular/relay outbox)
│   └── MemosWatchWidgets/           # watchOS WidgetKit watch face complications
├── Scripts/
│   ├── generate_xcodeproj.py        # Zero-dependency deterministic Xcode project generator
│   └── verify.sh                    # Unit test & build verification runner
└── docs/
    ├── IOS_UI_SPEC_V2.md            # iPhone V2 minimalist UI specification
    ├── UI_SPEC.md                   # Dual-platform design baseline
    ├── PLAN.md                      # Architecture & protocol design notes
    └── RESEARCH.md                  # Apple Watch voice-memo workflow research
```

---

## License

Released under the [MIT License](./LICENSE).
