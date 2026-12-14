/// 系统提示变更行（SystemPromptRow）与上下文注入行（ContextInjectionRow）。
///
/// 逐字段、逐文案、逐 px 移植桌面版（下文未写包名的 `xx/src/..` 均指原版
/// `@deepseek-ai/dsh-client-ui-chat` 或 `@deepseek-ai/dsh-client-ui-conversation`）：
///   * 原版 @deepseek-ai/dsh-client-ui-chat/src/client/ui-chat/src/client/chat/SystemPromptRow.tsx:25-43
///   * 原版 @deepseek-ai/dsh-client-ui-chat/src/client/ui-chat/src/client/chat/ContextInjectionRow.tsx:31-93
///   * 原版 @deepseek-ai/dsh-client-ui-chat/src/client/chat/ContextInjectionRow.module.css:4-68（两行共用一张表）
///   * 原版 @deepseek-ai/dsh-client-ui-chat/src/client/chat/ContextBody.tsx:168-592（六种 form 的展开体）
///   * 原版 @deepseek-ai/dsh-client-ui-chat/src/client/chat/ContextBody.module.css:4-161
///   * 原版 @deepseek-ai/dsh-client-ui-chat/src/client/conversation-nodes/event-projection.ts:37-76（source → producer/form 投影）
///   * 原版 @deepseek-ai/dsh-client-ui-chat/src/client/locale.ts:131-154,163,212（中文文案）
///   * 原版 @deepseek-ai/dsh-client-ui-chat/src/client/conversation-nodes/request-prompt.ts:12,77-87（system 节点卡片的数据形状）
///   * 原版 @deepseek-ai/dsh-client-ui-conversation/src/client/contract/system-prompt.ts:58-67（system 节点的 text/update 投影）
///   * 原版 @deepseek-ai/dsh-client-ui-chat/src/client/chat/ContextBody.tsx:551-592 的 contextBody 选择器
///
/// 行 chrome 就是原版共享的 `DisclosureRow`（`ui-primitives`）：
///   24px 行高（`calc(24px + var(--dsh-content-font-delta))`）、16px 图标位 + 6 间距、
///   标题 13px（secondary 轴）/ 24 行高、展开时图标换 `chevron-up-outline`。
/// 这些值取自原版 CSS 表（`dsh-web-frontend/dist/assets/index-*.css` 里的
/// `DisclosureRow_*` 规则，与 `ui-tool/.../ToolRow.module.css:1-7` 的注释互相印证）。
library;

import 'package:material_ui/material_ui.dart';

import '../dsh/icons.dart';
import '../dsh/models.dart' show compactJson;
import '../dsh/theme.dart';
import 'chat_metrics.dart';

// ---------------------------------------------------------------- 文案
//
// 原版文案全部来自 `ui-chat/src/client/locale.ts` 的 zh 字典，这里逐条照抄，
// 每条注明行号，不自己改写一个字。

class _L {
  _L._();

  /// locale.ts:131 `'message.systemPrompt': '系统提示词'`
  static const String systemPrompt = '系统提示词';

  /// locale.ts:132 `'message.systemPromptUpdate': '系统提示词更新'`
  static const String systemPromptUpdate = '系统提示词更新';

  /// locale.ts:133 `'message.toolAdded': '已添加工具：{name}'`
  static String toolAdded(String name) => '已添加工具：$name';

  /// locale.ts:134 `'message.toolRemoved': '已移除工具：{name}'`
  static String toolRemoved(String name) => '已移除工具：$name';

  /// locale.ts:135 `'message.toolsAdded': '新增：{names}'`
  static String toolsAdded(String names) => '新增：$names';

  /// locale.ts:136 `'message.toolsAddedCount': '新增 {count} 个'`
  static String toolsAddedCount(int count) => '新增 $count 个';

  /// locale.ts:137 `'message.toolsChanged': '新增 {added} 个，移除 {removed} 个'`
  static String toolsChanged(int added, int removed) => '新增 $added 个，移除 $removed 个';

  /// locale.ts:138 `'message.toolsRemoved': '移除：{names}'`
  static String toolsRemoved(String names) => '移除：$names';

  /// locale.ts:139 `'message.toolsRemovedCount': '移除 {count} 个'`
  static String toolsRemovedCount(int count) => '移除 $count 个';

  /// locale.ts:140 `'message.toolsUpdated': '工具已更新'`
  static const String toolsUpdated = '工具已更新';

  /// locale.ts:141 `'message.contextInjection': '上下文注入'`
  static const String contextInjection = '上下文注入';

  /// locale.ts:142 `'message.contextRecall': '跨会话召回'`
  static const String contextRecall = '跨会话召回';

  /// locale.ts:145-148 instructions 的四种动作词。
  static const String instructionsLoaded = '已载入';
  static const String instructionsAdded = '已新增';
  static const String instructionsUpdated = '已更新';
  static const String instructionsRemoved = '已移除';

  /// locale.ts:149 `'message.context.catalog.replaced': '替换目录'`
  static const String catalogReplaced = '替换目录';

  /// locale.ts:150 `'message.context.catalog.more': '…还有 {count} 条'`
  static String catalogMore(int count) => '…还有 $count 条';

  /// locale.ts:151 `'message.context.snapshot.supersedes': '取代先前的快照'`
  static const String snapshotSupersedes = '取代先前的快照';

  /// locale.ts:152 `'message.context.relay.from': '来自会话 {session}'`
  static String relayFrom(String session) => '来自会话 $session';

  /// locale.ts:153 `'message.context.recall.counts': '保留 {retained} 条 · 省略 {omitted} 条'`
  static String recallCounts(int retained, int omitted) =>
      '保留 $retained 条 · 省略 $omitted 条';

  /// locale.ts:154 `'message.context.recall.truncated': '已截断'`
  static const String recallTruncated = '已截断';

  /// locale.ts:163 `'message.unknownBlock': '未知内容块'`
  static const String unknownBlock = '未知内容块';

  /// locale.ts:212 `'json.truncated': '… 已截断，共 {total} 字符'`
  static String jsonTruncated(int total) => '… 已截断，共 $total 字符';
}

/// 原版 `ContextBody.tsx:15` 的 `MAX_CHARS = 20_000`：模型可见文本在展示处的截断上限。
const int _kMaxChars = 20000;

/// 原版 `ContextBody.tsx:18` 的 `MAX_ENTRIES = 200`：目录正文最多铺这么多项。
const int _kMaxEntries = 200;

// ---------------------------------------------------------------- source 投影

/// 原版 `context-producer.ts:11` 的 `ContextRole`。
enum ContextRole { inject, recall }

/// 原版 `context-producer.ts:14-24` 的 `ContextProducerView`。
class ContextProducerView {
  const ContextProducerView({required this.role, required this.label});

  final ContextRole role;

  /// 生产者名；**只有** source 完全没有可读 kind 时才是 null
  /// （原版 `contextProducer` 的 `{role:'inject', label:null}` 分支）。
  final String? label;

  @override
  String toString() => 'ContextProducerView($role, $label)';
}

/// 原版 `event-projection.ts:38-40` 的 `KNOWN_FORMS`。
const List<String> _kKnownForms = <String>[
  'instructions',
  'catalog',
  'snapshot',
  'notice',
  'relay',
  'recall',
];

