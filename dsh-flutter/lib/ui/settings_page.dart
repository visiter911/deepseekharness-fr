import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../dsh/client.dart';
import '../dsh/icons.dart';
import '../dsh/theme.dart';
import 'motion.dart';
import 'trajectory_extra.dart';
import 'settings/account_section.dart';
import 'settings/account_widgets.dart';
import 'settings/bridge_section.dart';
import 'settings/plugin_inventory_section.dart';
import 'settings/shell_section.dart';
import 'settings/subagent_section.dart';
import 'settings/general_section.dart';
import 'settings/compaction_section.dart';
import 'settings/image_section.dart';
import 'settings/models_section.dart';
import 'settings/plugins_section.dart';
import 'settings/presets_section.dart';
import 'settings/web_search_section.dart';
import 'config_file_page.dart';
import 'plugins_page.dart';

/// 设置面板：**原版三层结构**。
///
/// 结构与数值全部取自 `ui-settings-general/src/client/SettingsRoot.tsx`
/// 与 `SettingsRoot.module.css`：
///
/// ```
/// grid-template-areas: 'title header' / 'nav options'   (宽屏)
///                      'title header' / 'nav nav' / 'options options'  (窄屏)
/// ```
///
/// 手机（<768px）走窄屏分支：面板占满、去圆角、导航折成横向可滚条。
/// 原版桌面是 800×800 居中模态；手机上按窄屏规则铺满视口，
/// 所以这里不画 mask 与圆角——铺满时它们没有意义。
///
/// 四个 section 的顺序与原版一致（order 0/10/15/20）：
/// 通用设置 → 模型 → 插件管理 → Agent 预设。
///
/// 手机端另加一项「电脑连接」（id `bridge`，排在插件管理之后）：
/// 它是原版桌面没有的局域网桥接参数，与上面四项一样走设置层 schema，
/// 顺序理由见 [_sections] 里的注释。
class SettingsPage extends StatefulWidget {
  const SettingsPage({super.key, required this.client});

  final DshClient client;

