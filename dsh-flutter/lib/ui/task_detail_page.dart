import 'package:material_ui/material_ui.dart';

import '../dsh/client.dart';
import '../dsh/models.dart';
import '../dsh/theme.dart';
import 'menu.dart';
import 'motion.dart';
import 'schedule_date_clock_picker.dart';
import 'schedule_editor_state.dart';
import 'schedule_editor_widgets.dart';

/// 自动化任务详情页。
///
/// 对应原版 ui-schedule/src/client/TaskDetail.tsx（304-421）与
/// TaskManagerPage.module.css 的详情栏（505-689）。手机上详情不是一个
/// 47% 宽的右栏，而是一个独立路由页，所以只搬「规则」这一屏的内容：
/// 任务名（readonlyName 20/28/500）、下次运行行（nextRun 13/20 tertiary）、
/// 规则字段、指令原文，以及底部删除按钮。
///
/// 数据面走契约 docs/SETTINGS-SCHEDULE-CONTRACT.md 第 3.5 节：
/// schedule/view({id}) 返回 ScheduleCatalogEntry 或值里的
/// {id, code:'schedule_not_found'}（不是 RemoteError）。
/// 暂停 / 恢复 / 删除走第 3.6 节的 schedule/edit，写成功后就地重拉详情。
class TaskDetailPage extends StatefulWidget {
  const TaskDetailPage({super.key, required this.client, required this.taskId});

  final DshClient client;

  /// 目标任务的 id（`schedule-<uuid>`）。
  final String taskId;

  @override
  State<TaskDetailPage> createState() => _TaskDetailPageState();
}

// -------------------------------------------------- 列表页也用的格式化

/// ISO 周编号：1=周一 … 7=周日。
const List<String> scheduleWeekdayLabels = <String>[
  '周一',
  '周二',
  '周三',
  '周四',
  '周五',
  '周六',
  '周日',
];

String _two(int value) => value.toString().padLeft(2, '0');

/// 把内核的 RFC3339 UTC 串解析成本地时间；解析不了返回 null。
DateTime? _localOf(Object? raw) {
  if (raw is! String || raw.isEmpty) return null;
  return DateTime.tryParse(raw)?.toLocal();
}

/// 状态词。原版 task-manager-locales.ts 的 status.*（214-215、239 行）。
String scheduleStatusLabel(String status) => switch (status) {
  'paused' => '已暂停',
  'ended' => '已结束',
  _ => '运行中',
};

/// [1,3] -> 一、三（原版 frequency.weekday.join 为「、」，frequency-locales.ts 56 行）。
String scheduleWeekdayText(Object? raw) {
  final list = raw as List? ?? const [];
  final out = <String>[];
  for (final day in list) {
    final index = asInt(day) - 1;
    if (index >= 0 && index < scheduleWeekdayLabels.length) {
      out.add(scheduleWeekdayLabels[index].substring(1));
    }
  }
  return out.isEmpty ? '—' : out.join('、');
}

/// 列表摘要行里的频率段（原版 formatScheduleFrequency，schedule-format.ts 256-330）：
/// 精确间隔与墙钟规则各自成句，cron/rrule 在手机端的口径统一为「自定义」。
String scheduleFrequencyLabel(Map<String, dynamic> item) {
  final kind = item['kind'] as String? ?? '';
  switch (kind) {
    case 'after':
      return '${asInt(item['afterSeconds'])} 秒后';
    case 'every':
      return '每 ${asInt(item['everySeconds'])} 秒';
    case 'daily':
      return '每天 ${item['time'] ?? '--:--'}';
    case 'weekly':
      return '每周${scheduleWeekdayText(item['weekdays'])} ${item['time'] ?? '--:--'}';
    case 'at':
      return '仅一次';
    case 'cron':
    case 'rrule':
      return '自定义';
  }
  return kind.isEmpty ? '—' : kind;
}

/// 下次触发时刻；一次性任务结束后就没有下一次了。
///
/// 当天只写 HH:mm，跨天补 MM-DD HH:mm（与原版列表行 nextRun.absolute
/// 的「同一时刻两种精度」一致）。
String? scheduleNextLabel(Map<String, dynamic> item) {
  if (item['status'] == 'ended') return null;
  final time = _localOf(item['scheduledAt']);
  if (time == null) return null;
  final now = DateTime.now();
  final hhmm = '${_two(time.hour)}:${_two(time.minute)}';
  final sameDay =
      time.year == now.year && time.month == now.month && time.day == now.day;
  return sameDay
      ? '下次 $hhmm'
      : '下次 ${_two(time.month)}-${_two(time.day)} $hhmm';
}

/// 规则区「触发方式」。
String scheduleKindLabel(Map<String, dynamic> item) {
  switch (item['kind'] as String? ?? '') {
    case 'after':
      return '一次性延迟';
    case 'at':
      return '指定时刻';
    case 'every':
      return '固定间隔';
    case 'daily':
      return '每天';
    case 'weekly':
      return '每周';
    case 'cron':
      return '定时表达式';
    case 'rrule':
      return '重复规则';
  }
  return '未知';
}

/// 规则区「时间」：把 timing 还原成人能读的一句话。
String scheduleRuleTime(Map<String, dynamic> item) {
  final kind = item['kind'] as String? ?? '';
  switch (kind) {
    case 'after':
      return '${asInt(item['afterSeconds'])} 秒后';
    case 'every':
      return '每 ${asInt(item['everySeconds'])} 秒';
    case 'daily':
      return '每天 ${item['time'] ?? '--:--'}';
    case 'weekly':
      return '每周${scheduleWeekdayText(item['weekdays'])} ${item['time'] ?? '--:--'}';
    case 'at':
      final time = _localOf(item['scheduledAt']);
      if (time == null) return '—';
      return '${time.year}-${_two(time.month)}-${_two(time.day)} '
          '${_two(time.hour)}:${_two(time.minute)}';
    case 'cron':
      return '${item['expression'] ?? '—'}';
    case 'rrule':
      return '${item['rrule'] ?? '—'}';
  }
  return '—';
}

