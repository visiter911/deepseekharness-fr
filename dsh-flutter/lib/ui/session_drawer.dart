import 'dart:async';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../dsh/client.dart';
import '../dsh/models.dart';
import '../dsh/session_info.dart';
import '../dsh/theme.dart';
import 'menu.dart';
import 'motion.dart';
import 'plugins_page.dart';
import 'schedule_format.dart';
import 'schedule_page.dart';
import 'schedule_session_marks.dart';
import 'settings_page.dart';
import 'sliding_sidebar.dart';

/// 左侧抽屉：会话列表 + 新建 + 刷新 + 搜索 + 行菜单。
///
/// 对应原版 Web UI 左侧 `ui-sidebar` 的会话面板（窄屏下收成抽屉）。
/// 尺寸逐条对齐原版：
/// - 行高 32、`padding-inline-start: 9`、右 8（`Rows.module.css:123-130`）；
/// - 行首 16×20 状态槽（`Rows.module.css:132-140`）；
/// - 标题 14/20、`margin: 0 12px 0 6px`；尾部时间 10/16 `label-tertiary`
///   （`Rows.module.css:219-225`）；
/// - 选中态只换底 `interactive-bg-hover`，字重不变（`Rows.module.css:24-26`）；
/// - 触屏常显 24×24 「更多」按钮（`Rows.module.css:326-345`、439-458）。
class SessionDrawer extends StatefulWidget {
  const SessionDrawer({super.key, required this.client});

  final DshClient client;

  @override
  State<SessionDrawer> createState() => _SessionDrawerState();
}

class _SessionDrawerState extends State<SessionDrawer> {
  /// 搜索输入框。
  final TextEditingController _search = TextEditingController();

  /// 防抖计时器：原版是 250ms（`WorkspaceBrowser.tsx:50-51` 的
  /// `SEARCH_DEBOUNCE_MS`）。
  Timer? _debounce;

  /// 搜索框是否展开（原版 `searchExpanded`）。
  bool _searchOpen = false;

  /// 当前搜索词（去掉首尾空白后）。
  String _query = '';

  /// 是否正在等这次搜索的结果。
  bool _searching = false;

  /// 上一次搜索的结果行（P1 新契约：带 snippet / 高亮 / 命中字段）。
  List<SearchHit> _results = const [];

  /// 结果是否被截断（原版 `search.hasMore`）。
  bool _hasMore = false;

  /// 内核是否真的支持搜索（`available:false` 时提示「搜索不可用」而不是「无匹配」）。
  bool _searchAvailable = true;

  /// 上一次搜索的请求序号：慢请求回来时若已过期就丢弃。
  int _searchSeq = 0;

  /// 是否正在把某个会话搬到电脑：进行中时菜单项置灰，重复点击不再发请求。
  bool _importing = false;

  // ------------------------------------------- 自动化任务目录（原版 share）

  /// 全量自动化任务目录（原版 schedule/catalog 的一份共享读，session-schedule-state.ts:1-8）。
  /// 会话行首的时钟标记与 hover 卡都投影这一份，不按行发请求。
  List<ScheduleRecordView> _scheduleCatalog = const <ScheduleRecordView>[];

  /// 这次读有没有落定（原版 snapshot.settled，:50）。
  bool _scheduleSettled = false;

  @override
  void initState() {
    super.initState();
    widget.client.addListener(_onChanged);
    unawaited(_loadScheduleCatalog());
  }

  @override
  void dispose() {
    _debounce?.cancel();
    _search.dispose();
    widget.client.removeListener(_onChanged);
    super.dispose();
  }

  /// 拉一次全量任务目录（原版 Host catalog 的共享读）。
  ///
  /// 失败只当作「没落定」：原版 selectSessionScheduleFacts 在 settled 为假时
  /// 一律回答没有 active 任务（session-schedule-state.ts:50），行首就不画时钟，
  /// 绝不因为读失败去编造标记。
  Future<void> _loadScheduleCatalog() async {
    List<ScheduleRecordView> records = const <ScheduleRecordView>[];
    bool ok = false;
    try {
      final Map<String, dynamic> catalog =
          await widget.client.rpc('schedule/catalog', const <String, dynamic>{});
      final Object? items = catalog['items'];
      final List<Map<String, dynamic>> raw = items is List
          ? items.map(asMap).where((Map<String, dynamic> e) => e.isNotEmpty).toList()
          : const <Map<String, dynamic>>[];
      records = raw
          .map(ScheduleRecordView.fromWire)
          .whereType<ScheduleRecordView>()
          .toList(growable: false);
      ok = true;
    } catch (_) {
      ok = false;
    }
    if (!mounted) return;
    setState(() {
      _scheduleCatalog = records;
      _scheduleSettled = ok;
    });
  }

  /// 上一帧看到的列表指纹。
  ///
  /// 抽屉常驻 widget 树，无脑 setState 会让每次流式 token 都重建整个抽屉，
  /// 而抽屉内容（会话列表、模型）在这期间根本没变。只在指纹变化时重建。
  String _signature = '';

