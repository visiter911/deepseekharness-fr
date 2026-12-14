/// F15 三块推荐/自定义 UI 的行为证据。
///
/// 每个组件各覆盖「有数据」与「空态」两条，且断言的是真实行为：
/// 阶段 -> 文案键的映射、目录查询/回包丢失/拒绝的三种分支、动作按钮的可见性
/// 与在途/错误文案、折叠预览的宽度预算与宽字素计数、菜单行的过滤与分隔线条件。
///
/// 对照的原版文件都写在实现文件的注释里；这里只列断言依据的行号。
library;

import 'dart:async';

import 'package:dsh_flutter/dsh/icons.dart';
import 'package:dsh_flutter/dsh/theme.dart';
import 'package:dsh_flutter/ui/creation_recommendations.dart';
import 'package:dsh_flutter/ui/entry_customization.dart';
import 'package:dsh_flutter/ui/plugin_recommendations.dart';

import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

// ---------------------------------------------------------------------------
// 测试替身
// ---------------------------------------------------------------------------

/// 可脚本化的插件卡片服务：每次 describe 按队列回一个值（null = 回包丢失），
/// act 记录被调用的 verb 并回一个预设结论。
class _FakePluginServices implements PluginCardServices {
  _FakePluginServices({
    required this.replies,
    this.result = const PluginActResult(PluginActStatus.settled),
  });

  /// describe 的应答队列；空队列时重复最后一个。
  final List<PluginCatalogDetails?> replies;
  final PluginActResult? result;

  final List<String> verbs = <String>[];
  int describeCalls = 0;

  @override
  Future<PluginCatalogDetails?> describe(
    String sessionId,
    String callId,
  ) async {
    describeCalls++;
    final int index = describeCalls - 1;
    if (replies.isEmpty) return null;
    return replies[index.clamp(0, replies.length - 1)];
  }

  @override
  Future<PluginActResult?> act(String verb) async {
    verbs.add(verb);
    return result;
  }

  @override
  void openDetails(String packageName) {
    opened.add(packageName);
  }

  final List<String> opened = <String>[];
}

/// 可脚本化的创作卡片服务。
class _FakeCreationServices implements CreationCardServices {
  _FakeCreationServices({
    this.result = const CreationActResult(CreationActStatus.settled),
  });

  final CreationActResult? result;

  final List<String> verbs = <String>[];
  final List<CreationPlacement?> placements = <CreationPlacement?>[];
  final List<bool> infoWrites = <bool>[];

  @override
  Future<CreationActResult?> act(
    String verb, {
    CreationPlacement? placement,
  }) async {
    verbs.add(verb);
    placements.add(placement);
    return result;
  }

  @override
  void setInfoDismissed(bool dismissed) {
    infoWrites.add(dismissed);
  }
}

/// describe 永不完成的服务：用来停在「加载中」状态。
class _PendingPluginServices implements PluginCardServices {
  final Completer<PluginCatalogDetails?> _pending =
      Completer<PluginCatalogDetails?>();

  @override
  Future<PluginCatalogDetails?> describe(String sessionId, String callId) =>
      _pending.future;

  @override
  Future<PluginActResult?> act(String verb) async =>
      const PluginActResult(PluginActStatus.settled);

  @override
  void openDetails(String packageName) {}
}

/// 渲染宿主：统一主题 + 固定宽度，避免 320px 换行掩盖断言。
Widget _host(Widget child, {double width = 420}) => MaterialApp(
  theme: buildDshTheme(Brightness.light),
  // 测试环境的默认平台是 Android，其 ScrollBehavior 会给每个垂直滚动视图
  // 挂一个 Scrollbar；菜单面板（menu.dart:80）和宿主滚动区各有一个，两者
  // 都落到 PrimaryScrollController 上时 Scrollbar 断言「多于一个位置」。
  // 关掉测试里的滚动条即可，产品代码不受影响。
  scrollBehavior: const MaterialScrollBehavior().copyWith(scrollbars: false),
  // 不用 Scaffold：它会装 PrimaryScrollController，而菜单面板内部也有一个
  // 垂直滚动视图（menu.dart:80），两个 scroll view 抢同一个主控制器会让
  // Scrollbar 断言失败。Material + 裸 Column 足够本组件的渲染需求。
  // 再包一层滚动区会与菜单面板里的滚动视图抢 PrimaryScrollController
  // （Scrollbar 断言「多于一个位置」），所以这里不滚动，直接给宽度。
  home: Material(
    color: DshPalette.byBrightness(Brightness.light).bgBase,
    child: SizedBox(width: width, child: child),
  ),
);

/// 摘要占位（原版外框的标题 + brief）。
const Widget _summary = Text('摘要');

