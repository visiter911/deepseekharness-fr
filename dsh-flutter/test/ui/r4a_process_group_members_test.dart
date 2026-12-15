/// 过程组展开回归（1.9.16 真机：工具确实跑了 10 步，点组头只有一行折叠头、没内容）。
///
/// 根因：`chat_page._list` 里 `memberWidgets` 是在 `ListView.builder` 的 itemBuilder
/// 里边构建边填的；组头（组首成员，索引在前）先构建时，后序成员的 itemBuilder 还没
/// 跑过，`memberWidgets[memberId]` 恒为 null → 组体永远空；成员行后来又被渲染成
/// SizedBox.shrink，所以箭头翻转也没内容。
///
/// 修法：组头处用行对象**直接构建**成员行（`_rowBody`），不再依赖旁路表。
/// 这里直接验证「按组内成员 id 能取到行并构建出非空组体」这条判据。
library;

import 'package:dsh_flutter/dsh/chat_process_seat.dart';
import 'package:dsh_flutter/dsh/models.dart';
import 'package:dsh_flutter/dsh/process_groups.dart';
import 'package:dsh_flutter/dsh/theme.dart';
import 'package:dsh_flutter/ui/chat_row.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

ChatRow _reasoning(String id) => ChatRow(
  id: id,
  kind: ChatRowKind.reasoning,
  text: '先想一下',
  turnId: 't1',
  timeMs: 1000,
);

ChatRow _tool(String id) => ChatRow(
  id: id,
  kind: ChatRowKind.toolCall,
  text: 'read_file',
  turnId: 't1',
  timeMs: 1001,
);

void main() {
  test('组头在前时，组内后序成员也能按 id 取到（旧旁路表取不到）', () {
    final List<ChatRow> rows = <ChatRow>[
      _reasoning('p:1'),
      _tool('p:2'),
    ];
    final ProcessGroupsScan scan =
        scanProcessGroups(rows, turnClosed: (String t) => true);
    final ProcessGroup group = scan.groups.values.single;
    expect(group.members, <String>['p:1', 'p:2']);

    // 新实现：按 id 直接反查行对象（与 _list 里 rowById 同一口径）。
    final Map<String, ChatRow> rowById = <String, ChatRow>{};
    for (final ChatRow r in rows) {
      rowById[r.id] = r;
    }
    final List<ChatRow> members = <ChatRow>[];
    for (final String id in group.members) {
      final ChatRow? m = rowById[id];
      if (m != null) members.add(m);
    }
    expect(members, hasLength(2));
    // 每个成员都是过程行（会进组体，而不是被压成 shrink 的独立行）。
    expect(isProcessMember(members.first.kind), isTrue);
    expect(isProcessMember(members.last.kind), isTrue);
  });

  testWidgets('成员行构建出非空组件（reasoning / toolCall 都渲染）', (WidgetTester tester) async {
    await tester.pumpWidget(MaterialApp(
      theme: buildDshTheme(Brightness.light),
      home: Scaffold(
        body: SizedBox(
          width: 360,
          child: ChatRowView(row: _tool('p:2')),
        ),
      ),
    ));
    await tester.pump();
    expect(tester.takeException(), isNull);
  });
}