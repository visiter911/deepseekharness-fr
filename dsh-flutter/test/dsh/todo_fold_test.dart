/// todo/write 折叠（原版 `todos` 投影）与目录隐藏项、会话面包屑的数据层证据。
///
/// 原版依据：
///  * 投影定义 `@deepseek-ai/dsh-tool-todo/src/index.ts:124-135`
///    （`todo/write` 整份替换、`turn/start` 清空、其它事件保持）；
///  * 条目类型 `@deepseek-ai/dsh-tool-todo/src/types.ts:23-28`；
///  * 目录隐藏项 `DirectoryBrowser.tsx:201-217` 与 `workspace-tree.ts:66-67`；
///  * 会话面包屑 `ConversationSession.tsx:75-93` 的 deriveAncestry 与
///    `api-session-controller/src/client/sessions/service.ts:123-130` 的 displayTitleOf。
library;

import 'package:dsh_flutter/dsh/models.dart';
import 'package:dsh_flutter/dsh/session_info.dart';
import 'package:flutter_test/flutter_test.dart';

SessionEvent _event(String type, Map<String, dynamic> data, {int seq = 0}) {
  return SessionEvent.fromEnvelope(<String, dynamic>{
    'type': 'event',
    'event': <String, dynamic>{
      'type': type,
      'seq': seq,
      'time': 0,
      'data': data,
    },
  });
}

SessionEvent _todoWrite(List<Map<String, dynamic>> todos, {int seq = 0}) =>
    _event('todo/write', <String, dynamic>{'todos': todos}, seq: seq);

