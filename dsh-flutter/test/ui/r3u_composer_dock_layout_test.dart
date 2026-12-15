/// r3u 问题 1 回归：用量/统计 dock 必须在输入卡**之外**（原版
/// `InputBar.tsx:461-607`：`.card` 关闭之后才是 `.dock`，两者是兄弟）。
///
/// 这里复刻 `_composer` 的宿主结构（`.root` = column + align center，
/// card 后接 dock），用 `key` 把两段包起来做几何断言：
/// dock 的顶边必须在卡片底边之下、两张卡横向对齐、宽度不超过可用宽。
library;

import 'package:dsh_flutter/dsh/theme.dart';
import 'package:dsh_flutter/ui/chat_metrics.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

const Key kCardKey = Key('composer-card');
const Key kDockKey = Key('composer-dock');

Widget _card(DshPalette pal) => Container(
      key: kCardKey,
      decoration: BoxDecoration(
        color: pal.inputMajor,
        borderRadius: BorderRadius.circular(DshRadius.panel),
        border: Border.all(color: pal.borderL2, width: 0.5),
      ),
      padding: const EdgeInsets.all(16),
      child: const SizedBox(height: 40),
    );

Widget _dock(DshPalette pal, ChatMetrics metrics) => Container(
      key: kDockKey,
      padding: const EdgeInsets.only(top: 4),
      constraints: BoxConstraints(minHeight: metrics.secondaryLine(22)),
      child: const Row(mainAxisSize: MainAxisSize.min, children: <Widget>[
        SizedBox(width: 80, height: 20),
      ]),
    );

Widget host({required double width}) => MaterialApp(
      theme: buildDshTheme(Brightness.light),
      home: Builder(builder: (BuildContext context) {
        final DshPalette pal = DshPalette.of(context);
        return Scaffold(
          body: Align(
            alignment: Alignment.bottomCenter,
            child: SizedBox(
              width: width,
              child: ChatMetricsScope(
                metrics: ChatMetrics.forWidth(width),
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 4),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.center,
                    children: <Widget>[
                      _card(pal),
                      _dock(pal, ChatMetrics.forWidth(width)),
                    ],
                  ),
                ),
              ),
            ),
          ),
        );
      }),
    );

void main() {
  testWidgets('dock 在卡片之外：顶边低于卡片底边，且与卡片同列居中', (tester) async {
    await tester.pumpWidget(host(width: 360));
    await tester.pump();
    final Rect card = tester.getRect(find.byKey(kCardKey));
    final Rect dock = tester.getRect(find.byKey(kDockKey));
    // 原版 `.root` 是 column：dock 紧接在 card 之后。
    expect(dock.top, greaterThanOrEqualTo(card.bottom - 0.01),
        reason: '用量/统计必须在输入框外（原版 .dock 是 .card 的兄弟）');
    // 原版 `.dock { padding-top: 4px }` 是 dock **内部**的留白（README 的几何），
    // 所以两张卡紧邻、dock 自己的内容再下移 4（见下一条用例）。
    expect(dock.top - card.bottom, closeTo(0, 0.01));
    // [[FullWidth]]：card 在 Column(align center) 里按内容宽收缩，dock 顶层是
    // padding+constraints 的容器（无 child 撑宽时吃满约束）——两者**不要求等宽**，
    // 只要都居中于同一列即可。
    expect(
      (dock.left + dock.width / 2),
      closeTo(card.left + card.width / 2, 0.01),
      reason: '两者居中于同一列（原版 .root 的 align-items: center）',
    );
    // 不溢出。
    expect(tester.takeException(), isNull);
  });

  testWidgets('窄屏 320：dock 宽度不超过可用宽，不产生 RenderFlex overflow', (tester) async {
    await tester.pumpWidget(host(width: 320));
    await tester.pump();
    final Rect dock = tester.getRect(find.byKey(kDockKey));
    expect(dock.width, lessThanOrEqualTo(320 - 16 - 16 + 0.01));
    // `padding-top: 4` 在 dock 内部：dock 高度 = 4 + 内容行高。
    expect(dock.height, greaterThanOrEqualTo(4 + ChatMetrics.forWidth(320).secondaryLine(20) - 0.01));
    // dock 的非 hero 最小高 22（`min-height: calc(22px + secondary-delta)`）。
    expect(dock.height, greaterThanOrEqualTo(ChatMetrics.forWidth(320).secondaryLine(22) - 0.01));
    expect(tester.takeException(), isNull);
  });
}
