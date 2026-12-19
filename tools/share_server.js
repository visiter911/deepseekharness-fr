'use strict';
// tools/share_server.js —— 本机 APK 下载页（局域网内任何设备可访问）。
//
// 为什么存在：_share/ 里放构建产物，这个脚本把它们挂成一个网页，
//   http://<本机 LAN IP>:8899/          → 下载页
//   http://<本机 LAN IP>:8899/<文件名>  → 直接下 APK
//
// 端口 8899 是因为本机已有只针对该端口的入站防火墙规则
// （_share/_fw.ps1 创建，DisplayName = \"DSH APK share 8899\"），
// 换端口就得再加一条规则。
//
// 用法：node tools/share_server.js [端口]

const http = require('node:http');
const fs = require('node:fs');
const path = require('node:path');
const crypto = require('node:crypto');
const os = require('node:os');

const PORT = Number(process.argv[2] || 8899);
const ROOT = path.resolve(__dirname, '..', '_share');

/// 每个 APK 的说明。只写实测已知的事实，不写推测的能力清单。
const NOTES = {
  // 分 ABI 两个包：每个只带自己那份 pwsh zip，单包约 52 MB。
  // 为什么不再出「通用版」：内置了 PowerShell 运行时（28 MB 的 zip），
  // 两个 ABI 合一起会到 104 MB，超过 100 MB 硬线。
  // 为什么没有 armeabi-v7a：内核只构建了 arm64-v8a 与 x86_64 两个 ABI，
  // v7a 包里没有 libdsh_core.so，装上跑不起来，所以不发布。
  'DSH-1.9.2-arm64-v8a.apk': {
    title: 'DSH 1.9.2 · arm64-v8a',
    tag: '推荐',
    lines: [
      '真机（绝大多数安卓手机/平板）用这个',
      '内置 PowerShell 7 运行时，首次启动自动解压到应用私有目录',
    ],
  },
  'DSH-1.9.2-x86_64.apk': {
    title: 'DSH 1.9.2 · x86_64',
    tag: '模拟器',
    lines: ['安卓模拟器 / x86 设备用这个', '与 arm64 版功能完全相同，只是 ABI 不同'],
  },

  'DSH-1.9.4-arm64-v8a.apk': {
    title: 'DSH 1.9.4 · arm64-v8a',
    tag: '推荐',
    lines: [
      '真机（绝大多数安卓手机/平板）用这个',
      '内核大改：事件形状 / LLM 请求体 / 工具面 / 安全 / 上下文压缩',
      '修掉 TLS 握手失败（ssl_err=5）：真机连打 180 次握手 0 失败',
      '新增 edit / job_list / job_output / job_kill / web_search / web_fetch 工具',
      '内置 PowerShell 7 运行时，首次启动自动解压到应用私有目录',
    ],
  },
  'DSH-1.9.4-x86_64.apk': {
    title: 'DSH 1.9.4 · x86_64',
    tag: '模拟器',
    lines: [
      '安卓模拟器 / x86 设备用这个',
      '与 arm64 版功能完全相同，只是 ABI 不同',
      'versionCode 4025（arm64 为 2025）',
    ],
  },

  'DSH-1.9.3-arm64-v8a.apk': {
    title: 'DSH 1.9.3 · arm64-v8a',
    tag: '历史',
    lines: ['上一轮构建，保留作回退'],
  },
  'DSH-1.9.3-x86_64.apk': {
    title: 'DSH 1.9.3 · x86_64',
    tag: '历史',
    lines: ['上一轮构建，保留作回退'],
  },

  'DSH-1.9.2.apk': {
    title: 'DSH 1.9.2（旧）',
    tag: '历史',
    lines: ['上一轮构建，保留作回退'],
  },

  'DSH-1.9.39-arm64-v8a.apk': {
    title: 'DSH 1.9.39 · arm64-v8a',
    tag: '推荐',
    lines: [
      '真机（绝大多数安卓手机/平板）用这个',
      '修 1.9.38 新 tool-result 剪枝的**下标偏一位** bug：原先按「事件序号 - 1」取节点，而真实会话首条事件的 seq 就是 0 —— 真机上剪枝实际是 no-op，且对 seq=0 会无符号下溢（可 segfault）。现在改用 surface 的 node_indices，并补了 seq-zero 回归与 tool_result_prune_plan 计划构造；旧会话里那些 1MiB/NUL 的巨型 tool 结果，从此才会真正走进原版剪枝路径',
      'LLM 请求 dump（澄清并修复此前 bug）：旧实现**无条件**把每次请求的整包 body 追加到固定路径 /Android/data/…/files/dsh_llm_dump.json，长会话可到 300 MB；现在默认**关闭**（只有环境变量 DSH_LLM_DUMP 非空才写），有 8 MiB 硬上限（满了不再追加），并在引擎启动时删掉旧版留下的那份文件',
      'logcat 不再泄漏配对凭据：`/?token=…` 与 `/connect?token=…` 的调试日志（含 catch 分支）现在打码成 `token=***`',
      '注意：本包**待实测**——尚未在真实旧会话 / 已装 APK 上做端到端验证；旧会话里残留的 1MiB NUL 巨型 tool 结果是 1.9.24–1.9.27 写进去的，1.9.38 与 1.9.39 的 shell 都不会再产生，升级后需让旧会话触发一次压力剪枝（或开新会话）观察是否清掉；arm64 未真机',
      'versionCode 2060',
    ],
  },
  'DSH-1.9.39-x86_64.apk': {
    title: 'DSH 1.9.39 · x86_64',
    tag: '模拟器',
    lines: [
      '安卓模拟器 / x86 设备用这个',
      '与 arm64 版功能完全相同，只是 ABI 不同',
      '同样包含：tool-result 剪枝下标修复（node_indices + seq=0 回归）、LLM dump 默认关闭/8 MiB 上限/清旧文件、logcat token 打码',
      '本包待实测；arm64 未真机',
      'versionCode 4060',
    ],
  },
  'DSH-1.9.38-arm64-v8a.apk': {
    title: 'DSH 1.9.38 · arm64-v8a',
    tag: '历史',
    lines: [
      '真机（绝大多数安卓手机/平板）用这个',
      '上下文压力缓解：压力阈值达标后、真正调模型做摘要**之前**，先按 DSH 原版口径做一次**不需要模型的 tool-result 剪枝**——单条结果超过 8192 码点时，保留前 4096 + 标记「[\n\n[... tool result middle pruned ...]\n\n]」+ 后 1024；按 UTF-8 码点计数、全局头尾、可跨 text 块、只放一个标记、非文本块保持原顺序',
      '每个节点追加 compaction/prune（shadowedRange / shadowedSeqs / shadowedTokenCount）与 surfaceOp:replace 的 tool/result 替换；剪完**重新测量**：低于阈值就不再摘要，仍超才用**剪后**的测量结果挑要摘要的区间',
      '修了「同轮不生效」的缺口：AgentLoop 原先只在轮开始时快照一次历史，自动压缩只改日志 → 现在 auto_compaction 返回本次是否真的写了日志（bool），回调用同一份重建结果刷新 history_，**同一轮后续 step 的请求**就能用剪枝/压缩后的历史；未触发压缩的路径零行为变化',
      '注意：本包**待实测**——只有单元测试与模拟器测试，尚未在装好的 App 里做「大 tool result → 剪枝」端到端验证；没有新增设置项，不改 Flutter 界面',
      'versionCode 2059',
    ],
  },
  'DSH-1.9.38-x86_64.apk': {
    title: 'DSH 1.9.38 · x86_64',
    tag: '历史',
    lines: [
      '安卓模拟器 / x86 设备用这个',
      '与 arm64 版功能完全相同，只是 ABI 不同',
      '同样包含 tool-result 剪枝（8192 → 前 4096 + marker + 后 1024；剪后重测、低于阈值不摘要）与「同轮后续 step 立即生效」的修复',
      '本包待实测（仅单元/模拟器测试，未做 APK 上的端到端剪枝验证）',
      'versionCode 4059',
    ],
  },
  'DSH-1.9.37-arm64-v8a.apk': {
    title: 'DSH 1.9.37 · arm64-v8a',
    tag: '历史',
    lines: [
      '真机（绝大多数安卓手机/平板）用这个',
      '平板宽屏增强：整屏逻辑宽 ≥900dp 时，会话侧栏改为**常驻左列**（宽 280dp），顶栏的侧栏按钮与左缘横滑手势隐藏（不再需要拉抽屉）',
      '窄屏不变：320 / 360 / 600 / 840 仍是原来的可滑出抽屉，行为与 1.9.36 一致',
      '布局自测（widget test）：900 / 901 / 1024 / 1280 宽度下侧栏与内容不重叠、常驻侧栏宽 280dp；900 宽时内容可用宽 620dp 仍无溢出；ChatMetrics.forWidth 未改动',
      '实测（x86_64 模拟器 vC 4058）：先用 wm size 2048x1536 / wm density 320 得到逻辑 1024x768，侧栏常驻左侧 280dp（「会话」列表 + 搜索/新建/刷新，底部插件/自动化任务/设置），主内容从侧栏右侧开始，顶栏汉堡按钮消失；wm size reset / wm density reset 后回到手机 411dp 普通布局，汉堡回来、没有常驻栏',
      '同次实测补充（1.9.36）：在 411dp 手机上从旧会话点用量入口，面板确实出现在屏内、宽约 320dp（补掉了此前因上游 QUOTA 没拿到的视觉核对）；首帧不闪顶这一条仍只由 widget test 断言',
      '验证口径：模拟器视觉 + widget test（899 / 900 / 901 / 1024 / 1280 无重叠；320 / 360 / 600 / 840 抽屉不变；56 个测试通过、analyze 0 error）',
      '边界：只在 x86_64 模拟器（改用 wm size 模拟平板）上验证，未在真实平板/arm64 真机上验证；平板双栏之外的其它宽屏增强未做',
      'versionCode 2058',
    ],
  },
  'DSH-1.9.37-x86_64.apk': {
    title: 'DSH 1.9.37 · x86_64',
    tag: '历史',
    lines: [
      '安卓模拟器 / x86 设备用这个',
      '与 arm64 版功能完全相同，只是 ABI 不同',
      '同样包含平板宽屏常驻会话侧栏（≥900dp、280dp 宽、无重叠）；窄屏抽屉不变',
      '实测通过：wm size 2048x1536 / density 320（逻辑 1024x768）下侧栏常驻 280dp、汉堡消失；reset 后回到 411dp 手机布局、无常驻栏',
      '边界：仅 x86_64 模拟器（用 wm size 模拟平板），未真实平板/arm64 真机',
      'versionCode 4058',
    ],
  },
  'DSH-1.9.36-arm64-v8a.apk': {
    title: 'DSH 1.9.36 · arm64-v8a',
    tag: '历史',
    lines: [
      '真机（绝大多数安卓手机/平板）用这个',
      '修复单轮用量浮窗：① 之前量宽读的是布局约束的最大宽度，面板被撑到视口宽（360 屏变 336、1024 屏变 1000）；现在按实际内容量宽，手机上上限 320、平板（≥600）上限 440，再按「视口宽 - 24」夹紧',
      '② 首帧不再先闪现在视口左上角 (12,12) 再跳到位：改用 Offstage 先测量再定位',
      '③ 打开后跟随锚点：滚动或键盘弹出、旋转屏幕时浮窗跟着移动（只在位置真的变化时才重绘）',
      '④ 水平方向改为与触发按钮左缘对齐，再按右缘夹紧',
      '⑤ 定位时扣除安全区（状态栏/手势条），不会被系统 UI 压住',
      '验证口径：**组件/widget test 已验证** —— 面板宽度 360 屏从 336 收到 ≤320、1024 屏从 1000 收到 ≤440；首帧不再出现 top=12 的闪顶；滚动时锚点跟随；左右缘夹紧（共 59 个测试通过，`dart analyze lib` 0 error）',
      '**未做真机/模拟器视觉复核**：实机复测时上游返回 QUOTA，本轮运行直接失败、没有产生 assistant usage 入口，因此没有拿到浮窗截图（不是浮窗本身的问题）',
      '边界：以上验证只来自 widget test；本轮只改用量浮窗定位，未改动小屏/平板布局（arm64 未真机）',
      '附加：本轮同时给出了一次小屏/平板适配审查结论（只看 widget test，未改代码）：小屏 320/360 时 composer 实际宽 = 屏宽 - 2×左右留白（320 → 288，无溢出）；键盘弹出后回到底部按钮未被遮挡（Scaffold 自动调整）；抽屉宽 clamp ≤ 280；平板宽屏内容列上限 880（无溢出，两侧留白是原版口径，未做双栏属未做的增强）；没有全局断点常量',
      'versionCode 2057',
    ],
  },
  'DSH-1.9.36-x86_64.apk': {
    title: 'DSH 1.9.36 · x86_64',
    tag: '历史',
    lines: [
      '安卓模拟器 / x86 设备用这个',
      '与 arm64 版功能完全相同，只是 ABI 不同',
      '同样包含用量浮窗修复：按内容量宽 + 320/440 上限、防首帧闪顶、锚点跟随滚动/键盘/旋转、右缘夹紧、扣安全区',
      '验证口径：组件/widget test 已验证（360→≤320、1024→≤440、首帧无 top=12、滚动锚点跟随、左右夹紧；59 个测试通过、analyze 0 error）；未做真机视觉复核（上游 QUOTA 使本轮没有产生 usage 入口）',
      'versionCode 4057',
    ],
  },
  'DSH-1.9.35-arm64-v8a.apk': {
    title: 'DSH 1.9.35 · arm64-v8a',
    tag: '历史',
    lines: [
      '真机（绝大多数安卓手机/平板）用这个',
      '修复 pwsh 停止无效的缺口：1.9.34 里 pwsh 常驻宿主冷启动「等就绪」的那段窗口（最长 60 s）不检查取消探针，点停止没反应、最后还报「宿主在 60000 ms 内没有就绪」。现在等就绪期间也会响应停止 —— 立即 SIGKILL 宿主、清掉请求/响应邮箱，按 cancelled=true 返回（不伪装成 timeout）',
      '本轮只改这一段：1.9.34 已实测的 shell 前台停止、强杀后恢复与远端停止不受影响',
      '复现（1.9.34，x86_64 模拟器）：向模型要 pwsh start-sleep 600 → 模型调 pwsh（UI「正在运行命令」+停止方块）→ 约 3 秒后点停止无效；等到 60 秒，session log 是 tool/result「PowerShell 不可用：pwsh 常驻宿主在 60000 ms 内没有就绪」、cancelled=undefined，随后 turn/end completed。logcat 显示 pwsh 子进程 16:17:35 fork、16:19:02 才打印 NamedPipe IPC started（约 87 秒）——即它在启动慢期间完全不响应 cancel',
      '实测（1.9.35，同一会话再触发 pwsh 等就绪时点停止）：2 秒内出 tool/result「[stderr] [pwsh: 已按用户停止中止（宿主尚未就绪）] [exit code: -1]」，cancelled=true、turn/end cancelled，UI 回到已停止/空闲态。对比证据就是 cancelled=undefined → cancelled=true',
      '1.9.34 已验证的 shell 前台 sleep 600 停止、sleep 中强杀→冷启「正在继续 0/1」→点行打开→再点停止，本轮未重复跑，路径不受本次改动影响（本次只动 pwsh 的等就绪循环）',
      '边界：① 本轮只找到并修复「pwsh 等宿主就绪窗口」的取消缺口；② kChildReadyTimeoutMs 仍是 60 秒，而本模拟器 pwsh 冷启动约 87 秒 —— 即使取消已能即时响应，pwsh 冷启动本身仍可能超时报「pwsh 不可用」（慢启动/可用性是另一个问题，本次未改）；③ 未在真机复现「强杀回来会话不可用」，仍需用户侧版本/工具/截图；④ arm64 未真机',
      'versionCode 2056',
    ],
  },
  'DSH-1.9.35-x86_64.apk': {
    title: 'DSH 1.9.35 · x86_64',
    tag: '历史',
    lines: [
      '安卓模拟器 / x86 设备用这个',
      '与 arm64 版功能完全相同，只是 ABI 不同',
      '同样包含 pwsh「等就绪」窗口的取消修复（立即 SIGKILL 宿主 + 清邮箱 + cancelled=true，不伪装 timeout）',
      '实测通过：pwsh 等就绪期间点停止 → 2 秒内 tool/result「[pwsh: 已按用户停止中止（宿主尚未就绪）]」、cancelled=true、turn/end cancelled（1.9.34 同场景是 cancelled=undefined + 等满 60 秒）',
      '边界：只修了等就绪窗口的取消缺口；kChildReadyTimeoutMs 仍 60 秒而模拟器冷启动约 87 秒，慢启动仍可能报「pwsh 不可用」（未改）；arm64 未真机',
      'versionCode 4056',
    ],
  },
  'DSH-1.9.34-arm64-v8a.apk': {
    title: 'DSH 1.9.34 · arm64-v8a',
    tag: '历史',
    lines: [
      '真机（绝大多数安卓手机/平板）用这个',
      '远控修复（1.9.33 之后）：bridge 模式下连接时也初始化 HTTP 客户端，远端会话列表不再被误判「未连接」——现在能列出、打开、切换电脑端已有的会话',
      '403 与票失效分开处理：权限被拒不再被当成 ticket-invalid，不会误刷票；电脑端 bridge 重启导致旧票失效时，重连会走 bridge/auth 强制换票恢复',
      '远控模式跳过电脑宿主的插件槽（不再出现 403 红卡），也不反复刷票',
      '入口仍是 设置 → 电脑连接 →「连接电脑（远控）」，返回本地用系统返回键',
      '边界（同 1.9.33）：电脑侧需更新 lan-bridge（新流 allow：session/follow / workspace/follow / $events / sessionAutoResume / watch，含 $events 拆分修复）；远控模式有意不加载电脑宿主插件槽；goals/get、skills/list、schedule/catalog、messageFeedback/list 等非核心端点仍未 allow，远端对应面板/反馈可能失败；不改动用户桌面 profile',
      '实测（x86_64 模拟器 vC 4055）：远控进入后打开侧栏，列出 2 条电脑端会话「mock 电脑端会话」「另一个电脑会话」；点后者切换成功（session/follow 请求 sess-existing），在其中发 ping3 → 收到「（mock）已收到你的消息：ping3」，header 显示「另一个电脑会话」——即 _http 修复后 session/list 能加载、已有会话能打开并继续对话',
      '实测（远端停止）：在另一会话 sess-mock 发 slow → UI 显示运行中/停止方块；点停止 → 电脑端 mock 日志出现 session/cancel（request.sessionId = sess-mock），随后 turn/end cancelled，UI 回到可发送的空闲态（取消路径与 1.9.33 相同，本次只新增 _http 初始化）',
      '边界（必须知道）：① 只在 x86_64 模拟器 + 电脑端 mock 测试服务上验证，未与真实 DSH 桌面端做端到端联调；arm64 未真机；② 电脑侧需更新 lan-bridge（新流 allow：session/follow / workspace/follow / $events / sessionAutoResume / watch，含 $events 拆分修复）；③ 不改动用户桌面 profile；④ 远控模式不加载电脑宿主插件槽（有意）；⑤ goals/get、skills/list、schedule/catalog、messageFeedback/list 仍未 allow —— 发送回复后会看到「反馈状态加载失败」提示，属该限制，不影响基础对话；⑥ 返回本地用系统返回键',
      'versionCode 2055',
    ],
  },
  'DSH-1.9.34-x86_64.apk': {
    title: 'DSH 1.9.34 · x86_64',
    tag: '历史',
    lines: [
      '安卓模拟器 / x86 设备用这个',
      '与 arm64 版功能完全相同，只是 ABI 不同',
      '同样包含远控修复：远端会话列表可加载/可切换、403 与票失效分开、远控跳过宿主插件槽',
      '边界同 1.9.33（电脑侧需更新 lan-bridge；非核心端点未 allow；不改桌面 profile）',
      '实测通过：侧栏列出电脑端 2 条会话、切换并继续对话（ping3）、远端点停止能发出 session/cancel 并收到 turn/end cancelled（电脑端为 mock 测试服务）',
      '边界：仅 x86_64 模拟器 + mock 服务，未与真实 DSH 桌面端到端、arm64 未真机；电脑侧需更新 lan-bridge；不改桌面 profile；远端不加载宿主插件槽；messageFeedback 等未 allow（会看到「反馈状态加载失败」提示）',
      'versionCode 4055',
    ],
  },
  'DSH-1.9.33-arm64-v8a.apk': {
    title: 'DSH 1.9.33 · arm64-v8a',
    tag: '历史',
    lines: [
      '真机（绝大多数安卓手机/平板）用这个',
      '远控首版：设置 → 电脑连接 → 「连接电脑（远控）」，手机经 lan-bridge 直连电脑端的会话（不再只在本机跑会话）',
      '连接安全：用配对票（ticket）建立连接，并对服务端证书做 TLS pin 校验',
      'lan-bridge 放行远控要用的流端点：session/follow、workspace/follow、$events、sessionAutoResume/watch',
      '实测（x86_64 模拟器 Android 16）：设置 → 电脑连接 → 「连接电脑（远控）」→ 进入远端 ChatPage（工作区显示 workspace）→ 输入 pping2 发送 → 手机 UI 收到并显示「（mock）已收到你的消息：pping2」。链路是真实 TLS + 真实 lan-bridge，对端是 mock 测试服务（host、53988、stub gateway、_share/remote_mock），**不是真实桌面 DSH**',
      '同次实测：mock 重启使旧票失效后，重连会自动走 bridge/auth 强制换票恢复（不再 401 / ticket-invalid）；远控模式下 plugin/slots 被 hard-deny 且不再误报红卡，也不会反复刷票；$events 的无斜杠拆分修复已生效',
      '在本包里远控能做什么：连接后在手机上直接进入电脑端的会话，正常收发对话（本版实测的就是这一条主链路）',
      '怎么退出远控：设置 → 电脑连接 →「连接电脑（远控）」进入；返回本地界面用系统返回键',
      '边界：① 只在 x86_64 模拟器验证，未与真实 DSH 桌面端到端联调，arm64 未真机；② 电脑侧需要更新 lan-bridge（新流 allow：session/follow / workspace/follow / $events / sessionAutoResume / watch，含 $events 拆分修复）；③ 未改动用户桌面的 profile；④ 远控模式有意不加载电脑宿主的插件槽；⑤ goals/get、skills/list、schedule/catalog、messageFeedback/list 等非核心端点仍未 allow，远端里对应面板/反馈可能失败，不影响基础对话',
      'versionCode 2054',
    ],
  },
  'DSH-1.9.33-x86_64.apk': {
    title: 'DSH 1.9.33 · x86_64',
    tag: '历史',
    lines: [
      '安卓模拟器 / x86 设备用这个',
      '与 arm64 版功能完全相同，只是 ABI 不同',
      '同样包含远控首版（配对票 + TLS pin 连接电脑端会话；桥接放行 session/follow、workspace/follow、$events、sessionAutoResume/watch）',
      '实测通过：远控连接进入电脑端会话、收发消息（对端为真实 lan-bridge + mock 测试服务，非真实桌面 DSH）；旧票失效后自动强制换票；远控模式不加载宿主插件槽、不误报红卡',
      '边界：仅 x86_64 模拟器（Android 16），arm64 未真机、未与真实桌面 DSH 端到端；电脑侧需更新 lan-bridge（新流 allow + $events 拆分修复）；未改桌面 profile；goals/skills/schedule/messageFeedback 等非核心端点未 allow，相应面板可能失败',
      'versionCode 4054',
    ],
  },
  'DSH-1.9.32-arm64-v8a.apk': {
    title: 'DSH 1.9.32 · arm64-v8a',
    tag: '历史',
    lines: [
      '真机（绝大多数安卓手机/平板）用这个',
      '修复命令无法停止：点「停止」时取消探针会传入正在执行的 shell / pwsh；shell 侧 5ms 轮询取消→杀整棵进程组→按 cancelled（不是 timeout）收尾；pwsh 侧取消→SIGKILL 宿主，不再进自动重试、也不再伪装成 SIGABRT',
      '工具返回后的收尾：AgentLoop 在工具返回后仍落 tool/result，并按取消收尾、补齐未派发的调用',
      '强杀后会话可打开：日志停在 assistant(tool_calls) 与 tool/result 之间时，派生历史自动补一条 {role:\'tool\', content:\'No result provided\', isError:true}，避免上游 400 让会话永久打不开',
      '实测（x86_64 模拟器 vC 4053）：前台 shell `sleep 600`（pid 25303）运行中点停止，2 秒内 sleep/sh 进程消失；session 日志有 tool/result cancelled=true、文本「[shell: 已按用户停止中止（进程组已整组终止）]」、turn/end {"kind":"cancelled"}；UI 轮末显示「已停止」',
      '实测（同一模拟器）：sleep 600 运行中 am force-stop → 冷启出现「正在继续会话 0/1」，auto-resume 在补上缺失 tool/result 后成功发起续跑；点恢复卡的会话行可打开会话，打开后主按钮是**停止方块**（不是发送箭头）→ 点击后新 sleep 进程 2 秒内消失、turn/end cancelled，恢复卡变「已继续 1 个会话」',
      '边界：以上为 x86_64 模拟器实测；自动续跑仍会尝试续跑被强停的会话（是否改为不续跑属另一个产品决策），但现在可以先打开会话、再点停止',
      'versionCode 2053',
    ],
  },
  'DSH-1.9.32-x86_64.apk': {
    title: 'DSH 1.9.32 · x86_64',
    tag: '历史',
    lines: [
      '安卓模拟器 / x86 设备用这个',
      '与 arm64 版功能完全相同，只是 ABI 不同',
      '同样包含：停止能真正杀掉 shell/pwsh、工具返回后按取消收尾、强杀后缺的 tool/result 自动补 No result provided',
      '实测通过：前台 sleep 600 点停止 → 2 秒内进程消失、tool/result cancelled=true、turn/end cancelled、轮末「已停止」；强杀冷启后 auto-resume 续跑，打开会话即有停止方块可点停',
      '边界：仅 x86_64 模拟器实测；自动续跑仍会尝试续跑被强停的会话（产品决策另议）',
      'versionCode 4053',
    ],
  },
  'DSH-1.9.31-arm64-v8a.apk': {
    title: 'DSH 1.9.31 · arm64-v8a',
    tag: '历史',
    lines: [
      '真机（绝大多数安卓手机/平板）用这个',
      '流式思考不再重复：网关在同一个 chunk 里同时给 reasoning_content 与 reasoning 时只发一片，优先用 reasoning_content（此前会把同一段话追加两遍）',
      '模型输出时权限选择按钮不再闪：此前每次重建会先把快照清空再读回，中间那一帧 chip 整颗消失；现在保留旧值直到新值到达，宿主也缓存读写口不再每帧新建',
      '图像生成设置新增「获取可用模型」：按当前 base_url / api_key 拉 /models 列表，点选即写回 model；原来写死的内网 quna-image 占位已清掉',
      '新增单轮步数上限可设置：general.max_steps，默认 32、可填 1–1024，下一轮生效',
      'pwsh 宿主在请求写出后崩溃时不再自动重跑（避免命令重复执行/重复副作用），直接报出信号；CoreCLR SIGABRT 的根因仍未定位，属已知未解问题',
      '实测（x86_64 模拟器 vC 4052）：设置 → 通用页「单轮步数上限」显示 32；在 UI 改成 8 → settings.json 里 general.max_steps 落为 "8"；再改回 32 → 持久化为 "32"',
      '实测（同一模拟器）：图像生成页的 hint 已是 https://api.example.com/v1（quna-image 占位已清）；填入本地网关 base_url → 点「获取可用模型」→ 弹层「可用生图模型（4）」列出 deepseek-v4.1-flash / -1214 / -eco / minimax-m4；点 minimax-m4 → model 输入框变为 minimax-m4，settings.json 的 image.user 同时有 base_url 与新 model（这是用本地网关 /models 验证机制，不等于真生图供应商可用）',
      '流式思考去重与权限 chip 不闪：只有代码 + 单测覆盖（MSVC dsh_tests / Dart 测试均通过），**实机流式未采到 reasoning 内容**（本次重试只返回正文，低思考模型未发 reasoning，之前一次还遇到 QUOTA），因此未做肉眼复现',
      'versionCode 2052',
    ],
  },
  'DSH-1.9.31-x86_64.apk': {
    title: 'DSH 1.9.31 · x86_64',
    tag: '历史',
    lines: [
      '安卓模拟器 / x86 设备用这个',
      '与 arm64 版功能完全相同，只是 ABI 不同',
      '同样包含：思考不再重复、权限 chip 不闪、图像生成「获取可用模型」、单轮步数上限 general.max_steps、pwsh 崩溃不自动重跑',
      '实测通过：单轮步数上限 32↔8↔32 在 UI 改完落到 settings.json 的 general.max_steps（"8" / "32"）；图像生成「获取可用模型」能从本地网关 /models 拉到 4 个候选并写回 model',
      '思考去重与权限 chip 只有单测覆盖，实机流式未采到 reasoning（未做肉眼验证）；CoreCLR SIGABRT 根因仍未定位',
      'versionCode 4052',
    ],
  },
  'DSH-1.9.30-arm64-v8a.apk': {
    title: 'DSH 1.9.30 · arm64-v8a',
    tag: '历史',
    lines: [
      '真机（绝大多数安卓手机/平板）用这个',
      '新增预置 CPython 3.14.11 基础包（官方 Android embeddable 裁剪版：arm64 12,364,986 B、x64 12,756,157 B，约 12.4–12.8 MB）',
      '裁剪口径：无 pip、无第三方包；test / idlelib / tkinter 等已剔除；保留 ssl / sqlite3 / ctypes / zlib',
      '首次启动按 ABI 选一份解压到 <home>/python；pwsh 内可直接用 python3 / python（稳定 wrapper 在 dsh/bin，PATH 已前置）',
      '本包已更新 pwsh 宿主（VERSION 6DE5F763D76C-202612180245 / 7C0FF07F4577-202612180245，_pwsh_host.dll 17,920 B）：python3/python 改为注册成 pwsh 函数，经 /system/bin/sh 调 linker64 wrapper（应用数据目录里的 ELF 不能直接 execve，解压后补了 chmod 755）',
      'python3 / python 是 pwsh 函数：→ /system/bin/sh → <home>/python/bin 下的 linker64 形态 wrapper（应用数据目录的 ELF 不能直接 execve）；首次解压后补 chmod 755',
      '实测（x86_64 模拟器，vC 4051，App 域清空 dsh/python+marker+bin 模拟首启）：自动解压后 bin/python3 与 python/bin/python3 均为 755；pwsh `python3 --version` → Python 3.14.11（退出 0）；`python3 -c` 导入 ssl/sqlite3/ctypes/zlib 全部成功（ssl = OpenSSL 3.5.10、sqlite 3.53.4、ctypes 64 位、zlib 1.2.8，退出 0）',
      '边界：只在 pwsh（PowerShell）里可用——shell 工具里直接敲 python3 不可用；arm64 版尚未真机实测；无 pip、无第三方包',
      '体积说明：每份 APK 里都同时打进 x64 与 arm64 两个 python zip（单包约 +24.9 MB）；若以后按 ABI 拆分可再省约 12 MB，需要另改打包脚本',
      'versionCode 2051',
    ],
  },
  'DSH-1.9.30-x86_64.apk': {
    title: 'DSH 1.9.30 · x86_64',
    tag: '历史',
    lines: [
      '安卓模拟器 / x86 设备用这个',
      '与 arm64 版功能完全相同，只是 ABI 不同',
      '同样内置 CPython 3.14.11 基础包（x64 12,756,157 B 裁剪 embeddable），首启解压到 <home>/python，pwsh 内 python3/python 可用',
      '本包已更新 pwsh 宿主（VERSION 7C0FF07F4577-202612180245）：python3/python 经 linker64 wrapper 启动（不 execve 应用数据目录 ELF）',
      '实测通过（本模拟器）：首启自动解压后 python3 --version → Python 3.14.11（退出 0）；ssl/sqlite3/ctypes/zlib 导入全部成功（OpenSSL 3.5.10、sqlite 3.53.4、ctypes 64 位、zlib 1.2.8）',
      'python3 / python 是 pwsh 函数 → /system/bin/sh → linker64 wrapper（解压后 chmod 755）；只在 pwsh 内可用，shell 工具裸 python3 不可用；无 pip / 无第三方包',
      'versionCode 4051',
    ],
  },
  'DSH-1.9.29-arm64-v8a.apk': {
    title: 'DSH 1.9.29 · arm64-v8a',
    tag: '历史',
    lines: [
      '真机（绝大多数安卓手机/平板）用这个',
      'pwsh 的 PATH 改为 App 内绝对路径 shim：启动时在 HOME/bin 下按已知命令名逐个建 wrapper 并前置 PATH，不再依赖枚举 /system/bin——避免在受限目录里枚举失败导致命令全找不到（本轮随本包内置的 pwsh 宿主一起生效）',
      '「+」菜单新增「授权文件给 Agent」：用系统文件选择器逐次授权，取持久 URI 权限，把选中的文档复制到会话工作区的 _grants/，agent 的 read/glob/grep 用相对路径即可读到',
      'SAF 授权范围只限你**亲手选中**的文档（Downloads、相册、其他 App 通过系统文档提供者暴露的文件）；不能读取系统或其它应用的私有数据，也不会遍历或整盘复制',
      '实测（x86_64 模拟器，versionCode 4050）：新宿主 VERSION 455B8522A562-202612180003、_pwsh_host.dll 17408 B；home/bin 下有 38 个 shim；`Get-Command sh -CommandType Application` 返回 home/bin/sh，`sh -c "echo OK"` 输出 OK、exit=0',
      '实测注意事项：首次调用 sh 时出现过一次 pwsh 宿主 SIGABRT，自动重启重试后成功；随后 7 次 sh 调用全部干净。该 SIGABRT 仍是已知未解问题',
      'SAF 实测：+ → 授权文件给 Agent → DocumentsUI 的 Downloads 里选 saf_test_1929.txt → 提示「已授权 1 个文件给 Agent：_grants/saf_test_1929.txt」；workspace/_grants/saf_test_1929.txt 存在（18 B，内容 SAF_GRANT_1929_OK），agent 的 glob 能找到、read 返回同一内容',
      'SAF 只在你自己点「授权文件给 Agent」时弹系统选择器，agent 不会主动请求选文件；每次授权写一个新的 _grants 目录（同一工作区多次授权互不覆盖）；只能读你亲手选中的文档，不能读系统或其它应用私有数据',
      '旧会话中已生成的坏历史仍需新建或压缩会话',
      'versionCode 2050',
    ],
  },
  'DSH-1.9.29-x86_64.apk': {
    title: 'DSH 1.9.29 · x86_64',
    tag: '历史',
    lines: [
      '安卓模拟器 / x86 设备用这个',
      '与 arm64 版功能完全相同，只是 ABI 不同',
      '同样包含 pwsh PATH shim 与「授权文件给 Agent」（SAF 逐次授权 → 复制到 workspace/_grants）',
      '实测通过（模拟器，vC 4050）：pwsh PATH shim 可用（38 个 shim、`sh -c "echo OK"` → OK/exit=0；首次 sh 曾出现一次宿主 SIGABRT，自动重试后正常）；SAF 授权 → workspace/_grants 后 agent 能 glob/read 到同一内容',
      'SAF 仅在你点击「授权文件给 Agent」时触发，agent 不会主动请求；每次授权新建 _grants 目录；只读你选中的文档，不能读系统或其他应用私有数据',
      'versionCode 4050',
    ],
  },
  'DSH-1.9.28-arm64-v8a.apk': {
    title: 'DSH 1.9.28 · arm64-v8a',
    tag: '历史',
    lines: [
      '真机（绝大多数安卓手机/平板）用这个',
      'shell 输出上限对齐原版：默认 64,000 字节/流（此前是 1 MiB），保留尾部；完整输出落 spill 文件（单流上限 64 MiB），被截断时在文本尾部给出 `[output truncated; full output: <路径>]`，模型可按路径读全文',
      '设置页改为「先出页头、数据随后」的加载态，进入设置不再整页空白等待',
      'pwsh 工具的 cwd 改为会话目录；输出按 [stderr] 分段，并附退出码文本（exit N；exit N 的捕获已改用 PSHost.SetShouldExit 修好，待真机验证）',
      'llm provider 选择按优先级生效（不再被低优先级 provider 覆盖）',
      '配对改为一次性 6 位配对码：桌面显示码、手机输入，内核透传校验结果',
      '自动压缩在每一步的 pre-step 按阈值触发（阶段 2 已接线）；Android x64 端到端 probe 通过（compaction start/summary/end 成对、历史缩小、auto=false 不压）',
      '本包内置的 pwsh 宿主已更新（VERSION 2DB68B2472A4-202612171710 / 376D1E7D9424-202612171711，运行时会重新解压），exit N 的修复随宿主生效——需安装本包后才可见',
      '注意：自动压缩还未做溢出重试钩子；PATH 与 SIGABRT 两项已知问题未修',
      'versionCode 2049',
    ],
  },
  'DSH-1.9.28-x86_64.apk': {
    title: 'DSH 1.9.28 · x86_64',
    tag: '历史',
    lines: [
      '安卓模拟器 / x86 设备用这个',
      '与 arm64 版功能完全相同，只是 ABI 不同',
      '同样包含 shell 64,000 B/流 + spill、设置页加载态、pwsh cwd/退出码（exit N 已修，待真机验证）、provider 优先级、6 位配对码、自动压缩阶段 2',
      '自动压缩 Android x64 端到端 probe 通过；溢出重试钩子未做',
      '内置 pwsh 宿主已更新（VERSION 2DB68B2472A4-202612171710），重装后运行时重新解压才生效',
      'versionCode 4049',
    ],
  },
  'DSH-1.9.27-arm64-v8a.apk': {
    title: 'DSH 1.9.27 · arm64-v8a',
    tag: '历史',
    lines: [
      '真机（绝大多数安卓手机/平板）用这个',
      '修 1.9.24+45～1.9.26+47 的 shell 截断回归：短命令输出不再被 NUL 补到每流约 1MiB（两流合计约 2MiB），此前会让下一轮请求报 context length exceeded',
      '短输出原样返回、不补 NUL；长输出仍保留尾部，并保证不超过 1MiB（只对触顶的输出加截断提示）',
      '注意：旧会话里已写入的坏历史不会消失，升级后请新建会话（或对旧会话做压缩）后再继续',
      'versionCode 2048',
    ],
  },
  'DSH-1.9.27-x86_64.apk': {
    title: 'DSH 1.9.27 · x86_64',
    tag: '历史',
    lines: [
      '安卓模拟器 / x86 设备用这个',
      '与 arm64 版功能完全相同，只是 ABI 不同',
      '同样修 shell 截断回归（短输出不再补 NUL）；旧会话里的坏历史请新建会话或压缩后再用',
      'versionCode 4048',
    ],
  },
  'DSH-1.9.26-arm64-v8a.apk': {
    title: 'DSH 1.9.26 · arm64-v8a',
    tag: '历史',
    lines: [
      '图片上传前压缩（最长边 1568、约 ≤300KB）+ 内核单次请求图片总预算 512KB（原始字节，超限跳过最旧、单张超限整张跳过），修复发图报 CONTEXT_WINDOW_EXCEEDED',
      '窄屏底部统计 dock 改为换行排版，读数不再被截成「2 轮…」「10…」',
      '实测状态：x86_64 在 android-16 模拟器覆盖安装 4046→4047 成功、启动正常、logcat 无 E/flutter 与 FATAL；发送「hello」时上游返回额度用尽（QUOTA，环境限制，与先前 402 同源），未取得真实回复；arm64 提交用户真机验证',
      'versionCode 2047',
    ],
  },
  'DSH-1.9.26-x86_64.apk': {
    title: 'DSH 1.9.26 · x86_64',
    tag: '历史',
    lines: [
      '安卓模拟器 / x86 设备用这个',
      '与 arm64 版功能完全相同，只是 ABI 不同',
      '实测状态：覆盖安装成功、启动正常、无 Flutter 异常/FATAL；上游额度用尽导致回复未验证（环境限制）',
      'versionCode 4047',
    ],
  },

  'DSH-1.9.25-arm64-v8a.apk': {
    title: 'DSH 1.9.25 · arm64-v8a',
    tag: '历史',
    lines: [
      '设置页返回后模型目录刷新，新模型无需重启即可选；QUOTA 判定按原版收紧',
      '实测状态：x86_64 在 android-16 模拟器实测启动正常、无 Flutter exception/FATAL；设置 → 插件管理 → 「打开插件页」可正常打开并列出运行时插件（此前无响应）；「设置返回后免重启选新模型」与「你好」回复待下一轮补测；arm64 提交用户真机验证',
      'versionCode 2046',
    ],
  },
  'DSH-1.9.25-x86_64.apk': {
    title: 'DSH 1.9.25 · x86_64',
    tag: '模拟器',
    lines: [
      '安卓模拟器 / x86 设备用这个',
      '与 arm64 版功能完全相同，只是 ABI 不同',
      '已在 android-16 x86_64 模拟器实测：对话正常、插件页可打开（运行时插件清单可见）',
      'versionCode 4046',
    ],
  },

  'DSH-1.9.24-arm64-v8a.apk': {
    title: 'DSH 1.9.24 · arm64-v8a',
    tag: '历史',
    lines: [
      '审查报告剩余修复：lan-bridge 配对鉴权加固、WS/JSON 加固、shell 进程组与 PTY 时限、OpenAI 流式 tool call、FFI 命名空间与 Dart 错误串释放、下载页保留名、插件页按钮接线',
      '实测状态：x86_64 在 android-16 模拟器实测「你好」正常回复无 400；设置 → 插件管理 → 「打开插件页」可正常打开并列出运行时插件（此前无响应）；logcat 无 Flutter exception/FATAL；arm64 提交用户真机验证',
      'versionCode 2045',
    ],
  },
  'DSH-1.9.24-x86_64.apk': {
    title: 'DSH 1.9.24 · x86_64',
    tag: '历史',
    lines: [
      '安卓模拟器 / x86 设备用这个',
      '与 arm64 版功能完全相同，只是 ABI 不同',
      '已在 android-16 x86_64 模拟器实测：对话正常、插件页可打开（运行时插件清单可见）',
      'versionCode 4045',
    ],
  },
  'DSH-1.9.23-arm64-v8a.apk': {
    title: 'DSH 1.9.23 · arm64-v8a',
    tag: '历史',
    lines: [
      '审查修复批次：shims 被 .gitignore 误伤 / embed 缺失 FATAL；调度 fire UAF；tar size 溢出；Crc32 竞争；subagent 锁 / 线程回收 / 序号 / 异常回滚 / SessionOriginUnlisted',
      '实测状态：x86_64 在 android-16 模拟器实测「你好」正常回复、会话页/设置页/统计页正常、无 400、logcat 无 Flutter exception/FATAL；arm64 与插件页运行时提交用户真机验证',
      'versionCode 2044',
    ],
  },
  'DSH-1.9.23-x86_64.apk': {
    title: 'DSH 1.9.23 · x86_64',
    tag: '模拟器',
    lines: [
      '安卓模拟器 / x86 设备用这个',
      '与 arm64 版功能完全相同，只是 ABI 不同',
      '已在 android-16 x86_64 模拟器实测：对话回复正常、插件管理设置页可打开（「打开插件页」按钮本院未响应，未进一步测）',
      'versionCode 4044',
    ],
  },
  'DSH-1.9.22-arm64-v8a.apk': {
    title: 'DSH 1.9.22 · arm64-v8a',
    tag: '历史',
    lines: [
      '修复 team_task_create / get / update 等工具 schema 的 required 类型错误（移到 object 级数组），解决模型请求 400「Invalid schema for function」',
      '实测状态：x86_64 在 android-16 模拟器实测「你好」与「用 pwsh 运行 2+3」均正常完成轮次，无 400 / Invalid schema；arm64 提交用户真机验证',
      'versionCode 2043',
    ],
  },
  'DSH-1.9.22-x86_64.apk': {
    title: 'DSH 1.9.22 · x86_64',
    tag: '模拟器',
    lines: [
      '安卓模拟器 / x86 设备用这个',
      '与 arm64 版功能完全相同，只是 ABI 不同',
      '已在 android-16 x86_64 模拟器实测：普通对话与带 pwsh 工具调用的轮次均正常',
      'versionCode 4043',
    ],
  },
  'DSH-1.9.21-arm64-v8a.apk': {
    title: 'DSH 1.9.21 · arm64-v8a',
    tag: '历史',
    lines: [
      '修复键盘打开时点「思考 / 模型 / + / 权限」chip 会失焦、键盘与菜单一起被收起（TextFieldTapRegion + MenuAnchor keepTriggerFocus）',
      '实测状态：x86_64 在 android-16 模拟器实测：键盘弹出后点「思考」菜单打开且 mInputShown 仍为 true，点「+」附件/指令菜单同样保持键盘；arm64 提交用户真机验证',
      'versionCode 2042',
    ],
  },
  'DSH-1.9.21-x86_64.apk': {
    title: 'DSH 1.9.21 · x86_64',
    tag: '模拟器',
    lines: [
      '安卓模拟器 / x86 设备用这个',
      '与 arm64 版功能完全相同，只是 ABI 不同',
      '已在 android-16 x86_64 模拟器实测：键盘打开时点思考/+ 菜单不再收起键盘',
      'versionCode 4042',
    ],
  },
  'DSH-1.9.20-arm64-v8a.apk': {
    title: 'DSH 1.9.20 · arm64-v8a',
    tag: '历史',
    lines: [
      '修复模型能力页保存失效：显示名称 / 上下文窗口 / 最大输出改为输入即写回草稿，点保存拿到新值',
      '实测状态：x86_64 已在 android-16 模拟器实测「改显示名称与上下文窗口后不按回车直接点保存」→ settings 文档写入 display_name=flash-test、context_window=64000，重开能力页仍是新值；arm64 提交用户真机验证',
      'versionCode 2041',
    ],
  },
  'DSH-1.9.20-x86_64.apk': {
    title: 'DSH 1.9.20 · x86_64',
    tag: '模拟器',
    lines: [
      '安卓模拟器 / x86 设备用这个',
      '与 arm64 版功能完全相同，只是 ABI 不同',
      '已在 android-16 x86_64 模拟器实测：能力页改值不按回车直接保存 → 落盘生效、重开仍显示新值',
      'versionCode 4041',
    ],
  },
  'DSH-1.9.19-arm64-v8a.apk': {
    title: 'DSH 1.9.19 · arm64-v8a',
    tag: '历史',
    lines: [
      '修复跨轮历史图片丢失：会话里已有图片消息时，后续纯文本不再报 HTTP 400 empty_message_content',
      'subagent MVP：subagent 工具可派子代理，子代理结算通知驱动父会话追加一轮结果',
      'list_agents 可列出当前 agent 树；深度 / 并发上限与子级禁问、日程禁投保护',
      '实测状态：x86_64 已在 android-16 模拟器验证「历史带图会话后纯文本正常回复」与「subagent 派出子代理、结果经完成通知回到主会话」；arm64 提交用户真机验证',
      'versionCode 2040',
    ],
  },
  'DSH-1.9.19-x86_64.apk': {
    title: 'DSH 1.9.19 · x86_64',
    tag: '模拟器',
    lines: [
      '安卓模拟器 / x86 设备用这个',
      '与 arm64 版功能完全相同，只是 ABI 不同',
      '已在 android-16 x86_64 模拟器实测：历史图片会话后的纯文本回复正常；subagent 子代理执行并在主会话收到结果',
      'versionCode 4040',
    ],
  },
  'DSH-1.9.18-arm64-v8a.apk': {
    title: 'DSH 1.9.18 · arm64-v8a',
    tag: '历史',
    lines: [
      '修复纯图片用户消息被丢弃（user/message 建行判据加 attachments）',
      '已发送气泡显示图片缩略图，历史回显同样生效（两种附件形状兼容）',
      '实测状态：x86_64 已在 android-16 模拟器验证「文字+图片」消息的气泡内显示图片框与文字；纯图片发送的完整链路与 arm64 提交用户真机验证',
      'versionCode 2039',
    ],
  },
  'DSH-1.9.18-x86_64.apk': {
    title: 'DSH 1.9.18 · x86_64',
    tag: '模拟器',
    lines: [
      '安卓模拟器 / x86 设备用这个',
      '与 arm64 版功能完全相同，只是 ABI 不同',
      '已在 android-16 x86_64 模拟器验证：文字+图片消息气泡里出现图片缩略图与文字（此前为空白气泡）',
      'versionCode 4039',
    ],
  },
  'DSH-1.9.17-arm64-v8a.apk': {
    title: 'DSH 1.9.17 · arm64-v8a',
    tag: '历史',
    lines: [
      '恢复卡：关不掉 / 顶部碎块 / 吞掉点击（Transform 无限约束）已修复',
      '过程组：展开后能真正看到思考与工具调用行（不再是空）',
      '用户发图片：真实 vision 透传，模型能描述图片内容',
      'base_url 末尾带 /v1 时不再拼出 /v1/v1 重复路径',
      '每轮用量面板在窄屏不再越出屏幕左右缘',
      '实测状态：x86_64 已在 android-16 模拟器验证 恢复卡显示/关闭/进会话、过程组展开、图片 vision 与用量面板；arm64 提交用户真机验证',
      'versionCode 2038',
    ],
  },
  'DSH-1.9.17-x86_64.apk': {
    title: 'DSH 1.9.17 · x86_64',
    tag: '模拟器',
    lines: [
      '安卓模拟器 / x86 设备用这个',
      '与 arm64 版功能完全相同，只是 ABI 不同',
      '已在 android-16 x86_64 模拟器验证：恢复卡正常渲染且「关闭」生效、invalid matrix 计数 0；过程组展开出现思考/工具行；图片 vision 模型正确描述；用量面板完整在屏内',
      'versionCode 4038',
    ],
  },
  'DSH-1.9.16-arm64-v8a.apk': {
    title: 'DSH 1.9.16 · arm64-v8a',
    tag: '历史',
    lines: [
      '运行时权限申请：相机 / 麦克风 / 通知 / 媒体读取（首页启动时申请）',
      '+ 号可选「选择图片 / 选择文件」，附件随消息一起发送（上传 + 发送链路）',
      '强杀自动续跑冻结 / 竞态修复',
      '会话 blank 即时、过程组逐轮、切回会话滚动恢复',
      '实测状态：x86_64 侧已在 android-16 模拟器验证启动、会话列表、权限弹窗、+ 号附件菜单；arm64 与模型回复 / 附件实际发送 / 强杀恢复提交用户真机验证',
      'versionCode 2037',
    ],
  },
  'DSH-1.9.16-x86_64.apk': {
    title: 'DSH 1.9.16 · x86_64',
    tag: '模拟器',
    lines: [
      '安卓模拟器 / x86 设备用这个',
      '与 arm64 版功能完全相同，只是 ABI 不同',
      '已在 android-16 x86_64 模拟器验证启动、会话列表、权限弹窗到「照片/通知」、+ 号出现「选择图片/选择文件」',
      'versionCode 4037',
    ],
  },
  'DSH-1.9.15-arm64-v8a.apk': {
    title: 'DSH 1.9.15 · arm64-v8a',
    tag: '历史',
    lines: [
      '用量/统计 dock（「N 轮 N 步」）移回输入卡外，与原版 InputBar 结构一致',
      '窄屏统计读数改为整段只在末尾省略（不再逐段「…」）',
      '版本号测试去掉硬编码，随 pubspec 自动跟随',
      '本轮仅在 android-16 x86_64 模拟器实测启动/连会话/发消息/统计页；arm64 未真机实测',
      'versionCode 2036',
    ],
  },
  'DSH-1.9.15-x86_64.apk': {
    title: 'DSH 1.9.15 · x86_64',
    tag: '模拟器',
    lines: [
      '安卓模拟器 / x86 设备用这个',
      '与 arm64 版功能完全相同，只是 ABI 不同',
      '已在 android-16 x86_64 模拟器实测：启动、会话页 dock 在卡片外、统计页正常',
      'versionCode 4036',
    ],
  },
  'DSH-1.9.14-arm64-v8a.apk': {
    title: 'DSH 1.9.14 · arm64-v8a',
    tag: '历史',
    lines: [
      '热修 1.9.13：修复「会话不可用」（内核 session/list 自死锁导致启动后会话起不来）',
      '热修 1.9.13：恢复卡的 watch 帧补上 streamId',
      '本轮仅在 android-16 x86_64 模拟器实测启动与连接；arm64 未真机实测',
      '内置 PowerShell 7 运行时，首次启动自动解压到应用私有目录',
      'versionCode 2035',
    ],
  },
  'DSH-1.9.14-x86_64.apk': {
    title: 'DSH 1.9.14 · x86_64',
    tag: '模拟器',
    lines: [
      '安卓模拟器 / x86 设备用这个',
      '与 arm64 版功能完全相同，只是 ABI 不同',
      '已在 android-16 x86_64 模拟器实测：启动完成、内核监听、连接成功、输入区占位正常',
      'versionCode 4035',
    ],
  },
  'DSH-1.9.13-arm64-v8a.apk': {
    title: 'DSH 1.9.13 · arm64-v8a',
    tag: '历史',
    lines: [
      '真机（绝大多数安卓手机/平板）用这个（本轮未在真机实测）',
      '本轮新增（对照原版 rc2）：统计视图、会话自动续跑与恢复卡、Markdown 公式渲染',
      '设置：通用设置改分组卡片；模型行折叠成一行、编辑器拆「模型 / 高级设置」两段',
      '代码预览：文件内查找与复制；右栏页签条可压缩并横向滚动；菜单搜索',
      '内核侧：latest-reminder 与工作目录上下文、models 目录协议、INVALID_TOOL_ARGUMENTS 错误码',
      '内置 PowerShell 7 运行时，首次启动自动解压到应用私有目录',
      'versionCode 2034',
    ],
  },
  'DSH-1.9.13-x86_64.apk': {
    title: 'DSH 1.9.13 · x86_64',
    tag: '模拟器',
    lines: [
      '安卓模拟器 / x86 设备用这个',
      '与 arm64 版功能完全相同，只是 ABI 不同',
      '本轮未在模拟器实测',
      'versionCode 4034',
    ],
  },
  'DSH-1.9.11-arm64-v8a.apk': {
    title: 'DSH 1.9.11 · arm64-v8a',
    tag: '历史',
    lines: [
      '真机（绝大多数安卓手机/平板）用这个',
      '过程分组：同一轮相邻的工具调用合成一组，组头显示「已完成，用时 N」',
      '技能菜单：输入 / 可同时选命令与技能，已发文本里的 /名字 显示为技能 chip',
      '输入区：草稿按会话保存、选中文本可引用、命令幽灵提示、图片/文件引用 chip',
      '工具卡：read_image 图片卡、web 搜索来源卡、问答转录卡；终端行显示退出码胶囊',
      '作业面板：运行中/已结束分组、行内输出展开与复制、状态时长',
      '设置：字号/代码字号/终端字号/字体族可调、连接状态指示、账号退出确认、模型目录与行排序',
      '定时任务：详情页可改名称与指令、执行位置可选、会话顶部任务目录、会话行时钟标记',
      '插件：包详情页、安装源选择、预设模式指南、插件市场发现页',
      '本版说明：附件上传、模型徽标、计划审阅、Cordis 面板仍缺内核数据源，界面上不显示',
      '内置 PowerShell 7 运行时，首次启动自动解压到应用私有目录',
      'versionCode 2032',
    ],
  },
  'DSH-1.9.11-x86_64.apk': {
    title: 'DSH 1.9.11 · x86_64',
    tag: '模拟器',
    lines: [
      '安卓模拟器 / x86 设备用这个',
      '与 arm64 版功能完全相同，只是 ABI 不同',
      '本轮已在 android-36 x86_64 模拟器上实测启动与设置页字体组',
      'versionCode 4032',
    ],
  },

  // ---- 高斯泼溅相机采集端 ----
  // 真机（含小米17）与模拟器都直接用同一个通用包：这个包同时带 arm64 + x86_64
  // 两套 ABI，装上即可，不需要像 DSH 那样分两个包发。
  'GSplat-Camera-1.5-udp-discovery.apk': {
    title: 'GSplat Camera 1.5',
    tag: '高斯泼溅',
    lines: [
      '手机当相机，把画面实时推到电脑上的 3DGS 管线',
      '不用填电脑 IP：启动后在局域网广播自动找后端（电脑上的后端会应答）',
      '首次启动需授予相机权限',
    ],
  },

  'flclash-aws.yaml': {
    title: 'FlClash 配置 · AWS 悉尼 Hysteria2',
    tag: '配置',
    lines: [
      '只让 Claude / ChatGPT 走 AWS 悉尼隧道，其余全部直连',
      'FlClash 里删掉旧配置后导入；需管理员运行并开启 TUN',
      '文件内含节点密码，别转发给别人',
    ],
  },
};

