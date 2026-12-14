/// 用户气泡里**已确认**的 `/名字` 技能引用 chip（W7 条 2）。
///
/// 逐条照抄原版 `dsh-client-ui-skill` 的两件：
///
///   1. **文本规则** `skillReferenceRule`（`client/user-text-rules.ts:17-36`）：
///      在原文里找**最近一个**被名单确认的 `/名字` token，且 token 必须
///      空白边界完整 —— `/usr/bin`、`5/8`、`/kb-rag.md` 都不算（同文件 :21-23）。
///      本仓的等价实现是 `matchSkillReference`（`ui/skill_view.dart:536`），
///      本文件不重写它，只补「一个气泡里可能有**多个** chip」这条迭代读取。
///   2. **chip 外观** `SkillReference`（`ui-skill/src/client/SkillReference.tsx:21-27`）：
///      `appearance='skill'`、`label='/' + name`、`title=原文切片`、
///      **可交互才给 onActivate**（本仓 `ui/skill_view.dart:614`）。
///
/// 名单（`skillNames`）来自 `skills/list` 落定目录的 `name` 列表
/// （原版 `source.lexicon(session)`，`ui-skill/src/client/index.ts:191-193`）。名单为空时
/// 规则立即放弃匹配（`user-text-rules.ts:26-28`），所以**没有技能目录的会话**
/// 气泡保持纯文本，与原版一致。
///
/// 与 `ui/secret_mask.dart` 的关系：气泡正文当前由 `SecretMaskedText` 画
/// （凭据遮挡，原版 `conversation.user.text.node` 的 key=`secret` 节点）。
/// 原版同一槽位上还有 key=`skill` 的节点
/// （priority 100，`ui-skill/src/client/index.ts:235-245`），
/// 两个节点在原文上**重叠**：保留遮挡不动，把技能 token 的字符范围作为
/// 可覆盖区间交出去（[skillReferenceSpans]），接线方在 `SecretMaskedText`
/// 外层按区间替换即可。本文件不碰 `chat_row.dart`（高冲突纪律）。
library;

import 'package:material_ui/material_ui.dart';

import '../dsh/theme.dart';
import 'skill_view.dart';

/// 一个技能引用 chip 的显示数据：区间 + 名字 + 原文切片。
@immutable
class SkillReferenceSpan {
  const SkillReferenceSpan({
    required this.start,
    required this.end,
    required this.name,
    required this.raw,
  });

  /// 起始下标（含 `/`）。
  final int start;

  /// 结束下标（不含，即名字最后一个字符之后）。
  final int end;

  /// 不带斜杠的技能名。
  final String name;

  /// 原文切片（chip 的 title，`SkillReference.tsx:25` 的 `title={raw}`）。
  final String raw;

  /// chip 上的文案（`label='/' + name`，`SkillReference.tsx:24`）。
  String get label => '/$name';

  @override
  bool operator ==(Object other) =>
      other is SkillReferenceSpan &&
      other.start == start &&
      other.end == end &&
      other.name == name &&
      other.raw == raw;

  @override
  int get hashCode => Object.hash(start, end, name, raw);

  @override
  String toString() => 'SkillReferenceSpan($start..$end $name)';
}

/// 从 [from] 起把原文里**全部**已确认的 `/名字` token 扫出来。
///
/// 规则逐条复用 `matchSkillReference`（`ui/skill_view.dart:536-572`，
/// 即 `user-text-rules.ts:20-34` 的逐行移植）：
///   * `(^|\s)/([a-z0-9]+(?:-[a-z0-9]+)*)(?=\s|$)` 的同一形状 —— 斜杠前是行首或空白、
///     名字后是行尾或空白；
///   * 名字必须**恰好**在 [skillNames] 里（已确认名单）；
///   * 名单为空时一个都匹配不到（`user-text-rules.ts:26-28`）。
///
/// 迭代方式 = 原版 `matchAll`
/// （`ui-skill/src/client/user-text-rules.ts:24` 的 `tokens.exec` 循环）：每次在**上一个命中之前**
/// 的位置继续找「最近一个」命中（`from = last.start + 1`），与 `/…/g` 的
/// `lastIndex` 推进口径一致，不会把同一处 token 数两遍、也不会跳过后面的命中。
List<SkillReferenceSpan> skillReferenceSpans(
  String text, {
  required List<String> skillNames,
}) {
  if (text.isEmpty || skillNames.isEmpty) return const <SkillReferenceSpan>[];
  final List<SkillReferenceSpan> spans = <SkillReferenceSpan>[];
  int from = 0;
  while (from < text.length) {
    final SkillReferenceToken? token =
        matchSkillReference(text, from: from, skillNames: skillNames);
    if (token == null) break;
    spans.add(SkillReferenceSpan(
      start: token.start,
      end: token.end,
      name: token.name,
      raw: token.rawIn(text),
    ));
    // 下一轮从本命中的**下一个字符**起步：与全局正则的 lastIndex 推进一致。
    from = token.start + 1;
  }
  return spans;
}

/// 气泡正文切成「纯文本段 / 技能 chip 段」的片段表。
///
/// 原版把 skill 节点画在文本节点**之上**（同一个 `conversation.user.text.node` 槽，
/// 各自 key、各自 priority），渲染结果就是「一段普通文字 + 一个 chip + 一段普通文字」。
/// Flutter 侧的等价物是一串 `TextSpan`：普通段照抄气泡的字号/行高，chip 段用
/// [SkillReference] 的同一套字色与字重（代码族 + 500 + businessPrimary）。
///
/// chip 在预览态只是带样式的文字（原版 `interactive` 为假时不给 onActivate，
/// `SkillReference.tsx:17-19`）；激活动作由 `SkillReference` 那个状态组件承担。
List<InlineSpan> skillReferenceInlineSpans(
  String text, {
  required List<String> skillNames,
  required DshPalette pal,
  required TextStyle plain,
}) {
  final List<SkillReferenceSpan> spans = skillReferenceSpans(text, skillNames: skillNames);
  if (spans.isEmpty) {
    return <InlineSpan>[TextSpan(text: text, style: plain)];
  }
  final List<InlineSpan> out = <InlineSpan>[];
  int cursor = 0;
  for (final SkillReferenceSpan span in spans) {
    if (span.start > cursor) {
      out.add(TextSpan(text: text.substring(cursor, span.start), style: plain));
    }
    out.add(TextSpan(
      text: span.label,
      // 与原版 chip 同款：不改字号（继承气泡），只换代码族与 500 权重
      // （`ui/skill_view.dart:651-659`，对应 `ReferenceChip.module.css`）。
      style: plain.copyWith(
        fontFamily: DshFonts.code,
        fontWeight: FontWeight.w500,
        color: pal.businessPrimary,
      ),
      // 原版 chip 的 `title={raw}`：长按/悬停给出原文切片。
      semanticsLabel: span.raw,
    ));
    cursor = span.end;
  }
  if (cursor < text.length) {
    out.add(TextSpan(text: text.substring(cursor), style: plain));
  }
  return out;
}

