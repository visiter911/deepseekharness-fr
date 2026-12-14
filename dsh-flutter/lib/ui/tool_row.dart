import 'dart:convert';

import 'package:material_ui/material_ui.dart';

import '../dsh/diff_hunk.dart';
import '../dsh/theme.dart';
import 'chat_metrics.dart';
import 'diff_card.dart';
import 'motion.dart';
import 'tool_icon.dart';

/// 摘要可点开的文件目标：路径 + 可选的行号（原版 `filePath` + `filePathLine`）。
class FileLinkTarget {
  const FileLinkTarget({required this.path, this.line});

  /// 工作区绝对路径，原样交给宿主打开。
  final String path;

  /// 1 起的行号；null 表示落在文件开头（原版 `OpenFileOptions.line` 缺席的语义）。
  final int? line;
}

/// 文件类工具：原版只给这几个 variant 的摘要生成可点路径
/// （`ui-tool/src/client/tool/models/tool-call-model.ts:283` 的
/// FILE_PATH_VARIANTS = read/write/edit）。
/// `read_image` 在原版也被归进 read variant
/// （同文件 `:56` 的 `read_image: 'read'`），本工程没这个工具，不列。
bool isFileTool(String name) =>
    name == 'read' ||
    name == 'read_file' ||
    name == 'write' ||
    name == 'write_file' ||
    name == 'edit';

/// 工作区绝对路径判定：盘符开头（`C:\` / `C:/`）或前导分隔符（`/`、`\\`）。
///
/// 原版 `isAbsoluteWorkspacePath`（`dsh-util-workspace-path`）就是这个判据；
/// 相对路径一律不给开——那要先用会话 cwd 解析，而工具行手上没有 cwd。
bool isAbsolutePath(String path) =>
    path.startsWith('/') ||
    path.startsWith('\\') ||
    RegExp(r'^[A-Za-z]:[\\/]').hasMatch(path);

/// 按优先顺序取第一个非空字符串值。
String? _firstString(Map<dynamic, dynamic> args, List<String> keys) {
  for (final key in keys) {
    final v = args[key];
    if (v is String && v.isNotEmpty) return v;
  }
  return null;
}

/// 1 起的整数行号；其它一律不算行号（原版 `positiveInteger`，
/// `read-card-model.ts:34-37`）。
int? _positiveInt(Object? v) {
  if (v is! int) return null;
  return v >= 1 ? v : null;
}

/// 命令行工具：原版只为它们派生终端卡，因而也只有它们带退出码胶囊。
///
/// 原版 `shellCall`（`ui-tool/src/client/tool/models/terminal-card-model.ts:200-201`）
/// 只认 `bash` / `pwsh`；本内核另有 `shell`（同一个执行器，`engine.cc:6948`）与后台启动的
/// `shell_background`（`dsh-core-cpp` 的调用名，不是原版文件名；原版那条是
/// `run_in_background` 分支，参数名在 `terminal-card-model.ts:202`，
/// 结算分支在 `:344-345` → `background` 卡，不给退出码）。
bool isShellTool(String name) =>
    name == 'bash' || name == 'pwsh' || name == 'shell' || name == 'shell_background';

/// todo_write 清单的统计与摘要材料，逐字段照原版 `PlanSummary`
/// （`ui-tool/src/client/tool/toolviews/plan-summary.ts:27-34`）。
///
/// 分成「计数」与「活动项」两半而不预先拼好：原版行会把摘要文字省略，
/// 计数必须留在不可收缩的那一段（`plan-summary.ts:20-26` 的注释）。
class TodoPlan {
  const TodoPlan({
    required this.done,
    required this.total,
    required this.activeContent,
    required this.activeExtra,
  });

  /// status=='completed' 的条数。
  final int done;

  /// 清单总条数。
  final int total;

  /// 第一条 in_progress 的 content；content 不可用时为 null。
  final String? activeContent;