/// 规则区「时区」：只有 daily/weekly/cron/rrule 存了规则时区
/// （原版 recordTimeZone，schedule-format.ts 232-242 行）。
String scheduleRuleZone(Map<String, dynamic> item) {
  final kind = item['kind'] as String? ?? '';
  if (kind == 'daily' || kind == 'weekly' || kind == 'cron') {
    final zone = item['timeZone'];
    return zone is String && zone.isNotEmpty ? zone : '本地时区';
  }
  if (kind == 'rrule') {
    final raw = item['rrule'];
    if (raw is String) {
      final match = RegExp(r'DTSTART;TZID=([^:]+):').firstMatch(raw);
      final zone = match?.group(1);
      if (zone != null && zone.isNotEmpty) return zone;
    }
  }
  return '本地时区';
}

/// 规则区「目标」：投递目的地（原版 host.target*，task-manager-locales.ts 187-193 行）。
String scheduleTargetLabel(Map<String, dynamic> item) {
  final target = asMap(item['target']);
  final kind = target['kind'] as String? ?? '';
  switch (kind) {
    case 'session':
      final sid = target['sessionId'] as String? ?? '';
      if (sid.isEmpty) return '关联会话';
      final short = sid.length > 8 ? sid.substring(0, 8) : sid;
      return '关联会话 $short';
    case 'new':
      return '每次新建会话';
    case 'new_once':
      return '新建会话并复用';
  }
  return '新建会话并复用';
}

// ------------------------------------------------------------ 详情页主体

class _TaskDetailPageState extends State<TaskDetailPage> {
  Map<String, dynamic>? _task;
  bool _loading = true;
  bool _busy = false;
  String? _error;

  // ------------------------------------------------------- 编辑草稿（W6 接线）

  /// 未保存的编辑（原版 props.useStore(state => state.drafts[key])，TaskDetail.tsx:201）。
  ///
  /// 只有本页自己的编辑写进这里；「执行位置」与「运行时间」两类改动分开记 ——
  /// 内核 schedule/edit 只认前者（dsh-core-cpp/src/schedule/store.cc:977-1024）。
  _TaskEditDraft? _draft;

  /// 保存中（原版 saving，TaskDetail.tsx:220 的 cached.pending）。
  bool _saving = false;

  /// 最近一次保存失败（原版 failure，同文件 :226）；null 表示没有。
  bool _saveFailed = false;

  // --------------------------------- 名称 / 指令两个输入框（B1 接线）

  /// 名称输入框（原版 `TaskEditorFields.tsx:171` 的 `<Input value={draft.title}`）。
  ///
  /// 原版把 draft 当受控值；本端用 Controller 承接输入，再把值写回草稿，
  /// 两边只在「打开编辑」时同步一次，避免每帧互相覆盖光标。
  final TextEditingController _titleInput = TextEditingController();

  /// 名称输入框的焦点（原版 Input 的 `.wrap:focus-within` 要跟着它换描边色，
  /// ui-primitives/Input.module.css:12-14；Material 的 TextField 没有 focus-within，
  /// 由 [ScheduleFieldBox] 监听这个节点代替）。
  final FocusNode _titleFocus = FocusNode();

  /// 指令输入框（原版 `TaskEditorFields.tsx:173-174` 的 `<textarea className={css.instruction}`
  /// `value={draft.prompt}`）。
  final TextEditingController _promptInput = TextEditingController();

  /// 输入框里正在编辑的任务 id：换了任务（或草稿被放弃）才重新灌值。
  String? _inputsFor;

