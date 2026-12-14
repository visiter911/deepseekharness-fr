/// W7 条 1「/ 技能候选组」的行为测试。期望值全部来自原版源码：
///
///   * 触发源与候选映射：`dsh-client-ui-skill/src/client/index.ts:167-234`
///     —— `trigger:'/'`、`name:'skill'`、`order:2`、
///     `modelInvocable ? description : '仅用户 · ' + description`（:178-184）、
///     `onPick` 落 `'/' + name + ' '`（:224-233）；
///   * 排序 `rankByName`：大小写不敏感的有序子序列、前缀优先、同分保持目录顺序
///     （`index.ts:176-178` 的注释；打分核见 `ui/skill_view.dart:412-447`）；
///   * 组标题字典：`dsh-client-ui-input-trigger/src/client/locales.ts:9-10`
///     （`command:'指令'`、`skill:'技能'`，未知 key 原样返回）；
///   * 空组不画（`dsh-client-ui-skill/README.zh.md:32` 的「静默丢弃该菜单组」）；
///   * 子智能体会话不出技能（`index.ts:172`）。
library;

import 'package:dsh_flutter/dsh/slash_command.dart';
import 'package:dsh_flutter/dsh/theme.dart';
import 'package:dsh_flutter/ui/skill_slash_menu.dart';
import 'package:dsh_flutter/ui/skill_view.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

SkillEntry _skill(
  String name, {
  String description = '说明',
  bool modelInvocable = true,
}) =>
    SkillEntry(
      name: name,
      description: description,
      modelInvocable: modelInvocable,
    );

SlashCommand _command(String name, {String title = '标题'}) =>
    SlashCommand(name: name, title: title, description: '');

/// 宿主：主题来自 `DshPalette.of(context)`，与既有 skill_view_test 同一写法。
Widget _host(Widget child) => MaterialApp(
      home: Scaffold(
        body: SizedBox(width: 420, child: child),
      ),
    );

/// 每行底色断言用：透明与 hover 两种都取自同一份 palette。
DshPalette _palOf(WidgetTester tester, Finder of) =>
    DshPalette.of(tester.element(of));