/// 原版 `context-producer.ts:31` 的 `KnownContextForm`。
enum ContextForm { instructions, catalog, snapshot, notice, relay, recall }

Map<String, dynamic>? _asRecord(Object? value) {
  if (value is Map<String, dynamic>) return value;
  if (value is Map) {
    return <String, dynamic>{
      for (final entry in value.entries) entry.key.toString(): entry.value,
    };
  }
  return null;
}

String? _readString(Map<String, dynamic> record, String key) {
  final value = record[key];
  return value is String && value.isNotEmpty ? value : null;
}

/// 原版 `event-projection.ts:21-31` 的 `collect`：成员数组里的某个字符串字段，
/// 去重且保持首次出现顺序。
List<String> _collect(Map<String, dynamic> source, String member, String field) {
  final list = source[member];
  if (list is! List) return const <String>[];
  final seen = <String>[];
  for (final entry in list) {
    final record = _asRecord(entry);
    final value = record == null ? null : _readString(record, field);
    if (value != null && !seen.contains(value)) seen.add(value);
  }
  return seen;
}

/// 原版 `event-projection.ts:33-35` 的 `joined`。
String? _joined(List<String> names) => names.isEmpty ? null : names.join(', ');

/// 原版 `event-projection.ts:47-53` 的 `contextForm`：source 声明的 form，
/// 只认本 UI 版本认识的那六种；其它一律 null（= 走 opaque 呈现）。
ContextForm? contextFormOf(Object? source) {
  final record = _asRecord(source);
  final form = record == null ? null : _readString(record, 'form');
  if (form == null) return null;
  for (final known in _kKnownForms) {
    if (known == form) return ContextForm.values.byName(known);
  }
  return null;
}

/// 原版 `event-projection.ts:60-76` 的 `contextProducer`。
ContextProducerView contextProducerOf(Object? source) {
  final record = _asRecord(source);
  final kind = record == null ? null : _readString(record, 'kind');
  if (record == null || kind == null) {
    return const ContextProducerView(role: ContextRole.inject, label: null);
  }
  switch (kind) {
    case 'session-reference':
      return ContextProducerView(
        role: ContextRole.recall,
        label: _joined(_collect(record, 'references', 'label')) ?? kind,
      );
    case 'agent-instructions':
      return ContextProducerView(
        role: ContextRole.inject,
        label: _joined(_collect(record, 'changes', 'path')) ?? kind,
      );
    case 'skill-invocation':
      return ContextProducerView(
        role: ContextRole.inject,
        label: _readString(record, 'name') ?? kind,
      );
    default:
      // 原版注释：MessageSourceMap 是 merge-extensible 的，未知生产者按
      // 它自己的 kind 显示，而不是丢掉。
      return ContextProducerView(role: ContextRole.inject, label: kind);
  }
}

/// 一条 `system/message` 事件投影出的提示卡片数据。
///
/// 原版形状是 ChatNodeDataMap 的 `'system-prompt': {text, update?}`
/// （`conversation-nodes/request-prompt.ts:11-13`），其中：
///   * `text` 来自 `inspectSystemPrompt`（`contract/system-prompt.ts:64`）：
///     `content.flatMap(block => block.type === 'text' ? [block.text] : []).join('')`；
///   * `update` 来自同文件 `:65`：此前已经有过一条非空系统提示。
///
/// 手机端内核只发 append 来源的 system/message（`dsh-core-cpp/src/loop/agent_loop.cc:1097-1104`，
/// data 形状 `{turn, step, message}`），所以 update 由调用方按上式判：有没有更早的
/// 非空提示文本。
class SystemPromptProjection {
  const SystemPromptProjection({required this.text, required this.update});

  /// 整条模型可见的提示文本（可能为空：空 content 不产生节点）。
  final String text;

  /// 这条提示是否替换或接续了更早的那条。
  final bool update;
}

/// 原版 `contract/system-prompt.ts:58-67` 的投影，`data` 是 `system/message` 的 data。
SystemPromptProjection projectSystemPrompt(
  Map<String, dynamic> data, {
  required bool hasEarlierPromptText,
}) {
  final message = _asRecord(data['message']);
  final content = message?['content'];
  final buffer = StringBuffer();
  if (content is List) {
    for (final block in content) {
      final record = _asRecord(block);
      if (record == null) continue;
      if (record['type'] != 'text') continue;
      final text = record['text'];
      if (text is String) buffer.write(text);
    }
  }
  // 原版 content 为空时投影 null（surface.ts:138-143），这里相应地把文本留空；
  // update 只在 append 来源上才可能为真，与 inspectSystemPrompt:65 同式。
  return SystemPromptProjection(
    text: buffer.toString(),
    update: buffer.isNotEmpty && hasEarlierPromptText,
  );
}

// ---------------------------------------------------------------- 内容块工具

/// 原版 `ContextBody.tsx:29-54` 的 `ContentRun`：一段相邻文本，或一个未知块。
class _ContentRun {
  _ContentRun.text(this.text) : block = null;
  _ContentRun.block(this.block) : text = null;

  final String? text;
  final Object? block;

  bool get isText => text != null;
}

/// 原版 `contentRuns`：相邻 text 块**无分隔**拼接（provider 适配器就是这样拍平的，
/// 插换行会让用户看到模型从未见过的一行）；未知块自成一段、保留自己的兜底。
List<_ContentRun> _contentRuns(List<Map<String, dynamic>> content) {
  final runs = <_ContentRun>[];
  for (final block in content) {
    if (block['type'] != 'text') {
      runs.add(_ContentRun.block(block));
      continue;
    }
    final text = block['text'];
    final value = text is String ? text : '';
    final last = runs.isEmpty ? null : runs.last;
    if (last != null && last.isText) {
      runs[runs.length - 1] = _ContentRun.text('${last.text}$value');
    } else {
      runs.add(_ContentRun.text(value));
    }
  }
  return runs;
}

/// 原版 `unknownBlocks`：只取本版本不认识的块。
List<Object?> _unknownBlocks(List<Map<String, dynamic>> content) {
  final out = <Object?>[];
  for (final run in _contentRuns(content)) {
    if (!run.isText) out.add(run.block);
  }
  return out;
}

/// 原版 `ContextBody.tsx:62-66` 的 `boundedText`。
String _boundedText(String text) {
  if (text.length <= _kMaxChars) return text;
  return '${text.substring(0, _kMaxChars)}\n${_L.jsonTruncated(text.length)}';
}

/// 原版 `ContextBody.tsx:73-78` 的 `fieldValue`。
String _fieldValue(Object? value) {
  final String text;
  if (value is String) {
    text = value;
  } else if (value is num || value is bool) {
    text = '$value';
  } else {
    text = compactJson(value);
  }
  return _boundedText(text);
}

/// 一条 reconciled 指令文件（原版 `ContextBody.tsx:181-186` 的 `InstructionChange`）。
class _InstructionChange {
  const _InstructionChange({required this.action, required this.path, this.digest});

  final String action; // set | replace | remove
  final String path;
  final String? digest;
}

