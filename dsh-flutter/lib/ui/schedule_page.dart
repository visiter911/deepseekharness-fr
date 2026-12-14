import 'package:material_ui/material_ui.dart';

import '../dsh/client.dart';
import '../dsh/icons.dart';
import '../dsh/models.dart';
import '../dsh/theme.dart';
import 'menu.dart';
import 'motion.dart';
import 'task_detail_page.dart';

/// 自动化任务页。
///
/// 数据面全部走契约 docs/SETTINGS-SCHEDULE-CONTRACT.md 第 3 节：
///   * schedule/catalog（扁平 args）拿全量任务，读不到数组再退回 schedule/list；
///   * schedule/create 的 timing 走第 3.2 节的形状，本实现只用
///     after / every / daily / weekly / at（cron、rrule 内核明确拒绝）；
///   * schedule/edit 做删除 / 暂停 / 恢复，成功后重拉目录。
///
/// 命名口径：顶层是 camelCase（expectedUpdatedAt），
/// 只有 timing 内部是 snake_case（after_seconds / every_seconds）。
///
/// 版式对齐原版 ui-schedule/src/client/TaskManagerPage：
///   * 页头 h1 20/28/500 且 padding-top 28（CSS 57-87 行）；
///   * 右上「+」32x32（CSS 98-105 行）；
///   * 过滤 chip 高 28、padding 0 10、圆角 sm、14/22，默认选中「启用」
///     （CSS 164-190 行，TSX 228-242 行）；
///   * 搜索框高 36、圆角 md、0.5px border-l3、前置 14px 图标、
///     有值时右侧 28x28 清除键（CSS 196-287 行）。
class SchedulePage extends StatefulWidget {
  const SchedulePage({super.key, required this.client});

  final DshClient client;

  @override
  State<SchedulePage> createState() => _SchedulePageState();
}

/// 支持的五种 timing，顺序即菜单顺序。
const _kinds = <String>['after', 'every', 'daily', 'weekly', 'at'];

const _kindLabels = <String, String>{
  'after': 'N 秒后',
  'every': '每 N 秒',
  'daily': '每天 HH:MM',
  'weekly': '每周 HH:MM',
  'at': '指定时刻',
};

/// 状态过滤项（原版 statusFilter 的四档，TSX 230 行）；默认 active。
enum _StatusFilter { active, paused, ended, all }

const Map<_StatusFilter, String> _filterLabels = <_StatusFilter, String>{
  _StatusFilter.active: '启用',
  _StatusFilter.paused: '已暂停',
  _StatusFilter.ended: '已结束',
  _StatusFilter.all: '全部',
};

/// 把 rpc 抛出的 Bad state: rpc xxx: ... 前缀去掉，只留人能读的部分。
String _describeError(Object error) {
  var text = error.toString();
  const prefix = 'Bad state: ';
  if (text.startsWith(prefix)) text = text.substring(prefix.length);
  return text;
}

String _two(int value) => value.toString().padLeft(2, '0');

class _SchedulePageState extends State<SchedulePage> {
  List<Map<String, dynamic>> _items = const [];
  bool _loading = true;
  String? _error;

  /// 默认「启用」：原版 statusFilter 初值就是 active（TaskManagerPage.tsx 230 行）。
  _StatusFilter _filter = _StatusFilter.active;

  final TextEditingController _search = TextEditingController();
  String _query = '';

  @override
  void initState() {
    super.initState();
    _reload();
  }

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  /// 拉全量任务。
  ///
  /// 契约里 schedule/catalog 的 value 是裸数组，而 [DshClient.rpc] 只返回
  /// Map（数组会被 asMap 折成空对象），所以先按契约打 catalog，拿不到数组
  /// 就回落到 schedule/list 的 {items:[...]} —— 两者条目形状一致。
  Future<List<Map<String, dynamic>>> _fetchAll() async {
    final catalog = await widget.client.rpc('schedule/catalog', const {});
    final direct = catalog['items'];
    if (direct is List) {
      return direct.map(asMap).where((e) => e.isNotEmpty).toList();
    }
    final page = await widget.client.rpc('schedule/list', const {'limit': 500});
    return (page['items'] as List? ?? const [])
        .map(asMap)
        .where((e) => e.isNotEmpty)
        .toList();
  }

