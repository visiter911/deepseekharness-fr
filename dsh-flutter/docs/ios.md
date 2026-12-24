# iOS 适配（远程客户端）

日期：2026-12-25。分支：`feat/ios-adaptation`（基于含 Android 图片预览修复的 `bf7b919`）。

## 状态

`dsh-flutter/ios/` 已生成 Flutter iOS Runner 工程（`flutter create --platforms=ios --org com.deepseek --project-name dsh_flutter .`），补齐了 iOS 的 Swift/配置文件。
**已做 Windows 上可做的验证（Dart analyze / 单测 / Swift 静态检查），尚未在 macOS/Xcode 上编译，也未在 iPhone 或 iOS Simulator 实跑。** 首次在 macOS 上构建若有 Swift 编译报错，应先按 Xcode 报错修。

## 首版范围：远程客户端

- iOS 一律走远程内核（即使给了 `DSH_REMOTE=0` 也降级为远程）：没有内置 C++ `libdsh_core`、内置 PowerShell 7、内置 CPython 资产；不应执行 Android 的 `PwshInstaller` / `PythonInstaller` / `DshKernel.create`。
- 仍是同一套 Flutter UI/DshClient：会话、聊天、Markdown、图片预览、工具与设置均复用。
- 连接参数是**构建期** `--dart-define`；当前没有 `DSH_BASE_URL`/`DSH_TOKEN` 的运行时设置页。缺失/非法时启动页显示“无法启动远程模式”的说明（不再静默停在正在连接）。
- iOS 15.0+；Bundle id 为 `com.deepseek.dshFlutter`；主屏显示名 `DSH`（与 Android `android:label="DSH"` 对齐）。

## 在 macOS / Xcode 上构建

要求：macOS、Xcode（含 Command Line Tools）、Flutter 3.50.1 / Dart 3.14.0。本项目走 Flutter 3.50 的 Swift Package Manager（SPM），**不要添加 `ios/Podfile` 或运行 `pod install`**。

```bash
cd dsh-flutter
flutter pub get

# iOS Simulator（Mac 本机 host；127.0.0.1 可直接到达 Mac）
flutter run \
  --dart-define=DSH_REMOTE=1 \
  --dart-define=DSH_BASE_URL=http://127.0.0.1:18099 \
  --dart-define=DSH_TOKEN=<ticket>
```

- 真机：`DSH_BASE_URL` 改成手机可达的电脑 LAN 地址（不要用 127.0.0.1），`DSH_TOKEN` 用电脑端实际 ticket；首次直连局域网会弹“本地网络”权限，须允许。
- 真机还须在 Xcode 里为 Runner 设置 Signing Team（`open ios/Runner.xcworkspace`）；模拟器不需要签名。Flutter 3.50 用 SwiftPM 自动接入插件，不需要 `pod install`。
- iOS 上 `DSH_REMOTE=1` 可省略（代码会强制远程）；显式写上便于和 Android 共用一条命令。
- `Info.plist` 已加 `NSLocalNetworkUsageDescription` 与 ATS 本地网络/`localhost` HTTP 例外；公网远程应使用系统信任的 HTTPS。

## 原生层（Swift）

`ios/Runner/DshNativeBridge.swift`（经 `AppDelegate` 在 `didInitializeImplicitFlutterEngine` 注册）提供与 Android 同名的三个 `FlutterMethodChannel`：

| 通道 | 方法 | iOS 行为 |
|---|---|---|
| `dsh/paths` | `appSupportDir` | `~/Library/Application Support/dsh`（持久，确保存在） |
| | `externalFilesDir` | `~/Documents/dsh`（Info.plist 开了 Files 可见） |
| | `sharedStorageRoot` | `nil`（iOS 没有 host 可用的共享根；Dart 的全访问入口会给出提示） |
| | `sslDebug` | 同形字符串（iOS 用 Security.framework，无自管 CA 库） |
| | `hasAllFilesAccess` | `true`（沙盒语义；远端访问权限仍由 host 决定） |
| `dsh/files` | `pickImages` | PHPicker：图片+视频多选；图片按 Android 同口径压成 JPEG（≤1568px / 300KB 目标），视频原样落盘；返回 `List<Map>`（`uri,name,size,mimeType,path`） |
| | `pickFiles` | UIDocumentPicker 多选，复制到 `Application Support/dsh/picked` |
| | `grantFiles` | Swift 有实现，但 iOS 的 Dart 入口已早退禁用（见下） |
| `dsh/permissions` | `openAllFilesAccessSettings` | 打开本 App 系统设置，不抛 |
| | `getPermissionStatus` / `requestPermissions` | 返回 `{granted, results}`；覆盖 camera / microphone / photos / notifications |

`Info.plist` 另含：相机、麦克风、相册（读/写）用途说明；`UIFileSharingEnabled` 与 `LSSupportsOpeningDocumentsInPlace`；本地网络用途说明；ATS `NSAllowsLocalNetworking` + `localhost` 例外。未使用 Bonjour（不声明 `NSBonjourServices`）。

