# MemosWatch

在 Apple Watch SE 2 上录音，直传自建 Memos 26.11.3。直传失败时，已激活的 WatchConnectivity 会把音频交给配对的 iPhone 代传。iPhone 提供配置和接力队列，手表直传成功的记录只在手表队列和 Memos 网页可见。

## 构建与验收

需要 Swift 6、完整的 Xcode 16 及匹配的 iOS 和 watchOS 模拟器组件。部署目标为 iOS 17、watchOS 10。核心包可在 macOS 14 及以上测试。工程已生成，无第三方包依赖。

在项目根目录执行以下命令。

```sh
(cd Packages/MemosWatchCore && swift test)
bash Scripts/verify.sh
```

验收脚本先运行离线单元测试，再分别执行两个共享方案的无签名模拟器构建。任一失败都会返回非零退出码。缓存和构建目录在项目的 `build/` 与包的 `.build/` 中。若 Xcode 16.3 提示缺少 watchOS 11.4，在 Xcode 的 Settings → Components 中安装对应模拟器运行时，重跑脚本。即使构建手机方案，嵌入的手表应用也需要匹配的平台组件。

新增或移除应用源文件后，用 Python 3.9 及以上执行 `python3 Scripts/generate_xcodeproj.py`，再跑验收。重新生成会覆盖工程文件及共享方案，包括手工选择的签名团队。日常修改现有源文件无需重新生成。

## 安装到 iPhone 和 Apple Watch SE 2

1. 在 iPhone 上配对手表。将手机连接到 Mac，信任电脑，按设备提示在两端开启开发者模式。首次调试时在 Xcode 的 Devices and Simulators 确认手机与手表均已就绪。
2. 复制本地构建配置模板（`Config/Local.xcconfig` 已加入 `.gitignore`，不会提交到 Git）：
   ```sh
   cp Config/Local.xcconfig.example Config/Local.xcconfig
   ```
   按需填入你自己的 `MEMOSWATCH_BUNDLE_PREFIX`（Bundle ID 前缀）、`MEMOSWATCH_DEVELOPMENT_TEAM`（Apple Team ID）和 `MEMOSWATCH_DEFAULT_SERVER_URL`（注意 `.xcconfig` 中写 `https:/$()/` 避免 `//` 被解析为注释）。
3. 打开 `MemosWatch.xcodeproj`，工程会通过 `Config/Base.xcconfig` 自动加载 `Config/Local.xcconfig` 中的签名团队与 Bundle ID（`MemosWatchIOS`、`MemosWatchApp`、`MemosWatchWidgets` 及手表 `WKCompanionAppBundleIdentifier` 均自动联动，无需手工改多处）。未创建 `Local.xcconfig` 时默认使用 `com.example.memoswatch` 占位配置。
4. 用手机方案选择真机 iPhone，点击运行。在 iPhone 的 Watch 应用中确认 MemosWatch 已安装，然后选择手表方案及配对的 SE，运行并允许麦克风权限。
5. 在表盘编辑界面添加“语音闪记”。支持角落、圆形、行内和矩形位置。点击会通过 `memoswatch://record` 打开应用，默认自动开录。

## 配置 Memos

1. 在 Memos 网页的个人设置中创建个人访问令牌。只在 iPhone 的“设置”里填写服务器地址（默认占位 `https://memos.example.com`）与令牌。服务器地址需使用 HTTPS。更换地址后重新填写对应令牌。
2. 在网页的“设置 → AI”中为语音转写选择可用服务商和转写模型，填写服务商凭据并保存。需要推荐标签时再配置标签建议所需的模型。服务商凭据只在 Memos 服务端配置。
3. 点击手机端“测试连接”，检查版本、管理员标识和两项 AI 能力。测试使用当前输入，点击“保存并同步配置到手表”才会持久化。清空令牌再保存会删除当前服务器的本机令牌并向手表发送删除请求。令牌保存在各自设备的钥匙串内，非敏感设置通过应用上下文同步。已加入传输队列表示等待系统投递。
4. 默认标签为“通勤复盘”，快捷标签用逗号分隔。默认开启语音转写，关闭标签建议与同步后清理音频。转写失败时仍会创建带标签和原声附件的私密笔记，队列显示“仅保存音频”和失败说明。

## 真机验收与恢复

- 点击表盘麦克风，放腕息屏一分钟后抬腕。检查计时、暂停和继续，结束时先写入手表队列，再选标签并点“完成”。在网页核对开始录音时间、标签、可播放时长和转写。取消会丢弃当前录音。
- 手机离开时测试手表蜂窝直传。断开手表互联网后录音，再恢复与手机的连接，检查手机队列与手表回执。标记“已交给手机”的录音由手机负责重试，避免两端同时建卡。
- 手机端可下拉或点“全部重试”，手表端可点待同步计数查看、重传或左滑删除。手机删除未同步接力任务后会通知手表允许重传。清理已同步条目只删除本地记录和音频。
- 手机接收文件时会先复制到本机，并申请后台执行时间。系统可能在长上传完成前挂起应用。重新打开应用或网络恢复后可继续处理本地队列。两端按录音 UUID 去重，Memos 若已经建卡但响应在途中丢失，再次提交仍有重复建卡的风险。
- 单元测试使用模拟响应，无需真实令牌。模拟器编译不能验证息屏录音、触感、蜂窝切换、配对传输或真实 Memos 的 AI 服务。
