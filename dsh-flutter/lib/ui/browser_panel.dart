import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:webview_flutter/webview_flutter.dart';

import '../dsh/icons.dart';
import '../dsh/theme.dart';
import '../dsh/w4_locale.dart';
import '../dsh/w4_local_store.dart';
import 'w4_widgets.dart';

/// 浏览器面板：右侧栏的「浏览器」tab。
///
/// 原版 `ui-sidebar-browser` 是宿主侧 WebView，手机上用来预览
/// 内核或模型产出的 HTML（报告、图表、本地页面）。
///
/// 本实现给一个地址栏 + WebView：任何 `http(s)://` 或 `file://` 地址
/// 都能打开。默认 `about:blank`，不预加载任何远端内容。
///
/// 工具条按原版 `view/BrowserBody.tsx:81-101` 的顺序排：
/// 后退 → 前进 → [地址框（内含「前往」）] → 在系统浏览器中打开。
/// - 后退/前进是 WebView 自带的历史导航（`canGoBack/canGoForward` 决定禁用态，
///   对应原版 `BrowserBody.tsx:82-83` 读的 `frame.canGoBack/canGoForward`）；
/// - 「在系统浏览器中打开」对应 `BrowserBody.tsx:99-101` 的
///   `window.open(externalUrl, '_blank', 'noopener,noreferrer')`，
///   安卓侧等价物是起一条 VIEW Intent（url_launcher 包的就是它）。
class BrowserPanel extends StatefulWidget {
  const BrowserPanel({
    super.key,
    required this.pal,
    this.restoreStore,
    this.tabId = 'browser',
  });

  final DshPalette pal;

  /// 「上次打开」记录的读写端（原版 `dsh.sidebar-browser.v1` 那份持久层，
  /// `browser/store.ts:23` 的 persist 键 / `W4BrowserRestoreStore`）。
  ///
  /// null = 不接持久层：面板不画恢复卡，也不再记地址。手机上侧栏只有这一个
  /// 浏览器 tab，由 [tabId] 区分（键里仍是「会话 + tab」两段，语义不变）。
  final W4BrowserRestoreStore? restoreStore;

  /// 本 tab 在持久记录里的 id。
  final String tabId;

  @override
  State<BrowserPanel> createState() => _BrowserPanelState();
}

class _BrowserPanelState extends State<BrowserPanel> {
  final _address = TextEditingController();
  late final WebViewController _controller;
  bool _loading = false;
  String? _error;

  /// 「上次打开」的存档地址（原版 `BrowserControllerState.restoreTarget`，
  /// `browser/BrowserController.ts:14-15`）；null = 不画恢复卡。
  W4BrowserTarget? _restoreTarget;

  /// 当前可控目标地址，对应原版 `frame.target?.url`
  /// （`BrowserFrame.ts:13` 的 `target`）。还没发起过加载时为 null。
  String? _targetUrl;

  /// 原版 `frame.canGoBack` / `frame.canGoForward`
  /// （`BrowserFrame.ts:16-17`）。`BrowserBody.tsx:82-83` 用它俩决定禁用态。
  bool _canGoBack = false;
  bool _canGoForward = false;

  @override
  void initState() {
    super.initState();
    _controller = WebViewController()
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..setBackgroundColor(Colors.transparent)
      ..setNavigationDelegate(
        NavigationDelegate(
          onPageStarted: (url) {
            if (!mounted) return;
            setState(() {
              _loading = true;
              _error = null;
            });
            // 原版把观察到的地址写进 frame.target（BrowserFrame.ts:13）；
            // 目标变化时地址框草稿跟着重置（`BrowserController.ts:63-71`）。
            _rememberTarget(url);
            // 原版每次地址确认都把 checkpoint 落盘（provider 的 persist，
            // `electron/ElectronWebViewImpl.ts:83,231-238`；about:blank 不记）。
            unawaited(_persistTarget(url));
            // 后退/前进刚发起时先刷一次，按钮禁用态不必等页面加载完才变。
            _refreshNavigation();
          },
          onPageFinished: (url) {
            if (!mounted) return;
            setState(() => _loading = false);
            _rememberTarget(url);
            unawaited(_persistTarget(url));
            _refreshNavigation();
          },
          onUrlChange: (change) {
            // 页面内点链接跳转后，地址栏与外链按钮都该跟上新地址。
            final url = change.url;
            if (url == null) return;
            _rememberTarget(url);
            _refreshNavigation();
          },
          onWebResourceError: (e) {
            if (!mounted) return;
            setState(() {
              _loading = false;
              // 主框架才报错；子资源 404 不打断页面。
              if (e.isForMainFrame ?? false) _error = e.description;
            });
          },
        ),
      );
    // 原版 `BrowserController.start(initialUrl)`（`browser/BrowserController.ts:91-102`）：
    // 「Consume initial navigation once; a saved checkpoint alone never starts a page」——
    // 只有显式地址才起页，存档地址必须等用户点「恢复页面」。
    // 改动前这里预加载 about:blank，等于每次打开都起了一页；现在**不预加载**。
    unawaited(_loadRestore());
  }