  @override
  State<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends State<SettingsPage> {
  /// 固定 section 表：id + 中文标签 + 图标（原版 navIcon 的 fallback 映射）。
  ///
  /// 为什么「固定项」与前缀的账号项分开：[account] 是**条件注册**的，
  /// 它能不能出现取决于账号状态（见 [_sections]），而这张表是常量。
  /// 固定项从「通用设置」开始。账号项不在表里：它按状态条件注册
  /// （见 [_sections]），位置在**最前**（原版 order -10）。
  ///
  /// 图标：原版 navIcon（ui-settings-general/src/client/SettingsRoot.tsx:35-42）对 account 用
  /// IconUserOutlineMedium size 16，其余项各有自己的图标；这里的值
  /// 与那张表逐条对应。
  static const _staticSections = <(String, String, IconData)>[
    ('general', '通用设置', Icons.settings_outlined),
    ('models', '模型', Icons.storage_outlined),
    // 图像生成是「模型能力的延伸」：generate_image 的端点与落盘参数，
    // 配的是内核原生工具怎么跑，不属于插件管理这类管理项，所以紧跟模型之后。
    ('image', '图像生成', Icons.image_outlined),
    // 上下文压缩：内核设置层 compaction namespace（原版 dsh-compaction-basic 0.4）。
    // 与「图像生成」同属内核运行时策略，紧跟其后；页面读写 settings/describe + update。
    ('compaction', '上下文压缩', Icons.compress_outlined),
    ('plugins', '插件管理', Icons.tune_outlined),
    // 原版 dsh-client-ui-settings-plugin-inventory 是 plugins 分区的第一个 tab
    // （PluginsSettingsSection.tsx:53-57 的「内置插件」标题与 order 10），紧跟「插件管理」。
    ('plugin-inventory', '内置插件', Icons.inventory_2_outlined),
    // 「网页搜索与获取」在原版属于**插件设置页**：它挂到 plugins.item slot，
    // id 'web-search'、order 20（dsh-client-ui-settings-web-search/src/client/
    // index.ts:72-74），同 slot 还有 subagent(order 10)、agent-loop(30)、
    // shell(40)（见各自 client/index.ts）。本仓的扁平导航里没有这些 slot 页，
    // 所以把它紧跟在「插件管理」之后：同属「插件设置」这一组，位置关系与原版
    // 一致（都是插件设置项，且排在 Agent 预设这类会话内容项之前）。
    // 标签用原版页面标题原文（该包 locale/zh.json 的 meta.title、
    // 以及 locales.ts:70 的 title 均为「网页搜索与获取」）。
    ('web-search', '网页搜索与获取', Icons.travel_explore_outlined),
    // 原版 plugins.item slot 的 order：subagent 10 → agent-loop 30 → shell 40
    // （settings-subagent/src/client/index.ts:88、settings-shell/src/client/index.ts:50-52）。
    ('subagent', '子智能体', Icons.account_tree_outlined),
    ('shell', '终端', Icons.terminal_outlined),
    // 桥接是「把手机连回电脑」的运行参数，排在插件管理之后、Agent 预设之前：
    // 前两项配的是本机内核自己怎么跑，这一项配的是它与外部的关系，
    // 而 Agent 预设属于会话内容，放最后更自然。
    ('bridge', '电脑连接', Icons.lan_outlined),
    ('agent-presets', 'Agent 预设', Icons.smart_toy_outlined),
  ];

  /// 当前选中的 section **id**（不是下标）。
  ///
  /// 为什么存 id 不存下标：[_sections] 是动态的——账号项会随登录状态
  /// 在最前面出现/消失（原版的 section 注册/反注册，
  /// index.ts:318-334）。若存下标，账号项一插到前面，所有固定项的下标
  /// 都 +1，选中的页面就会整体错位一位（点「模型」画「图像生成」）。
  /// 原版存的是 activeId（ui-settings-general/src/client/SettingsRoot.tsx:127 的 useStore），
  /// 且 :60 在目标 id 消失时回退到第一行——这里照同一语义。
  String? _activeId;

  /// 当前导航表：固定项 + （条件成立的）账号项。
  ///
  /// 原版 settings.section 是**按状态条件注册**的
  /// （dsh-client-ui-settings-account/src/client/index.ts:318-334）：
  /// 只有 `snapshot.view?.status === 'credential-stored'` 时才注册
  /// id 'account' 的 section，未登录时**根本不挂这一项**（不是灰掉、不是
  /// 显示空页）。所以这里同样按账号状态动态生成，而不是表里写死一条。
  ///
  /// 位置：原版 order 是 -10，比所有固定项都小，所以排在最前。
  /// 标签：原版 label: () => t('nav')，即 locales.ts:53 的「账号与余额」
  /// （逐字，不是「账号」）。
  /// 图标：原版 navIcon（ui-settings-general/src/client/SettingsRoot.tsx:35-42）给 account 的是
  /// IconUserOutlineMedium size 16；本仓库由 [AccountUserIcon] 提供
  /// （account_widgets.dart:546，同一份 artwork 几何），所以这张表里
  /// 账号项的 IconData 位是 null，绘制时特判走 [AccountUserIcon]。
  List<(String, String, IconData?)> get _sections => <(String, String, IconData?)>[
        if (_accountSignedIn) ('account', AccountStrings.nav, null),
        for (final (String, String, IconData) row in _staticSections)
          (row.$1, row.$2, row.$3),
      ];

  /// 账号区数据入口：接内核 `account/*` 端点（见 account_widgets.dart
  /// 的 [DshAccountPort]）。只建一次，设置页重建不重发 RPC。
  late final DshAccountPort _accountPort = DshAccountPort(widget.client);

  /// 账号状态是否已到 `credential-stored`（原版 index.ts:321 的注册判据）。
  ///
  /// 初值 false：原版在账号流首帧到达前 snapshot.view 是 undefined，
  /// 同样不注册（`undefined?.status === 'credential-stored'` 为假）。
  /// 账号面就绪后由 [_syncAccountSection] 把它与真实状态对齐。
  bool _accountSignedIn = false;

  /// 显示「账号与余额」那一页时用这个 state（与导航表同一判据），
  /// 避免「导航里有这一项、点进去却画别的页」的错位。
  DshAccountPort get accountPort => _accountPort;

  /// 横条滚动控制器：切换 section 时把选中的 cell 滚进视野。
  final _strip = ScrollController();

  /// 把「导航里要不要挂账号项」对齐到当前账号快照。
  ///
  /// 对应原版注册块里的 `update()`（index.ts:320-332）：
  /// 状态为 credential-stored 就注册、否则反注册。本仓库的等价物是
  /// [_accountSignedIn] 这个布尔量——它决定 [_sections] 里出不出现该项。
  ///
  /// 原版是把 update 挂进 listeners 集合（`:331 listeners.add(update)`）、
  /// 每次账号快照 publish 都重跑（`:60 publish = value => { snapshot = value;
  /// for (const listener of listeners) listener() }`）。这里同样由
  /// [_onAccountPortChange] 在端口每次发布后调用，而不是只读一次——
  /// 否则登录/退出的状态变化永远反映不到导航表上。
  void _syncAccountSection() {
    if (!mounted) return;
    final bool signedIn = _accountPort.snapshot.view?.isSignedIn ?? false;
    if (signedIn == _accountSignedIn) return;
    setState(() => _accountSignedIn = signedIn);
  }

  /// 账号端口发布后的回调（原版 `hooks.account` 是 HostObservable，
  /// ui-settings-account/src/client/AccountSection.tsx:56；`hooks.theme` 在同文件 :58）。
  void _onAccountPortChange() => _syncAccountSection();

  // ------------------------------------------------ 连接指示
  // （原版 ui-settings-general/src/client/SettingsRoot.tsx:29-32、:132-142、:170-205、:215-221）

  /// 原版 RECOVERY_CONFIRMATION_MS = 2_000：recovered 只显示 2 秒
  /// （ui-settings-general/src/client/SettingsRoot.tsx:29，用于同文件 :185）。
  static const int _recoveryConfirmationMs = 2000;

  /// 原版 CONNECTING_MIN_VISIBLE_MS = 800：connecting 最短驻留 800ms，
  /// 否则一次很快的重试会闪一下（"shorter attempts read as flicker"），
  /// 定义在 ui-settings-general/src/client/SettingsRoot.tsx:32，用于同文件 :197。
  static const int _connectingMinVisibleMs = 800;

  /// 原版 showRecovery（ui-settings-general/src/client/SettingsRoot.tsx:132）：
  /// 刚恢复成功，显示「连接成功」那一支。
  bool _showRecovery = false;

  /// 原版 holdConnecting（ui-settings-general/src/client/SettingsRoot.tsx:133）：
  /// connecting 还没到最短驻留时间，继续显示它。
  bool _holdConnecting = false;

  /// 原版 connectingShownAt（ui-settings-general/src/client/SettingsRoot.tsx:134）：
  /// connecting 开始显示的时刻。
  DateTime? _connectingShownAt;

  /// 原版 previousConnectionState（ui-settings-general/src/client/SettingsRoot.tsx:142）
  /// 的当前值（上一次已处理的三态）。
  DshConnectionState? _previousConnectionState;

  Timer? _recoveryTimer;
  Timer? _connectingHoldTimer;

  /// 原版 ui-settings-general/src/client/SettingsRoot.tsx:170-205 三段
  /// useLayoutEffect 的 Dart 版（该符号在本包只出现在 SettingsRoot.tsx，
  /// AccountSection.tsx 里没有）。
  ///
  /// 原版用 useLayoutEffect 是为了在**同一个提交**里先读完
  /// previousConnectionState.current 再写它
  /// （ui-settings-general/src/client/SettingsRoot.tsx:171-172），避免重复进入
  /// recovered。这里是显式的命令式更新，语义一一对应：
  ///
  /// 1. `ui-settings-general/src/client/SettingsRoot.tsx:170-179`：三态只要不是 connected 就清 showRecovery；从
  ///    disconnected/connecting 转进 connected 时置 showRecovery
  ///    （「刚恢复」）。
  /// 2. `ui-settings-general/src/client/SettingsRoot.tsx:183-187`：showRecovery 可见且不在 holdConnecting 时，2 秒后清掉。
  ///    原版注释说明这个窗口从「恢复成功那颗药丸真正可见」起算，因为
  ///    connecting 的最短驻留可能把转场推后。
  /// 3. `ui-settings-general/src/client/SettingsRoot.tsx:189-205`：进入 connecting 记时刻；离开 connecting 时按已显示
  ///    多久算剩余驻留，不够就 holdConnecting 等满 800ms。
  void _onConnectionStateChanged() {
    final DshConnectionState? next = widget.client.connectionState;
    final DshConnectionState? previous = _previousConnectionState;
    _previousConnectionState = next;

    // ---- 原版 ui-settings-general/src/client/SettingsRoot.tsx:170-179 ----
    if (next != DshConnectionState.connected) {
      _recoveryTimer?.cancel();
      _recoveryTimer = null;
      if (!mounted) return;
      if (_showRecovery) setState(() => _showRecovery = false);
    } else if (previous != null && previous != DshConnectionState.connected) {
      // 原版 ui-settings-general/src/client/SettingsRoot.tsx:177：从 disconnected 或 connecting 转来才算「恢复」。
      if (mounted) setState(() => _showRecovery = true);
    }

    // ---- 原版 ui-settings-general/src/client/SettingsRoot.tsx:189-205 ----
    if (next == DshConnectionState.connecting) {
      _connectingShownAt = DateTime.now();
    } else if (_connectingShownAt != null) {
      final DateTime shownAt = _connectingShownAt!;
      _connectingShownAt = null;
      final int elapsed =
          DateTime.now().difference(shownAt).inMilliseconds;
      final int remaining = _connectingMinVisibleMs - elapsed;
      if (remaining > 0) {
        _connectingHoldTimer?.cancel();
        if (mounted) {
          setState(() => _holdConnecting = true);
        }
        _connectingHoldTimer = Timer(
          Duration(milliseconds: remaining),
          () {
            if (!mounted) return;
            setState(() => _holdConnecting = false);
            // 原版 ui-settings-general/src/client/SettingsRoot.tsx:183-187 的第二个 effect 依赖 holdConnecting 变化后重跑，
            // 这里显式补一次同样的判定：驻留结束后才开始算 restored 的 2 秒。
            _armRecoveryTimer();
          },
        );
        // 驻留期间由上面那次回调负责起算 2 秒窗口，这里别重复起算。
        return;
      }
    }
    // 没有 connecting 驻留（或本来就没有 connecting 记录）时，照样要让
    // recovered 的 2 秒窗口照常起算：原版 ui-settings-general/src/client/SettingsRoot.tsx:183-187 那个 effect 与驻留 effect
    // 相互独立，只要 showRecovery && !holdConnecting 就挂定时器。
    _armRecoveryTimer();
  }

  /// 原版 `:182-186`：showRecovery 可见且不在 holdConnecting 时，
  /// 2 秒后自动清掉。
  void _armRecoveryTimer() {
    if (!_showRecovery || _holdConnecting) return;
    _recoveryTimer?.cancel();
    _recoveryTimer = Timer(
      const Duration(milliseconds: _recoveryConfirmationMs),
      () {
        if (!mounted) return;
        setState(() => _showRecovery = false);
      },
    );
  }

  /// 原版 `:214-221` 的三态推导，顺序照抄：
  ///
  /// 1. connecting 或仍在最短驻留 -> 'connecting'；
  /// 2. disconnected -> 'disconnected'；
  /// 3. showRecovery -> 'recovered'；
  /// 4. 其余（含首次连接前 state 为 undefined）-> 不画。
  ///
  /// 原版 `:246-254` 的可见条件是
  /// `wide && desktopUpdate.presentation?.phase !== 'installing'`：
  /// 手机上 wide 恒真（SidebarRoot.tsx:189 的 `wide = drawer || ...`，
  /// AppFrame.tsx:172 的 `drawer = viewport < 768`），desktopUpdate 在手机上
  /// 恒 undefined（桌面更新是桌面专有），所以 `undefined?.phase !== 'installing'`
  /// 为真 —— **手机上原版会显示这个指示**。因此这里无条件显示（本客户端
  /// 没有桌面更新器，那条第二条件恒成立）。
  _ConnectionIndicatorState? get _indicatorState {
    final DshConnectionState? state = widget.client.connectionState;
    if (state == DshConnectionState.connecting || _holdConnecting) {
      return _ConnectionIndicatorState.connecting;
    }
    if (state == DshConnectionState.disconnected) {
      return _ConnectionIndicatorState.disconnected;
    }
    if (_showRecovery) return _ConnectionIndicatorState.recovered;
    return null;
  }

  @override
  void initState() {
    super.initState();
    // 原版进入设置面板时 refreshAccount() 一次：
    // ui-settings-account/src/client/AccountMenu.tsx:30-33 的 effect ——
    // `if (settingsOpen && !settingsWasOpen.current) void refreshAccount()`，
    // 只认「未打开 -> 打开」的那一次（原版 :27-28 的注释）。
    // 账号流订阅的接线在 ui-settings-account/src/client/index.ts：
    // :335 的 listeners.add(update)（account/watch 块内），
    // :221 的 { subscribe: listener => listeners.add(listener) }。
    // × 此前这里写的「AccountMenu.tsx:331 的 listeners.add(update)」是错的：
    //   AccountMenu.tsx 全文件仅 89 行，且没有任何 listeners 集合。
    // 本仓库打开设置页时先订阅账号端口的变化，再读一次账号面（原版 refreshAccount）。
    _accountPort.addListener(_onAccountPortChange);
    unawaited(_accountPort.refresh());
    // 连接指示订阅（原版由 useConnectionState 的 store 订阅驱动）。
    widget.client.addListener(_onClientChanged);
    _previousConnectionState = widget.client.connectionState;
    _onConnectionStateChanged();
  }

  /// 客户端状态变化：只在三态真的变了时才重算指示条，
  /// 否则每次流式增量都会白跑一遍定时器逻辑。
  void _onClientChanged() {
    if (!mounted) return;
    if (widget.client.connectionState == _previousConnectionState) return;
    setState(_onConnectionStateChanged);
  }

  @override
  void dispose() {
    _accountPort.removeListener(_onAccountPortChange);
    widget.client.removeListener(_onClientChanged);
    _recoveryTimer?.cancel();
    _connectingHoldTimer?.cancel();
    _strip.dispose();
    super.dispose();
  }

  /// 原版 `ui-settings-general/src/client/SettingsRoot.tsx:60` 的渲染期投影：
  /// `rows.find(r => r.id === activeId)?.id ?? rows[0]?.id`。
  ///
  /// 也就是说：选中 id 还在这张表里就用它，否则（刚被反注册掉了、
  /// 或从未选过）回退到**第一行**——不会出现「选中项消失后画空页」。
  String? get _activeSectionId {
    final List<(String, String, IconData?)> rows = _sections;
    for (final (String, String, IconData?) row in rows) {
      if (row.$1 == _activeId) return row.$1;
    }
    return rows.isEmpty ? null : rows.first.$1;
  }

  void _select(String id) {
    if (id == _activeId) return;
    setState(() => _activeId = id);
  }

  @override
  Widget build(BuildContext context) {
    final pal = DshPalette.of(context);
    final size = MediaQuery.sizeOf(context);
    // 原版：`width: 800px; height: min(800px, 100vh - 48px);`
    // `max-width: calc(100vw - 48px); border-radius: 28px;`，居中 + 遮罩。
    // 屏宽不足 760 时原版 CSS 会把面板铺满（`<768px` 分支）；
    // 这里同样：够宽就画模态，不够宽就铺满，不再自己发明折中。
    final modal = size.width >= 760;
    // 竖栏 188 是原版值；窄屏（铺满分支）收成图标栏，否则内容区只剩 132。
    final compact = !modal;
    final railWidth = compact ? 48.0 : 188.0;
    final content = Row(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SizedBox(width: railWidth, child: _rail(pal, compact: compact)),
        Expanded(child: _right(pal, compact: compact)),
      ],
    );
    if (!modal) {
      return Scaffold(
        backgroundColor: pal.bgBase,
        body: SafeArea(bottom: false, child: content),
      );
    }
    final panelWidth = size.width < 848 ? size.width - 48 : 800.0;
    final panelHeight = size.height < 848 ? size.height - 48 : 800.0;
    return Scaffold(
      backgroundColor: Colors.transparent,
      body: Stack(
        children: [
          // 遮罩：`background: rgba(0,0,0,0.24)`，点它关闭。
          Positioned.fill(
            child: GestureDetector(
              onTap: () => Navigator.of(context).maybePop(),
              child: Container(
                color: pal.dark
                    ? const Color(0x80000000)
                    : const Color(0x3D000000),
              ),
            ),
          ),
          Center(
            child: Container(
              width: panelWidth,
              height: panelHeight,
              decoration: BoxDecoration(
                color: pal.bgLayer2,
                borderRadius: BorderRadius.circular(DshRadius.panel),
                boxShadow: const [
                  BoxShadow(
                    color: Color(0x0F000000),
                    blurRadius: 20,
                    offset: Offset(0, 3),
                  ),
                ],
                border: Border.all(
                  color: pal.dark ? pal.borderL4 : const Color(0x0F000000),
                  width: 0.5,
                ),
              ),
              clipBehavior: Clip.antiAlias,
              child: content,
            ),
          ),
        ],
      ),
    );
  }

