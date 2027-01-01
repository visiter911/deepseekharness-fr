/// 过程分组（原版 `process-groups`）与过程活动摘要（原版 `process-activity`）的
/// 手机端口径。
///
/// 原版依据（逐条照抄，不自创）：
///   * `dsh-client-ui-chat/src/client/conversation-nodes/process-groups.ts:120-171`
///     —— 分组的 rebuild 规则（本文件 [buildProcessGroups] 逐段对照）；
///   * `process-groups.ts:129-144` —— flush 与组键
///     `JSON.stringify(['process', first.key, first.groupPart ?? null])`；
///   * `dsh-client-ui-chat/src/client/conversation-nodes/process-activity.ts:9-23`
///     —— 工具名 → 类别（本文件 [processActivityOfTool]）；
///   * `process-activity.ts:136-170` —— 类别排名：按 distinct callId 去重、同数按首现、
///     全 context 时单记 `context` 计数 = 成员数；
///   * `process-activity.ts:25-170` —— 运行中详情（字段优先级 + 160 字素截断）；
///   * `dsh-client-ui-chat/src/client/chat/step-process.ts:11-28` —— 组标题组合规则；
///   * `dsh-client-ui-chat/src/client/contract/group-tree.ts:25-37` —— groupTree 深度表；
///   * `conversation-nodes/README.zh.md:179-187,210-219` —— 组标题组合与归属表；
///   * `locale.ts:8-54,183` —— 全部中文文案（`message.stepProcess.*`）逐字照抄。
library;

import 'package:characters/characters.dart';

import 'dart:convert';

import 'models.dart' show ChatRow, ChatRowKind;
import '../ui/chat_row.dart' show reasoningText;
import '../ui/step_process_row.dart' show StepActivity, activityOfTool;

/// 过程类别，原版 `ProcessActivity`（`contract/process-groups.ts:4-5`）。
///
/// 原版这里是**字符串联合**（`'read' | 'readImage' | … | 'context'`），类别值同时
/// 用作 locale 键后缀（`message.stepProcess.done.` + kind）。本端用 [StepActivity]
/// 的 typedef 别名而不是另造一套枚举：让「活动 → 图标」「活动 → 正在…文案」这条
/// 既有通路原样复用，两边不会出现两套词表。
typedef ProcessActivity = StepActivity;

/// 类别 → 原版字面值（`ProcessActivity` 字符串联合的成员名）。
///
/// 枚举成员名与原版字面值不同的只有 `thinking`（原版没有这个字面值，它是
/// `ProcessActivitySummary.running === undefined` 时的兜底，见 `ChatGroupSeat.tsx:105`）。
String processActivityKey(ProcessActivity kind) {
  switch (kind) {
    case StepActivity.thinking:
      return 'thinking';
    case StepActivity.read:
      return 'read';
    case StepActivity.readImage:
      return 'readImage';
    case StepActivity.write:
      return 'write';
    case StepActivity.search:
      return 'search';
    case StepActivity.edit:
      return 'edit';
    case StepActivity.commands:
      return 'commands';
    case StepActivity.code:
      return 'code';
    case StepActivity.webSearch:
      return 'webSearch';
    case StepActivity.webFetch:
      return 'webFetch';
    case StepActivity.subagents:
      return 'subagents';
    case StepActivity.plan:
      return 'plan';
    case StepActivity.questions:
      return 'questions';
    case StepActivity.tools:
      return 'tools';
    case StepActivity.context:
      // 全 Context 组（README.zh.md:177）
      return 'context';
  }
}

/// 类别排名的单项（原版 `counts` 的元素，`contract/process-groups.ts:12`）。
class ProcessActivityCount {
  const ProcessActivityCount(this.kind, this.count);

  final ProcessActivity kind;

  /// distinct 调用数（或全 context 组的成员数，`process-activity.ts:163`）。
  final int count;

  @override
  bool operator ==(Object other) =>
      other is ProcessActivityCount &&
      other.kind == kind &&
      other.count == count;

  @override
  int get hashCode => Object.hash(kind, count);
}

/// 一组过程的活动摘要（原版 `ProcessActivitySummary`，
/// `contract/process-groups.ts:11-17`）。
class ProcessActivitySummary {
  const ProcessActivitySummary({
    this.counts = const <ProcessActivityCount>[],
    this.running,
    this.runningDetail = '',
    this.preparing = false,
  });

  /// 按 distinct 计数降序、同数按首现顺序（`process-activity.ts:165`）。
  final List<ProcessActivityCount> counts;

  /// 当前正在跑的工具类别；null 表示没有运行中的工具
  /// （原版 `RunningProcessActivity | undefined`，`contract:6-8` —— 不含 context）。
  final ProcessActivity? running;