  String _sig(DshClient c) {
    // blank 也要进指纹：空白会话的显隐取决于「是不是当前会话」
    // （[DshClient.visibleSessions]），blank 位翻转时列表行数可能变化。
    final ids = c.sessions
        .map((x) => '${x.id}:${x.label}:${x.running}:${x.blank}')
        .join('|');
    return '$ids#${c.sessionId}#${c.selectedModel}#${c.sessionsLoading}'
        '#${c.models.length}';
  }

  void _onChanged() {
    if (!mounted) return;
    final s = _sig(widget.client);
    if (s == _signature) return;
    _signature = s;
    setState(() {});
  }

  // ------------------------------------------------------------------ 搜索

  /// 输入变化：250ms 防抖后打 `session/search`（原版同节奏）。
  void _onQueryChanged(String raw) {
    final q = raw.trim();
    _debounce?.cancel();
    if (q.isEmpty) {
      setState(() {
        _query = '';
        _results = const [];
        _hasMore = false;
        _searching = false;
      });
      return;
    }
    setState(() {
      _query = q;
      _searching = true;
    });
    _debounce = Timer(const Duration(milliseconds: 250), () => _runSearch(q));
  }

  Future<void> _runSearch(String q) async {
    final seq = ++_searchSeq;
    final result = await widget.client.searchSessions(q);
    // 期间又敲了新词：这次结果作废。
    if (!mounted || seq != _searchSeq) return;
    setState(() {
      _searching = false;
      _results = result.items;
      _hasMore = result.hasMore;
      _searchAvailable = result.available;
    });
  }

  void _closeSearch() {
    _debounce?.cancel();
    _search.clear();
    setState(() {
      _searchOpen = false;
      _query = '';
      _results = const [];
      _hasMore = false;
      _searching = false;
    });
  }

  // ------------------------------------------------------------ 行菜单动作

  /// 重命名：弹一个 44 高的输入框（原版 `WorkspaceBrowser.module.css:574-588`）。
  ///
  /// 控制器由对话框自己持有：路由弹出与控件销毁不在同一帧，
  /// 外面先 dispose 会让还在挂着的 TextField 读到已释放的 controller。
  Future<void> _rename(BuildContext context, SessionInfo s) async {
    final title = await showDialog<String>(
      context: context,
      builder: (ctx) {
        final pal = DshPalette.of(ctx);
        return _RenameDialog(initialTitle: s.label, pal: pal);
      },
    );
    if (title == null || !context.mounted) return;
    final err = await widget.client.renameSession(s.id, title);
    if (!context.mounted) return;
    if (err != null) {
      ScaffoldMessenger.maybeOf(context)
          ?.showSnackBar(SnackBar(content: Text('重命名失败: $err')));
    }
  }

  /// 复制会话 id（原版 `toast.sessionIdCopied`）。
  Future<void> _copyId(BuildContext context, SessionInfo s) async {
    await Clipboard.setData(ClipboardData(text: s.id));
    if (!context.mounted) return;
    ScaffoldMessenger.maybeOf(context)
        ?.showSnackBar(const SnackBar(content: Text('Session ID 已复制')));
  }

  /// 分支（原版 `menu.fork`）：成功后内核会带回子会话并切过去。
  Future<void> _fork(BuildContext context, SessionInfo s) async {
    final err = await widget.client.forkSession(s.id);
    if (!context.mounted) return;
    if (err != null) {
      ScaffoldMessenger.maybeOf(context)
          ?.showSnackBar(SnackBar(content: Text('分支失败: $err')));
      return;
    }
    closeSlidingSidebar(context);
  }

  /// 把本机会话搬到电脑（内核 `bridge/import`）。
  ///
  /// 先查 `bridge/status` 的 `paired`：未配对时只提示去设置页配对，
  /// **不发** bridge/import —— 没配对就发，内核只会回 unauthenticated 一类
  /// 的错误，用户看不懂也不知道该去哪改。成功时 SnackBar 里写真实事件数 N
  /// （N 来自 `bridge/import` 返回的 `eventCount`，不是本地估的）。
  ///
  /// 搬运期间 [_importing] 为 true，菜单项置灰；重复点会早返回并提示「正在搬运」。
  Future<void> _importToBridge(BuildContext context, SessionInfo s) async {
    final messenger = ScaffoldMessenger.maybeOf(context);
    if (_importing) {
      messenger?.showSnackBar(const SnackBar(content: Text('正在搬运')));
      return;
    }
    setState(() => _importing = true);
    try {
      // paired 的语义是 host + device_id + ticket 三项齐全，由内核判定，
      // 界面不自己拼：这里只读结果，读不到（RPC 抛了）按未配对处理。
      bool paired = false;
      try {
        final status = await widget.client.rpc('bridge/status', const {});
        paired = status['paired'] == true;
      } catch (_) {
        paired = false;
      }
      if (!context.mounted) return;
      if (!paired) {
        messenger?.showSnackBar(
          const SnackBar(content: Text('未配对：先去 设置 → 电脑连接 配对')),
        );
        return;
      }
      final result = await widget.client.importSessionToBridge(s.id);
      if (!context.mounted) return;
      final err = result.error;
      if (err != null) {
        // 错误原文照给（`unauthenticated` / `no-such-session` 这种 code 必须
        // 出现在屏幕上，而不是只写「失败」）；长文本最多三行。
        messenger?.showSnackBar(
          SnackBar(content: Text(err, maxLines: 3)),
        );
        return;
      }
      messenger?.showSnackBar(
        SnackBar(content: Text('已搬到电脑（${result.eventCount} 条事件）')),
      );
    } finally {
      if (mounted) setState(() => _importing = false);
    }
  }