  /// 有没有未保存的改动（原版 storedDirty，TaskDetail.tsx:206）。
  bool get _dirty {
    final Map<String, dynamic>? task = _task;
    final _TaskEditDraft? draft = _draft;
    if (draft == null || task == null) return false;
    return draft.dirty;
  }

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _titleInput.dispose();
    _promptInput.dispose();
    _titleFocus.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    if (mounted) {
      setState(() {
        _loading = true;
        _error = null;
      });
    }
    try {
      final value = await widget.client.rpc('schedule/view', {
        'id': widget.taskId,
      });
      if (!mounted) return;
      // 不存在的任务是值里的 code（契约第 4 节），不是 RemoteError。
      if (value['code'] == 'schedule_not_found') {
        setState(() {
          _task = null;
          _loading = false;
          _error = '任务不存在或已被删除';
        });
        return;
      }
      setState(() {
        _task = value;
        _loading = false;
        // 重拉详情后草稿的 CAS 基线换成最新值（原版 base.updatedAt 与
        // task.updatedAt 的比较，TaskDetail.tsx:225-226）。
        final _TaskEditDraft? draft = _draft;
        if (draft != null && draft.baseUpdatedAt != (value['updatedAt'] ?? '')) {
          _draft = draft.withBase(value['updatedAt'] as String? ?? '');
        }
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = _describeError(e);
      });
    }
  }

  String _describeError(Object error) {
    var text = error.toString();
    const prefix = 'Bad state: ';
    if (text.startsWith(prefix)) text = text.substring(prefix.length);
    return text;
  }

  void _toast(String message) {
    if (!mounted) return;
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
      SnackBar(content: Text(message)),
    );
  }

  // ---------------------------------------------------- 编辑草稿与保存（W6）

  /// 名称 / 指令输入框的值对齐到 [draft]（原版草稿是受控值是唯一真源）。
  ///
  /// 只在「打开编辑」或「放弃修改」后灌值：输入过程中草稿由 onChanged 反向写，
  /// 每帧都把 controller 重置一次会把光标打到行首。
  void _syncInputs(Map<String, dynamic> task, _TaskEditDraft draft) {
    final String key = '${task['id'] ?? widget.taskId}:${draft.seedTitle}:${draft.seedPrompt}';
    if (_inputsFor == key) return;
    _inputsFor = key;
    if (_titleInput.text != draft.title) _titleInput.text = draft.title;
    if (_promptInput.text != draft.prompt) _promptInput.text = draft.prompt;
  }

  /// 输入框内容变了：写回草稿（原版 onChange → change({title/prompt})，
  /// TaskEditorFields.tsx:171-174）。
  void _editTitle(Map<String, dynamic> task, String value) {
    _keepDraft((_draft ?? _TaskEditDraft.fromTask(task)).copyWith(title: value));
  }

  void _editPrompt(Map<String, dynamic> task, String value) {
    _keepDraft((_draft ?? _TaskEditDraft.fromTask(task)).copyWith(prompt: value));
  }

  /// 落一份草稿（null 表示回到没有改动的状态）。
  void _keepDraft(_TaskEditDraft? next) {
    setState(() {
      _draft = next;
      _saveFailed = false;
    });
  }

  /// 执行位置：原版 TaskEditorFields.tsx:177-190 / :184-186 ——
  /// 换成 session 档时取当前任务绑定的会话 id，其余两档清空。
  void _pickTarget(Map<String, dynamic> task, ScheduleTarget next) {
    final _TaskEditDraft base = _draft ?? _TaskEditDraft.fromTask(task);
    final ScheduleEditorDraft seed = ScheduleEditorDraft(
      title: base.title,
      prompt: base.prompt,
      target: base.target,
      sessionId: base.sessionId,
    );
    final ScheduleEditorDraft picked = scheduleAfterTargetPick(
      seed,
      next,
      currentSessionId: _boundSessionId(task),
    );
    _keepDraft(
      base.copyWith(
        target: picked.target,
        sessionId: picked.sessionId,
      ),
    );
  }

  /// 打开日期 / 时钟面板（原版 DatePicker / ClockPicker 的 Popover，
  /// TaskEditorFields.tsx:214-235）。选完只改草稿里的暂存值，不碰库。
  Future<void> _openTimePicker(
    Map<String, dynamic> task,
    ScheduleTimeRow row,
  ) async {
    final _TaskEditDraft base = _draft ?? _TaskEditDraft.fromTask(task);
    final String start = base.start;
    final String dailyTime = base.dailyTime;
    final String value = row == ScheduleTimeRow.date
        ? (start.length >= 10 ? start.substring(0, 10) : '')
        : scheduleTimeRowText(
            start: start,
            dailyTime: dailyTime,
            kind: base.kind,
          );
    final String? picked = await showDialog<String>(
      context: context,
      builder: (BuildContext ctx) {
        final DshPalette pal = DshPalette.of(ctx);
        return Dialog(
          backgroundColor: pal.menuSurface,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(DshRadius.lg),
          ),
          child: row == ScheduleTimeRow.date
              ? ScheduleDatePicker(
                  pal: pal,
                  value: value,
                  onPick: (String v) => Navigator.of(ctx).pop(v),
                )
              : ScheduleClockPicker(
                  pal: pal,
                  value: value,
                  seconds: scheduleTimeRowShowsSeconds(
                dailyTime: dailyTime,
                kind: base.kind,
              ),
                  onPick: (String v) => Navigator.of(ctx).pop(v),
                ),
        );
      },
    );
    if (picked == null || !mounted) return;
    final _TaskEditDraft latest = _draft ?? _TaskEditDraft.fromTask(task);
    if (row == ScheduleTimeRow.date) {
      // 原版 :222：`${date}T${clock}`，秒沿用已选的时间。
      final String clock = scheduleTimeRowText(
        start: latest.start,
        dailyTime: latest.dailyTime,
        kind: latest.kind,
      );
      // 原版 :222：日期只换前 10 位，时钟（含秒）沿用已选值。
      _keepDraft(latest.copyWith(start: '${picked}T$clock'));
      return;
    }
    // 原版 :233-234：每日规则只留前 5 位，其余把时钟接在日期后面。
    // 审计 round3 #91：按显式 kind 分支 —— daily 即使 time 缺失，选完时钟也落回
    // dailyTime，不会被写进 start 变成一次性任务。
    if (latest.kind == ScheduleTimingKind.daily) {
      _keepDraft(
        latest.copyWith(
          dailyTime: picked.length >= 5 ? picked.substring(0, 5) : picked,
        ),
      );
      return;
    }
    final String date = latest.start.length >= 10
        ? latest.start.substring(0, 10)
        : '';
    _keepDraft(latest.copyWith(start: '${date}T$picked'));
  }

  /// 保存：只把内核真正认的字段写进 schedule/edit（store.cc:977-1024）。
  ///
  /// 顶层 camelCase（title / prompt / target / active）连同 CAS 基线
  /// expectedUpdatedAt；timing 永远不写 —— 内核 Edit 根本不读它。
  Future<void> _saveDraft(Map<String, dynamic> task) async {
    final _TaskEditDraft? draft = _draft;
    if (draft == null || _saving) return;
    final Map<String, Object?> patch = draft.editablePatch();
    // 只有内核真正接受的字段才进 patch；纯时间改动没有可下发内容。
    if (patch.isEmpty) return;
    setState(() {
      _saving = true;
      _saveFailed = false;
    });
    try {
      final value = await widget.client.rpc('schedule/edit', <String, dynamic>{
        'id': task['id'] ?? widget.taskId,
        'action': 'update',
        ...patch,
        // CAS 基线：顶层 camelCase，内核按 ISO 字符串逐字比较（store.cc:953-959）。
        'expectedUpdatedAt': draft.baseUpdatedAt ?? '',
      });
      final code = value['code'];
      if (code != null) throw StateError('$code');
      if (!mounted) return;
      setState(() {
        _saving = false;
        // 存成功的字段从草稿里清掉；日期改动内核没收，所以它原样留在这里，
        // 由底栏和行上提示如实告诉用户「没有保存」—— 不假装日期已经生效。
        _draft = draft.afterSave();
      });
      await _load();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _saving = false;
        _saveFailed = true;
      });
      // 冲突是内核的 schedule_conflict（store.cc:956-957），单独说清楚。
      final String text = _describeError(e);
      if (text.contains('schedule_conflict')) {
        _toast(kScheduleConflictText);
        await _load();
      }
    }
  }

  /// 暂停 / 恢复 / 删除统一走 schedule/edit（契约第 3.6 节）。
  /// 删除成功后把 true 带回列表页，让列表重拉目录。
  Future<void> _edit(String action, {bool? active}) async {
    final task = _task;
    if (task == null || _busy) return;
    // 原版 TaskDetail.tsx:330 / :345：有未保存改动、执行中、已结束或
    // 非权威记录时，暂停 / 恢复与删除都不可点。
    if (action == 'update' &&
        (_dirty || _saving || _task?['status'] == 'ended')) {
      return;
    }
    setState(() => _busy = true);
    final args = <String, dynamic>{
      'id': task['id'] ?? widget.taskId,
      'action': action,
      // CAS 基线：顶层 camelCase，内核按 ISO 字符串逐字比较。
      'expectedUpdatedAt': task['updatedAt'] ?? '',
    };
    if (active != null) args['active'] = active;
    try {
      final value = await widget.client.rpc('schedule/edit', args);
      final code = value['code'];
      if (code != null) throw StateError('$code');
      if (!mounted) return;
      if (action == 'delete') {
        Navigator.of(context).pop(true);
        return;
      }
      setState(() {
        _busy = false;
        // 暂停 / 恢复对离线草稿没有意义：标题、指令、执行位置都是服务端真值，
        // 丢掉草稿等价于原版「切档时以最新记录为基线」（TaskEditorFields.tsx:88-98）。
        _draft = _draft?.keepTimingOnly();
      });
      await _load();
    } catch (e) {
      if (!mounted) return;
      setState(() => _busy = false);
      _toast('操作失败: ${_describeError(e)}');
    }
  }

  Future<void> _confirmDelete() async {
    final task = _task;
    if (task == null) return;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) {
        final pal = DshPalette.of(ctx);
        return Dialog(
          backgroundColor: pal.bgBase,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(DshRadius.lg),
          ),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '删除任务',
                  style: TextStyle(
                    fontSize: 15,
                    height: 22 / 15,
                    fontWeight: FontWeight.w600,
                    color: pal.labelPrimary,
                  ),
                ),
                const SizedBox(height: 8),
                Text(
                  '任务「${task['title'] ?? ''}」删除后不可恢复。',
                  style: TextStyle(
                    fontSize: 13,
                    height: 20 / 13,
                    color: pal.labelSecondary,
                  ),
                ),
                const SizedBox(height: 12),
                Row(
                  mainAxisAlignment: MainAxisAlignment.end,
                  children: [
                    TextButton(
                      onPressed: () => Navigator.of(ctx).pop(false),
                      child: Text(
                        '取消',
                        style: TextStyle(color: pal.labelSecondary),
                      ),
                    ),
                    TextButton(
                      onPressed: () => Navigator.of(ctx).pop(true),
                      child: const Text(
                        '删除',
                        style: TextStyle(color: DshColors.error),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        );
      },
    );
    if (ok == true) await _edit('delete');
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
            _topBar(pal),
            Expanded(child: _body(pal)),
          ],
        ),
      ),
    );
  }

  // ---------------------------------------------------------------- 顶栏

  /// 顶栏 48：返回箭头 + 标题「任务详情」15/22/500 + 暂停/恢复 28x28 +
  /// 更多菜单 28x28（原版 detailTabsBar 44 与 detailIconButton 28，
  /// CSS 628-638 / 671-677 行）。
  Widget _topBar(DshPalette pal) {
    final task = _task;
    final String status = task?['status'] as String? ?? 'active';
    final active = status == 'active';
    return Container(
      height: 48,
      padding: const EdgeInsets.symmetric(horizontal: 4),
      decoration: BoxDecoration(
        border: Border(bottom: BorderSide(color: pal.borderL3, width: 0.5)),
      ),
      child: Row(
        children: [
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
              '任务详情',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 15,
                height: 22 / 15,
                fontWeight: FontWeight.w500,
                color: pal.labelPrimary,
              ),
            ),
          ),
          if (task != null)
            _iconButton(
              pal,
              active ? Icons.pause : Icons.play_arrow,
              // 文案取 zh 字典 host.pause / host.resume（task-manager-locales.ts:198-199）。
              active ? '暂停任务' : '恢复任务',
              () => _edit('update', active: !active),
              // 原版 TaskDetail.tsx:330：有未保存改动、执行中、已结束时不可点；
              // 本端没有 executionActive 字段（store.cc:438-468 的 ToJson 不产出）。
              enabled: !_dirty && !_saving && status != 'ended',
            ),
          if (task != null) ...[
            const SizedBox(width: 4),
            DshMenuAnchor(
              pal: pal,
              maxWidth: 220,
              items: [
                DshMenuEntry(
                  label: '删除',
                  selected: false,
                  onTap: _confirmDelete,
                ),
              ],
              child: Container(
                width: 28,
                height: 28,
                alignment: Alignment.center,
                child: Icon(
                  Icons.more_horiz,
                  size: 16,
                  color: pal.labelTertiary,
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }

  /// 28px 的顶栏图标钮：静默的 label-tertiary 墨色（原版 detailIconButton）。
  Widget _iconButton(
    DshPalette pal,
    IconData icon,
    String tooltip,
    VoidCallback onPressed, {
    bool enabled = true,
  }) {
    return Pressable(
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: enabled ? onPressed : null,
        child: Tooltip(
          message: tooltip,
          child: Container(
            width: 28,
            height: 28,
            alignment: Alignment.center,
            child: Icon(
              icon,
              size: 16,
              // 不可点时压暗：原版 Button disabled 的 currentColor 退到
              // label-caption（TaskManagerPage.module.css:671-677 detailIconButton）。
              color: enabled
                  ? pal.labelTertiary
                  : pal.labelCaption,
            ),
          ),
        ),
      ),
    );
  }

  // ---------------------------------------------------------------- 内容

  Widget _body(DshPalette pal) {
    if (_loading && _task == null) {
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
      return Center(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                error,
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: 13,
                  height: 20 / 13,
                  color: pal.labelSecondary,
                ),
              ),
              const SizedBox(height: 12),
              Pressable(
                child: GestureDetector(
                  onTap: _load,
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 14,
                      vertical: 7,
                    ),
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(DshRadius.sm),
                      border: Border.all(color: pal.borderL2, width: 0.5),
                    ),
                    child: Text(
                      '重试',
                      style: TextStyle(
                        fontSize: 13,
                        height: 20 / 13,
                        fontWeight: FontWeight.w500,
                        color: pal.businessPrimary,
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
    final task = _task!;
    final status = task['status'] as String? ?? 'active';
    final _TaskEditDraft draft = _draft ?? _TaskEditDraft.fromTask(task);
    _syncInputs(task, draft);
    // 原版 TaskEditorFields.tsx:150-151：只有记录本来就是会话绑定，
    // 「当前关联会话」这一档才出现；切档本身不改库里的当前会话 id。
    final String boundSessionId = _boundSessionId(task);
    // 规则行里「执行位置」与「日期 / 时间」已改由编辑器行承担
    // （TaskEditorFields.tsx:176-235），这里只剩触发方式与时区。
    final rows = <(String, String)>[
      ('触发方式', scheduleKindLabel(task)),
      ('时区', scheduleRuleZone(task)),
    ];
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 16, 16, 24),
      children: [
        // 名称输入框：原版是 `TaskEditorFields.tsx:171` 的 `<Input value={draft.title}`，
        // 即 ui-primitives 的 Input —— 外层 `.wrap` 高 32、内边距 `0 8`、
        // 0.5px `border-l4` 描边、圆角 12、`bg-layer-1` 底（Input.module.css:1-10）；
        // **原生 input 本身没有任何边框**（`:25-34` 的 `border: none; outline: none;
        // background: transparent`），聚焦只换外层描边（`:12-14` focus-within → business-primary），
        // 没有底线、没有背景变化。
        // 手机上内容仍是 20/28/500（沿用 readonlyName 的字号，见 CSS 578-587），
        // 输入态的字身是 14/22（Input.module.css:31-32），粗指针升到 16（`:40-44`）。
        LabeledField(
          pal: pal,
          label: kScheduleNameFieldLabel,
          child: ScheduleFieldBox(
            pal: pal,
            focusNode: _titleFocus,
            child: TextField(
              controller: _titleInput,
              focusNode: _titleFocus,
              enabled: !_saving,
              maxLength: 120,
              // 原版 Input maxLength={120}（TaskEditorFields.tsx:171）：超长直接截断。
              textInputAction: TextInputAction.next,
              onChanged: (String value) => _editTitle(task, value),
              style: TextStyle(
                fontSize: 20,
                height: 28 / 20,
                fontWeight: FontWeight.w500,
                color: pal.labelPrimary,
              ),
              cursorColor: pal.businessPrimary,
              decoration: InputDecoration(
                isDense: true,
                counterText: '',
                hintText: kScheduleNamePlaceholder,
                hintStyle: TextStyle(
                  fontSize: 20,
                  height: 28 / 20,
                  fontWeight: FontWeight.w400,
                  // 原版 placeholder 走 label-tertiary（Input.module.css:36-38）。
                  color: pal.labelTertiary,
                ),
                // 输入框自己零边框零背景（Input.module.css:25-34），
                // 外层盒负责描边；每帧显式关掉 Material 的填充与描边。
                contentPadding: const EdgeInsets.symmetric(vertical: 0),
                border: InputBorder.none,
                enabledBorder: InputBorder.none,
                focusedBorder: InputBorder.none,
                disabledBorder: InputBorder.none,
                filled: false,
              ),
            ),
          ),
        ),
        const SizedBox(height: 4),
        // 原版 nextRun：13/20 tertiary，距标题 4px、距下一个区块 20px。
        Text(
          _statusLine(task, status),
          style: TextStyle(
            fontSize: 13,
            height: 20 / 13,
            color: pal.labelTertiary,
          ),
        ),
        const SizedBox(height: 20),
        Text(
          '规则',
          style: TextStyle(
            fontSize: 14,
            height: 22 / 14,
            fontWeight: FontWeight.w500,
            color: pal.labelPrimary,
          ),
        ),
        const SizedBox(height: 8),
        // Dart 3 记录用 .$1/.$2 访问，不是 ._1/._2。
        for (final row in rows) _kvRow(pal, row.$1, row.$2),
        // 「执行位置」行（原版 TaskEditorFields.tsx:176-190 + CSS:824-847：
        // 48 高、0.5px 分隔线、标签 14px）。原先这里是一行只读的「目标」。
        ScheduleTargetRow(
          pal: pal,
          currentSessionId: boundSessionId,
          target: draft.target,
          enabled: !_saving && !_busy,
          onPick: (ScheduleTarget next) => _pickTarget(task, next),
        ),
        // 「日期」「时间」两行（原版 TaskEditorFields.tsx:214-235）：
        // 右侧是只读值 + 14px 图标，点开弹出选择器。原版只在每日规则里
        // 给「日期」（:214 的 frequency === 'once'）、在 minutly/hourly/advanced
        // 之外给「时间」（:225）；本端没有重复方式行，两行恒在场。
        ...[
          ScheduleTimeField(
            pal: pal,
            row: ScheduleTimeRow.date,
            value: scheduleDateRowText(draft.start),
            enabled: !_saving && !_busy,
            onOpen: () => _openTimePicker(task, ScheduleTimeRow.date),
          ),
          ScheduleTimeField(
            pal: pal,
            row: ScheduleTimeRow.time,
            value: scheduleTimeRowText(
              start: draft.start,
              dailyTime: draft.dailyTime,
              kind: draft.kind,
            ),
            enabled: !_saving,
            onOpen: () => _openTimePicker(task, ScheduleTimeRow.time),
          ),
        ],
        // 日期 / 时间改了内核不收（store.cc:977-1024 的 Edit 不读 timing），
        // 必须在行下方如实说明，不能让人以为点上「保存」就会生效。
        if (draft.timingEdited)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Text(
              kScheduleTimingReadOnlyText,
              style: TextStyle(
                fontSize: 12,
                height: 18 / 12,
                color: DshColors.warn,
              ),
            ),
          ),
        const SizedBox(height: 12),
        Text(
          '指令',
          style: TextStyle(
            fontSize: 14,
            height: 22 / 14,
            fontWeight: FontWeight.w500,
            color: pal.labelPrimary,
          ),
        ),
        const SizedBox(height: 8),
        // 指令输入框：原版 `TaskEditorFields.tsx:173` 的 `<textarea value={draft.prompt}`，
        // 几何与描边这是**元素自己的样式**（TaskManagerPage.module.css:1107-1135）：
        // 最小高 112、最大高 160、内边距 12、`border: 0.5px solid border-l3`、
        // 圆角 16、`bg-base` 底、正文 14/24；hover 换 `border-l2`（`:1137-1141`，
        // 触屏没有 hover），focus 换 `business-primary`（`:1143-1145`）；
        // 粗指针把正文升到 16px（`:1435-1445`）。placeholder 是 `label-secondary`（`:137-138`）。
        LabeledField(
          pal: pal,
          label: kSchedulePromptFieldLabel,
          child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 112, maxHeight: 160),
            child: TextField(
              controller: _promptInput,
              enabled: !_saving,
              maxLines: null,
              expands: true,
              textAlignVertical: TextAlignVertical.top,
              keyboardType: TextInputType.multiline,
              textInputAction: TextInputAction.newline,
              onChanged: (String value) => _editPrompt(task, value),
              style: TextStyle(
                fontSize: 16,
                height: 24 / 16,
                color: pal.labelPrimary,
              ),
              cursorColor: pal.businessPrimary,
              decoration: InputDecoration(
                isDense: true,
                hintText: kSchedulePromptPlaceholder,
                hintStyle: TextStyle(
                  fontSize: 16,
                  height: 24 / 16,
                  color: pal.labelSecondary,
                ),
                // CSS:1118-1120 的 `margin: 0; padding: 12px`：四边都是 12。
                contentPadding: const EdgeInsets.all(12),
                // CSS:1120-1123：0.5px border-l3 + 圆角 16 + bg-base（Material 的
                // TextField 背景默认透明，与外形一致就不写 filled）。
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(DshRadius.lg),
                  borderSide: BorderSide(color: pal.borderL3, width: 0.5),
                ),
                enabledBorder: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(DshRadius.lg),
                  borderSide: BorderSide(color: pal.borderL3, width: 0.5),
                ),
                focusedBorder: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(DshRadius.lg),
                  borderSide: BorderSide(color: pal.businessPrimary, width: 0.5),
                ),
              ),
            ),
          ),
        ),
        if (_saveFailed)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Text(
              kScheduleSaveFailedText,
              style: TextStyle(
                fontSize: 12,
                height: 18 / 12,
                color: DshColors.error,
              ),
            ),
          ),
        const SizedBox(height: 24),
        // 原版 TaskDetail.tsx:413-420 的 saveFooter：左边「有未保存的修改」，
        // 右边「放弃」「保存修改」。
        ScheduleSaveFooter(
          pal: pal,
          dirty: draft.dirty,
          canSave: scheduleCanSave(
            dirty: draft.dirty,
            valid: _validDraft(draft),
            busy: _saving || _busy,
            conflict: false,
            executionActive: false,
            authoritative: true,
          ),
          canDiscard: scheduleCanDiscard(
            dirty: draft.dirty,
            busy: _saving || _busy,
            hasFailure: _saveFailed,
          ),
          saving: _saving,
          onSave: () => _saveDraft(task),
          onDiscard: () => setState(() {
            _draft = null;
            _saveFailed = false;
            // 放弃 = 回到库里的值：先清掉「已灌过」的标记，下一帧重新对齐。
            _inputsFor = null;
          }),
        ),
        const SizedBox(height: 12),
        _deleteButton(pal),
      ],
    );
  }

  /// 状态行：「运行中 · 下次 09:00」；非 active 只写状态词（原版 366-369 行）。
  String _statusLine(Map<String, dynamic> task, String status) {
    if (status != 'active') return scheduleStatusLabel(status);
    final next = scheduleNextLabel(task);
    return next == null ? scheduleStatusLabel(status) : '运行中 · $next';
  }

  /// 一行键值：label 固定 96 宽，13/20 tertiary；值 13/20 primary。
  Widget _kvRow(DshPalette pal, String label, String value) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 96,
            child: Text(
              label,
              style: TextStyle(
                fontSize: 13,
                height: 20 / 13,
                color: pal.labelTertiary,
              ),
            ),
          ),
          Expanded(
            child: Text(
              value,
              style: TextStyle(
                fontSize: 13,
                height: 20 / 13,
                color: pal.labelPrimary,
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// 底部删除按钮：DshColors.error 文字的 outline 按钮。
  Widget _deleteButton(DshPalette pal) {
    return Pressable(
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: _busy ? null : _confirmDelete,
        child: Container(
          height: 40,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(DshRadius.md),
            border: Border.all(
              color: DshColors.error.withValues(alpha: 0.45),
              width: 0.5,
            ),
          ),
          child: Text(
            '删除任务',
            style: TextStyle(
              fontSize: 14,
              height: 22 / 14,
              fontWeight: FontWeight.w500,
              color: DshColors.error,
            ),
          ),
        ),
      ),
    );
  }
}