  /// 运行中任务的一行详情（原版 `runningDetail`，截断口径见 [normalizeLiveToolText]）。
  final String runningDetail;

  /// 运行中工具还没有走到 `tool/call`（原版 `preparing?: true`，
  /// `process-activity.ts:142,149-153`）。本内核的 `tool/call` 事件就是「已派发」，
  /// 不存在这个中间态，所以恒 false —— 保留字段是为了组头文案分支与原版同形。
  final bool preparing;

  @override
  bool operator ==(Object other) {
    if (other is! ProcessActivitySummary) return false;
    if (other.running != running ||
        other.runningDetail != runningDetail ||
        other.preparing != preparing ||
        other.counts.length != counts.length) {
      return false;
    }
    for (var i = 0; i < counts.length; i++) {
      if (counts[i] != other.counts[i]) return false;
    }
    return true;
  }

  @override
  int get hashCode => Object.hash(
        running,
        runningDetail,
        preparing,
        Object.hashAll(counts),
      );
}

/// 一个过程组（原版 `GroupSnapshot<ProcessGroupData>` 的等价物）。
class ProcessGroup {
  const ProcessGroup({
    required this.key,
    required this.turn,
    required this.members,
    required this.summary,
    required this.closed,
  });

  /// 组键：原版 `JSON.stringify(['process', first.key, first.groupPart ?? null])`
  /// （`process-groups.ts:133`），这里产出的字符串与它同形状。
  final String key;

  /// 组归属轮次（手机端的 [ChatRow.turnId] 键，原版是数字 turn，语义相同）。
  final String turn;

  /// 组成员行 id（原版 `NodeReference[]`）。
  final List<String> members;

  /// 组内活动摘要（组 closed 时 running / runningDetail 清空，
  /// 原版 `process-groups.ts:71`）。
  final ProcessActivitySummary summary;

  /// 这段内容是否已经结束（原版 `closed`：**不是** UI 开合态，见 README.zh.md:206）。
  final bool closed;
}

/// 分组结果的根引用（原版 `RenderEntry`，`process-groups.ts:6`）。
sealed class ProcessRoot {
  const ProcessRoot();
}

/// 独立行（原版 `{ kind: 'node', key }`）。
class ProcessNodeRoot extends ProcessRoot {
  const ProcessNodeRoot(this.rowId);

  final String rowId;
}

/// 过程组（原版 `{ kind: 'group', key }`）。
class ProcessGroupRoot extends ProcessRoot {
  const ProcessGroupRoot(this.groupKey);

  final String groupKey;
}

/// 一行是否属于过程组（原版「groupTree 比 `process` 更内层或没有 groupTree」那一支，
/// `group-tree.ts:27-37` 的 `isAtOrOutside(node, 'process')`）。
///
/// 归属表（`conversation-nodes/README.zh.md:210-219` + 各 Definition 的 groupTree
/// 实参，已逐条核过）：
///   * `tool-call` → 不传 groupTree（`tool.ts:351`）→ **入组**；
///   * `assistant-step` → 不传（`assistant.ts:363`）→ 思考入组、回复出组；
///   * `compaction` / `command` / `manual-compaction` / `unknown` → 不传
///     （`compaction.ts:55`、`command.ts:208,214`、`fallback.ts:32`）→ 入组；
///   * `model-retry` → `process`（`retry.ts:87`）→ 切组；
///   * `turn-error` / `turn-max-tokens` / `turn-tail` / `turn-process` → `turn`
///     （`turn-error.ts:110`、`turn-max-tokens.ts:72`、`turn-tail.ts:138`、
///     `turn-process.ts:339`）→ 切组；
///   * `user` / `steering` / `turn-trigger` → `input` / `exchange`
///     （`message.ts:142,156`）→ 切组；
///   * `system-prompt` → hidden，不进分组输入（`request-prompt.ts:83` +
///     `chat-visibility.ts:19`）。
///
/// 手机端的行种类到原版节点的映射同表：
///   * [ChatRowKind.toolCall] → `tool-call`（入组）；
///   * [ChatRowKind.reasoning] → `assistant-step` 的 reasoning 引用（入组）；
///   * [ChatRowKind.compaction] / [ChatRowKind.changes] → 原版无 groupTree（入组）；
///   * [ChatRowKind.assistant] → `assistant-step` 的 response 引用（**出组并 flush**）；
///   * [ChatRowKind.user] / [ChatRowKind.notice] / [ChatRowKind.failure] /
///     [ChatRowKind.context] / [ChatRowKind.toolResult] / [ChatRowKind.turnProcess] /
///     [ChatRowKind.processGroup] → 切组（独立根引用）。
bool isProcessMember(ChatRowKind kind) {
  switch (kind) {
    case ChatRowKind.toolCall:
    case ChatRowKind.reasoning:
    case ChatRowKind.compaction:
    case ChatRowKind.changes:
      return true;
    case ChatRowKind.assistant:
    case ChatRowKind.user:
    case ChatRowKind.notice:
    case ChatRowKind.failure:
    case ChatRowKind.context:
    case ChatRowKind.toolResult:
    case ChatRowKind.turnProcess:
    case ChatRowKind.processGroup:
    // 未知 surface 事件的兜底卡（原版 `fallback.ts:16-33`）不进过程组：
    // 原版 `register.ts:35` 把它注册成**兜底**，`chatNode` 也不带
    // `groupTree`（`fallback.ts:32`），所以它是独立根引用、且要切组。
    case ChatRowKind.unknownSurface:
      return false;
  }
}