  /// 置顶：`workspace/pinSession`。失败（已归档/会话不存在）原样提示。
  Future<void> _pin(BuildContext context, SessionInfo s) async {
    final err = await widget.client.pinSession(s.id);
    if (!context.mounted) return;
    if (err != null) {
      ScaffoldMessenger.maybeOf(context)
          ?.showSnackBar(SnackBar(content: Text('置顶失败: $err')));
    }
  }

  /// 取消置顶：`workspace/unpinSession`（内核侧幂等，重复点也安全）。
  Future<void> _unpin(BuildContext context, SessionInfo s) async {
    final err = await widget.client.unpinSession(s.id);
    if (!context.mounted) return;
    if (err != null) {
      ScaffoldMessenger.maybeOf(context)
          ?.showSnackBar(SnackBar(content: Text('取消置顶失败: $err')));
    }
  }

  /// 归档 + 「撤销」（原版 `toast.archived` + `toast.archivedUndo`）。
  Future<void> _archive(BuildContext context, SessionInfo s) async {
    final err = await widget.client.archiveSession(s.id);
    if (!context.mounted) return;
    if (err != null) {
      ScaffoldMessenger.maybeOf(context)
          ?.showSnackBar(SnackBar(content: Text('归档失败: $err')));
      return;
    }
    final messenger = ScaffoldMessenger.maybeOf(context);
    messenger?.showSnackBar(
      SnackBar(
        content: const Text('会话已归档，可撤销'),
        action: SnackBarAction(
          label: '撤销',
          onPressed: () {
            widget.client.unarchiveSession(s.id);
          },
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final pal = DshPalette.of(context);
    final c = widget.client;
    // 宽度由外层 SlidingSidebar 按 min(280, 视口宽 - 48) 决定，这里不再自己算。

    // 容器不再用 Drawer：侧栏现在由 SlidingSidebar 承载（自己持有动画，
    // 内容才能跟着进度虚化划出）。这里只提供面板内容本身，宽度由外层决定。
    return ColoredBox(
      color: pal.bgBase,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _header(context, pal, c),
          Divider(height: 0.5, thickness: 0.5, color: pal.borderL2),
          Expanded(child: _body(context, pal, c)),
          Divider(height: 0.5, thickness: 0.5, color: pal.borderL2),
          // 面板导航：原版侧栏这里是「面板列表」（插件 / 定时任务 / 文件…），
          // **没有**模型选择器 —— 模型属于输入卡控件行。
          _panelNav(context, pal, c),
        ],
      ),
    );
  }

  // ------------------------------------------------------------------ 页头

  /// 页头：标题 + 28×28 搜索 / 新建 / 刷新；展开搜索时换成 32 高搜索框
  /// （原版 `WorkspaceBrowser.module.css:66-79` 的 `sectionHeader`、
  /// `200-209` 的 `searchExpanded`）。
  Widget _header(BuildContext context, DshPalette pal, DshClient c) {
    if (_searchOpen) {
      return Padding(
        padding: const EdgeInsets.fromLTRB(9, 6, 8, 6),
        child: Container(
          height: 32,
          padding: const EdgeInsets.only(left: 4, right: 0),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(DshRadius.md),
            border: Border.all(color: pal.borderL4, width: 0.5),
          ),
          child: Row(
            children: [
              SizedBox(
                width: 28,
                height: 32,
                child: Center(
                  child: Icon(Icons.search, size: 14, color: pal.labelTertiary),
                ),
              ),
              const SizedBox(width: 2),
              Expanded(
                child: TextField(
                  controller: _search,
                  autofocus: true,
                  onChanged: _onQueryChanged,
                  style: TextStyle(
                    fontSize: 13,
                    height: 18 / 13,
                    color: pal.labelPrimary,
                  ),
                  cursorColor: pal.businessPrimary,
                  decoration: InputDecoration(
                    isDense: true,
                    border: InputBorder.none,
                    hintText: '搜索会话名称',
                    hintStyle: TextStyle(
                      fontSize: 13,
                      height: 18 / 13,
                      color: pal.labelTertiary,
                    ),
                  ),
                ),
              ),
              _iconBox(
                pal,
                width: 28,
                height: 28,
                tooltip: '清除搜索',
                child: Icon(Icons.close, size: 14, color: pal.labelSecondary),
                onTap: _closeSearch,
              ),
            ],
          ),
        ),
      );
    }
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 10, 6, 6),
      child: Row(
        children: [
          Text(
            '会话',
            style: DshText.body.copyWith(
              fontWeight: FontWeight.w500,
              color: pal.labelPrimary,
            ),
          ),
          const Spacer(),
          _iconBox(
            pal,
            width: 28,
            height: 28,
            tooltip: '搜索会话',
            child: Icon(Icons.search, size: 14, color: pal.labelSecondary),
            onTap: () => setState(() => _searchOpen = true),
          ),
          Pressable(
            child: IconButton(
              visualDensity: VisualDensity.compact,
              iconSize: 18,
              tooltip: '新建会话',
              icon: Icon(Icons.add, color: pal.labelSecondary),
              onPressed: () async {
                final err = await c.newSession();
                if (!context.mounted) return;
                if (err != null) {
                  ScaffoldMessenger.of(context)
                      .showSnackBar(SnackBar(content: Text('新建失败: $err')));
                } else {
                  closeSlidingSidebar(context);
                }
              },
            ),
          ),
          Pressable(
            child: IconButton(
              visualDensity: VisualDensity.compact,
              iconSize: 18,
              tooltip: '刷新',
              icon: Icon(Icons.refresh, color: pal.labelSecondary),
              onPressed: () => c.refreshSessions(),
            ),
          ),
        ],
      ),
    );
  }

  /// 一个可点的图标盒子（原版 `iconButton` 28×28、圆角 sm）。
  Widget _iconBox(
    DshPalette pal, {
    required double width,
    required double height,
    required String tooltip,
    required Widget child,
    required VoidCallback onTap,
  }) {
    return Tooltip(
      message: tooltip,
      child: Pressable(
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: onTap,
          child: Container(
            width: width,
            height: height,
            alignment: Alignment.center,
            child: child,
          ),
        ),
      ),
    );
  }

  // ------------------------------------------------------------------ 主体

  Widget _body(BuildContext context, DshPalette pal, DshClient c) {
    // 搜索态：结果行取代会话列表（原版 `searchTree`）。
    if (_query.isNotEmpty) return _searchResults(context, pal, c);
    // 显隐规则在 [DshClient.visibleSessions] 里（照原版 sessionVisible）：
    // 空白会话只有当前那一个可见，其余全部不显示。
    // 排序用 [DshClient.orderedVisibleSessions]：**置顶段排最前**（组内按置顶顺序），
    // 其余照 updatedAt 倒序 —— 与原版的置顶分组等价，只是这里不分隔线渲染。
    final rows = c.orderedVisibleSessions;
    if (c.sessionsLoading && rows.isEmpty) {
      return Center(
        child: SizedBox(
          width: 18,
          height: 18,
          child: CircularProgressIndicator(
            strokeWidth: 1.6,
            color: pal.labelTertiary,
          ),
        ),
      );
    }
    if (rows.isEmpty) {
      return Center(
        child: Text(
          '还没有会话',
          style: DshText.secondary.copyWith(color: pal.labelTertiary),
        ),
      );
    }
    final now = DateTime.now().millisecondsSinceEpoch;
    return ListView.builder(
      padding: const EdgeInsets.symmetric(vertical: 6),
      itemCount: rows.length,
      itemBuilder: (context, i) {
        final s = rows[i];
        return _row(
          context,
          pal,
          c,
          s,
          selected: s.id == c.sessionId,
          now: now,
        );
      },
    );
  }

  /// 搜索结果列表：行 min-height 48、圆角 16
  /// （`Rows.module.css:32-48`），标题 14/20、次行 12/17（`66-108`）。
  Widget _searchResults(BuildContext context, DshPalette pal, DshClient c) {
    return ListView(
      padding: const EdgeInsets.symmetric(vertical: 6),
      children: [
        if (_searching && _results.isEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            child: Text(
              '正在搜索会话历史…',
              style: TextStyle(
                fontSize: 12,
                height: 18 / 12,
                color: pal.labelTertiary,
              ),
            ),
          ),
        if (!_searching && _results.isEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            child: Text(
              // available:false 表示后端没做搜索（不是「没搜到」），别让用户以为真的没匹配。
              _searchAvailable ? '无匹配会话' : '当前内核不支持会话搜索',
              style: TextStyle(
                fontSize: 13,
                height: 20 / 13,
                color: pal.labelTertiary,
              ),
            ),
          ),
        for (final hit in _results)
          _searchRow(context, pal, c, hit,
              selected: hit.sessionId == c.sessionId),
        if (_results.isNotEmpty && _hasMore)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            child: Text(
              // 原版文案 `search.hasMore`（`locales.ts:52`）：20 是内核上限。
              '仅显示前 20 条结果，请缩小搜索范围。',
              style: TextStyle(
                fontSize: 12,
                height: 18 / 12,
                color: pal.labelTertiary,
              ),
            ),
          ),
      ],
    );
  }

  /// 一行会话（32 高）。
  Widget _row(
    BuildContext context,
    DshPalette pal,
    DshClient c,
    SessionInfo s, {
    required bool selected,
    required int now,
  }) {
    // 行首 16×20 槽的占用者（原版 SessionScheduleMark.tsx:40-58 + 行自身状态）：
    // 运行中 / 审批等更高优先级状态先占同一个槽，行空闲且有 active 任务才让给时钟。
    final ({bool hasActive, List<ScheduleRecordView> records}) facts =
        scheduleSessionFacts(
      _scheduleCatalog,
      s.id,
      settled: _scheduleSettled,
    );
    final SessionLeadingSlot leading = scheduleLeadingSlot(
      settled: _scheduleSettled,
      catalog: _scheduleCatalog,
      sessionId: s.id,
      running: s.running,
      // busy 在本端只有 running 这一种信号：SessionInfo 没有审批 / 未读字段
      // （models.dart 冻结，见报告「阻塞」）。
      busy: false,
    );
    return _SessionTile(
      pal: pal,
      session: s,
      selected: selected,
      leading: leading,
      scheduleCount: facts.records.length,
      // 原版空白行不渲染尾部时间与行尾动作
      // （`ui-workspace/src/client/rows/Rows.tsx:639-667`：
      // `:641-652` 的 `{!row.blank && <span className={css.rowResting}>…}` 与
      // `:656-667` 的 `{!row.blank && <span className={css.rowActions}>…}`）—— 空白会话
      // 还没有第一条 prompt，既无时间也无「重命名/归档」这类针对既有内容
      // 的动作。非空白行照旧。
      timeLabel: s.blank ? '' : _timeLabel(s.updatedAt, now),
      onTap: () async {
        if (s.id == c.sessionId) {
          closeSlidingSidebar(context);
          return;
        }
        final err = await c.switchSession(s.id);
        if (!context.mounted) return;
        if (err != null) {
          ScaffoldMessenger.of(context)
              .showSnackBar(SnackBar(content: Text('切换失败: $err')));
        } else {
          closeSlidingSidebar(context);
        }
      },
      actions: s.blank ? const <_RowAction>[] : _rowActions(context, pal, s),
    );
  }

  /// 搜索结果的一行（min-height 48）。
  Widget _searchRow(
    BuildContext context,
    DshPalette pal,
    DshClient c,
    SearchHit hit, {
    required bool selected,
  }) {
    return _SearchResultTile(
      pal: pal,
      hit: hit,
      selected: selected,
      onTap: () async {
        final err = await c.switchSession(hit.sessionId);
        if (!context.mounted) return;
        if (err != null) {
          ScaffoldMessenger.of(context)
              .showSnackBar(SnackBar(content: Text('打开失败: $err')));
        } else {
          closeSlidingSidebar(context);
        }
      },
    );
  }

  /// 行尾「更多」菜单的动作集合。
  List<_RowAction> _rowActions(
    BuildContext context,
    DshPalette pal,
    SessionInfo s,
  ) {
    return [
      // 置顶/取消置顶放在最前：它是非破坏性的整理动作，且与「更多」菜单里
      // 其它项（分支/搬电脑/归档）性质不同，放前面更符合原版 pinned 的入口位置。
      _RowAction(
        label: widget.client.isPinned(s.id) ? '取消置顶' : '置顶',
        onTap: () => widget.client.isPinned(s.id)
            ? _unpin(context, s)
            : _pin(context, s),
      ),
      _RowAction(label: '重命名', onTap: () => _rename(context, s)),
      _RowAction(label: '复制会话 ID', onTap: () => _copyId(context, s)),
      _RowAction(label: '分支', onTap: () => _fork(context, s)),
      // 「搬到电脑」放在分支之后、归档之前：搬不是破坏性动作，
      // 不该掉进归档那条分隔线下面那个「破坏性动作区」。
      _RowAction(
        label: '搬到电脑',
        enabled: !_importing,
        onTap: () => _importToBridge(context, s),
      ),
      // 分隔线：原版归档项 `separatorBefore`
      // （`ui-workspace/src/client/session-actions/context-menus.tsx:81`），
      // 且用 `state-error-primary` 着色
      // （`ui-workspace/src/client/rows/WorkspaceBrowser.module.css:601-603`）。
      _RowAction(
        label: '归档',
        color: DshColors.error,
        onTap: () => _archive(context, s),
        dividerBefore: true,
      ),
    ];
  }

  /// 相对时间分档，逐条对齐 `ui-primitives/src/relative-time.ts:25-36`：
  /// 刚刚 / N分钟 / N小时 / N天 / N个月 / N年。
  String _timeLabel(int updatedAt, int now) {
    if (updatedAt <= 0) return '';
    const minute = 60000;
    const hour = 3600000;
    const day = 86400000;
    final diff = now - updatedAt;
    if (diff < minute) return '刚刚';
    if (diff < hour) return '${diff ~/ minute}分钟';
    if (diff < day) return '${diff ~/ hour}小时';
    if (diff < 30 * day) return '${diff ~/ day}天';
    if (diff < 365 * day) return '${diff ~/ (30 * day)}个月';
    return '${diff ~/ (365 * day)}年';
  }

  // -------------------------------------------------------------- 面板导航

  /// 侧栏底部的面板导航（插件 / 自动化任务）。
  ///
  /// 原版侧栏底部是面板列表 + 设置入口，模型选择器在输入卡那一行。
  Widget _panelNav(BuildContext context, DshPalette pal, DshClient client) {
    Widget row(IconData icon, String label, VoidCallback onTap) {
      return Pressable(
        child: GestureDetector(
          onTap: onTap,
          behavior: HitTestBehavior.opaque,
          child: Container(
            height: 36,
            padding: const EdgeInsets.symmetric(horizontal: 12),
            child: Row(
              children: [
                Icon(icon, size: 16, color: pal.labelSecondary),
                const SizedBox(width: 8),
                Text(
                  label,
                  style: DshText.body.copyWith(color: pal.labelSecondary),
                ),
              ],
            ),
          ),
        ),
      );
    }

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          row(Icons.extension_outlined, '插件', () {
            closeSlidingSidebar(context);
            Navigator.of(context).push(
              MaterialPageRoute<void>(
                builder: (_) => PluginsPage(client: client),
              ),
            );
          }),
          row(Icons.schedule, '自动化任务', () {
            closeSlidingSidebar(context);
            Navigator.of(context).push(
              MaterialPageRoute<void>(
                builder: (_) => SchedulePage(client: client),
              ),
            );
          }),
          // 设置入口原本只在左侧 rail 的底部齿轮上；rail 撤掉后必须有新的家，
          // 否则设置页在窄屏上就彻底没有入口了。
          row(Icons.settings_outlined, '设置', () {
            closeSlidingSidebar(context);
            Navigator.of(context).push(
              MaterialPageRoute<void>(
                builder: (_) => SettingsPage(client: client),
              ),
            );
          }),
        ],
      ),
    );
  }
}