/// 名称输入的说明（原版 detail.name，task-manager-locales.ts:256）。
const String kScheduleNameFieldLabel = '自动化任务名称';

/// 名称输入的占位（原版 detail.namePlaceholder，同文件 :257）。
const String kScheduleNamePlaceholder = '例如：每日阅读摘要';

/// 指令输入的说明（原版 detail.instruction，同文件 :258）。
const String kSchedulePromptFieldLabel = '自动化任务内容';

/// 指令输入的占位（原版 detail.instructionPlaceholder，同文件 :259）。
const String kSchedulePromptPlaceholder =
    '说明任务内容和预期结果\n例如：汇总阅读清单中的新文章，并附原文链接';

/// 一个「说明在上、输入在下」的字段（原版 editorField，
/// TaskManagerPage.module.css:135-136：display grid、gap 8、14px；
/// 标签就是 editorField 的 14px 文字，输入框是它的子项）。
///
/// 手机上没有 hover，字段本身只承担排版，不画额外的底与线。
class LabeledField extends StatelessWidget {
  const LabeledField({
    super.key,
    required this.pal,
    required this.label,
    required this.child,
  });

  final DshPalette pal;
  final String label;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Text(
            label,
            style: TextStyle(
              fontSize: 14,
              height: 22 / 14,
              color: pal.labelSecondary,
            ),
          ),
          const SizedBox(height: 8),
          child,
        ],
      ),
    );
  }
}

