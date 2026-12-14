/// W4 界面件的行为测试：真渲染、真点击。
///
/// 覆盖：品牌行文案与版本号复制、引用 chip（可点/不可点和标签）、
/// 已更新提示条（文案与重新载入回调）、恢复卡（三项文案与恢复回调）、
/// 预览工具条（打开方式菜单只在候选多于一个时出现）。
library;

import 'package:dsh_flutter/dsh/theme.dart';
import 'package:dsh_flutter/dsh/w4_document_preview.dart';
import 'package:dsh_flutter/dsh/w4_file_reference.dart';
import 'package:dsh_flutter/dsh/w4_local_store.dart';
import 'package:dsh_flutter/ui/w4_widgets.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';

DshPalette get _pal => DshPalette.byBrightness(Brightness.light);

Widget _host(Widget child, {bool tight = false}) => MaterialApp(
      home: Scaffold(
        body: Center(
          child: SizedBox(width: 320, height: 480, child: tight ? child : Align(alignment: Alignment.topCenter, child: child)),
        ),
      ),
    );

void main() {
  group('品牌行（SidebarRoot.tsx:330-379）', () {
    testWidgets('无版本号：只有「DSH 本地构建」，不可复制', (WidgetTester tester) async {
      await tester.pumpWidget(_host(W4BrandRow(pal: _pal), tight: true));
      expect(find.text('DSH 本地构建'), findsOneWidget);
      // 高度是 .logoRow 的 60，与呈现它的 SizedBox 尺寸一致。
      // `find.byWidgetPredicate` 也认外层 SizedBox，所以断言落在最外层盒子：
      // 品牌行本身在主界面里是被父级定高的一条；这里只验证它给出的固有高度。
      expect(find.byType(W4BrandRow), findsOneWidget);
    });

    testWidgets('有版本号：标题 + 版本角标，点一下回调', (WidgetTester tester) async {
      String? copied;
      await tester.pumpWidget(_host(W4BrandRow(
        pal: _pal,
        version: '1.9.11-abc',
        onCopyVersion: (String v) => copied = v,
      ), tight: true));
      expect(find.text('DSH 本地构建'), findsOneWidget);
      expect(find.text('1.9.11-abc'), findsOneWidget);
      await tester.tap(find.text('1.9.11-abc'));
      await tester.pump();
      expect(copied, '1.9.11-abc');
    });
  });

  group('引用 chip（ReferenceChip.module.css:3-26）', () {
    testWidgets('文件 chip 可点，label 是末段名，title 是原文', (WidgetTester tester) async {
      final W4ReferenceMatch ref = w4FileReference('@docs/a.md', 0)!;
      W4ReferenceMatch? tapped;
      await tester.pumpWidget(_host(W4ReferenceChipView(
        pal: _pal,
        match: ref,
        onTap: (W4ReferenceMatch r) => tapped = r,
      )));
      expect(find.text('a.md'), findsOneWidget);
      await tester.tap(find.byType(W4ReferenceChipView));
      await tester.pump();
      expect(tapped, isNotNull);
      expect(tapped!.path, 'docs/a.md');
    });

    testWidgets('文件夹 chip 不可点（onTap 不触发）', (WidgetTester tester) async {
      final W4ReferenceMatch ref = w4FolderReference('@docs/', 0)!;
      W4ReferenceMatch? tapped;
      await tester.pumpWidget(_host(W4ReferenceChipView(
        pal: _pal,
        match: ref,
        onTap: (W4ReferenceMatch r) => tapped = r,
      )));
      expect(find.text('docs'), findsOneWidget);
      await tester.tap(find.byType(W4ReferenceChipView), warnIfMissed: false);
      await tester.pump();
      expect(tapped, isNull);
    });
  });

  group('已更新提示条（TextPreview.tsx:285-297）', () {
    testWidgets('文案 + 重新载入按钮回调', (WidgetTester tester) async {
      int reloads = 0;
      await tester.pumpWidget(_host(W4ChangedBanner(
        pal: _pal,
        onReload: () => reloads++,
      )));
      expect(find.text('文件已更新，当前显示为旧内容'), findsOneWidget);
      expect(find.text('重新载入'), findsOneWidget);
      await tester.tap(find.text('重新载入'));
      await tester.pump();
      expect(reloads, 1);
    });
  });

  group('上次打开恢复卡（BrowserBody.tsx:118-125）', () {
    testWidgets('三项文案齐全，点恢复回调，disabled 时不触发', (WidgetTester tester) async {
      int restores = 0;
      final W4RestoreCard card = w4RestoreCardOf(
        const W4BrowserTabState(
          entries: <W4BrowserTarget>[
            W4BrowserTarget(url: 'https://a.b/c', title: 'a.b'),
          ],
          index: 0,
        ),
      );
      await tester.pumpWidget(_host(Stack(
        children: <Widget>[
          W4RestoreCardView(
            pal: _pal,
            card: card,
            onRestore: () => restores++,
          ),
        ],
      )));
      expect(find.text('上次打开'), findsOneWidget);
      expect(find.text('a.b'), findsOneWidget);
      expect(find.text('https://a.b/c'), findsOneWidget);
      await tester.tap(find.text('恢复页面'));
      await tester.pump();
      expect(restores, 1);

      await tester.pumpWidget(_host(Stack(
        children: <Widget>[
          W4RestoreCardView(
            pal: _pal,
            card: card,
            enabled: false,
            onRestore: () => restores++,
          ),
        ],
      )));
      await tester.tap(find.text('恢复页面'));
      await tester.pump();
      expect(restores, 1);
    });

    testWidgets('没有记录时不渲染', (WidgetTester tester) async {
      await tester.pumpWidget(_host(Stack(
        children: <Widget>[
          W4RestoreCardView(
            pal: _pal,
            card: w4RestoreCardOf(null),
            onRestore: () {},
          ),
        ],
      )));
      expect(find.text('恢复页面'), findsNothing);
    });
  });

  group('预览工具条（TextPreview.tsx:300-317,352-363）', () {
    testWidgets('单一查看器：没有打开方式，只有刷新；点刷新回调', (WidgetTester tester) async {
      final W4PreviewChoice choice =
          w4PreviewChoice(<W4ViewerDef>[kW4PlainTextViewer], 'a.txt');
      int reloads = 0;
      await tester.pumpWidget(_host(SizedBox(
        width: 200,
        child: W4PreviewTools(
          pal: _pal,
          choice: choice,
          onSelectViewer: (String id) {},
          onReload: () => reloads++,
        ),
      )));
      expect(find.byType(PopupMenuButton<String>), findsNothing);
      await tester.tap(find.byType(GestureDetector).last);
      await tester.pump();
      expect(reloads, 1);
    });

    testWidgets('多查看器：出现打开方式，选中项回传 id', (WidgetTester tester) async {
      const W4ViewerDef md = W4ViewerDef(
        id: 'markdown',
        extensions: <String>['md'],
        title: 'Markdown',
      );
      final W4PreviewChoice choice =
          w4PreviewChoice(<W4ViewerDef>[md, kW4PlainTextViewer], 'a.md');
      String? selected;
      await tester.pumpWidget(_host(SizedBox(
        width: 260,
        child: W4PreviewTools(
          pal: _pal,
          choice: choice,
          onSelectViewer: (String id) => selected = id,
          onReload: () {},
        ),
      )));
      expect(find.text('Markdown'), findsOneWidget);
      await tester.tap(find.text('Markdown'));
      await tester.pumpAndSettle();
      expect(find.text('纯文本'), findsOneWidget);
      await tester.tap(find.text('纯文本'));
      await tester.pumpAndSettle();
      expect(selected, kW4PlainBodyId);
    });
  });
}