  /// 第一条之外还有几个 in_progress；没有可用的 activeContent 时为 0。
  final int activeExtra;
}

/// 从结果正文尾部解析退出状态，逐字照原版 `parseExitStatus`。
///
/// 原版契约（`dsh-shell/src/render.ts:37-43`，`terminal-card-model.ts:293-299` 是它的
/// 客户端镜像）：先试 `\n[killed by signal: X]$`，再试 `\n[exit code: N]$`，
/// **两者都必须以换行开头、以串尾结束**（普通正文恰好以同样文字结尾才不误判）；
/// 都没有就说明是干净退出 0。所以 `found == false` 时含义是「这次调用没有退出标记」，
/// 不是「退出码为 0」。
ShellExitStatus parseShellExitStatus(String text) {
  final signal = RegExp(r'\n\[killed by signal: ([^\]\n]+)\]$').firstMatch(text);
  if (signal != null) {
    return ShellExitStatus(
      found: true,
      signal: signal.group(1),
      body: text.substring(0, signal.start),
    );
  }
  final exit = RegExp(r'\n\[exit code: (-?\d+|null)\]$').firstMatch(text);
  if (exit != null) {
    final raw = exit.group(1)!;
    return ShellExitStatus(
      found: true,
      exitCode: raw == 'null' ? null : int.parse(raw),
      body: text.substring(0, exit.start),
    );
  }
  return ShellExitStatus(found: false, exitCode: 0, body: text);
}

/// 一次命令行调用的退出状态，以及把状态标记摘掉后的正文。
///
/// 原版注释明写「摘掉是因为终端把退出状态画成自己的胶囊，留在正文里会显示两次」
/// （`dsh-shell/src/render.ts:24-26`）。
class ShellExitStatus {
  const ShellExitStatus({
    required this.found,
    required this.body,
    this.exitCode,
    this.signal,
  });

  /// 正文尾部是否真的带了原版标记（`found == false` 即「没有标记，按干净退出」）。
  final bool found;

  /// 摘掉标记后的正文。
  final String body;

  /// 退出码；`null` 表示原版标记写的是 `null`（被信号杀掉、进程无退出码）。
  final int? exitCode;

  /// 终止信号名（原版 `[killed by signal: X]` 的 X）。
  final String? signal;
}
/// 可展开的工具行，逐像素对齐原版 Web UI 的 `ToolRow`。
///
/// 原版由共享的 `DisclosureRow` 渲染摘要行，展开体在 ToolRow 里：
/// - 摘要行：`ui-tool/.../ToolRow.module.css:26-42`（24px 单行、2×2 圆点、
///   13/24 摘要）配 `ui-primitives/src/DisclosureRow.module.css:30-65,104-109`
///   （24px 行高、16px 图标位、6px 间距、13/24 标题、tertiary 文字色）；
/// - 展开体：`ToolRow.tsx:420-438` 的 IN/OUT 卡片与
///   `ToolRow.module.css:247-317`（卡片底色/圆角/12/16 行高/错误色）。
class ToolRowView extends StatefulWidget {
  const ToolRowView({
    super.key,
    required this.pal,
    required this.name,
    this.args,
    this.result,
    this.diffs,
    this.isError = false,
    this.running = false,
    this.onOpenFile,
  });

  /// 主题色板（原版行内颜色全部取语义别名，不写字面量）。
  final DshPalette pal;

  /// 工具名，如 `pwsh`；决定图标与本地化动词。
  final String name;

  /// 参数（原始 JSON 字符串，可空）。
  final String? args;

  /// 结果文本（可空）。
  final String? result;

  /// 写入类工具的结构化 diff；有值时在展开体里画 diff 卡。
  final List<DiffHunk>? diffs;

  /// 调用失败：摘要与结果文字转成错误色（`ToolRow.module.css:166-168,312-314`）。
  final bool isError;

