/// 1.9.16 真机回归的三条修复（A 恢复卡 pending / B 卡片命中区域 / C 图片缩略图）。
library;

import 'dart:convert';

import 'package:dsh_flutter/dsh/theme.dart';
import 'package:dsh_flutter/ui/chat_metrics.dart';
import 'package:dsh_flutter/ui/chat_row.dart';
import 'package:dsh_flutter/ui/recovery_card.dart';
import 'package:dsh_flutter/ui/recovery_card_view.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

AutoResumeView _awaiting(String id) => AutoResumeView(
      previousRun: 'unsettled',
      selectionLimit: 10,
      items: <AutoResumeItem>[
        AutoResumeItem(
          sessionId: id,
          status: AutoResumeStatus.awaitingDecision,
          title: '会话$id',
        ),
      ],
      earlierRuns: const <AutoResumeEarlierRun>[],
    );

AutoResumeView _progressed(String id) => AutoResumeView(
      previousRun: 'unsettled',
      selectionLimit: 10,
      items: <AutoResumeItem>[
        AutoResumeItem(sessionId: id, status: AutoResumeStatus.resuming, title: '会话$id'),
      ],
      earlierRuns: const <AutoResumeEarlierRun>[],
    );

/// 可换 view 的宿主：模拟 watch 流推进（view1 -> 点按钮 -> 新 view 到达）。
class _Host extends StatefulWidget {
  const _Host({required this.initial, required this.onDecide, this.next});

  final AutoResumeView initial;
  final AutoResumeView? next;
  final Future<bool> Function(AutoResumeDecision) onDecide;

  @override
  State<_Host> createState() => _HostState();
}

class _HostState extends State<_Host> {
  late AutoResumeView? _view = widget.initial;

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      theme: buildDshTheme(Brightness.light),
      home: Scaffold(
        body: SizedBox(
          width: 360,
          height: 640,
          child: Stack(
            children: <Widget>[
              RecoveryCard(
                view: _view,
                onDecide: (AutoResumeDecision d) async {
                  final bool ok = await widget.onDecide(d);
                  if (mounted && widget.next != null) setState(() => _view = widget.next);
                  return ok;
                },
              ),
            ],
          ),
        ),
      ),
    );
  }
}

Finder _continueButton() => find.textContaining('继续所选');

