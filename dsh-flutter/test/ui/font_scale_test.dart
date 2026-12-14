/// 字号设置必须真的接到渲染轴上（task-64 / audit A5-ui #78，判 P1）。
///
/// 背景：改造前 `chat_metrics.dart:55/:66` 两处构造 `ChatMetrics` 时
/// **硬编码 `fontDelta: 0`**，:82/:85 的 `size()/line()` 传导机制虽然存在，
/// 源头恒为 0 —— 用户在设置里把「字号大小」从 10 调到 22，全站一个像素都不动。
///
/// 这里钉四件事：
///   1. 原版 delta 语义是「用户值 − 基准」（不是用户值本身），基准正文 14 / 代码 11 / 终端 13；
///   2. 同一基准在不同 text_size 下 size()/line() 给出不同结果，且差值恰好等于 delta；
///   3. settings/describe 的返回体解析出 ui-theme 三个字号，缺省回落到原版出厂值；
///   4. 设置变更后（重建拿新 metrics）渲染出来的字号确实跟着变。
library;

import 'package:dsh_flutter/ui/chat_metrics.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  group('原版 delta 语义：差量 = 用户值 − 基准', () {
    test('出厂字号即 delta 0（原版 DEFAULT_FONT_SIZES，theme-settings.ts:67-69）', () {
      const FontScale f = FontScale.defaults;
      expect(f.textSize, 14);
      expect(f.codeSize, 11);
      expect(f.terminalSize, 13);
      expect(f.textDelta, 0);
      expect(f.codeDelta, 0);
      expect(f.terminalDelta, 0);
    });

    test('text_size 22 => textDelta 8（不是 22）', () {
      const FontScale f = FontScale(textSize: 22);
      expect(f.textDelta, 8);
      // 原版 `calc(24px + var(--dsh-content-font-delta))` = 24 + 8 = 32
      expect(const ChatMetrics(
        contentWidth: 680,
        cardMaxWidth: 712,
        sideClearance: 16,
        dockInset: 8,
        fonts: f,
        embedded: false,
      ).line(24), 32);
    });

    test('text_size 10 => textDelta -4', () {
      const FontScale f = FontScale(textSize: 10);
      expect(f.textDelta, -4);
    });
  });

  group('secondary 轴逐档核对（gradient-shadow-text.css:58）', () {
    // min(size - 1, max(13, size - 2))：10→9、14→13、15→13、22→20
    void check(double size, double expected) {
      final FontScale f = FontScale(textSize: size);
      expect(f.secondarySize, expected, reason: 'text_size $size 的 secondary');
      expect(f.secondaryDelta, expected - 13);
    }

    test('10 → 9', () => check(10, 9));
    test('14 → 13', () => check(14, 13));
    test('15 → 13', () => check(15, 13));
    test('22 → 20', () => check(22, 20));
  });

  group('ChatMetrics.size()/line() 随 text_size 变化', () {
    ChatMetrics metricsWith(double textSize) => ChatMetrics.forWidth(
          1200,
          fonts: FontScale(textSize: textSize),
        );

    test('size(24) 在 10/14/22 三档上互不相同', () {
      final double s10 = metricsWith(10).size(24);
      final double s14 = metricsWith(14).size(24);
      final double s22 = metricsWith(22).size(24);
      expect(s10, 20);
      expect(s14, 24);
      expect(s22, 32);
      expect({s10, s14, s22}.length, 3, reason: '三档必须给出三个不同结果');
    });

    test('size()/line() 的增量恰好等于 textDelta，基准不变', () {
      final ChatMetrics m = metricsWith(18);
      expect(m.fontDelta, 4);
      expect(m.size(14), 18, reason: '正文基准 14 + delta 4');
      expect(m.line(24), 28, reason: '正文行高基准 24 + delta 4');
      expect(m.size(13), 17, reason: '任意基准同样平移 delta');
    });

    test('没传 fonts 时与改造前的硬编码 0 等价（不会让孤立预览跳字号）', () {
      final ChatMetrics m = ChatMetrics.forWidth(1200);
      expect(m.fontDelta, 0);
      expect(m.size(24), 24);
      expect(m.line(24), 24);
    });

    test('embedded 分支同样带字号轴（原版 embeddedBody 只改宽度，不重置字号）', () {
      final ChatMetrics m = ChatMetrics.forWidth(600,
          embedded: true, fonts: const FontScale(textSize: 20));
      expect(m.fontDelta, 6);
      expect(m.size(14), 20);
    });

    test('两个 metrics 只差字号时 != ，否则 InheritedWidget 不会重建', () {
      expect(metricsWith(14) == metricsWith(16), isFalse);
      expect(metricsWith(16) == metricsWith(16), isTrue);
      expect(metricsWith(16).hashCode, metricsWith(16).hashCode);
    });
  });

  group('settings/describe 解析', () {
    /// 内核 `settings/describe` 的真实形状（`src/settings/endpoints.cc:179-198`
    /// 的 `{writable, hasDocument, namespaces:[{ns, value, ...}]}`）。
    Map<String, dynamic> describeWith(Map<String, dynamic> uiTheme) =>
        <String, dynamic>{
          'writable': true,
          'hasDocument': false,
          'namespaces': <dynamic>[
            <String, dynamic>{'ns': 'general', 'value': <String, dynamic>{'theme': 'dark'}},
            <String, dynamic>{'ns': 'ui-theme', 'value': uiTheme},
          ],
        };

    test('读出 text_size / code_size / terminal_size（endpoints.cc:323-328 的字段名）', () {
      final FontScale f = FontScale.fromDescribe(describeWith(<String, dynamic>{
        'text_size': 18,
        'code_size': 14,
        'terminal_size': 16,
      }));
      expect(f.textSize, 18);
      expect(f.codeSize, 14);
      expect(f.terminalSize, 16);
      expect(f.textDelta, 4);
      expect(f.codeDelta, 3);
      expect(f.terminalDelta, 3);
    });

    test('字段缺失时逐项回落到原版出厂值', () {
      final FontScale f =
          FontScale.fromDescribe(describeWith(<String, dynamic>{'text_size': 16}));
      expect(f.textSize, 16);
      expect(f.codeSize, 11, reason: '原版 code 默认 11（theme-settings.ts:59）');
      expect(f.terminalSize, 13, reason: '原版 terminal 默认 13（theme-settings.ts:60）');
    });

    test('没有 ui-theme namespace（旧内核）时整体出厂', () {
      final FontScale f = FontScale.fromDescribe(<String, dynamic>{
        'namespaces': <dynamic>[
          <String, dynamic>{'ns': 'general', 'value': <String, dynamic>{'theme': 'light'}},
        ],
      });
      expect(f, FontScale.defaults);
    });

    test('超出原版区间的值被夹住（text 10..22 / code 10..16 / terminal 10..20）', () {
      final FontScale f = FontScale.fromDescribe(describeWith(<String, dynamic>{
        'text_size': 99,
        'code_size': 1,
        'terminal_size': 99,
      }));
      expect(f.textSize, 22, reason: '原版 FONT_SIZE_MAX = 22（theme-settings.ts:27）');
      expect(f.codeSize, 10);
      expect(f.terminalSize, 20);
    });

    test('describe 传 null / 垃圾值时不出异常，返回出厂', () {
      expect(FontScale.fromDescribe(null), FontScale.defaults);
      expect(FontScale.fromDescribe('boom'), FontScale.defaults);
      expect(FontScale.fromDescribe(<String, dynamic>{}), FontScale.defaults);
    });
  });

  group('设置变更后重建拿到新值（走 InheritedWidget 的真实重建链）', () {
    /// 用 `ChatMetricsScope` + `ValueListenableBuilder` 复刻 chat_page 的重建方式：
    /// 设置变化 -> 新建 ChatMetrics（带新 fonts）-> scope 更新 -> 子树 rebuild。
    ///
    /// 为什么不用 ChatPage 本身：它 `initState` 就连内核（`DshClient.connect`），
    /// 单测里没有内核可连。这里只钉「metrics 换了，读它的一方必须拿到新值且重绘」
    /// 这一环 —— 也就是 `updateShouldNotify` 到 `dependOnInheritedWidgetOfExactType`
    /// 的完整路径，那正是改造前断掉的第二段（第一段是源头恒 0）。
    /// 这一条不测我的代码，而是**验证所选的 Flutter API 真的会触发**：
    /// chat_page 用 `ModalRoute.secondaryAnimation` 的 `dismissed` 判定「设置页
    /// 已关闭」。如果这个假设不成立，改完字号返回就永远不重读（回到「设置白配」）。
    ///
    /// 依据：`src/widgets/routes.dart:2534-2539` 明确写着「想知道路由何时被遮挡/
    /// 恢复，用 ModalRoute.secondaryAnimation 的 status listener」；
    /// `routes.dart:1581-1584`：上层路由 push 时本路由 secondaryAnimation 0→1，
    /// pop 时 1→0。
    testWidgets('覆盖路由关闭时 secondaryAnimation 回到 dismissed（设置页返回的判定依据）',
        (WidgetTester tester) async {
      final List<AnimationStatus> statuses = <AnimationStatus>[];
      late BuildContext homeContext;

      await tester.pumpWidget(MaterialApp(
        home: Builder(
          builder: (BuildContext context) {
            homeContext = context;
            return const Text('chat', textDirection: TextDirection.ltr);
          },
        ),
      ));

      final Animation<double>? secondary =
          ModalRoute.of(homeContext)?.secondaryAnimation;
      expect(secondary, isNotNull, reason: 'home 路由也应有 secondaryAnimation');
      secondary!.addStatusListener(statuses.add);

      // 路由身份必须稳定：chat_page 用 identical 判断要不要换监听。
      final Animation<double>? again =
          ModalRoute.of(homeContext)?.secondaryAnimation;
      expect(identical(again, secondary), isTrue,
          reason: 'ModalRoute.secondaryAnimation 身份稳定（routes.dart:1973 的 ProxyAnimation）');

      final NavigatorState nav = Navigator.of(homeContext);
      nav.push(MaterialPageRoute<void>(
        builder: (_) => const Text('settings', textDirection: TextDirection.ltr),
      ));
      await tester.pumpAndSettle();
      expect(statuses, contains(AnimationStatus.forward),
          reason: '设置页推进时 home 的 secondaryAnimation 正向播放');

      nav.pop();
      await tester.pumpAndSettle();
      expect(statuses.last, AnimationStatus.dismissed,
          reason: '设置页关闭后必须回到 dismissed —— 这就是重读设置的时机');
    });

    testWidgets('fontDelta 从 0 改到 8 后，依赖方读到的新字号必须变', (WidgetTester tester) async {
      final ValueNotifier<FontScale> fonts =
          ValueNotifier<FontScale>(FontScale.defaults);
      addTearDown(fonts.dispose);

      final List<double> seen = <double>[];
      await tester.pumpWidget(
        ValueListenableBuilder<FontScale>(
          valueListenable: fonts,
          builder: (BuildContext context, FontScale value, Widget? _) {
            return Directionality(
              textDirection: TextDirection.ltr,
              child: ChatMetricsScope(
                metrics: ChatMetrics.forWidth(1200, fonts: value),
                child: Builder(
                  builder: (BuildContext context) {
                    // 等价于 chat_page 里 `_inputCard` 读 metrics 的方式。
                    final ChatMetrics m = ChatMetricsScope.of(context);
                    seen.add(m.size(14));
                    return Text(
                      m.size(14).toStringAsFixed(0),
                      textDirection: TextDirection.ltr,
                    );
                  },
                ),
              ),
            );
          },
        ),
      );
      expect(seen.last, 14, reason: '出厂 14 号');

      fonts.value = const FontScale(textSize: 22);
      await tester.pump();

      expect(seen.last, 22, reason: '重建后必须读到新值，而不是停在旧 metrics');
      expect(find.text('22'), findsOneWidget);
    });

    /// `updateShouldNotify` 是「字号没变就别刷」的唯一闸门：
    /// chat_page 每次流式 token 都会重建，若这一层恒为 true，整棵消息列
    /// 会被白刷一遍。直接断言它的返回值，比数 build 次数更贴近契约。
    test('metrics 相等时 updateShouldNotify=false，字号一变就 true', () {
      ChatMetricsScope scope(FontScale fonts) => ChatMetricsScope(
            metrics: ChatMetrics.forWidth(1200, fonts: fonts),
            child: const SizedBox.shrink(),
          );

      final ChatMetricsScope base = scope(FontScale.defaults);
      expect(base.updateShouldNotify(scope(FontScale.defaults)), isFalse,
          reason: '同字号：不该通知依赖方重建');
      expect(base.updateShouldNotify(scope(const FontScale(textSize: 22))),
          isTrue, reason: '字号变了：必须通知');
      expect(
        scope(const FontScale(textSize: 16))
            .updateShouldNotify(scope(const FontScale(textSize: 18))),
        isTrue,
      );
    });
  });
}