const TITLE = '局域网下载';

// _share 里还堆着几百个调试产物（xml / ps1 / png / mp4），白名单必须精确到扩展名，
// 放宽成"任意文件"会把它们一起暴露给局域网内所有设备。
const ALLOWED_EXT = new Set(['.apk', '.yaml']);

function isAllowed(name) {
  return ALLOWED_EXT.has(path.extname(name).toLowerCase());
}

function humanBytes(n) {
  if (n < 1024) return n + ' B';
  if (n < 1024 * 1024) return (n / 1024).toFixed(1) + ' KB';
  return (n / 1024 / 1024).toFixed(2) + ' MB';
}

/// 列出 _share 下的 apk，按修改时间倒序（新的排前面）。
function listApks() {
  let entries;
  try {
    entries = fs.readdirSync(ROOT);
  } catch (error) {
    return [];
  }
  const out = [];
  for (const name of entries) {
    if (!isAllowed(name)) continue;
    const full = path.join(ROOT, name);
    let stat;
    try {
      stat = fs.statSync(full);
    } catch (error) {
      continue;
    }
    if (!stat.isFile()) continue;
    const note = NOTES[name] || { title: name, tag: '', lines: [] };
    out.push({
      name: name,
      title: note.title,
      tag: note.tag,
      lines: note.lines,
      bytes: stat.size,
      mtime: stat.mtime,
      full: full,
    });
  }
  out.sort((a, b) => b.mtime - a.mtime);
  return out;
}