/// 原版 `ContextBody.tsx:197-218` 的 `instructionChanges`：all-or-nothing ——
/// 有一条读不懂就整块退回 opaque，不显示一份自信但不完整的文件表。
List<_InstructionChange>? _instructionChanges(Object? source) {
  final record = _asRecord(source);
  final list = record?['changes'];
  if (list is! List) return null;
  final changes = <_InstructionChange>[];
  final seen = <String>{};
  for (final entry in list) {
    final change = _asRecord(entry);
    if (change == null) return null;
    final path = change['path'];
    if (path is! String || path.isEmpty) return null;
    final action = change['action'];
    // 原版：动作决定这个词显示什么，认不出的动作不是「读得懂的变化」。
    if (action != 'set' && action != 'replace' && action != 'remove') return null;
    final digest = change['digest'];
    if (!seen.add(path)) continue;
    changes.add(
      _InstructionChange(
        action: action as String,
        path: path,
        digest: digest is String ? digest : null,
      ),
    );
  }
  return changes.isEmpty ? null : changes;
}

/// 原版 `ContextBody.tsx:228-236` 的 `instructionAction`。
String _instructionAction(String action, bool baseline) {
  if (action == 'remove') return _L.instructionsRemoved;
  if (baseline) return _L.instructionsLoaded;
  return action == 'set' ? _L.instructionsAdded : _L.instructionsUpdated;
}

/// 一条目录项（原版 `ContextBody.tsx:272-276`）。
class _CatalogEntry {
  const _CatalogEntry({required this.name, required this.description});

  final String name;
  final String description;
}

/// 原版 `ContextBody.tsx:284-300` 的 `catalogEntries`。空表是**合法目录**
/// （一次替换把所有旧名字退休），只有读不懂的形状才退回 opaque。
List<_CatalogEntry>? _catalogEntries(Object? source) {
  final record = _asRecord(source);
  final list = record?['entries'];
  if (list is! List) return null;
  final entries = <_CatalogEntry>[];
  for (final item in list) {
    final entry = _asRecord(item);
    if (entry == null) return null;
    final name = entry['name'];
    final description = entry['description'];
    if (name is! String || name.isEmpty || description is! String) return null;
    entries.add(_CatalogEntry(name: name, description: description));
  }
  return entries;
}

/// 一段快照分区（原版 `ContextBody.tsx:350-353`）。
class _SnapshotSection {
  const _SnapshotSection({required this.name, required this.text});

  final String name;
  final String text;
}

/// 原版 `ContextBody.tsx:356-370` 的 `snapshotSections`。
List<_SnapshotSection>? _snapshotSections(Object? source) {
  final record = _asRecord(source);
  final list = record?['sections'];
  if (list is! List) return null;
  final sections = <_SnapshotSection>[];
  for (final item in list) {
    final section = _asRecord(item);
    if (section == null) return null;
    final name = section['name'];
    final text = section['text'];
    if (name is! String || name.isEmpty || text is! String) return null;
    sections.add(_SnapshotSection(name: name, text: text));
  }
  return sections.isEmpty ? null : sections;
}

/// 一次跨会话召回（原版 `ContextBody.tsx:461-467`）。
class _RecalledSession {
  const _RecalledSession({
    required this.label,
    required this.retained,
    required this.omitted,
    required this.truncated,
  });

  final String label;
  final int retained;
  final int omitted;
  final bool truncated;
}

/// 原版 `ContextBody.tsx:470-491` 的 `recalledSessions`：完整性是这张卡存在的
/// 理由，任一条说不清「留了多少 / 丢了多少」就整块退回 opaque。
List<_RecalledSession>? _recalledSessions(Object? source) {
  final record = _asRecord(source);
  final list = record?['references'];
  if (list is! List) return null;
  final sessions = <_RecalledSession>[];
  for (final item in list) {
    final reference = _asRecord(item);
    if (reference == null) return null;
    final label = reference['label'];
    final retained = reference['retainedMessages'];
    final omitted = reference['omittedMessages'];
    final truncated = reference['truncated'];
    if (label is! String ||
        label.isEmpty ||
        retained is! num ||
        omitted is! num ||
        truncated is! bool) {
      return null;
    }
    sessions.add(
      _RecalledSession(
        label: label,
        retained: retained.toInt(),
        omitted: omitted.toInt(),
        truncated: truncated,
      ),
    );
  }
  return sessions.isEmpty ? null : sessions;
}

/// 原版 `ContextBody.tsx:534-537` 的 `noticeSummary`。
String? _noticeSummary(Object? source) {
  final summary = _asRecord(source)?['summary'];
  return summary is String && summary.isNotEmpty ? summary : null;
}

/// 原版 `ContextBody.tsx:456-459` 的 `relaySender`。
String? _relaySender(Object? source) {
  final sender = _asRecord(source)?['senderSessionId'];
  return sender is String && sender.isNotEmpty ? sender : null;
}

// ---------------------------------------------------------------- 展开体选择

/// 原版 `contextBody`（`ContextBody.tsx:551-592`）的返回值：
/// 「实际渲染成哪个 form」「折叠行的一行摘要」「展开体构造器」。
class ContextBodySelection {
  const ContextBodySelection({
    required this.rendered,
    required this.summary,
    required this.builder,
  });

  /// 实际渲染出来的 form；null 表示走了 opaque 兜底。
  ///
  /// 原版注释（ContextBody.tsx:33-35）：这是**解析后**的 form 而非声明的 ——
  /// 声明了但字段读不懂就退回 opaque，行标题必须说清楚这行到底显示了什么。
  final ContextForm? rendered;

  /// 折叠行的一行摘要；只有 `notice` 会带（它存在的意义就是不必展开也读得懂）。
  final String? summary;

  /// 展开体构造器（延后到有 BuildContext 时才建，与原版 ReactNode 的时机对应）。
  final Widget Function(BuildContext) builder;

  Widget build(BuildContext context) => builder(context);
}

/// 原版 `ContextBody.tsx:551-592` 的 `contextBody`。
ContextBodySelection contextBody(
  ContextForm? form,
  List<Map<String, dynamic>> content,
  Object? source,
) {
  ContextBodySelection opaque() => ContextBodySelection(
        rendered: null,
        summary: null,
        builder: (BuildContext context) =>
            _OpaqueBody(content: content, source: source),
      );

  switch (form) {
    case ContextForm.instructions:
      if (_instructionChanges(source) == null) return opaque();
      return ContextBodySelection(
        rendered: ContextForm.instructions,
        summary: null,
        builder: (BuildContext context) =>
            _InstructionsBody(content: content, source: source),
      );
    case ContextForm.catalog:
      if (_catalogEntries(source) == null) return opaque();
      return ContextBodySelection(
        rendered: ContextForm.catalog,
        summary: null,
        builder: (BuildContext context) => _CatalogBody(content: content, source: source),
      );
    case ContextForm.snapshot:
      if (_snapshotSections(source) == null) return opaque();
      return ContextBodySelection(
        rendered: ContextForm.snapshot,
        summary: null,
        builder: (BuildContext context) => _SnapshotBody(source: source),
      );
    case ContextForm.notice:
      final String? summary = _noticeSummary(source);
      if (summary == null) return opaque();
      return ContextBodySelection(
        rendered: ContextForm.notice,
        summary: summary,
        builder: (BuildContext context) => _ModelFacingContent(content: content),
      );
    case ContextForm.relay:
      if (_relaySender(source) == null) return opaque();
      return ContextBodySelection(
        rendered: ContextForm.relay,
        summary: null,
        builder: (BuildContext context) => _RelayBody(content: content, source: source),
      );
    case ContextForm.recall:
      if (_recalledSessions(source) == null) return opaque();
      return ContextBodySelection(
        rendered: ContextForm.recall,
        summary: null,
        builder: (BuildContext context) => _RecallBody(content: content, source: source),
      );
    case null:
      return opaque();
  }
}