  /// 左栏：标题 + 竖排导航。
  ///
  /// compact 时只画图标（原版窄屏把导航折成横条，但那会让「层级」变形；
  /// 这里保持竖栏，只把文字藏起来，图标 + tooltip 仍可辨识）。
  Widget _rail(DshPalette pal, {required bool compact}) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (!compact)
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 22, 8, 8),
            child: Text(
              '设置',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 16,
                height: 24 / 16,
                fontWeight: FontWeight.w500,
                color: pal.labelPrimary,
              ),
            ),
          )
        else
          const SizedBox(height: 22),
        Expanded(
          child: ListView.separated(
            padding: EdgeInsets.fromLTRB(compact ? 6 : 8, 10, compact ? 6 : 8, 0),
            itemCount: _sections.length,
            separatorBuilder: (_, _) => const SizedBox(height: 4),
            itemBuilder: (context, i) => _navCell(pal, i, compact: compact),
          ),
        ),
      ],
    );
  }

  /// 导航格：height 40 / padding 10 9 / r12 / gap 8。
  Widget _navCell(DshPalette pal, int i, {required bool compact}) {
    final (String, String, IconData?) row = _sections[i];
    final bool active = row.$1 == _activeSectionId;
    return Tooltip(
      message: row.$2,
      child: GestureDetector(
        onTap: () => _select(row.$1),
        behavior: HitTestBehavior.opaque,
        child: Container(
          height: 40,
          padding: EdgeInsets.fromLTRB(compact ? 0 : 10, 9, compact ? 0 : 10, 9),
          decoration: BoxDecoration(
            color: active ? pal.navItemActive : Colors.transparent,
            borderRadius: BorderRadius.circular(DshRadius.md),
          ),
          child: Row(
            mainAxisAlignment:
                compact ? MainAxisAlignment.center : MainAxisAlignment.start,
            children: [
              // 图标：原版 navIcon（ui-settings-general/src/client/SettingsRoot.tsx:36）
              // account -> IconUserOutlineMedium size 16，其余走各自图标
              // （:37-41），未知 id fallback 到齿轮（:41）。
              row.$3 == null
                  ? AccountUserIcon(size: 16, color: pal.labelPrimary)
                  : Icon(row.$3, size: 16, color: pal.labelPrimary),
              if (!compact) ...[
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    row.$2,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 14,
                      height: 22 / 14,
                      color: pal.labelPrimary,
                    ),
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  /// 右侧：header（连接指示 + 打开配置文件 + 关闭）+ 内容区。
  ///
  /// 连接指示放在 header 行**最左**：原版它在 `triggerRow` 里紧挨设置扳机
  /// （`ui-settings-general/src/client/SettingsRoot.tsx:225-257` 的 triggerRow = 扳机 + ConnectionIndicator），
  /// 本仓库没有侧栏扳机行，等价物就是设置面板自己的标题行。
  Widget _right(DshPalette pal, {required bool compact}) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _headerRow(pal, compact: compact),
        Expanded(child: _body(pal)),
      ],
    );
  }

  /// 内容列 header：height 54 / padding 20 8 8 10，右对齐动作 + 关闭。
  ///
  /// compact 时左栏只放图标，标题挪到这一行左侧（原版窄屏也是
  /// 标题与动作同一行，grid 的 'title header' 合并成一行）。
  Widget _headerRow(DshPalette pal, {required bool compact}) {
    return SizedBox(
      height: 54,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(8, 20, 10, 8),
        child: Row(
          children: [
            if (compact)
              Expanded(
                child: Text(
                  '设置',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 16,
                    height: 24 / 16,
                    fontWeight: FontWeight.w500,
                    color: pal.labelPrimary,
                  ),
                ),
              )
            else
              const Spacer(),
            // 连接指示（原版 ConnectionIndicator，ui-settings-general/src/client/SettingsRoot.tsx:250-258）。
            // 原版紧挨设置扳机；这里放在标题行左端、动作按钮之前（gap 8）。
            //
            // 三种屏宽都画：原版可见条件是
            // `wide && desktopUpdate.presentation?.phase !== 'installing'`
            // （:247），而手机上 wide 恒真（SidebarRoot.tsx:189 的
            // `wide = drawer || ...`、AppFrame.tsx:172 的
            // `drawer = viewport < 768`），desktopUpdate 在手机上恒 undefined
            // —— `undefined?.phase !== 'installing'` 为真。所以窄屏（本仓库的
            // compact 分支 = 手机）**同样要显示**，不能只在宽屏画。
            _connectionIndicator(pal),
            if (_indicatorState != null) const SizedBox(width: 8),
            _openConfigButton(pal),
            const SizedBox(width: 6),
            GestureDetector(
              onTap: () => Navigator.of(context).maybePop(),
              behavior: HitTestBehavior.opaque,
              child: SizedBox(
                width: 28,
                height: 28,
                child: Icon(Icons.close, size: 14, color: pal.labelPrimary),
              ),
            ),
          ],
        ),
      ),
    );
  }
  /// 「打开配置文件」：原版 `SettingsDocumentAction`，outline 28 高小按钮。
  ///
  /// 原版只在 loopback 宿主上注册；这里同样只在本地内核模式下显示。
  Widget _openConfigButton(DshPalette pal) {
    return Pressable(
      scale: 0.96,
      child: GestureDetector(
        onTap: _showConfigPath,
        behavior: HitTestBehavior.opaque,
        child: Container(
          height: 28,
          padding: const EdgeInsets.symmetric(horizontal: 10),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(DshRadius.sm),
            border: Border.all(color: pal.borderL3, width: 0.5),
          ),
          alignment: Alignment.center,
          child: Text(
            '打开配置文件',
            style: TextStyle(
              fontSize: 12,
              height: 18 / 12,
              color: pal.labelPrimary,
            ),
          ),
        ),
      ),
    );
  }

  /// 打开配置文件编辑器。
  ///
  /// 原版用宿主 API 唤起系统编辑器；手机没有等价 API，所以自己给一个
  /// 内嵌编辑器（读、改、校验、写回）。这比「只显示路径」有用得多。
  void _showConfigPath() {
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => ConfigFilePage(
          pal: DshPalette.of(context),
          client: widget.client,
        ),
      ),
    );
  }

  /// 内容区：`padding: 0 16px 24px`（窄屏），纵向滚动。
  Widget _body(DshPalette pal) {
    // 原版 :109 `renderSlot('settings.section', {close}, {only: active})`：
    // 只渲染**当前选中**那一个 section（active 已按 [_activeSectionId]
    // 做了「目标消失回退第一行」的投影）。
    final child = switch (_activeSectionId) {
      // 账号与余额：原版 settings.section 的 AccountSection
      // （AccountSection.tsx:85-218）。数据入口是本页持有的 [_accountPort]，
      // 它接内核 `account/*` 端点（未登录时画原版 :141-154 那一支）。
      'account' => AccountSection(pal: pal, port: _accountPort),
      'general' => GeneralSection(pal: pal, client: widget.client),
      'models' => ModelsSection(pal: pal, client: widget.client),
      'image' => ImageSection(pal: pal, client: widget.client),
      'compaction' => CompactionSection(pal: pal, client: widget.client),
      // 「打开插件页」：原版 `PluginsSettingsLink.tsx` 是 `close() + openPlugins()`，
      // 即关掉设置再打开插件页。这里两层都要做 —— 只 pop 不再 push 会回到
      // 聊天页（用户看到的是「点了没反应」），只 push 不 pop 则设置页留在下面。
      'plugins' => PluginsSection(
        pal: pal,
        client: widget.client,
        onOpenPlugins: () {
          final NavigatorState nav = Navigator.of(context);
          nav.pop();
          nav.push(
            MaterialPageRoute<void>(
              builder: (_) => PluginsPage(client: widget.client),
            ),
          );
        },
      ),
      'web-search' => WebSearchSection(pal: pal, client: widget.client),
      'plugin-inventory' =>
          PluginInventorySection(pal: pal, client: widget.client),
      // 子智能体：内核无 subagent namespace，本页如实呈现原版设置项形状并全部只读。
      'subagent' => SubagentSection(pal: pal),
      'shell' => ShellSection(pal: pal, client: widget.client),
      'bridge' => BridgeSection(pal: pal, client: widget.client),
      _ => PresetsSection(pal: pal, client: widget.client),
    };
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 24),
      child: child,
    );
  }

  // ------------------------------------------------------- 连接指示控件

  /// 原版 `ConnectionIndicator`（`ui-primitives`，调用点
  /// `ui-settings-general/src/client/SettingsRoot.tsx:250-258`；样式
  /// `index-CSAdOBx6.css` 的 `._indicator_16cyo_1` 一族）。
  ///
  /// 样式逐条照抄（CSS 原文见上引）：
  ///   grid-template-columns 14px max-content / column-gap 4px；
  ///   height 28 / padding 0 8px / border 1px；
  ///   border-radius radius-sm (=8)；font-size 12 / font-weight 500 /
  ///   line-height 18 / white-space nowrap。
  /// 配色：warn 用 `state-warn-tertiary` 底 + `state-warn-label` 字 +
  /// 20% warn-label 描边；success 用 `state-success-tertiary` 底 +
  /// `state-success-primary` 字 + 20% success-primary 描边。
  ///
  /// 三个分支的文案与图标（原版 `:246-254` 的 label 传参 +
  /// 组件内的 c === 'recovered' / 'connecting' 判断）：
  ///   connecting   -> t('connection.connecting') =「重新连接中」+ 转圈
  ///                   （原版 `StateDot state="ongoing"` size 14）；可点重连，
  ///                   键盘/读屏标签是 t('connection.restart')
  ///                   =「连接中断，正在重试，点击立即重连」；
  ///   disconnected -> t('connection.error') =「连接异常，刷新重试」+ 刷新图标
  ///                   size 14；可点重连，标签 t('connection.reconnect')
  ///                   =「连接异常，点击立即重连」；
  ///   recovered    -> t('connection.connected') =「连接成功」+ 勾图标
  ///                   size 14；不可点，只显示 2 秒（见 [_armRecoveryTimer]）。
  ///
  /// 状态为 null 时不画（原版传 state={undefined}，组件返回 null）。
  Widget _connectionIndicator(DshPalette pal) {
    final _ConnectionIndicatorState? state = _indicatorState;
    if (state == null) return const SizedBox.shrink();
    final bool warn = state != _ConnectionIndicatorState.recovered;
    final Color bg = warn
        ? TrajColors.warnTertiary(pal)
        : TrajColors.successTertiary(pal);
    final Color fg =
        warn ? TrajColors.warnLabel : TrajColors.successPrimary;
    // border-color: color-mix(in srgb, <state color> 20%, transparent)。
    final Color stroke = fg.withValues(alpha: 0.2);

    final String label = switch (state) {
      _ConnectionIndicatorState.connecting => _ConnectionStrings.connecting,
      _ConnectionIndicatorState.disconnected => _ConnectionStrings.error,
      _ConnectionIndicatorState.recovered => _ConnectionStrings.connected,
    };
    // aria-label：connecting 用 restart，disconnected 用 reconnect
    // （原版 :250 的 `aria-label={v ? o : n}`，v = 是 connecting）。
    final String semanticLabel =
        state == _ConnectionIndicatorState.connecting
            ? _ConnectionStrings.restart
            : _ConnectionStrings.reconnect;

    final Widget icon = switch (state) {
      // 原版 `<StateDot state="ongoing" size 14>`：1.5s 线性旋转的
      // 双圆环（track 不透明度 .25，arc dasharray 12 150 的呼吸）。
      _ConnectionIndicatorState.connecting => const _ConnectingSpinner(),
      // 原版 `:252` 的 disconnected 分支是 `<IconRefreshOutlineRegular size 14>`
      // （artwork 的 refresh-outline，见下方 _RefreshIcon）。
      _ConnectionIndicatorState.disconnected =>
        _RefreshIcon(size: 14, color: fg),
      // 原版 recovered 分支是 `<IconCheckOutlineRegular size 14>`
      // （bundle 里 Cs = M('check-outline','regular')），几何即 DshIcons.check。
      _ConnectionIndicatorState.recovered =>
        DshIcon(path: DshIcons.check, viewBox: DshIcons.checkVb, size: 14, color: fg),
    };

    final Widget body = Container(
      height: 28,
      padding: const EdgeInsets.symmetric(horizontal: 8),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(DshRadius.sm),
        border: Border.all(color: stroke, width: 1),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          // grid-template-columns 的第一列固定 14px。
          SizedBox(width: 14, height: 14, child: Center(child: icon)),
          const SizedBox(width: 4),
          Text(
            label,
            maxLines: 1,
            softWrap: false,
            style: TextStyle(
              fontSize: 12,
              height: 18 / 12,
              fontWeight: FontWeight.w500,
              color: fg,
            ),
          ),
        ],
      ),
    );

    // recovered 不可点（原版那一支渲染的是 div 而不是 button）。
    if (!warn) {
      return Semantics(
        liveRegion: true,
        label: _ConnectionStrings.connected,
        child: body,
      );
    }
    return Pressable(
      scale: 0.97,
      child: Semantics(
        button: true,
        label: semanticLabel,
        child: GestureDetector(
          onTap: () => unawaited(widget.client.reconnect()),
          behavior: HitTestBehavior.opaque,
          child: body,
        ),
      ),
    );
  }
}