/// 一个行菜单项。
class _RowAction {
  const _RowAction({
    required this.label,
    required this.onTap,
    this.color,
    this.dividerBefore = false,
    this.enabled = true,
  });

  final String label;
  final VoidCallback onTap;

  /// 文字色；null 走 `label-primary`。
  final Color? color;

  /// 在这一行上方画分隔线。
  final bool dividerBefore;

  /// 是否可点；false 时文字走 `label-tertiary` 且点击无效（既有项默认 true）。
  final bool enabled;
}

/// 一行会话：32 高、行首 16×20 状态槽、尾部时间与「更多」。
class _SessionTile extends StatelessWidget {
  const _SessionTile({
    required this.session,
    required this.selected,
    required this.pal,
    required this.timeLabel,
    required this.onTap,
    required this.actions,
    this.leading = SessionLeadingSlot.none,
    this.scheduleCount = 0,
  });

  final SessionInfo session;
  final bool selected;
  final DshPalette pal;
  final String timeLabel;
  final VoidCallback onTap;
  final List<_RowAction> actions;

  /// 行首槽给谁（原版 SessionScheduleMark.tsx:44-45）。
  final SessionLeadingSlot leading;

  /// 该会话的 active 任务条数（原版 facts.records.length，:56）。
  final int scheduleCount;