// ---------------------------------------------------------------- 展开体组件
//
// 所有 form 共用同一个 code-block 表面（原版 `ContextInjectionRow.module.css:50-64` 的 `.body`）：
//   宽 calc(100% - 22px - delta)、左缩进 calc(22px + delta)、上边距 4、
//   最大高 141、内边距 10px 16px 12px 12px、圆角 md(12)、底色 markdown-code-block、
//   文字 label-tertiary、字体 400 11px/16px 等宽。
// 这里把「表面」做成 `_ContextBodySurface`，把「内容」按 form 分开。

class _ContextBodySurface extends StatelessWidget {
  const _ContextBodySurface({required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    final ChatMetrics m = ChatMetricsScope.of(context);
    final DshPalette pal = DshPalette.of(context);
    return Padding(
      // `margin: 4px 0 0 calc(22px + delta)`：左侧缩进到标题文字起点，
      // 右侧不缩进（原版 body 右边界仍贴行尾）。
      padding: EdgeInsets.only(left: m.line(22), top: 4),
      child: Container(
        width: double.infinity,
        // `.body { max-height: 141px; overflow: auto }`（:54-56）。
        constraints: const BoxConstraints(maxHeight: 141),
        decoration: BoxDecoration(
          // `--dsw-alias-markdown-code-block`：亮 nb50 / 暗 nb900
          // （design-platform.css:267 / :419）。
          color: pal.dark ? DshColors.nb900 : DshColors.nb50,
          // `border-radius: var(--dsw-radius-md)` = 12。
          borderRadius: BorderRadius.circular(DshRadius.md),
        ),
        child: SingleChildScrollView(
          // `padding: 10px 16px 12px 12px`（:57）。
          padding: const EdgeInsets.fromLTRB(12, 10, 16, 12),
          child: DefaultTextStyle(
            // `.body { font: 400 11px/16px var(--ds-font-family-code) }`（:63）。
            // 原版这里是**字面值**，没有走代码字号轴的 calc，所以这里也写死 11/16。
            style: TextStyle(
              fontFamily: DshFonts.code,
              fontSize: 11,
              height: 16 / 11,
              fontWeight: FontWeight.w400,
              color: pal.labelTertiary,
            ),
            child: child,
          ),
        ),
      ),
    );
  }
}

/// 原版 `OpaqueBody`（`ContextBody.tsx:168-179`）：模型可见文本 + 其余 source 字段。
///
/// 这是任何本版本不认识的 form 的兜底（`ContextBody.tsx:1-5` 的模块注释），
/// SystemPromptRow 也用它，只是传 `source: null`。
class _OpaqueBody extends StatelessWidget {
  const _OpaqueBody({required this.content, required this.source});

  final List<Map<String, dynamic>> content;
  final Object? source;

  @override
  Widget build(BuildContext context) => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          _ModelFacingContent(content: content),
          _SourceFields(source: source, formRendered: false),
        ],
      );
}

/// 原版 `ModelFacingContent`（`ContextBody.tsx:139-159`）：模型收到的正文，
/// 保留真实换行；本版本不认识的块各自保留兜底而不是消失。
class _ModelFacingContent extends StatelessWidget {
  const _ModelFacingContent({required this.content});

  final List<Map<String, dynamic>> content;

  @override
  Widget build(BuildContext context) {
    final DshPalette pal = DshPalette.of(context);
    final List<_ContentRun> runs = _contentRuns(content);
    final children = <Widget>[];
    for (final run in runs) {
      if (run.isText) {
        final String text = run.text ?? '';
        if (text.isEmpty) continue; // 原版：空 text run 不画 `<pre>`
        children.add(
          Text(
            _boundedText(text),
            // `.text { margin: 0; color: label-secondary; white-space: pre-wrap;
            //         overflow-wrap: anywhere }`（ContextBody.module.css:4-10）。
            // Flutter 的 Text 默认就按 \n 换行，等价于 pre-wrap。
            style: TextStyle(color: pal.labelSecondary),
          ),
        );
      } else {
        children.add(_UnknownBlock(block: run.block));
      }
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: children,
    );
  }
}

/// 未知内容块。
///
/// 原版用 `ui-primitives` 的 `JsonBlock`（折叠树 + 复制 + 截断标签，
/// `ContextBody.tsx:117-130`）。本机没有该 primitive，这里退化成「未知内容块」
/// 标签 + 原始 JSON 单行；这是本文件唯一承认的呈现偏差，已登记在报告里。
class _UnknownBlock extends StatelessWidget {
  const _UnknownBlock({required this.block});

  final Object? block;

  @override
  Widget build(BuildContext context) {
    final DshPalette pal = DshPalette.of(context);
    return Padding(
      padding: const EdgeInsets.only(bottom: 4),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Text(_L.unknownBlock, style: TextStyle(color: pal.labelCaption)),
          Text(_boundedText(compactJson(block)), style: TextStyle(color: pal.labelTertiary)),
        ],
      ),
    );
  }
}

/// 原版 `SourceFields`（`ContextBody.tsx:88-108`）：source 的其余字段，
/// 比它描述的正文更淡；`kind` 永远省略（行标题已经报出生产者），
/// 只在渲染了专用 form 时连 `form` 一起省略。
class _SourceFields extends StatelessWidget {
  const _SourceFields({required this.source, required this.formRendered});

  final Object? source;
  final bool formRendered;