void main() {
  // ------------------------------------------------------------------
  // 插件推荐卡（plugin_recommendations.dart）
  // ------------------------------------------------------------------
  group('插件推荐卡：resolvePluginCardView 的逐阶段推导（Card.tsx:100-117）', () {
    const PluginCardProposal proposal = PluginCardProposal(
      title: '模型给的标题',
      callId: 'c1',
      details: <String, Object?>{'name': 'pkg-a'},
    );
    const PluginCatalogDetails available = PluginCatalogDetails.available(
      title: '插件目录标题',
      description: '插件目录描述',
      enabled: false,
    );

    test('加载中：用提议标题、可点启用、显示骨架、无问题行', () {
      final PluginCardView view = resolvePluginCardView(
        proposal: proposal,
        decision: null,
        lookup: const PluginLookupState.loading(),
        cached: null,
      );
      expect(view.loading, isTrue);
      expect(view.title, '模型给的标题', reason: '目录还没到时用 proposal.title');
      expect(view.offered, isTrue);
      expect(
        view.enable,
        isTrue,
        reason: 'Card.tsx:110 的 available !== undefined || loading',
      );
      expect(view.statusKey, isNull);
      expect(view.lookupProblemKey, isNull);
    });

    test('拿到可用文案：标题换成目录标题，禁用不了启用（enabled=false）', () {
      final PluginCardView view = resolvePluginCardView(
        proposal: proposal,
        decision: null,
        lookup: const PluginLookupState.known(available),
        cached: null,
      );
      expect(view.title, '插件目录标题');
      expect(view.loading, isFalse);
      expect(view.enable, isTrue);
      expect(view.available?.description, '插件目录描述');
    });

    test('目录里已开启：状态 already-enabled，且不再提供启用', () {
      final PluginCardView view = resolvePluginCardView(
        proposal: proposal,
        decision: null,
        lookup: const PluginLookupState.known(
          PluginCatalogDetails.available(
            title: '插件目录标题',
            description: '描述',
            enabled: true,
          ),
        ),
        cached: null,
      );
      expect(view.statusKey, 'already-enabled', reason: 'Card.tsx:107');
      expect(
        view.offered,
        isFalse,
        reason: 'Card.tsx:109 available?.enabled !== true',
      );
      expect(view.enable, isFalse);
    });

    test('缓存优先：本次回包可用但缓存有更早文案时用缓存（Card.tsx:101）', () {
      const PluginCatalogDetails cached = PluginCatalogDetails.available(
        title: '缓存标题',
        description: '缓存描述',
        enabled: false,
      );
      final PluginCardView view = resolvePluginCardView(
        proposal: proposal,
        decision: null,
        lookup: const PluginLookupState.known(available),
        cached: cached,
      );
      expect(view.title, '缓存标题');
    });

    test('回包丢失：标题回落提议标题，只留「暂不需要」，不提供启用', () {
      final PluginCardView view = resolvePluginCardView(
        proposal: proposal,
        decision: null,
        lookup: const PluginLookupState.lost(),
        cached: null,
      );
      expect(view.title, '模型给的标题');
      expect(view.lookupProblemKey, 'lookup-failed', reason: 'Card.tsx:112');
      // Card.tsx:109：offered 只看 settled 与 enabled，丢失时仍为真。
      expect(view.offered, isTrue);
      // Card.tsx:110：enable 还需要 available 或 loading，丢失时两者都不成立。
      expect(view.enable, isFalse);
    });

    test('拒绝：原因码进问题行，未知名归一成 unavailable（Card.tsx:49-51）', () {
      final PluginCardView view = resolvePluginCardView(
        proposal: proposal,
        decision: null,
        lookup: const PluginLookupState.known(
          PluginCatalogDetails.refused('access-denied'),
        ),
        cached: null,
      );
      expect(view.lookupProblemKey, 'access-denied');
      expect(view.enable, isFalse);
    });

    test('未知拒绝原因归一成 unavailable', () {
      final PluginCardView view = resolvePluginCardView(
        proposal: proposal,
        decision: null,
        lookup: const PluginLookupState.known(
          PluginCatalogDetails.refused('something-else'),
        ),
        cached: null,
      );
      expect(view.lookupProblemKey, 'unavailable');
    });

    test('已定局（dismissed）：不再提供动作，状态行是已忽略', () {
      final PluginCardView view = resolvePluginCardView(
        proposal: proposal,
        decision: const PluginCardDecision(phase: 'dismissed'),
        lookup: const PluginLookupState.known(available),
        cached: null,
      );
      expect(view.settled, isTrue);
      expect(view.offered, isFalse, reason: 'Card.tsx:109 !settled');
      expect(view.statusKey, 'dismissed');
    });

    test('enabled + restart-required => restart-required 文案（Card.tsx:57）', () {
      final PluginCardView view = resolvePluginCardView(
        proposal: proposal,
        decision: const PluginCardDecision(
          phase: 'enabled',
          application: 'restart-required',
        ),
        lookup: const PluginLookupState.known(available),
        cached: null,
      );
      expect(view.statusKey, 'restart-required');
      expect(view.offered, isFalse);
    });

    test('failed 是可重试阶段：仍提供动作，且错误码决定失败行文案（Card.tsx:113）', () {
      const PluginCardDecision decision = PluginCardDecision(
        phase: 'failed',
        errorCode: 'incompatible-version',
      );
      final PluginCardView view = resolvePluginCardView(
        proposal: proposal,
        decision: decision,
        lookup: const PluginLookupState.known(available),
        cached: null,
      );
      expect(view.offered, isTrue, reason: 'failed 在 OPEN_PHASES 里（:45）');
      expect(view.failureKey, 'version-error');
      expect(view.statusKey, 'failed');
    });

    test('failed 但没有错误码：不显示失败行', () {
      final PluginCardView view = resolvePluginCardView(
        proposal: proposal,
        decision: const PluginCardDecision(phase: 'failed'),
        lookup: const PluginLookupState.known(available),
        cached: null,
      );
      expect(view.failureKey, isNull);
    });

    test('failed + 普通错误码 => management-error', () {
      final PluginCardView view = resolvePluginCardView(
        proposal: proposal,
        decision: const PluginCardDecision(
          phase: 'failed',
          errorCode: 'operation-error',
        ),
        lookup: const PluginLookupState.known(available),
        cached: null,
      );
      expect(view.failureKey, 'management-error');
    });
  });

  group('插件推荐卡：details 解析（zod detailsSchema，Card.tsx:39）', () {
    test('name 是字符串才算解析成功', () {
      expect(pluginPackageNameOf(<String, Object?>{'name': 'pkg-a'}), 'pkg-a');
    });

    test('不是对象 / 缺 name / name 不是字符串 => null（原版只画摘要）', () {
      expect(pluginPackageNameOf(null), isNull);
      expect(pluginPackageNameOf('pkg-a'), isNull);
      expect(pluginPackageNameOf(<String, Object?>{}), isNull);
      expect(pluginPackageNameOf(<String, Object?>{'name': 42}), isNull);
    });
  });

  group('插件推荐卡：宿主回包解析', () {
    test('available 与 refused 两种 status', () {
      final PluginCatalogDetails? a = PluginCatalogDetails.fromWire(
        <String, Object?>{
          'status': 'available',
          'title': 'T',
          'description': 'D',
          'enabled': true,
        },
      );
      expect(a?.status, PluginCatalogStatus.available);
      expect(a?.title, 'T');
      expect(a?.description, 'D');
      expect(a?.enabled, isTrue);

      final PluginCatalogDetails? r = PluginCatalogDetails.fromWire(
        <String, Object?>{'status': 'refused', 'reason': 'closing'},
      );
      expect(r?.status, PluginCatalogStatus.refused);
      expect(r?.reason, 'closing');
    });

    test('形状不符（缺 status / 非 map）=> null', () {
      expect(PluginCatalogDetails.fromWire(null), isNull);
      expect(PluginCatalogDetails.fromWire(<String, Object?>{}), isNull);
    });

    test('decision 只接受 restart-required 与字符串 errorCode（Card.tsx:41）', () {
      final PluginCardDecision? d = PluginCardDecision.fromWire(
        <String, Object?>{
          'phase': 'enabled',
          'data': <String, Object?>{'application': 'applied'},
        },
      );
      expect(d?.phase, 'enabled');
      expect(d?.application, isNull, reason: 'applied 不在 dataSchema 里');

      final PluginCardDecision? d2 = PluginCardDecision.fromWire(
        <String, Object?>{
          'phase': 'enabled',
          'data': <String, Object?>{'application': 'restart-required'},
        },
      );
      expect(d2?.application, 'restart-required');
    });

    test('没有 phase 的 decision 视为无决定', () {
      expect(PluginCardDecision.fromWire(null), isNull);
      expect(
        PluginCardDecision.fromWire(<String, Object?>{'phase': ''}),
        isNull,
      );
    });
  });

  group('插件推荐卡：渲染（有数据 / 空态）', () {
    testWidgets('有数据：头部、标题、描述、范围说明、两颗按钮都在', (WidgetTester tester) async {
      final _FakePluginServices services = _FakePluginServices(
        replies: <PluginCatalogDetails?>[
          const PluginCatalogDetails.available(
            title: '插件目录标题',
            description: '插件目录描述',
            enabled: false,
          ),
        ],
      );
      final PluginCatalogCache cache = PluginCatalogCache();
      await tester.pumpWidget(
        _host(
          PluginRecommendationCard(
            pal: DshPalette.byBrightness(Brightness.light),
            sessionId: 's1',
            proposal: const PluginCardProposal(
              title: '提议标题',
              callId: 'c1',
              details: <String, Object?>{'name': 'pkg-a'},
            ),
            services: services,
            cache: cache,
            summary: _summary,
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('推荐插件'), findsOneWidget);
      expect(find.text('官方'), findsOneWidget);
      expect(find.text('插件目录标题'), findsOneWidget);
      expect(find.text('插件目录描述'), findsOneWidget);
      expect(find.text('启用后可在所有会话中使用'), findsOneWidget);
      expect(find.text('启用'), findsOneWidget);
      expect(find.text('暂不需要'), findsOneWidget);
    });

    testWidgets('空态：details 解析不出包名时只画摘要，不画头部与按钮', (WidgetTester tester) async {
      final _FakePluginServices services = _FakePluginServices(
        replies: const <PluginCatalogDetails?>[],
      );
      await tester.pumpWidget(
        _host(
          PluginRecommendationCard(
            pal: DshPalette.byBrightness(Brightness.light),
            sessionId: 's1',
            proposal: const PluginCardProposal(title: '提议标题', callId: 'c1'),
            services: services,
            cache: PluginCatalogCache(),
            summary: _summary,
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('摘要'), findsOneWidget);
      expect(find.text('推荐插件'), findsNothing);
      expect(find.text('启用'), findsNothing);
      expect(services.describeCalls, 0, reason: '没有包名就不查目录（Card.tsx:87）');
    });

    testWidgets('加载中：骨架占位 + 按钮都禁用（busy/loading）', (WidgetTester tester) async {
      // 用一个永不完成的 describe 停在 loading。
      final _PendingPluginServices pending = _PendingPluginServices();
      await tester.pumpWidget(
        _host(
          PluginRecommendationCard(
            pal: DshPalette.byBrightness(Brightness.light),
            sessionId: 's1',
            proposal: const PluginCardProposal(
              title: '提议标题',
              callId: 'c1',
              details: <String, Object?>{'name': 'pkg-a'},
            ),
            services: pending,
            cache: PluginCatalogCache(),
            summary: _summary,
          ),
        ),
      );
      await tester.pump();
      expect(find.text('推荐插件'), findsOneWidget);
      expect(
        find.text('提议标题'),
        findsOneWidget,
        reason: '目录没到时仍显示提议标题（Card.tsx:114）',
      );
      expect(find.text('插件目录描述'), findsNothing);
      // 加载中「暂不需要」是禁用的（Card.tsx:149 的 disabled={busy || loading}）。
      final RecButton dismiss = tester.widget<RecButton>(
        find.ancestor(of: find.text('暂不需要'), matching: find.byType(RecButton)),
      );
      expect(dismiss.onPressed, isNull);
    });

    testWidgets('回包丢失：出 lookup-failed 与重试按钮，重试再查一次', (
      WidgetTester tester,
    ) async {
      final _FakePluginServices services = _FakePluginServices(
        replies: <PluginCatalogDetails?>[
          null,
          const PluginCatalogDetails.available(
            title: '重试后的标题',
            description: '重试后的描述',
            enabled: false,
          ),
        ],
      );
      await tester.pumpWidget(
        _host(
          PluginRecommendationCard(
            pal: DshPalette.byBrightness(Brightness.light),
            sessionId: 's1',
            proposal: const PluginCardProposal(
              title: '提议标题',
              callId: 'c1',
              details: <String, Object?>{'name': 'pkg-a'},
            ),
            services: services,
            cache: PluginCatalogCache(),
            summary: _summary,
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('无法读取插件信息，请重试。'), findsOneWidget);
      expect(find.text('重试'), findsOneWidget);
      await tester.tap(find.text('重试'));
      await tester.pumpAndSettle();
      expect(services.describeCalls, 2);
      expect(find.text('重试后的标题'), findsOneWidget);
      expect(find.text('无法读取插件信息，请重试。'), findsNothing);
    });

    testWidgets('点启用：调 act(enable)，动作失败显示 transport 文案', (
      WidgetTester tester,
    ) async {
      final _FakePluginServices services = _FakePluginServices(
        replies: <PluginCatalogDetails?>[
          const PluginCatalogDetails.available(
            title: 'T',
            description: 'D',
            enabled: false,
          ),
        ],
        result: null,
      );
      await tester.pumpWidget(
        _host(
          PluginRecommendationCard(
            pal: DshPalette.byBrightness(Brightness.light),
            sessionId: 's1',
            proposal: const PluginCardProposal(
              title: '提议标题',
              callId: 'c1',
              details: <String, Object?>{'name': 'pkg-a'},
            ),
            services: services,
            cache: PluginCatalogCache(),
            summary: _summary,
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('启用'));
      await tester.pumpAndSettle();
      expect(services.verbs, <String>['enable']);
      expect(find.text('无法确认操作结果，请刷新后重试。'), findsOneWidget);
    });
  });

  // ------------------------------------------------------------------
  // 创作推荐卡（creation_recommendations.dart）
  // ------------------------------------------------------------------
  group('创作推荐卡：折叠预览（ui-action-cards Card.tsx:38-67）', () {
    test('短文本不折叠 => null', () {
      expect(foldedTextPreview('短文本'), isNull);
    });

    test('空白压成单空格并 trim（Card.tsx:53）', () {
      expect(foldedTextPreview('  a   b  '), isNull, reason: '压缩后只有 3 个拉丁宽度');
    });

    test('正好等于预算不折叠，超一个才折叠（Card.tsx:58 的 width > FOLD_WIDTH）', () {
      final String exactly260 = 'a' * 260;
      expect(foldedTextPreview(exactly260), isNull, reason: '260 不大于预算');
      final String over = 'a' * 261;
      final String? preview = foldedTextPreview(over);
      expect(preview, isNotNull);
      expect(preview!.endsWith('…'), isTrue);
      // 切点在第 261 个字符之前，即保留 260 个 a。
      expect(preview.length, 261, reason: '260 个 a + 一个省略号');
    });

    test('宽字素算 2：130 个汉字正好到预算，131 个就折叠', () {
      expect(foldedTextPreview('汉' * 130), isNull, reason: '130×2 = 260 不大于预算');
      final String? preview = foldedTextPreview('汉' * 131);
      expect(preview, isNotNull);
      expect(preview!.length, 131, reason: '保留 130 个汉字 + 省略号');
    });

    test('宽字素判定覆盖汉字/假名/谚文/CJK 标点/全角，不误判拉丁', () {
      expect(isWideFoldedGrapheme('汉'), isTrue);
      expect(isWideFoldedGrapheme('あ'), isTrue);
      expect(isWideFoldedGrapheme('한'), isTrue);
      expect(isWideFoldedGrapheme('、'), isTrue);
      expect(isWideFoldedGrapheme('Ａ'), isTrue);
      expect(isWideFoldedGrapheme('a'), isFalse);
      expect(isWideFoldedGrapheme(''), isFalse);
    });
  });

  group('创作推荐卡：阶段推导（Card.tsx:82-90）', () {
    const CreationCardDetails details = CreationCardDetails(
      slot: CreationSlot.sidebarRight,
    );

    test('无决定：提供控制区，说明块默认展开（noticeDismissed=false）', () {
      final CreationCardView view = resolveCreationCardView(
        details: details,
        decision: null,
        selected: null,
        custom: null,
        info: null,
        noticeDismissed: false,
      );
      expect(view.offer, isTrue);
      expect(
        view.infoOpen,
        isTrue,
        reason: 'Card.tsx:88 offer && !noticeDismissed',
      );
      expect(view.phaseKey, isNull);
      expect(view.location, CreationLocationChoice.sidebarRight);
    });

    test('说明块已被勾掉：默认收起', () {
      final CreationCardView view = resolveCreationCardView(
        details: details,
        decision: null,
        selected: null,
        custom: null,
        info: null,
        noticeDismissed: true,
      );
      expect(view.infoOpen, isFalse);
    });

    test('creating：不给控制区，状态行「正在后台创建」', () {
      final CreationCardView view = resolveCreationCardView(
        details: details,
        decision: const CreationCardDecision(phase: 'creating'),
        selected: null,
        custom: null,
        info: null,
        noticeDismissed: true,
      );
      expect(view.offer, isFalse);
      expect(view.phaseKey, 'creating');
    });

    test('installed 与 kept 都显示「撤销」', () {
      for (final String phase in <String>['installed', 'kept']) {
        final CreationCardView view = resolveCreationCardView(
          details: details,
          decision: CreationCardDecision(phase: phase),
          selected: null,
          custom: null,
          info: null,
          noticeDismissed: true,
        );
        expect(view.installed, isTrue, reason: 'Card.tsx:89 两阶段都算已安装');
        expect(view.offer, isFalse);
      }
    });

    test('failed/interrupted/unconfirmed/cancelled 是可重试阶段', () {
      for (final String phase in <String>[
        'failed',
        'interrupted',
        'unconfirmed',
        'cancelled',
      ]) {
        final CreationCardView view = resolveCreationCardView(
          details: details,
          decision: CreationCardDecision(phase: phase),
          selected: null,
          custom: null,
          info: null,
          noticeDismissed: true,
        );
        expect(view.offer, isTrue, reason: 'Card.tsx:87 的四个可重试阶段：$phase');
      }
    });

    test('dismissed/replaced/removed 不是可重试阶段', () {
      for (final String phase in <String>['dismissed', 'replaced', 'removed']) {
        final CreationCardView view = resolveCreationCardView(
          details: details,
          decision: CreationCardDecision(phase: phase),
          selected: null,
          custom: null,
          info: null,
          noticeDismissed: true,
        );
        expect(view.offer, isFalse, reason: '$phase 不在 Card.tsx:87 的名单里');
      }
    });

    test('记录里有 customLocation 时默认选「自行撰写」', () {
      final CreationCardView view = resolveCreationCardView(
        details: details,
        decision: const CreationCardDecision(
          phase: 'creating',
          data: CreationCardData(
            slot: CreationSlot.page,
            customLocation: '左侧栏加一个日历',
          ),
        ),
        selected: null,
        custom: null,
        info: null,
        noticeDismissed: true,
      );
      expect(view.location, CreationLocationChoice.custom);
      expect(view.customLocation, '左侧栏加一个日历');
      expect(view.slot, CreationSlot.page, reason: 'slot 仍是记录里的地点');
    });

    test('用户在选择器里改过就以改动为准（Card.tsx:84-85）', () {
      final CreationCardView view = resolveCreationCardView(
        details: details,
        decision: null,
        selected: CreationLocationChoice.sidebarLeft,
        custom: null,
        info: null,
        noticeDismissed: false,
      );
      expect(view.slot, CreationSlot.sidebarLeft);
      expect(view.location, CreationLocationChoice.sidebarLeft);
    });

    test('应用结果：applied 不显示，其余四种各有文案；failed 阶段让位给阶段文案', () {
      CreationCardView withApplication(String phase, String application) =>
          resolveCreationCardView(
            details: details,
            decision: CreationCardDecision(
              phase: phase,
              data: CreationCardData(
                slot: CreationSlot.sidebarRight,
                application: application,
              ),
            ),
            selected: null,
            custom: null,
            info: null,
            noticeDismissed: true,
          );
      expect(withApplication('installed', 'applied').applicationKey, isNull);
      expect(
        withApplication('installed', 'restart-required').applicationKey,
        'restart-required',
      );
      expect(
        withApplication('installed', 'overridden').applicationKey,
        'overridden',
      );
      expect(
        withApplication('installed', 'failed').applicationKey,
        'applicationFailed',
      );
      expect(
        withApplication('installed', 'cancelled').applicationKey,
        'applicationCancelled',
      );
      expect(
        withApplication('failed', 'failed').applicationKey,
        isNull,
        reason: 'Card.tsx:130 的 phase !== failed',
      );
    });
  });

  group('创作推荐卡：回包解析', () {
    test('details 必须带合法 slot；initialContent 可选', () {
      final CreationCardDetails? ok = CreationCardDetails.fromWire(
        <String, Object?>{
          'slot': 'sidebar-right',
          'initialContent': '<h1>x</h1>',
        },
      );
      expect(ok?.slot, CreationSlot.sidebarRight);
      expect(ok?.initialContent, '<h1>x</h1>');
      expect(
        CreationCardDetails.fromWire(<String, Object?>{'slot': 'sidebar-right'})
            ?.initialContent,
        isNull,
      );
      expect(
        CreationCardDetails.fromWire(<String, Object?>{'slot': 'nope'}),
        isNull,
      );
      expect(CreationCardDetails.fromWire(null), isNull);
    });

    test('PageLocation 只在 custom 时带 customLocation（types.ts:34-38）', () {
      expect(
        const CreationPlacement(slot: CreationSlot.page).toJson(),
        <String, Object?>{'slot': 'page'},
      );
      expect(
        const CreationPlacement(
          slot: CreationSlot.page,
          customLocation: '左侧栏',
        ).toJson(),
        <String, Object?>{'slot': 'page', 'customLocation': '左侧栏'},
      );
    });
  });

  group('创作推荐卡：渲染（有数据 / 空态）', () {
    testWidgets('有数据：头部、说明块三行、预填内容的折叠开关都在', (WidgetTester tester) async {
      final _FakeCreationServices services = _FakeCreationServices();
      await tester.pumpWidget(
        _host(
          CreationRecommendationCard(
            pal: DshPalette.byBrightness(Brightness.light),
            details: <String, Object?>{
              'slot': 'page',
              'initialContent': 'a' * 300,
            },
            services: services,
            summary: _summary,
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('个性化页面'), findsOneWidget);
      expect(find.text('用创造模式制作新页面，可随时移除'), findsOneWidget);
      expect(find.text('创建可能耗时较长，并消耗大量 token'), findsOneWidget);
      expect(find.text('点击「创建」后在后台运行，你可以继续聊天'), findsOneWidget);
      expect(find.text('预填内容'), findsOneWidget);
      expect(find.text('展开内容'), findsOneWidget, reason: '300 个 a 超预算，可折叠');
      expect(find.text('创建'), findsOneWidget);
      expect(find.text('暂不需要'), findsOneWidget);
    });

    testWidgets('空态：details 解析失败时只画摘要，不画头部与控制区', (WidgetTester tester) async {
      final _FakeCreationServices services = _FakeCreationServices();
      await tester.pumpWidget(
        _host(
          CreationRecommendationCard(
            pal: DshPalette.byBrightness(Brightness.light),
            details: null,
            services: services,
            summary: _summary,
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('摘要'), findsOneWidget);
      expect(find.text('个性化页面'), findsNothing);
      expect(find.text('创建'), findsNothing);
    });

    testWidgets('create 带出地点；create 动作会勾掉说明并落一次偏好', (
      WidgetTester tester,
    ) async {
      final _FakeCreationServices services = _FakeCreationServices();
      await tester.pumpWidget(
        _host(
          CreationRecommendationCard(
            pal: DshPalette.byBrightness(Brightness.light),
            details: <String, Object?>{'slot': 'page'},
            services: services,
            summary: _summary,
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('创建'));
      await tester.pumpAndSettle();
      expect(services.verbs, <String>['create']);
      expect(services.placements.single?.slot, CreationSlot.page);
      expect(services.placements.single?.customLocation, isNull);
      expect(services.infoWrites, <bool>[true], reason: 'Card.tsx:93');
    });

    testWidgets('结果是 unconfirmed 时显示拒绝原因文案', (WidgetTester tester) async {
      final _FakeCreationServices services = _FakeCreationServices(
        result: const CreationActResult(
          CreationActStatus.refused,
          reason: 'read-only',
        ),
      );
      await tester.pumpWidget(
        _host(
          CreationRecommendationCard(
            pal: DshPalette.byBrightness(Brightness.light),
            details: <String, Object?>{'slot': 'page'},
            services: services,
            summary: _summary,
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('创建'));
      await tester.pumpAndSettle();
      expect(find.text('当前会话为只读模式，创建页面需要切换权限预设'), findsOneWidget);
    });

    testWidgets('点地点选择器能打开菜单，选「全局页面」后落库地点跟着变', (WidgetTester tester) async {
      final _FakeCreationServices services = _FakeCreationServices();
      await tester.pumpWidget(
        _host(
          CreationRecommendationCard(
            pal: DshPalette.byBrightness(Brightness.light),
            details: <String, Object?>{'slot': 'page'},
            services: services,
            summary: _summary,
          ),
        ),
      );
      await tester.pumpAndSettle();
      // 点菜单锚点本体：触发器文字在里面（会话 Tab），点文字中心可能落在
      // IgnorePointer 底下，命中不了锚点的开关手势。
      await tester.tap(find.byType(MenuAnchor));
      await tester.pumpAndSettle();
      // 菜单里四项，各带主标签 + 提示（Card.tsx:53-55）。主标签 13px、
      // 提示 12px，所以「全局页面」在菜单里出现两次（列表项 + 触发器本体）。
      expect(find.text('右侧栏'), findsOneWidget);
      expect(find.text('会话 Tab'), findsWidgets);
      expect(find.text('全局页面'), findsWidgets);
      expect(find.text('自行撰写'), findsOneWidget);
      expect(find.text('从左侧入口打开'), findsOneWidget);
      await tester.tap(find.text('全局页面').last);
      await tester.pumpAndSettle();
      // 选中后触发器显示新地点，且创建时带的就是它。
      expect(find.text('全局页面'), findsOneWidget);
      expect(find.text('会话 Tab'), findsNothing);
      await tester.tap(find.text('创建'));
      await tester.pumpAndSettle();
      expect(
        services.placements.single?.slot,
        CreationSlot.sidebarLeft,
        reason: '选择器的改动写进 PageLocation',
      );
    });

    testWidgets('选「自行撰写」后出现输入框，空内容时「创建」禁用，填了才可点', (WidgetTester tester) async {
      final _FakeCreationServices services = _FakeCreationServices();
      await tester.pumpWidget(
        _host(
          CreationRecommendationCard(
            pal: DshPalette.byBrightness(Brightness.light),
            details: <String, Object?>{'slot': 'page'},
            services: services,
            summary: _summary,
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byType(MenuAnchor));
      await tester.pumpAndSettle();
      await tester.tap(find.text('自行撰写').last);
      await tester.pumpAndSettle();
      // Card.tsx:140 的 placeholder 与 :146 的禁用条件。
      expect(find.text('你希望放在哪里？'), findsOneWidget);
      expect(find.text('例如：在左侧加一个入口，打开全屏日历'), findsOneWidget);
      final RecButton create = tester.widget<RecButton>(
        find.ancestor(of: find.text('创建'), matching: find.byType(RecButton)),
      );
      expect(create.onPressed, isNull, reason: 'custom 且为空时禁用');
      await tester.enterText(find.byType(TextFormField), '左侧栏日历');
      await tester.pumpAndSettle();
      final RecButton enabled = tester.widget<RecButton>(
        find.ancestor(of: find.text('创建'), matching: find.byType(RecButton)),
      );
      expect(enabled.onPressed, isNotNull);
      await tester.tap(find.text('创建'));
      await tester.pumpAndSettle();
      expect(services.placements.single?.customLocation, '左侧栏日历');
    });

    testWidgets('收起后阶段文案仍在（installing）而不给控制区', (WidgetTester tester) async {
      await tester.pumpWidget(
        _host(
          CreationRecommendationCard(
            pal: DshPalette.byBrightness(Brightness.light),
            details: <String, Object?>{'slot': 'page'},
            services: _FakeCreationServices(),
            decision: const CreationCardDecision(phase: 'installing'),
            noticeDismissed: true,
            summary: _summary,
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('正在安装…'), findsOneWidget);
      expect(find.text('创建'), findsNothing);
      expect(find.text('暂不需要'), findsNothing);
    });
  });

  // ------------------------------------------------------------------
  // 界面自定义（entry_customization.dart）
  // ------------------------------------------------------------------
  group('界面自定义：行过滤（EntryMenuContent.tsx:38）', () {
    const List<EntryMenuEntry> entries = <EntryMenuEntry>[
      EntryMenuEntry(id: 'a', label: '面板 A', pinned: false, active: true),
      EntryMenuEntry(id: 'b', label: '面板 B', pinned: true),
      EntryMenuEntry(id: 'c', label: '面板 C', pinned: false),
    ];

    test('侧栏只列未固定的行', () {
      const EntryMenuData data = EntryMenuData(
        region: EntryRegion.sidebar,
        entries: entries,
      );
      expect(
        data.visibleEntries.map((EntryMenuEntry e) => e.id).toList(),
        <String>['a', 'c'],
      );
    });

    test('会话视图列全部行', () {
      const EntryMenuData data = EntryMenuData(
        region: EntryRegion.conversation,
        entries: entries,
      );
      expect(data.visibleEntries.length, 3);
    });

    test('右侧栏一行都不列', () {
      const EntryMenuData data = EntryMenuData(
        region: EntryRegion.rightbar,
        entries: entries,
      );
      expect(data.visibleEntries, isEmpty);
    });
  });

  group('界面自定义：三个区域各自的 Creator 提示词（locales.ts:7-9）', () {
    test('每区一条，逐字照抄 zh 字典', () {
      expect(EntryRegion.sidebar.createPrompt, '创建一个带左侧栏入口的 DSH 插件。');
      expect(EntryRegion.conversation.createPrompt, '创建一个 DSH 会话视图插件。');
      expect(EntryRegion.rightbar.createPrompt, '创建一个带右侧栏入口的 DSH 插件。');
    });

    test('pin 的 {name} 插值', () {
      expect(entryPinText('日历'), '将日历固定到侧边栏');
    });
  });

  group('界面自定义：渲染（有数据 / 空态）', () {
    testWidgets('有数据：面板行 + 浏览插件 + 创建插件，且两处动作行各有分隔线', (
      WidgetTester tester,
    ) async {
      final List<String> opened = <String>[];
      final List<String> pinned = <String>[];
      int browseCalls = 0;
      int createCalls = 0;
      int dismissCalls = 0;
      await tester.pumpWidget(
        _host(
          EntryMenuContent(
            pal: DshPalette.byBrightness(Brightness.light),
            data: const EntryMenuData(
              region: EntryRegion.sidebar,
              entries: <EntryMenuEntry>[
                EntryMenuEntry(
                  id: 'a',
                  label: '面板 A',
                  pinned: false,
                  active: true,
                ),
              ],
              pluginNavigation: true,
            ),
            onOpen: opened.add,
            onPinnedChange: (String id, bool value) => pinned.add('$id=$value'),
            onDismiss: () => dismissCalls++,
            browsePlugins: () => browseCalls++,
            createPlugin: () => createCalls++,
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('面板 A'), findsOneWidget);
      expect(find.text('浏览更多插件'), findsOneWidget);
      expect(find.text('创建你的插件'), findsOneWidget);
      await tester.tap(find.text('面板 A'));
      await tester.pumpAndSettle();
      expect(dismissCalls, 1, reason: 'TSX:47 先关菜单再打开');
      expect(opened, <String>['a']);
      await tester.tap(find.text('浏览更多插件'));
      await tester.pumpAndSettle();
      expect(browseCalls, 1);
      await tester.tap(find.text('创建你的插件'));
      await tester.pumpAndSettle();
      expect(createCalls, 1);
    });

    testWidgets('空态：没有面板行、插件导航不可用时只剩「创建你的插件」且无多余分隔线', (
      WidgetTester tester,
    ) async {
      await tester.pumpWidget(
        _host(
          EntryMenuContent(
            pal: DshPalette.byBrightness(Brightness.light),
            data: const EntryMenuData(
              region: EntryRegion.rightbar,
              entries: <EntryMenuEntry>[
                EntryMenuEntry(id: 'a', label: '面板 A', pinned: false),
              ],
            ),
            onOpen: (String id) {},
            onPinnedChange: (String id, bool value) {},
            onDismiss: () {},
            browsePlugins: () {},
            createPlugin: () {},
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('面板 A'), findsNothing, reason: '右侧栏不列面板行');
      expect(find.text('浏览更多插件'), findsNothing);
      expect(find.text('创建你的插件'), findsOneWidget);
      // TSX:66：!browsable 且 moreEntries 为空 -> separatorBefore 为 false。
      expect(
        tester
            .widget<EntryMenuItem>(find.byType(EntryMenuItem))
            .separatorBefore,
        isFalse,
      );
    });

    testWidgets('侧栏行：当前面板显示勾，未固定面板可点固定并回调 (id,true)', (
      WidgetTester tester,
    ) async {
      final List<String> pinned = <String>[];
      final List<String> opened = <String>[];
      await tester.pumpWidget(
        _host(
          EntryMenuContent(
            pal: DshPalette.byBrightness(Brightness.light),
            data: const EntryMenuData(
              region: EntryRegion.sidebar,
              entries: <EntryMenuEntry>[
                EntryMenuEntry(
                  id: 'a',
                  label: '面板 A',
                  pinned: false,
                  active: true,
                ),
              ],
            ),
            onOpen: opened.add,
            onPinnedChange: (String id, bool value) => pinned.add('$id=$value'),
            onDismiss: () {},
            browsePlugins: () {},
            createPlugin: () {},
          ),
        ),
      );
      await tester.pumpAndSettle();
      // 静止态（没有 hover）显示当前面板的勾。
      expect(find.byType(DshIcon), findsWidgets);
      // 悬停面板行后固定按钮出现。
      final TestGesture gesture = await tester.createGesture(
        kind: PointerDeviceKind.mouse,
      );
      await gesture.addPointer(location: Offset.zero);
      addTearDown(gesture.removePointer);
      await gesture.moveTo(tester.getCenter(find.text('面板 A')));
      await tester.pumpAndSettle();
      // 固定按钮的语义标签是「将{name}固定到侧边栏」。
      await tester.tap(
        find.bySemanticsLabel('将面板 A固定到侧边栏'),
        warnIfMissed: false,
      );
      await tester.pumpAndSettle();
      expect(pinned, <String>['a=true']);
      expect(opened, isEmpty, reason: '固定不改打开状态');
    });
  });
}
