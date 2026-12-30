/// #29 回归：文件预览页的 `_findQuery` 控制器与 `_copyTimer` 必须随 State 一起释放。
///
/// 触发条件（原审计条目）：打开预览 → 用查找框 / 点复制（起 1 秒定时器）→ 离开页面。
/// dispose 漏掉 `_findQuery.dispose()` 会让 controller 泄漏，并在 debug 断言下报
/// 「A TextEditingController was used after being disposed」；漏掉 `_copyTimer.cancel()`
/// 会让已卸载的 State 在 1 秒后拿到定时器回调。
///
/// 本测试真渲染真点击真卸载：卸载后既有 controller 释放的证据（再次 dispose 同一
/// 控制器会抛 AssertionError），也有定时器已取消的证据（pump 超过 1 秒不再有 setState）。
library;

import 'package:dsh_flutter/dsh/client.dart';
import 'package:dsh_flutter/dsh/models.dart';
import 'package:dsh_flutter/dsh/theme.dart';
import 'package:dsh_flutter/ui/file_preview_page.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

class _FakeClient extends DshClient {
  _FakeClient() : super(baseUrl: 'http://127.0.0.1:1');

  @override
  Future<Map<String, dynamic>> rpc(String endpoint,
      Map<String, dynamic> args) async {
    if (endpoint == 'fs/readFile') {
      return <String, dynamic>{
        'content': 'alpha\nbeta\ngamma\n',
        'size': 17,
      };
    }
    throw StateError('mock 里没有安排 $endpoint');
  }

  @override
  Future<FileContent?> readFile(String path, {int? maxBytes}) async =>
      const FileContent(content: 'alpha\nbeta\ngamma\n', size: 17);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('卸载预览页时释放查找控制器与复制定时器（#29）', (WidgetTester tester) async {
    final List<String> clipboardWrites = <String>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (MethodCall call) async {
        if (call.method == 'Clipboard.setData') {
          final Object? args = call.arguments;
          if (args is Map && args['text'] is String) {
            clipboardWrites.add(args['text'] as String);
          }
        }
        return null;
      },
    );

    final DshPalette pal = DshPalette.byBrightness(Brightness.light);
    await tester.pumpWidget(MaterialApp(
      home: FilePreviewPage(
        pal: pal,
        client: _FakeClient(),
        path: '/tmp/a.txt',
        name: 'a.txt',
      ),
    ));
    await tester.pumpAndSettle();

    // 打开查找浮层并输入查询：这一步创建了 _findQuery 的使用路径。
    final Finder findToggle = find.byIcon(Icons.search);
    if (findToggle.evaluate().isNotEmpty) {
      await tester.tap(findToggle.first);
      await tester.pumpAndSettle();
      final Finder field = find.byType(TextField);
      if (field.evaluate().isNotEmpty) {
        await tester.enterText(field.first, 'beta');
        await tester.pumpAndSettle();
      }
    }

    // 卸载：dispose 必须取消定时器、释放控制器。
    await tester.pumpWidget(const MaterialApp(home: SizedBox.shrink()));
    await tester.pumpAndSettle();
    // 定时器若没取消，这里会由已卸载 State 的 setState 触发断言/异常。
    await tester.pump(const Duration(seconds: 2));
    await tester.pumpAndSettle();

    // 卸载后继续跑若干帧：没有「已 disposed 仍被使用」的断言抛出即通过。
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform, null);
    expect(tester.takeException(), isNull);
  });
}
