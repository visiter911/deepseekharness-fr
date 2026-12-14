/// W7 条 2「已确认 /名字 的用户文本技能引用 chip」的行为测试。
///
/// 期望值全部来自原版 `dsh-client-ui-skill/src/client/user-text-rules.ts:17-36`
/// 与 `skill-tool-src` 的 SKILL_GESTURE（`dsh-tool-skill/src/index.ts:429`）：
///   * token 形状 `(^|\s)/([a-z0-9]+(?:-[a-z0-9]+)*)(?=\s|$)` —— 斜杠前是行首
///     或空白、名字后是行尾或空白；
///   * 名字必须**恰好**在已确认名单里（`user-text-rules.ts:30`）；
///   * 名单为空立即放弃（`:26-28`）；
///   * 一个气泡里可以有多个 chip（原版 `matchAll`，`:24`）；
///   * chip 文案 `/名字`、title 是原文切片（`SkillReference.tsx:24-25`）。
library;

import 'package:dsh_flutter/dsh/theme.dart';
import 'package:dsh_flutter/ui/skill_reference_text.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  const List<String> names = <String>['kb-rag', 'pdf', 'x'];

  group('skillReferenceSpans（逐条对照 user-text-rules.ts:20-34）', () {
    test('单个命中：区间与 name/raw 都对', () {
      final List<SkillReferenceSpan> got =
          skillReferenceSpans('看这个 /kb-rag 一眼', skillNames: names);
      expect(got, hasLength(1));
      final SkillReferenceSpan s = got.single;
      expect(s.start, 4);
      expect(s.end, 11);
      expect(s.name, 'kb-rag');
      expect(s.raw, '/kb-rag');
      expect(s.label, '/kb-rag');
    });

    test('一个气泡里多个命中：全部扫出、区间不重叠、顺序从左到右', () {
      final List<SkillReferenceSpan> got = skillReferenceSpans(
        '/pdf 和 /kb-rag 都要',
        skillNames: names,
      );
      expect(got, hasLength(2));
      expect(got[0].name, 'pdf');
      expect(got[0].start, 0, reason: '行首命中（(^|\\s) 的 ^ 分支）');
      expect(got[1].name, 'kb-rag');
      expect(got[1].start, 7, reason: '/pdf 与「 和 」共 7 个字符');
      expect(got[0].end, lessThanOrEqualTo(got[1].start));
    });

    test('行首的 /名字 也算命中（^ 分支）', () {
      expect(
        skillReferenceSpans('/pdf', skillNames: names).single.name,
        'pdf');
    });

    test('句末的 /名字 也算命中（(?=\\s|\$) 的 \$ 分支）', () {
      final List<SkillReferenceSpan> got =
          skillReferenceSpans('用 /pdf', skillNames: names);
      expect(got.single.end, 6);
    });

    test('未确认的名字不画（白名单精确匹配）', () {
      expect(
        skillReferenceSpans('/nope 走开', skillNames: names),
        isEmpty);
      // 名字只是名单条目的前缀也不算（必须恰好相等）。
      expect(
        skillReferenceSpans('/kb 看一眼', skillNames: names),
        isEmpty);
    });

    test('文件路径与分数不算（斜杠前/后不是空白边界）', () {
      expect(
        skillReferenceSpans('cat /usr/bin/x', skillNames: names),
        isEmpty);
      expect(skillReferenceSpans('比例 5/8 左右', skillNames: names), isEmpty);
    });

    test('名字后紧跟其它字符不算（/kb-rag.md 是路径不是手势）', () {
      expect(
        skillReferenceSpans('/kb-rag.md', skillNames: names),
        isEmpty);
    });

    test('名单为空 -> 一个都不匹配（原版 :26-28 立即放弃）', () {
      expect(
        skillReferenceSpans('/pdf /kb-rag', skillNames: const <String>[]),
        isEmpty);
      expect(skillReferenceSpans('', skillNames: names), isEmpty);
    });

    test('多个空白分隔的 token：记录全部而不是只记最近一个', () {
      final List<SkillReferenceSpan> got = skillReferenceSpans(
        '先 /x 再 /pdf 再 /kb-rag',
        skillNames: names,
      );
      expect(got.map((SkillReferenceSpan s) => s.name).toList(),
          <String>['x', 'pdf', 'kb-rag']);
    });
  });

  group('skillReferenceInlineSpans（气泡正文切段）', () {
    final TextStyle plain = const TextStyle(fontSize: 14);
    final Color primary = DshPalette.byBrightness(Brightness.light).businessPrimary;

    test('无命中时整段是一根纯文本 span', () {
      final List<InlineSpan> spans = skillReferenceInlineSpans(
        '没有引用的正文',
        skillNames: names,
        pal: DshPalette.byBrightness(Brightness.light),
        plain: plain,
      );
      expect(spans, hasLength(1));
      expect((spans.single as TextSpan).text, '没有引用的正文');
    });

    test('命中时切成 文字/chip/文字 三段，chip 文案是 /名字', () {
      final List<InlineSpan> spans = skillReferenceInlineSpans(
        '看 /pdf 这个',
        skillNames: names,
        pal: DshPalette.byBrightness(Brightness.light),
        plain: plain,
      );
      expect(spans, hasLength(3));
      expect((spans[0] as TextSpan).text, '看 ');
      expect((spans[1] as TextSpan).text, '/pdf');
      expect((spans[1] as TextSpan).style?.color, primary,
          reason: 'chip 字色取自 pal.businessPrimary');
      expect((spans[1] as TextSpan).style?.fontWeight, FontWeight.w500);
      expect((spans[1] as TextSpan).semanticsLabel, '/pdf',
          reason: 'title=原文切片（斜杠前无空白时切片就是 token 本身）');
      expect((spans[2] as TextSpan).text, ' 这个');
    });

    test('末尾命中时不留空尾巴', () {
      final List<InlineSpan> spans = skillReferenceInlineSpans(
        '用 /pdf',
        skillNames: names,
        pal: DshPalette.byBrightness(Brightness.light),
        plain: plain,
      );
      expect(spans, hasLength(2));
      expect((spans.last as TextSpan).text, '/pdf');
    });
  });
}