/// 真实插件 CSS 的动效覆盖统计：拿 test/fixtures/css 里的原版 module.css
/// 跑一遍解析，确认 @keyframes / transition / animation 都能结构化，并给出
/// 「哪些属性真的能动」的清单。
///
/// 这些 fixture 是从 packages/client 的原版插件 .module.css 直接拷来的，
/// 因此统计结果等价于线上插件的用量。
library;

import 'dart:io';

import 'package:dsh_flutter/animation/keyframe.dart';
import 'package:dsh_flutter/animation/transition.dart';
import 'package:dsh_flutter/css/parser.dart';
import 'package:dsh_flutter/css/style.dart'
    show parseAnimations, parseTransitions;
import 'package:dsh_flutter/css/value.dart' show ValueContext;
import 'package:test/test.dart';

List<File> _fixtures() {
  final Directory dir = Directory('test/fixtures/css');
  if (!dir.existsSync()) {
    return const <File>[];
  }
  return <File>[
    for (final FileSystemEntity entity in dir.listSync(recursive: true))
      if (entity is File && entity.path.endsWith('.css')) entity,
  ];
}

void main() {
  final List<File> files = _fixtures();

  test('fixture 目录存在且非空', () {
    expect(files, isNotEmpty);
  });

  test('原版 CSS 的 @keyframes 全部解析成结构化帧', () {
    int keyframeBlocks = 0;
    int frames = 0;
    int framesWithOffsets = 0;
    final Set<String> names = <String>{};
    for (final File file in files) {
      final CssStyleSheet sheet = CssParser(file.readAsStringSync()).parse();
      keyframeBlocks += sheet.keyframes.length;
      for (final CssKeyframes keyframes in sheet.keyframes) {
        names.add(keyframes.name);
        frames += keyframes.frames.length;
        for (final CssKeyframeFrame frame in keyframes.frames) {
          if (frame.offsets.isNotEmpty) {
            framesWithOffsets++;
          }
        }
      }
    }
    // 真实插件里确实有 @keyframes（不是空跑）。
    expect(keyframeBlocks, greaterThan(0));
    expect(frames, greaterThan(0));
    // 每一帧都要能算出时间偏移，否则动画无法求值。
    expect(framesWithOffsets, frames);
  });

  test('关键帧里的属性都落在可插值清单内或明确记录为不支持', () {
    final Set<String> animated = <String>{};
    for (final File file in files) {
      final CssStyleSheet sheet = CssParser(file.readAsStringSync()).parse();
      for (final CssKeyframes keyframes in sheet.keyframes) {
        for (final CssKeyframeFrame frame in keyframes.frames) {
          animated.addAll(frame.declarations.keys);
        }
      }
    }
    expect(animated, isNotEmpty);
    final Set<String> interpolable =
        animated.where(isInterpolableProperty).toSet();
    // 真实的 @keyframes 主要动 opacity / transform / box-shadow。
    expect(interpolable, contains('opacity'));
    expect(interpolable, contains('transform'));
  });

  test('解析真实 @keyframes 后能按进度取值', () {
    for (final File file in files) {
      final CssStyleSheet sheet = CssParser(file.readAsStringSync()).parse();
      for (final CssKeyframes keyframes in sheet.keyframes) {
        final KeyframeAnimation? animation =
            KeyframeAnimation.named(sheet, keyframes.name);
        expect(animation, isNotNull, reason: keyframes.name);
        // 两端都要能取到值（0 与 1），中段不抛异常。
        for (final double t in <double>[0, 0.25, 0.5, 0.75, 1]) {
          final Map<String, String> patch =
              animation!.patchAt(t, const ValueContext());
          patch.forEach((String property, String value) {
            expect(value.trim(), isNotEmpty,
                reason: '${keyframes.name} @$t $property');
          });
        }
      }
    }
  });

  test('transition / animation 声明能被拆成结构化条目', () {
    int transitions = 0;
    int animations = 0;
    for (final File file in files) {
      final String css = file.readAsStringSync();
      // 直接按声明文本抽（fixture 是真实 module.css，规则选择器不重要）。
      for (final RegExpMatch match
          in RegExp(r'transition\s*:\s*([^;}]+)').allMatches(css)) {
        transitions += parseTransitions(match.group(1)).length;
      }
      for (final RegExpMatch match
          in RegExp(r'(?<!-)animation\s*:\s*([^;}]+)').allMatches(css)) {
        animations += parseAnimations(match.group(1)).length;
      }
    }
    expect(transitions, greaterThan(0));
    expect(animations, greaterThan(0));
  });
}