  @override
  Widget build(BuildContext context) {
    final Map<String, dynamic>? record = _asRecord(source);
    if (record == null) return const SizedBox.shrink();
    final hidden = formRendered ? const <String>['kind', 'form'] : const <String>['kind'];
    final rows = <MapEntry<String, dynamic>>[
      for (final entry in record.entries)
        if (!hidden.contains(entry.key)) entry,
    ];
    if (rows.isEmpty) return const SizedBox.shrink();
    final DshPalette pal = DshPalette.of(context);
    return Container(
      // `.fields { margin: 8px 0 0; padding-top: 8; border-top: .5px border-l2; gap: 2px }`
      margin: const EdgeInsets.only(top: 8),
      padding: const EdgeInsets.only(top: 8),
      decoration: BoxDecoration(
        border: Border(top: BorderSide(color: pal.borderL2, width: 0.5)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          for (final entry in rows)
            Padding(
              padding: const EdgeInsets.only(bottom: 2),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  // `.fieldKey { flex: none; min-width: 96px; color: label-caption }`
                  ConstrainedBox(
                    constraints: const BoxConstraints(minWidth: 96),
                    child: Text(entry.key, style: TextStyle(color: pal.labelCaption)),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      _fieldValue(entry.value),
                      style: TextStyle(color: pal.labelTertiary),
                    ),
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }
}

/// 原版 `InstructionsBody`（`ContextBody.tsx:247-270`）：先文件表，后模型可见正文。
class _InstructionsBody extends StatelessWidget {
  const _InstructionsBody({required this.content, required this.source});

  final List<Map<String, dynamic>> content;
  final Object? source;

  @override
  Widget build(BuildContext context) {
    final List<_InstructionChange>? changes = _instructionChanges(source);
    if (changes == null) return _OpaqueBody(content: content, source: source);
    final bool baseline = _asRecord(source)?['baseline'] == true;
    final DshPalette pal = DshPalette.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        Padding(
          // `.files { margin: 0 0 8px; gap: 4px 12px }`（ContextBody.module.css:43-50）。
          padding: const EdgeInsets.only(bottom: 8),
          child: Wrap(
            spacing: 12,
            runSpacing: 4,
            children: <Widget>[
              for (final change in changes)
                Row(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.baseline,
                  textBaseline: TextBaseline.alphabetic,
                  children: <Widget>[
                    // `.filePath { color: label-secondary }`（:59-62）。
                    Text(change.path, style: TextStyle(color: pal.labelSecondary)),
                    // `.file { gap: 6px }`（:52-57）。
                    const SizedBox(width: 6),
                    // `.fileAction { color: label-caption }`（:64-66）。
                    Text(
                      _instructionAction(change.action, baseline),
                      style: TextStyle(color: pal.labelCaption),
                    ),
                  ],
                ),
            ],
          ),
        ),
        _ModelFacingContent(content: content),
      ],
    );
  }
}

/// 原版 `CatalogBody`（`ContextBody.tsx:312-347`）。
class _CatalogBody extends StatelessWidget {
  const _CatalogBody({required this.content, required this.source});

  final List<Map<String, dynamic>> content;
  final Object? source;

  @override
  Widget build(BuildContext context) {
    final List<_CatalogEntry>? entries = _catalogEntries(source);
    if (entries == null) return _OpaqueBody(content: content, source: source);
    final bool update = _asRecord(source)?['update'] == true;
    final List<_CatalogEntry> shown = entries.take(_kMaxEntries).toList(growable: false);
    final List<Object?> rest = _unknownBlocks(content);
    final DshPalette pal = DshPalette.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        if (update)
          Padding(
            // `.catalogNotice { margin: 0 0 6px; color: label-caption }`（:69-72）。
            padding: const EdgeInsets.only(bottom: 6),
            child: Text(_L.catalogReplaced, style: TextStyle(color: pal.labelCaption)),
          ),
        for (final entry in shown)
          Padding(
            // `.entries { gap: 4px }`（:75-82）。
            padding: const EdgeInsets.only(bottom: 4),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                // `.entryName { flex: none; color: label-secondary }`（:90-93）。
                Text(entry.name, style: TextStyle(color: pal.labelSecondary)),
                // `.entry { gap: 8px }`（:84-88）。
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    entry.description,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    // `.entryDescription { color: label-tertiary; nowrap + ellipsis }`（:95-102）。
                    style: TextStyle(color: pal.labelTertiary),
                  ),
                ),
              ],
            ),
          ),
        if (shown.length < entries.length)
          Padding(
            padding: const EdgeInsets.only(top: 2),
            child: Text(
              _L.catalogMore(entries.length - shown.length),
              style: TextStyle(color: pal.labelCaption),
            ),
          ),
        for (final block in rest) _UnknownBlock(block: block),
      ],
    );
  }
}

/// 原版 `SnapshotBody`（`ContextBody.tsx:388-411`）。
class _SnapshotBody extends StatelessWidget {
  const _SnapshotBody({required this.source});

  final Object? source;

  @override
  Widget build(BuildContext context) {
    final List<_SnapshotSection>? sections = _snapshotSections(source);
    if (sections == null) return const SizedBox.shrink();
    final DshPalette pal = DshPalette.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        Padding(
          padding: const EdgeInsets.only(bottom: 6),
          child: Text(_L.snapshotSupersedes, style: TextStyle(color: pal.labelCaption)),
        ),
        for (final section in sections)
          Padding(
            // `.sections { gap: 8px }`（:105-110）/ `.section { gap: 2px }`（:112-117）。
            padding: const EdgeInsets.only(bottom: 8),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                // `.sectionName { color: label-caption }`（:119-121）。
                Text(section.name, style: TextStyle(color: pal.labelCaption)),
                // `.sectionText { color: label-secondary; pre-wrap }`（:123-128）。
                Text(_boundedText(section.text), style: TextStyle(color: pal.labelSecondary)),
              ],
            ),
          ),
      ],
    );
  }
}

/// 原版 `RelayBody`（`ContextBody.tsx:437-453`）。
class _RelayBody extends StatelessWidget {
  const _RelayBody({required this.content, required this.source});

  final List<Map<String, dynamic>> content;
  final Object? source;

  @override
  Widget build(BuildContext context) {
    final String? sender = _relaySender(source);
    if (sender == null) return _OpaqueBody(content: content, source: source);
    final DshPalette pal = DshPalette.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        Padding(
          // `.relaySender { margin: 0 0 6px; color: label-caption }`（:131-135）。
          padding: const EdgeInsets.only(bottom: 6),
          child: Text(_L.relayFrom(sender), style: TextStyle(color: pal.labelCaption)),
        ),
        _ModelFacingContent(content: content),
      ],
    );
  }
}

/// 原版 `RecallBody`（`ContextBody.tsx:503-531`）。
class _RecallBody extends StatelessWidget {
  const _RecallBody({required this.content, required this.source});

  final List<Map<String, dynamic>> content;
  final Object? source;

  @override
  Widget build(BuildContext context) {
    final List<_RecalledSession>? sessions = _recalledSessions(source);
    if (sessions == null) return _OpaqueBody(content: content, source: source);
    final DshPalette pal = DshPalette.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        Padding(
          // `.recalls { gap: 2px; margin: 0 0 8px }`（:138-145）。
          padding: const EdgeInsets.only(bottom: 8),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              for (final session in sessions)
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    // `.recallLabel { color: label-secondary }`（:153-156）。
                    Flexible(
                      child: Text(
                        session.label,
                        style: TextStyle(color: pal.labelSecondary),
                      ),
                    ),
                    // `.recall { gap: 8px }`（:147-151）。
                    const SizedBox(width: 8),
                    // `.recallCounts { flex: none; color: label-caption }`（:158-161）。
                    Text(
                      _L.recallCounts(session.retained, session.omitted),
                      style: TextStyle(color: pal.labelCaption),
                    ),
                    if (session.truncated) ...<Widget>[
                      const SizedBox(width: 8),
                      Text(_L.recallTruncated, style: TextStyle(color: pal.labelCaption)),
                    ],
                  ],
                ),
            ],
          ),
        ),
        _ModelFacingContent(content: content),
      ],
    );
  }
}

// ---------------------------------------------------------------- 图标
//
// 三个图标的几何按 ui-primitives 的 artwork 表照抄（原版 svg 的 path 序列）：
//   * browse-outline（SystemPromptRow 与工具变更行共用）：两条描边横线 + 一个**填充**的
//     文档外框（原版就是 stroke 路径与 fill 路径混在同一个 16×16 svg 里）；
//   * context-injection-outline：四条描边路径；
//   * ReferenceIconRegular kind="session"：三条描边路径。
//
// DshIcon 只在「整条 path 填充」或「整条 path 描边」二选一，所以 browse 的混合图形
// 用两层 DshIcon 叠在同一个 16×16 viewBox 上画（几何原点一致，叠加不会错位）。