void main() {
  group('foldTodos 逐条对齐原版 todos 投影', () {
    test('没有 todo/write 时是 null（原版 init: () => null）', () {
      expect(
        foldTodos(<SessionEvent>[
          _event('user/message', <String, dynamic>{'content': []}),
          _event('turn/start', <String, dynamic>{}),
        ]),
        isNull,
      );
    });

    test('todo/write 携带完整清单（data 就是 {todos}）', () {
      final todos = foldTodos(<SessionEvent>[
        _todoWrite(<Map<String, dynamic>>[
          <String, dynamic>{'content': '读原版', 'status': 'completed'},
          <String, dynamic>{'content': '写实现', 'status': 'in_progress'},
          <String, dynamic>{'content': '跑测试', 'status': 'pending'},
        ]),
      ]);
      expect(todos, isNotNull);
      expect(todos!.map((t) => t.content), <String>['读原版', '写实现', '跑测试']);
      expect(todos[0].isCompleted, isTrue);
      expect(todos[1].isInProgress, isTrue);
      expect(todos[2].status, TodoItem.pending);
    });

    test('多条 todo/write 是整份替换（last-write-wins），不拼接', () {
      final todos = foldTodos(<SessionEvent>[
        _todoWrite(<Map<String, dynamic>>[
          <String, dynamic>{'content': 'A', 'status': 'pending'},
          <String, dynamic>{'content': 'B', 'status': 'pending'},
        ], seq: 1),
        _todoWrite(<Map<String, dynamic>>[
          <String, dynamic>{'content': 'A', 'status': 'completed'},
        ], seq: 2),
      ]);
      expect(todos, hasLength(1));
      expect(todos!.single.content, 'A');
      expect(todos.single.status, TodoItem.completed);
    });

    test('turn/start 清空；turn/end 保留（一轮跑完的清单还要看得见）', () {
      final events = <SessionEvent>[
        _todoWrite(<Map<String, dynamic>>[
          <String, dynamic>{'content': 'A', 'status': 'completed'},
        ], seq: 1),
      ];
      // turn/end 不改变清单（原版 apply 只认 todo/write 与 turn/start）。
      expect(foldTodos(events)!.single.content, 'A');
      events.add(_event('turn/end', <String, dynamic>{}, seq: 2));
      expect(foldTodos(events)!.single.content, 'A');
      // turn/start 归零。
      events.add(_event('turn/start', <String, dynamic>{}, seq: 3));
      expect(foldTodos(events), isNull);
    });

    test('坏载荷（todos 不是数组）不覆盖已有清单', () {
      final todos = foldTodos(<SessionEvent>[
        _todoWrite(<Map<String, dynamic>>[
          <String, dynamic>{'content': 'A', 'status': 'pending'},
        ], seq: 1),
        _event('todo/write', <String, dynamic>{'todos': 'nope'}, seq: 2),
      ]);
      expect(todos!.single.content, 'A');
    });
  });

  group('TodoItem.fromJson', () {
    test('读 content/status；缺 status 按 pending', () {
      expect(TodoItem.fromJson(<String, dynamic>{'content': 'x', 'status': 'completed'})
          .status, TodoItem.completed);
      expect(TodoItem.fromJson(<String, dynamic>{'content': 'x'}).status,
          TodoItem.pending);
    });
  });

  group('DirEntry 隐藏项', () {
    test('读内核下发的 hidden（endpoints.cc:1226）', () {
      final hidden = DirEntry.fromJson(<String, dynamic>{
        'name': '.git',
        'path': '/w/.git',
        'kind': 'directory',
        'hidden': true,
      });
      expect(hidden.hidden, isTrue);
      final normal = DirEntry.fromJson(<String, dynamic>{
        'name': 'src',
        'path': '/w/src',
        'kind': 'directory',
        'hidden': false,
      });
      expect(normal.hidden, isFalse);
    });

    test('字段缺失时退回「名字以 . 开头」的同一判据', () {
      expect(
        DirEntry.fromJson(<String, dynamic>{'name': '.env', 'path': '/w/.env'})
            .hidden,
        isTrue,
      );
      expect(
        DirEntry.fromJson(<String, dynamic>{'name': 'main.dart', 'path': '/w/main.dart'})
            .hidden,
        isFalse,
      );
    });

    test('默认隐藏 . 开头项；开关打开后全显示（DirectoryBrowser.tsx:216）', () {
      final entries = <DirEntry>[
        const DirEntry(name: '.git', path: '/w/.git', isDirectory: true, hidden: true),
        const DirEntry(name: 'lib', path: '/w/lib', isDirectory: true),
        const DirEntry(name: '.env', path: '/w/.env', hidden: true),
        const DirEntry(name: 'pubspec.yaml', path: '/w/pubspec.yaml'),
      ];
      expect(DirEntry.visible(entries).map((e) => e.name), <String>['lib', 'pubspec.yaml']);
      expect(
        DirEntry.visible(entries, showHidden: true).map((e) => e.name),
        <String>['.git', 'lib', '.env', 'pubspec.yaml'],
      );
    });
  });

  group('SessionInfo 血缘字段与面包屑', () {
    SessionInfo row(
      String id, {
      String? title,
      String? cwd,
      String? parent,
      String? origin,
      int depth = 0,
    }) {
      return SessionInfo(
        id: id,
        updatedAt: 0,
        running: false,
        blank: false,
        title: title,
        cwd: cwd,
        parentSessionId: parent,
        origin: origin,
        delegationDepth: depth,
      );
    }

    test('session/list 的 parentSessionId / origin / delegationDepth 都被读到', () {
      final info = SessionInfo.fromJson(<String, dynamic>{
        'sessionId': 'child',
        'updatedAt': 1,
        'running': false,
        'blank': false,
        'parentSessionId': 'parent',
        'origin': 'subagent',
        'delegationDepth': 1,
      });
      expect(info.parentSessionId, 'parent');
      expect(info.origin, 'subagent');
      expect(info.isSubagent, isTrue);
      expect(info.delegationDepth, 1);
    });

    test('顶层会话没有 parentSessionId / origin，深度 0', () {
      final info = SessionInfo.fromJson(<String, dynamic>{
        'sessionId': 'top',
        'updatedAt': 1,
        'running': false,
        'blank': false,
      });
      expect(info.parentSessionId, isNull);
      expect(info.origin, isNull);
      expect(info.isSubagent, isFalse);
      expect(info.delegationDepth, 0);
    });

    test('copyWith(title) 不丢血缘三键', () {
      final info = row('c', parent: 'p', origin: 'subagent', depth: 2).copyWith(title: 'T');
      expect(info.title, 'T');
      expect(info.parentSessionId, 'p');
      expect(info.origin, 'subagent');
      expect(info.delegationDepth, 2);
    });

    test('displayTitle 照原版 displayTitleOf：title > cwd 末段 > id', () {
      expect(row('id', title: '会话标题').displayTitle, '会话标题');
      // 注意原版判 title !== undefined，空串也算「有值」。
      expect(row('id', title: '').displayTitle, '');
      expect(row('id', cwd: r'/sdcard/work/project/').displayTitle, 'project');
      expect(row('id', cwd: r'C:\\Users\\x\\repo').displayTitle, 'repo');
      expect(row('id').displayTitle, 'id');
    });

    test('deriveAncestry：只有 origin=subagent 才继续往父级走', () {
      final list = <SessionInfo>[
        row('root', title: '根'),
        row('mid', title: '中层', parent: 'root', origin: 'subagent', depth: 1),
        row('leaf', title: '当前', parent: 'mid', origin: 'subagent', depth: 2),
      ];
      final chain = deriveSessionAncestry(list, 'leaf');
      expect(chain.map((c) => c.displayTitle), <String>['根', '中层', '当前']);
      expect(chain.map((c) => c.subagent), <bool>[false, true, true]);
    });

    test('deriveAncestry：顶层会话停在它自己（origin 不是 subagent）', () {
      // 即使 header 里带了 parentSessionId，非 subagent 也不再往上（:89）。
      final list = <SessionInfo>[
        row('root', title: '根'),
        row('fork', title: '分支', parent: 'root'),
      ];
      final chain = deriveSessionAncestry(list, 'fork');
      expect(chain, hasLength(1));
      expect(chain.single.id, 'fork');
    });

    test('deriveAncestry：列表里查不到就停止；环不会死循环', () {
      expect(deriveSessionAncestry(<SessionInfo>[], 'missing'), isEmpty);
      final cyclic = <SessionInfo>[
        row('a', title: 'A', parent: 'b', origin: 'subagent'),
        row('b', title: 'B', parent: 'a', origin: 'subagent'),
      ];
      final chain = deriveSessionAncestry(cyclic, 'a');
      expect(chain.map((c) => c.id).toSet(), <String>{'a', 'b'});
    });
  });
}
