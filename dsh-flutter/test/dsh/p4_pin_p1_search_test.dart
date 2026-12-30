/// P1（session/search 新契约）与 P4（workspace 置顶）的客户端证据。
///
/// 两侧都要在**没有 C++ 新内核**的情况下也能跑：这里只断言客户端的解析与
/// 排序逻辑，不依赖 RPC 往返（fake client 注入状态、直接喂 JSON 给解析路径）。
library;

import 'package:dsh_flutter/dsh/client.dart';
import 'package:dsh_flutter/dsh/session_info.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

class _FakeClient extends DshClient {
  _FakeClient(this._rows, this._current, {List<String>? pinned})
      : _pinned = <String>[...?pinned],
        super(baseUrl: 'http://127.0.0.1:1');

  final List<SessionInfo> _rows;
  final String? _current;
  final List<String> _pinned;

  @override
  List<SessionInfo> get sessions => _rows;

  @override
  String? get sessionId => _current;

  @override
  @protected
  @visibleForTesting
  List<String> get pinnedSessionIdSource => _pinned;
}

SessionInfo _row(String id, {bool blank = false, String? title}) {
  return SessionInfo(
    id: id,
    updatedAt: 1700000000000,
    running: false,
    blank: blank,
    title: title,
  );
}

void main() {
  group('P4 置顶', () {
    test('置顶段排在其余之前，组内按置顶集合顺序（最近的在前）', () {
      final c = _FakeClient(
        [_row('a'), _row('b'), _row('c'), _row('d')],
        'a',
        pinned: ['d', 'b'],
      );
      expect(
        c.orderedVisibleSessions.map((s) => s.id).toList(),
        ['d', 'b', 'a', 'c'],
      );
    });

    test('没有置顶时顺序与 visibleSessions 完全一致（零回归）', () {
      final c = _FakeClient([_row('a'), _row('b'), _row('c')], 'a');
      expect(
        c.orderedVisibleSessions.map((s) => s.id).toList(),
        c.visibleSessions.map((s) => s.id).toList(),
      );
    });

    test('isPinned 反映集合成员', () {
      final c = _FakeClient([_row('a'), _row('b')], 'a', pinned: ['b']);
      expect(c.isPinned('b'), isTrue);
      expect(c.isPinned('a'), isFalse);
    });

    test('置顶集合里指向不存在会话的 id 不会凭空造行', () {
      final c = _FakeClient([_row('a')], 'a', pinned: ['ghost', 'a']);
      expect(c.orderedVisibleSessions.map((s) => s.id).toList(), ['a']);
    });

    test('空白会话的显隐规则在置顶排序下依然生效', () {
      final c = _FakeClient(
        [_row('blank', blank: true), _row('a')],
        'a',
        pinned: ['blank'],
      );
      // 'blank' 不是当前会话，先被 visibleSessions 滤掉，置顶也不该让它出现。
      expect(c.orderedVisibleSessions.map((s) => s.id).toList(), ['a']);
    });
  });

  group('P1 搜索命中解析', () {
    test('SearchHighlight 解析：排序、合并重叠、丢弃非法项', () {
      final hs = SearchHighlight.listFrom([
        {'start': 5, 'end': 9},
        {'start': 0, 'end': 3},
        {'start': 2, 'end': 4}, // 与上一段重叠 -> 合并成 [0,4)
        {'start': -1, 'end': 4}, // 负起点丢弃
        {'start': 7, 'end': 7}, // 空区间丢弃
        {'start': 9, 'end': 6}, // 逆序丢弃
        'not-a-map',
      ]);
      expect(hs.length, 2);
      expect(hs[0].start, 0);
      expect(hs[0].end, 4);
      expect(hs[1].start, 5);
      expect(hs[1].end, 9);
    });

    test('field 缺失或未知时 fieldLabel 为 null（不渲染标签）', () {
      const hit = SearchHit(
        sessionId: 's1',
        session: SessionInfo(id: 's1', updatedAt: 0, running: false, blank: false),
      );
      expect(hit.fieldLabel, isNull);
      expect(hit.hasSnippet, isFalse);
      expect(
        const SearchHit(
          sessionId: 's1',
          session: SessionInfo(id: 's1', updatedAt: 0, running: false, blank: false),
          field: 'title',
        ).fieldLabel,
        '标题',
      );
      expect(
        const SearchHit(
          sessionId: 's1',
          session: SessionInfo(id: 's1', updatedAt: 0, running: false, blank: false),
          field: 'message',
        ).fieldLabel,
        '内容',
      );
    });

    test('displayLabel：命中自带标题优先，其次本地标题，最后本地 label', () {
      const local = SessionInfo(
        id: 'abcdefgh1234',
        updatedAt: 0,
        running: false,
        blank: false,
        title: '本地标题',
      );
      expect(
        const SearchHit(sessionId: 'abcdefgh1234', session: local, title: '命中标题')
            .displayLabel,
        '命中标题',
      );
      expect(
        const SearchHit(sessionId: 'abcdefgh1234', session: local).displayLabel,
        '本地标题',
      );
    });

    test('SessionSearchResult 默认 available/complete 为 true（老内核兼容）', () {
      const r = SessionSearchResult(items: [], hasMore: false);
      expect(r.available, isTrue);
      expect(r.complete, isTrue);
    });
  });
}
