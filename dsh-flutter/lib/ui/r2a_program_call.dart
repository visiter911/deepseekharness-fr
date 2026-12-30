/// 程序调用头行与子调用限流（批次 r2a，条目 A8 / A9 / A10 / A34）。
///
/// 原版依据（rc2 `dsh-v0.3.0-rc.2`）：
///  * `ui-tool/src/client/tool/models/sub-call-activity.ts:12-143` ——
///    内置工具名 → 活动（`SubCallActivity`），以及 `sharedSubCallActivity`
///    （`:135-143`：所有子调用属于同一活动才命名，否则 undefined）；
///  * `ui-tool/src/client/tool/components/ProgramCallRow.tsx:73-137` —— 头行：
///    有子调用且共享活动 → 活动图标 + `tool.activity.{activity}` 标题，多个子调用
///    在标题后追加「×N」（`TextShimmer`，`:113-115`）；随后是圆点 + 描述、
///    圆点 + 失败/停止尾（`:116-130`）；无子调用时描述本身就是标题（`:83-84`）；
///    准备阶段不可展开（`:97-110` 的 `disclosed`）；
///  * `tool/ToolCallTree.tsx:59-112` —— 子调用限流：>24 时先列 20 条，末尾一行
///    「显示更多（已折叠 N 项）」，每次激活翻倍（`:88-93`），键盘 Enter/空格同样可激活（`:95-99`）；
///  * `tool/ToolCallTree.tsx:190-210` —— Verbose 档强制展开且不可折叠（`programCallsOpen`）；
///  * `tool/toolviews/source-code-row.tsx:11-30` —— `run_code` / `cua_run_code`
///    用源码行（图标 `IconCodeOutlineRegular`、标题 `tool.title.code`）；
///  * 文案：`ui-conversation/src/client/locales.ts` 的 zh 字典（`tool.activity.*`、
///    `tool.title.code`、`tool.title.generic`、`row.subCallsOmitted`），中文逐字照抄。
library;

import 'dart:convert';

/// 子调用归属的活动（原版 `SubCallActivity`，`sub-call-activity.ts:12-13`）。
///
/// 17 个值与原版字符串一字不差：它们同时是 `tool.activity.*` 的 locale 后缀。
enum SubCallActivity {
  read,
  search,
  edit,
  commands,
  web,
  agents,
  plan,
  questions,
  tasks,
  sessions,
  computer,
  browser,
  messages,
  skills,
  deliverables,
  plugins,
  workflows,
}