/// 单行输入的外壳：逐条照抄 ui-primitives 的 Input ——
/// 外层 `.wrap` 高 32、水平内边距 8、0.5px `border-l4` 描边、圆角 12（`--dsw-radius-md`）、
/// `bg-layer-1` 底（`Input.module.css:1-10`）；聚焦只把描边换成 `business-primary`（`:12-14`）。
/// 里面的原生 input 零边框、零背景（`:25-34`），所以下面不给任何填充或底线。
class ScheduleFieldBox extends StatefulWidget {
  const ScheduleFieldBox({
    super.key,
    required this.pal,
    required this.focusNode,
    required this.child,
  });

  final DshPalette pal;

  /// 用来复刻 `.wrap:focus-within` 的那一个焦点节点。
  final FocusNode focusNode;
  final Widget child;

  @override
  State<ScheduleFieldBox> createState() => _ScheduleFieldBoxState();
}

class _ScheduleFieldBoxState extends State<ScheduleFieldBox> {
  @override
  void initState() {
    super.initState();
    widget.focusNode.addListener(_onFocus);
  }

  @override
  void didUpdateWidget(covariant ScheduleFieldBox oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.focusNode == widget.focusNode) return;
    oldWidget.focusNode.removeListener(_onFocus);
    widget.focusNode.addListener(_onFocus);
  }

  @override
  void dispose() {
    widget.focusNode.removeListener(_onFocus);
    super.dispose();
  }

  void _onFocus() {
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final DshPalette pal = widget.pal;
    return Container(
      height: 32,
      padding: const EdgeInsets.symmetric(horizontal: 8),
      alignment: Alignment.centerLeft,
      decoration: BoxDecoration(
        color: pal.bgLayer2,
        borderRadius: BorderRadius.circular(DshRadius.md),
        border: Border.all(
          // 聚焦换品牌色、否则 border-l4（Input.module.css:7 / :13）。
          color: widget.focusNode.hasFocus
              ? pal.businessPrimary
              : pal.borderL4,
          width: 0.5,
        ),
      ),
      // 外壳高 32 里要放下 28 行高的 20px 字身：垂直内边距为 0，字身自己居中。
      child: SizedBox(
        width: double.infinity,
        child: widget.child,
      ),
    );
  }
}
/// 日期 / 时间只读时的说明（本实现独有：原版内核认 timing，本端 store.cc:977-1024 不认）。
const String kScheduleTimingReadOnlyText =
    '本实现不支持修改运行时间：日期与时间不会被保存，改动只显示在这里。';