  @override
  Widget build(BuildContext context) {
    // Pressable 包在 InkWell 外面：Listener 不吃手势，
    // 所以 InkWell 的水波纹和 onTap 都照旧生效，只是多一层缩放反馈。
    return Pressable(
      scale: 0.97,
      enableHaptic: false,
      child: InkWell(
        onTap: onTap,
        child: AnimatedContainer(
          duration: reduceMotionOf(context)
              ? Duration.zero
              : const Duration(milliseconds: 150),
          curve: Curves.easeOut,
          height: 32,
          padding: const EdgeInsets.only(left: 9, right: 8),
          color: selected ? pal.interactiveHover : Colors.transparent,
          child: Row(
            children: [
              // 状态槽 16×20：running 是 14px 细环，其余在 10 槽里画 6px 点
              // （原版 `StateDot`：10px 布局槽 + 6px 实心核）。行空闲且有
              // active 任务时让给 14px 时钟标记（原版 SessionScheduleMark）。
              if (leading == SessionLeadingSlot.clock)
                SessionScheduleMark(pal: pal, count: scheduleCount)
              else
                _StatusSlot(pal: pal, running: session.running),
              Expanded(
                child: Padding(
                  padding: const EdgeInsets.only(left: 6, right: 12),
                  child: Text(
                    session.label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    // 14/20；选中态**不改字重**（原版只换底色）。
                    style: TextStyle(
                      fontSize: 14,
                      height: 20 / 14,
                      fontWeight: FontWeight.w400,
                      color: pal.labelPrimary,
                    ),
                  ),
                ),
              ),
              if (timeLabel.isNotEmpty)
                Text(
                  timeLabel,
                  style: TextStyle(
                    fontSize: 10,
                    height: 16 / 10,
                    color: pal.labelTertiary,
                  ),
                ),
              // 触屏常显「更多」：24×24 命中区、14px 图标
              // （`Rows.module.css:439-458`，`@media (hover: none)` 常显）。
              // 空白行没有动作（原版整块 rowActions 对 blank 行不渲染，
              // Rows.tsx:750-761），所以这里连按钮一起不画 —— 画一个点开
              // 空菜单的「更多」只会让人以为坏了。
              if (actions.isNotEmpty) _MoreMenu(pal: pal, actions: actions),
            ],
          ),
        ),
      ),
    );
  }
}