  /// 运行中：结果区换成跳动圆点（原版此时输出还没落地）。
  final bool running;

  /// 打开文件：摘要里的路径画成可点链接时，点它跳到该文件该行。
  ///
  /// 原版由宿主把 `onOpenFile(path, {line})` 注入工具行
  /// （`ToolRow.tsx:89-93` 的 owner props、`:235-241` 生成 `openFile` 回调），
  /// 行本身不自己开预览。这里同款：传 null 则摘要退回纯文本（不可点）。
  final void Function(String path, {int? line})? onOpenFile;

  @override
  State<ToolRowView> createState() => _ToolRowViewState();
}

class _ToolRowViewState extends State<ToolRowView> {
  bool _open = false;

  /// 有内容才可展开：原版 `expandable` 就是「输入或输出非空」
  /// （`ToolRow.tsx:217`）；空行点开只会露出空气。
  bool get _expandable =>
      (widget.args?.trim().isNotEmpty ?? false) ||
      (widget.result?.trim().isNotEmpty ?? false) ||
      (widget.diffs?.isNotEmpty ?? false);

  /// 折叠摘要：参数优先，退回结果；压成单行由 Text 自己省略
  /// （`ToolRow.module.css:35-42` 的 `nowrap + ellipsis`）。
  ///
  /// 文件类工具例外：原版这类行的摘要**就是路径本身**，不是参数 JSON
  /// （`tool-call-model.ts:283-294` 的 argumentSummary 对 FILE_PATH_VARIANTS
  /// 取 `file_path` 并只留首行），这样摘要才既是可读的路径又是可点的链接。
  String get _summary {
    final filePath = _filePathArgument;
    if (filePath != null) return filePath;
    final hasArgs = widget.args?.trim().isNotEmpty ?? false;
    final raw = hasArgs ? widget.args! : (widget.result ?? '');
    for (final line in raw.split('\n')) {
      final text = line.replaceAll(RegExp(r'\s+'), ' ').trim();
      if (text.isNotEmpty) return text;
    }
    return '';
  }

  /// 退出码胶囊的文案（原版 `ExitCodeBadge` 的 label）。
  ///
  /// 原版只在**命令行工具**上给这枚胶囊：`terminalExitLabel`
  /// （`terminal-card-model.ts:107-113`）先拿 terminal 卡模型，而卡模型只由
  /// bash/pwsh/terminal_send 派生（`:312-319` 的 shellCall/terminalSendCall），
  /// 其它工具没有终端卡也就没有胶囊。这里同样先按工具名收窄。
  ///
  /// 三支文案逐字取自 `ui-conversation/src/client/locales.ts:391-392`：
  /// 有 signal → `信号 {signal}`；无退出码 → `未正常退出`；否则 `退出码 {code}`。
  /// 成功（0）与运行中一律不画（`terminal-card-model.ts:96-99` 的 terminalFailed、`:108`）。
  String? get _exitLabel {
    if (widget.running || widget.isError) return null;
    if (!isShellTool(widget.name)) return null;
    final status = parseShellExitStatus(widget.result ?? '');
    if (status.signal != null) return '信号 ${status.signal}';
    if (!status.found) return null;
    final code = status.exitCode;
    if (code == null) return '未正常退出';
    if (code == 0) return null;
    return '退出码 $code';
  }

  /// 摘要右侧的补语（原版 `summarySuffix`）：目前只有 todo_write 的并行计数。
  ///
  /// 原版 `todo-row.tsx:68-69` 把「增量摘要」和「并行活动项计数 `+n`」拼成
  /// suffix；增量对比需要 todo 历史基线（原版 registerTodoHistory），
  /// 本工程没有该基线，所以这里只做可得的那一支。
  String? get _summarySuffix {
    if (!widget.running && widget.isError) return null;
    final plan = _todoPlan;
    if (plan == null || plan.activeExtra <= 0) return null;
    return '+${plan.activeExtra}';
  }