  @override
  void dispose() {
    _address.dispose();
    super.dispose();
  }

  /// 读持久记录（原版 `currentBrowserTarget(initial)`，`BrowserBody.tsx:58`）。
  /// 只有读到一条非空地址才画恢复卡；读不到就不画——不编一个空地址出来。
  Future<void> _loadRestore() async {
    final W4BrowserRestoreStore? store = widget.restoreStore;
    if (store == null) return;
    W4BrowserTabState? saved;
    try {
      saved = await store.read(widget.tabId);
    } catch (_) {
      saved = null;
    }
    if (!mounted) return;
    final W4BrowserTarget? target = saved?.current;
    if (target == null || target.url.startsWith('about:')) return;
    setState(() {
      _restoreTarget = target;
      // 地址框先填存档地址（原版 `BrowserBody.tsx:60` 的 draft 初值就是
      // `target?.url ?? initialUrl`）：用户点「恢复页面」前不必再手输一遍。
      if (_address.text.isEmpty) _address.text = target.url;
    });
  }

  /// 记一个观察到的地址（`W4BrowserRestoreStore.recordUrl`，about: 不记）。
  Future<void> _persistTarget(String url) async {
    final W4BrowserRestoreStore? store = widget.restoreStore;
    if (store == null) return;
    try {
      await store.recordUrl(widget.tabId, url);
    } catch (_) {
      // 记不住不打断浏览：原版 provider 的 persist 失败同样不阻塞导航。
    }
  }

  /// 点「恢复页面」（原版 `onClick={() => { restore(tab.id) }}`，`BrowserBody.tsx:122`）。
  /// 恢复完立刻把恢复卡收掉：接着那一页开始加载，卡留在上面会盖住正文。
  void _restore() {
    final W4BrowserTarget? target = _restoreTarget;
    if (target == null) return;
    setState(() {
      _restoreTarget = null;
      _error = null;
    });
    _controller.loadRequest(Uri.parse(target.url));
  }

  /// 刷新（原版 `reload(tab.id)`，`BrowserBody.tsx:84-86`；实现见
  /// `browser/BrowserController.ts:121-125`：有存档就恢复它，否则重载当前页）。
  ///
  /// 手机上同一语义：恢复卡还在 = 还没有请求过的页面 → 点刷新等于「恢复页面」；
  /// 否则重载 WebView 当前页。
  void _reload() {
    if (_restoreTarget != null) {
      _restore();
      return;
    }
    setState(() => _error = null);
    _controller.reload();
  }

  /// 记录当前目标（原版 `frame.target`），并同步地址框文本
  /// （原版地址框草稿在目标变化时重置，`BrowserController.ts:63-71`）。
  void _rememberTarget(String url) {
    if (!mounted) return;
    if (url == _targetUrl) return;
    setState(() {
      _targetUrl = url;
      if (url != 'about:blank') _address.text = url;
    });
  }

  /// 重算后退/前进可用性（原版由 provider 推送 frame 状态，这里主动查询）。
  Future<void> _refreshNavigation() async {
    try {
      final back = await _controller.canGoBack();
      final forward = await _controller.canGoForward();
      if (!mounted) return;
      if (back == _canGoBack && forward == _canGoForward) return;
      setState(() {
        _canGoBack = back;
        _canGoForward = forward;
      });
    } catch (_) {
      // WebView 已销毁等情况：保持上一状态，不打断交互。
    }
  }