/// sha256 按 mtime+size 缓存：每次请求重算 48 MB 太浪费。
const hashCache = new Map();
function sha256Of(file) {
  const stat = fs.statSync(file);
  const cached = hashCache.get(file);
  if (cached !== undefined && cached.mtime === stat.mtimeMs && cached.size === stat.size) {
    return cached.hash;
  }
  const hash = crypto.createHash('sha256').update(fs.readFileSync(file)).digest('hex');
  hashCache.set(file, { mtime: stat.mtimeMs, size: stat.size, hash: hash });
  return hash;
}

function esc(s) {
  return String(s).replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;')
    .replace(/\"/g, '&quot;');
}

function renderCard(a) {
  const sha = sha256Of(a.full);
  const when = new Date(a.mtime).toLocaleString('zh-CN', { hour12: false });
  const parts = [];
  parts.push('<article class=\"card\">');
  parts.push('  <div class=\"head\">');
  parts.push('    <h2>' + esc(a.title) + '</h2>');
  if (a.tag) parts.push('    <span class=\"tag\">' + esc(a.tag) + '</span>');
  parts.push('  </div>');
  parts.push('  <div class=\"meta\">' + esc(a.name) + '</div>');
  if (a.lines.length > 0) {
    parts.push('  <ul>' + a.lines.map(function (l) { return '<li>' + esc(l) + '</li>'; }).join('') + '</ul>');
  }
  parts.push('  <dl>');
  parts.push('    <dt>大小</dt><dd>' + humanBytes(a.bytes) + '（' + a.bytes.toLocaleString('en-US') + ' 字节）</dd>');
  parts.push('    <dt>构建时间</dt><dd>' + esc(when) + '</dd>');
  parts.push('    <dt>SHA-256</dt><dd class=\"mono\">' + esc(sha) + '</dd>');
  parts.push('  </dl>');
  parts.push('  <a class=\"dl\" href=\"/' + encodeURIComponent(a.name) + '\">下载 ' + humanBytes(a.bytes) + '</a>');
  parts.push('</article>');
  return parts.join('\n');
}

/// 页面骨架。HTML 里有大量花括号与反引号，所以不用模板字面量：
/// 一旦模板里出现反引号，整个文件就没法在 Node 里解析（已踩过）。
function renderPage(apks) {
  const cards = apks.map(renderCard).join('\n');
  const body = [
    '<!doctype html>',
    '<html lang=\"zh-CN\">',
    '<head>',
    '<meta charset=\"utf-8\">',
    '<meta name=\"viewport\" content=\"width=device-width, initial-scale=1\">',
    '<title>' + TITLE + '</title>',
    '<style>',
    '  :root { color-scheme: light dark; }',
    '  * { box-sizing: border-box; }',
    '  body { margin: 0; padding: 24px 16px 48px;',
    '    font: 15px/1.6 -apple-system, BlinkMacSystemFont, \"Segoe UI\", \"PingFang SC\", \"Microsoft YaHei\", sans-serif;',
    '    background: #f6f7f9; color: #1a1c20; }',
    '  @media (prefers-color-scheme: dark) {',
    '    body { background: #15171a; color: #e8eaed; }',
    '    .card { background: #1e2126; border-color: #2e3238; }',
    '    .meta, dd { color: #9aa0a6; }',
    '    dt { color: #80868b; }',
    '    .dl { background: #2a5fd6; }',
    '    .tag { background: #1b2b4d; color: #8ab0ff; }',
    '  }',
    '  .wrap { max-width: 720px; margin: 0 auto; }',
    '  header { margin-bottom: 20px; }',
    '  h1 { font-size: 22px; margin: 0 0 6px; }',
    '  .sub { color: #6b7280; font-size: 13px; margin: 0; }',
    '  .card { background: #fff; border: 1px solid #e3e6ea; border-radius: 14px;',
    '    padding: 16px 18px; margin: 0 0 14px; }',
    '  .head { display: flex; align-items: center; gap: 10px; flex-wrap: wrap; }',
    '  .head h2 { font-size: 17px; margin: 0; }',
    '  .tag { font-size: 11px; padding: 2px 8px; border-radius: 999px;',
    '    background: #e8f0fe; color: #1a56db; }',
    '  .meta { font-size: 12px; color: #6b7280; margin: 2px 0 8px;',
    '    font-family: ui-monospace, SFMono-Regular, Menlo, Consolas, monospace; }',
    '  ul { margin: 6px 0 10px; padding-left: 18px; font-size: 13px; color: #4b5563; }',
    '  dl { display: grid; grid-template-columns: max-content 1fr; gap: 4px 12px;',
    '    margin: 0 0 14px; font-size: 12px; }',
    '  dt { color: #6b7280; }',
    '  dd { margin: 0; color: #4b5563; }',
    '  .mono { font-family: ui-monospace, SFMono-Regular, Menlo, Consolas, monospace;',
    '    word-break: break-all; }',
    '  .dl { display: inline-block; padding: 9px 18px; border-radius: 10px;',
    '    background: #1a56db; color: #fff; text-decoration: none; font-size: 14px; }',
    '  footer { margin-top: 22px; font-size: 12px; color: #9aa0a6; line-height: 1.7; }',
    '</style>',
    '</head>',
    '<body>',
    '<div class=\"wrap\">',
    '  <header>',
    '    <h1>' + TITLE + '</h1>',
    '    <p class=\"sub\">共 ' + apks.length + ' 个文件，点下面的按钮直接下载。</p>',
    '  </header>',
    cards,
    '  <footer>',
    '    <p>安装前请在系统设置里允许「安装未知来源应用」。<br>',
    '    校验方法：下载后比对 SHA-256，与页面上的一致即为完整文件。</p>',
    '  </footer>',
    '</div>',
    '</body>',
    '</html>',
  ];
  return body.join('\n');
}

const server = http.createServer(function (req, res) {
  const url = new URL(req.url, 'http://localhost');
  if (req.method !== 'GET' && req.method !== 'HEAD') {
    res.writeHead(405, { 'content-type': 'text/plain; charset=utf-8' });
    res.end('method not allowed');
    return;
  }
  if (url.pathname === '/' || url.pathname === '/index.html') {
    const apks = listApks();
    const body = renderPage(apks);
    res.writeHead(200, {
      'content-type': 'text/html; charset=utf-8',
      'cache-control': 'no-store',
    });
    res.end(req.method === 'HEAD' ? undefined : body);
    return;
  }
  const name = decodeURIComponent(url.pathname.replace(/^\//, ''));
  // 只允许 _share 下真实存在的 apk：任何路径穿越都落到 404。
  const target = path.join(ROOT, name);
  if (path.dirname(target) !== ROOT || !isAllowed(name)) {
    res.writeHead(404, { 'content-type': 'text/plain; charset=utf-8' });
    res.end('not found');
    return;
  }
  let stat;
  try {
    stat = fs.statSync(target);
  } catch (error) {
    res.writeHead(404, { 'content-type': 'text/plain; charset=utf-8' });
    res.end('not found');
    return;
  }
  res.writeHead(200, {
    'content-type': name.toLowerCase().endsWith('.apk')
      ? 'application/vnd.android.package-archive'
      : 'text/yaml; charset=utf-8',
    'content-length': stat.size,
    'content-disposition': 'attachment; filename=\"' + name.replace(/\"/g, '') + '\"',
    'cache-control': 'no-store',
  });
  if (req.method === 'HEAD') {
    res.end();
    return;
  }
  fs.createReadStream(target).pipe(res);
});

function lanUrls() {
  const out = [];
  const nets = os.networkInterfaces();
  for (const name of Object.keys(nets)) {
    for (const net of nets[name] || []) {
      if (net.family !== 'IPv4' || net.internal) continue;
      // 跳过 Hyper-V 的 198.18.x 段（它不对外）。
      if (net.address.startsWith('198.18.')) continue;
      out.push('http://' + net.address + ':' + PORT + '/');
    }
  }
  return out;
}

server.listen(PORT, '0.0.0.0', function () {
  console.log('[share] 目录 ' + ROOT);
  const apks = listApks();
  console.log('[share] 可下载文件 ' + apks.length + ' 个:');
  for (const a of apks) console.log('  ' + a.name + '  ' + humanBytes(a.bytes));
  console.log('[share] 下载页地址:');
  for (const u of lanUrls()) console.log('  ' + u);
  console.log('[share] 仅本机: http://127.0.0.1:' + PORT + '/');
});
