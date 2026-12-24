# DSH Android 客户端（Flutter 版）

> iOS 远程客户端适配见 [docs/ios.md](docs/ios.md)：iOS 强制远程内核（无内置 C++ 内核/pwsh/CPython），需在 macOS/Xcode 上实编与真机验证。

日期：2026-11-20    Flutter 3.50.1 / Dart 3.14.0 / Impeller (OpenGLES)

## 结论

**Flutter 版已端到端跑通**：连接内核 → 换 Cookie → 创建会话 → 双流（`$events` + `session/follow`）→
发消息 → 流式回复 → Markdown 渲染。

视觉已按原版源码逐项重做（见「观感对齐」一节）：字体、字号、行高、圆角、
间距、气泡色、图标几何全部取自 `packages/client/**/*.module.css` 的真实值，
不再是估的。

## 证据截图（18 张）

| 文件 | 说明 |
|---|---|
| `proofs/p-ref-hero.png` | **原版 WebView 版**，同 AVD 同分辨率，用作逐像素参照 |
| `proofs/p-light.png` | 本版亮色首屏（rail + hero + 工作区 + 输入卡 + 审批卡） |
| `proofs/p-dark.png` | 本版暗色首屏（token 逐条核实） |
| `proofs/p-rail-chat.png` | 对话：气泡、Markdown w700 标题、思考行 |
| `proofs/p-trajectory.png` | 轨迹页：三泳道时间总览 + 账本行 |
| `proofs/p-preset.png` | agent preset 菜单（名称 + 描述双行） |
| `proofs/p-menu.png` | 权限下拉（三档 + 对勾） |
| `proofs/p-question.png` | **问答面板**（选项 + 描述 + 选中态 + 提交） |
| `proofs/p-approval.png` | **工具审批面板**（真实 Win32 权限原因） |
| `proofs/p-anim-idle.png` | 发送按钮常态 |
| `proofs/p-anim-pressed.png` | 发送按钮按下态（像素实测 30×30 → 26×26） |
| `proofs/p-a16-hero.png` | Android 16 首屏 |
| `proofs/p-a16-chat.png` | Android 16 对话 |
| `proofs/p-a16-drawer.png` | Android 16 会话抽屉 |
| `proofs/p-a16-reasoning-open.png` | Android 16 思考展开 |
| `proofs/p-a16k-hero.png` | **Android 16 + 16KB 页**首屏 |
| `proofs/p-a16k-chat.png` | **Android 16 + 16KB 页**对话 |
| `proofs/p-a16k-session.png` | **Android 16 + 16KB 页**思考摘要 |
## 目录

```
dsh-flutter/
  lib/
    main.dart                  入口，--dart-define 传 baseUrl/token
    dsh/theme.dart             设计 token（色阶 / 语义别名 / 排版 / 圆角）
    dsh/icons.dart             23 个原版矢量图标 + 品牌鱼（SVG path 直转）
    dsh/models.dart            会话事件 / 聊天行模型
    dsh/client.dart            状态机：RPC + 4 条 WS 流 + 折叠（核心，1058 行）
    dsh/session_info.dart      会话列表项
    dsh/workspace_info.dart    工作区（WorkspaceView）
    dsh/trajectory.dart        轨迹投影（TrajectoryFold）
    dsh/question.dart          问答 / 审批请求模型
    ui/chat_metrics.dart       宽度轴（对应原版 --dsh-chat-content-width 变量组）
    ui/motion.dart             按下反馈 / 消息入场 / 减少动效开关
    ui/rail.dart               56px 左侧图标栏
    ui/chat_page.dart          聊天页（顶栏 / hero / 消息列 / 输入卡 / 回到底部）
    ui/chat_row.dart           单行渲染（气泡 / markdown / 思考 / 工具）
    ui/composer_controls.dart  输入卡控件行（+ / 权限 / Plan / 模型 / 发送）
    ui/menu.dart               下拉菜单（MenuAnchor + 自绘面板）
    ui/agent_preset.dart       agent preset 胶囊
    ui/view_tabs.dart          视图 tab 行（对话 / 轨迹）
    ui/trajectory_view.dart    轨迹账本 + 行检查器
    ui/trajectory_timeline.dart 三泳道时间总览
    ui/question_panel.dart     交互问答面板
    ui/approval_panel.dart     工具审批面板
    ui/session_drawer.dart     会话列表 + 新建 + 刷新 + 模型下拉
  probes/                      取证脚本（README 引用的两个）
  proofs/                      实跑截图 18 张
```

## 观感对齐（对着真机原版逐像素核）

**这一轮的方法变了**：把原版 WebView 版装在同一台 AVD
（320×640 / 160dpi）上，同分辨率截图，再用脚本逐像素量差异。
之前只读 CSS 源码，读对了值但对不齐布局。

## 第二轮对齐（并发三路规格提取）

这轮我并行派了三个只读 subagent 分头提取原版规格，各自输出带文件行号的表：