class _Icons {
  _Icons._();

  /// browse-outline 的填充外框，viewBox 0 0 16 16。
  static final Path browseFrame = _path((Path p) {
    p.moveTo(12.5, 1.32617);
    p.cubicTo(13.3039, 1.32617, 14, 1.95171, 14, 2.77637);
    p.lineTo(14, 13.2246);
    p.cubicTo(13.9996, 14.0489, 13.3036, 14.6738, 12.5, 14.6738);
    p.lineTo(3.5, 14.6738);
    p.cubicTo(2.69637, 14.6738, 2.00042, 14.0489, 2, 13.2246);
    p.lineTo(2, 2.77637);
    p.cubicTo(2, 1.95171, 2.69613, 1.32617, 3.5, 1.32617);
    p.lineTo(12.5, 1.32617);
    p.close();
    p.moveTo(3.5, 2.32617);
    p.cubicTo(3.1993, 2.32617, 3, 2.55186, 3, 2.77637);
    p.lineTo(3, 13.2246);
    p.cubicTo(3.00044, 13.4489, 3.19963, 13.6738, 3.5, 13.6738);
    p.lineTo(12.5, 13.6738);
    p.cubicTo(12.8004, 13.6738, 12.9996, 13.4489, 13, 13.2246);
    p.lineTo(13, 2.77637);
    p.cubicTo(13, 2.55186, 12.8007, 2.32617, 12.5, 2.32617);
    p.lineTo(3.5, 2.32617);
    p.close();
  });

  /// browse-outline 的两条内容横线（描边）。
  static final Path browseLines = _path((Path p) {
    p.moveTo(4.9375, 5.90295);
    p.lineTo(11.0625, 5.90295);
    p.moveTo(4.9375, 9.02991);
    p.lineTo(8.27841, 9.02991);
  });

  /// context-injection-outline，viewBox 0 0 16 16，全部描边。
  static final Path contextInjection = _path((Path p) {
    p.moveTo(5, 2.5);
    p.lineTo(3.5, 2.5);
    p.cubicTo(3.23478, 2.5, 2.98043, 2.60536, 2.79289, 2.79289);
    p.cubicTo(2.60536, 2.98043, 2.5, 3.23478, 2.5, 3.5);
    p.lineTo(2.5, 13.5);
    p.cubicTo(2.5, 13.7652, 2.60536, 14.0196, 2.79289, 14.2071);
    p.cubicTo(2.98043, 14.3946, 3.23478, 14.5, 3.5, 14.5);
    p.lineTo(12.5, 14.5);
    p.cubicTo(12.7652, 14.5, 13.0196, 14.3946, 13.2071, 14.2071);
    p.cubicTo(13.3946, 14.0196, 13.5, 13.7652, 13.5, 13.5);
    p.lineTo(13.5, 3.5);
    p.cubicTo(13.5, 3.23478, 13.3946, 2.98043, 13.2071, 2.79289);
    p.cubicTo(13.0196, 2.60536, 12.7652, 2.5, 12.5, 2.5);
    p.lineTo(11, 2.5);
    p.moveTo(8, 0.5);
    p.lineTo(8, 7.5);
    p.moveTo(5.5, 5);
    p.lineTo(8, 7.5);
    p.lineTo(10.5, 5);
    p.moveTo(5.5, 11);
    p.lineTo(10.5, 11);
  });

  /// ReferenceIconRegular kind="session"，viewBox 0 0 16 16，全部描边。
  static final Path referenceSession = _path((Path p) {
    p.moveTo(5, 6.75);
    p.lineTo(11, 6.75);
    p.moveTo(5, 9);
    p.lineTo(8, 9);
    p.moveTo(2.37067, 11.2497);
    p.cubicTo(1.5872, 9.89252, 1.32042, 8.29798, 1.61945, 6.7597);
    p.cubicTo(1.91847, 5.22141, 2.76317, 3.84293, 3.99801, 2.87809);
    p.cubicTo(5.23285, 1.91325, 6.7747, 1.427, 8.33964, 1.50888);
    p.cubicTo(9.90458, 1.59076, 11.3873, 2.23526, 12.5147, 3.32369);
    p.cubicTo(13.6422, 4.41232, 14.3384, 5.8717, 14.4751, 7.43304);
    p.cubicTo(14.6118, 8.99438, 14.1797, 10.5525, 13.2585, 11.8205);
    p.cubicTo(12.3372, 13.0885, 10.9889, 13.9809, 9.4617, 14.3334);
    p.cubicTo(8.18666, 14.6277, 6.8587, 14.529, 5.64964, 14.0601);
    p.cubicTo(5.17095, 13.8745, 4.76937, 13.4929, 4.26509, 13.3963);
    p.cubicTo(3.67389, 13.2832, 2.95232, 13.5595, 2.0377, 14.3334);
  });

  /// 三个图标的 viewBox 都是 0 0 16 16（与原版 svg 同）。
  static const List<double> vb = <double>[0, 0, 16, 16];

  static Path _path(void Function(Path) build) {
    final Path p = Path();
    build(p);
    return p;
  }
}

/// 原版 IconBrowseOutlineRegular size=14（即 browse-outline，regular 档描边 1）。
class _BrowseIcon extends StatelessWidget {
  const _BrowseIcon({required this.size, required this.color});

  final double size;
  final Color color;

  @override
  Widget build(BuildContext context) => SizedBox(
        width: size,
        height: size,
        child: Stack(
          children: <Widget>[
            DshIcon(
              path: _Icons.browseFrame,
              viewBox: _Icons.vb,
              size: size,
              color: color,
              filled: true,
            ),
            DshIcon(
              path: _Icons.browseLines,
              viewBox: _Icons.vb,
              size: size,
              color: color,
              strokeWidth: 1,
            ),
          ],
        ),
      );
}

/// 原版 IconContextInjectionOutlineRegular size=14。
class _ContextInjectionIcon extends StatelessWidget {
  const _ContextInjectionIcon({required this.size, required this.color});

  final double size;
  final Color color;

  @override
  Widget build(BuildContext context) => SizedBox(
        width: size,
        height: size,
        child: DshIcon(
          path: _Icons.contextInjection,
          viewBox: _Icons.vb,
          size: size,
          color: color,
          strokeWidth: 1,
        ),
      );
}

/// 原版 span[data-context-recall-icon] 里的 ReferenceIconRegular kind=session。
class _RecallIcon extends StatelessWidget {
  const _RecallIcon({required this.size, required this.color});

  final double size;
  final Color color;

  @override
  Widget build(BuildContext context) => SizedBox(
        width: size,
        height: size,
        child: DshIcon(
          path: _Icons.referenceSession,
          viewBox: _Icons.vb,
          size: size,
          color: color,
          strokeWidth: 1,
        ),
      );
}