/// 一行的活动类别（原版 `activity(name)`，`process-activity.ts:9-23`）。
///
/// 原版按**工具语义**分类，不按名字字面；未知工具归 `tools`。本内核的工具名集合
/// 见 `dsh-core-cpp/src/core/engine.cc`（`shell` / `pwsh` / `shell_background` /
/// `read` / `read_image` / `grep` / `glob` / `write` / `edit` / `apply_patch` /
/// `todo_write` / `web_search` / `web_fetch` / `ask_user_question` / `subagent*` /
/// `skill` / `generate_image` 等），映射逐条照抄原版 `:10-22`（含
/// `name.endsWith('_inspect')` 与 `name.startsWith('terminal_')` 两条前缀规则）。
ProcessActivity processActivityOfTool(String name) => activityOfTool(name);

/// 运行中详情的字段优先级（原版 `LIVE_TOOL_DETAIL_KEYS`，
/// `process-activity.ts:28-31`，逐字照抄顺序）。
const List<String> kLiveToolDetailKeys = <String>[
  'title',
  'description',
  'objective',
  'task',
  'task_name',
  'name',
  'question',
  'questions',
  'prompt',
  'message',
  'command',
  'cmd',
  'queries',
  'query',
  'pattern',
  'url',
  'uri',
  'file_path',
  'path',
  'target',
  'action',
  'status',
];

/// 详情最大字符数（原版 `LIVE_TOOL_DETAIL_MAX_CHARS = 160`，
/// `process-activity.ts:25`）。
const int kLiveToolDetailMaxChars = 160;

/// 按**字素簇**截断（原版 `Intl.Segmenter` 等价物）。
///
/// 原版 `process-activity.ts:42-49` 用 `Intl.Segmenter(undefined, {granularity:'grapheme'})`
/// 逐段累到 `LIVE_TOOL_DETAIL_MAX_CHARS`，满了就退回 `max-1` 个并加省略号。
/// Dart 侧的等价物是 `characters` 包的 [Characters]（按扩展字素簇切，代理对与大写
/// 组合都不拆）。用它而不是 `String.length`：后者按 UTF-16 码元算，emoji 与
/// 组合字符会被算成 2+ 个字符，截断会切在簇中间。
///
/// @param text 已折叠空白的文本
/// @param maxChars 允许的最大字素数
/// @param ellipsis 超限时追加的省略号（原版是单个 `…`）
String truncateGraphemes(String text, int maxChars, {String ellipsis = '…'}) {
  final chars = text.characters;
  if (chars.length <= maxChars) return text;
  // 原版把省略号算在 maxChars 里（`chars.slice(0, max-1).join('').trimEnd() + '…'`）
  final head = chars.take(maxChars - ellipsis.characters.length).toString().trimRight();
  return '$head$ellipsis';
}

/// 单行详情归一化（原版 `normalizeLiveToolText`，`process-activity.ts:38-52`）：
/// 空白折叠成单空格并 trim；超过 160 个**字素**就截到 159 个 + 省略号。
String normalizeLiveToolText(String text) {
  final normalized = text.replaceAll(RegExp(r'\s+'), ' ').trim();
  if (normalized.characters.length <= kLiveToolDetailMaxChars) return normalized;
  return truncateGraphemes(normalized, kLiveToolDetailMaxChars);
}

/// 字段值的详情（原版 `normalizeLiveToolDetail`，`process-activity.ts:54-61`）：
/// 字符串直接用；全字符串的数组用 `', '` 连接（对应原版 `value.join(', ')`）；
/// 其它一律空串。
String normalizeLiveToolDetailValue(Object? value) {
  if (value is String) return normalizeLiveToolText(value);
  if (value is List && value.every((e) => e is String)) {
    return normalizeLiveToolText(value.cast<String>().join(', '));
  }
  return '';
}