/// [SettingsPage._connectionIndicator] 的三种可见形态。
///
/// 原版是 `ConnectionIndicatorState = 'connecting' | 'disconnected' | 'recovered'`
/// （`dsh-client-ui-primitives` 的导出类型，调用点 `ui-settings-general/src/client/SettingsRoot.tsx:214-221`）。
/// 注意它与三态 [DshConnectionState] **不是同一个枚举**：'recovered' 是
/// 界面层的「刚恢复成功」，由 showRecovery 推导，不是连接器状态。
enum _ConnectionIndicatorState {
  /// 原版 'connecting'。
  connecting,

  /// 原版 'disconnected'。
  disconnected,

  /// 原版 'recovered'。
  recovered,
}

/// 连接指示的三条状态文案，逐字照抄原版
/// `dsh-client-ui-settings-general/src/client/locales.ts:58-62` 的 zh 字典。
///
/// 本仓库设置区没有多语言字典层，沿用 account_widgets.dart 的
/// AccountStrings 同一做法：把中文原文固化成常量，键名保持原版 key。
class _ConnectionStrings {
  _ConnectionStrings._();

  /// `connection.error`（locales.ts:58）。
  static const error = '连接异常，刷新重试';

  /// `connection.connecting`（locales.ts:59）。
  static const connecting = '重新连接中';

