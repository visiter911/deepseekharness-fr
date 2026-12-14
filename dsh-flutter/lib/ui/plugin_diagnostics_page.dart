import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../dsh/client.dart';
import '../dsh/models.dart' show asMap, compactJson;
import '../dsh/theme.dart';

/// 插件诊断页：把内核里「只有 RPC 能看见」的运行时状态摊到手机上。
///
/// 为什么需要它：Android 上进程的 stdout/stderr 指向 /dev/null，内核里
/// `[pluginhost] ...` / `[<id>] ...` 这些行 logcat 根本拿不到；它们只留在
/// PluginHost 的内存环形缓冲（最近 256 条）。以前唯一的出口是 curl
/// `plugin/endpoints`，手机上等于没有入口。
///
/// 数据面（install_rpc.cc 的 PluginEndpointsRpc）：
///   * logs   内核日志（旧 -> 新），按前缀 `[<来源>]` 归到某个插件 id /
///            pluginhost；本页按来源分组、组内时间倒序。
///   * loader loader.js report() 的聚合结果：
///            {modules, entries, plugins, stubbed, renderFailures,
///             contexts, errors}
///            stubbed 是「被兜底成空对象」的 @deepseek-ai/* 包清单——插件
///            仍能 apply 成功，只是拿到空对象，这是唯一线索。
///
/// 只读：本页不调任何会改状态的端点（install/uninstall/load 都不碰）。
class PluginDiagnosticsPage extends StatefulWidget {
  const PluginDiagnosticsPage({super.key, required this.client});

  final DshClient client;

  @override
  State<PluginDiagnosticsPage> createState() => _PluginDiagnosticsPageState();
}

/// 日志按来源分组后的一行。
class _LogLine {
  const _LogLine({required this.index, required this.text});

  /// 在内核缓冲里的下标（0 = 最旧）：用它做时间倒序，日志本身没有时间戳。
  final int index;
  final String text;

  /// 这一行看着像错误：给红点 + 红色文字。只是提示，不改变过滤结果。
  bool get looksLikeError => _errorPattern.hasMatch(text);
}

/// 日志分组：同一个来源（插件 id 或 pluginhost）的行。
class _LogGroup {
  _LogGroup(this.id);

  final String id;
  final List<_LogLine> lines = <_LogLine>[];

  /// 组内最新一行的下标（越大越新），用于组的排序。
  int get newest => lines.isEmpty ? -1 : lines.first.index;
  bool get hasError => lines.any((l) => l.looksLikeError);
}

/// loader.js report() 的聚合结果。字段缺失一律按空处理：老内核没有 loader
/// 字段，新内核也可能因为服务 context 没装 shim 而只回空清单。
class _LoaderReport {
  const _LoaderReport({
    required this.modules,
    required this.entries,
    required this.plugins,
    required this.stubbed,
    required this.renderFailures,
    required this.contexts,
    required this.errors,
    required this.present,
  });

  final List<String> modules;
  final List<String> entries;
  final List<String> plugins;

  /// 被兜底成空对象的模块名——非空就是「还缺 shim」的清单。
  final List<String> stubbed;

  /// 渲染失败记录（loader 若提供）；元素形态不固定，原样展示 JSON。
  final List<String> renderFailures;
  final List<String> contexts;
  final List<String> errors;

  /// 内核是否真的给了 loader 字段（区分「老内核」和「清单本来为空」）。
  final bool present;

  static const empty = _LoaderReport(
    modules: <String>[],
    entries: <String>[],
    plugins: <String>[],
    stubbed: <String>[],
    renderFailures: <String>[],
    contexts: <String>[],
    errors: <String>[],
    present: false,
  );