/// `questions` 字段的特殊取值（原版 `questionDetail`，
/// `process-activity.ts:86-94`）：数组里第一个带非空 `question` 的条目。
String questionDetailValue(Object? value) {
  if (value is! List) return '';
  for (final item in value) {
    if (item is! Map) continue;
    final detail = normalizeLiveToolDetailValue(item['question']);
    if (detail != '') return detail;
  }
  return '';
}

/// 从工具参数里取一行详情（原版 `liveToolDetail`，`process-activity.ts:119-128`）。
///
/// 原版按 [kLiveToolDetailKeys] 的**优先级顺序**取第一个「存在且有文本」的字段；
/// 一个都没有时，只在参数已封闭的情况下回落成工具名（原版 `:127` 的
/// `args.closed() ? normalizeLiveToolDetail(name) : ''`）。本端工具参数是
/// `tool/call` 事件里的**完整** `arguments` JSON 字符串（内核一次发全，不是流式
/// 片段），所以「封闭」恒为真 —— 兜底分支恒可用，不需要原版那套
/// `textPrefix` / `stringExceeds` 的流式读法（`process-activity.ts:63-84`
/// 整段是流式参数的实现细节，本端无对应输入）。
String liveToolDetail(String name, Map<String, dynamic> args) {
  for (final key in kLiveToolDetailKeys) {
    if (!args.containsKey(key)) continue;
    final value = args[key];
    final detail = key == 'questions'
        ? questionDetailValue(value)
        : _argumentTextDetail(value) ?? normalizeLiveToolDetailValue(value);
    if (detail != '') return detail;
  }
  return normalizeLiveToolDetailValue(name);
}

/// 字符串值的详情；非字符串时返回 null（原版 `argumentTextDetail(args, key)` 只处理
/// 字符串字段，其余交给 `normalizeLiveToolDetail(args.value(key))`）。
String? _argumentTextDetail(Object? value) =>
    value is String ? normalizeLiveToolText(value) : null;

/// 解析工具参数 JSON；解析失败返回空表（原版参数是结构化 `ToolArgs`，
/// 本端拿到的是字符串，坏 JSON 当「没有详情」）。
Map<String, dynamic> parseToolArguments(String? arguments) {
  final text = arguments;
  if (text == null || text.isEmpty) return const <String, dynamic>{};
  try {
    final decoded = jsonDecode(text);
    return decoded is Map<String, dynamic> ? decoded : const <String, dynamic>{};
  } catch (_) {
    return const <String, dynamic>{};
  }
}

/// 一组成员的活动摘要（原版 `processActivity(nodes)`，`process-activity.ts:136-170`）。
///
/// 原版输入是 Chat Node（含 `tool-call` 的递归子调用树与 `status`），本端输入是
/// 用于分组的行：
///   * 工具行 → 归类 + 计数（按 `callId` 去重，`process-activity.ts:144-145`）；
///   * 运行中的工具行（`running == true`）→ 最新一条成为 `running`
///     （原版 `:149-155`：`tool.time >= runningTime` 才覆盖）；
///   * 组里没有任何运行中工具 → 详情回落成「最新运行中思考块的最后一段首行」
///     （原版 `liveReasoningDetail`，`process-activity.ts:96-111`）。
ProcessActivitySummary summarizeProcess(List<ChatRow> members) {
  final counts = <ProcessActivity, int>{};
  final firstIndex = <ProcessActivity, int>{};
  final seenCallIds = <String>{};
  ProcessActivity? running;
  String runningDetail = '';
  var runningTime = -1;

  for (final row in members) {
    if (row.kind != ChatRowKind.toolCall) continue;
    final callId = _callIdOf(row);
    if (callId.isNotEmpty && !seenCallIds.add(callId)) continue;
    final kind = activityOfTool(row.toolName ?? '');
    if (row.running && (row.timeMs ?? 0) >= runningTime) {
      running = kind;
      runningTime = row.timeMs ?? 0;
      runningDetail = liveToolDetail(
        row.toolName ?? '',
        parseToolArguments(row.toolArgs),
      );
    }
    firstIndex.putIfAbsent(kind, () => counts.length);
    counts[kind] = (counts[kind] ?? 0) + 1;
  }

  // 没有运行中工具时，详情取最新运行中思考块的最后一段（原版 `:162`）。
  if (running == null) {
    runningDetail = _liveReasoningDetail(members);
  }

  final ranked = <ProcessActivityCount>[
    for (final kind in firstIndex.keys)
      ProcessActivityCount(kind, counts[kind] ?? 0),
  ];
  // 原版 `:165` 的排序：计数降序；同数时保持「首现」顺序 ——
  // Dart 的 sort 不保证稳定，所以显式按 (count, 首现下标) 比较。
  ranked.sort((a, b) {
    final byCount = b.count.compareTo(a.count);
    if (byCount != 0) return byCount;
    return firstIndex[a.kind]!.compareTo(firstIndex[b.kind]!);
  });

  return ProcessActivitySummary(
    counts: ranked,
    running: running,
    runningDetail: runningDetail,
  );
}

