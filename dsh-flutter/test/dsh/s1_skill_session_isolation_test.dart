/// S1 批次：技能目录必须按会话取数，跨会话不得串数据。
///
/// 缺陷现场：chat_page 的 load 回调是 `(String sid) async => …`，但 sid 被丢弃，
/// 实际取数读的是客户端「当前会话」（DshClient.loadSkills 旧实现读 _sessionId）。
/// 后果：切会话后 / 菜单与技能 chip 长期显示别的会话的目录。
///
/// 原版判据：dsh-client-ui-skill/src/client/index.ts:115-133 的 fetchCatalog
/// 以 sessionId 为唯一键，`:129` 把**调用方给的**那个 sessionId 交给
/// `skills.list({ sessionId }, signal)`；`:98` 的 fetches Map 也按 sessionId 分键，
/// `:137-142` 只给该键的监听者发 settled 通知。
///
/// 注入面：`SkillLoadHook.load` 是 `SkillSlashCatalog` 唯一的取数入口，
/// chat_page 的接线就是 `_client.loadSkills(sid)`——本条测试守住的正是
/// 「两个会话各自看到自己的目录」这一行为，不是「能构造两个会话」。
library;

import 'dart:async';

import 'package:dsh_flutter/ui/skill_slash_menu.dart';
import 'package:dsh_flutter/ui/skill_view.dart';
import 'package:flutter_test/flutter_test.dart';

/// 一个假取数入口：记录每次收到的 sessionId，按会话回各自的目录。
/// 形状与 chat_page 的接线一致（`(String sid) => DshClient.loadSkills(sid)`）。
class _FakeSkills {
  _FakeSkills(this.bySession);

  final Map<String, List<String>> bySession;

  /// 每次加载收到的 sessionId（按调用顺序）。
  final List<String> calls = <String>[];

  /// 人为挂起的会话：先返回 future，测试再手动落定，用来复现「切会话时
  /// 上一个会话的拉取还在飞」。
  final Map<String, Gate> gates = <String, Gate>{};

  Future<List<SkillEntry>> load(String sessionId) async {
    calls.add(sessionId);
    final Gate? gate = gates[sessionId];
    // Gate 是下面手动落定的闸门。
    if (gate != null) await gate.completer.future;
    final List<String> names = bySession[sessionId] ?? const <String>[];
    return <SkillEntry>[
      for (final String name in names)
        SkillEntry(name: name, description: '会话 $sessionId 的技能'),
    ];
  }
}

/// 一个可手动落定的闸门。
class Gate {
  final Completer<void> completer = Completer<void>();

  void open() {
    if (!completer.isCompleted) completer.complete();
  }
}

List<String> _names(List<SkillSlashCandidate> candidates) =>
    candidates.map((SkillSlashCandidate c) => c.name).toList();