/// 固定工具名 → 活动（原版 `TOOL_ACTIVITIES`，`sub-call-activity.ts:16-120`，逐行照抄）。
const Map<String, SubCallActivity> kToolActivities = <String, SubCallActivity>{
  'read': SubCallActivity.read,
  'read_image': SubCallActivity.read,
  'grep': SubCallActivity.search,
  'glob': SubCallActivity.search,
  'lsp': SubCallActivity.search,
  'write': SubCallActivity.edit,
  'edit': SubCallActivity.edit,
  'apply_patch': SubCallActivity.edit,
  'str_replace_editor': SubCallActivity.edit,
  'document_render': SubCallActivity.edit,
  'document_convert': SubCallActivity.edit,
  'document_recalculate': SubCallActivity.edit,
  // Earlier names of the document tools, in older Sessions.
  'office_render': SubCallActivity.edit,
  'office_convert': SubCallActivity.edit,
  'office_recalculate': SubCallActivity.edit,
  'bash': SubCallActivity.commands,
  'pwsh': SubCallActivity.commands,
  'exec_command': SubCallActivity.commands,
  'write_stdin': SubCallActivity.commands,
  'terminal_open': SubCallActivity.commands,
  'terminal_read': SubCallActivity.commands,
  'terminal_send': SubCallActivity.commands,
  'terminal_list': SubCallActivity.commands,
  'terminal_signal': SubCallActivity.commands,
  'terminal_close': SubCallActivity.commands,
  'user_terminal_list': SubCallActivity.commands,
  'user_terminal_read': SubCallActivity.commands,
  'run_code': SubCallActivity.commands,
  'cua_run_code': SubCallActivity.commands,
  'web_search': SubCallActivity.web,
  'web_fetch': SubCallActivity.web,
  'image_search': SubCallActivity.web,
  'subagent': SubCallActivity.agents,
  'list_subagent_models': SubCallActivity.agents,
  'list_agents': SubCallActivity.agents,
  'send_message': SubCallActivity.agents,
  'session_send_message': SubCallActivity.agents,
  'interrupt_agent': SubCallActivity.agents,
  'wait_agent': SubCallActivity.agents,
  'spawn_teammate': SubCallActivity.agents,
  'todo_write': SubCallActivity.plan,
  'create_goal': SubCallActivity.plan,
  'get_goal': SubCallActivity.plan,
  'update_goal': SubCallActivity.plan,
  'exit_plan_mode': SubCallActivity.plan,
  'team_task_create': SubCallActivity.plan,
  'team_task_get': SubCallActivity.plan,
  'team_task_update': SubCallActivity.plan,
  'team_task_list': SubCallActivity.plan,
  'timeline_pull': SubCallActivity.plan,
  'timeline_read': SubCallActivity.plan,
  'timeline_reply': SubCallActivity.plan,
  'timeline_tasks': SubCallActivity.plan,
  'timeline_tree': SubCallActivity.plan,
  'ask_user_question': SubCallActivity.questions,
  'request_user_input': SubCallActivity.questions,
  'schedule_create': SubCallActivity.tasks,
  'schedule_list': SubCallActivity.tasks,
  'schedule_view': SubCallActivity.tasks,
  'schedule_edit': SubCallActivity.tasks,
  'schedule_delete': SubCallActivity.tasks,
  'schedule_update': SubCallActivity.tasks,
  'job_list': SubCallActivity.tasks,
  'job_output': SubCallActivity.tasks,
  'job_kill': SubCallActivity.tasks,
  'session_event_read': SubCallActivity.sessions,
  'session_event_search': SubCallActivity.sessions,
  'session_event_trace': SubCallActivity.sessions,
  'session_search': SubCallActivity.sessions,
  'session_trace': SubCallActivity.sessions,
  'list_session': SubCallActivity.sessions,
  'list_workspace': SubCallActivity.sessions,
  'cua': SubCallActivity.computer,
  'stagehand_act': SubCallActivity.browser,
  'stagehand_extract': SubCallActivity.browser,
  'stagehand_navigate': SubCallActivity.browser,
  'stagehand_observe': SubCallActivity.browser,
  'stagehand_screenshot': SubCallActivity.browser,
  'stagehand_tabs': SubCallActivity.browser,
  'im_history': SubCallActivity.messages,
  'im_members': SubCallActivity.messages,
  'im_read': SubCallActivity.messages,
  'im_read_file': SubCallActivity.messages,
  'im_read_image': SubCallActivity.messages,
  'im_reply': SubCallActivity.messages,
  'im_send': SubCallActivity.messages,
  'im_send_file': SubCallActivity.messages,
  'skill': SubCallActivity.skills,
  'present': SubCallActivity.deliverables,
  'plugin_manager': SubCallActivity.plugins,
  'plugin_market': SubCallActivity.plugins,
  'cordis_define': SubCallActivity.plugins,
  'cordis_run': SubCallActivity.plugins,
  'cordis_stop': SubCallActivity.plugins,
  'cordis_undefine': SubCallActivity.plugins,
  'cordis_inspect': SubCallActivity.plugins,
  'cordis_inspect_list': SubCallActivity.plugins,
  'cordis_inspect_query': SubCallActivity.plugins,
  'cordis_inspect_self': SubCallActivity.plugins,
  'cordis_package_inspect': SubCallActivity.plugins,
  'cordis_runtime_inspect': SubCallActivity.plugins,
  'workflow': SubCallActivity.workflows,
  'ralph': SubCallActivity.workflows,
};

/// 单个工具名 → 活动（原版 `toolActivity`，`sub-call-activity.ts:122-127`）：
/// 固定表优先，其次「每个子智能体预设注册自己的 `subagent_<preset>`」这条前缀规则。
SubCallActivity? toolActivity(String toolName) {
  final SubCallActivity? fixed = kToolActivities[toolName];
  if (fixed != null) return fixed;
  if (toolName.startsWith('subagent_')) return SubCallActivity.agents;
  return null;
}

/// 一组子调用共享的活动（原版 `sharedSubCallActivity`，`:135-143`）：
/// 全部属于同一活动才返回它；有一个没有活动、活动不一致、或没有子调用 → null。
SubCallActivity? sharedSubCallActivity(List<String> subCallNames) {
  SubCallActivity? shared;
  for (final String name in subCallNames) {
    final SubCallActivity? activity = toolActivity(name);
    if (activity == null) return null;
    if (shared != null && activity != shared) return null;
    shared = activity;
  }
  return shared;
}

/// `tool.activity.{activity}`（原版 rc2 `ui-conversation/src/client/locales.ts` 的 zh 值，逐字）。
String subCallActivityLabel(SubCallActivity activity) {
  switch (activity) {
    case SubCallActivity.read:
      return '读取文件';
    case SubCallActivity.search:
      return '查找文本';
    case SubCallActivity.edit:
      return '编辑文件';
    case SubCallActivity.commands:
      return '运行命令';
    case SubCallActivity.web:
      return '联网';
    case SubCallActivity.agents:
      return '子智能体';
    case SubCallActivity.plan:
      return '计划';
    case SubCallActivity.questions:
      return '提问';
    case SubCallActivity.tasks:
      return '管理任务';
    case SubCallActivity.sessions:
      return '读取会话';
    case SubCallActivity.computer:
      return '操作电脑';
    case SubCallActivity.browser:
      return '操作浏览器';
    case SubCallActivity.messages:
      return '消息';
    case SubCallActivity.skills:
      return '加载技能';
    case SubCallActivity.deliverables:
      return '交付文件';
    case SubCallActivity.plugins:
      return '管理插件';
    case SubCallActivity.workflows:
      return '工作流';
  }
}