  /// todo_write 的摘要（原版 `{done}/{total} 已完成`）。
  ///
  /// 逐条照 `plan-summary.ts:50-59` + `todo-row.tsx:30-50`：
  ///   * 计数 `done` = status=='completed' 的条数、`total` = 全部条数；
  ///   * 命名第一条 in_progress 的 content（trim 后非空才算可用），
  ///     其后追加「 · {content}」（`todo-row.tsx:47`）；
  ///   * content 不可用（缺字段/非字符串/全空白）时只留计数——计数本身是好的。
  /// 文案键 `todo.completed` 的简体中文值逐字取自
  /// `ui-conversation/src/client/locales.ts:303`：`{done}/{total} 已完成`。
  ///
  /// 解析失败（args 非 JSON、todos 不是数组、条目不是对象）一律返回 null，
  /// 由通用摘要兜底——原版 `summarize` 的三处 early return 就是这三档
  /// （`todo-row.tsx:31-43`）。
  String? get _todoSummary {
    final plan = _todoPlan;
    if (plan == null) return null;
    final head = '${plan.done}/${plan.total} 已完成';
    final active = plan.activeContent;
    return active == null ? head : '$head · $active';
  }

  /// 从 `args.todos` 现算出的清单统计；不是 todo_write 或解析不了时为 null。
  TodoPlan? get _todoPlan {
    if (widget.name != 'todo_write') return null;
    final raw = widget.args;
    if (raw == null || raw.trim().isEmpty) return null;
    Object? parsed;
    try {
      parsed = jsonDecode(raw);
    } catch (_) {
      // 参数是模型流式生成中的半截 JSON（原版 `todo-row.tsx:33-38` 同款兜底）。
      return null;
    }
    if (parsed is! Map) return null;
    final todos = parsed['todos'];
    if (todos is! List) return null;
    // 每个条目都必须是对象：原版 `isItem` 只判 object（`todo-row.tsx:16-18`），
    // null 或标量条目不参与计数。
    if (!todos.every((e) => e is Map)) return null;
    var done = 0;
    for (final item in todos.cast<Map>()) {
      if (item['status'] == 'completed') done++;
    }
    final active = todos.where((e) => (e as Map)['status'] == 'in_progress').toList();
    final first = active.isEmpty ? null : (active.first as Map)['content'];
    final named = first is String && first.trim().isNotEmpty;
    return TodoPlan(
      done: done,
      total: todos.length,
      activeContent: named ? first : null,
      activeExtra: named ? active.length - 1 : 0,
    );
  }