  void _go() {
    final raw = _address.text.trim();
    if (raw.isEmpty) return;
    // 没写 scheme 的一律当 http，避免 WebView 当搜索词。
    final text = raw.contains('://') ? raw : 'https://$raw';
    setState(() => _error = null);
    _controller.loadRequest(Uri.parse(text));
  }

  /// 原版 `BrowserBody.tsx:82`：`onClick={() => { goBack(tab.id) }}`。
  void _goBack() {
    if (!_canGoBack) return;
    _controller.goBack();
  }

  /// 原版 `BrowserBody.tsx:83`：`onClick={() => { goForward(tab.id) }}`。
  void _goForward() {
    if (!_canGoForward) return;
    _controller.goForward();
  }

  /// 外链按钮的地址：原版 `externalUrl = unknown ? undefined : target?.url`
  /// （`BrowserBody.tsx:73`）。`target` 只可能是校验过的 HTTP(S) 地址
  /// （`browser/url.ts:25-44`），所以这里也只在 http(s) 时给外链。
  String? get _externalUrl {
    final raw = _targetUrl;
    if (raw == null) return null;
    final uri = Uri.tryParse(raw);
    if (uri == null) return null;
    if (uri.scheme != 'http' && uri.scheme != 'https') return null;
    return raw;
  }

  /// 原版 `BrowserBody.tsx:99-101`：`window.open(externalUrl, '_blank',
  /// 'noopener,noreferrer')`。安卓上等价物是一条 VIEW Intent。
  Future<void> _openExternal() async {
    final raw = _externalUrl;
    if (raw == null) return;
    try {
      await launchUrl(Uri.parse(raw), mode: LaunchMode.externalApplication);
    } catch (_) {
      // 原版 window.open 失败也没有任何提示（没有对应 locale 文案），
      // 这里同样不造文案。
    }
  }

  @override
  Widget build(BuildContext context) {
    final pal = widget.pal;
    final external = _externalUrl;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // 原版 `.toolbar`：height 38、padding 5 6、gap 4、下边 0.5 的
        // border-l3（`Browser.module.css:11-20`）。
        Container(
          height: 38,
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 5),
          decoration: BoxDecoration(
            border: Border(
              bottom: BorderSide(color: pal.borderL3, width: 0.5),
            ),
          ),
          child: Row(
            children: [
              // 工具条前两个是后退、前进（`BrowserBody.tsx:82-83`），
              // 各自按 `!frame.canGoBack` / `!frame.canGoForward` 置灰。
              _BrowserTool(
                pal: pal,
                label: '后退',
                icon: _chevronLeft,
                onTap: _canGoBack ? _goBack : null,
              ),
              const SizedBox(width: 4),
              _BrowserTool(
                pal: pal,
                label: '前进',
                icon: _chevronRight,
                onTap: _canGoForward ? _goForward : null,
              ),
              const SizedBox(width: 4),
              // 刷新（`BrowserBody.tsx:84-86`）：`disabled={target === undefined ||
              // mountEpoch === 0}` —— 既没有请求过的页面、渲染器也还没挂上时不可点。
              // 本仓「渲染器挂上」= initState 建好 controller，恒成立；所以禁用判据
              // 只剩「没有任何目标」：恢复卡在（还没请求过）或从没加载过地址。
              _BrowserTool(
                pal: pal,
                label: kW4BrowserReload,
                icon: _refreshPath,
                onTap: (_targetUrl != null || _restoreTarget != null)
                    ? _reload
                    : null,
              ),
              const SizedBox(width: 4),
              Expanded(
                child: Container(
                  // 原版 `.address` 高 28（`Browser.module.css:60-70`），
                  // 收在 38 高的工具条里（38 - 2*5 = 28）。
                  height: 28,
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                  decoration: BoxDecoration(
                    color: pal.selector,
                    borderRadius: BorderRadius.circular(DshRadius.md),
                  ),
                  child: TextField(
                    controller: _address,
                    style: TextStyle(
                      fontSize: 12,
                      height: 16 / 12,
                      color: pal.labelPrimary,
                    ),
                    cursorColor: pal.businessPrimary,
                    decoration: InputDecoration(
                      isDense: true,
                      isCollapsed: true,
                      border: InputBorder.none,
                      // 原版 address.placeholder
                      // （`ui-sidebar-browser/src/client/locales.ts:7` 的 zh 字典）。
                      hintText: '输入 HTTP(S) 地址',
                      hintStyle: TextStyle(
                        fontSize: 12,
                        color: pal.labelCaption,
                      ),
                    ),
                    onSubmitted: (_) => _go(),
                  ),
                ),
              ),
              const SizedBox(width: 4),
              GestureDetector(
                onTap: _go,
                behavior: HitTestBehavior.opaque,
                child: SizedBox(
                  // 工具条内容区高 28（38 - 2 * 5），按钮不能比它高。
                  width: 28,
                  height: 28,
                  child: Icon(Icons.arrow_forward, size: 16, color: pal.businessPrimary),
                ),
              ),
              const SizedBox(width: 4),
              // 原版工具条最右是外链按钮，`disabled={externalUrl === undefined}`
              // （`BrowserBody.tsx:99-100`）。
              _BrowserTool(
                pal: pal,
                label: '在系统浏览器中打开',
                external: true,
                onTap: external == null ? null : _openExternal,
              ),
            ],
          ),
        ),
        if (_loading)
          LinearProgressIndicator(minHeight: 2, color: pal.businessPrimary),
        if (_error != null)
          Padding(
            padding: const EdgeInsets.all(12),
            child: Text(
              _error!,
              style: TextStyle(fontSize: 12, height: 18 / 12, color: DshColors.error),
            ),
          ),
        Expanded(
          child: Stack(
            children: <Widget>[
              Positioned.fill(
                child: WebViewWidget(controller: _controller),
              ),
              // 「上次打开 · 恢复页面」卡（原版 `BrowserBody.tsx:118-125`）：
              // 只在存档地址存在、且还没请求过页面时铺在正文上（`restoreTarget !== undefined`）。
              // 恢复只由显式点击触发（`browser/BrowserController.ts:91-102`）。
              if (_restoreTarget != null)
                W4RestoreCardView(
                  pal: pal,
                  card: W4RestoreCard(target: _restoreTarget),
                  onRestore: _restore,
                ),
            ],
          ),
        ),
      ],
    );
  }
}