/// 行 id → callId。工具行的 id 是 `tool:` + callId（`client.dart` 的 tool/call 分支），
/// 去掉前缀就是原版 `ToolCallBlock.callId`。
String _callIdOf(ChatRow row) {
  final id = row.id;
  return id.startsWith('tool:') ? id.substring(5) : id;
}

/// 运行中思考的详情（原版 `liveReasoningDetail`，`process-activity.ts:96-111`）：
/// 从后往前找**运行中**的思考行，取其 `reasoningText` 的最后一段非空首行。
///
/// 本端没有「assistant-step 的 status」这种聚合态，等价判据是 [ChatRow.running]
/// （流式期间为真，见 `client.dart` 的 assistant-stream 分支）。`reasoningText`
/// 与段落切分逐行照抄 `chat_row.dart` 的同名函数（原版 `reasoning-text.ts`，
/// 已在那边逐行移植），这里直接复用。
String _liveReasoningDetail(List<ChatRow> members) {
  for (var i = members.length - 1; i >= 0; i--) {
    final row = members[i];
    if (row.kind != ChatRowKind.reasoning || !row.running) continue;
    final paragraphs =
        reasoningText(row.reasoning).split(RegExp(r'\r?\n[\t ]*\r?\n'));
    for (var p = paragraphs.length - 1; p >= 0; p--) {
      final detail = normalizeLiveToolDetailValue(
        paragraphs[p].replaceAll('**', ''),
      );
      if (detail != '') return detail;
    }
  }
  return '';
}

/// 组标题：**已结束**组的完成摘要（原版 `processTitle`，`step-process.ts:11-28`）。
///
/// 规则（README.zh.md:179-187 逐条）：
///   * 取排名前三的类别映射 `message.stepProcess.done.*`；
///   * 零个类别 → `message.stepProcess.done.thinking`「已完成分析」；
///   * 一个 → 直接用；
///   * 两个 → `joinTwo`「{first}并{second}」；两项都以 `sharedPrefix`「已」开头时
///     **省掉第二项开头的「已」**（原版 `:21-24`）；
///   * 三个 → 用中文逗号「，」连接；
///   * 超过三个 → 只取前三项，套 `more`「{title}等」。
///
/// 原版 `:18` 的 `continuation`（英文首字母小写）在中文下是恒等变换
/// （`charAt(0).toLowerCase()` 对汉字无作用），照抄后行为一致。
String processTitle(ProcessActivitySummary summary) {
  final labels = summary.counts.take(3).map((c) => processDoneLabel(c.kind)).toList();
  if (labels.isEmpty) return kProcessDoneThinking;
  final first = labels[0];
  if (labels.length == 1) return first;
  String continuation(String label) => label;
  final second = labels[1];
  if (labels.length == 2) {
    const prefix = kProcessSharedPrefix;
    final shared = prefix.isNotEmpty &&
        first.startsWith(prefix) &&
        second.startsWith(prefix);
    final tail = continuation(shared ? second.substring(prefix.length) : second);
    return kProcessJoinTwo
        .replaceAll('{first}', first)
        .replaceAll('{second}', tail);
  }
  final title = <String>[first, ...labels.skip(1).map(continuation)]
      .join(kProcessComma);
  return summary.counts.length > 3
      ? kProcessMore.replaceAll('{title}', title)
      : title;
}

/// 未结束组的组头文案（原版 `ChatGroupSeat.tsx:110-114`）。
///
/// 原版两支：
///   * closed → [processTitle]（完成摘要）；
///   * 未 closed → `preparing` 时 `message.stepProcess.prepare.*`，否则
///     `message.stepProcess.*`（「正在…」）；没有运行中活动时是
///     `message.stepProcess.thinking`「正在分析请求」（原版 `ChatGroupSeat.tsx:105`
///     的 `data?.summary.running ?? 'thinking'`）。
///
/// 详情追加（标准/详细档）由调用方按「label + 分隔符 + detail」拼（原版 `:113-114`），
/// 分隔符是 `message.turnProcess.separator`（locale.ts:183 = 前后各一个空格）。
String processLiveLabel(ProcessActivitySummary summary) {
  final running = summary.running ?? StepActivity.thinking;
  if (summary.preparing) return processPreparingLabel(running);
  // 原版 rc2 `chat/step-process.ts:46-60` 的 thinkingTitle：没有工具在跑时
  // 不再是「正在分析请求」，而是「{已完成工作}，正在思考下一步」——
  // 首个类别缺席或只有 context 时仍回落 `message.stepProcess.thinking`。
  if (running == StepActivity.thinking) return processThinkingTitle(summary);
  return processActiveLabel(running);
}