/// 本页的编辑草稿（原版 TaskEditorDraft 的手机端子集，TaskEditorFields.tsx:25-31）。
///
/// [baseUpdatedAt] 是 CAS 基线；[start] / [dailyTime] 是内核不收的那部分
/// （schedule/edit 不读 timing，dsh-core-cpp/src/schedule/store.cc:977-1024），
/// 所以它们单独记账：底栏与行上提示都靠 [timingEdited] 说出「没存上」。
/// 其余三个字段的种子取自打开编辑时的记录，判「改没改」一律和种子比。
@immutable
class _TaskEditDraft {
  const _TaskEditDraft({
    required this.title,
    required this.prompt,
    required this.target,
    required this.sessionId,
    required this.start,
    required this.dailyTime,
    required this.kind,
    required this.seedStart,
    required this.seedDailyTime,
    required this.seedTitle,
    required this.seedPrompt,
    required this.seedTarget,
    required this.seedSessionId,
    required this.baseUpdatedAt,
  });

  final String title;
  final String prompt;
  final ScheduleTarget target;

  /// 仅 session 档使用；两档新会话恒空（原版 :186 切档时清空）。
  final String sessionId;

  /// 暂存的日期时间，形如 YYYY-MM-DDTHH:MM:SS（原版 draft.start）。
  final String start;