/// 工具条按钮。原版 `.tool`（`Browser.module.css:22-35`）：宽高 28、圆角 8、
/// 图标 14（`chevron-*-outline` 的 size 都是 14）、可用色 `label-secondary`。
///
/// 禁用态：原版 `Browser.module.css:44-47` 写的是
/// `color: var(--dsw-alias-label-quaternary)`，但该变量在整个设计令牌里
/// **只被消费、从未声明**（本仓 README.md:591-592 已核实），所以那条声明
/// 在计算值阶段失效、字色回退成从 `.root`（`Browser.module.css:7`
/// `color: var(--dsw-alias-label-primary)`）继承下来的值。这里按同一口径
/// 取 `labelPrimary`，与原版渲染结果一致。
class _BrowserTool extends StatelessWidget {
  const _BrowserTool({
    required this.pal,
    required this.label,
    required this.onTap,
    this.icon,
    this.external = false,
  });

  final DshPalette pal;

  /// 原版按钮的 `aria-label` / `title` 文案
  /// （`ui-sidebar-browser/src/client/locales.ts:9-13` 的 zh 字典）。
  final String label;

  /// null 表示禁用（原版 `disabled`）。
  final VoidCallback? onTap;

  /// 线性图标；外链按钮是「填充 + 描边」两段，走 [external] 分支。
  final Path? icon;

  final bool external;

  @override
  Widget build(BuildContext context) {
    final enabled = onTap != null;
    final color = enabled ? pal.labelSecondary : pal.labelPrimary;
    return Tooltip(
      message: label,
      // 原版后退/前进用的是原生 `title` 提示（`BrowserBody.tsx:82-83`），
      // 刷新那颗的 Tooltip 延迟是 500ms（`:84`），这里取同一延迟。
      waitDuration: const Duration(milliseconds: 500),
      child: GestureDetector(
        onTap: onTap,
        behavior: HitTestBehavior.opaque,
        child: SizedBox(
          width: 28,
          height: 28,
          child: Center(
            child: external
                // `right-up-outline`：一条填充路径 + 一条描边路径。
                ? Stack(
                    children: [
                      DshIcon(
                        path: _rightUpFill,
                        viewBox: _iconVb,
                        size: 14,
                        color: color,
                        filled: true,
                      ),
                      DshIcon(
                        path: _rightUpStroke,
                        viewBox: _iconVb,
                        size: 14,
                        color: color,
                      ),
                    ],
                  )
                : DshIcon(path: icon!, viewBox: _iconVb, size: 14, color: color),
          ),
        ),
      ),
    );
  }
}