/// `tool.title.generic`（原版 rc2 zh 值，逐字）。
const String kToolTitleGeneric = '工具调用';

/// `tool.title.code`（原版 rc2 zh 值；0.2.2 时是「代码」，rc2 改成「源代码」）。
const String kToolTitleCode = '源代码';

/// `row.subCallsOmitted`（原版 rc2 zh 值，逐字）。
String subCallsOmittedLabel(int count) => '显示更多（已折叠 $count 项）';

/// 子调用列表的限流常量（原版 `ToolCallTree.tsx:59-63`）：
/// `SUB_CALL_LIST_LIMIT = 24`、`SUB_CALL_LIST_INITIAL = 20`。
const int kSubCallListLimit = 24;
const int kSubCallListInitial = 20;

/// 一次激活后要列多少条（原版 `:88-93`：`setLimit(count => count * 2)`）。
int subCallNextLimit(int limit) => limit * 2;

/// 当前该列出的子调用条数（原版 `:87`）：
/// 不过限流时全列；过了就 `slice(0, limit)`。
int subCallListedCount({required int total, required int limit}) =>
    total > kSubCallListLimit ? (limit < total ? limit : total) : total;

/// 还没列出来的条数（原版 `:89` 的 `omitted = subCalls.length - listed.length`）。
int subCallOmittedCount({required int total, required int limit}) =>
    total - subCallListedCount(total: total, limit: limit);

/// 头行要显示的活动：有子调用才算（原版 `ProgramCallRow.tsx:79-88`）。
SubCallActivity? programHeaderActivity(List<String> subCallNames) =>
    subCallNames.isEmpty ? null : sharedSubCallActivity(subCallNames);

/// 程序调用头行的标题（原版 `ProgramCallRow.tsx:82-88`）：
///   * 有子调用且共享活动 → `tool.activity.*`；
///   * 无子调用 → 描述非空就用描述，否则 `tool.title.generic`；
///   * 有子调用但没有共享活动 → `tool.title.generic`。
String programHeaderTitle({
  required List<String> subCallNames,
  required String description,
}) {
  if (subCallNames.isEmpty) {
    return description.isNotEmpty ? description : kToolTitleGeneric;
  }
  final SubCallActivity? activity = programHeaderActivity(subCallNames);
  if (activity == null) return kToolTitleGeneric;
  return subCallActivityLabel(activity);
}

/// 「×N」计数：原版只在**多于一个**子调用时出现（`ProgramCallRow.tsx:113-115`）。
String? programSubCallCount(int count) => count > 1 ? '×$count' : null;

/// 头行右侧的状态尾（原版 `ProgramCallRow.tsx:89-94`）：
///   * `error` → 有自动审核拒绝文案就用它，否则 `row.failed`「失败」；
///   * `stopped` → `row.stopped`「已停止」；
///   * 其余 → null（running / ok 不显示文字）。
String? programStateDetail({
  required String state,
  String? denialSummary,
}) {
  if (state == 'error') return denialSummary ?? '失败';
  if (state == 'stopped') return '已停止';
  return null;
}

/// 程序调用工具名判据：原版 `classifyTool(toolName) === 'code'` 走源码行
/// （`ToolCallTree.tsx:205-210` + `source-code-row.tsx:36-40` 的两条注册）。
bool isProgramCallTool(String name) =>
    name == 'run_code' || name == 'cua_run_code';

/// 子调用名列表：从工具行的参数/结果里能拿到子调用时才非空。
///
/// 原版子调用是 `tool/call` 事件上**嵌套**的 `ToolCallBlock.subCalls`
/// （`dsh-session` 的 tool-call 记录），手机内核把子调用按顺序写成同级
/// `tool/call` 事件（没有父指针），所以这里只解析**行上已有的结构化子调用**：
/// 参数 JSON 里的 `subCalls` 数组（每个元素带 `name`）。
///
/// 拿不到就返回空表 —— 不按时间窗猜「哪些是子调用」（那会误把独立工具行吞掉）。
///
/// 本内核（`dsh-core-cpp`）不发嵌套子调用：`run_code` 的 arguments 里没有
/// `subCalls` 字段，所以手机端现阶段一律走「无子调用 → 描述当标题」那一支；
/// 子调用列表与「显示更多（已折叠 N 项）」只有数据到位后才会出现（A9 的
/// 限流逻辑本身已按原版实现并有单测）。
List<String> subCallNamesOf(String? argsJson) {
  if (argsJson == null || argsJson.isEmpty) return const <String>[];
  Object? decoded;
  try {
    decoded = jsonDecode(argsJson);
  } catch (_) {
    return const <String>[];
  }
  if (decoded is! Map) return const <String>[];
  final Object? raw = decoded['subCalls'];
  if (raw is! List) return const <String>[];
  final List<String> out = <String>[];
  for (final Object? item in raw) {
    if (item is! Map) return const <String>[];
    final Object? name = item['name'];
    if (name is! String || name.isEmpty) return const <String>[];
    out.add(name);
  }
  return out;
}