/// 行首状态槽：16×20。
class _StatusSlot extends StatelessWidget {
  const _StatusSlot({required this.pal, required this.running});

  final DshPalette pal;
  final bool running;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: 16,
      height: 20,
      child: Center(
        child: running
            // 运行中：14px 细环，颜色 label-tertiary
            // （`StateDot.module.css:37-53`：stroke 2、currentColor）。
            ? SizedBox(
                width: 14,
                height: 14,
                child: CircularProgressIndicator(
                  strokeWidth: 2,
                  color: pal.labelTertiary,
                ),
              )
            // 其它状态：10px 布局槽里画 6px 圆点（原版
            // `StateDot.module.css:1-15` 的 inset 20%）。原版圆点色是
            // `state-idle-primary`，theme.dart 没有这一档；取状态槽自身的
            // 色（`Rows.module.css:139` 的 `label-tertiary`）。
            : SizedBox(
                width: 10,
                height: 10,
                child: Center(
                  child: Container(
                    width: 6,
                    height: 6,
                    decoration: BoxDecoration(
                      color: pal.labelTertiary,
                      shape: BoxShape.circle,
                    ),
                  ),
                ),
              ),
      ),
    );
  }
}

/// 「更多」按钮 + 菜单面板。
///
/// 用 [MenuAnchor] 定位、[DshMenuPanel] 画面板，行自己画：
/// `DshMenuItem` 不支持按行着色，而归档项要 DshColors.error。
class _MoreMenu extends StatefulWidget {
  const _MoreMenu({required this.pal, required this.actions});