void main() {
  group('skillSlashCandidates（原版 candidates 的纯部分）', () {
    test('modelInvocable=false 的候选带「仅用户 · 」前缀，true 的不带', () {
      final List<SkillSlashCandidate> got = skillSlashCandidates(
        catalog: <SkillEntry>[
          _skill('human-only', description: '只给用户看', modelInvocable: false),
          _skill('pdf', description: '处理 PDF'),
        ],
        query: '',
      );
      // 空查询不重排：顺序保持目录顺序（rankByName 的空查询原样返回）。
      expect(got.map((SkillSlashCandidate c) => c.name).toList(),
          <String>['human-only', 'pdf']);
      expect(got[0].description, '仅用户 · 只给用户看');
      expect(got[1].description, '处理 PDF');
    });

    test('查询走有序子序列匹配：子序列命中也会出现', () {
      final List<SkillSlashCandidate> got = skillSlashCandidates(
        catalog: <SkillEntry>[_skill('dsh-badge'), _skill('pdf'), _skill('kl')],
        query: 'dbg',
      );
      expect(got.map((SkillSlashCandidate c) => c.name).toList(),
          <String>['dsh-badge']);
      expect(skillSlashCandidates(
        catalog: <SkillEntry>[_skill('dsh-badge'), _skill('pdf')],
        query: 'pdf'.toUpperCase(),
      ).single.name, 'pdf', reason: '大小写不敏感（rankByName 先 toLowerCase）');
    });

    test('前缀命中排在子序列命中之前', () {
      // 'dp' 是 'dsh-pdf' 的子序列、是 'dp-tool' 的前缀。
      final List<SkillSlashCandidate> got = skillSlashCandidates(
        catalog: <SkillEntry>[_skill('dsh-pdf'), _skill('dp-tool')],
        query: 'dp',
      );
      expect(got.map((SkillSlashCandidate c) => c.name).toList(),
          <String>['dp-tool', 'dsh-pdf']);
    });

    test('子智能体会话一个候选都不出（原版 :172）', () {
      expect(
        skillSlashCandidates(
          catalog: <SkillEntry>[_skill('pdf')],
          query: '',
          isSubagentSession: true,
        ),
        isEmpty,
      );
    });

    test('被更新的按键取消 -> 空（原版 :174-175），不取消共享拉取', () {
      bool aborted = false;
      final List<SkillSlashCandidate> got = skillSlashCandidates(
        catalog: <SkillEntry>[_skill('pdf')],
        query: '');
      expect(got, isNotEmpty, reason: '未取消时正常出候选');
      aborted = true;
      expect(
        skillSlashCandidates(
          catalog: <SkillEntry>[_skill('pdf')],
          query: '',
          isAborted: () => aborted,
        ),
        isEmpty,
      );
    });

    test('空目录 -> 空候选（组不画）', () {
      expect(
        skillSlashCandidates(catalog: const <SkillEntry>[], query: 'x'),
        isEmpty,
      );
    });
  });

  group('SkillSlashCatalog（宿主侧：每会话单飞的目录）', () {
    /// 缺陷注记（批 S1）：本组用例全部只用一个会话 's1'，负载回调也不关心
    /// sessionId —— 这样的构造**会掩盖**「load 回调丢弃 sid、改读当前会话」
    /// 这一类跨会话串数据（原版 index.ts:115-133 的目录严格按 sessionId 取）。
    /// 跨会话的隔离由同目录的 s1_skill_session_isolation_test.dart 守。
    test('没拉过时 settled 为 null、候选为空（菜单组处于 pending）', () {
      final SkillSlashCatalog catalog = SkillSlashCatalog(
        load: (String sessionId) async => const <SkillEntry>[],
      );
      expect(catalog.settled('s1'), isNull);
      expect(catalog.candidates(sessionId: 's1', query: ''), isEmpty);
      catalog.dispose();
    });

    test('warm 之后目录落定，candidates 同步可读且带仅用户前缀', () async {
      final SkillSlashCatalog catalog = SkillSlashCatalog(
        load: (String sessionId) async => <SkillEntry>[
          const SkillEntry(
            name: 'human-only',
            description: '只给用户看',
            modelInvocable: false,
          ),
          const SkillEntry(name: 'pdf', description: '处理 PDF'),
        ],
      );
      catalog.warm('s1');
      // 等这一次拉取落定（单飞 promise 自己会完成）。
      await catalog.cache.catalog('s1');
      expect(catalog.settled('s1')?.length, 2);
      final List<SkillSlashCandidate> got = catalog.candidates(
        sessionId: 's1',
        query: '',
      );
      expect(got.map((SkillSlashCandidate c) => c.name).toList(),
          <String>['human-only', 'pdf']);
      expect(got.first.description, '仅用户 · 只给用户看');
      expect(
        catalog.candidates(sessionId: 's1', query: 'human').map(
              (SkillSlashCandidate c) => c.name,
            ).toList(),
        <String>['human-only'],
        reason: '前缀命中 human-only；pdf 不匹配',
      );
      expect(
        catalog.candidates(sessionId: 's1', query: 'pd').map(
              (SkillSlashCandidate c) => c.name,
            ).toList(),
        <String>['pdf'],
        reason: '有序子序列 p…d 命中 pdf（子序列匹配同时覆盖“只取最近一个”的反例）',
      );
      catalog.dispose();
    });

    test('同会话并发只发一次拉取（原版 single-flight，index.ts:96-161）', () async {
      int loads = 0;
      final SkillSlashCatalog catalog = SkillSlashCatalog(
        load: (String sessionId) async {
          loads++;
          return <SkillEntry>[const SkillEntry(name: 'pdf', description: 'd')];
        },
      );
      catalog.warm('s1');
      await catalog.cache.catalog('s1');
      await catalog.cache.catalog('s1');
      expect(loads, 1);
      catalog.dispose();
    });

    test('拉取失败不毒化：settled 仍为 null，下一次消费者会重试', () async {
      int loads = 0;
      bool fail = true;
      final SkillSlashCatalog catalog = SkillSlashCatalog(
        load: (String sessionId) async {
          loads++;
          if (fail) throw StateError('boom');
          return <SkillEntry>[const SkillEntry(name: 'pdf', description: 'd')];
        },
      );
      catalog.warm('s1');
      try {
        await catalog.cache.catalog('s1');
      } catch (_) {
        // 失败照原版扔给消费者。
      }
      expect(catalog.settled('s1'), isNull);
      fail = false;
      await catalog.cache.catalog('s1');
      expect(loads, 2, reason: '失败的 key 被删掉，第二次自然重发');
      expect(catalog.settled('s1')?.single.name, 'pdf');
      catalog.dispose();
    });
  });

  group('skillSlashSource / onPick 落点', () {
    test('源名与 order 逐字对齐原版（name:skill、order:2）', () {
      final SkillSlashSource source = skillSlashSource(
        catalog: <SkillEntry>[_skill('pdf')],
        query: '',
      );
      expect(source.name, 'skill');
      expect(source.order, 2);
      expect(SkillSlashSource.trigger, '/');
      expect(commandSlashSourceOrder, lessThan(skillSlashSourceOrder),
          reason: '命令组 order 1 在技能组 order 2 之前');
    });

    test('选中落 /name 纯文本（带一个尾随空格）', () {
      expect(skillSlashPickText('pdf'), '/pdf ');
      expect(skillSlashPickText('dsh-badge'), '/dsh-badge ');
    });
  });

  group('组标题字典（slash.menu）', () {
    test('command -> 指令、skill -> 技能', () {
      expect(SkillSlashMenuLocale.groupTitle('command'), '指令');
      expect(SkillSlashMenuLocale.groupTitle('skill'), '技能');
    });

    test('未知来源名原样返回（原版查表链对未知 key 返回 key）', () {
      expect(SkillSlashMenuLocale.groupTitle('subagent'), 'subagent');
    });

    test('仅用户标记取自 skill 字典 menu.userOnly', () {
      expect(SkillSlashMenuLocale.userOnly, '仅用户');
    });
  });

  group('skillSlashRows（命令组 + 技能组的行序）', () {
    test('命令在前、技能在后；命令按 matches 过滤', () {
      final List<SkillSlashRow> rows = skillSlashRows(
        commands: <SlashCommand>[_command('goal'), _command('model')],
        query: 'mo',
        skills: <SkillSlashCandidate>[
          const SkillSlashCandidate(name: 'pdf', description: '处理 PDF'),
        ],
      );
      expect(rows.length, 2);
      expect(rows[0].command?.name, 'model');
      expect(rows[0].isSkill, isFalse);
      expect(rows[1].skillName, 'pdf');
      expect(rows[1].isSkill, isTrue);
      expect(rows[1].sourceName, 'skill');
    });

    test('技能候选为空时只剩命令行（技能组整组不画）', () {
      final List<SkillSlashRow> rows = skillSlashRows(
        commands: <SlashCommand>[_command('goal')],
        query: '',
        skills: const <SkillSlashCandidate>[],
      );
      expect(rows.single.isSkill, isFalse);
    });

    test('命令行不带技能名，技能行不带命令', () {
      expect(SkillSlashRow.command(_command('goal')).skillName, isNull);
      expect(
        SkillSlashRow.skill(
          const SkillSlashCandidate(name: 'x', description: 'd'),
        ).command, isNull);
    });
  });

  group('SkillSlashMenu 渲染', () {
    testWidgets('两组同时出现：指令、技能两个组标题', (tester) async {
      await tester.pumpWidget(_host(
        Builder(
          builder: (BuildContext context) => SkillSlashMenu(
            pal: DshPalette.of(context),
            commands: <SlashCommand>[_command('goal', title: '目标')],
            skillCandidates: <SkillSlashCandidate>[
              const SkillSlashCandidate(name: 'pdf', description: '处理 PDF'),
            ],
            query: '',
            onPickCommand: (SlashCommand c) {},
            onPickSkill: (String name) {},
          ),
        ),
      ));
      await tester.pump();
      expect(find.text('指令'), findsOneWidget);
      expect(find.text('技能'), findsOneWidget);
      expect(find.text('/goal'), findsOneWidget);
      expect(find.text('pdf'), findsOneWidget);
      expect(find.text('处理 PDF'), findsOneWidget);
    });

    testWidgets('没有技能时只画指令组（技能组零高度）', (tester) async {
      await tester.pumpWidget(_host(
        Builder(
          builder: (BuildContext context) => SkillSlashMenu(
            pal: DshPalette.of(context),
            commands: <SlashCommand>[_command('goal', title: '目标')],
            skillCandidates: const <SkillSlashCandidate>[],
            query: '',
            onPickCommand: (SlashCommand c) {},
            onPickSkill: (String name) {},
          ),
        ),
      ));
      await tester.pump();
      expect(find.text('指令'), findsOneWidget);
      expect(find.text('技能'), findsNothing);
    });

    testWidgets('什么都没有 -> 整块零高度（不占位）', (tester) async {
      await tester.pumpWidget(_host(
        Builder(
          builder: (BuildContext context) => SkillSlashMenu(
            pal: DshPalette.of(context),
            commands: const <SlashCommand>[],
            skillCandidates: const <SkillSlashCandidate>[],
            query: 'zzz',
            onPickCommand: (SlashCommand c) {},
            onPickSkill: (String name) {},
          ),
        ),
      ));
      await tester.pump();
      expect(find.text('指令'), findsNothing);
      expect(find.text('技能'), findsNothing);
      expect(tester.getSize(find.byType(SkillSlashMenu)).height, 0);
    });

    testWidgets('点技能行回调技能名、点命令行回调命令', (tester) async {
      SlashCommand? pickedCommand;
      String? pickedSkill;
      await tester.pumpWidget(_host(
        Builder(
          builder: (BuildContext context) => SkillSlashMenu(
            pal: DshPalette.of(context),
            commands: <SlashCommand>[_command('goal', title: '目标')],
            skillCandidates: <SkillSlashCandidate>[
              const SkillSlashCandidate(name: 'pdf', description: '处理 PDF'),
            ],
            query: '',
            onPickCommand: (SlashCommand c) => pickedCommand = c,
            onPickSkill: (String name) => pickedSkill = name,
          ),
        ),
      ));
      await tester.pump();
      await tester.tap(find.text('pdf'));
      expect(pickedSkill, 'pdf');
      expect(pickedCommand, isNull, reason: '点技能行不能回调命令');
      await tester.tap(find.text('/goal'));
      expect(pickedCommand?.name, 'goal');
      expect(pickedSkill, 'pdf', reason: '点命令行不改技能选中');
    });

    testWidgets('高亮跨组共享：下标落在技能行时只有那一行带底色', (tester) async {
      await tester.pumpWidget(_host(
        Builder(
          builder: (BuildContext context) => SkillSlashMenu(
            pal: DshPalette.of(context),
            commands: <SlashCommand>[_command('goal', title: '目标')],
            skillCandidates: <SkillSlashCandidate>[
              const SkillSlashCandidate(name: 'pdf', description: '处理 PDF'),
              const SkillSlashCandidate(name: 'xlsx', description: '表格'),
            ],
            query: '',
            activeIndex: 1, // 全局第 2 行 = 技能组第 1 行（pdf）
            onPickCommand: (SlashCommand c) {},
            onPickSkill: (String name) {},
          ),
        ),
      ));
      await tester.pump();
      final DshPalette pal = _palOf(tester, find.byType(SkillSlashMenu));
      Container containerOf(String text) => tester.widget<Container>(
            find.ancestor(
              of: find.text(text),
              matching: find.byType(Container),
            ).first,
          );
      expect((containerOf('pdf').decoration as BoxDecoration).color,
          pal.interactiveHover);
      expect((containerOf('xlsx').decoration as BoxDecoration).color,
          Colors.transparent);
      expect((containerOf('/goal').decoration as BoxDecoration).color,
          Colors.transparent);
    });

    testWidgets('高亮下标越界时夹到最后一行', (tester) async {
      expect(
        find.byType(SkillSlashMenu),
        isNotNull,
      );
      await tester.pumpWidget(_host(
        Builder(
          builder: (BuildContext context) => SkillSlashMenu(
            pal: DshPalette.of(context),
            commands: <SlashCommand>[_command('goal', title: '目标')],
            skillCandidates: <SkillSlashCandidate>[
              const SkillSlashCandidate(name: 'pdf', description: '处理 PDF'),
            ],
            query: '',
            activeIndex: 9,
            onPickCommand: (SlashCommand c) {},
            onPickSkill: (String name) {},
          ),
        ),
      ));
      await tester.pump();
      final DshPalette pal = _palOf(tester, find.byType(SkillSlashMenu));
      final Container last = tester.widget<Container>(
        find.ancestor(
          of: find.text('pdf'),
          matching: find.byType(Container),
        ).first,
      );
      expect((last.decoration as BoxDecoration).color, pal.interactiveHover);
    });
  });
}