  /// `connection.connected`（locales.ts:60）。
  static const connected = '连接成功';

  /// `connection.reconnect`（locales.ts:61）。
  static const reconnect = '连接异常，点击立即重连';

  /// `connection.restart`（locales.ts:62）。
  static const restart = '连接中断，正在重试，点击立即重连';
}

/// 原版 `StateDot state="ongoing"` size 14（连接指示 connecting 分支用的转圈）。
///
/// 几何照抄 artwort 的 `data-state="ongoing"` 分支
/// （见 `index-CSAdOBx6.css` 的 `._spinner_1i3xo_37` 一族）：
/// viewBox 0 0 24 24，两个 r=9.5 的圆，
/// track 不透明度 .25 / arc 描边 dasharray 12 150 呼吸，
/// 整组 1.5s 线性旋转。
class _ConnectingSpinner extends StatefulWidget {
  const _ConnectingSpinner();

  @override
  State<_ConnectingSpinner> createState() => _ConnectingSpinnerState();
}

class _ConnectingSpinnerState extends State<_ConnectingSpinner>
    with SingleTickerProviderStateMixin {
  late final AnimationController _c = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1500),
  )..repeat();

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final bool reduce = reduceMotionOf(context);
    if (reduce) {
      // 原版 @media (prefers-reduced-motion: reduce) 关掉旋转与呼吸，
      // 静止成 dasharray 18 150 / offset -3 的一圈弧。
      return _spinnerShape(rotation: 0, dash: const [18, 150], offset: -3);
    }
    return AnimatedBuilder(
      animation: _c,
      builder: (BuildContext _, Widget? _) => _spinnerShape(rotation: _c.value * 6.2831853),
    );
  }

  Widget _spinnerShape({
    required double rotation,
    List<double> dash = const [12, 150],
    double offset = 0,
  }) {
    return Transform.rotate(
      angle: rotation,
      child: CustomPaint(
        size: const Size(14, 14),
        painter: _SpinnerPainter(
          color: TrajColors.warnLabel,
          dash: dash,
          dashOffset: offset,
        ),
      ),
    );
  }
}