// ---------------------------------------------------------------- 共享行 chrome
//
// 原版 DisclosureRow（ui-primitives）的 Flutter 版，只保留本文件两个组件用到的形状：
//   * root：flex column；[data-open] 时 padding-bottom 4（ContextInjectionRow.module.css:8-10）；
//   * header/row：单行 calc(24px + delta)，[data-expandable] 才可点，色 label-tertiary；
//   * leading：calc(16px + delta) 方框 + margin-right 6，展开时换 chevron-up，
//     图标本身 calc(14px + delta)；
//   * title：字号走次级轴（13px）、行高走正文轴 calc(24px + delta)，flex none；
//   * 折叠内容（collapsedContent）：.sep 2×2 圆点 + .source / .summary；
//   * 展开体紧跟标题行，无过渡动画（原版就是 i && y）。

class _DisclosureRow extends StatelessWidget {
  const _DisclosureRow({
    required this.title,
    required this.icon,
    required this.open,
    required this.expandable,
    required this.onToggle,
    required this.body,
    this.collapsedContent,
    this.keepContentWhenOpen = false,
  });

  final String title;

  /// 折叠态图标（展开态一律换成 chevron-up）。
  final Widget icon;
  final bool open;

  /// 假 = 原版不绑 onClick、aria-expanded 也不发（不可点）。
  final bool expandable;
  final VoidCallback onToggle;

  /// 展开体；null 表示这行没有正文。
  final Widget? body;

  /// 标题右侧的折叠内容（生产者名 / 摘要）。
  final Widget? collapsedContent;

  /// 原版 keepContentWhenOpen：展开后折叠内容仍然留在标题行上。
  final bool keepContentWhenOpen;

  @override
  Widget build(BuildContext context) {
    final DshPalette pal = DshPalette.of(context);
    final ChatMetrics m = ChatMetricsScope.of(context);
    final double rowLine = m.line(24);
    final double leading = m.line(16);
    final double glyph = m.line(14);
    final double titleSize = m.secondarySize(13);
    final TextStyle titleStyle = DshText.secondary.copyWith(
      color: pal.labelTertiary,
      fontSize: titleSize,
      height: rowLine / titleSize,
    );

    final Widget header = SizedBox(
      height: rowLine,
      child: Row(
        children: <Widget>[
          SizedBox(
            width: leading,
            height: leading,
            child: Center(
              // 原版展开态换 chevron-up-outline，并套 chevronClassName；
              // 两行的 chevron 都指 --dsw-alias-label-secondary（.chevron 规则）。
              child: open
                  ? DshIcon(
                      path: DshIcons.chevronUp,
                      viewBox: DshIcons.chevronUpVb,
                      size: glyph,
                      color: pal.labelSecondary,
                    )
                  : icon,
            ),
          ),
          // .leading 的 margin-right: 6px（DisclosureRow 的 leading 规则）。
          const SizedBox(width: 6),
          // 标题 + 折叠内容共处一个**有界**的 Flex 段，对应原版行上的
          // `overflow: hidden`：「标题 flex: none、摘要 flex: 1 1 auto」。
          // 外层 Flexible 负责给出上界（Flutter 的 Row 不会给非 flex 子项有界宽度，
          // 内层若直接放 Flexible 会报 unbounded 约束），内层再按 CSS 的
          // 「标题不缩、摘要吃掉剩余」排布。
          Flexible(
            fit: FlexFit.loose,
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                Text(
                  title,
                  maxLines: 1,
                  softWrap: false,
                  overflow: TextOverflow.clip,
                  style: titleStyle,
                ),
                if (collapsedContent != null && (keepContentWhenOpen || !open))
                  collapsedContent!,
              ],
            ),
          ),
        ],
      ),
    );

    final Widget content = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        header,
        if (open && body != null) body!,
      ],
    );

    final Widget padded = Padding(
      // .root[data-open] { padding-bottom: 4px }
      padding: EdgeInsets.only(bottom: open ? 4 : 0),
      child: content,
    );

    if (!expandable) return padded;
    return GestureDetector(
      // 原版 expandOnRowClick：整行（含右侧折叠内容）都是点击区。
      onTap: onToggle,
      behavior: HitTestBehavior.opaque,
      child: padded,
    );
  }
}

/// 原版 .sep（ContextInjectionRow.module.css:18-25）：2×2 圆点、四周各 8。
///
/// 原版注释：这是 ToolRow 摘要位那套几何 —— 圆点 aria-hidden，可读名只剩两段文字，
/// 两个披露行保持同一条 24px 节奏与同一个分隔形状。
class _Sep extends StatelessWidget {
  const _Sep();

  @override
  Widget build(BuildContext context) {
    final DshPalette pal = DshPalette.of(context);
    return Container(
      width: 2,
      height: 2,
      margin: const EdgeInsets.symmetric(horizontal: 8),
      decoration: BoxDecoration(
        color: pal.labelCaption,
        borderRadius: BorderRadius.circular(1),
      ),
    );
  }
}

/// .source / .summary 共用的次级行内文字：13px（次级轴）/ calc(24px + delta)。
TextStyle _inlineSecondary(BuildContext context, Color color) {
  final ChatMetrics m = ChatMetricsScope.of(context);
  final double size = m.secondarySize(13);
  return DshText.secondary.copyWith(
    color: color,
    fontSize: size,
    height: m.line(24) / size,
  );
}

// ---------------------------------------------------------------- SystemPromptRow

/// 原版 SystemPromptRow（ui-chat/src/client/chat/SystemPromptRow.tsx:25-43）。
///
/// 一条**完整的**系统提示，收起态是一行披露项；展开体是同一块 opaque 上下文表面
/// （141px 代码块滚动区 + 模型面对的原文与真实换行）。历史中途替换的那条走同一行，
/// 只是标题换成「系统提示词更新」。
class SystemPromptRow extends StatefulWidget {
  const SystemPromptRow({super.key, required this.text, this.update = false});

  /// 完整的模型可见提示文本。
  final String text;

  /// 这条提示是否替换了同位置更早的那份。
  final bool update;

  @override
  State<SystemPromptRow> createState() => _SystemPromptRowState();
}

class _SystemPromptRowState extends State<SystemPromptRow> {
  /// 原版 useState(false)（SystemPromptRow.tsx:26）：初始折叠、展开态归自己。
  bool _open = false;

  @override
  Widget build(BuildContext context) {
    final ChatMetrics m = ChatMetricsScope.of(context);
    final DshPalette pal = DshPalette.of(context);
    // SystemPromptRow.tsx:38-40：
    //   div className=css.body data-system-prompt-body
    //     OpaqueBody content=[{type:'text', text}] source=null
    // 文本为空时 OpaqueBody 跳过空 text run（ContextBody.tsx:146），整块不画 ——
    // 与原版「content 为空不产生节点」同效（这里行仍然在，只是展开体是空的）。
    final List<Map<String, dynamic>> content = <Map<String, dynamic>>[
      <String, dynamic>{'type': 'text', 'text': widget.text},
    ];
    final ContextBodySelection selection = contextBody(null, content, null);
    return _DisclosureRow(
      // SystemPromptRow.tsx:32：update 时 message.systemPromptUpdate，否则 systemPrompt。
      title: widget.update ? _L.systemPromptUpdate : _L.systemPrompt,
      // SystemPromptRow.tsx:30：IconBrowseOutlineRegular size=14
      icon: _BrowseIcon(size: m.line(14), color: pal.labelTertiary),
      open: _open,
      // SystemPromptRow.tsx:34-35：expandable + expandOnRowClick 恒为真。
      expandable: true,
      onToggle: () => setState(() => _open = !_open),
      body: _ContextBodySurface(child: selection.build(context)),
    );
  }
}