void main() {
  group('A：恢复卡发出决定后，新 view 到达即解除 pending', () {
    testWidgets('点「继续所选」→ 新 view（进度）→ 按钮恢复可用', (WidgetTester tester) async {
      final List<AutoResumeDecision> sent = <AutoResumeDecision>[];
      await tester.pumpWidget(_Host(
        initial: _awaiting('s1'),
        next: _progressed('s1'),
        onDecide: (AutoResumeDecision d) async {
          sent.add(d);
          return true;
        },
      ));
      await tester.pumpAndSettle();
      await tester.tap(_continueButton());
      await tester.pumpAndSettle();
      expect(sent, hasLength(1));
      // 新帧（resuming）已经替换旧帧：卡片还在（有进度），但**不再 pending**。
      expect(find.textContaining('正在继续'), findsWidgets);
    });

    testWidgets('新 view 为空 → 卡片整体消失（关得掉）', (WidgetTester tester) async {
      final List<AutoResumeDecision> sent = <AutoResumeDecision>[];
      await tester.pumpWidget(_Host(
        initial: _awaiting('s1'),
        next: AutoResumeView(
          previousRun: 'unsettled',
          selectionLimit: 10,
          items: const <AutoResumeItem>[],
          earlierRuns: const <AutoResumeEarlierRun>[],
        ),
        onDecide: (AutoResumeDecision d) async {
          sent.add(d);
          return true;
        },
      ));
      await tester.pumpAndSettle();
      await tester.tap(find.text('全部不继续'));
      await tester.pumpAndSettle();
      expect(sent.single.dismiss, isNotEmpty);
      expect(find.textContaining('继续所选'), findsNothing);
    });

    testWidgets('onDecide 返回 false：同一帧内解除禁用（能再点）', (WidgetTester tester) async {
      int calls = 0;
      await tester.pumpWidget(_Host(
        initial: _awaiting('s1'),
        onDecide: (AutoResumeDecision d) async {
          calls++;
          return false;
        },
      ));
      await tester.pumpAndSettle();
      await tester.tap(_continueButton());
      await tester.pumpAndSettle();
      expect(calls, 1);
      // 未被接受 -> _sentFrom 清空 -> 按钮仍可再点。
      await tester.tap(_continueButton());
      await tester.pumpAndSettle();
      expect(calls, 2);
    });
  });

  group('B：恢复卡只在自己的矩形里收事件（1.9.16 碎块/错位回归）', () {
    int under = 0;
    Future<void> pumpOverlay(WidgetTester tester, double width) async {
      await tester.pumpWidget(MaterialApp(
        theme: buildDshTheme(Brightness.light),
        home: Scaffold(
          body: SizedBox(
            width: width,
            height: 640,
            child: Stack(
              children: <Widget>[
                // 底层：占满页面的按钮（模拟会话列表 / 历史会话项）。
                Positioned.fill(
                  child: ElevatedButton(
                    onPressed: () => under++,
                    child: const Text('底层'),
                  ),
                ),
                // 顶层：与 chat_page 相同的三层结构（位置容器 + AcceptPointer + 卡片）。
                Positioned(
                  top: 0,
                  right: 0,
                  child: RecoveryCard(
                    view: _awaiting('s1'),
                    onDecide: (AutoResumeDecision d) async => true,
                  ),
                ),
              ],
            ),
          ),
        ),
      ));
      await tester.pumpAndSettle();
      // 旧缺陷会在这一帧刷 
      // "TransformLayer is constructed with an invalid matrix" 并抛异常。
      expect(tester.takeException(), isNull, reason: 'width=$width');
    }

    for (final double width in <double>[360, 412]) {
      testWidgets('宽 ${width.toInt()}：卡片可见、宽不超屏、矩形有限', (WidgetTester tester) async {
        await pumpOverlay(tester, width);
        expect(find.textContaining('继续所选'), findsOneWidget);
        final Rect card = tester.getRect(find.byType(RecoveryCard));
        final Rect panel = tester.getRect(find.textContaining('继续所选'));
        expect(card.isFinite, isTrue, reason: '卡片矩形必须有限：$card');
        expect(card.left >= 0 && card.right <= width + 0.5, isTrue,
            reason: '卡片不能超出屏幕：$card');
        // 卡片只占右上角那块：左下角不在卡片矩形里。
        expect(card.contains(const Offset(8, 620)), isFalse, reason: '$card');
        // 文字与卡片在同一块矩形的右上区域（旧缺陷里文字从 x=0 起、面板背景丢失）。
        expect(panel.left > card.left, isTrue, reason: '$panel in $card');
      });
    }

    testWidgets('卡片之外的点击落到下层；卡片身上不穿透', (WidgetTester tester) async {
      under = 0;
      await pumpOverlay(tester, 360);
      final Rect card = tester.getRect(find.byType(RecoveryCard));
      final Offset outside = Offset(8, card.bottom + 50);
      expect(card.contains(outside), isFalse, reason: '$card');
      await tester.tapAt(outside);
      await tester.pumpAndSettle();
      expect(under, 1, reason: '卡片之外的点击必须落到下层');
      // 卡片面板本体（文字上）的点击由卡片接管；面板的**内边距空白**处按 Flutter
      // deferToChild 语义可穿透到底层，这不是本缺陷关注点。
      await tester.tapAt(tester.getCenter(find.textContaining('继续所选')));
      await tester.pumpAndSettle();
      expect(under, 1, reason: '卡片文字上的点击不该穿透到底层');
    });
  });
  group('C：图片气泡真实缩略图', () {
    // 1x1 透明 PNG。
    final List<int> png = base64Decode(
      'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg==',
    );

    Map<String, dynamic> item(String id) => <String, dynamic>{
          'type': 'image',
          'attachment': <String, dynamic>{'attachmentId': id, 'bytes': 1234},
        };

    Widget host(Map<String, dynamic> it, {Future<List<int>?> Function(String)? loader}) =>
        MaterialApp(
          theme: buildDshTheme(Brightness.light),
          home: Scaffold(
            body: Center(
              child: UserAttachmentChip(
                item: it,
                metrics: ChatMetrics.forWidth(360),
                loader: loader,
              ),
            ),
          ),
        );

    testWidgets('取到字节：画出真实缩略图', (WidgetTester tester) async {
      int calls = 0;
      await tester.pumpWidget(host(item('a1'), loader: (String id) async {
        calls++;
        return png;
      }));
      await tester.pump();
      await tester.pumpAndSettle();
      expect(calls, 1);
      expect(find.byKey(const ValueKey<String>('user-attachment-thumb')), findsOneWidget);
      expect(find.byIcon(Icons.image_outlined), findsNothing);
    });

    testWidgets('取不到字节：回退成图标占位', (WidgetTester tester) async {
      await tester.pumpWidget(host(item('b1'), loader: (String id) async => null));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey<String>('user-attachment-thumb')), findsNothing);
      expect(find.byIcon(Icons.image_outlined), findsOneWidget);
    });

    testWidgets('重复重建不重复请求', (WidgetTester tester) async {
      int calls = 0;
      await tester.pumpWidget(host(item('c1'), loader: (String id) async {
        calls++;
        return png;
      }));
      await tester.pumpAndSettle();
      expect(calls, 1);
      // 反复泵帧（等价于滚动 / 重建）：仍在缓存里，不再发请求。
      for (int i = 0; i < 5; i++) {
        await tester.pump(const Duration(milliseconds: 16));
      }
      await tester.pumpWidget(host(item('c1'), loader: (String id) async {
        calls++;
        return png;
      }));
      await tester.pumpAndSettle();
      expect(calls, 1, reason: 'attachmentId 已在缓存，重建不再请求');
      expect(find.byKey(const ValueKey<String>('user-attachment-thumb')), findsOneWidget);
    });
  });
}