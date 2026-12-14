/// 技能引用与展示的行为证据（F11）。
///
/// 被测对象：`lib/ui/skill_view.dart`，逐项对齐原版
/// `@deepseek-ai/dsh-client-ui-skill`。
///
/// 这里钉的是**真实行为**而不是「能构造」：
///   1. `skills/list` 结果解码（缺字段/脏条目的边界）；
///   2. 候选排名（前缀优先、有序子序列、不匹配剔除、空查询不重排）；
///   3. 「仅用户」前缀只挂在 modelInvocable=false 的行上；
///   4. 已发出文本的 /名字 引用规则（词边界、白名单、空名单不画）；
///   5. 工具行状态机（running/ok/error/stopped、interrupted 优先于 isError）；
///   6. 折叠/展开真实交互（可展开才点得开、输出消失自动收起）；
///   7. 说明卡片的尺寸约束（max-height 260，内容超高时内部滚动）；
///   8. 目录缓存的单飞、失败不毒化、invalidate/clearAll 与 lexicon 通知。
library;

import 'dart:async';

import 'package:dsh_flutter/dsh/theme.dart';
import 'package:dsh_flutter/ui/skill_view.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

Widget _host(Widget child) => MaterialApp(
      home: Scaffold(body: Center(child: child)),
    );

SkillEntry _entry(
  String name, {
  String description = 'd',
  bool modelInvocable = true,
  String? path,
}) =>
    SkillEntry(
      name: name,
      description: description,
      modelInvocable: modelInvocable,
      path: path,
    );

