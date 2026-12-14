/// session/list 服务端不再过滤 blank 之后，客户端显隐规则的证据（task-107）。
///
/// 原版把三件事分开做：照写盘、列表照返回 blank 行、客户端决定显隐
/// （dsh-client-ui-workspace/src/client/tree.ts:229-248 的 sessionVisible：
/// 空白会话只有「当前那一个」可见）。这里验证 [DshClient.visibleSessions]
/// 是那条规则的等价实现，且**非空白会话零变化**。
library;

import 'package:dsh_flutter/dsh/client.dart';
import 'package:dsh_flutter/dsh/session_info.dart';
import 'package:flutter_test/flutter_test.dart';

/// 假客户端：列表行与当前会话 id 都由测试注入。
///
/// 为什么覆写 sessions 而不是塞 _sessions：后者的刷新路径需要真 HTTP；
/// visibleSessions 已改成从 sessions getter 派生，覆写它就覆盖了全部消费面。
class _FakeClient extends DshClient {
  _FakeClient(this._rows, this._current)
      : super(baseUrl: 'http://127.0.0.1:1');

  final List<SessionInfo> _rows;
  String? _current;

  @override
  List<SessionInfo> get sessions => _rows;

  @override
  String? get sessionId => _current;

  void setCurrent(String? id) => _current = id;
}

SessionInfo _row(String id, {required bool blank, String? title}) {
  return SessionInfo(
    id: id,
    updatedAt: 1700000000000,
    running: false,
    blank: blank,
    title: title,
  );
}

void main() {
  test('空白会话只有当前那一个可见（照原版 sessionVisible）', () {
    final List<SessionInfo> rows = <SessionInfo>[
      _row('blank-current', blank: true),
      _row('blank-orphan-1', blank: true),
      _row('ordinary-1', blank: false, title: '普通会话'),
      _row('blank-orphan-2', blank: true),
      _row('ordinary-2', blank: false, title: '另一个普通会话'),
    ];
    final _FakeClient c = _FakeClient(rows, 'blank-current');
    final List<String> visible =
        c.visibleSessions.map((SessionInfo s) => s.id).toList();
    expect(visible, <String>[
      'blank-current',
      'ordinary-1',
      'ordinary-2',
    ]);
  });

  test('当前会话不是空白时，所有空白会话都不可见', () {
    final List<SessionInfo> rows = <SessionInfo>[
      _row('blank-a', blank: true),
      _row('ordinary-1', blank: false),
      _row('blank-b', blank: true),
    ];
    final _FakeClient c = _FakeClient(rows, 'ordinary-1');
    expect(
      c.visibleSessions.map((SessionInfo s) => s.id).toList(),
      <String>['ordinary-1'],
    );
  });

  test('没有当前会话（还没建）时同样只显示非空白行', () {
    final List<SessionInfo> rows = <SessionInfo>[
      _row('blank-a', blank: true),
      _row('ordinary-1', blank: false),
    ];
    final _FakeClient c = _FakeClient(rows, null);
    expect(
      c.visibleSessions.map((SessionInfo s) => s.id).toList(),
      <String>['ordinary-1'],
    );
  });

  test('回归底线：非空白会话全部可见、顺序与顺序表一致、一条不少', () {
    final List<SessionInfo> rows = <SessionInfo>[
      _row('a', blank: false),
      _row('b', blank: false),
      _row('c', blank: false),
    ];
    final _FakeClient c = _FakeClient(rows, 'a');
    expect(
      c.visibleSessions.map((SessionInfo s) => s.id).toList(),
      <String>['a', 'b', 'c'],
    );
    // 服务端列表本身不被客户端删改（原版也是一份数据两种视图）。
    expect(c.sessions.length, 3);
  });

  test('切到另一个空白会话后，可见的那一行随之切换', () {
    final _FakeClient c = _FakeClient(<SessionInfo>[
      _row('blank-a', blank: true),
      _row('blank-b', blank: true),
    ], 'blank-a');
    expect(
      c.visibleSessions.map((SessionInfo s) => s.id).toList(),
      <String>['blank-a'],
    );
    c.setCurrent('blank-b');
    expect(
      c.visibleSessions.map((SessionInfo s) => s.id).toList(),
      <String>['blank-b'],
    );
  });
}