  /// 每日规则的 HH:MM（原版 draft.dailyTime）。
  final String dailyTime;

  /// 规则形状（审计 round3 #91）：分支一律看它，不看 `dailyTime` 空不空。
  final ScheduleTimingKind kind;

  /// 打开编辑时库里的时间值：判「时间被改过」的基线。
  final String seedStart;
  final String seedDailyTime;

  /// 打开编辑时库里的内容字段（保存成功后换成刚写进去的值）。
  final String seedTitle;
  final String seedPrompt;
  final ScheduleTarget seedTarget;
  final String seedSessionId;

  /// 打开编辑（或上次重拉详情）时记录的 updatedAt。
  final String? baseUpdatedAt;

  factory _TaskEditDraft.fromTask(Map<String, dynamic> task) {
    final DateTime? at = DateTime.tryParse(_text(task['scheduledAt']));
    final String start = at == null ? '' : localIsoOf(at.toLocal());
    final Map<String, dynamic> targetMap = asMap(task['target']);
    final ScheduleTarget target = switch (_text(targetMap['kind'])) {
      'session' => ScheduleTarget.session,
      'new' => ScheduleTarget.newSession,
      _ => ScheduleTarget.newOnce,
    };
    // 审计 round3 #91：显式记形状，不让「dailyTime 为空」被误当成一次性任务。
    final bool isDaily = _text(task['kind']) == 'daily';
    final String dailyTime = isDaily ? _text(task['time']) : '';
    return _TaskEditDraft(
      title: _text(task['title']),
      prompt: _text(task['prompt']),
      target: target,
      sessionId: target == ScheduleTarget.session
          ? _text(targetMap['sessionId'])
          : '',
      start: start,
      dailyTime: dailyTime,
      kind: isDaily ? ScheduleTimingKind.daily : ScheduleTimingKind.once,
      seedStart: start,
      seedDailyTime: dailyTime,
      seedTitle: _text(task['title']),
      seedPrompt: _text(task['prompt']),
      seedTarget: target,
      seedSessionId: target == ScheduleTarget.session
          ? _text(targetMap['sessionId'])
          : '',
      baseUpdatedAt: task['updatedAt'] as String?,
    );
  }