/// 「没有工具在跑」时的组头文案（原版 `thinkingTitle`，`chat/step-process.ts:46-60`）。
///
/// 原版逐支：
///   * `counts[0] === undefined || counts[0].kind === 'context'` →
///     `message.stepProcess.thinking`「正在分析请求」；
///   * 否则 → `message.stepProcess.thinkingNext`「{title}，正在思考下一步」，
///     `{title}` 是**已完成摘要** [processTitle] 的结果（不是「正在…」文案）。
String processThinkingTitle(ProcessActivitySummary summary) {
  final counts = summary.counts;
  if (counts.isEmpty || counts.first.kind == StepActivity.context) {
    return kProcessThinking;
  }
  return processThinkingNext.replaceAll('{title}', processTitle(summary));
}

/// `message.stepProcess.thinking`（locale.ts:8，逐字照抄）。
const String kProcessThinking = '正在分析请求';

/// `message.stepProcess.thinkingNext`（原版 rc2 `ui-chat/src/client/locale.ts:9`，逐字照抄）。
const String processThinkingNext = '{title}，正在思考下一步';

/// `message.stepProcess.*`（「正在…」组头文案，locale.ts:8-21，逐字照抄）。
String processActiveLabel(ProcessActivity kind) {
  switch (kind) {
    case StepActivity.thinking:
      return '正在分析请求';
    case StepActivity.read:
      return '正在读取文件';
    case StepActivity.readImage:
      return '正在读取图片';
    case StepActivity.write:
      return '正在写入文件';
    case StepActivity.search:
      return '正在搜索代码';
    case StepActivity.edit:
      return '正在编辑文件';
    case StepActivity.commands:
      return '正在运行命令';
    case StepActivity.code:
      return '正在运行代码';
    case StepActivity.webSearch:
      return '正在搜索网页';
    case StepActivity.webFetch:
      return '正在访问网页';
    case StepActivity.subagents:
      return '正在协调子智能体';
    case StepActivity.plan:
      return '正在更新计划';
    case StepActivity.questions:
      return '等待你的操作';
    case StepActivity.tools:
      return '正在调用工具';
    case StepActivity.context:
      // 原版没有 running 态 context 文案（只有 done.context，locale.ts:50）
      return '正在分析请求';
  }
}

/// `message.stepProcess.prepare.*`（「准备…」组头文案，locale.ts:23-35，逐字照抄）。
String processPreparingLabel(ProcessActivity kind) {
  switch (kind) {
    case StepActivity.thinking:
      return '准备调用工具';
    case StepActivity.read:
      return '准备读取文件';
    case StepActivity.readImage:
      return '准备读取图片';
    case StepActivity.write:
      return '准备写入文件';
    case StepActivity.search:
      return '准备搜索代码';
    case StepActivity.edit:
      return '准备编辑文件';
    case StepActivity.commands:
      return '准备运行命令';
    case StepActivity.code:
      return '准备运行代码';
    case StepActivity.webSearch:
      return '准备搜索网页';
    case StepActivity.webFetch:
      return '准备访问网页';
    case StepActivity.subagents:
      return '准备协调子智能体';
    case StepActivity.plan:
      return '准备更新计划';
    case StepActivity.questions:
      return '准备提问';
    case StepActivity.tools:
      return '准备调用工具';
    case StepActivity.context:
      return '正在分析请求';
  }
}

/// `message.stepProcess.done.*`（已结束组完成摘要，locale.ts:36-50，逐字照抄）。
String processDoneLabel(ProcessActivity kind) {
  switch (kind) {
    case StepActivity.thinking:
      return kProcessDoneThinking;
    case StepActivity.read:
      return '已读取文件';
    case StepActivity.readImage:
      return '已读取图片';
    case StepActivity.write:
      return '已写入文件';
    case StepActivity.search:
      return '已搜索代码';
    case StepActivity.edit:
      return '修改了文件';
    case StepActivity.commands:
      return '执行了命令';
    case StepActivity.code:
      return '运行了代码';
    case StepActivity.webSearch:
      return '已搜索网页';
    case StepActivity.webFetch:
      return '已访问网页';
    case StepActivity.subagents:
      return '已协调子智能体';
    case StepActivity.plan:
      return '更新了计划';
    case StepActivity.questions:
      return '向用户提出了问题';
    case StepActivity.tools:
      return '已调用工具';
    case StepActivity.context:
      // locale.ts:50 逐字
      return '已注入上下文';
  }
}

