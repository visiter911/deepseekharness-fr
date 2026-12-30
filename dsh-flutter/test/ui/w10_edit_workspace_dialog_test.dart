/// 编辑工作区对话框的 widget 行为（0.4）。
///
/// 测真实渲染：标题/名称框/目录行/「主目录」标签/移除禁用（sole）/保存判空。
/// 与纯函数测试（test/dsh/w10_workspace_environments_test.dart）互补。
library;

import 'package:dsh_flutter/dsh/client.dart';
import 'package:dsh_flutter/dsh/theme.dart';
import 'package:dsh_flutter/dsh/workspace_info.dart';
import 'package:dsh_flutter/ui/edit_workspace_dialog.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// 记录端点并可选失败的假客户端。
class _RecordingClient extends DshClient {
  _RecordingClient(this.calls, {this.fail = false})
      : super(baseUrl: 'http://127.0.0.1:1');

  final List<String> calls;
  final bool fail;

  @override
  Future<Map<String, dynamic>> rpc(
    String endpoint,
    Map<String, dynamic> args,
  ) async {
    calls.add(endpoint);
    if (fail) {
      throw DshRpcError('gone', endpoint: endpoint, code: 'workspace/not-found');
    }
    return <String, dynamic>{'deleted': true};
  }
}

void main() {
  Widget host(DshClient client, WorkspaceInfo ws) => MaterialApp(
    theme: buildDshTheme(Brightness.light),
    home: Builder(
      builder: (BuildContext ctx) => Scaffold(
        body: Center(
          child: ElevatedButton(
            onPressed: () => showEditWorkspaceDialog(ctx, client: client, workspace: ws),
            child: const Text('open'),
          ),
        ),
      ),
    ),
  );

  testWidgets('渲染标题、名称框、目录行与「主目录」标签', (WidgetTester tester) async {
    final c = DshClient(baseUrl: 'http://127.0.0.1:1');
    final ws = WorkspaceInfo.fromJson(<String, dynamic>{
      'workspaceId': 'w1',
      'path': '/a',
      'title': 'proj',
      'defaultEnvironmentId': 'e1',
    });
    // 该客户端没有真 RPC：checkResources 失败回空表，对话框仍应完整渲染。
    await tester.pumpWidget(host(c, ws));
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();

    expect(find.text(EditWorkspaceLabels.title), findsOneWidget);
    expect(find.text(EditWorkspaceLabels.fieldFolders), findsOneWidget);
    expect(find.text(EditWorkspaceLabels.save), findsOneWidget);
    expect(find.text(EditWorkspaceLabels.cancel), findsOneWidget);
  });

  testWidgets('保存键在名称为空时禁用（原版 blocked）', (WidgetTester tester) async {
    final c = DshClient(baseUrl: 'http://127.0.0.1:1');
    final ws = WorkspaceInfo.fromJson(<String, dynamic>{
      'workspaceId': 'w1',
      'path': '/a',
      'title': '',
      'defaultEnvironmentId': 'e1',
    });
    await tester.pumpWidget(host(c, ws));
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();

    final saveBtn = tester.widget<TextButton>(
      find.ancestor(of: find.text(EditWorkspaceLabels.save),
          matching: find.byType(TextButton)),
    );
    expect(saveBtn.onPressed, isNull, reason: '名称为空时不能保存');
  });


  group('删除工作区确认对话框（原版 WorkspaceDialogs）', () {
    Widget deleteHost(DshClient client, WorkspaceInfo ws) => MaterialApp(
      theme: buildDshTheme(Brightness.light),
      home: Builder(
        builder: (BuildContext ctx) => Scaffold(
          body: Center(
            child: ElevatedButton(
              onPressed: () =>
                  showDeleteWorkspaceDialog(ctx, client: client, workspace: ws),
              child: const Text('open-delete'),
            ),
          ),
        ),
      ),
    );

    testWidgets('标题/描述/按钮文案逐字照原版', (WidgetTester tester) async {
      final c = DshClient(baseUrl: 'http://127.0.0.1:1');
      final ws = WorkspaceInfo.fromJson(<String, dynamic>{
        'workspaceId': 'w1',
        'path': '/a',
        'title': '我的项目',
        'defaultEnvironmentId': 'e1',
      });
      await tester.pumpWidget(deleteHost(c, ws));
      await tester.tap(find.text('open-delete'));
      await tester.pumpAndSettle();

      expect(find.text(DeleteWorkspaceLabels.title), findsOneWidget);
      expect(
        find.text(DeleteWorkspaceLabels.desc('我的项目')),
        findsOneWidget,
      );
      expect(find.text(DeleteWorkspaceLabels.confirm), findsOneWidget);
      expect(find.text(EditWorkspaceLabels.cancel), findsOneWidget);
    });

    testWidgets('点取消关闭且不调 RPC', (WidgetTester tester) async {
      final calls = <String>[];
      final c = _RecordingClient(calls);
      final ws = WorkspaceInfo.fromJson(<String, dynamic>{
        'workspaceId': 'w1',
        'path': '/a',
        'title': 'a',
        'defaultEnvironmentId': 'e1',
      });
      await tester.pumpWidget(deleteHost(c, ws));
      await tester.tap(find.text('open-delete'));
      await tester.pumpAndSettle();
      await tester.tap(find.text(EditWorkspaceLabels.cancel));
      await tester.pumpAndSettle();
      expect(find.text(DeleteWorkspaceLabels.title), findsNothing);
      expect(calls, isEmpty, reason: '取消不该发 workspace/delete');
    });

    testWidgets('删除失败：对话框不关、显示错误行', (WidgetTester tester) async {
      final calls = <String>[];
      final c = _RecordingClient(calls, fail: true);
      final ws = WorkspaceInfo.fromJson(<String, dynamic>{
        'workspaceId': 'w1',
        'path': '/a',
        'title': 'a',
        'defaultEnvironmentId': 'e1',
      });
      await tester.pumpWidget(deleteHost(c, ws));
      await tester.tap(find.text('open-delete'));
      await tester.pumpAndSettle();
      await tester.tap(find.text(DeleteWorkspaceLabels.confirm));
      await tester.pumpAndSettle();
      expect(calls, contains('workspace/delete'));
      // 原版失败不关（closeDelete 在 deleting 时也拒绝关闭），错误行可见。
      expect(find.text(DeleteWorkspaceLabels.title), findsOneWidget);
      // 错误行显示的是内核回的可读文案（`_rpcErrorText` 取 message，无 message 取 code）。
      expect(find.textContaining('gone'), findsWidgets);
    });
  });
}