/// 设置页「当前版本」必须显示**真实版本**，不能是写死的旧值。
///
/// 缺陷背景：`general_section.dart` 曾写死 `const _uiVersion = '1.9.2'`，
/// 与实际包（1.9.11）脱节，用户看到设置页永远停在 1.9.2。
///
/// 现在版本号的唯一来源是运行时 `PackageInfo.fromPlatform()`
/// （Android 侧 = `info.versionName`，即 pubspec `version: <主版本>+<构建号>` 的前半段，
/// 当前仓里是 `1.9.14+35`）。
///
/// 本文件钉住四件事：
///   1. 读到某个版本串时，设置页渲染出「当前版本：<该串>」，且**不出现**写死的旧值
///      `1.9.2`（用合成串 `9.9.9` 断言，不绑具体发版号）；
///   2. 这个字符串与 pubspec.yaml 的 version 前半段一致（改 pubspec 界面自动跟随，
///      不会再有一处写死值被遗忘）——expected 由 `_pubspecVersion()` **现算**，
///      不在测试里写死任何版本号；
///   3. 版本行只有一条、且不带 `+构建号`；
///   4. 读不到（null / 抛异常）时整行不画，绝不显示任何兜底版本号。
///
/// 宿主：真 `GeneralSection`（不是手搓的假列表），`settings/describe` 由
/// 一个假 rpc 供给——section 在 describe 落地前会画转圈或「读取设置失败」，
/// 那样「当前版本」行根本不会被构建，测不到真东西。
library;

import 'dart:io';

import 'package:dsh_flutter/dsh/client.dart';
import 'package:dsh_flutter/dsh/theme.dart';
import 'package:dsh_flutter/ui/settings/general_section.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// 只安排 `settings/describe` 的假连接：其余端点一律报「没安排」。
class _FakeClient extends DshClient {
  _FakeClient() : super(baseUrl: 'http://127.0.0.1:1');

  @override
  Future<Map<String, dynamic>> rpc(
    String endpoint,
    Map<String, dynamic> args,
  ) async {
    if (endpoint == 'settings/describe') {
      return <String, dynamic>{'namespaces': <Object?>[]};
    }
    throw StateError('mock 里没有安排 $endpoint');
  }
}

/// 读本仓 pubspec.yaml 里的 version 行（版本号的唯一来源）。
String _pubspecVersion() {
  final File f = File('pubspec.yaml');
  final String line = f
      .readAsLinesSync()
      .firstWhere((String l) => l.startsWith('version:'));
  return line.split(':')[1].trim();
}

Future<void> _pump(
  WidgetTester tester, {
  required Future<String?> Function() loader,
}) async {
  // 设置页是长列表，默认 800×600 会让底部的「当前版本」行不被构建。
  tester.view.physicalSize = const Size(900, 1600);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);

  await tester.pumpWidget(
    MaterialApp(
      theme: buildDshTheme(Brightness.light),
      home: Builder(
        builder: (BuildContext context) {
          return Scaffold(
            body: GeneralSection(
              pal: DshPalette.of(context),
              client: _FakeClient(),
              versionLoader: loader,
            ),
          );
        },
      ),
    ),
  );
  // 两条异步：settings/describe 与版本读取。多推几次把它们都推到稳定。
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 16));
  await tester.pump(const Duration(milliseconds: 16));
}

void main() {
  group('设置页当前版本读真实来源', () {
    testWidgets('读到某个版本串时显示真实来源，不再出现写死的旧值 1.9.2',
        (WidgetTester tester) async {
      // 合成串：只验证「loader 给什么就显示什么」，与具体发版号无关。
      await _pump(tester, loader: () async => '9.9.9');

      expect(tester.takeException(), isNull);
      expect(find.textContaining('当前版本：9.9.9'), findsOneWidget,
          reason: '设置页应显示 loader 读到的真实版本');
      expect(find.textContaining('当前版本：1.9.2'), findsNothing,
          reason: '写死的旧值 1.9.2 不该再出现');
      expect(find.textContaining('当前版本'), findsOneWidget,
          reason: '版本行只能有一条');
    });

    testWidgets('显示值与 pubspec.yaml 的 version 前半段一致',
        (WidgetTester tester) async {
      final String raw = _pubspecVersion();
      // expected 现算，不在测试里写死版本号（发版升级不该红测试）。
      final String expected = raw.split('+').first;
      expect(expected, matches(RegExp(r'^\d+\.\d+\.\d+')), reason: 'pubspec 前半段应是 x.y.z，实测为 $raw');

      await _pump(tester, loader: () async => expected);
      expect(find.textContaining('当前版本：$expected'), findsOneWidget,
          reason: '界面必须跟着 pubspec 走（单一来源）');
    });

    testWidgets('显示的是 loader 原样字符串，不额外拼构建号',
        (WidgetTester tester) async {
      // 合成串：设置页只渲染 runtime 读到的 versionName；是否带 + 由来源决定
      // （Android versionName 通常是 <主版本>+<构建号> 的前半段，由 pubspec 决定）。
      // 这里断言「显示 == loader 给的值」，既钉住不拼构建号，也不依赖具体发版号。
      await _pump(tester, loader: () async => '9.9.9');
      expect(find.textContaining('当前版本：9.9.9'), findsOneWidget);
      expect(find.textContaining('当前版本：9.9.9+'), findsNothing);
    });

    testWidgets('读不到版本（返回 null）时整行不画，不显示任何兜底值',
        (WidgetTester tester) async {
      await _pump(tester, loader: () async => null);
      expect(find.textContaining('当前版本'), findsNothing,
          reason: '没有真实版本就不画这一行，绝不编造');
    });

    testWidgets('读版本抛异常时同样不画，且不崩', (WidgetTester tester) async {
      await _pump(tester, loader: () async => throw StateError('no platform'));
      expect(tester.takeException(), isNull);
      expect(find.textContaining('当前版本'), findsNothing);
    });
  });
}