  Future<void> _reload() async {
    if (mounted) {
      setState(() {
        _loading = true;
        _error = null;
      });
    }
    try {
      final items = await _fetchAll();
      // 与内核第 3.3 节的排序一致：active 优先，其次 scheduledAt 升序。
      items.sort((a, b) {
        final ra = a['status'] == 'active' ? 0 : 1;
        final rb = b['status'] == 'active' ? 0 : 1;
        if (ra != rb) return ra - rb;
        return _scheduledMs(a).compareTo(_scheduledMs(b));
      });
      if (!mounted) return;
      setState(() {
        _items = items;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = _describeError(e);
        _loading = false;
      });
    }
  }

  int _scheduledMs(Map<String, dynamic> item) {
    final raw = item['scheduledAt'];
    if (raw is! String) return 0;
    return DateTime.tryParse(raw)?.millisecondsSinceEpoch ?? 0;
  }

  /// 删除 / 暂停 / 恢复：统一走 schedule/edit。
  Future<void> _edit(Map<String, dynamic> item, String action, {bool? active}) async {
    final args = <String, dynamic>{
      'id': item['id'] ?? '',
      'action': action,
      // CAS 基线：顶层 camelCase，内核按 ISO 字符串逐字比较。
      'expectedUpdatedAt': item['updatedAt'] ?? '',
    };
    if (active != null) args['active'] = active;
    try {
      final value = await widget.client.rpc('schedule/edit', args);
      // 不存在的任务不是 RemoteError，而是值里的 code（契约第 3.6 节）。
      final code = value['code'];
      if (code != null) throw StateError('$code');
      await _reload();
    } catch (e) {
      _toast('操作失败: ${_describeError(e)}');
    }
  }