/// `message.stepProcess.done.thinking`（locale.ts:36，逐字照抄）。
const String kProcessDoneThinking = '已完成分析';

/// `message.stepProcess.joinTwo`（locale.ts:51，逐字照抄）。
const String kProcessJoinTwo = '{first}并{second}';

/// `message.stepProcess.comma`（locale.ts:52，逐字照抄：中文逗号）。
const String kProcessComma = '，';

/// `message.stepProcess.sharedPrefix`（locale.ts:53，逐字照抄）。
const String kProcessSharedPrefix = '已';

/// `message.stepProcess.more`（locale.ts:54，逐字照抄）。
const String kProcessMore = '{title}等';

/// `message.turnProcess.separator`（locale.ts:183，逐字照抄：前后各一个空格）。
const String kTurnProcessSeparator = ' · ';

/// 过程分组（原版 `ProcessState` 的 rebuild 分支，`process-groups.ts:120-171`）。
///
/// 规则逐条：
///   1. 按 **turn** 切分：遇到别的轮次的行就截断本轮的序列
///      （`process-groups.ts:147` 的 `input.readTurn(this.turn)` 只读本轮的行）；
///   2. 行在 `process` 或更外层（[isProcessMember] 为假）→ **flush 组**，该行成为
///      独立根引用（`process-groups.ts:153-155`）；assistant 回复行原版是
///      `flush(true)` 后输出 `response` 引用（`:159-162`），本端同样 flush 后独立；
///   3. 其余行（工具/思考/压缩/变更卡）→ 追加进当前组，必要时新建；
///   4. 组键 = `['process', first.key, first.groupPart ?? null]`（`:133`）；
///   5. 只有存在成员才创建组（README:219「仅含元数据的轮次不会产生空组」）；
///   6. 组 closed = 该轮已结束（`process-groups.ts:104,138`）；closed 组的 summary
///      清空 running / runningDetail（`:71`）。
///
/// [turnClosed] 给出「该轮是否已结束」的判据（本端 = 该行属于当前轮且
/// `client.turnOpen == false`，或该行属于更早的轮）。
///
/// 返回**两路**结果（原版 `process-groups.ts:94-96` 的 `roots` +
/// `snapshots()`）：[ProcessGroupsScan.roots] 是根引用（组或独立行），
/// [ProcessGroupsScan.groups] 是组快照表（`summary` / `closed` / `members`）。
///
/// 审计 round3 #92：早先只回 `List<ProcessRoot>`，局部算好的 `groups` 表随函数
/// 返回被丢弃，组头文案（`processGroupTitle`）就拿不到快照；于是
/// `chat_process_seat.dart` 整段复刻了一份 `scanProcessGroups`（连组键都复制）。
/// 现在只有这一个实现，`scanProcessGroups` 只是它的旧名别名。
ProcessGroupsScan buildProcessGroups(
  List<ChatRow> rows, {
  required bool Function(String turnId) turnClosed,
}) {
  final roots = <ProcessRoot>[];
  final groups = <String, ProcessGroup>{};
  var pending = <ChatRow>[];
  var pendingTurn = '';

  void flush() {
    if (pending.isEmpty) return;
    final key = _groupKey(pending.first);
    final closed = turnClosed(pendingTurn);
    final raw = summarizeProcess(pending);
    groups[key] = ProcessGroup(
      key: key,
      turn: pendingTurn,
      members: pending.map((r) => r.id).toList(growable: false),
      summary: ProcessActivitySummary(
        counts: raw.counts,
        running: closed ? null : raw.running,
        runningDetail: closed ? '' : raw.runningDetail,
        preparing: closed ? false : raw.preparing,
      ),
      closed: closed,
    );
    roots.add(ProcessGroupRoot(key));
    pending = <ChatRow>[];
  }

  for (final row in rows) {
    final turn = row.turnId;
    if (pending.isNotEmpty && turn != pendingTurn) flush();
    if (pending.isEmpty) pendingTurn = turn;
    if (!isProcessMember(row.kind)) {
      flush();
      roots.add(ProcessNodeRoot(row.id));
      continue;
    }
    pending.add(row);
  }
  flush();
  return ProcessGroupsScan(roots: roots, groups: groups);
}

/// [buildProcessGroups] 的两路结果（原版 `rebuild` 的 `upserts` + `roots`）。
///
/// 审计 round3 #92：这个类原本定义在 `chat_process_seat.dart`，与那边的复刻版
/// `scanProcessGroups` 配套；现在唯一实现是 [buildProcessGroups]，类跟着迁到这里。
class ProcessGroupsScan {
  const ProcessGroupsScan({required this.roots, required this.groups});

  /// 渲染根：组或独立行（原版 `RenderEntry[]`）。
  final List<ProcessRoot> roots;