class _SpinnerPainter extends CustomPainter {
  const _SpinnerPainter({
    required this.color,
    required this.dash,
    required this.dashOffset,
  });

  final Color color;
  final List<double> dash;
  final double dashOffset;

  @override
  void paint(Canvas canvas, Size size) {
    final double scale = size.width / 24.0;
    canvas.save();
    canvas.scale(scale);
    final Paint track = Paint()
      ..color = color.withValues(alpha: 0.25)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2
      ..strokeCap = StrokeCap.round;
    final Paint arc = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2
      ..strokeCap = StrokeCap.round;
    final Rect rect = Rect.fromCircle(center: const Offset(12, 12), radius: 9.5);
    canvas.drawArc(rect, 0, 6.2831853, false, track);
    // 原版 stroke-dasharray: 12 150，路径周长 2π*9.5 ≈ 59.69 单位。
    // 虚线模式按「实 12 / 虚 150」重复，因此整圈只落下一段 12 单位的实弧
    // （约圆周的 20%，即经典的单段圆弧转圈），不是多条短划。
    // Flutter 没有 dash 路径 API，所以直接把这段实弧按角度画出来：
    //   sweep = 12 / 59.69  圈 = 12 / 9.5 弧度；
    //   stroke-dashoffset 是沿路径左移的距离，换算成起始角 -offset / r。
    final double circumference = 6.2831853 * 9.5;
    final double solidUnits = dash.isNotEmpty ? dash[0] : 12.0;
    final double sweep = (solidUnits / circumference) * 6.2831853;
    // dashoffset 为负时实弧向后延，正时向前缩（CSS 的同一语义）。
    final double start = -(dashOffset / 9.5);
    canvas.drawArc(rect, start, sweep, false, arc);
    canvas.restore();
  }

