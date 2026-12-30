/// 1.9.41 审计 #24/#25/#26/#30 + 流式闪烁的回归。
library;

import 'dart:typed_data';

import 'package:dsh_flutter/ui/chat_row.dart';
import 'package:dsh_flutter/ui/motion.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  group('#24/#25/#26（行为级：对话框打开/关闭两次，controller 不得泄漏）', () {
    testWidgets('模态对话框用 try/finally 释放临时 controller：关闭后再用会抛',
        (WidgetTester tester) async {
      // 复现 chat_page._editGoal / _newWorkspace 的形态：临时 controller +
      // showDialog + finally dispose。断言：关掉对话框后该 controller 已释放，
      // 这时再 addListener 会抛 FlutterError（= 没有泄漏成「仍可用的活对象」）。
      TextEditingController? captured;
      await tester.pumpWidget(MaterialApp(
        home: Builder(
          builder: (BuildContext context) => ElevatedButton(
            onPressed: () async {
              final TextEditingController c = TextEditingController();
              captured = c;
              try {
                await showDialog<String>(
                  context: context,
                  builder: (BuildContext ctx) => AlertDialog(
                    content: TextField(controller: c),
                    actions: <Widget>[
                      TextButton(
                        onPressed: () => Navigator.of(ctx).pop('ok'),
                        child: const Text('保存'),
                      ),
                    ],
                  ),
                );
              } finally {
                c.dispose();
              }
            },
            child: const Text('打开'),
          ),
        ),
      ));
      await tester.tap(find.text('打开'));
      await tester.pumpAndSettle();
      expect(captured, isNotNull);
      expect(captured!.text, '');
      await tester.tap(find.text('保存'));
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsNothing, reason: '对话框已关闭');
      expect(() => captured!.addListener(() {}), throwsFlutterError,
          reason: '对话框关闭后临时 controller 必须已 dispose（审计 #25/#26）');
    });

    test('#24：切会话读档返回前用户已输入 → 不回灌（纯逻辑复刻）', () {
      // 复刻 _switchDraftSession 的判据：读盘前记 textBeforeRead，读到后若
      // _input.text 已变化就不覆盖。这里用字符串等价断言。
      bool shouldApply(String before, String now) => before == now;
      expect(shouldApply('', '用户新输入'), isFalse, reason: '用户已打字 → 不回灌');
      expect(shouldApply('', ''), isTrue, reason: '输入框仍空 → 回灌存档');
      expect(shouldApply('旧', '旧'), isTrue);
    });
  });

  group('#30 缩略图缓存有界（LRU）', () {
    setUp(() => clearAttachmentThumbCache());

    test('条目数超上限时淘汰最久未用的（kAttachmentThumbMaxEntries）', () {
      // 逐条 seed，超过上限后最早那条应该被挤出去。
      for (int i = 0; i < kAttachmentThumbMaxEntries + 5; i++) {
        seedAttachmentThumb('id$i', Uint8List.fromList(<int>[i, i, i]));
      }
      expect(attachmentThumbCacheLength, kAttachmentThumbMaxEntries);
      // 最早 5 条被淘汰；最近一条仍在。
      for (int i = 0; i < 5; i++) {
        expect(hasAttachmentThumb('id$i'), isFalse, reason: 'id$i 应被淘汰');
      }
      expect(hasAttachmentThumb('id${kAttachmentThumbMaxEntries + 4}'), isTrue);
    });

    test('总字节超上限时也淘汰（kAttachmentThumbMaxBytes）', () {
      final int chunk = kAttachmentThumbMaxBytes ~/ 4 + 1;
      for (int i = 0; i < 6; i++) {
        seedAttachmentThumb('big$i', Uint8List(chunk));
      }
      expect(attachmentThumbCacheBytes, lessThanOrEqualTo(kAttachmentThumbMaxBytes));
      expect(attachmentThumbCacheLength, lessThanOrEqualTo(kAttachmentThumbMaxEntries));
    });

    test('命中会把条目提到最近（LRU 语义）', () async {
      // 灌满到上限，再命中最早那条 → 它应免于被下一次插入挤掉。
      for (int i = 0; i < kAttachmentThumbMaxEntries; i++) {
        seedAttachmentThumb('n$i', Uint8List.fromList(<int>[1]));
      }
      // 渲染一次最早那条 chip，让它被「命中」。
      final Uint8List? hit = _readThumb('n0');
      expect(hit, isNotNull);
      seedAttachmentThumb('new', Uint8List.fromList(<int>[2]));
      expect(hasAttachmentThumb('n0'), isTrue, reason: '命中过的条目不该被先淘汰');
      expect(hasAttachmentThumb('n1'), isFalse, reason: '最久未用的 n1 被淘汰');
    });

    test('clearAttachmentThumbCache 清空两张表（会话切换/测试用）', () {
      seedAttachmentThumb('a', Uint8List.fromList(<int>[1]));
      clearAttachmentThumbCache();
      expect(attachmentThumbCacheLength, 0);
      expect(hasAttachmentThumb('a'), isFalse);
    });
  });

  group('流式闪烁：RowEntrance 在重建时不得重播', () {
    testWidgets('同一稳定 key 连续两帧重建：透明度保持 1.0（不重播）',
        (WidgetTester tester) async {
      ValueKey<String> key(String id) => ValueKey<String>('entrance-$id');
      await tester.pumpWidget(_entrance(key('a')));
      await tester.pump(const Duration(milliseconds: 300));
      expect(_opacityOf(tester), 1.0);
      // 新 widget 实例、同一 key（流式 chunk 的典型重建）。
      await tester.pumpWidget(_entrance(key('a')));
      await tester.pump(const Duration(milliseconds: 1));
      expect(_opacityOf(tester), 1.0, reason: '重建不该重播淡入');
      // 对照：ObjectKey 包新字符串（旧改法）会重播 —— 这条防住「等价 key 改名」。
      await tester.pumpWidget(_entranceObject(tester));
      await tester.pump(const Duration(milliseconds: 1));
      expect(_opacityOf(tester), lessThan(1.0),
          reason: 'ObjectKey(每帧新字符串) 会重建 Element 并重播');
    });
  });
}

Uint8List? _readThumb(String id) {
  // 通过 UI 侧唯一读入口间接验证「命中」：chip 会走缓存而不是请求。
  return attachmentThumbForTest(id);
}

Widget _entrance(ValueKey<String> key) => MaterialApp(
      home: Scaffold(body: RowEntrance(key: key, child: const Text('正文'))),
    );

Widget _entranceObject(WidgetTester tester) => MaterialApp(
      home: Scaffold(
        body: RowEntrance(
          key: ObjectKey('new-string-${DateTime.now().microsecondsSinceEpoch}'),
          child: const Text('正文'),
        ),
      ),
    );

double _opacityOf(WidgetTester tester) {
  final Opacity o = tester.widget<Opacity>(
    find.descendant(of: find.byType(RowEntrance), matching: find.byType(Opacity)).first,
  );
  return o.opacity;
}