/// 原版图标盒：viewBox `0 0 16 16`。
const List<double> _iconVb = [0, 0, 16, 16];

/// `chevron-left-outline`：M10 4L6.70711 7.29289C6.31658 7.68342 6.31658
/// 8.31658 6.70711 8.70711L10 12
final Path _chevronLeft = _path((p) {
  p.moveTo(10, 4);
  p.lineTo(6.70711, 7.29289);
  p.cubicTo(6.31658, 7.68342, 6.31658, 8.31658, 6.70711, 8.70711);
  p.lineTo(10, 12);
});

/// `chevron-right-outline`：M6 12L9.29289 8.70711C9.68342 8.31658 9.68342
/// 7.68342 9.29289 7.29289L6 4
final Path _chevronRight = _path((p) {
  p.moveTo(6, 12);
  p.lineTo(9.29289, 8.70711);
  p.cubicTo(9.68342, 8.31658, 9.68342, 7.68342, 9.29289, 7.29289);
  p.lineTo(6, 4);
});

/// `right-up-outline` 的填充段。
final Path _rightUpFill = _path((p) {
  p.moveTo(11.7256, 2.77441);
  p.cubicTo(12.5538, 2.77469, 13.2256, 3.44616, 13.2256, 4.27441);
  p.lineTo(13.2256, 10.1416);
  p.lineTo(12.2256, 10.1416);
  p.lineTo(12.2256, 4.27441);
  p.cubicTo(12.2256, 3.99844, 12.0015, 3.77469, 11.7256, 3.77441);
  p.lineTo(5.7207, 3.77441);
  p.lineTo(5.7207, 2.77441);
  p.lineTo(11.7256, 2.77441);
  p.close();
});

/// `refresh-outline`（原版 `IconRefreshOutlineRegular`，
/// `ui-sidebar-browser/src/client/view/BrowserBody.tsx:85`）：
/// 半径 6.5 的 3/4 圆弧 M14.5001 8 → 8.0001 1.5，箭头 M14.4999 1.5 V5.1 H10.8999，
/// 几何与 `ui/settings_page.dart:928-944` 的同一枚一致（viewBox 0 0 16 16）。
final Path _refreshPath = _path((p) {
  p.moveTo(14.5001, 8);
  p.cubicTo(14.5, 9.28552, 14.1188, 10.5422, 13.4045, 11.611);
  p.cubicTo(12.6903, 12.6799, 11.6752, 13.5129, 10.4875, 14.0049);
  p.cubicTo(9.29982, 14.4968, 7.99295, 14.6255, 6.73212, 14.3747);
  p.cubicTo(5.4713, 14.124, 4.31314, 13.505, 3.4041, 12.596);
  p.cubicTo(2.49514, 11.687, 1.87614, 10.5288, 1.62537, 9.26798);
  p.cubicTo(1.37459, 8.00716, 1.50331, 6.70028, 1.99525, 5.51261);
  p.cubicTo(2.48719, 4.32494, 3.32025, 3.30981, 4.3891, 2.59557);
  p.cubicTo(5.45795, 1.88134, 6.71458, 1.50008, 8.0001, 1.5);
  p.cubicTo(9.9001, 1.5, 11.7001, 2.3, 13.0001, 3.6);
  p.lineTo(14.5001, 5.1);
  p.moveTo(14.4999, 1.5);
  p.lineTo(14.4999, 5.1);
  p.lineTo(10.8999, 5.1);
});

/// `right-up-outline` 的描边段：M2.77441 13.2255L12.3756 3.62427
final Path _rightUpStroke = _path((p) {
  p.moveTo(2.77441, 13.2255);
  p.lineTo(12.3756, 3.62427);
});

Path _path(void Function(Path) build) {
  final p = Path();
  build(p);
  return p;
}