  @override
  bool shouldRepaint(_SpinnerPainter old) =>
      old.color != color || old.dashOffset != dashOffset || old.dash != dash;
}

/// 原版 `IconRefreshOutlineRegular`（连接指示 disconnected 分支，size 14）。
///
/// 为什么在这里自建而不用 [DshIcons]：`lib/dsh/icons.dart` 里还没有
/// refresh-outline 这一枚（只有 think/chevron/check/close/plus/...），
/// 而那个文件不在本轮的写入范围内。按本仓库既有做法（`account_widgets.dart:458`
/// 的 AccountRightUpIcon、`plugin_market_page.dart:1920` 的 _MarketIcons.refresh
/// 都是在用到它的文件里就地定义几何），这里同样就地定义，几何逐字取自
/// 原版 artwork 的 refresh-outline（bundle 里的
/// `"refresh-outline":{size:16,svg:e=>...}`，viewBox 0 0 16 16）：
///
///   圆弧 M14.5001 8 -> 逆时针收回到 8.0001 1.5（半径 6.5 的 3/4 圈），
///   箭头 M14.4999 1.5 V5.1 H10.8999。
class _RefreshIcon extends StatelessWidget {
  const _RefreshIcon({this.size = 14, this.color});

  final double size;
  final Color? color;