  @override
  Widget build(BuildContext context) {
    final pal = widget.pal;
    final reduce = reduceMotionOf(context);
    // 命中区扩到 32（原版行 24 但触屏上 24px 太窄，点不中）：
    // 用外层 SizedBox 撑高，内层仍是随字号轴伸缩的视觉行。
    // 不能写死 32 —— 22 号字时视觉行已经是 24+8=32，再叠上去会把 Row 压扁。
    final double rowLine = ChatMetricsScope.of(context).line(24);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SizedBox(
          height: rowLine > 32 ? rowLine : 32,
          child: Center(child: _header(pal, reduce)),
        ),
        if (_open && _expandable) _body(pal),
      ],
    );
  }

  // ------------------------------------------------------------- 折叠摘要行

  /// 摘要可以点开哪个文件（原版 `openFile` 的 `filePath`/`filePathLine` 两支）。
  ///
  /// 原版判定在 `toolRowModel`（`tool-call-model.ts:272-294`）：只有 file-tool 那几个
  /// variant（read/write/edit）的摘要才是「工作区绝对路径」，而且必须是绝对路径
  /// 才可点（`:384-393` 的 usableArgumentPath）；行号来自 read 的 `offset`
  /// （`read-card-model.ts:85-89` 的 readCallLine）。
  ///
  /// 本工程的工具名与参数键都沿用原版（内核 `engine.cc:6764-6826` 认 read/write/edit
  /// 及其 `_file` 别名、参数键 `file_path`），所以这里按同一份规则取。
  FileLinkTarget? get _fileLink {
    final open = widget.onOpenFile;
    if (open == null) return null;
    if (widget.running || widget.isError) return null;
    final path = _filePathArgument;
    if (path == null) return null;
    // 只认工作区绝对路径（原版 `usableArgumentPath` 的 isAbsoluteWorkspacePath，
    // `tool-call-model.ts:384-386`）：相对路径要先拿会话 cwd 解析，工具行没有。
    if (!isAbsolutePath(path)) return null;
    return FileLinkTarget(path: path, line: _callLine);
  }

  /// 文件类工具参数里的路径（首行）；不是文件工具、或参数里没有路径时为 null。
  ///
  /// 键顺序照原版 `FILE_PATH_KEYS = ['path','file_path']`（`tool-call-model.ts:273`），
  /// 但照抄的是 `argumentSummary` 的读取顺序：那里读的是 `file_path`
  /// （`:287`）。两个键都认，`file_path` 优先（它是原版 read/write/edit 的 schema 键）。
  String? get _filePathArgument {
    if (!isFileTool(widget.name)) return null;
    final raw = widget.args;
    if (raw == null || raw.trim().isEmpty) return null;
    Object? parsed;
    try {
      parsed = jsonDecode(raw);
    } catch (_) {
      // 模型流式生成中的半截 JSON：此时还没有路径可显示。
      return null;
    }
    if (parsed is! Map) return null;
    final path = _firstString(parsed, const ['file_path', 'path']);
    if (path == null) return null;
    // 原版摘要只取首行（`firstLine`，`tool-call-model.ts:289`）。
    final nl = path.indexOf('\n');
    return nl == -1 ? path : path.substring(0, nl);
  }

  /// read 的行号：参数 `offset`（1 起）；其它工具没有行号
  /// （原版 `readCallLine` 只对 read 生效，`read-card-model.ts:85-89`）。
  int? get _callLine {
    if (!widget.name.startsWith('read')) return null;
    final raw = widget.args;
    if (raw == null || raw.trim().isEmpty) return null;
    try {
      final parsed = jsonDecode(raw);
      if (parsed is Map) return _positiveInt(parsed['offset']);
    } catch (_) {
      return null;
    }
    return null;
  }

  /// 点路径摘要：把「该文件该行」交给宿主打开。
  ///
  /// 原版 `ToolRow.tsx:235-241`：有行号就 `onOpenFile(filePath, {line})`，
  /// 没有就只给路径（落在文件开头）。
  void _openLinkedPath(FileLinkTarget link) {
    final open = widget.onOpenFile;
    if (open == null) return;
    if (link.line == null) {
      open(link.path);
    } else {
      open(link.path, line: link.line);
    }
  }

  Widget _header(DshPalette pal, bool reduce) {
    // 摘要取「工具自己算的那句」优先：原版每个具名 toolview 用自己派生的
    // summary 覆盖通用摘要（todo-row.tsx:58 的 `summarize(...) ?? model.summary`）。
    final summary = _todoSummary ?? _summary;
    final exitLabel = _exitLabel;
    final suffix = _summarySuffix;
    // 可点的路径摘要：原版只在摘要本身就是一条工作区绝对路径、且宿主给了
    // onOpenFile 时才画成按钮（ToolRow.tsx:235-241 的 openFile、:281-293 的渲染）。
    final link = _fileLink;
    // 原版工具行的 chrome 全部骑 body 的 px delta（ToolRow.module.css:1-7 的注释：
    // 共享 DisclosureRow 的「行高与 leading glyph 按 body px delta 缩放」）：
    // 行高 calc(24px + content-delta)、图标位 16+delta、glyph 14+delta；
    // 标题与摘要走次级轴（:41-42 / :54-55 / :108-109 / :122-123）：
    // 字号 var(--dsh-content-font-size-secondary)、行高 calc(24px + content-delta)。
    final ChatMetrics metrics = ChatMetricsScope.of(context);
    final double leading = metrics.size(16);
    final double glyph = metrics.size(14);
    final double textSize = metrics.secondarySize(13);
    final double rowLine = metrics.line(24);
    return GestureDetector(
      onTap: _expandable ? () => setState(() => _open = !_open) : null,
      behavior: HitTestBehavior.opaque,
      child: SizedBox(
        // 24px 一行（随字号轴伸缩），且**没有**底部分隔线：DisclosureRow。
        height: rowLine,
        child: Row(
          children: [
            // 16px 图标位内放 14px 图标，右间距 6。
            SizedBox(
              width: leading,
              height: leading,
              child: Center(
                child: Icon(
                  toolIconFor(widget.name),
                  size: glyph,
                  color: pal.labelTertiary,
                ),
              ),
            ),
            const SizedBox(width: 6),
            Text(
              toolTitleFor(widget.name),
              style: DshText.secondary.copyWith(
                color: pal.labelTertiary,
                fontSize: textSize,
                height: rowLine / textSize,
              ),
            ),
            if (summary.isNotEmpty) ...[
              // 2×2 圆点，四周各 8（原版用 margin: 0 8 表达这两段间距）。
              Container(
                width: 2,
                height: 2,
                margin: const EdgeInsets.symmetric(horizontal: 8),
                decoration: BoxDecoration(
                  color: pal.labelCaption,
                  borderRadius: BorderRadius.circular(1),
                ),
              ),
              Expanded(
                child: link == null
                    ? Text(
                        summary,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: DshText.secondary.copyWith(
                          // 失败行的摘要整条转错误色：ToolRow.module.css:166-168。
                          color: widget.isError
                              ? DshColors.error
                              : pal.labelTertiary,
                          fontSize: textSize,
                          height: rowLine / textSize,
                        ),
                      )
                    // 路径摘要：原版 `.fileLink` 是「同样字号 + 常驻点线下划线」，
                    // 收缩到路径文字为止（ToolRow.module.css:91-111、:138-146）。
                    : GestureDetector(
                        onTap: () => _openLinkedPath(link),
                        behavior: HitTestBehavior.opaque,
                        child: Text(
                          summary,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: DshText.secondary.copyWith(
                            color: pal.labelTertiary,
                            fontSize: textSize,
                            height: rowLine / textSize,
                            decoration: TextDecoration.underline,
                            decorationStyle: TextDecorationStyle.dotted,
                            decorationColor: pal.labelTertiary,
                            decorationThickness: 1,
                          ),
                        ),
                      ),
              ),
            ] else
              const Spacer(),
            // 退出码胶囊：原版 `ToolRow.tsx:320` 在摘要之后、suffix 之前画
            // `ExitCodeBadge`（中性胶囊 + 4px 失败点，`ExitCodeBadge.tsx:10-16`、
            // `ExitCodeBadge.module.css:1-14` 的 margin-left 8 / gap 5）。
            if (exitLabel != null) ...[
              const SizedBox(width: 8),
              _ExitCodeBadge(pal: pal, label: exitLabel),
            ],
            // 摘要后缀：留在行内、不参与上面的省略（ToolRow.module.css:45-56）。
            if (suffix != null)
              Text(
                suffix,
                style: DshText.secondary.copyWith(
                  color: pal.labelTertiary,
                  fontSize: textSize,
                  height: rowLine / textSize,
                ),
              ),
            if (_expandable) ...[
              const SizedBox(width: 8),
              // 展开态指示：宽 14 的 chevron，120ms 翻转成向上。
              AnimatedRotation(
                turns: _open ? 0.5 : 0,
                duration: reduce ? Duration.zero : const Duration(milliseconds: 120),
                curve: Curves.easeOut,
                child: Icon(
                  Icons.expand_more,
                  // 原版 DisclosureRow 的 chevron 也按 14+delta 缩放。
                  size: glyph,
                  color: pal.labelCaption,
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  // ------------------------------------------------------------- 展开体

  Widget _body(DshPalette pal) {
    final args = widget.args?.trim() ?? '';
    final result = widget.result?.trim() ?? '';
    // 左缩进 22 = 16 图标位 + 6 间距，与标题文字起点对齐；两端都随
    // content-delta 伸缩，所以缩进也要同轴（ReasoningRow.module.css:75 同款）。
    final ChatMetrics metrics = ChatMetricsScope.of(context);
    return Padding(
      padding: EdgeInsets.only(left: metrics.line(22), top: 4, bottom: 4),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (args.isNotEmpty)
            _block(
              pal,
              '参数',
              SelectableText(args, style: _bodyStyle(pal, mono: true)),
            ),
          if (widget.running)
            _block(pal, '结果', const _JumpingDots())
          else if (result.isNotEmpty)
            _block(
              pal,
              '结果',
              SelectableText(
                result,
                style: _bodyStyle(pal, error: widget.isError),
              ),
              error: widget.isError,
            ),
          // diff 卡：原版写了文件的工具会在结果区叠一张变更卡
          // （`diff-card-model.ts` 的 DiffCardModel）。
          if (!widget.running && (widget.diffs?.isNotEmpty ?? false))
            Padding(
              padding: const EdgeInsets.only(bottom: 6),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    '变更',
                    // 与上方的 .ioSection 小标题同档（code-block-small）。
                    style: TextStyle(
                      fontSize: metrics.codeSize(11),
                      height: metrics.codeSize(16) / metrics.codeSize(11),
                      color: pal.labelCaption,
                    ),
                  ),
                  const SizedBox(height: 2),
                  DiffCard(pal: pal, diffs: widget.diffs!),
                ],
              ),
            ),
        ],
      ),
    );
  }

  /// 卡片内文字：等宽 12/18（参数）或正文 12/18（结果）。
  ///
  /// 原版卡片字体是 `--dsw-font-markdown-code-block-small`
  /// （`gradient-shadow-text.css:178-183`：字号 `var(--dsh-code-font-size, 11px)`、
  /// 行高 `calc(16px + var(--dsh-code-font-delta))`），文字色 label-secondary。
  /// 这里的 12/18 基准与原版 11/16 的差异属既有已知偏差（不在本次字号轴范围内），
  /// 本次只把**差量**接上代码轴，避免改字号时卡片文字不跟随。
  TextStyle _bodyStyle(DshPalette pal, {bool mono = false, bool error = false}) {
    final ChatMetrics metrics = ChatMetricsScope.of(context);
    final base = mono ? DshText.code : DshText.caption;
    return base.copyWith(
      fontSize: metrics.codeSize(12),
      height: metrics.codeSize(18) / metrics.codeSize(12),
      color: error ? DshColors.error : pal.labelSecondary,
    );
  }

  /// 一个带小标题的底色块（原版 .ioSection：标签 + 卡片正文）。
  Widget _block(DshPalette pal, String label, Widget content, {bool error = false}) {
    // 小标题同样是 code-block-small 档（字号 = 代码设置值、行高 16+code-delta），
    // 与卡片正文共用一条代码轴。
    final ChatMetrics metrics = ChatMetricsScope.of(context);
    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            label,
            style: TextStyle(
              fontSize: metrics.codeSize(11),
              height: metrics.codeSize(16) / metrics.codeSize(11),
              color: pal.labelCaption,
            ),
          ),
          const SizedBox(height: 2),
          Container(
            width: double.infinity,
            // 单段最高 150，超出在卡片内滚动：ToolRow.module.css:266。
            constraints: const BoxConstraints(maxHeight: 150),
            padding: const EdgeInsets.all(8),
            decoration: BoxDecoration(
              // 底 `--dsw-alias-markdown-code-block`：亮 nb50 / 暗 nb900
              // （design-platform.css:267 / :419）；错误块换成 6% 红。
              color: error
                  ? DshColors.error.withValues(alpha: 0.06)
                  : (pal.dark ? DshColors.nb900 : DshColors.nb50),
              borderRadius: BorderRadius.circular(DshRadius.sm),
            ),
            child: SingleChildScrollView(child: content),
          ),
        ],
      ),
    );
  }
}