// ---------------------------------------------------------------- ContextInjectionRow

/// 原版 ContextInjectionRow（ui-chat/src/client/chat/ContextInjectionRow.tsx:31-93）。
///
/// 用工具调用披露项同一套 chrome 呈现「记入历史的非用户消息」：标题说明这段上下文
/// 扮演的角色，紧挨着是持久 source 指名的生产者 —— 这样一份注入的技能目录、
/// 一个工作区指令文件、一次召回会话，不展开也能区分。
/// 展开体按生产者声明的 form 呈现；form 缺失/不认识时走 opaque 兜底。
class ContextInjectionRow extends StatefulWidget {
  const ContextInjectionRow({
    super.key,
    required this.content,
    required this.producer,
    required this.form,
    this.source,
  });

  /// 持久内容块（原版 ContextMessageNode['content']）。
  final List<Map<String, dynamic>> content;

  /// 由 contextProducerOf(source) 投影出的角色与生产者名。
  final ContextProducerView producer;

  /// 由 contextFormOf(source) 投影出的声明 form；null = opaque。
  final ContextForm? form;

  /// 持久 source 本体（原版 ContextMessageNode['source']，opaque 体要读它的字段）。
  final Object? source;

  @override
  State<ContextInjectionRow> createState() => _ContextInjectionRowState();
}

class _ContextInjectionRowState extends State<ContextInjectionRow> {
  /// 原版 useState(false)（ContextInjectionRow.tsx:32）。
  bool _open = false;

  @override
  Widget build(BuildContext context) {
    final ChatMetrics m = ChatMetricsScope.of(context);
    final DshPalette pal = DshPalette.of(context);

    // ContextInjectionRow.tsx:35：先解析展开体，再据此决定图标与标题 ——
    // 标记必须说的是「这行实际显示了什么」，而不是生产者声明了什么。
    final ContextBodySelection selection =
        contextBody(widget.form, widget.content, widget.source);

    // ContextInjectionRow.tsx:37-39：全部块都是工具变更块时，整块走工具变更形态。
    final List<Map<String, dynamic>>? toolBlocks = _toolChangeBlocks(widget.content);
    final List<String> added = <String>[
      if (toolBlocks != null)
        for (final block in toolBlocks)
          if (block['type'] == 'tool-addition' && block['toolName'] is String)
            block['toolName'] as String,
    ];
    final List<String> removed = <String>[
      if (toolBlocks != null)
        for (final block in toolBlocks)
          if (block['type'] == 'tool-removal' && block['toolName'] is String)
            block['toolName'] as String,
    ];
    // ContextInjectionRow.tsx:42：single = toolBlocks?.length === 1 ? toolBlocks[0] : undefined
    final Map<String, dynamic>? single =
        toolBlocks != null && toolBlocks.length == 1 ? toolBlocks.first : null;

    // ContextInjectionRow.tsx:43-48：折叠行的一行账本；单块时不写（标题已经点名了）。
    final String? toolSummary;
    if (toolBlocks == null || single != null) {
      toolSummary = null;
    } else if (added.isNotEmpty && removed.isNotEmpty) {
      toolSummary = _L.toolsChanged(added.length, removed.length);
    } else if (added.isNotEmpty) {
      toolSummary = _L.toolsAddedCount(added.length);
    } else {
      toolSummary = _L.toolsRemovedCount(removed.length);
    }

    // ContextInjectionRow.tsx:53-55：图标。工具变更块 → browse；召回 → 引用图标；
    // 其余 → 上下文注入图标。
    final Widget icon;
    if (toolBlocks != null) {
      icon = _BrowseIcon(size: m.line(14), color: pal.labelTertiary);
    } else if (widget.producer.role == ContextRole.recall) {
      icon = _RecallIcon(size: m.line(14), color: pal.labelTertiary);
    } else {
      icon = _ContextInjectionIcon(size: m.line(14), color: pal.labelTertiary);
    }

    // ContextInjectionRow.tsx:57：标题。
    final String title;
    if (single != null) {
      final String name = single['toolName'] is String ? single['toolName'] as String : '';
      title = single['type'] == 'tool-addition' ? _L.toolAdded(name) : _L.toolRemoved(name);
    } else if (toolBlocks != null) {
      title = _L.toolsUpdated;
    } else if (widget.producer.role == ContextRole.recall) {
      title = _L.contextRecall;
    } else {
      title = _L.contextInjection;
    }

    // ContextInjectionRow.tsx:58-77：标题右侧的折叠内容。
    Widget? collapsed;
    if (toolSummary != null) {
      collapsed = Row(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          const _Sep(),
          Flexible(
            child: Text(
              toolSummary,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: _inlineSecondary(context, pal.labelTertiary),
            ),
          ),
        ],
      );
    } else if (toolBlocks != null || widget.producer.label == null) {
      // 工具变更行已被标题说完；没有生产者名的 source 连圆点一起不画
      // （原版注释：可读名只剩两段文字时才需要一个分隔点）。
      collapsed = null;
    } else {
      collapsed = Row(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          const _Sep(),
          Flexible(
            child: Text(
              widget.producer.label!,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: _inlineSecondary(context, pal.labelTertiary),
            ),
          ),
          if (selection.summary != null) ...<Widget>[
            const _Sep(),
            Flexible(
              child: Text(
                selection.summary!,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: _inlineSecondary(context, pal.labelTertiary),
              ),
            ),
          ],
        ],
      );
    }

    // ContextInjectionRow.tsx:84-91：展开体。工具变更块不走 form 体，改成逐行名单。
    final Widget bodyContent;
    if (toolBlocks == null) {
      bodyContent = selection.build(context);
    } else {
      bodyContent = Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          // .toolChanges { white-space: nowrap }：两份名单各自一行、不折。
          if (added.isNotEmpty) Text(_L.toolsAdded(added.join(', ')), softWrap: false),
          if (removed.isNotEmpty) Text(_L.toolsRemoved(removed.join(', ')), softWrap: false),
        ],
      );
    }

    return _DisclosureRow(
      title: title,
      icon: icon,
      // ContextInjectionRow.tsx:79-80：单块时这一行**不可展开**、也永远不处于展开态
      // （名单已经在标题里写完）。
      open: _open && single == null,
      expandable: single == null,
      onToggle: () => setState(() => _open = !_open),
      // ContextInjectionRow.tsx:78：keepContentWhenOpen —— 展开后折叠内容仍然可见。
      keepContentWhenOpen: true,
      collapsedContent: collapsed,
      body: _ContextBodySurface(child: bodyContent),
    );
  }
}

/// 原版 ContextInjectionRow.tsx:37-39：内容非空且**每一块**都是工具变更块时，
/// 整块内容才算「工具变更」；混入任何其它块就退回通用上下文呈现。
List<Map<String, dynamic>>? _toolChangeBlocks(List<Map<String, dynamic>> content) {
  if (content.isEmpty) return null;
  for (final block in content) {
    final Object? type = block['type'];
    if (type != 'tool-addition' && type != 'tool-removal') return null;
  }
  return content;
}