  factory _LoaderReport.fromJson(Map<String, dynamic> raw) {
    List<String> strings(Object? v) {
      if (v is! List) return const <String>[];
      return v
          .map((e) => e is String ? e : compactJson(e))
          .where((e) => e.isNotEmpty)
          .toList(growable: false);
    }

    return _LoaderReport(
      modules: strings(raw['modules']),
      entries: strings(raw['entries']),
      plugins: strings(raw['plugins']),
      stubbed: strings(raw['stubbed']),
      renderFailures: strings(raw['renderFailures']),
      contexts: strings(raw['contexts']),
      errors: strings(raw['errors']),
      present: true,
    );
  }

  /// 一眼看出「有几处待查」：stubbed / 渲染失败 / 读不到报告都算。
  int get problemCount => stubbed.length + renderFailures.length + errors.length;
}

/// 错误关键字：只用于「标红 + 红点」，不参与搜索匹配（搜索按原文）。
final RegExp _errorPattern = RegExp(
  r'error|fail|exception|throw|reject|失败|错误|异常|超时|不能为空|未装载|stack overflow',
  caseSensitive: false,
);

/// 日志行前缀：`[<来源>]`。插件 ctx.log 的格式是 `[<插件 id>] msg`，
/// 宿主自己的日志是 `[pluginhost] msg`，非插件 context 的是 `[plugin] msg`。
final RegExp _prefixPattern = RegExp(r'^\[([^\]]+)\]\s?(.*)$');

class _PluginDiagnosticsPageState extends State<PluginDiagnosticsPage> {
  final TextEditingController _search = TextEditingController();

  bool _loading = true;
  String? _error;

  /// 日志按来源分组的全量结果（搜索在展示时过滤，不重新拉取）。
  List<_LogGroup> _groups = const <_LogGroup>[];
  int _logCount = 0;
  _LoaderReport _loader = _LoaderReport.empty;

  /// 折叠的分组 id：默认展开；点一下标题折叠。
  final Set<String> _collapsed = <String>{};

  @override
  void initState() {
    super.initState();
    _search.addListener(_onSearchChanged);
    unawaited(_reload());
  }

  @override
  void dispose() {
    _search.removeListener(_onSearchChanged);
    _search.dispose();
    super.dispose();
  }

  void _onSearchChanged() {
    // 搜索条件变了：把折叠状态清掉，否则命中的组可能藏在折叠里。
    if (_search.text.trim().isNotEmpty && _collapsed.isNotEmpty) {
      _collapsed.clear();
      setState(() {});
      return;
    }
    setState(() {});
  }