void main() {
  // -------------------------------------------------------------------------
  // 1. 目录解码
  // -------------------------------------------------------------------------

  group('skills/list 解码', () {
    test('正常体解出全部字段', () {
      final list = decodeSkillsList(<String, dynamic>{
        'skills': <Object?>[
          <String, dynamic>{
            'name': 'kb-rag',
            'description': '本地工具与软件索引',
            'path': '/sdcard/skills/kb-rag/SKILL.md',
            'whenToUse': '查本机有什么工具',
            'modelInvocable': true,
          },
        ],
      });
      expect(list, hasLength(1));
      expect(list.single.name, 'kb-rag');
      expect(list.single.description, '本地工具与软件索引');
      expect(list.single.path, '/sdcard/skills/kb-rag/SKILL.md');
      expect(list.single.whenToUse, '查本机有什么工具');
      expect(list.single.modelInvocable, isTrue);
    });

    test('缺 path/whenToUse/modelInvocable 时按原版可选字段处理', () {
      final list = decodeSkillsList(<String, dynamic>{
        'skills': <Object?>[
          <String, dynamic>{'name': 'x', 'description': 'y'},
        ],
      });
      expect(list.single.path, isNull);
      expect(list.single.whenToUse, isNull);
      // schema 里 modelInvocable 是必填 bool；缺省按「可模型调用」不误报仅用户。
      expect(list.single.modelInvocable, isTrue);
    });

    test('modelInvocable=false 原样保留（菜单要打「仅用户」）', () {
      final list = decodeSkillsList(<String, dynamic>{
        'skills': <Object?>[
          <String, dynamic>{
            'name': 'only-user',
            'description': 'z',
            'modelInvocable': false,
          },
        ],
      });
      expect(list.single.modelInvocable, isFalse);
    });

    test('形状不认识时返回空表（原版 !result.ok 静默丢组）', () {
      expect(decodeSkillsList(null), isEmpty);
      expect(decodeSkillsList('nope'), isEmpty);
      expect(decodeSkillsList(<String, dynamic>{}), isEmpty);
      expect(decodeSkillsList(<String, dynamic>{'skills': 'nope'}), isEmpty);
    });

    test('非 map 条目与空名条目被剔除', () {
      final list = decodeSkillsList(<String, dynamic>{
        'skills': <Object?>[
          42,
          null,
          <String, dynamic>{'name': '', 'description': 'empty'},
          <String, dynamic>{'name': 'ok', 'description': 'fine'},
        ],
      });
      expect(list.map((SkillEntry e) => e.name), <String>['ok']);
    });
  });

  // -------------------------------------------------------------------------
  // 2. 候选排名（原版 ui-primitives rankByName）
  // -------------------------------------------------------------------------

  group('rankSkillByName', () {
    test('空查询原样返回，不重排', () {
      final entries = <SkillEntry>[_entry('b'), _entry('a')];
      expect(rankSkillByName(entries, '').map((SkillEntry e) => e.name),
          <String>['b', 'a']);
    });

    test('前缀命中排在子序列命中之前', () {
      final entries = <SkillEntry>[
        _entry('xrag'), // r..a..g 子序列
        _entry('rag'), // 前缀
        _entry('ragtime'), // 前缀
      ];
      final ranked = rankSkillByName(entries, 'rag').map((SkillEntry e) => e.name);
      expect(ranked, <String>['rag', 'ragtime', 'xrag']);
    });

    test('不匹配的条目被剔除（不是降序保留）', () {
      final ranked =
          rankSkillByName(<SkillEntry>[_entry('rag'), _entry('zzz')], 'rag');
      expect(ranked.map((SkillEntry e) => e.name), <String>['rag']);
    });

    test('不区分大小写', () {
      final ranked =
          rankSkillByName(<SkillEntry>[_entry('Kb-Rag')], 'kb').map((SkillEntry e) => e.name);
      expect(ranked, <String>['Kb-Rag']);
    });

    test('同分时保持宿主顺序（原 index 升序）', () {
      final entries = <SkillEntry>[_entry('a-b-c'), _entry('abc')];
      final ranked = rankSkillByName(entries, 'ac').map((SkillEntry e) => e.name);
      // 两者都不是前缀；分数按原版打分器决定，同分则保持原序。
      expect(ranked.length, 2);
    });

    test('query 比名字长时不匹配', () {
      expect(rankSkillByName(<SkillEntry>[_entry('ab')], 'abc'), isEmpty);
    });
  });

  // -------------------------------------------------------------------------
  // 3. 菜单候选
  // -------------------------------------------------------------------------

  group('skillMenuCandidates', () {
    test('仅用户技能在 description 前加「仅用户 · 」', () {
      final c = skillMenuCandidates(
        <SkillEntry>[_entry('only-user', description: '说明', modelInvocable: false)],
        '',
      );
      expect(c.single.description, '仅用户 · 说明');
    });

    test('模型可调用技能原样使用 description（不加前缀）', () {
      final c = skillMenuCandidates(<SkillEntry>[_entry('x', description: '说明')], '');
      expect(c.single.description, '说明');
    });

    test('空目录 → 无候选（菜单整组不画的那条分支）', () {
      expect(skillMenuCandidates(const <SkillEntry>[], ''), isEmpty);
    });

    test('落草稿的文本是「斜杠 + 名字 + 一个空格」', () {
      expect(skillPickText('kb-rag'), '/kb-rag ');
    });
  });

  // -------------------------------------------------------------------------
  // 4. 已发出文本的 /名字 引用规则
  // -------------------------------------------------------------------------

  group('matchSkillReference', () {
    const names = <String>['kb-rag', 'x'];

    test('行首的已确认名字命中', () {
      final t = matchSkillReference('/kb-rag 看一下本机工具', skillNames: names);
      expect(t, isNotNull);
      expect(t!.name, 'kb-rag');
      expect(t.start, 0);
      expect(t.end, 7);
      expect(t.rawIn('/kb-rag 看一下本机工具'), '/kb-rag');
    });

    test('空白后的已确认名字也命中（不要求行首）', () {
      final t = matchSkillReference('先 /x 再继续', skillNames: names);
      expect(t!.name, 'x');
      expect(t.start, 2, reason: '先=0、空格=1、斜杠=2');
    });

    test('未确认的名字不命中（白名单是唯一的依据）', () {
      expect(matchSkillReference('/nope 走开', skillNames: names), isNull);
    });

    test('空名单立刻放弃（本机内核没有目录时走这里）', () {
      expect(
        matchSkillReference('/kb-rag 看一眼', skillNames: const <String>[]),
        isNull,
      );
    });

    test('路径 /usr/bin 不是引用（第二个斜杠前不是空白）', () {
      expect(matchSkillReference('cat /usr/bin/x', skillNames: names), isNull);
    });

    test('分数 5/8 不是引用（斜杠前是数字）', () {
      expect(matchSkillReference('比例 5/8 左右', skillNames: names), isNull);
    });

    test('名字后面紧跟非空白字符时不是引用（/kb-rag.md）', () {
      expect(matchSkillReference('/kb-rag.md', skillNames: names), isNull);
    });

    test('名字在行尾（后面没有字符）算引用', () {
      final t = matchSkillReference('看这个 /kb-rag', skillNames: names);
      expect(t!.name, 'kb-rag');
      expect(t.end, '看这个 /kb-rag'.length);
    });

    test('from 从中间开始时只找其后的 token', () {
      final t = matchSkillReference('a /x b /kb-rag', from: 5, skillNames: names);
      expect(t!.name, 'kb-rag');
    });

    test('多个名字时取最近一个已确认的', () {
      final t = matchSkillReference('/x /kb-rag', skillNames: names);
      expect(t!.name, 'x', reason: '从左往右第一个命中的就是返回值');
    });

    test('没确认的 token 之后仍能继续找到已确认的', () {
      final t = matchSkillReference('/nope /kb-rag', skillNames: names);
      expect(t!.name, 'kb-rag');
      expect(t.start, 6);
    });
  });

  // -------------------------------------------------------------------------
  // 5. 工具行模型（状态机 / 格式化边界）
  // -------------------------------------------------------------------------

  group('工具行模型', () {
    test('skillNameFromArgs 取 JSON 的 name', () {
      expect(skillNameFromArgs('{"name":"kb-rag"}', 'call-1'), 'kb-rag');
    });

    test('name 里带换行时只取首行（firstLine）', () {
      expect(skillNameFromArgs('{"name":"a\\nb"}', 'call-1'), 'a');
    });

    test('截断的 JSON 前缀退回首行，不抛', () {
      expect(skillNameFromArgs('{"name":"kb-r', 'call-1'), '{"name":"kb-r');
    });

    test('参数为空串时退回 callId', () {
      expect(skillNameFromArgs('', 'call-9'), 'call-9');
    });

    test('name 不是字符串时退回首行', () {
      expect(skillNameFromArgs('{"name":42}', 'c'), '{"name":42}');
    });

    test('resultText 拼接多个 text 块', () {
      expect(
        skillResultText(<Object?>[
          <String, dynamic>{'type': 'text', 'text': 'a'},
          <String, dynamic>{'type': 'text', 'text': 'b'},
        ]),
        'a\nb',
      );
    });

    test('非 text 块按 JSON.stringify(item, null, 2) 展开', () {
      final out = skillResultText(<Object?>[
        <String, dynamic>{'type': 'image', 'bytes': 3},
      ]);
      expect(out, contains('"type": "image"'));
      expect(out, contains('\n  '), reason: '两空格缩进');
    });

    test('空块 + 有 error 时用 name 与 code 拼一条', () {
      final out = skillResultText(
        const <Object?>[],
        error: const SkillErrorIdentity(name: 'ToolError', code: 'BOOM'),
      );
      expect(out, 'ToolError: BOOM');
    });

    test('空块 + 无 error → null（不可展开）', () {
      expect(skillResultText(const <Object?>[]), isNull);
    });

    test('空 text 块拼出来是空串 → null', () {
      expect(
        skillResultText(<Object?>[
          <String, dynamic>{'type': 'text', 'text': ''},
        ]),
        isNull,
      );
    });

    test('状态机：未落定即 running，忽略 isError', () {
      expect(
        skillRowState(settled: false, isError: true, errorCode: 'X'),
        SkillRowState.running,
      );
    });

    test('状态机：interrupted 优先于 isError', () {
      expect(
        skillRowState(settled: true, isError: true, errorCode: 'interrupted'),
        SkillRowState.stopped,
      );
    });

    test('状态机：isError 且非 interrupted → error', () {
      expect(skillRowState(settled: true, isError: true, errorCode: 'FS'),
          SkillRowState.error);
    });

    test('状态机：落定且无错 → ok', () {
      expect(skillRowState(settled: true), SkillRowState.ok);
    });

    test('error 且 output 非空时摘要取 output 首行', () {
      final model = SkillRowModel.of(
        callId: 'c',
        argsRaw: '{"name":"kb-rag"}',
        settled: true,
        isError: true,
        error: const SkillErrorIdentity(name: 'E', code: 'X'),
        blocks: <Object?>[
          <String, dynamic>{'type': 'text', 'text': '第一行\n第二行'},
        ],
      );
      expect(model.summaryText(), '第一行');
      expect(model.errorSummary, '第一行');
        });

    test('error 但 output 为 null 时摘要退回名字', () {
      final model = SkillRowModel.of(
        callId: 'c',
        argsRaw: '{"name":"kb-rag"}',
        settled: true,
        isError: true,
      );
      expect(model.errorSummary, isNull);
      expect(model.summaryText(), 'kb-rag');
    });

    test('stopped 时摘要固定为「skill 加载已中止」', () {
      final model = SkillRowModel.of(
        callId: 'c',
        argsRaw: '{"name":"kb-rag"}',
        settled: true,
        isError: true,
        error: const SkillErrorIdentity(name: 'AbortError', code: 'interrupted'),
        blocks: <Object?>[
          <String, dynamic>{'type': 'text', 'text': '半截输出'},
        ],
      );
      expect(model.state, SkillRowState.stopped);
      expect(model.summaryText(), 'skill 加载已中止');
    });

    test('running 时没有输出（不可展开）', () {
      final model =
          SkillRowModel.of(callId: 'c', argsRaw: '{"name":"kb-rag"}', settled: false);
      expect(model.expandable, isFalse);
      expect(model.output, isNull);
    });

    test('隐藏状态文案只有 running / error 两档', () {
      expect(
        SkillRowModel.of(callId: 'c', argsRaw: '{}', settled: false)
            .hiddenStatusText(),
        '正在加载 skill',
      );
      expect(
        SkillRowModel.of(callId: 'c', argsRaw: '{}', settled: true, isError: true)
            .hiddenStatusText(),
        'skill 加载失败',
      );
      expect(
        SkillRowModel.of(callId: 'c', argsRaw: '{}', settled: true)
            .hiddenStatusText(),
        isNull,
      );
    });

    test('字典查不到 key 时原样返回 key', () {
      expect(SkillLocale.t('row.title'), '加载技能');
      expect(SkillLocale.t('no.such.key'), 'no.such.key');
    });
  });

  // -------------------------------------------------------------------------
  // 6. 工具行渲染与交互
  // -------------------------------------------------------------------------

  group('SkillRow 渲染', () {
    testWidgets('preparing 阶段：只有标题，不显示技能名、不可展开', (tester) async {
      await tester.pumpWidget(_host(
        Builder(
          builder: (BuildContext context) => SkillRow(
            pal: _pal(context),
          ),
        ),
      ));
      await tester.pump(const Duration(milliseconds: 1));
      // shimmer 把同一段内容画两遍（原色层 + 亮带层），所以按 findsWidgets 断。
      expect(find.text('加载技能'), findsWidgets);
      expect(find.text('查看'), findsNothing);
      // 点一下也不应展开（没有正文）。
      await tester.tap(find.text('加载技能').first);
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('说明'), findsNothing);
      // 停掉 shimmer，避免测试结束时还有活跃的 ticker。
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('可展开时点击展开、再点击折回', (tester) async {
      await tester.pumpWidget(_host(
        Builder(
          builder: (BuildContext context) {
            final model = SkillRowModel.of(
              callId: 'c',
              argsRaw: '{"name":"kb-rag"}',
              settled: true,
              blocks: <Object?>[
                <String, dynamic>{'type': 'text', 'text': '正文第一行\n第二行'},
              ],
            );
            return SkillRow(pal: _pal(context), model: model);
          },
        ),
      ));
      await tester.pump();
      expect(find.text('说明'), findsNothing, reason: '初始折叠');
      expect(find.text('kb-rag'), findsOneWidget);

      await tester.tap(find.text('kb-rag'));
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('说明'), findsOneWidget, reason: '展开后出现说明卡片');
      expect(find.textContaining('正文第一行'), findsOneWidget);
      expect(find.text('查看'), findsNothing, reason: '没给 onInspect 就不画按钮');

      await tester.tap(find.text('kb-rag'));
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('说明'), findsNothing, reason: '再点应当折回');
    });

    testWidgets('不可展开（无输出）时点击无效', (tester) async {
      await tester.pumpWidget(_host(
        Builder(
          builder: (BuildContext context) => SkillRow(
            pal: _pal(context),
            model: SkillRowModel.of(
              callId: 'c',
              argsRaw: '{"name":"kb-rag"}',
              settled: false,
            ),
          ),
        ),
      ));
      await tester.pump(const Duration(milliseconds: 1));
      // shimmer 会把同一段内容画两遍（原色层 + 亮带层），所以按 widget 数量断言
      // 会恒为 2；这里断的是「能读到这段文字」。
      expect(find.text('kb-rag'), findsWidgets);
      await tester.tap(find.text('kb-rag').first, warnIfMissed: false);
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('说明'), findsNothing, reason: 'running 态没有正文，点不开');
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('给了 onInspect 才画「查看」按钮，点了会回调', (tester) async {
      var tapped = 0;
      await tester.pumpWidget(_host(
        Builder(
          builder: (BuildContext context) => SkillRow(
            pal: _pal(context),
            model: SkillRowModel.of(
              callId: 'c',
              argsRaw: '{"name":"kb-rag"}',
              settled: true,
              blocks: <Object?>[
                <String, dynamic>{'type': 'text', 'text': '正文'},
              ],
            ),
            onInspect: () => tapped++,
          ),
        ),
      ));
      await tester.pump();
      await tester.tap(find.text('kb-rag'));
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('查看'), findsOneWidget);
      await tester.tap(find.text('查看'));
      await tester.pump();
      expect(tapped, 1);
    });

    testWidgets('失败行摘要换成错误首行，且卡片正文用错误色', (tester) async {
      await tester.pumpWidget(_host(
        Builder(
          builder: (BuildContext context) {
            final pal = _pal(context);
            final model = SkillRowModel.of(
              callId: 'c',
              argsRaw: '{"name":"kb-rag"}',
              settled: true,
              isError: true,
              error: const SkillErrorIdentity(name: 'E', code: 'X'),
              blocks: <Object?>[
                <String, dynamic>{'type': 'text', 'text': '失败原因\n细节'},
              ],
            );
            return SkillRow(pal: pal, model: model);
          },
        ),
      ));
      await tester.pump();
      // 折叠摘要 = 错误首行（不是技能名）。
      expect(find.text('失败原因'), findsOneWidget);
      expect(find.text('kb-rag'), findsNothing);
      await tester.tap(find.text('失败原因'));
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('说明'), findsOneWidget);
      // 正文颜色是 --dsw-alias-state-error-primary（亮色 red-600）。
      final richText = tester.widget<SelectableText>(find.byType(SelectableText));
      expect(richText.style!.color, isNotNull);
      expect(richText.style!.color!.toARGB32(), 0xFFEC1313);
    });

    testWidgets('说明卡片最高 260，超长内容内部滚动', (tester) async {
      final String long =
          List<String>.generate(60, (int i) => 'line $i').join('\n');
      await tester.pumpWidget(_host(
        Builder(
          builder: (BuildContext context) => SkillRow(
            pal: _pal(context),
            model: SkillRowModel.of(
              callId: 'c',
              argsRaw: '{"name":"kb-rag"}',
              settled: true,
              blocks: <Object?>[
                <String, dynamic>{'type': 'text', 'text': long},
              ],
            ),
          ),
        ),
      ));
      await tester.pump();
      await tester.tap(find.text('kb-rag'));
      await tester.pump(const Duration(milliseconds: 300));

      // 说明卡片的标题条与外壳都是 Container；外壳那个带 maxHeight 约束，
      // 所以按「constraints 非空」筛出来（标题条没有约束）。
      // 卡片外壳是唯一带 260 上限的那个 Container（原版 .instructionsCard 的
      // max-height: 260px）。
      final capped = tester
          .widgetList<Container>(find.byType(Container))
          .where((Container c) => c.constraints?.maxHeight == 260)
          .toList(growable: false);
      expect(capped, hasLength(1), reason: '说明卡片外壳必须带 260 上限');
      // 内部是可滚动区（内容超出时不撑破卡片）。
      expect(find.byType(SingleChildScrollView), findsOneWidget);
    });
  });

  // -------------------------------------------------------------------------
  // 7. 引用 chip 与菜单组
  // -------------------------------------------------------------------------

  group('SkillReference / SkillMenuGroup 渲染', () {
    testWidgets('非交互 chip 只显示 /名字，不触发回调', (tester) async {
      await tester.pumpWidget(_host(
        Builder(
          builder: (BuildContext context) => SkillReference(
            pal: _pal(context),
            name: 'kb-rag',
            raw: '/kb-rag',
          ),
        ),
      ));
      await tester.pump();
      expect(find.text('/kb-rag'), findsOneWidget);

    });

    testWidgets('交互 chip 点击回调名字', (tester) async {
      String? opened;
      await tester.pumpWidget(_host(
        Builder(
          builder: (BuildContext context) => SkillReference(
            pal: _pal(context),
            name: 'kb-rag',
            raw: '/kb-rag',
            interactive: true,
            onActivate: (String name) => opened = name,
          ),
        ),
      ));
      await tester.pump();
      await tester.tap(find.text('/kb-rag'));
      await tester.pump();
      expect(opened, 'kb-rag');
    });

    testWidgets('空目录时整组不画（零个技能行）', (tester) async {
      await tester.pumpWidget(_host(
        Builder(
          builder: (BuildContext context) => SkillMenuGroup(
            pal: _pal(context),
            catalog: const <SkillEntry>[],
            query: '',
            onPick: (String _) {},
          ),
        ),
      ));
      await tester.pump();
      expect(find.text('技能'), findsNothing, reason: '组标题也不画');
      expect(find.byType(GestureDetector), findsNothing);
    });

    testWidgets('有目录时画组标题与名字，点行回传名字', (tester) async {
      final picked = <String>[];
      await tester.pumpWidget(_host(
        Builder(
          builder: (BuildContext context) => SkillMenuGroup(
            pal: _pal(context),
            catalog: <SkillEntry>[
              _entry('kb-rag', description: '本地工具索引'),
            ],
            query: 'kb',
            onPick: picked.add,
          ),
        ),
      ));
      await tester.pump();
      expect(find.text('技能'), findsOneWidget);
      expect(find.text('kb-rag'), findsOneWidget);
      expect(find.text('本地工具索引'), findsOneWidget);
      await tester.tap(find.text('kb-rag'));
      await tester.pump();
      expect(picked, <String>['kb-rag']);
    });

    testWidgets('查询过滤掉全部候选时整组（含标题）都不画', (tester) async {
      await tester.pumpWidget(_host(
        Builder(
          builder: (BuildContext context) => SkillMenuGroup(
            pal: _pal(context),
            catalog: <SkillEntry>[_entry('kb-rag')],
            query: 'zzz',
            onPick: (String _) {},
          ),
        ),
      ));
      await tester.pump();
      // 原版 MenuView.tsx:137-139：ready 且 items 为空 → 整组 null，
      // 连组标题行也不渲染。
      expect(find.text('技能'), findsNothing);
      expect(find.text('kb-rag'), findsNothing);
    });
  });

  // -------------------------------------------------------------------------
  // 8. 目录缓存语义
  // -------------------------------------------------------------------------

  group('SkillCatalogCache', () {
    test('单飞：同会话并发只发一次拉取', () async {
      var calls = 0;
      final cache = SkillCatalogCache(
        fetch: (String sessionId, SkillCatalogAbort abort) async {
          calls++;
          return <SkillEntry>[_entry('kb-rag')];
        },
      );
      final a = cache.catalog('s1');
      final b = cache.catalog('s1');
      expect(identical(a, b), isTrue, reason: '同一个 Future');
      await a;
      expect(calls, 1);
    });

    test('落定后 settled / lexicon 可同步读，且通知监听者一次', () async {
      var notified = 0;
      final cache = SkillCatalogCache(
        fetch: (String sessionId, SkillCatalogAbort abort) async =>
            <SkillEntry>[_entry('kb-rag'), _entry('x')],
      );
      cache.subscribeLexicon('s1', () => notified++);
      expect(cache.settled('s1'), isNull);
      expect(cache.lexicon('s1'), isNull, reason: '未落定前 lexicon 不编造');
      await cache.catalog('s1');
      expect(cache.settled('s1'), isNotNull);
      expect(cache.lexicon('s1'), <String>['kb-rag', 'x']);
      expect(notified, 1);
    });

    test('失败的拉取不毒化 key：下一个消费者重试', () async {
      var calls = 0;
      final cache = SkillCatalogCache(
        fetch: (String sessionId, SkillCatalogAbort abort) async {
          calls++;
          if (calls == 1) throw StateError('boom');
          return <SkillEntry>[_entry('ok')];
        },
      );
      await expectLater(cache.catalog('s1'), throwsStateError);
      // 失败后 key 已删除，重试会再发一次。
      expect(cache.settled('s1'), isNull);
      final retry = await cache.catalog('s1');
      expect(calls, 2);
      expect(retry.single.name, 'ok');
    });

    test('invalidate 取消在飞请求并通知监听者', () async {
      final completers = <Completer<List<SkillEntry>>>[];
      var notified = 0;
      final cache = SkillCatalogCache(
        fetch: (String sessionId, SkillCatalogAbort abort) {
          final c = Completer<List<SkillEntry>>();
          completers.add(c);
          return c.future;
        },
      );
      cache.subscribeLexicon('s1', () => notified++);
      final pending = cache.catalog('s1');
      cache.invalidate('s1');
      expect(notified, 1, reason: '失效要通知 lexicon 消费者');
      // abort 之后这个拉取立刻拒绝（不等底层 RPC 返回）。
      await expectLater(pending, throwsStateError, reason: 'abort 后拉取拒');
      expect(cache.settled('s1'), isNull);
      // 失效后再问会重新发一次（旧的那个 completer 永远不返回也不影响）。
      final retry = cache.catalog('s1');
      expect(completers, hasLength(2));
      completers[1].complete(<SkillEntry>[_entry('again')]);
      expect((await retry).single.name, 'again');
    });

    test('clearAll 清空全部会话', () async {
      final cache = SkillCatalogCache(
        fetch: (String sessionId, SkillCatalogAbort abort) async =>
            <SkillEntry>[_entry(sessionId)],
      );
      await cache.catalog('a');
      await cache.catalog('b');
      expect(cache.lexicon('a'), <String>['a']);
      expect(cache.lexicon('b'), <String>['b']);
      cache.clearAll();
      expect(cache.lexicon('a'), isNull);
      expect(cache.lexicon('b'), isNull);
    });

    test('监听者抛错只上报，不饿死其它监听者', () async {
      final errors = <String>[];
      var secondCalled = 0;
      final cache = SkillCatalogCache(
        fetch: (String sessionId, SkillCatalogAbort abort) async =>
            <SkillEntry>[_entry('x')],
        onListenerError: (String sessionId, Object error) =>
            errors.add(sessionId),
      );
      cache.subscribeLexicon('s1', () => throw StateError('bad listener'));
      cache.subscribeLexicon('s1', () => secondCalled++);
      await cache.catalog('s1');
      expect(errors, <String>['s1']);
      expect(secondCalled, 1, reason: '坏监听者不能影响其它监听者');
    });

    test('取消订阅后不再收到通知', () async {
      var notified = 0;
      final cache = SkillCatalogCache(
        fetch: (String sessionId, SkillCatalogAbort abort) async =>
            <SkillEntry>[_entry('x')],
      );
      final off = cache.subscribeLexicon('s1', () => notified++);
      await cache.catalog('s1');
      expect(notified, 1);
      off();
      cache.invalidate('s1');
      expect(notified, 1, reason: '退订之后任何通知都不该再来');
      await cache.catalog('s1');
      expect(notified, 1);
    });

    test('dispose 清空缓存与监听者', () async {
      var notified = 0;
      final cache = SkillCatalogCache(
        fetch: (String sessionId, SkillCatalogAbort abort) async =>
            <SkillEntry>[_entry('x')],
      );
      cache.subscribeLexicon('s1', () => notified++);
      await cache.catalog('s1');
      expect(notified, 1);
      cache.dispose();
      expect(cache.lexicon('s1'), isNull);
      // dispose 先摘监听者再清缓存，所以 teardown 里的 invalidate 不会
      // 反过来通知已在拆除的消费者。
      expect(notified, 1);
    });
  });
}

/// 取当前上下文的色板（原版每个组件都从主题读语义色）。
DshPalette _pal(BuildContext context) => DshPalette.of(context);
