import 'package:dsh_flutter/dsh/client.dart';
import 'package:dsh_flutter/dsh/developer_tools.dart';
import 'package:dsh_flutter/dsh/theme.dart';
import 'package:dsh_flutter/ui/settings/connection_indicator.dart';
import 'package:dsh_flutter/ui/settings/developer_tools_row.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';


class _Clock {
  int now = 0;
  int call() => now;
}

void main() {
  group('ConnectionIndicatorLogic（ui-settings-general/src/client/SettingsRoot.tsx:170-221）', () {
    test('宿主同步的首次状态就是 connected：不算「已恢复」', () {
      final _Clock c = _Clock();
      final ConnectionIndicatorLogic logic = ConnectionIndicatorLogic(c.call);
      expect(logic.state, isNull);
      logic.sync(DshConnectionState.connected);
      expect(logic.state, isNull);
      logic.tick();
      expect(logic.state, isNull);
    });

    test('断开 -> connecting -> connected 依次给 disconnected / connecting / recovered', () {
      final _Clock c = _Clock();
      final ConnectionIndicatorLogic logic = ConnectionIndicatorLogic(c.call);
      logic.sync(DshConnectionState.connected);
      logic.sync(DshConnectionState.disconnected);
      expect(logic.state, ConnectionIndicatorState.disconnected);

      c.now = 1000;
      logic.sync(DshConnectionState.connecting);
      expect(logic.state, ConnectionIndicatorState.connecting);

      c.now = 1200;
      logic.sync(DshConnectionState.connected);
      // connecting 的起点是 1000、最小可见 800ms（CONNECTING_MIN_VISIBLE_MS），
      // 到 1200 只显示了 200ms，所以先进 hold 到 1800。
      c.now = 1500;
      logic.tick();
      expect(logic.state, ConnectionIndicatorState.connecting);

      // hold 在 1800 结束：确认窗口从这一刻开始
      // （ui-settings-general/src/client/SettingsRoot.tsx:181-187）。
      c.now = 1800;
      logic.tick();
      expect(logic.state, ConnectionIndicatorState.recovered);

      // RECOVERY_CONFIRMATION_MS 仍是 2000ms：窗口到 3800 收起。
      c.now = 3700;
      logic.tick();
      expect(logic.state, ConnectionIndicatorState.recovered);
      c.now = 3800;
      logic.tick();
      expect(logic.state, isNull);
    });

    test('connecting 停留够久时不再 hold，已恢复立即可见', () {
      final _Clock c = _Clock();
      final ConnectionIndicatorLogic logic = ConnectionIndicatorLogic(c.call);
      logic.sync(DshConnectionState.connected);
      c.now = 1000;
      logic.sync(DshConnectionState.connecting);
      c.now = 4000;
      logic.sync(DshConnectionState.connected);
      expect(logic.state, ConnectionIndicatorState.recovered);
      expect(logic.holdDeadline, isNull);
    });

    test('再次断开时「已恢复」立刻清掉', () {
      final _Clock c = _Clock();
      final ConnectionIndicatorLogic logic = ConnectionIndicatorLogic(c.call);
      logic.sync(DshConnectionState.connected);
      logic.sync(DshConnectionState.disconnected);
      c.now = 100;
      logic.sync(DshConnectionState.connecting);
      c.now = 3000;
      logic.sync(DshConnectionState.connected);
      expect(logic.state, ConnectionIndicatorState.recovered);
      logic.sync(DshConnectionState.disconnected);
      expect(logic.state, ConnectionIndicatorState.disconnected);
    });

    // 原版 SettingsRoot.tsx:29 = 2_000、:32 = 800，两段不同值。
    test('两段窗口常量照原版：确认 2000ms、connecting 最短驻留 800ms', () {
      expect(ConnectionIndicatorLogic.recoveryConfirmation, const Duration(milliseconds: 2000));
      expect(ConnectionIndicatorLogic.connectingMinVisible, const Duration(milliseconds: 800));
    });

    test('connecting 不足 800ms 时补 hold，够 800ms 就不再 hold', () {
      // 判据同原版 ui-settings-general/src/client/SettingsRoot.tsx:194-198：
      // remaining = CONNECTING_MIN_VISIBLE_MS - (Date.now() - shownAt)，<= 0 不挂 hold。
      final _Clock c = _Clock();
      final ConnectionIndicatorLogic logic = ConnectionIndicatorLogic(c.call);
      logic.sync(DshConnectionState.connected);
      c.now = 1000;
      logic.sync(DshConnectionState.connecting);

      // 只显示了 700ms：差 100ms，hold 补到 1800。
      // 注意 holdDeadline 要先于 state 读：state 的 getter 会先跑 _expireHold，
      // 而到期后的清理对 hold 是无条件写回的。
      c.now = 1700;
      logic.sync(DshConnectionState.connected);
      expect(logic.state, ConnectionIndicatorState.connecting,
          reason: 'hold 未到期时应仍显示 connecting');
      expect(logic.holdDeadline, 1800,
          reason: 'sync 时 now=1700 还没到 1800，hold 生效中应返回到期时刻');
      expect(logic.state, ConnectionIndicatorState.connecting,
          reason: 'hold 未到期时仍显示 connecting');
      expect(logic.state, ConnectionIndicatorState.connecting,
          reason: 'connecting 早于 1000 就已显示');

      // 走到 1800 hold 结束，「已恢复」此时才可见，确认窗口从这一刻起算 2000ms。
      c.now = 1800;
      logic.tick();
      expect(logic.state, ConnectionIndicatorState.recovered);
      expect(logic.recoveredDeadline, 3800);

      // 够久的情形：显示了整整 800ms，remaining = 0，原版走 remaining <= 0 的提前返回，
      // 不补 hold，「已恢复」当场可见。
      final _Clock c2 = _Clock();
      final ConnectionIndicatorLogic logic2 = ConnectionIndicatorLogic(c2.call);
      logic2.sync(DshConnectionState.connected);
      c2.now = 1000;
      logic2.sync(DshConnectionState.connecting);
      c2.now = 1800;
      logic2.sync(DshConnectionState.connected);
      expect(logic2.holdDeadline, isNull);
      expect(logic2.state, ConnectionIndicatorState.recovered);
    });

    test('四条文案逐字取自 settings-general/locales.ts:58-62', () {
      expect(ConnectionCopy.error, '连接异常，刷新重试');
      expect(ConnectionCopy.connecting, '重新连接中');
      expect(ConnectionCopy.connected, '连接成功');
      expect(ConnectionCopy.reconnect, '连接异常，点击立即重连');
      expect(ConnectionCopy.restart, '连接中断，正在重试，点击立即重连');
    });
  });

  group('filterAgentPresetsByDeveloperTools（settings-store.ts:53-55 的判据）', () {
    List<String> visible(List<String> ids, {required bool tools, Set<String> published = const <String>{}}) =>
        filterAgentPresetsByDeveloperTools<String>(
          ids,
          developerTools: tools,
          idOf: (String id) => id,
          hasPublishedName: (String id) => published.contains(id),
        );

    test('偏好打开时四项全在', () {
      expect(
        visible(<String>['standard', 'ptc', 'minimal', 'cordis'], tools: true),
        <String>['standard', 'ptc', 'minimal', 'cordis'],
      );
    });

    test('偏好关闭时只隐藏内置 ptc / minimal', () {
      expect(
        visible(<String>['standard', 'ptc', 'minimal', 'cordis'], tools: false),
        <String>['standard', 'cordis'],
      );
    });

    test('发布了自己的 name 的自定义预设不算内置，永不隐藏', () {
      expect(
        visible(<String>['ptc', 'minimal'], tools: false, published: <String>{'ptc'}),
        <String>['ptc'],
      );
    });

    test('与既有 visibleAgentPresetIds 结果一致', () {
      final List<String> ids = <String>['standard', 'ptc', 'minimal', 'cordis'];
      expect(visible(ids, tools: false), visibleAgentPresetIds(ids, developerTools: false));
    });
  });

  group('widget', () {
    testWidgets('指示器：null 状态不画；disconnected 可点并回传重连', (WidgetTester tester) async {
      int reconnects = 0;
      await tester.pumpWidget(MaterialApp(
        home: Builder(
          builder: (BuildContext ctx) => Column(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              ConnectionIndicator(pal: DshPalette.of(ctx), state: null, onReconnect: () => reconnects++),
              ConnectionIndicator(
                pal: DshPalette.of(ctx),
                state: ConnectionIndicatorState.disconnected,
                onReconnect: () => reconnects++,
              ),
            ],
          ),
        ),
      ));
      expect(find.text(ConnectionCopy.error), findsOneWidget);
      await tester.tap(find.text(ConnectionCopy.error));
      await tester.pump();
      expect(reconnects, 1);
    });

    testWidgets('指示器：recovered 不可点', (WidgetTester tester) async {
      int reconnects = 0;
      await tester.pumpWidget(MaterialApp(
        home: Builder(
          builder: (BuildContext ctx) => ConnectionIndicator(
            pal: DshPalette.of(ctx),
            state: ConnectionIndicatorState.recovered,
            onReconnect: () => reconnects++,
          ),
        ),
      ));
      await tester.tap(find.text(ConnectionCopy.connected));
      await tester.pump();
      expect(reconnects, 0);
    });

    testWidgets('开发者工具行：标题与描述照 locales.ts:55/57', (WidgetTester tester) async {
      // 这里只测文案常量与行骨架，不测写库（写库走 developer_tools_row 的 _toggle，
      // 与设置页其它行同一套 settings/update）。
      expect(DeveloperToolsCopy.title, '显示代码工作视图');
      expect(DeveloperToolsCopy.description, '开启后，显示轨迹、本轮代码差异，可选择完整的 Agent 预设切换');
      expect(DeveloperToolsCopy.error, '保存失败，请重试');
    });
  });
}