  _TaskEditDraft copyWith({
    String? title,
    String? prompt,
    ScheduleTarget? target,
    String? sessionId,
    String? start,
    String? dailyTime,
    ScheduleTimingKind? kind,
    String? baseUpdatedAt,
  }) {
    return _TaskEditDraft(
      title: title ?? this.title,
      prompt: prompt ?? this.prompt,
      target: target ?? this.target,
      sessionId: sessionId ?? this.sessionId,
      start: start ?? this.start,
      dailyTime: dailyTime ?? this.dailyTime,
      kind: kind ?? this.kind,
      seedStart: seedStart,
      seedDailyTime: seedDailyTime,
      seedTitle: seedTitle,
      seedPrompt: seedPrompt,
      seedTarget: seedTarget,
      seedSessionId: seedSessionId,
      baseUpdatedAt: baseUpdatedAt ?? this.baseUpdatedAt,
    );
  }

  /// 换成新的 CAS 基线，其余（含种子）不动。
  _TaskEditDraft withBase(String updatedAt) =>
      copyWith(baseUpdatedAt: updatedAt);

  /// 时间是否被改过（草稿里的暂存值和打开时不同）。
  bool get timingEdited => start != seedStart || dailyTime != seedDailyTime;

  /// 草稿里是否还有任何改动（原版 storedDirty，TaskDetail.tsx:206）：
  /// 内容字段、执行位置、时间三类任一与各自的种子不同。
  ///
  /// 内容字段按 trim 后比较（原版 taskDraftPatch 下发的是 trim 后的值，
  /// TaskEditorFields.tsx:93-94），所以「只剩首尾空白」不算改动。
  /// 注意：Dart 的 String.trim() 不去全角空格（U+3000），与原版 JS 的
  /// String.prototype.trim 不同；这里不改 trim 的实现，只保证前后一致。
  bool get dirty =>
      isTitleDirty ||
      isPromptDirty ||
      target != seedTarget ||
      sessionId != seedSessionId ||
      timingEdited;

  /// 标题改没改（trim 后比较，且空标题在界面上本来就发不出去）。
  bool get isTitleDirty => title.trim().isNotEmpty && title.trim() != seedTitle.trim();

  /// 指令改没改。
  bool get isPromptDirty => prompt.trim().isNotEmpty && prompt.trim() != seedPrompt.trim();

  /// 真正会下发的内容字段（store.cc:983-1023 认的 title / prompt / target）。
  ///
  /// active 由顶栏按钮直接下发，不进这里；时间永远不进这里（内核不认 timing）。
  Map<String, Object?> editablePatch() {
    final Map<String, Object?> patch = <String, Object?>{};
    if (isTitleDirty) patch['title'] = title.trim();
    if (isPromptDirty) patch['prompt'] = prompt.trim();
    if (target != seedTarget || sessionId != seedSessionId) {
      // 原版 draftTarget（:114-122）：session 档带 sessionId，另两档只带 kind。
      patch['target'] = scheduleTargetRequest(
        ScheduleEditorDraft(target: target, sessionId: sessionId),
      );
    }
    return patch;
  }

  /// 保存成功后：写进去的字段变成新种子，时间也一并落种（内核没收的结果由行上提示承担）。
  ///
  /// 时间也被当作新种子 —— 否则下次「保存」会把同一份时间再算一次改动，
  /// 底栏永远关不掉。内核没收的结果由行上的只读提示单独承担。
  _TaskEditDraft afterSave() {
    final Map<String, Object?> saved = editablePatch();
    return _TaskEditDraft(
      title: saved.containsKey('title') ? title : '',
      prompt: saved.containsKey('prompt') ? prompt : '',
      target: target,
      sessionId: sessionId,
      start: start,
      dailyTime: dailyTime,
      kind: kind,
      seedStart: start,
      seedDailyTime: dailyTime,
      seedTitle: saved.containsKey('title') ? title.trim() : seedTitle,
      seedPrompt:
          saved.containsKey('prompt') ? prompt.trim() : seedPrompt,
      seedTarget: saved.containsKey('target') ? target : seedTarget,
      seedSessionId:
          saved.containsKey('target') ? sessionId : seedSessionId,
      baseUpdatedAt: baseUpdatedAt,
    );
  }

  /// 暂停 / 恢复之后重建：只剩时间改动，内容字段以服务端最新值为准。
  _TaskEditDraft keepTimingOnly() => _TaskEditDraft(
        title: seedTitle,
        prompt: seedPrompt,
        target: seedTarget,
        sessionId: seedSessionId,
        start: start,
        dailyTime: dailyTime,
        kind: kind,
        seedStart: start,
        seedDailyTime: dailyTime,
        seedTitle: seedTitle,
        seedPrompt: seedPrompt,
        seedTarget: seedTarget,
        seedSessionId: seedSessionId,
        baseUpdatedAt: baseUpdatedAt,
      );

  /// 草稿是否已经没有任何改动。
  bool get isEmpty => !dirty;
}

/// 本地时间的 ISO 文本（不带时区后缀，原版 draft.start 的形状）。
String localIsoOf(DateTime value) {
  final String year = value.year.toString().padLeft(4, '0');
  final String month = _two(value.month);
  final String day = _two(value.day);
  final String hour = _two(value.hour);
  final String minute = _two(value.minute);
  final String second = _two(value.second);
  return '$year-$month-$day' 'T$hour:$minute:$second';
}

/// 这条任务绑定的会话 id（原版 original.target.kind === 'session' ? sessionId : ''，
/// TaskEditorFields.tsx:151）。
String _text(Object? value) => value is String ? value : '';

String _boundSessionId(Map<String, dynamic> task) {
  final Map<String, dynamic> target = asMap(task['target']);
  return _text(target['kind']) == 'session'
      ? _text(target['sessionId'])
      : '';
}

/// 表单整体是否过了最基础的必填检查（原版 taskDraftIssue 的手机端部分，
/// TaskEditorFields.tsx:69-70），外加时间成形检查（审计 round3 #90）。
///
/// **必须把时间字段也带上**：早先这里只传了内容字段，于是「日期坏了」在页面层
/// 永远显示成可保存 —— 校验再严也拦不住。
bool _validDraft(_TaskEditDraft draft) =>
    scheduleDraftIssue(
      ScheduleEditorDraft(
        title: draft.title,
        prompt: draft.prompt,
        target: draft.target,
        sessionId: draft.sessionId,
        start: draft.start,
        dailyTime: draft.dailyTime,
        kind: draft.kind,
      ),
    ) ==
    null;