  void _toast(String message) {
    if (!mounted) return;
    // 页面可能被嵌在没有 Scaffold 的容器里，拿不到 messenger 就静默跳过。
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
      SnackBar(content: Text(message)),
    );
  }

  Future<void> _openCreate() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (_) => _NewScheduleDialog(client: widget.client),
    );
    if (ok == true) await _reload();
  }

  /// 点行打开详情页；详情里删了任务就回来重拉目录。
  Future<void> _openDetail(Map<String, dynamic> item) async {
    final changed = await Navigator.of(context).push<bool>(
      MaterialPageRoute<bool>(
        builder: (_) => TaskDetailPage(
          client: widget.client,
          taskId: item['id'] as String? ?? '',
        ),
      ),
    );
    if (changed == true) await _reload();
  }

  /// 当前过滤 + 搜索后的行（原版 rows 按 statusFilter 与 search 收窄）。
  List<Map<String, dynamic>> get _rows {
    final query = _query.trim().toLowerCase();
    return _items.where((item) {
      final status = item['status'] as String? ?? 'active';
      final byStatus = switch (_filter) {
        _StatusFilter.active => status == 'active',
        _StatusFilter.paused => status == 'paused',
        _StatusFilter.ended => status == 'ended',
        _StatusFilter.all => true,
      };
      if (!byStatus) return false;
      if (query.isEmpty) return true;
      final title = (item['title'] as String? ?? '').toLowerCase();
      final prompt = (item['prompt'] as String? ?? '').toLowerCase();
      return title.contains(query) || prompt.contains(query);
    }).toList();
  }

  @override
  Widget build(BuildContext context) {
    final pal = DshPalette.of(context);
    // 必须自带 Scaffold：这是一个独立路由页，外层没有 Material 承载。
    return Scaffold(
      backgroundColor: pal.bgBase,
      body: SafeArea(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _header(pal),
            _filterRow(pal),
            _searchField(pal),
            Expanded(child: _body(pal)),
          ],
        ),
      ),
    );
  }

  // ------------------------------------------------------------------ 页头

  /// 页头：padding-top 28 + 标题 20/28/500 + 右上「+」32x32
  /// （原版 pageHeading，CSS 57-87 行；creationActions，CSS 98-105 行）。
  Widget _header(DshPalette pal) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 28, 16, 0),
      child: Row(
        children: [
          // 返回箭头：与设置页/插件页保持同一套顶栏样式（原版是内嵌面板，无此钮）。
          Pressable(
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: () => Navigator.of(context).maybePop(),
              child: Container(
                width: 32,
                height: 32,
                alignment: Alignment.center,
                child: Icon(
                  Icons.arrow_back,
                  size: 18,
                  color: pal.labelPrimary,
                ),
              ),
            ),
          ),
          const SizedBox(width: 4),
          Expanded(
            child: Text(
              '自动化任务',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              // 原版 pageHeading h1：20px/28px/500（CSS 79-87 行）。
              style: TextStyle(
                fontSize: 20,
                height: 28 / 20,
                fontWeight: FontWeight.w500,
                color: pal.labelPrimary,
              ),
            ),
          ),
          // 右上「+」：新建任务。命中区 32x32，够手指点。
          Pressable(
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: _openCreate,
              child: Container(
                width: 32,
                height: 32,
                alignment: Alignment.center,
                child: DshIcon(
                  path: DshIcons.plus,
                  viewBox: DshIcons.plusVb,
                  size: 16,
                  color: pal.labelPrimary,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  // -------------------------------------------------------------- 过滤 chip

  /// 四个过滤 chip：高 28、padding 0 10、圆角 sm、14/22；
  /// 选中底色 interactiveHover + 字 labelPrimary，未选中字 labelSecondary
  /// （原版 filterTab / filterTabActive，CSS 164-190 行）。
  Widget _filterRow(DshPalette pal) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
      child: Wrap(
        spacing: 12,
        runSpacing: 8,
        children: [
          for (final value in _StatusFilter.values)
            Pressable(
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: () => setState(() => _filter = value),
                child: Container(
                  height: 28,
                  padding: const EdgeInsets.symmetric(horizontal: 10),
                  // 不能给 Container 传 `alignment`：那会让它在 Wrap 里
                  // 撑满可用宽度，四个 chip 会竖着排成四条满宽块（踩过）。
                  // 用 Center(widthFactor: 1) 才能按内容收缩。
                  decoration: BoxDecoration(
                    color: _filter == value
                        ? pal.interactiveHover
                        : Colors.transparent,
                    borderRadius: BorderRadius.circular(DshRadius.sm),
                  ),
                  child: Center(
                    widthFactor: 1,
                    child: Text(
                    _filterLabels[value] ?? '',
                    style: TextStyle(
                      fontSize: 14,
                      height: 22 / 14,
                      color: _filter == value
                          ? pal.labelPrimary
                          : pal.labelSecondary,
                    ),
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }

  // ---------------------------------------------------------------- 搜索框

  /// 搜索框：高 36、圆角 md、0.5px border-l3、前置 14px 搜索图标、
  /// 有值时右侧 28x28 清除键（原版 searchField / searchClear，CSS 214-287 行）。
  Widget _searchField(DshPalette pal) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
      child: Container(
        height: 36,
        padding: const EdgeInsets.symmetric(horizontal: 10),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(DshRadius.md),
          border: Border.all(color: pal.borderL3, width: 0.5),
        ),
        child: Row(
          children: [
            DshIcon(
              path: DshIcons.search,
              viewBox: DshIcons.searchVb,
              size: 14,
              color: pal.labelTertiary,
            ),
            const SizedBox(width: 8),
            Expanded(
              child: TextField(
                controller: _search,
                onChanged: (v) => setState(() => _query = v),
                style: TextStyle(
                  fontSize: 14,
                  height: 22 / 14,
                  color: pal.labelPrimary,
                ),
                decoration: InputDecoration(
                  isDense: true,
                  border: InputBorder.none,
                  hintText: '搜索自动化任务',
                  hintStyle: TextStyle(
                    fontSize: 14,
                    height: 22 / 14,
                    color: pal.labelTertiary,
                  ),
                ),
              ),
            ),
            if (_query.isNotEmpty)
              Pressable(
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: () {
                    _search.clear();
                    setState(() => _query = '');
                  },
                  child: Container(
                    width: 28,
                    height: 28,
                    alignment: Alignment.center,
                    child: DshIcon(
                      path: DshIcons.close,
                      viewBox: DshIcons.closeVb,
                      size: 14,
                      color: pal.labelTertiary,
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }

  // ------------------------------------------------------------------ 主体

  Widget _body(DshPalette pal) {
    if (_loading) {
      return Center(
        child: SizedBox(
          width: 20,
          height: 20,
          child: CircularProgressIndicator(
            strokeWidth: 2,
            color: pal.businessPrimary,
          ),
        ),
      );
    }
    final error = _error;
    if (error != null) {
      return _hint(
        pal,
        text: '加载失败\n$error',
        button: '重试',
        onPressed: _reload,
      );
    }
    final rows = _rows;
    if (rows.isEmpty) {
      return _hint(
        pal,
        text: _items.isEmpty ? '还没有自动化任务' : '没有匹配的自动化任务',
        button: '新建',
        onPressed: _openCreate,
      );
    }
    return ListView.builder(
      // 与原版 listRows 的 2px 行距一致（CSS 298-305 行）。
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
      itemCount: rows.length,
      itemBuilder: (context, i) => Padding(
        padding: const EdgeInsets.only(bottom: 2),
        child: _row(pal, rows[i]),
      ),
    );
  }

  /// 空态 / 错误态共用的居中提示 + 按钮。
  Widget _hint(
    DshPalette pal, {
    required String text,
    required String button,
    required VoidCallback onPressed,
  }) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              text,
              textAlign: TextAlign.center,
              style: DshText.body.copyWith(color: pal.labelSecondary),
            ),
            const SizedBox(height: 12),
            Pressable(
              child: GestureDetector(
                onTap: onPressed,
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 7),
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(DshRadius.sm),
                    border: Border.all(color: pal.borderL2, width: 0.5),
                  ),
                  child: Text(
                    button,
                    style: DshText.secondary.copyWith(
                      color: pal.businessPrimary,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  // ---------------------------------------------------------------- 任务行

  Widget _row(DshPalette pal, Map<String, dynamic> item) {
    final status = item['status'] as String? ?? 'active';
    return DshMenuAnchor(
      pal: pal,
      maxWidth: 220,
      items: [
        if (status == 'active')
          DshMenuEntry(
            label: '暂停',
            selected: false,
            onTap: () => _edit(item, 'update', active: false),
          ),
        if (status == 'paused')
          DshMenuEntry(
            label: '恢复',
            selected: false,
            onTap: () => _edit(item, 'update', active: true),
          ),
        DshMenuEntry(
          label: '删除',
          selected: false,
          dividerBefore: true,
          onTap: () => _edit(item, 'delete'),
        ),
      ],
      // 菜单由长按唤起（快捷入口），单击进详情页。
      child: Builder(
        builder: (ctx) => GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: () => _openDetail(item),
          onLongPress: () => MenuController.maybeOf(ctx)?.open(),
          child: _rowBody(pal, item, status),
        ),
      ),
    );
  }

  /// 行本体：padding 8、gap 12、圆角 lg；左 16x20 时钟图标；标题 14/23/500；
  /// 摘要 13/21 tertiary（原版 row / rowGlyph / rowTitle / rowSummary，
  /// CSS 309-374 行）。
  Widget _rowBody(DshPalette pal, Map<String, dynamic> item, String status) {
    final title = item['title'] as String? ?? '';
    final summaryStyle = TextStyle(
      fontSize: 13,
      height: 21 / 13,
      color: pal.labelTertiary,
    );
    return Container(
      padding: const EdgeInsets.all(8),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(DshRadius.lg),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // rowGlyph：16x20 的时钟，margin-top 2 让它与标题行对齐（CSS 328-334 行）。
          Padding(
            padding: const EdgeInsets.only(top: 2),
            child: SizedBox(
              width: 16,
              height: 20,
              child: Icon(
                Icons.schedule,
                size: 16,
                color: pal.labelTertiary,
              ),
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  // rowTitle：500 重、23px 行高、单行省略（CSS 345-351 行）。
                  style: TextStyle(
                    fontSize: 14,
                    height: 23 / 14,
                    fontWeight: FontWeight.w500,
                    color: pal.labelPrimary,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  _summary(item, status),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: summaryStyle,
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  /// 摘要行：非 active 先写状态词，再写频率，active 末尾补下次时间；
  /// 各段用「 · 」连接（原版 metadata 的 ::before content，CSS 364-374 行；
  /// TSX 323-333 行）。
  String _summary(Map<String, dynamic> item, String status) {
    final parts = <String>[
      if (status != 'active') scheduleStatusLabel(status),
      scheduleFrequencyLabel(item),
    ];
    if (status == 'active') {
      final next = scheduleNextLabel(item);
      if (next != null) parts.add(next);
    }
    return parts.join(' · ');
  }
}

/// 新建任务对话框。
///
/// 只传 title / prompt / timing：target 不传，内核按契约默认新开会话（第 3.2 节）。
class _NewScheduleDialog extends StatefulWidget {
  const _NewScheduleDialog({required this.client});

  final DshClient client;

  @override
  State<_NewScheduleDialog> createState() => _NewScheduleDialogState();
}

class _NewScheduleDialogState extends State<_NewScheduleDialog> {
  late final TextEditingController _title;
  late final TextEditingController _prompt;
  late final TextEditingController _seconds;
  late final TextEditingController _time;
  late final TextEditingController _zone;
  late final TextEditingController _at;

  String _kind = 'after';
  final Set<int> _weekdays = <int>{1};
  bool _busy = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _title = TextEditingController();
    _prompt = TextEditingController();
    _seconds = TextEditingController(text: '60');
    _time = TextEditingController(text: '09:00');
    _zone = TextEditingController(text: 'Asia/Shanghai');
    _at = TextEditingController(text: _isoHourLater());
  }

  @override
  void dispose() {
    _title.dispose();
    _prompt.dispose();
    _seconds.dispose();
    _time.dispose();
    _zone.dispose();
    _at.dispose();
    super.dispose();
  }

  /// 默认「一小时后」的 RFC3339 UTC 串，省得用户自己算。
  String _isoHourLater() {
    final t = DateTime.now().toUtc().add(const Duration(hours: 1));
    return '${t.year}-${_two(t.month)}-${_two(t.day)}T'
        '${_two(t.hour)}:${_two(t.minute)}:00Z';
  }

  bool _clockOk(String text) =>
      RegExp(r'^([01]\d|2[0-3]):[0-5]\d$').hasMatch(text);

  /// 组装第 3.2 节的 timing；非法时置错误并返回 null。
  Map<String, dynamic>? _timing() {
    final zone = _zone.text.trim();
    final time = _time.text.trim();
    switch (_kind) {
      case 'after':
      case 'every':
        final seconds = int.tryParse(_seconds.text.trim());
        if (seconds == null || seconds <= 0) {
          setState(() => _error = '秒数必须是正整数');
          return null;
        }
        return _kind == 'after'
            ? {'kind': 'after', 'after_seconds': seconds}
            : {'kind': 'every', 'every_seconds': seconds};
      case 'daily':
        if (!_clockOk(time)) {
          setState(() => _error = '时间格式应为 HH:MM');
          return null;
        }
        return {
          'kind': 'daily',
          'daily': {'time': time, 'timeZone': zone},
        };
      case 'weekly':
        if (!_clockOk(time)) {
          setState(() => _error = '时间格式应为 HH:MM');
          return null;
        }
        if (_weekdays.isEmpty) {
          setState(() => _error = '至少选一个星期');
          return null;
        }
        final days = _weekdays.toList()..sort();
        return {
          'kind': 'weekly',
          'weekly': {'time': time, 'timeZone': zone, 'weekdays': days},
        };
      case 'at':
        final at = _at.text.trim();
        if (DateTime.tryParse(at) == null) {
          setState(() => _error = '需要 RFC3339 时间，例如 2026-01-01T09:00:00Z');
          return null;
        }
        return {
          'kind': 'at',
          'at': {'at': at},
        };
    }
    return null;
  }

  Future<void> _submit() async {
    if (_busy) return;
    final title = _title.text.trim();
    final prompt = _prompt.text.trim();
    if (title.isEmpty) {
      setState(() => _error = '标题不能为空');
      return;
    }
    if (prompt.isEmpty) {
      setState(() => _error = '内容不能为空');
      return;
    }
    final timing = _timing();
    if (timing == null) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await widget.client.rpc('schedule/create', {
        'title': title,
        'prompt': prompt,
        'timing': timing,
      });
      if (!mounted) return;
      Navigator.of(context).pop(true);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = _describeError(e);
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final pal = DshPalette.of(context);
    final error = _error;
    return Dialog(
      backgroundColor: pal.bgBase,
      insetPadding: const EdgeInsets.symmetric(horizontal: 20, vertical: 40),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(DshRadius.lg),
      ),
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              '新建自动化任务',
              style: TextStyle(
                fontSize: 15,
                height: 22 / 15,
                fontWeight: FontWeight.w600,
                color: pal.labelPrimary,
              ),
            ),
            const SizedBox(height: 12),
            _label(pal, '标题'),
            _input(pal, controller: _title, hint: '例如：每天早上整理待办', maxLength: 120),
            const SizedBox(height: 10),
            _label(pal, '内容'),
            _input(
              pal,
              controller: _prompt,
              hint: '到点后发给会话的提示词',
              maxLines: 3,
            ),
            const SizedBox(height: 10),
            _label(pal, '类型'),
            _kindPicker(pal),
            const SizedBox(height: 10),
            ..._params(pal),
            if (error != null) ...[
              const SizedBox(height: 8),
              Text(
                error,
                style: TextStyle(
                  fontSize: 12,
                  height: 16 / 12,
                  color: DshColors.error,
                ),
              ),
            ],
            const SizedBox(height: 8),
            Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                TextButton(
                  onPressed: _busy ? null : () => Navigator.of(context).pop(false),
                  child: Text(
                    '取消',
                    style: TextStyle(color: pal.labelSecondary),
                  ),
                ),
                TextButton(
                  onPressed: _busy ? null : _submit,
                  child: Text(
                    _busy ? '创建中…' : '创建',
                    style: TextStyle(color: pal.businessPrimary),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _label(DshPalette pal, String text) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 4),
      child: Text(
        text,
        style: TextStyle(
          fontSize: 12,
          height: 16 / 12,
          color: pal.labelSecondary,
        ),
      ),
    );
  }

  /// 与 chat_page 的 _newWorkspace 同款输入框：细描边、圆角 sm、无底色。
  Widget _input(
    DshPalette pal, {
    required TextEditingController controller,
    String? hint,
    int maxLines = 1,
    int? maxLength,
    TextInputType? keyboardType,
  }) {
    return TextField(
      controller: controller,
      maxLines: maxLines,
      maxLength: maxLength,
      keyboardType: keyboardType,
      style: TextStyle(fontSize: 13, height: 20 / 13, color: pal.labelPrimary),
      decoration: InputDecoration(
        isDense: true,
        counterText: '',
        hintText: hint,
        hintStyle: TextStyle(fontSize: 13, color: pal.labelCaption),
        contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(DshRadius.sm),
          borderSide: BorderSide(color: pal.borderL2, width: 0.5),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(DshRadius.sm),
          borderSide: BorderSide(color: pal.businessPrimary, width: 1),
        ),
      ),
    );
  }

  /// 类型选择：复用菜单组件，选中态是尾部对勾（与原版一致）。
  Widget _kindPicker(DshPalette pal) {
    return DshMenuAnchor(
      pal: pal,
      maxWidth: 240,
      items: [
        for (final kind in _kinds)
          DshMenuEntry(
            label: _kindLabels[kind] ?? kind,
            selected: _kind == kind,
            onTap: () => setState(() {
              _kind = kind;
              _error = null;
            }),
          ),
      ],
      child: Container(
        height: 38,
        padding: const EdgeInsets.symmetric(horizontal: 10),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(DshRadius.sm),
          border: Border.all(color: pal.borderL2, width: 0.5),
        ),
        child: Row(
          children: [
            Expanded(
              child: Text(
                _kindLabels[_kind] ?? _kind,
                style: TextStyle(
                  fontSize: 13,
                  height: 20 / 13,
                  color: pal.labelPrimary,
                ),
              ),
            ),
            DshIcon(
              path: DshIcons.chevronDown,
              viewBox: DshIcons.chevronDownVb,
              size: 12,
              color: pal.labelCaption,
            ),
          ],
        ),
      ),
    );
  }

  /// 按类型显示对应的参数输入。
  List<Widget> _params(DshPalette pal) {
    switch (_kind) {
      case 'after':
      case 'every':
        return [
          _label(pal, _kind == 'after' ? '延迟秒数' : '间隔秒数'),
          _input(
            pal,
            controller: _seconds,
            hint: '60',
            keyboardType: TextInputType.number,
          ),
        ];
      case 'daily':
        return _clockFields(pal);
      case 'weekly':
        return [
          ..._clockFields(pal),
          const SizedBox(height: 10),
          _label(pal, '星期'),
          _weekdayPicker(pal),
        ];
      case 'at':
        return [
          _label(pal, '触发时刻（RFC3339，UTC）'),
          _input(pal, controller: _at, hint: '2026-01-01T09:00:00Z'),
        ];
    }
    return const [];
  }

  List<Widget> _clockFields(DshPalette pal) {
    return [
      _label(pal, '时间（HH:MM）'),
      _input(pal, controller: _time, hint: '09:00'),
      const SizedBox(height: 10),
      _label(pal, '时区（IANA）'),
      _input(pal, controller: _zone, hint: 'Asia/Shanghai'),
    ];
  }

  Widget _weekdayPicker(DshPalette pal) {
    return Wrap(
      spacing: 6,
      runSpacing: 6,
      children: [
        for (var day = 1; day <= 7; day++)
          Pressable(
            scale: 0.94,
            child: GestureDetector(
              onTap: () => setState(() {
                if (!_weekdays.remove(day)) _weekdays.add(day);
                _error = null;
              }),
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                decoration: BoxDecoration(
                  color: _weekdays.contains(day)
                      ? pal.businessTertiary
                      : Colors.transparent,
                  borderRadius: BorderRadius.circular(DshRadius.pill),
                  border: Border.all(
                    color: _weekdays.contains(day)
                        ? pal.businessPrimary
                        : pal.borderL2,
                    width: 0.5,
                  ),
                ),
                child: Text(
                  scheduleWeekdayLabels[day - 1],
                  style: TextStyle(
                    fontSize: 12,
                    height: 16 / 12,
                    color: _weekdays.contains(day)
                        ? pal.businessPrimary
                        : pal.labelSecondary,
                  ),
                ),
              ),
            ),
          ),
      ],
    );
  }
}