  final DshPalette pal;
  final List<_RowAction> actions;

  @override
  State<_MoreMenu> createState() => _MoreMenuState();
}

class _MoreMenuState extends State<_MoreMenu> {
  final MenuController _controller = MenuController();

  @override
  Widget build(BuildContext context) {
    final pal = widget.pal;
    return MenuAnchor(
      controller: _controller,
      style: MenuStyle(
        padding: const WidgetStatePropertyAll(EdgeInsets.zero),
        backgroundColor: WidgetStatePropertyAll(pal.menuSurface),
        elevation: const WidgetStatePropertyAll(0),
        surfaceTintColor: const WidgetStatePropertyAll(Colors.transparent),
        shape: WidgetStatePropertyAll(
          RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(DshMenuStyle.radius),
          ),
        ),
      ),
      menuChildren: [
        DshMenuPanel(
          pal: pal,
          minWidth: 144,
          maxWidth: 360,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              for (final a in widget.actions) ...[
                if (a.dividerBefore)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 4),
                    child: Container(height: 0.5, color: pal.borderL1),
                  ),
                _MenuRow(
                  pal: pal,
                  label: a.label,
                  color: a.color,
                  enabled: a.enabled,
                  onTap: () {
                    _controller.close();
                    if (!a.enabled) return;
                    a.onTap();
                  },
                ),
              ],
            ],
          ),
        ),
      ],
      builder: (context, controller, _) {
        return GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: () {
            if (controller.isOpen) {
              controller.close();
            } else {
              controller.open();
            }
          },
          child: Container(
            width: 24,
            height: 24,
            // 原版 `.sessionRow .rowActions { margin-left: 1px }`
            // （`Rows.module.css:262-264`）。
            margin: const EdgeInsets.only(left: 1),
            alignment: Alignment.center,
            child: Icon(Icons.more_horiz, size: 14, color: pal.labelTertiary),
          ),
        );
      },
    );
  }
}

/// 菜单里的一行：min-height 34、padding 6 8、圆角 12（`Menu.module.css`）。
class _MenuRow extends StatefulWidget {
  const _MenuRow({
    required this.pal,
    required this.label,
    required this.onTap,
    this.color,
    this.enabled = true,
  });

  final DshPalette pal;
  final String label;
  final VoidCallback onTap;
  final Color? color;

  /// 置灰：文字退回 `label-tertiary`，hover 反馈也关掉（默认 true 不改既有行）。
  final bool enabled;

  @override
  State<_MenuRow> createState() => _MenuRowState();
}

class _MenuRowState extends State<_MenuRow> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final pal = widget.pal;
    // 置灰的行：不给 hover 反馈，文字退回 label-tertiary（既有行行为不变）。
    final bool on = widget.enabled;
    final Color textColor = on
        ? (widget.color ?? pal.labelPrimary)
        : pal.labelTertiary;
    return MouseRegion(
      onEnter: (_) => setState(() => _hover = on),
      onExit: (_) => setState(() => _hover = false),
      child: GestureDetector(
        onTap: on ? widget.onTap : null,
        behavior: HitTestBehavior.opaque,
        child: Container(
          constraints: const BoxConstraints(
            minHeight: DshMenuStyle.rowMinHeight,
          ),
          padding: DshMenuStyle.rowPadding,
          decoration: BoxDecoration(
            color: _hover ? pal.interactiveHover : Colors.transparent,
            borderRadius: BorderRadius.circular(DshMenuStyle.rowRadius),
          ),
          child: Text(
            widget.label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 13,
              height: 20 / 13,
              color: textColor,
            ),
          ),
        ),
      ),
    );
  }
}

/// 搜索结果的一行：min-height 48、圆角 16，标题 14/20、次行 12/17。
class _SearchResultTile extends StatelessWidget {
  const _SearchResultTile({
    required this.hit,
    required this.selected,
    required this.pal,
    required this.onTap,
  });

