import 'dart:io';
import 'dart:ui' as ui;

import 'package:dsh_flutter/ui/plugin_host_view.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart' show ByteData, FontLoader;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// 截图：把插件宿主视图渲到 360x120 的画布上，导出 PNG 到 proofs/。
///
/// 这就是「原版 ui-goal 的 GoalBar 在 Flutter 上渲染出来」的证据：像素由
/// Flutter 的 Skia 光栅化，与设备上看到的一致（只是没有系统状态栏）。
///
/// 注意：flutter_test 默认只用 Ahem 字体（每个字形都是一个方块），所以
/// 截图里中文会变成豆腐块。这里显式装载一份真字体（Windows 自带 SimHei，
/// 缺失时退回 Deng），只影响测试渲染，不影响产品代码——真机上中文由系统
/// 字体渲染。
void main() {
  late PluginFrameSource source;

  setUpAll(() async {
    readPluginAsset = (String path) async => File(path).readAsString();
    source = await loadPluginFrame();
    await _loadCjkFont();
  });

  testWidgets('导出 GoalBar 截图', (WidgetTester tester) async {
    // physicalSize 是**物理**像素：DPR=2 时 720x240 对应 360x120 逻辑像素，
    // 与 viewportWidth/Height 同一坐标系（踩过：只写 360x120 会得到 180x60 逻辑宽）。
    tester.view.physicalSize = const Size(1560, 240);
    tester.view.devicePixelRatio = 2.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final GlobalKey boundaryKey = GlobalKey();
    await tester.pumpWidget(
      MaterialApp(
        debugShowCheckedModeBanner: false,
        home: DefaultTextStyle(
          style: const TextStyle(fontFamily: _cjkFamily, fontSize: 14),
          child: RepaintBoundary(
            key: boundaryKey,
            child: PluginHostView(
              source: source,
              viewportWidth: 780,
              viewportHeight: 100,
              padding: const EdgeInsets.fromLTRB(4, 24, 4, 24),
              background: const Color(0xFFFFFFFF),
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    final RenderRepaintBoundary boundary =
        boundaryKey.currentContext!.findRenderObject()! as RenderRepaintBoundary;
    // toImage 依赖真实的 GPU/IO 事件循环；testWidgets 默认在 FakeAsync 里，
    // 直接 await 会永远不返回（踩过：30s 超时但文件已写出）。runAsync 里跑。
    final ByteData? bytes = await tester.runAsync<ByteData?>(() async {
      final ui.Image image = await boundary.toImage(pixelRatio: 2.0);
      final ByteData? raw = await image.toByteData(format: ui.ImageByteFormat.png);
      image.dispose();
      return raw;
    });
    final Directory dir = Directory('proofs');
    if (!dir.existsSync()) {
      dir.createSync(recursive: true);
    }
    File('proofs/plugin-ui-goal.png').writeAsBytesSync(bytes!.buffer.asUint8List());
    expect(bytes.lengthInBytes, greaterThan(2000));
  }, timeout: const Timeout(Duration(seconds: 30)));
}

const String _cjkFamily = 'DshCjk';

/// 装载一份中文字体给测试渲染用（找不到就保持 Ahem，截图里会是方块）。
Future<void> _loadCjkFont() async {
  const List<String> candidates = <String>[
    r'C:\Windows\Fonts\simhei.ttf',
    r'C:\Windows\Fonts\Deng.ttf',
    r'C:\Windows\Fonts\NotoSansSC-VF.ttf',
  ];
  for (final String path in candidates) {
    final File file = File(path);
    if (!file.existsSync()) {
      continue;
    }
    final ByteData data = ByteData.view(file.readAsBytesSync().buffer);
    final FontLoader loader = FontLoader(_cjkFamily)
      ..addFont(Future<ByteData>.value(data));
    await loader.load();
    return;
  }
}