  /// stroke-width 取 regular 档 1.25（bundle 里 `p7={regular:1,medium:pi}`，
  /// `pi=1.3`；本图标原版取 regular，与 DshIcon 的默认 strokeWidth 一致）。
  static final Path _path = () {
    final Path p = Path()
      ..moveTo(14.5001, 8)
      ..cubicTo(14.5, 9.28552, 14.1188, 10.5422, 13.4045, 11.611)
      ..cubicTo(12.6903, 12.6799, 11.6752, 13.5129, 10.4875, 14.0049)
      ..cubicTo(9.29982, 14.4968, 7.99295, 14.6255, 6.73212, 14.3747)
      ..cubicTo(5.4713, 14.124, 4.31314, 13.505, 3.4041, 12.596)
      ..cubicTo(2.49514, 11.687, 1.87614, 10.5288, 1.62537, 9.26798)
      ..cubicTo(1.37459, 8.00716, 1.50331, 6.70028, 1.99525, 5.51261)
      ..cubicTo(2.48719, 4.32494, 3.32025, 3.30981, 4.3891, 2.59557)
      ..cubicTo(5.45795, 1.88134, 6.71458, 1.50008, 8.0001, 1.5)
      ..cubicTo(9.9001, 1.5, 11.7001, 2.3, 13.0001, 3.6)
      ..lineTo(14.5001, 5.1)
      ..moveTo(14.4999, 1.5)
      ..lineTo(14.4999, 5.1)
      ..lineTo(10.8999, 5.1);
    return p;
  }();

  @override
  Widget build(BuildContext context) {
    final Color c =
        color ?? IconTheme.of(context).color ?? const Color(0xFF000000);
    return DshIcon(
      path: _path,
      viewBox: const <double>[0, 0, 16, 16],
      size: size,
      color: c,
    );
  }
}