/// 退出码胶囊：原版 `ExitCodeBadge`。
///
/// 结构照 `ExitCodeBadge.tsx:10-16`：中性 `Tag` 里放一枚 4×4 失败圆点 + 文案。
/// 几何照 `Tag.module.css:4-14`（圆角 999、padding 1/8、11/17、w500）与
/// `ExitCodeBadge.module.css:1-14`（左间距 8、点与文字间距 5、点 4×4 圆形、
/// 底色取 `--dsw-alias-state-error-primary`）。
/// 中性 tone 的配色照 `Tag.module.css:26-29`：底 `bg-module-platform`、字 `label-secondary`。
class _ExitCodeBadge extends StatelessWidget {
  const _ExitCodeBadge({required this.pal, required this.label});

  final DshPalette pal;
  final String label;

  @override
  Widget build(BuildContext context) {
    final ChatMetrics metrics = ChatMetricsScope.of(context);
    final double size = metrics.secondarySize(11);
    final double line = metrics.secondaryLine(17);
    // `--dsw-alias-state-error-primary`：亮色 red-600 rgb(236,19,19)、
    // 暗色 red-400 rgb(242,90,90)（design-platform.css:288 与 :440 两处定义）。
    // 这与项目里既有的 `_stateErrorPrimary(pal)` 取值一致，
    // 不要用 `DshColors.error`（那是另一个 token，颜色不相等）。
    final Color errorPrimary =
        pal.dark ? const Color(0xFFF25A5A) : const Color(0xFFEC1313);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 1),
      decoration: BoxDecoration(
        color: pal.modulePlatform,
        borderRadius: BorderRadius.circular(999),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          // 失败点：4×4 圆形，`--dsw-alias-state-error-primary`。
          Container(
            width: 4,
            height: 4,
            decoration: BoxDecoration(
              color: errorPrimary,
              shape: BoxShape.circle,
            ),
          ),
          const SizedBox(width: 5),
          Text(
            label,
            maxLines: 1,
            style: TextStyle(
              fontSize: size,
              height: line / size,
              fontWeight: FontWeight.w500,
              color: pal.labelSecondary,
            ),
          ),
        ],
      ),
    );
  }
}

/// 运行中的三个跳动圆点：原版此时在输出位显示加载态。
class _JumpingDots extends StatefulWidget {
  const _JumpingDots();

  @override
  State<_JumpingDots> createState() => _JumpingDotsState();
}

class _JumpingDotsState extends State<_JumpingDots>
    with SingleTickerProviderStateMixin {
  late final AnimationController _c = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1200),
  )..repeat();

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final pal = DshPalette.of(context);
    return AnimatedBuilder(
      animation: _c,
      builder: (context, _) {
        return Row(
          mainAxisSize: MainAxisSize.min,
          children: List.generate(3, (i) {
            final phase = (_c.value + i * 0.2) % 1.0;
            final alpha = 0.35 + 0.65 * (1 - (phase - 0.5).abs() * 2);
            return Container(
              margin: const EdgeInsets.only(right: 3),
              width: 5,
              height: 5,
              decoration: BoxDecoration(
                color: pal.labelTertiary.withValues(alpha: alpha),
                shape: BoxShape.circle,
              ),
            );
          }),
        );
      },
    );
  }
}
