/// r3v 问题 A 的回归：**新会话发过消息后切走仍然可见**。
///
/// 原版判据（`ui-workspace/src/client/tree.ts:229-248` 的 sessionVisible）：
/// 空白会话只有当前那一个可见；「空白」= 没有用户消息（`list.ts:145-178`）。
/// 客户端在 `turn/start` 到达时就该知道这条会话不再是空白会话 —— 早先只等
/// `session/list` 刷新，而切会话并不重拉列表，于是新会话切走后被隐藏
/// （用户实报「要退出重进才可见」）。
library;

import 'package:dsh_flutter/dsh/client.dart';
import 'package:dsh_flutter/dsh/session_info.dart';
import 'package:flutter_test/flutter_test.dart';

/// 直接喂事件的假客户端：`_onEvent` 是 private，这里用公开的 fold 入口
/// （`foldEventForTest`）驱动同一条分支。
class _Client extends DshClient {
  _Client(this._rows, this._current) : super(baseUrl: 'http://127.0.0.1:1');

  final List<SessionInfo> _rows;
  String? _current;

  @override
  List<SessionInfo> get sessions => _rows;

  @override
  String? get sessionId => _current;

  void setCurrent(String? id) => _current = id;

  bool blankOn(List<SessionInfo> list) =>
      list.firstWhere((SessionInfo s) => s.id == _current).blank;
}

SessionInfo _row(String id, {required bool blank, String? title}) => SessionInfo(
      id: id,
      updatedAt: 1700000000000,
      running: false,
      blank: blank,
      title: title,
    );

void main() {
  test('收到 turn/start 后，当前会话在缓存里不再是空白', () {
    final List<SessionInfo> rows = <SessionInfo>[
      _row('new', blank: true),
      _row('old', blank: false, title: '老会话'),
    ];
    final _Client c = _Client(rows, 'new');
    // 初始：只有当前那一行可见（原版 sessionVisible）。
    expect(c.visibleSessions.map((SessionInfo s) => s.id).toList(), <String>['new', 'old']);
    c.markSessionStartedForTest(rows: rows);
    expect(c.blankOn(rows), isFalse);
  });

  test('新会话发消息 → 切到老会话 → 新会话仍可见（问题 A 的实机场景）', () {
    final List<SessionInfo> rows = <SessionInfo>[
      _row('new', blank: true),
      _row('old', blank: false, title: '老会话'),
    ];
    final _Client c = _Client(rows, 'new');
    c.markSessionStartedForTest(rows: rows);
    // 用户切到老会话：current 变了。
    c.setCurrent('old');
    // 未修时此处只有 'old'（新会话被 blank 规则藏掉）。
    expect(
      c.visibleSessions.map((SessionInfo s) => s.id).toList(),
      <String>['new', 'old'],
      reason: '发过消息的新会话不再是空白会话，切走后必须仍在列表里',
    );
  });

  test('对照：从没发过消息的空白会话，切走后仍然隐藏（规则不变）', () {
    final List<SessionInfo> rows = <SessionInfo>[
      _row('untouched', blank: true),
      _row('old', blank: false),
    ];
    final _Client c = _Client(rows, 'untouched');
    c.setCurrent('old');
    expect(
      c.visibleSessions.map((SessionInfo s) => s.id).toList(),
      <String>['old'],
    );
  });
}