  /// 拉一次 plugin/endpoints：日志 + loader 报告都从这一个响应里取，
  /// 免得两次 RPC 之间宿主状态变化（日志缓冲只有 256 条，会串）。
  Future<void> _reload() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final v = await widget.client.rpc('plugin/endpoints', <String, dynamic>{
        'logs': true,
      });
      if (!mounted) return;
      final logs = (v['logs'] as List? ?? const [])
          .map((e) => e.toString())
          .where((e) => e.isNotEmpty)
          .toList(growable: false);
      setState(() {
        _logCount = logs.length;
        // 归属用的已知 id：loader.plugins（有 loader 的插件）与
        // loader.contexts（有 JSContext 的插件，含 probe 这类不带 loader
        // 报告的测试插件）。只认 pluginhost 日志正文里出现的这些名字。
        final loaderMap = asMap(v['loader']);
        List<String> strings(Object? value) => value is List
            ? value.map((e) => e.toString()).where((e) => e.isNotEmpty).toList()
            : const <String>[];
        _groups = _groupLogs(logs, <String>{
          ...strings(loaderMap['plugins']),
          ...strings(loaderMap['contexts']),
        });
        _loader = v.containsKey('loader')
            ? _LoaderReport.fromJson(asMap(v['loader']))
            : _LoaderReport.empty;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = _describe(e);
      });
    }
  }

  /// 把 `Bad state: rpc 端点: code message` 压成「端点: code message」。
  static String _describe(Object error) {
    var text = error.toString();
    const statePrefix = 'Bad state: ';
    if (text.startsWith(statePrefix)) text = text.substring(statePrefix.length);
    return text.trim();
  }

  /// 按插件 id 分组，组内时间倒序（内核给的是旧 -> 新）。
  ///
  /// 两种来源都要认：
  ///   * 插件自己 ctx.log(msg) -> `[<插件 id>] msg`，前缀就是 id；
  ///   * 宿主代插件打的日志 -> `[pluginhost] <id> ctx registrations: ...` /
  ///     `[pluginhost] loaded <id> from plugin.bc ...`。这些行若不按正文里的
  ///     已知 id 归属，全部会挤在 pluginhost 组里，「装 ui-goal 后看它的 apply
  ///     日志」就做不到——所以这里用 loader 报告里的插件清单做一次归属。
  static List<_LogGroup> _groupLogs(List<String> logs, Set<String> knownIds) {
    // 目录名投影（'/' -> '_'）与原始 id 都要认：日志里两种写法都出现。
    final aliases = <String, String>{};
    for (final id in knownIds) {
      aliases[id] = id;
      aliases[id.replaceAll('/', '_')] = id;
      aliases[id.replaceAll('_', '/')] = id;
    }
    final byId = <String, _LogGroup>{};
    for (var i = 0; i < logs.length; i++) {
      final raw = logs[i];
      var id = '其它';
      var text = raw;
      final m = _prefixPattern.firstMatch(raw);
      if (m != null) {
        id = m.group(1)!.trim();
        text = m.group(2) ?? '';
      } else {
        // 没有前缀的行按首词归类，让「来自哪个插件」至少有个线索。
        final space = raw.indexOf(' ');
        id = space > 0 ? raw.substring(0, space) : raw;
      }
      if (id == 'pluginhost' || id == 'plugin') {
        // 宿主日志：正文里出现的第一个已知插件 id 就是归属。
        for (final entry in aliases.entries) {
          if (text.contains(entry.key)) {
            id = entry.value;
            // 保持原文（含 [pluginhost] 前缀）——这条日志的上下文就是宿主，
            // 截断后看不出是谁打的。
            text = raw;
            break;
          }
        }
      }
      if (id.isEmpty) id = '其它';
      (byId[id] ??= _LogGroup(id)).lines.add(_LogLine(index: i, text: text));
    }
    final groups = byId.values.toList();
    for (final g in groups) {
      g.lines.sort((a, b) => b.index.compareTo(a.index));
    }
    // 组按「最新一条」倒序：刚出问题的插件排在最上面。
    groups.sort((a, b) => b.newest.compareTo(a.newest));
    return groups;
  }

  /// 一条日志是否命中搜索。按插件 id 或错误关键字都能搜到。
  bool _matches(_LogGroup group, _LogLine line) {
    final q = _search.text.trim().toLowerCase();
    if (q.isEmpty) return true;
    return group.id.toLowerCase().contains(q) ||
        line.text.toLowerCase().contains(q);
  }

  @override
  Widget build(BuildContext context) {
    final pal = DshPalette.of(context);
    return Scaffold(
      backgroundColor: pal.bgBase,
      body: SafeArea(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _header(pal),
            _searchBar(pal),
            Expanded(child: _body(pal)),
          ],
        ),
      ),
    );
  }

  // ---------------------------------------------------------------- 页头

  Widget _header(DshPalette pal) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 12, 12, 6),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          _iconButton(
            icon: Icons.arrow_back,
            color: pal.labelSecondary,
            tooltip: '返回',
            onTap: () => Navigator.of(context).maybePop(),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '插件诊断',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 20,
                    height: 28 / 20,
                    fontWeight: FontWeight.w500,
                    color: pal.labelPrimary,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  _loading
                      ? '读取内核日志…'
                      : '$_logCount 条日志 · ${_groups.length} 个来源',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12,
                    height: 16 / 12,
                    color: pal.labelTertiary,
                  ),
                ),
              ],
            ),
          ),
          _iconButton(
            icon: Icons.refresh,
            color: pal.labelSecondary,
            tooltip: '刷新',
            onTap: _loading ? null : () => unawaited(_reload()),
          ),
        ],
      ),
    );
  }

  Widget _iconButton({
    required IconData icon,
    required Color color,
    required String tooltip,
    required VoidCallback? onTap,
  }) {
    return Tooltip(
      message: tooltip,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: SizedBox(
          width: 32,
          height: 32,
          child: Center(child: Icon(icon, size: 18, color: color)),
        ),
      ),
    );
  }

  // ---------------------------------------------------------------- 搜索

  Widget _searchBar(DshPalette pal) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 2, 12, 8),
      child: TextField(
        controller: _search,
        autocorrect: false,
        enableSuggestions: false,
        textInputAction: TextInputAction.search,
        style: TextStyle(fontSize: 13, color: pal.labelPrimary),
        cursorColor: pal.businessPrimary,
        decoration: InputDecoration(
          isDense: true,
          hintText: '按插件 id 或错误关键字过滤',
          hintStyle: TextStyle(fontSize: 13, color: pal.labelCaption),
          prefixIcon: Icon(Icons.search, size: 16, color: pal.labelTertiary),
          suffixIcon: _search.text.isEmpty
              ? null
              : GestureDetector(
                  onTap: () => _search.clear(),
                  child: Icon(Icons.close, size: 16, color: pal.labelTertiary),
                ),
          contentPadding: const EdgeInsets.symmetric(
            horizontal: 10,
            vertical: 10,
          ),
          enabledBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(DshRadius.md),
            borderSide: BorderSide(color: pal.borderL3, width: 0.5),
          ),
          focusedBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(DshRadius.md),
            borderSide: BorderSide(color: pal.businessPrimary, width: 1),
          ),
        ),
      ),
    );
  }

  // ---------------------------------------------------------------- 主体

  Widget _body(DshPalette pal) {
    if (_loading) {
      return Center(
        child: SizedBox(
          width: 18,
          height: 18,
          child: CircularProgressIndicator(
            strokeWidth: 1.6,
            color: pal.businessPrimary,
          ),
        ),
      );
    }
    if (_error != null) {
      return _errorBlock(pal, _error!);
    }
    final visible = <_LogGroup>[];
    for (final g in _groups) {
      final hit = g.lines.where((l) => _matches(g, l)).toList(growable: false);
      if (hit.isEmpty) continue;
      visible.add(_LogGroup(g.id)..lines.addAll(hit));
    }
    return ListView(
      physics: const AlwaysScrollableScrollPhysics(),
      padding: const EdgeInsets.fromLTRB(12, 0, 12, 24),
      children: [
        _loaderCard(pal),
        if (visible.isEmpty)
          _emptyBlock(pal)
        else
          ...visible.map((g) => _groupBlock(pal, g)),
      ],
    );
  }

  Widget _errorBlock(DshPalette pal, String error) {
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        Container(
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
            color: DshColors.error.withValues(alpha: 0.08),
            borderRadius: BorderRadius.circular(DshRadius.lg),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                '读不到插件运行状态',
                style: TextStyle(
                  fontSize: 14,
                  height: 20 / 14,
                  fontWeight: FontWeight.w500,
                  color: DshColors.error,
                ),
              ),
              const SizedBox(height: 6),
              SelectableText(
                error,
                style: TextStyle(
                  fontFamily: DshFonts.code,
                  fontSize: 11.5,
                  height: 17 / 11.5,
                  color: pal.labelSecondary,
                ),
              ),
              const SizedBox(height: 10),
              Text(
                'plugin/endpoints 失败通常意味着内核还没装配插件宿主'
                '（Engine::Start 没跑完或已 Stop），或这个内核版本没有诊断端点。',
                style: TextStyle(
                  fontSize: 12,
                  height: 18 / 12,
                  color: pal.labelTertiary,
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _emptyBlock(DshPalette pal) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 36),
      child: Column(
        children: [
          Text(
            _search.text.trim().isEmpty ? '内核还没有插件日志' : '没有匹配的日志',
            style: TextStyle(
              fontSize: 13,
              height: 20 / 13,
              color: pal.labelSecondary,
            ),
          ),
          const SizedBox(height: 6),
          Text(
            _search.text.trim().isEmpty
                ? '装一个插件、或点「刷新」再看一次。'
                : '换个插件 id 或错误关键字试试。',
            style: TextStyle(
              fontSize: 12,
              height: 18 / 12,
              color: pal.labelTertiary,
            ),
          ),
        ],
      ),
    );
  }

  // ---------------------------------------------------------------- loader 卡

  Widget _loaderCard(DshPalette pal) {
    final loader = _loader;
    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
      decoration: BoxDecoration(
        color: pal.bgLayer2,
        borderRadius: BorderRadius.circular(DshRadius.lg),
        border: Border.all(
          color: loader.problemCount > 0
              ? DshColors.warn.withValues(alpha: 0.5)
              : pal.borderL3,
          width: 0.5,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Text(
                'loader 报告',
                style: TextStyle(
                  fontSize: 13,
                  height: 18 / 13,
                  fontWeight: FontWeight.w500,
                  color: pal.labelPrimary,
                ),
              ),
              const Spacer(),
              if (!loader.present)
                Text(
                  '内核未提供',
                  style: TextStyle(
                    fontSize: 11,
                    height: 16 / 11,
                    color: pal.labelTertiary,
                  ),
                )
              else if (loader.problemCount > 0)
                Text(
                  '${loader.problemCount} 处待查',
                  style: TextStyle(
                    fontSize: 11,
                    height: 16 / 11,
                    color: DshColors.warn,
                  ),
                ),
            ],
          ),
          if (!loader.present) ...[
            const SizedBox(height: 6),
            Text(
              '这个内核的 plugin/endpoints 还没返回 loader 字段（旧版本）。'
              '升级内核后能看到 stubbed 清单。',
              style: TextStyle(
                fontSize: 11.5,
                height: 17 / 11.5,
                color: pal.labelTertiary,
              ),
            ),
          ] else ...[
            const SizedBox(height: 8),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                _statChip(pal, '模块', loader.modules.length),
                _statChip(pal, '条目', loader.entries.length),
                _statChip(pal, '插件', loader.plugins.length),
                _statChip(pal, 'context', loader.contexts.length),
                _statChip(
                  pal,
                  'stubbed',
                  loader.stubbed.length,
                  bad: loader.stubbed.isNotEmpty,
                ),
              ],
            ),
            const SizedBox(height: 10),
            _loaderSection(
              pal,
              title: '被兜底成空对象的模块（stubbed）',
              hint: loader.stubbed.isEmpty
                  ? '全部命中真实 shim，没有模块被兜底。'
                  : '这些 require 拿到的是空对象：插件不会崩，但功能会静默退化。',
              items: loader.stubbed,
            ),
            if (loader.renderFailures.isNotEmpty)
              _loaderSection(
                pal,
                title: '渲染失败（renderFailures）',
                hint: '组件渲染时抛出的异常。',
                items: loader.renderFailures,
              ),
            if (loader.errors.isNotEmpty)
              _loaderSection(
                pal,
                title: '读不到报告的 context',
                hint: '这些 context 里没有 __dshShimReport（loader.js 未装载）。',
                items: loader.errors,
              ),
          ],
        ],
      ),
    );
  }

  Widget _statChip(
    DshPalette pal,
    String label,
    int value, {
    bool bad = false,
  }) {
    final color = bad ? DshColors.warn : pal.labelSecondary;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: bad
            ? DshColors.warn.withValues(alpha: 0.10)
            : pal.interactiveHover,
        borderRadius: BorderRadius.circular(DshRadius.pill),
      ),
      child: Text(
        '$label $value',
        style: TextStyle(fontSize: 11, height: 16 / 11, color: color),
      ),
    );
  }

  Widget _loaderSection(
    DshPalette pal, {
    required String title,
    required String hint,
    required List<String> items,
  }) {
    return Padding(
      padding: const EdgeInsets.only(top: 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            title,
            style: TextStyle(
              fontSize: 12,
              height: 17 / 12,
              fontWeight: FontWeight.w500,
              color: DshColors.warn,
            ),
          ),
          const SizedBox(height: 3),
          Text(
            hint,
            style: TextStyle(
              fontSize: 11,
              height: 16 / 11,
              color: pal.labelTertiary,
            ),
          ),
          if (items.isNotEmpty) const SizedBox(height: 6),
          ...items.map(
            (item) => Padding(
              padding: const EdgeInsets.only(bottom: 4),
              child: SelectableText(
                item,
                style: TextStyle(
                  fontFamily: DshFonts.code,
                  fontSize: 11,
                  height: 16 / 11,
                  color: pal.labelSecondary,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  // ---------------------------------------------------------------- 日志组

  Widget _groupBlock(DshPalette pal, _LogGroup group) {
    final collapsed = _collapsed.contains(group.id);
    final body = group.lines;
    return Container(
      margin: const EdgeInsets.only(bottom: 8),
      decoration: BoxDecoration(
        color: pal.bgBase,
        borderRadius: BorderRadius.circular(DshRadius.lg),
        border: Border.all(color: pal.borderL3, width: 0.5),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: () {
              setState(() {
                if (!_collapsed.remove(group.id)) _collapsed.add(group.id);
              });
            },
            child: Padding(
              padding: const EdgeInsets.fromLTRB(12, 9, 12, 9),
              child: Row(
                children: [
                  if (group.hasError)
                    Container(
                      width: 6,
                      height: 6,
                      margin: const EdgeInsets.only(right: 7),
                      decoration: const BoxDecoration(
                        color: DshColors.error,
                        shape: BoxShape.circle,
                      ),
                    ),
                  Expanded(
                    child: Text(
                      group.id,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontFamily: DshFonts.code,
                        fontSize: 12.5,
                        height: 18 / 12.5,
                        fontWeight: FontWeight.w500,
                        color: pal.labelPrimary,
                      ),
                    ),
                  ),
                  Text(
                    '${body.length} 条',
                    style: TextStyle(
                      fontSize: 11,
                      height: 16 / 11,
                      color: pal.labelTertiary,
                    ),
                  ),
                  const SizedBox(width: 6),
                  Icon(
                    collapsed ? Icons.expand_more : Icons.expand_less,
                    size: 16,
                    color: pal.labelTertiary,
                  ),
                ],
              ),
            ),
          ),
          if (!collapsed)
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 0, 12, 10),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  for (final line in body) _logRow(pal, line),
                ],
              ),
            ),
        ],
      ),
    );
  }

  Widget _logRow(DshPalette pal, _LogLine line) {
    final bad = line.looksLikeError;
    return Padding(
      padding: const EdgeInsets.only(bottom: 5),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            width: 4,
            height: 4,
            margin: const EdgeInsets.only(top: 6, right: 7),
            decoration: BoxDecoration(
              color: bad ? DshColors.error : pal.borderL4,
              shape: BoxShape.circle,
            ),
          ),
          Expanded(
            child: SelectableText(
              line.text,
              style: TextStyle(
                fontFamily: DshFonts.code,
                fontSize: 11,
                height: 16 / 11,
                color: bad ? DshColors.error : pal.labelSecondary,
              ),
            ),
          ),
        ],
      ),
    );
  }
}