  /// 组快照表，键是组键（原版 `GroupSnapshot<ProcessGroupData>`）。
  final Map<String, ProcessGroup> groups;
}

/// 组键：原版 `JSON.stringify(['process', first.key, first.groupPart ?? null])`
/// （`process-groups.ts:133`）。本端 groupPart 恒为 null —— 思考行与正文行是两个
/// 独立行种类，不存在原版「同一 Node 两种身份」那种情况。
String _groupKey(ChatRow first) {
  final escaped = first.id.replaceAll('\\', '\\\\').replaceAll('"', '\\"');
  return '["process","$escaped",null]';
}

/// 一行在渲染时需要画出的**组键签名**（按组在轮内的顺序，NUL 分隔）。
///
/// 渲染层用它做行缓存的键：同一行在不同帧可能从「不是任何组的首成员」变成
/// 「某一组的首成员」（流式正文落定后又来了工具调用）。只按行对象判缓存命中
/// 会把旧的非组头 widget 原样复用，那一行就**不画组头**，而后续成员仍走
/// 「组体还没填到」的零高度分支 —— 整段过程内容消失。
String processGroupSignatureAt(List<ChatRow> rows, String rowId) {
  // 组边界只有两条判据，必须与 `buildProcessGroups` 逐条同口径：
  //   1. 遇到**非过程行**就 flush；
  //   2. 遇到**换了轮次**的行也 flush —— 相邻两轮之间完全可能没有任何非过程行
  //      （goal 续跑 / schedule 唤醒直接接着上一轮的过程行），漏掉这条会把两轮
  //      的过程行并成一组，后一轮的首成员拿不到签名，缓存键无法区分。
  final parts = <String>[];
  var pendingFirst = '';
  var pendingTurn = rows.isEmpty ? '' : rows.first.turnId;
  void flush() {
    if (pendingFirst.isEmpty) return;
    if (pendingFirst == rowId) parts.add(_groupKeyById(pendingFirst));
    pendingFirst = '';
  }

  for (final row in rows) {
    if (pendingFirst.isNotEmpty && row.turnId != pendingTurn) flush();
    if (pendingFirst.isEmpty) pendingTurn = row.turnId;
    if (!isProcessMember(row.kind)) {
      flush();
      continue;
    }
    if (pendingFirst.isEmpty) pendingFirst = row.id;
  }
  flush();
  return parts.join('\u0000');
}

/// 按首成员 id 造组键（与 `_groupKey` 的转义口径一致；这里只用到 id）。
String _groupKeyById(String id) {
  final escaped = id.replaceAll('\\', '\\\\').replaceAll('"', '\\"');
  return '["process","$escaped",null]';
}

/// 每轮**整轮过程控件**（`TurnProcessView`）的锚点：`turnId -> 首个过程行的 id`。
///
/// 原版把 `turn-process` 节点锚在
/// `controlAnchorSeq + CHAT_SYNTHETIC_SEQ_OFFSETS.processControl`（-0.1），
/// 即**紧贴该轮首个过程证据之前**（`turn-process.ts:334-340`）。手机上不做
/// 虚拟节点，改为渲染该行时把整轮控件画在它上面。
///
/// 关键：一个轮次只有一个整轮控件，而过程组按「非过程行」切分，一轮可以有
/// **多个组**（例如「正文 → 工具 → 正文 → 工具」）。早先把整轮控件画在
/// 「首个组」的组头位，第二段工具前的那个组头就会把「…，正在思考下一步」
/// 夹在第一段正文与第二批工具之间 —— 看起来就像「正在思考」跑到了别处。
///
/// 本轮没有过程行时（纯回复轮次）没有锚点，也就不画整轮控件。
Map<String, String> computeTurnProcessAnchors(List<ChatRow> rows) {
  // 行序即时间序：取该轮**第一条行**（不论 kind）作为锚点。
  //
  // 早先只认 `isProcessMember`：于是
  //   * 本轮没有过程成员（纯正文轮次）→ 没有锚点 → 「已完成，用时 N」根本不出来；
  //   * 本轮最后一段过程行在**正文之后**（正文 → 工具 → 正文 → 工具）时，
  //     锚点落在那个较晚的工具成员上，「已完成」就会排在最后那段正文之后
  //     （用户实测「有时候已完成在正文之后」）。
  // 原版 `turn-process` 锚在 `controlAnchorSeq + (processControl=-0.1)`，
  // 即该轮**第一个证据之前**，与内容类型无关 —— 所以这里改按轮内首行取锚点。
  final Map<String, String> out = <String, String>{};
  for (final ChatRow row in rows) {
    out.putIfAbsent(row.turnId, () => row.id);
  }
  return out;
}