| subagent | 覆盖 | 关键产出 |
|---|---|---|
| `spec-composer` | 输入卡按钮行 | 三个 chip 的全部尺寸、三档禁用语义、560/460 两级断点 |
| `spec-hero` | hero 与工作区虚线态 | 虚线框画在 `::after`、`inset: 0`、`border-box`、1px dashed |
| `spec-chat` | 消息区与视图 tab | 宽度轴公式、`--dsh-chat-flow-gap` 的 4/12/16/44 分级 |

### 由规格直接落地的改动

| 项 | 之前 | 现在 | 依据 |
|---|---|---|---|
| 视图 tab 行 | 无 | **对话 / 轨迹，13/16/w500，活动条 2px 圆角 2、左右 10、bottom -1** | `ConversationRoot.module.css` `.tab` |
| 输入卡控件行 | 只有 + 和发送 | **+ / 只读 chip / Plan chip / 模型触发器 / 发送** | `InputBar.tsx` `.row` |
| 控件尺寸 | 无规格 | **按钮 32×32、chip 高 28、圆角 8/999、图标 14/16** | 逐条实测 |
| 间距 | 12 固定 | **12，容器 ≤560 时 8** | `@container (max-width: 560px)` |
| 权限 chip | 无 | 透明底、secondary 字、w500、`padding: 0 4 0 12`、max-w 220 | `PermissionSelect.module.css` |
| Plan chip | 无 | **常驻 tertiary 底色 + business 主色字**、w500、`padding: 0 8`、min-w 34 | `PlanModeControl.module.css` |
| 模型触发器 | 无 | 高 28、`padding: 0 4 0 8`、**w400**（比 chip 轻一档）、max-w 360 | `ModelSelect.module.css` |
| 虚线框 | 无 | **1px dashed、圆角 28、`inset: 0`（描边全在内侧）、hover 变蓝** | `InputBar .cardWorkspaceTrigger` |
| 占位态控件 | 全部显示 | **只留 + 与发送**（原版 `.tools[hidden]` / `.standardControls[hidden]`） | `InputBar.tsx` |
| 宽度轴 | 硬编码内边距 | **`ChatMetrics`：contentWidth / cardMaxWidth / sideClearance / dockInset / fontDelta** | `ConversationRoot .body` 变量组 |
| 消息间距 | 统一 8 | **4 / 12 分级**（助手回复行前后 12） | `--dsh-chat-flow-gap` |
| 发送图标 | 描边箭头 | **填充箭头**（原版 `fill="currentColor"`） | `InputBar.tsx` |

### 三档禁用语义（原版三处不同，不能合并）

| 控件 | 禁用表现 |
|---|---|
| `+` / 发送 | opacity **0.5** / **0.4** |
| Plan chip | opacity **0.6** |
| 权限 chip / 模型触发器 | **只换字色**（`label-dimmed`），不降透明度 |

### 踩到的一个 Flutter 陷阱

`Stack` 如果只有 `Positioned` 子元素，在无约束方向（`Row` 里是无界宽度）会塌缩成 0 尺寸，
整个 tab 行完全不渲染。必须让至少一个子元素是非定位的。已在 `view_tabs.dart` 注释记录。
### 差得最远的一处：左侧图标栏（rail）

原版在窄屏下**不是顶栏汉堡菜单**，而是 `ui-sidebar` 的 collapsed 形态——
56px 宽的一条图标栏，贯穿整个高度。之前完全没有这一块，这是观感差距的主因。

实测参数（脚本量的，不是猜的）：

| 项 | 原版实测 | 本版 |
|---|---|---|
| rail 宽度 | **56px**（分隔线在 x=55） | 56 |
| rail 底色 | `rgb(249,250,251)` | `nb50` = 同值 |
| 分隔线 | `rgb(219,220,220)` @ 0.5px | `borderL2` @ 0.5px |
| 图标盒 | 36×36 | 36×36 |
| 图标尺寸 | 18px | 18px |
| 图标垂直间距 | **48px**（逐点实测） | 48 |
| 首图标中心 | 内容区顶 +35 | +35 |
| 底部设置距底 | 18px | 18 |

rail 上的 6 个图标全部用原版 SVG path：鲸鱼、新建、sparkle、文件夹、搜索、设置。

### 这一轮修掉的其它偏差

| 项 | 之前 | 现在 | 依据 |
|---|---|---|---|
| 左侧栏 | 顶栏汉堡 | **56px rail** | 原版 collapsed 形态 |
| 顶栏 | 44px 汉堡+DSH+状态 | **会话标题 + 模型名，无汉堡** | 原版 header 无侧栏开关 |
| hero 折行 | 鱼与标题挤在一行 | **鱼独占一行、标题一行、胶囊再折一行** | 320px 下原版必然折行 |
| hero 间距 | 12 | **20**（Preview 底到工作区 32） | 像素实测 |
| 发送图标 | 纸飞机 | **箭头上（填充路径）** | `InputBar.tsx` 的 `M8.3125 0.980183...` |
## 观感对齐（逐项核对原版源码）

上一版的观感差得远，根因是**字体和字号全估错了**：用了 Montserrat 全局、
15px 正文、28px w600 标题。原版实际是：