void main() {
  group('S1：技能目录跨会话不串数据', () {
    test('关键用例：两个会话 —— A 的目录不出现在 B', () async {
      final _FakeSkills fake = _FakeSkills(<String, List<String>>{
        'sA': <String>['alpha-only', 'shared'],
        'sB': <String>['beta-only', 'shared'],
      });
      final SkillSlashCatalog catalog =
          SkillSlashCatalog(load: fake.load);

      catalog.warm('sA');
      catalog.warm('sB');
      await catalog.cache.catalog('sA');
      await catalog.cache.catalog('sB');

      // 取数入口真的收到了两个不同的 sessionId（缺陷现场是 sid 被丢弃）。
      expect(fake.calls.toSet(), <String>{'sA', 'sB'},
          reason: '每个会话各自发一次拉取，且入口收到的是真实 sid');

      final List<String> a = _names(catalog.candidates(sessionId: 'sA', query: ''));
      final List<String> b = _names(catalog.candidates(sessionId: 'sB', query: ''));

      expect(a, containsAll(<String>['alpha-only', 'shared']));
      expect(b, containsAll(<String>['beta-only', 'shared']));

      // 本次的关键断言：A 独有的技能不得泄漏到 B，反之亦然。
      expect(b, isNot(contains('alpha-only')),
          reason: '会话 B 不得看到会话 A 的目录');
      expect(a, isNot(contains('beta-only')),
          reason: '会话 A 不得看到会话 B 的目录');

      // lexicon（技能 chip / 气泡的名单）同样按会话隔离。
      final List<String> aNames = catalog.cache.lexicon('sA')!;
      final List<String> bNames = catalog.cache.lexicon('sB')!;
      expect(aNames, isNot(contains('beta-only')));
      expect(bNames, isNot(contains('alpha-only')));

      catalog.dispose();
    });

    test('缓存键含 sid：只拉过 A 时，B 是 pending（拿不到 A 的目录）', () async {
      final _FakeSkills fake = _FakeSkills(<String, List<String>>{
        'sA': <String>['alpha-only'],
        'sB': <String>['beta-only'],
      });
      final SkillSlashCatalog catalog =
          SkillSlashCatalog(load: fake.load);
      catalog.warm('sA');
      await catalog.cache.catalog('sA');

      expect(catalog.settled('sA')?.single.name, 'alpha-only');
      // 缺陷版本这里会回「当前会话」的目录；按会话缓存则应当仍是 pending。
      expect(catalog.settled('sB'), isNull,
          reason: 'B 没拉过：缓存键必须含 sid，不能回落到 A 的结果');
      expect(catalog.candidates(sessionId: 'sB', query: ''), isEmpty);

      catalog.dispose();
    });

    test('切会话时 A 的拉取还在飞：落定后 A 的目录不进 B，B 仍是 pending', () async {
      final _FakeSkills fake = _FakeSkills(<String, List<String>>{
        'sA': <String>['alpha-only'],
        'sB': <String>['beta-only'],
      });
      final Gate gate = Gate();
      fake.gates['sA'] = gate;
      final SkillSlashCatalog catalog =
          SkillSlashCatalog(load: fake.load);

      catalog.warm('sA');
      // 用户已经切到 B，此时 A 的请求还没回来。
      expect(catalog.settled('sA'), isNull);
      expect(catalog.candidates(sessionId: 'sB', query: ''), isEmpty);

      gate.open();
      await catalog.cache.catalog('sA');

      // A 落定了，但只落在 A 这个键上。
      expect(catalog.settled('sA')?.single.name, 'alpha-only');
      expect(catalog.settled('sB'), isNull);
      expect(catalog.candidates(sessionId: 'sB', query: ''), isEmpty,
          reason: '旧会话的目录不能让新会话看到');

      // B 自己去拉时才拿到自己的。
      catalog.warm('sB');
      await catalog.cache.catalog('sB');
      expect(_names(catalog.candidates(sessionId: 'sB', query: '')),
          <String>['beta-only']);
      expect(_names(catalog.candidates(sessionId: 'sA', query: '')),
          <String>['alpha-only']);

      catalog.dispose();
    });

    test('invalidate 只摘掉那一个会话（index.ts:151-157 的键级失效）', () async {
      final _FakeSkills fake = _FakeSkills(<String, List<String>>{
        'sA': <String>['alpha-only'],
        'sB': <String>['beta-only'],
      });
      final SkillSlashCatalog catalog =
          SkillSlashCatalog(load: fake.load);
      catalog.warm('sA');
      catalog.warm('sB');
      await catalog.cache.catalog('sA');
      await catalog.cache.catalog('sB');

      catalog.cache.invalidate('sA');
      expect(catalog.settled('sA'), isNull);
      expect(catalog.settled('sB')?.single.name, 'beta-only',
          reason: 'A 的失效不能顺手把 B 也清掉');

      catalog.dispose();
    });
  });

  group('S1：取数入口的 sid 贯通（原版 index.ts:115-133）', () {
    test('与会话无关的会话 id 不会互相顶替：每键一份 settled', () async {
      final _FakeSkills fake = _FakeSkills(<String, List<String>>{
        'sA': <String>['alpha-only'],
        'sB': <String>['beta-only'],
        'sC': <String>['gamma-only'],
      });
      final SkillSlashCatalog catalog =
          SkillSlashCatalog(load: fake.load);
      for (final String sid in <String>['sA', 'sB', 'sC']) {
        catalog.warm(sid);
        await catalog.cache.catalog(sid);
      }
      expect(catalog.settled('sA')?.single.name, 'alpha-only');
      expect(catalog.settled('sB')?.single.name, 'beta-only');
      expect(catalog.settled('sC')?.single.name, 'gamma-only');
      catalog.dispose();
    });
  });
}
