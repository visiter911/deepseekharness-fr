/// 队列条（原版 QueueDock）的行为证据。
///
/// 原版依据：dsh-client-ui-conversation/src/client/queue/QueueDock.tsx 与
/// QueueDock.module.css、src/client/locales.ts:376-390。
/// 钉住四件事：
///   1) 空队列整块不画（原版 :136 的 if (rowCount === 0) return null）；
///   2) 多条时默认折叠、头行显示「N 条排队消息」、点头展开（:128/:171-189）；
///   3) 只有 1 条时没有计数头、行内自带队列图标（:197）；
///   4) 两条原版门控：含非文本内容时编辑禁用（:275）、仅运行中可插话发送（:306）。
library;

import 'package:dsh_flutter/ui/queue_dock.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

Widget _host(Widget child) => MaterialApp(
      home: Scaffold(
        body: SizedBox(width: 360, child: child),
      ),
    );

/// 找出消息等于 [message] 的 Tooltip（原版按钮的 title 就是这个 message）。
bool _hasTooltip(WidgetTester tester, String message) => tester
    .widgetList<Tooltip>(find.byType(Tooltip))
    .any((Tooltip t) => t.message == message);

void main() {
  group('原版 fileSizeText（桌面 web 包的 function UZ）', () {
    test('B / KB / MB / GB 四个档的进位与取整口径', () {
      // <1024 直接显示 B。
      expect(queueFileSizeText(0), '0B');
      expect(queueFileSizeText(1023), '1023B');
      // <10 档保留一位小数。
      expect(queueFileSizeText(1024), '1.0KB');
      expect(queueFileSizeText(1536), '1.5KB');
      // >=10 档四舍五入取整。
      expect(queueFileSizeText(1024 * 10), '10KB');
      expect(queueFileSizeText(1024 * 15), '15KB');
      expect(queueFileSizeText(1024 * 1024), '1.0MB');
      expect(queueFileSizeText(1024 * 1024 * 10), '10MB');
      expect(queueFileSizeText(1024 * 1024 * 1024), '1.0GB');
    });
  });

  group('原版文案（locales.ts:376-390 逐字照抄）', () {
    test('计数 / 发送中 / 文件名占位', () {
      expect(QueueStrings.count(1), '1 条排队消息');
      expect(QueueStrings.count(7), '7 条排队消息');
      expect(QueueStrings.sending, '发送中…');
      expect(QueueStrings.image, '排队消息图片');
      expect(QueueStrings.file('a.txt'), '排队文件 a.txt');
    });

    test('编辑与插话的门控提示', () {
      expect(QueueStrings.edit, '编辑排队消息');
      expect(QueueStrings.editUnsupported, '包含非文本内容，暂不支持编辑');
      expect(QueueStrings.save, '保存排队消息');
      expect(QueueStrings.cancelEdit, '取消编辑');
      expect(QueueStrings.remove, '删除排队消息');
      expect(QueueStrings.steer, '插话发送');
      expect(QueueStrings.steerUnavailable, '仅运行中可插话发送');
      expect(QueueStrings.editFailed, '编辑失败：这条消息可能已经开始发送。');
      expect(QueueStrings.removeFailed, '删除失败：这条消息可能已经开始发送。');
      expect(QueueStrings.steerFailed, '插话发送失败，请重试。');
    });
  });

  group('QueueDock 渲染', () {
    testWidgets('空队列整块不画（原版 rowCount === 0 时 return null）',
        (WidgetTester tester) async {
      await tester.pumpWidget(_host(const QueueDock(items: <QueueItem>[])));
      await tester.pump();
      // 既没有计数头，也没有「发送中…」，也没有任何行文本。
      expect(find.textContaining('条排队消息'), findsNothing);
      expect(find.text(QueueStrings.sending), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('多条默认折叠：只画计数头，不画列表（原版 useState(true)）',
        (WidgetTester tester) async {
      final List<QueueItem> items = <QueueItem>[
        const QueueItem(id: 'm1', textBlocks: <String>['第一条']),
        const QueueItem(id: 'm2', textBlocks: <String>['第二条']),
      ];
      await tester.pumpWidget(_host(QueueDock(items: items)));
      await tester.pump();

      expect(find.text('2 条排队消息'), findsOneWidget);
      // 折叠态列表不可见。
      expect(find.text('第一条'), findsNothing);
      expect(find.text('第二条'), findsNothing);

      // 点头行展开（原版 onClick 翻转 collapsed）。
      await tester.tap(find.text('2 条排队消息'));
      await tester.pump();
      expect(find.text('第一条'), findsOneWidget);
      expect(find.text('第二条'), findsOneWidget);

      // 再点一次折回。
      await tester.tap(find.text('2 条排队消息'));
      await tester.pump();
      expect(find.text('第一条'), findsNothing);
    });

    testWidgets('只有一条时不画计数头，行内自带队列图标', (WidgetTester tester) async {
      await tester.pumpWidget(_host(const QueueDock(items: <QueueItem>[
        QueueItem(id: 'm1', textBlocks: <String>['唯一一条']),
      ])));
      await tester.pump();
      expect(find.text('1 条排队消息'), findsNothing,
          reason: '单条时原版没有计数头（:197 的 rowCount === 1 分支）');
      expect(find.text('唯一一条'), findsOneWidget);
    });

    testWidgets('携带非文本内容的行：编辑按钮禁用并挂「暂不支持编辑」提示',
        (WidgetTester tester) async {
      const QueueItem item = QueueItem(
        id: 'm1',
        textBlocks: <String>['带图片的'],
        nonTextBlocks: 1,
        attachments: <QueueAttachment>[
          QueueAttachment.file(attachmentId: 'a1', name: 'a.txt', bytes: 1536),
        ],
      );
      await tester.pumpWidget(_host(const QueueDock(
        items: <QueueItem>[item],
        running: true,
      )));
      await tester.pump();

      expect(item.editableText, isNull);
      expect(_hasTooltip(tester, QueueStrings.editUnsupported), isTrue,
          reason: '原版 :274 的 title = text === null ? unsupported : undefined');
      // 点编辑不该进入编辑态（禁用按钮不触发）。
      final Finder edit = find.byWidgetPredicate(
        (Widget w) => w is Tooltip && w.message == QueueStrings.editUnsupported,
      );
      await tester.tap(edit, warnIfMissed: false);
      await tester.pump();
      expect(find.byType(TextField), findsNothing);
      // 文件名与大小照原版 .file 的画法出现。
      expect(find.text('a.txt'), findsOneWidget);
      expect(find.text('1.5KB'), findsOneWidget);
    });

    testWidgets('未运行时插话按钮禁用并挂「仅运行中可插话发送」',
        (WidgetTester tester) async {
      await tester.pumpWidget(_host(const QueueDock(
        items: <QueueItem>[QueueItem(id: 'm1', textBlocks: <String>['排队中'])],
        running: false,
      )));
      await tester.pump();
      expect(_hasTooltip(tester, QueueStrings.steerUnavailable), isTrue);
      expect(_hasTooltip(tester, QueueStrings.steer), isFalse);
    });

    testWidgets('运行中插话可用；点删除走 updateQueue 的 remove 动作',
        (WidgetTester tester) async {
      final List<QueueAction> actions = <QueueAction>[];
      await tester.pumpWidget(_host(QueueDock(
        items: const <QueueItem>[
          QueueItem(id: 'm1', textBlocks: <String>['排队中']),
        ],
        running: true,
        updateQueue: (String id, QueueAction action) async {
          actions.add(action);
        },
      )));
      await tester.pump();
      // running 时插话按钮的 tooltip 落回标签本身（原版 title=undefined）。
      expect(_hasTooltip(tester, QueueStrings.steer), isTrue);

      await tester.tap(find.byWidgetPredicate(
        (Widget w) => w is Tooltip && w.message == QueueStrings.remove,
      ));
      await tester.pumpAndSettle();
      expect(actions, hasLength(1));
      expect(actions.single.kind, QueueActionKind.remove);
      expect(actions.single.text, isNull);
    });

    testWidgets('可编辑的行点编辑进入编辑态，保存提交 edit 动作并带新正文',
        (WidgetTester tester) async {
      final List<QueueAction> actions = <QueueAction>[];
      await tester.pumpWidget(_host(QueueDock(
        items: const <QueueItem>[
          QueueItem(id: 'm1', textBlocks: <String>['原始正文']),
        ],
        updateQueue: (String id, QueueAction action) async {
          actions.add(action);
        },
      )));
      await tester.pump();

      await tester.tap(find.byWidgetPredicate(
        (Widget w) => w is Tooltip && w.message == QueueStrings.edit,
      ));
      await tester.pump();
      expect(find.byType(TextField), findsOneWidget);
      expect(_hasTooltip(tester, QueueStrings.save), isTrue);
      expect(_hasTooltip(tester, QueueStrings.cancelEdit), isTrue);

      await tester.enterText(find.byType(TextField), '改过的正文');
      await tester.pump();
      await tester.tap(find.byWidgetPredicate(
        (Widget w) => w is Tooltip && w.message == QueueStrings.save,
      ));
      await tester.pumpAndSettle();

      expect(actions, hasLength(1));
      expect(actions.single.kind, QueueActionKind.edit);
      expect(actions.single.text, '改过的正文');
      expect(find.byType(TextField), findsNothing, reason: '保存成功后退出编辑态');
    });

    testWidgets('发送中的回显行恒显示「发送中…」，计数把它们也算进去',
        (WidgetTester tester) async {
      await tester.pumpWidget(_host(const QueueDock(
        items: <QueueItem>[QueueItem(id: 'm1', textBlocks: <String>['第一条'])],
        pendingSending: <QueueItem>[
          QueueItem(id: 'p1', textBlocks: <String>['第二条']),
        ],
      )));
      await tester.pump();
      // 两行合计 2 条 → 有多条计数头。
      expect(find.text('2 条排队消息'), findsOneWidget);
      await tester.tap(find.text('2 条排队消息'));
      await tester.pump();
      expect(find.text(QueueStrings.sending), findsOneWidget,
          reason: '回显行恒挂「发送中…」（:353）');
      expect(find.text('第二条'), findsOneWidget);
    });

    testWidgets('queueMutable 为假（子代理不可继续）时不画动作区',
        (WidgetTester tester) async {
      await tester.pumpWidget(_host(const QueueDock(
        items: <QueueItem>[QueueItem(id: 'm1', textBlocks: <String>['排队中'])],
        queueMutable: false,
        running: true,
      )));
      await tester.pump();
      // 原版 :237 的 {queueMutable && <div className={css.actions}>}。
      expect(find.byType(Tooltip), findsNothing);
    });
  });
}