| 项 | 上一版（错） | 原版（已改正） | 来源 |
|---|---|---|---|
| 正文字体 | Montserrat 全局 | 系统 sans 栈 | `base.css` `--dsh-font-family-text-default` |
| Montserrat | 全站 | 只在 onboarding | `brand-font.css` 仅被 `DesktopOnboarding.module.css` 引用 |
| 正文字号 | 15 / 1.62 | **14 / 24** | `--dsh-content-font-size: 14px` |
| 首屏标题 | 28 / w600 | **26 / 32 / w500** | `HeroShell.module.css` `.headline` |
| Markdown h1 | 22 / w600 | **21 / 30 / w700** | `--dsw-font-markdown-h1` |
| Markdown h2 | 19 / w600 | **19 / 28 / w700** | `--dsw-font-markdown-h2` |
| Markdown h3 | 17 / w600 | **18 / 26 / w700** | `--dsw-font-markdown-h3` |
| 用户气泡底色 | 灰 `#F5F6F7` | **浅蓝 `rgb(237,243,254)`** | `--dsw-specific-bubble` |
| 用户气泡圆角 | 16 | **20** | `--dsw-radius-xl` |
| 用户气泡内边距 | 16/12 | **16/10** | `UserMessageBubble.module.css` |
| 输入卡圆角 | 20 | **28** | `--dsw-radius-panel` |
| 输入卡描边 | 无 | **0.5px l2 + 柔和投影** | `InputBar` `.card` |
| 发送按钮 | 30×30 箭头 | **32×32 纸飞机** | `InputBar` `.primary` |
| 加号按钮 | 20px 裸图标 | **32×32 圆形 selector 底** | `InputBar` `.add` |
| 思考行 | 折叠卡 + "已思考" | **24px 行：图标 16 + 间距 6 + "思考" 13/24 + 单行摘要** | `DisclosureRow` / `ReasoningRow` |
| 工具行 | 图标 + 名称 | **33px 行 + 底部 0.5px 分隔线** | `TurnProcessNodeView.module.css` |
| 图标 | Material Icons | **原版 SVG path** | `ui-primitives/src/icons/artwork.ts` |
| 品牌鱼 | 无 | **原版 3448 字节 path** | `FishLogo.tsx` |

### 图标怎么来的

原版图标不是位图也不是字体，是 16×16 盒子里的 SVG 描边路径
（`vector-effect: non-scaling-stroke`，regular 档笔画 1.25）。
直接搬几何：

1. 从 `artwork.ts` 正则抽出每个图标的 `d` 属性；
2. 用 Node 脚本把 SVG 路径命令（M/L/H/V/C/Z）逐条转成 Flutter `Path` 调用；
3. `CustomPainter` 里 `canvas.scale` 到目标尺寸后描边，并按缩放比反向补偿笔画宽度，
   还原 `non-scaling-stroke` 的效果。

鱼是**填充**图形（`fill="currentColor"`），用同一套管线转成 `PaintingStyle.fill`。

所以观感与网页版是同源的，不是自己编的配色。

## 打通的 6 个坑

### 1. Flutter 3.50 要求 NDK 28.2，本机只有 27.2

`flutter build apk` 直接失败：

```
Android sdkmanager did not install NDK 28.2.13676358
```

修法：`android/app/build.gradle.kts` 里把 `ndkVersion = flutter.ndkVersion` 改成显式钉 `"27.2.12479018"`。
本项目没有 native C++（Flutter 引擎是预编译产物），27.2 足够。

### 2. Flutter 模板不带 INTERNET 权限

默认 `AndroidManifest.xml` 里**没有** `<uses-permission android:name="android.permission.INTERNET" />`。
现象：界面正常渲染，但「交换凭据…」永远转圈，logcat 里没有明显报错。

### 3. 明文流量默认被拦

和 WebView 版同样的问题，但 Flutter 侧更隐蔽——Dart 的 `HttpClient` 抛的是通用异常。
修法：`res/xml/network_security_config.xml` 只对 `127.0.0.1` / `localhost` / `10.0.2.2` 放行，
其余域名仍强制 HTTPS。

### 4. `HttpClient` 默认跟随重定向，把 Cookie 丢了（最关键）