  final SearchHit hit;
  final bool selected;
  final DshPalette pal;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    // 次行：P1 之后优先渲染**命中片段**（带高亮）；老内核不给 snippet 时
    // 退回改动前的「工作区分段」，行为与以前一致。
    final snippet = hit.hasSnippet ? hit.snippet! : null;
    final path = hit.session.cwd ?? '';
    final parts = path.split(RegExp(r'[\\/]')).where((p) => p.isNotEmpty);
    final workspace = parts.isEmpty ? '未分组' : parts.last;
    return Pressable(
      scale: 0.98,
      enableHaptic: false,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: Container(
          constraints: const BoxConstraints(minHeight: 48),
          padding: const EdgeInsets.only(left: 9, right: 8, top: 4, bottom: 4),
          decoration: BoxDecoration(
            color: selected ? pal.interactiveHover : Colors.transparent,
            borderRadius: BorderRadius.circular(DshRadius.lg),
          ),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  SizedBox(
                    width: 16,
                    height: 20,
                    child: Center(
                      child: hit.session.running
                          ? SizedBox(
                              width: 14,
                              height: 14,
                              child: CircularProgressIndicator(
                                strokeWidth: 2,
                                color: pal.labelTertiary,
                              ),
                            )
                          : const SizedBox.shrink(),
                    ),
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      hit.displayLabel,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 14,
                        height: 20 / 14,
                        color: pal.labelPrimary,
                      ),
                    ),
                  ),
                ],
              ),
              Padding(
                padding: const EdgeInsets.only(left: 22, top: 1),
                child: snippet != null
                    ? Text.rich(
                        _highlightedSpan(snippet, hit.highlights, pal),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 12,
                          height: 17 / 12,
                          color: pal.labelTertiary,
                        ),
                      )
                    : Text(
                        workspace,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 12,
                          height: 17 / 12,
                          color: pal.labelTertiary,
                        ),
                      ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 把片段按高亮区间切成富文本：命中段用主色+半粗，其余用默认次色。
///
/// 区间是**相对 snippet 的 UTF-16 半开区间** `[start,end)`，正好对应 Dart
/// `String` 的码元索引，不需要码点换算。越界区间在这里再夹一次 —— 内核
/// 与客户端版本不一致时也不能因为一次越界 substring 让整个抽屉崩掉。
TextSpan _highlightedSpan(
  String snippet,
  List<SearchHighlight> highlights,
  DshPalette pal,
) {
  final len = snippet.length;
  if (highlights.isEmpty) return TextSpan(text: snippet);
  final children = <TextSpan>[];
  var cursor = 0;
  for (final h in highlights) {
    final start = h.start < 0 ? 0 : (h.start > len ? len : h.start);
    final end = h.end < 0 ? 0 : (h.end > len ? len : h.end);
    if (start >= end || start < cursor) continue;
    if (start > cursor) {
      children.add(TextSpan(text: snippet.substring(cursor, start)));
    }
    children.add(
      TextSpan(
        text: snippet.substring(start, end),
        style: TextStyle(
          color: pal.labelPrimary,
          fontWeight: FontWeight.w600,
        ),
      ),
    );
    cursor = end;
  }
  if (cursor < len) children.add(TextSpan(text: snippet.substring(cursor)));
  return TextSpan(children: children);
}

/// 重命名对话框：标题「重命名会话」，44 高输入框（0.5 描边、圆角 16、
/// `padding: 7 14`、14/22），空值禁用提交。
class _RenameDialog extends StatefulWidget {
  const _RenameDialog({required this.initialTitle, required this.pal});

  /// 初始草稿：原版用请求里带的当前标题（`RenameSession.tsx:39`）。
  final String initialTitle;
  final DshPalette pal;

  @override
  State<_RenameDialog> createState() => _RenameDialogState();
}

class _RenameDialogState extends State<_RenameDialog> {
  late final TextEditingController _controller = TextEditingController(
    text: widget.initialTitle,
  );

  @override
  void initState() {
    super.initState();
    _controller.addListener(_onText);
  }

  @override
  void dispose() {
    _controller.removeListener(_onText);
    _controller.dispose();
    super.dispose();
  }

  void _onText() => setState(() {});

  bool get _canSubmit => _controller.text.trim().isNotEmpty;

  @override
  Widget build(BuildContext context) {
    final pal = widget.pal;
    return Dialog(
      backgroundColor: pal.bgBase,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(DshRadius.lg),
      ),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              '重命名会话',
              style: TextStyle(
                fontSize: 15,
                height: 22 / 15,
                fontWeight: FontWeight.w600,
                color: pal.labelPrimary,
              ),
            ),
            const SizedBox(height: 12),
            Container(
              height: 44,
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 7),
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(DshRadius.lg),
                border: Border.all(color: pal.borderL4, width: 0.5),
              ),
              child: TextField(
                controller: _controller,
                autofocus: true,
                textInputAction: TextInputAction.done,
                onSubmitted: (_) {
                  if (_canSubmit) {
                    Navigator.of(context).pop(_controller.text.trim());
                  }
                },
                cursorColor: pal.businessPrimary,
                style: TextStyle(
                  fontSize: 14,
                  height: 22 / 14,
                  color: pal.labelPrimary,
                ),
                decoration: const InputDecoration(
                  isDense: true,
                  border: InputBorder.none,
                ),
              ),
            ),
            const SizedBox(height: 12),
            Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                TextButton(
                  onPressed: () => Navigator.of(context).pop(),
                  child: Text(
                    '取消',
                    style: TextStyle(color: pal.labelSecondary),
                  ),
                ),
                TextButton(
                  onPressed: _canSubmit
                      ? () => Navigator.of(context).pop(_controller.text.trim())
                      : null,
                  child: Text(
                    '重命名',
                    style: TextStyle(
                      color: _canSubmit
                          ? pal.businessPrimary
                          : pal.labelTertiary,
                    ),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}