## iOS 上明确关闭/降级的 Android-only 功能

- **授权文件给 Agent**：iOS 远程模式下工作区根是电脑 host 的路径，iOS 沙盒写不到，Swift 的 SAF 语义不成立；Dart 在 `_grantFilesToAgent()` 入口早退，提示改用“选择文件”随消息上传，不调用 `grantFiles`。
- **全访问（不限工作区）**：iOS 的 `sharedStorageRoot` 返回 nil，Dart 会提示“当前平台没有可用的共享存储根”，不会把设备路径发给 host。
- **内置内核 / pwsh / CPython**：未移植到 iOS，iOS 只能远程连接电脑上的 DSH host。

## 宿主导入兼容（0.4 远程 host）

旧 Flutter 引导只认 `llm.base_url` / `models.providers`；当前 0.4 host 的 `settings/describe` 改为 `llm-pi-ai`、`llm-deepseek`（含 camelCase `baseURL`）、`agent-default-model`。`lib/dsh/model_setup.dart` 已做兼容检测：识别到已有 provider/models/default 时不再误弹引导页（否则 0.4 host 的 `settings/update llm` 会被拒）。**只做检测，未重做 0.4 host 的“首次模型配置”引导**；没配置过的 0.4 host 应先在电脑端配置好模型。

## 本次已验证 / 未验证

| 项目 | 结果 |
|---|---|
| `flutter analyze --no-pub --no-fatal-infos` | 退出 0；35 条均为既有 info，无 error / warning |
| `flutter test test/dsh/boot_mode_test.dart test/dsh/model_setup_test.dart` | 20 条通过 |
| 全量 Flutter 测试 | 2765 通过、1 失败；唯一失败仍是 `test/css/cascade_test.dart` 的 `setUpAll` 找不到外部参考仓库 `../deepseek-harness/.../SettingsRoot.module.css`（与本次改动无关） |
| Swift 静态检查（无 Xcode） | 成员重复扫描 0、括号平衡、两个 delegate extension 在类外顶层；Info.plist XML 合法；pbxproj 的 Swift fileRef/build file/Sources/group 4 处引用齐全 |
| Xcode 编译 / iOS Simulator 启动 | **已验证**：GitHub Actions run `51663966801`（commit `0e3e799`，`macos-15` + Xcode + Flutter 3.50.1）`flutter build ios --simulator --debug` 通过，并在 iPhone Simulator boot/install/launch 成功；启动截图作为 `ios-simulator-launch` artifact 上传。 |
| 真机 / 真实 host 端到端 | **未验证**：CI 使用占位 `DSH_BASE_URL`（无 host），首屏显示“会话不可用”属预期；文件选择/权限通道、真实连接和图片发送未在该 CI 覆盖。 |

## GitHub Actions macOS CI（本次新增）

`.github/workflows/ios-ci.yml` 在推送到 `feat/ios-adaptation` 或手动 `workflow_dispatch` 时运行，使用 `macos-15` + Xcode + Flutter 3.50.1：

1. `flutter pub get`（Swift Package Manager，无 Podfile / CocoaPods 步骤）；
2. `flutter analyze --no-pub --no-fatal-infos` 与 `boot_mode` / `model_setup` 20 条单测；
3. `flutter build ios --simulator --debug --no-pub`（用占位的 `DSH_BASE_URL`/`DSH_TOKEN`，不连接真实 host）；
4. 选择一个可用 iPhone Simulator：boot → install `build/ios/iphonesimulator/Runner.app` → launch → 截图到 `build/ios-simulator-launch.png`，并上传 `ios-simulator-launch` artifact。

2026-12-25 的 Actions run `51663966801` 在 `macos-15` + Xcode + Flutter 3.50.1 上全部步骤通过（8m43s；含 SwiftPM 编译、模拟器启动与截图上传）。这证明了 iOS 工程/Swift 编译和 App 启动；因 CI 无 host，启动后的首屏显示“会话不可用”，不代表远程连通已验证。CI 不需要 Apple 证书（仅 simulator），不能替代真机签名 / TestFlight。

## 仍需补做的运行验证


1. CI 已通过 simulator 构建与启动；下一步需在 iOS Simulator 或真机用**真实 `DSH_BASE_URL`/`DSH_TOKEN`** 连接 host，验证会话列表、发消息与图片上传/缩略图/点开原图。
2. 验证三个 Swift 通道的真实交互：PHPicker 选图片/视频（含>512MiB 跳过路径）、UIDocumentPicker 选文件、权限快照与提示、`grantFiles`/全访问的 iOS 早退、本地网络权限弹窗和文件共享。
3. 签真机需要 Apple Developer Team / 描述文件；如要上架/分发另需图标、隐私清单等，此分支未做。