`GET /?token=xxx` 返回 **303 -> ./**，Dart 会自动跟过去。但 Dart 的 `HttpClient` **没有 cookie jar**，
跟过去的那次请求不带 `Set-Cookie` 设下的凭据，最终拿到 401，且读不到 `Set-Cookie` 头。

实测日志：

```
[dsh] GET http://127.0.0.1:18099/?token=...
[dsh] status=401     <- 本该是 303
[dsh] cookie=null
```

修法：`req.followRedirects = false`，自己处理 303 与 `Set-Cookie`。
修好后：

```
[dsh] status=303
[dsh] cookie=got
```

### 5. 消息重复显示两遍

本地乐观回显 + 服务端 `user/message` 事件 = 同一条消息两行。
助手侧同理：流式行 `as:<attemptId>` 与提交后的 `a:<seq>` 是两份数据。

修法：
- 用户消息：服务端事件到达时，找最近的 `local:` 临时行且文本相同，用持久 id 替换它；
- 助手消息：提交时找 `as:` 开头的流式行且文本一致，替换成 `a:<seq>`。

### 6. 思考（reasoning）被当成正文渲染

**现象**：`思考中` 折叠卡片展开后是空的，模型的思考文字出现在卡片外面，按正文样式显示。

**先抓帧再动手**，两路都抓了：

1. 流式帧（`probes/_chunkprobe2.js` 直连 WS）：思考阶段是
   `block-start{blockType:"reasoning"}` → `reasoning-delta` × N → `block-end`，
   正文阶段才是 `block-start{blockType:"text"}` → `text-delta` × N。**流式路径本来就是对的。**
2. 持久化事件（`probes/_msgprobe.js` 拉 `assistant/message`）：
   `content = [{type:"reasoning",text:...},{type:"text",text:...}]`
   —— 思考是**独立的 content 块**，不是正文块里的内容。

**根因**在折叠层：旧 `messageText()` 无条件拼接所有带 `text` 字段的块，
于是 `reasoning` 块和 `text` 块被拼成一个字符串，整段落进正文行。

**修法**（`lib/dsh/models.dart` + `lib/dsh/client.dart`）：

- 新增 `messageParts()`，按 `block['type']` 分流返回 `(reasoning, text)`；
  `messageText()` 变成只取正文的薄封装（用户消息仍用它）。
- `assistant/message` 折叠时落**两行**：`r:<seq>`（思考）+ `a:<seq>`（正文），
  并分别替换流式期的 `rs:<attemptId>` / `as:<attemptId>` 行。
- 思考行的插入位置必须锚定**本轮正文行的下标**。

**踩到的第二个坑**：一开始用"列表里第一条 assistant 行的位置"当锚点，
结果本轮思考被插到整段对话的最顶上（截图复现）。
正确的是先落正文行、记下它落在哪个下标 `anchor`，再把思考行 `insert(anchor, row)`。

**附带修掉的**：折叠标题原先写死"思考中"，历史消息也一直显示"思考中"，
看起来像还在跑。改成按 `row.running` 区分"思考中"/"已思考"。

## 协议要点（与原生版一致，实测得出）

| 项 | 结论 |
|---|---|
| 凭据路径 | `/?token=xxx`（`/connect` 在本机这版内核上是 404，作为回退） |
| Cookie 名 | HTTP 下是 `sha256("host:port")`，**不含 scheme** |
| 一元 RPC | `POST /api/<ns>/<method>`，信封 `{type:'client-request', rpcId, method, payload:{args}}` |
| `session/follow` payload | `{args:{request:{address, maxMessages, assistantStream, activate}}}` |
| `activate` | **必须为 true**，否则 Agent 不跑、只有快照没有增量 |
| `$events` payload | `{args:{}}` |
| chunk 类型（增量） | `text-delta` / `reasoning-delta`；`block-start`/`block-end`/`usage`/`finish` 无文本 |
| chunk 类型（baseline） | 快照里的 `assistantStream.activeAttempt.stream` 是**已累积整块**：`text` / `reasoning`，不是 delta |
| 持久 content | `assistant/message.data.message.content` = `[{type:'reasoning'},{type:'text'}]`，两块的 `text` 字段要按 `type` 分流 |
| `revision` | 会话级单调计数（起步可能几千），本地首帧当基线 |
| `index` | 从 0 稠密；不稠密就放弃当前 attempt |

## 跑法

```powershell
# 1. 内核（独立 DSH_HOME + 本地免 key 网关）
$env:DSH_HOME='%REPO_ROOT%\dsh-e2e-home'
$env:DSH_E2E_PLACEHOLDER_KEY='local-no-key'
dsh --profile web --no-open --port 18099

# 2. 端口映射
adb reverse tcp:18099 tcp:18099

# 3. 构建并安装
cd dsh-flutter
flutter build apk --debug --dart-define=DSH_TOKEN=<token>
adb install -r build/app/outputs/flutter-apk/app-debug.apk
adb shell am start -n com.deepseek.dsh_flutter/.MainActivity
```

`--dart-define` 也可传 `DSH_BASE_URL` 覆盖默认地址。

iOS 构建/运行见 [docs/ios.md](docs/ios.md)。

## 实测数据

### Release（AOT，单 ABI x86_64，320x640 软件渲染 AVD）

| 指标 | 数值 |
|---|---|
| APK 体积 | **19.1 MB**（18.2 MiB） |
| 冷启动（首次，含 dex 校验） | 8.95 s |
| 冷启动（二次，force-stop 后） | **4.42 s** |
| TOTAL PSS | **79.9 MB** |
| TOTAL RSS | **175.9 MB** |
| Native Heap | 28.4 MB |

### Debug vs Release 对照

| 指标 | Debug（全 ABI） | Release（单 ABI x64） | 倍差 |
|---|---|---|---|
| 冷启动 | 13.9–14.9 s | **4.42 s** | 3.2× |
| TOTAL PSS | 278 MB | **79.9 MB** | 3.5× |
| TOTAL RSS | 362 MB | **175.9 MB** | 2.1× |
| APK | 151 MB | **19.1 MB** | 7.9× |

**仍然不能当最终性能结论**：这台 AVD 关了 `hw.gpu.enabled`，Impeller 走 GLES 软路径，
按 `docs/integration-benchmark.md` 的判定不能做性能验收。真机数字待真机。

## Android 16 验证

在 Android 16（API 36）真机镜像上完整跑过一遍。AVD 配置完全对齐 Android 14 那台
（320×640 / 160dpi / `-gpu off` / 无动画），只换系统镜像，便于逐项对照。

### 版本

| | Android 14 那台 | Android 16 这台 |
|---|---|---|
| 系统 | Android 14 | **Android 16** |
| API | 34 | **36** |
| AVD | `gsplat_test` | `dsh_a16` |
| 镜像 | `android-34/google_apis/x86_64` | `android-36/google_apis/x86_64` |
| 分辨率 / 密度 | 320×640 / 160 | 320×640 / 160 |

### 逐项结果

| 检查项 | Android 14 | Android 16 | 结论 |
|---|---|---|---|
| 安装 | √ | √ | 无需改 manifest |
| 冷启动 | 5.8–6.4 s | **4.7–5.3 s** | 略快 |
| TOTAL PSS | 79.9–83.4 MB | **76.1–78.0 MB** | 略低 |
| TOTAL RSS | 175.9–178.5 MB | 176.1–202.5 MB | 波动范围内 |
| 崩溃 / ANR | 0 | **0** | √ |
| 明文 HTTP（127.0.0.1） | √ | **√** | `network_security_config.xml` 仍生效 |
| edge-to-edge 强制 | 不适用 | **已强制**，但内容未被状态栏遮挡 | √ SafeArea 正确处理 |
| 发送 + 流式回复 | √ | **√** | `p-a16-chat.png` |
| 思考行折叠/展开 | √ | **√** | `p-a16-reasoning-open.png` |
| 会话抽屉 | √ | **√** | `p-a16-drawer.png` |
| 首屏 hero | √ | **√** | `p-a16-hero.png` |

### targetSdk 已经是 36

```
minSdkVersion:   24
targetSdkVersion: 36
compileSdkVersion: 36
```

Flutter 3.50 默认就跟到最新平台，**不需要为 Android 16 改任何构建配置**。

### 16 KB page size（实测通过）

Android 15+ 引入 16 KB 内存页，部分 Android 16 设备**强制**。这是最容易让 native 库直接崩的一项，
所以专门下载了 16 KB 版镜像实测（`system-images;android-36;google_apis_ps16k;x86_64`）。

| 项 | 结果 |
|---|---|
| 设备 `getconf PAGESIZE` | **16384** |
| 设备型号 | `sdk_gphone16k_x86_64` |
| APK `zipalign -c -P 16` | **Verification successful** |
| `extractNativeLibs` | **false** —— 直接从 APK 内按页对齐映射，不走解压 |
| 安装 | **Success** |
| 冷启动 | **2.5–2.7 s** |
| TOTAL PSS / RSS | 81.4 MB / 190.3 MB |
| 崩溃 / `UnsatisfiedLinkError` | **0** |
| 完整 E2E（连接→发送→流式→思考） | **√** |

结论：**同一份 APK 在 4 KB 和 16 KB 页设备上都能装能跑**，不需要为 16 KB 单独出包。

### 三台设备横向对照

| 指标 | A14（4 KB） | A16（4 KB） | **A16（16 KB）** |
|---|---|---|---|
| 冷启动 | 5.8–6.4 s | 4.7–5.3 s | **2.5–2.7 s** |
| TOTAL PSS | 79.9–83.4 MB | 76.1–78.0 MB | 81.4 MB |
| TOTAL RSS | 175.9–178.5 MB | 176.1–202.5 MB | 190.3 MB |
| 崩溃 | 0 | 0 | **0** |

冷启动的差异主要来自 AVD 冷热与镜像本身，不是代码差异。

### 踩到的一个坑（不是 App 的问题）

第一次建 AVD 时用了 `-d pixel_5` 设备档案，但把分辨率改成 320×640@160dpi。
结果 pixel_5 是 440dpi 的挖孔机，系统按 440dpi 算出的状态栏高度是 **136px**，
在 160dpi 的屏幕上占了 640px 高度的 21%，界面被压得很怪，还触发了
`System UI isn't responding`。

修法：删掉 AVD，用**不带 device profile** 的方式重建（`avdmanager create avd` 不加 `-d`），
状态栏回到正常高度。这个问题在原版 WebView 版上同样会出现，与渲染层无关。

### 与另两版对照（同 AVD、同口径）

| 指标 | Flutter release | WebView | 原生 RecyclerView |
|---|---|---|---|
| 冷启动 | 4.42 s | ~17.5 s | ~3 s |
| TOTAL PSS | 79.9 MB | 65 MB | 53 MB |
| APK | 19.1 MB | 4.98 MB | 4.98 MB |

## 卡顿：实测与归因

用户反馈"有点卡"。先量出来，再动手。

Flutter 自己合成帧，`dumpsys gfxinfo` **抓不到**它的帧（实测 `Total frames rendered` 恒为 0），
所以加了一个可选采样器：`--dart-define=DSH_FRAME_PROBE=1`，默认关闭，
用 `SchedulerBinding.addTimingsCallback` 统计 build / raster 的 p50 / p95。

### 实测（release，320x640 AVD）

| 指标 | 值 |
|---|---|
| build p50 | **8.90 ms** |
| build p95 | 27.81 ms |
| raster p50 | **42.44 ms** |
| raster p95 | 97.90 ms |
| raster 超过 16.7 ms 的比例 | **100%** |

### 归因

```
qemu-system-x86_64.exe -avd gsplat_test -gpu off -no-audio
```

**这台 AVD 是 `-gpu off` 跑的**，`ro.hardware.egl=emulation`，HwUI 走 `skiagl` 软件光栅化。
raster 42 ms 是软件光栅的必然结果，跟 Dart 代码无关——build 8.9 ms 已经远低于 16.7 ms 的预算。

也就是说：**这轮卡顿主要是测试环境造成的，不能拿它判定真机手感。**
要判定必须先以 `-gpu host` 重启 AVD，这是改运行配置，需要用户点头（见下）。

### 本轮代码层面做的优化（与光栅无关，真实生效）

| 位置 | 改动 | 理由 |
|---|---|---|
| `chat_page.dart` | 重建节流到 50 ms | 内核逐 token 推帧，一个回答上百帧；旧实现每帧 setState 重建整表 |
| `chat_page.dart` | 每行 widget 缓存（同实例复用） | 命中 `Element.updateChild` 的 identical 短路，历史行完全不 rebuild，Markdown 不重复解析 |
| `chat_page.dart` | 每行套 `RepaintBoundary` | 滚动时复用已栅格化的图层，不用重绘整屏 |
| `chat_page.dart` | `animateTo` → `jumpTo` | 每 50 ms 贴一次底，动画会被反复打断，反而多帧 |
| `chat_page.dart` | 输入框 `onChanged` 去掉 `setState` | 每敲一个字符就重建整页（含整个消息列表） |
| `chat_page.dart` | 发送按钮改 `ValueListenableBuilder` | 只让按钮自己重建 |
| `client.dart` | `rows`/`sessions`/`models` 改 `UnmodifiableListView` | 原 `List.unmodifiable` 每次调用都整表拷贝，UI 每帧都读 |
| `client.dart` | 行定位用 id→下标索引 | 逐 token 定位从 O(n) 降到 O(1) |
| `session_drawer.dart` | 指纹比对后才 setState | 抽屉常驻树，流式期间被无谓重建 |
| `chat_row.dart` | 转圈动画套 `RepaintBoundary` | 无限动画会把脏区不停标脏 |

## 动效

### 设计原则

用户要求"点按钮要有按下去的效果"。这台 AVD 是 `-gpu off`，光栅全在 CPU 上，
所以动效分两类严格区分：

| 类别 | 做法 | 理由 |
|---|---|---|
| 一次性 | 事件发生后 ~200 ms 内结束 | 掉一两帧看不出来 |
| 常驻循环 | 严格隔离在独立 `RepaintBoundary` 内 | 不允许污染整屏重绘 |

### 实现的 6 组

| # | 位置 | 效果 | 参数 |
|---|---|---|---|
| 1 | 全部可点元素（`Pressable`） | 按下缩小 + 变淡，松开回弹，带触觉反馈 | 0.92 倍 / 90 ms 按下 / 144 ms 回弹 `easeOutBack` |
| 2 | 发送按钮 | 更明显：缩到 0.88，底色用 `AnimatedContainer` 过渡 | 150 ms |
| 3 | 消息入场（`RowEntrance`） | 新行淡入 + 上移 8 px 落位 | 180 ms `easeOutCubic` |
| 4 | 思考折叠（`_ReasoningTile`） | 箭头 0°→180° 旋转 + 高度 `AnimatedSize` | 200 ms `easeInOut` |
| 5 | 工具行状态 | 转圈 → 对勾/叉，`AnimatedSwitcher` 缩放交叉 | 120 ms |
| 6 | 回到底部按钮 | 上滑离开底部时浮现，点击 `animateTo` 回底部 | 160 ms 浮现 / 250 ms 滚动 |

### 关键实现细节

**为什么 `Pressable` 用 `Listener` 而不是 `GestureDetector`**：
`Listener` 只观察指针、不参与手势竞争，所以能安全包住已有的
`IconButton` / `InkWell` / `GestureDetector`，不会把点击吞掉。
实测包装后所有原有交互（打开抽屉、新建、刷新、发送、切会话、展开思考）全部照常。

**为什么消息入场用 `StatefulWidget` 而不是 `TweenAnimationBuilder`**：
流式期间同一个行 id 的 widget 每 50 ms 重建一次（行数据换了新对象）。
`TweenAnimationBuilder` 包在 builder 里会每次重建都从 begin 重播，正文会不停闪。
`StatefulWidget` + key 不变 → Element 复用 → `initState` 不再调用 → 只播一次。

**为什么思考折叠不用原来的 `ExpansionTile`**：
传了自定义 `trailing` 后 `ExpansionTile` 不再自己旋转箭头，展开时视觉上零反馈。
改成自己管展开状态 + `AnimatedRotation` + `AnimatedSize`。

**为什么没做 `AnimatedList`**：尺寸动画每帧都要重新布局整张列表，
与行缓存冲突（缓存要求行在尺寸不变时完全不 rebuild），在这台软件光栅的 AVD 上直接掉帧。

**为什么没做流式光标闪烁/逐字淡入**：常驻循环动画，软件光栅下每帧都在重绘。

### 全局开关

任一为真时所有动效时长归零，行为退回纯静态：

- 系统「减少动态效果」无障碍设置（`MediaQuery.disableAnimations`）；
- `--dart-define=DSH_REDUCE_MOTION=1`（排查卡顿是否由动画引起）。

### 前后帧耗时对照（release，同一 AVD）

| 指标 | 加动效前 | 加动效后 |
|---|---|---|
| build p50 | 7.29–8.90 ms | **0.66–5.75 ms** |
| build p95 | 20.78–29.72 ms | 17.82–36.24 ms |
| raster p50 | 42.44–52.42 ms | 23.33–51.09 ms |
| raster p95 | 97.90–198.54 ms | 74.65–137.00 ms |

build 反而降了（节流 + 行缓存的作用更大），raster 持平。
**动效没有推高常驻开销。**

## 第三轮：接内核 RPC（并行派 spec-rpc 摸底）

并行派了 `spec-rpc` 去查三条链路的**远程层**接口。结论与我原先的假设有出入，逐条记录：

### 1. 工作区：远程层**没有** `workspace/list`

| 事实 | 出处 |
|---|---|
| 清单只能从 `workspace/follow` 流的 `baseline.items` 拿 | `api/workspace-controller/src/index.ts:205` |
| `WorkspaceView` 字段是 `workspaceId/path/title/sessionIds/createdAt/updatedAt`，**没有 cwd** | `types.ts:18-30` |
| 新建会话用 `session/create` 的 `workspaceId`，与 `cwd` **互斥** | `session-controller/src/commands.ts:120-159` |
| 目录选择是 `directoryPicker/pick`，Host 端弹原生框（手机上不可用） | `workspace-controller/src/directory-picker.ts:54` |

**实测补充**：本机内核的 args 必须包一层 `request`——

```
{request:{path:"..."}}          -> ok
{path:"..."}                     -> gateway/arguments-invalid
```

报错原文：`args fields do not match the descriptor: missing "request"; unexpected "path"`。
已按此修正 `createWorkspace()`，并验证 `session/create {request:{workspaceId}}` 返回的会话带该工作区。

### 2. 交互问答：没有「提问事件」，只有工具调用 + 瀑布请求

| 环节 | 形态 |
|---|---|
| 日志侧 | `tool/call`，`name=ask_user_question`，`arguments` 是 JSON 字符串 |
| Host→Client | `$events` 流的 `{type:'waterfall', event:'user-questions/request', eventId, agentId, request:{questions:[…]}}` |
| 作答（计时内） | `$events/result`，带 `eventId` + `outcome:{kind:'result',value:{answers}}` |
| 作答（已超时） | `userQuestions/answer`，带 `agentId` + `callId` |
| 放弃 | `$events/result` 的 `outcome:{kind:'next'}` |

**关键坑**：`selected[]` 填的是 **option.label 原文**，不是 id、不是下标。
已实现 `PendingQuestion` / `QuestionPanel`：单选多选都支持，提交走上面两条路径。

### 3. 会话标题：有事件，不必重新拉列表

| 项 | 结论 |
|---|---|
| 持久事件 | `session/title`，data 含 `title` / `messageSeqs` / `source` |
| 投影键 | `title`（`string \| null`），进 Session summary |
| 流 | `session/control` 的 `{type:'projection', changes:[{key:'title',val}]}`，或直接在 `session/follow` 里看 `session/title` 日志帧 |
| 专门的 title 推送事件名 | **不存在** |

已实现：监听 `session/title` → 更新内存里的 `SessionInfo.title` → 抽屉与顶栏立即生效，
不必等 `refreshSessions()`。
## 第四轮：暗色主题逐键核实 + 与原版真机对照

并行派 `spec-dark` 把 511 行 CSS 的亮/暗两块别名**逐键比对**（脚本做的键集合比对），
据此修正了三处真实错误：

| token | 之前 | 正确 | 后果 |
|---|---|---|---|
| `buttonInfoHover`（亮） | `ds500` | **`ds400`** | hover 不变色 |
| `buttonInfoHover`（暗） | `ds400` | **`ds500`** | 方向反了（暗色 hover 应变暗） |
| 发送按钮 hover 态 | 未实现 | `MouseRegion` + 上表 | 缺反馈 |

### `spec-dark` 指出的三个易错点（已写进代码注释）

1. **亮色的 `bg-layer-1/2/3` 全是同一个白** `rgb(255,255,255)`，暗色才分 21/35/44/53 四层。
   不能用同一个「层阶函数」生成两套。
2. **`label-caption` 与 `label-tertiary` 在暗色里对比关系翻转**：
   亮色 tertiary(129,133,140) 比 caption(173,178,184) 深；暗色反过来。
   「caption 永远最浅」只在亮色成立。
3. **`--dsw-alias-label-quaternary` 在 CSS 里根本不存在**（两处消费、零处声明），
   原版那里回退到继承色。所以本版没有造第四级 label。

### 与原版真机逐像素对照后的修正

把原版 WebView 版装在同一台 AVD 同分辨率截图对照，又发现两处：

| 项 | 原版 | 之前 | 现在 |
|---|---|---|---|
| 工作区胶囊 | 首屏直接显示目录名 | 显示「选择工作区」 | **自动按首会话 cwd 建工作区并选中** |
| Plan chip | **仅 plan 生效时渲染** | 常驻显示 | **`planActive` 控制，默认不显示** |

原版首屏会自动调 `workspace/initializeDefault`，远程层没有等价方法，
所以改成「清单为空且已有会话时，用首个会话的 cwd 建工作区」——效果一致。
## 最终核对表

对着原版真机（同一台 AVD、320×640）逐项验过：

| 能力 | 状态 | 证据 |
|---|---|---|
| 56px 左侧 rail（6 图标） | √ | `p-light.png` / `p-ref-hero.png` 对照 |
| rail 图标几何为原版 SVG path | √ | 从 `artwork.ts` 直转 |
| rail 宽/底色/分隔线像素一致 | √ | 脚本采样 `rgb(249,250,251)` |
| 视图 tab 行（对话/轨迹） | √ | `p-trajectory.png` |
| 首屏 hero（鱼+标题+预览胶囊+工作区+输入卡） | √ | `p-ref-hero.png` 对照 |
| 工作区胶囊 + 自动初始化 | √ | 显示目录名而非占位 |
| agent preset 胶囊（三项双行菜单） | √ | `p-preset.png` |
| 输入卡控件行（+/只读/模型/发送） | √ | 原版同款 32/28/8/999 |
| Plan chip 条件渲染 | √ | 默认不显示 |
| 未选工作区虚线框 | √ | `p-light.png` 上方 |
| 权限下拉（三档 + 对勾） | √ | `p-menu.png` |
| 模型下拉 | √ | 240~420 宽、限高 360 |
| 消息气泡（浅蓝 `rgb(237,243,254)`） | √ | token 采样 |
| Markdown（21/19/18 w700） | √ | `p-rail-chat.png` |
| 思考行（24px、折叠摘要、展开） | √ | `p-a16-reasoning-open.png` |
| 工具行（33px + 0.5px 分隔） | √ | |
| 轨迹页（122px 事件列、30px 行、kind 胶囊） | √ | `p-trajectory.png` |
| 轨迹时间总览（三泳道 50px） | √ | 同上 |
| 轨迹行检查器（底部 sheet） | √ | 点行弹出 |
| ask_user_question 作答 | **√ 端到端** | 日志 `[answer] ok` |
| 选择题倒计时（attachWait） | √ | 500ms 递减、≤5s 转 warn |
| 工具审批（approval/request） | √ | `p-approval.png` 含真实原因 |
| 会话标题实时刷新 | √ | 监听 `session/title` |
| 暗色主题（逐 token 核实） | √ | `p-dark.png` |
| 动效（按下/入场/折叠/贴底） | √ | 像素实测 30→26 |
| 性能（节流/缓存/RepaintBoundary） | √ | build p50 8.9→0.7 ms |
| 三设备验证（A14/A16/A16-16KB） | √ | 全部零崩溃 |

## 已知限制

1. **无会话删除** —— 内核只有 create/fork/rename/prompt/cancel，**没有 delete API**，
   所以侧栏没有删除按钮。这是内核缺口，不是 UI 偷懒。
2. **工作区选择器受限** —— 远程层没有 `workspace/list`（清单只能从 `workspace/follow`
   首帧 baseline 拿），且本机内核装配的是 **native 目录选择器**：
   `directoryPicker/list` 返回 `directory-picker/unavailable`
   （"needs the browse capability; the composed picker serves native"）。
   手机端没有原生目录框，所以只能「用当前目录注册」，不能浏览选择。
3. **`ask_user_question` 之外的交互工具未接** —— 内核还有其它瀑布事件
   （如 `approval/request` 已接，其余按需再加）。
4. **轨迹页无虚拟化** —— 按已加载窗口全量渲染；原版 >100 行时启用虚拟化并支持历史分页。
5. **无规划模式（Plan）开关** —— Plan chip 的条件渲染已就位，但没有开启它的入口。
## 与其它两版的对比

| 维度 | Flutter（本版） | WebView | 原生 RecyclerView |
|---|---|---|---|
| 观感 | 按 token 重绘，接近原版 | **逐像素原版** | 骨架级 |
2
| 交互流畅度 | 原生控件，最好 | Web 渲染，滚动一般 | 原生，较好 |
| 依赖 | Flutter SDK + 3 个包 | 内置 WebView | 无 |
| 跨平台潜力 | iOS/桌面可直接复用 | 只能 Android | 只能 Android |
| 与内核 UI 同步 | 需手动跟进 token 变化 | 自动同步 | 需手动跟进 |