import 'dart:io';
import 'dart:ui' show Path, Rect;

import 'package:dsh_flutter/react/element.dart';
import 'package:dsh_flutter/ui/plugin_host_view.dart';
import 'package:flutter_test/flutter_test.dart';

/// 插件宿主视图的单测：直接读内核探针产出的真实 fixture 与 CSS。
void main() {
  setUp(() {
    readPluginAsset = (String path) async => File(path).readAsString();
  });

  test('装载 fixture + 样式表', () async {
    final PluginFrameSource source = await loadPluginFrame();
    expect(source.element.type, 'div');
    expect(source.element.className, contains('wAZXaW_dock'));
    expect(source.sheet.rules, isNotEmpty);
    expect(source.sheet.variables.keys, contains('--dsw-radius-md'));
    expect(source.icons.keys, contains('goal-outline'));
  });

  test('元素树结构：dock > bar > (glyph/span/span/actions>button*3)', () async {
    final PluginFrameSource source = await loadPluginFrame();
    final ReactElement dock = source.element;
    expect(dock.children.length, 1);
    final ReactElement bar = dock.children.first;
    expect(bar.className, contains('wAZXaW_bar'));
    final List<String> tags = bar.children.map((ReactElement e) => e.type).toList();
    expect(tags, <String>['span', 'span', 'span', 'div']);
    final ReactElement actions = bar.children.last;
    expect(actions.children.length, 3);
    for (final ReactElement button in actions.children) {
      expect(button.type, 'button');
    }
  });

  group('SVG path 解析（#33：不越界、不静默吞命令）', () {
    test('参数个数不足：返回 null 而不是越界/FormatException', () {
      // 以前 number() 直接 tokens[i++]：'M0 0 L' 抛 RangeError、'C 1 2' 读到
      // 下一个命令字母抛 FormatException —— 都在 paint() 里打断整帧。
      for (final String bad in <String>[
        'M0 0 L',
        'M0 0 C 1 2',
        'M 10',
        'M0 0 C 1 2 3 4 5',
        'M0 0 Q 1',
        'M0 0 A 1 1 0 0',
      ]) {
        expect(() => parseSvgIconPath(bad), returnsNormally, reason: bad);
        expect(parseSvgIconPath(bad), isNull, reason: bad);
      }
    });

    test('未实现的命令：整条 path 作废（返回 null），不静默缺笔画', () {
      expect(parseSvgIconPath('M0 0 X 1 2'), isNull);
    });

    test('已实现的 M/L/H/V/C/Z 仍然正确', () {
      final Path? square = parseSvgIconPath('M0 0 H10 V10 H0 Z');
      expect(square, isNotNull);
      expect(square!.getBounds(), const Rect.fromLTRB(0, 0, 10, 10));
      final Path? curve = parseSvgIconPath('M0 0 C 0 10 10 10 10 0');
      expect(curve, isNotNull);
      expect(curve!.getBounds().bottom, greaterThan(5));
    });

    test('Q / T：二次贝塞尔与平滑反射', () {
      final Path? q = parseSvgIconPath('M0 0 Q 10 20 20 0');
      expect(q, isNotNull);
      // 二次曲线顶点在 t=.5 (10,10)：曲线与 x 轴之间有点 (10,5)，上方 (10,15) 不在。
      expect(q!.contains(const Offset(10, 5)), isTrue);
      expect(q.contains(const Offset(10, 15)), isFalse);

      // T 反射上一个 Q 的控制点：第二段向上鼓（控制点 (30,-20)，顶点 (30,-10)）。
      final Path? t = parseSvgIconPath('M0 0 Q 10 20 20 0 T 40 0');
      expect(t, isNotNull);
      expect(t!.contains(const Offset(30, -5)), isTrue, reason: 'T 的反射控制点向上鼓');
      expect(t.contains(const Offset(30, 5)), isFalse);
      // 第一段不受影响。
      expect(t.contains(const Offset(10, 5)), isTrue);
    });

    test('S：平滑三次曲线的控制点反射', () {
      final Path? s = parseSvgIconPath('M0 0 C 0 10 10 10 10 0 S 20 -10 20 0');
      expect(s, isNotNull);
      // 第一段向下鼓到 ~7.5（x=5），第二段反射控制点后向上鼓到 ~-7.5（x=15）。
      expect(s!.contains(const Offset(5, 5)), isTrue);
      expect(s.contains(const Offset(5, 9)), isFalse);
      expect(s.contains(const Offset(15, -5)), isTrue);
      expect(s.contains(const Offset(15, -9)), isFalse);
    });

    test('A：椭圆弧（sweep / large-arc / 半径）', () {
      final Path? arc = parseSvgIconPath('M0 0 A 5 5 0 0 1 10 0');
      expect(arc, isNotNull);
      expect(arc!.getBounds().width, closeTo(10, 0.5));
      // sweep=1：从 (0,0) 到 (10,0) 往上方鼓（y 为负）。
      expect(arc.getBounds().top, lessThan(-4));
      expect(arc.contains(const Offset(5, -3)), isTrue);
      expect(arc.contains(const Offset(5, 3)), isFalse);

      // sweep=0：往另一侧（下方）鼓。
      final Path? flipped = parseSvgIconPath('M0 0 A 5 5 0 0 0 10 0');
      expect(flipped, isNotNull);
      expect(flipped!.getBounds().bottom, greaterThan(4));
      expect(flipped.contains(const Offset(5, 3)), isTrue);

      // large-arc=1：端点距小于直径时走大半圈，包围盒明显比小弧大。
      final Path? small = parseSvgIconPath('M0 0 A 5 5 0 0 1 8 0');
      final Path? large = parseSvgIconPath('M0 0 A 5 5 0 1 1 8 0');
      expect(small, isNotNull);
      expect(large, isNotNull);
      expect(large!.getBounds().height, greaterThan(small!.getBounds().height + 2));
      expect(large.getBounds().left, lessThan(0));

      // 半径为 0：按直线到终点，不抛异常。
      final Path? zeroRadius = parseSvgIconPath('M0 0 A 0 0 0 0 1 10 0');
      expect(zeroRadius, isNotNull);
      expect(zeroRadius!.getBounds().bottom, closeTo(0, 1e-6));
    });
    test('空 d：返回空 path（不是 null，不抛）', () {
      expect(parseSvgIconPath(''), isNotNull);
    });
  });
}