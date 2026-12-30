import 'package:dsh_flutter/dsh/plugin_market_source.dart'
    show MarketCancelToken;
import 'package:dsh_flutter/ui/plugin_market_page.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// 插件市场页的行为证据。
///
/// 原版是 dsh-client-ui-plugin-market 的 DiscoverSection：条目来自宿主
/// plugin-market-index 的远端索引。本机内核没有该服务，页面数据源由调用方注入
/// （PluginMarketSource），所以这里全部用注入的假索引验证真实渲染与交互：
/// 卡片渲染、空索引、安装失败态 —— 本页最容易退化的三处。

/// 注入的假市场数据源：索引与查询结果都是造好的固定值。
class _FakeSource implements PluginMarketSource {
  _FakeSource({
    this.indexes = const <MarketIndexSummary>[],
    this.result,
    this.listError,
    this.pages = const <MarketPageResult>[],
  });

  final List<MarketIndexSummary> indexes;
  final MarketSearchResult? result;
  final Object? listError;

  /// 依次返回的分页结果；用完后重复最后一个。
  final List<MarketPageResult> pages;

  final List<MarketPageRequest> searchCalls = <MarketPageRequest>[];
  final List<List<String>> savedSources = <List<String>>[];
  int listCalls = 0;

  @override
  Future<List<MarketIndexSummary>> listIndexes({
    MarketCancelToken? cancelToken,
  }) async {
    listCalls++;
    final Object? error = listError;
    if (error != null) throw error;
    return indexes;
  }

  @override
  Future<MarketPageResult> search(
    MarketPageRequest request, {
    MarketCancelToken? cancelToken,
  }) async {
    searchCalls.add(request);
    if (pages.isNotEmpty) {
      final int at =
          searchCalls.length > pages.length ? pages.length - 1 : searchCalls.length - 1;
      return pages[at];
    }
    final MarketSearchResult? value = result;
    return value == null
        ? const MarketPageResult.failure(MarketListingFailure.fetch)
        : MarketPageResult.success(value);
  }

  @override
  Future<MarketSourceFailure?> setIndexes(List<String> urls) async {
    savedSources.add(urls);
    return null;
  }

  @override
  Future<String?> readEntryDetail({
    required String url,
    required String name,
    required String version,
  }) async => null;
}

/// 一个可安装版本：npm 来源，可选不兼容。
MarketListingVersion _version(
  String version, {
  int published = 1700000000,
  bool compatible = true,
  bool update = false,
}) {
  return MarketListingVersion(
    version: version,
    publishTimestamp: published,
    source: const MarketSource.npm('https://registry.npmjs.org'),
    install: MarketInstallTarget(spec: 'pkg@$version'),
    compatibility: compatible
        ? const MarketCompatibility.compatible()
        : const MarketCompatibility.incompatible(
            runtimeVersion: '1.9.0',
            requirements: <String, String>{'engines.dsh': '>=2.0.0'},
            exempted: false,
          ),
    update: update,
  );
}

/// 一个条目。
MarketListingEntry _entry({
  String name = '@deepseek-ai/dsh-client-ui-goal',
  Object? title = '目标条',
  Object? description = '在会话顶部显示当前目标',
  String? defaultVersion = '2.4.0',
  List<MarketListingVersion>? versions,
  MarketInstallationStatus status = MarketInstallationStatus.notInstalled,
  String? installedVersion,
}) {
  return MarketListingEntry(
    name: name,
    title: title,
    description: description,
    author: 'DeepSeek',
    metadata: const MarketPluginMetadata(category: 'ui'),
    versions: versions ??
        <MarketListingVersion>[
          _version('2.4.0'),
          _version('2.3.1', published: 1690000000),
        ],
    defaultVersion: defaultVersion,
    installation: MarketInstallation(
      status: status,
      installedVersion: installedVersion,
    ),
  );
}

/// 一页结果。
MarketSearchResult _listing(
  List<MarketListingEntry> entries, {
  String url = 'https://example.com/index.json',
  Object? title = '示例索引',
  MarketIndexMetadata metadata = const MarketIndexMetadata(
    categories: <String, MarketDeclaration>{
      'ui': MarketDeclaration('界面'),
      'tool': MarketDeclaration('工具'),
    },
    labels: <String, MarketDeclaration>{
      'official': MarketDeclaration('官方'),
    },
  ),
  int? total,
  int? nextOffset,
  int fetchedAt = 1700000000000,
}) {
  return MarketSearchResult(
    url: url,
    title: title,
    metadata: metadata,
    fetchedAt: fetchedAt,
    entries: entries,
    total: total ?? entries.length,
    nextOffset: nextOffset,
  );
}

MarketIndexSummary _index({String url = 'https://example.com/index.json'}) =>
    MarketIndexSummary(url: url, title: '示例索引');

Widget _host(PluginMarketPage page) => MaterialApp(home: page);

Future<void> _noInstall(MarketInstallRequest request) async {}

String _fixedDate(DateTime time, MarketDateStyle style) =>
    style == MarketDateStyle.medium ? '2023-11-15' : '2023年11月15日';

void main() {
  group('查询与展示助手（原版 presentation.ts）', () {
    test('空白文字获得词时索引序变相关度序，文字清空后变回索引序', () {
      const DiscoverQuery blank = kInitialQuery;
      expect(blank.sort.kind, MarketSortKind.indexOrder);
      final DiscoverQuery typed = withText(blank, 'goal');
      expect(typed.sort.kind, MarketSortKind.relevance);
      final DiscoverQuery cleared = withText(typed, '   ');
      expect(cleared.sort.kind, MarketSortKind.indexOrder);
    });

    test('有文字时手选的顺序不因改动文字被覆盖', () {
      const DiscoverQuery query = DiscoverQuery(
        text: 'goal',
        sort: MarketSort.published('desc'),
      );
      final DiscoverQuery next = withText(query, 'goal bar');
      expect(next.sort.kind, MarketSortKind.published);
      expect(next.sort.direction, 'desc');
    });

    test('索引不再声明的分类、标签与排序键会被丢掉', () {
      const DiscoverQuery query = DiscoverQuery(
        category: 'gone',
        labels: <String>['official', 'gone'],
        sort: MarketSort.key(id: 'bad', direction: 'asc'),
      );
      final DiscoverQuery declared = declaredQuery(
        query,
        const MarketIndexMetadata(
          labels: <String, MarketDeclaration>{
            'official': MarketDeclaration('官方'),
          },
        ),
      );
      expect(declared.category, isNull);
      expect(declared.labels, <String>['official']);
      expect(declared.sort.kind, MarketSortKind.indexOrder);
    });

    test('展示版本是默认版本；无默认时退回最高版本', () {
      expect(presentedVersion(_entry()).version, '2.4.0');
      expect(presentedVersion(_entry(defaultVersion: null)).version, '2.4.0');
    });

    test('来源事实：npm 是包名加版本与注册表，git 是仓库/提交/目录', () {
      final List<SourceFact> npm = sourceFacts('pkg', _version('1.0.0'));
      expect(npm.map((SourceFact f) => f.kind), <String>['package', 'registry']);
      expect(npm.first.value, 'pkg@1.0.0');
      final List<SourceFact> git = sourceFacts(
        'pkg',
        MarketListingVersion(
          version: '1.0.0',
          publishTimestamp: 0,
          source: const MarketSource.git(
            url: 'https://github.com/a/b',
            commit: 'abcdef',
            path: 'packages/p',
          ),
          install: const MarketInstallTarget(spec: 'github:a/b'),
          compatibility: const MarketCompatibility.compatible(),
        ),
      );
      expect(
        git.map((SourceFact f) => f.kind),
        <String>['repository', 'commit', 'directory'],
      );
    });

    test('预发布版本带减号；更新目标跳过预发布', () {
      expect(prerelease('1.0.0-beta.1'), isTrue);
      expect(prerelease('1.0.0+build'), isFalse);
      final MarketListingEntry entry = _entry(
        status: MarketInstallationStatus.installed,
        installedVersion: '2.3.1',
        defaultVersion: '2.3.1',
        versions: <MarketListingVersion>[
          _version('2.3.1'),
          _version('2.5.0', update: true),
          _version('3.0.0-beta.1', update: true),
        ],
      );
      expect(updateTarget(entry)?.version, '2.5.0');
    });

    test('只有兼容或有豁免的版本可安装', () {
      expect(installable(const MarketCompatibility.compatible()), isTrue);
      expect(
        installable(const MarketCompatibility.incompatible(
          runtimeVersion: '1.9.0',
          requirements: <String, String>{'engines.dsh': '>=2.0.0'},
          exempted: false,
        )),
        isFalse,
      );
      expect(
        installable(const MarketCompatibility.incompatible(
          runtimeVersion: '1.9.0',
          requirements: <String, String>{'engines.dsh': '>=2.0.0'},
          exempted: true,
        )),
        isTrue,
      );
    });

    test('日期按注入的格式器换算', () {
      expect(
        formatMarketDate(1700000000, MarketDateStyle.medium, _fixedDate),
        '2023-11-15',
      );
    });

    test('排序菜单 id 与原版字面量一致', () {
      expect(sortMenuId(const MarketSort.index()), 'index');
      expect(sortMenuId(const MarketSort.relevance()), 'relevance');
      expect(
        sortMenuId(const MarketSort.key(id: 'stars', direction: 'asc')),
        'key:stars',
      );
    });

    test('索引名优先用市场标题，没有标题就用 URL 的 host', () {
      expect(indexLabel(_index(), resolveMarketText), '示例索引');
      expect(
        indexLabel(
          const MarketIndexSummary(url: 'https://example.com/index.json'),
          resolveMarketText,
        ),
        'example.com',
      );
    });

    test('未过滤的查询与过滤过的查询分开判空文案', () {
      expect(unfiltered(kInitialQuery), isTrue);
      expect(
        unfiltered(const DiscoverQuery(category: 'ui')),
        isFalse,
      );
    });
  });

  group('卡片渲染（原版 EntryCard）', () {
    testWidgets('一页结果渲染成卡片：标题、描述、版本与日期、安装按钮', (
      WidgetTester tester,
    ) async {
      final _FakeSource source = _FakeSource(
        indexes: <MarketIndexSummary>[_index()],
        result: _listing(<MarketListingEntry>[_entry()]),
      );
      await tester.pumpWidget(_host(PluginMarketPage(
        source: source,
        actions: const PluginMarketActions(install: _noInstall),
        dateFormatter: _fixedDate,
        showHeader: false,
      )));
      await tester.pumpAndSettle();

      expect(find.text('目标条'), findsOneWidget);
      expect(find.text('在会话顶部显示当前目标'), findsOneWidget);
      // 元信息：版本 · 作者 · 日期（原版 entryMetaAuthor）。
      expect(find.text('2.4.0 · DeepSeek · 2023-11-15'), findsOneWidget);
      // 未装且兼容：按钮是「安装」。
      expect(find.text('安装'), findsOneWidget);
      // 搜索框与排序菜单都在（原版工具栏）。
      expect(find.text('搜索插件'), findsOneWidget);
      expect(find.text('排序：默认顺序'), findsOneWidget);
      // 分类胶囊：声明里有 ui / tool，另一个是「全部」。
      expect(find.text('全部'), findsOneWidget);
      expect(find.text('界面'), findsOneWidget);
      expect(find.text('工具'), findsOneWidget);
      // 正在读取索引的骨架已经消失。
      expect(find.text('正在读取索引'), findsNothing);
    });

    testWidgets('已装条目显示状态按钮而不是安装', (WidgetTester tester) async {
      final _FakeSource source = _FakeSource(
        indexes: <MarketIndexSummary>[_index()],
        result: _listing(<MarketListingEntry>[
          _entry(
            status: MarketInstallationStatus.installed,
            installedVersion: '2.4.0',
          ),
        ]),
      );
      int opened = 0;
      await tester.pumpWidget(_host(PluginMarketPage(
        source: source,
        actions: PluginMarketActions(
          install: _noInstall,
          openInstalled: (String name) => opened++,
        ),
        dateFormatter: _fixedDate,
        showHeader: false,
      )));
      await tester.pumpAndSettle();

      expect(find.text('已安装'), findsOneWidget);
      expect(find.text('安装'), findsNothing);
      await tester.tap(find.text('已安装'));
      await tester.pumpAndSettle();
      expect(opened, 1);
    });

    testWidgets('无标题条目回落到包名', (WidgetTester tester) async {
      final _FakeSource source = _FakeSource(
        indexes: <MarketIndexSummary>[_index()],
        result: _listing(<MarketListingEntry>[
          _entry(title: null, description: null),
        ]),
      );
      await tester.pumpWidget(_host(PluginMarketPage(
        source: source,
        actions: const PluginMarketActions(install: _noInstall),
        dateFormatter: _fixedDate,
        showHeader: false,
      )));
      await tester.pumpAndSettle();

      expect(find.text('@deepseek-ai/dsh-client-ui-goal'), findsOneWidget);
    });

    testWidgets('点击标题打开条目页：版本段与来源段都在', (WidgetTester tester) async {
      final _FakeSource source = _FakeSource(
        indexes: <MarketIndexSummary>[_index()],
        result: _listing(<MarketListingEntry>[
          _entry(),
        ]),
      );
      await tester.pumpWidget(_host(PluginMarketPage(
        source: source,
        actions: const PluginMarketActions(install: _noInstall),
        dateFormatter: _fixedDate,
        showHeader: false,
      )));
      await tester.pumpAndSettle();

      await tester.tap(find.text('目标条'));
      await tester.pumpAndSettle();

      // 返回面包屑文案是「发现」（原版 backToList）。
      expect(find.text('发现'), findsOneWidget);
      expect(find.text('版本'), findsOneWidget);
      expect(find.text('来源'), findsOneWidget);
      // 版本行：推荐标签只在默认版本上。
      expect(find.text('推荐'), findsOneWidget);
      expect(find.text('2.4.0'), findsWidgets);
      // 来源事实：包名@版本。
      expect(find.text('@deepseek-ai/dsh-client-ui-goal@2.4.0'), findsOneWidget);

      await tester.tap(find.text('发现'));
      await tester.pumpAndSettle();
      // 回到列表：工具栏回来了。
      expect(find.text('搜索插件'), findsOneWidget);
    });
  });

  group('空索引', () {
    testWidgets('没有索引源时给出空态与「添加索引源」', (WidgetTester tester) async {
      final _FakeSource source = _FakeSource();
      await tester.pumpWidget(_host(PluginMarketPage(
        source: source,
        actions: const PluginMarketActions(install: _noInstall),
        dateFormatter: _fixedDate,
        showHeader: false,
      )));
      await tester.pumpAndSettle();

      expect(find.text('还没有插件索引'), findsOneWidget);
      expect(find.text('添加一个插件索引，即可在这里浏览和安装其中的插件'), findsOneWidget);
      expect(find.text('添加索引源'), findsOneWidget);
    });

    testWidgets('索引存在但没有插件：文案是「此索引没有插件」', (WidgetTester tester) async {
      final _FakeSource source = _FakeSource(
        indexes: <MarketIndexSummary>[_index()],
        result: _listing(const <MarketListingEntry>[]),
      );
      await tester.pumpWidget(_host(PluginMarketPage(
        source: source,
        actions: const PluginMarketActions(install: _noInstall),
        dateFormatter: _fixedDate,
        showHeader: false,
      )));
      await tester.pumpAndSettle();

      expect(find.text('此索引没有插件'), findsOneWidget);
      expect(find.text('没有符合条件的插件'), findsNothing);
    });

    testWidgets('查询筛掉全部条目：文案是「没有符合条件的插件」', (WidgetTester tester) async {
      final _FakeSource source = _FakeSource(
        indexes: <MarketIndexSummary>[_index()],
        result: _listing(const <MarketListingEntry>[], total: 0),
      );
      await tester.pumpWidget(_host(PluginMarketPage(
        source: source,
        actions: const PluginMarketActions(install: _noInstall),
        dateFormatter: _fixedDate,
        showHeader: false,
      )));
      await tester.pumpAndSettle();

      // 先用一次带过滤条件的查询，让 answered 不再是初始查询。
      await tester.enterText(find.byType(TextField), 'zzz');
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pumpAndSettle();

      expect(find.text('没有符合条件的插件'), findsOneWidget);
    });

    testWidgets('索引源读取失败给出失败面与重试', (WidgetTester tester) async {
      final _FakeSource source = _FakeSource(listError: 'boom');
      await tester.pumpWidget(_host(PluginMarketPage(
        source: source,
        actions: const PluginMarketActions(install: _noInstall),
        dateFormatter: _fixedDate,
        showHeader: false,
      )));
      await tester.pumpAndSettle();

      expect(find.text('无法读取索引源'), findsOneWidget);
      expect(find.text('重试'), findsOneWidget);
    });
  });

  group('安装与失败态', () {
    testWidgets('点「安装」弹确认框，确认后回调收到版本', (WidgetTester tester) async {
      final List<MarketInstallRequest> requests = <MarketInstallRequest>[];
      final _FakeSource source = _FakeSource(
        indexes: <MarketIndexSummary>[_index()],
        result: _listing(<MarketListingEntry>[_entry()]),
      );
      await tester.pumpWidget(_host(PluginMarketPage(
        source: source,
        actions: PluginMarketActions(
          install: (MarketInstallRequest request) async => requests.add(request),
        ),
        dateFormatter: _fixedDate,
        showHeader: false,
      )));
      await tester.pumpAndSettle();

      await tester.tap(find.text('安装'));
      await tester.pumpAndSettle();

      // 确认框标题是「安装「名称」？」（原版 confirmTitle）。
      expect(find.text('安装「目标条」？'), findsOneWidget);
      // 两条提醒都在（原版 exempted / installTrust）。
      expect(find.text('插件在本机以你的权限运行。请确认你信任它的来源'), findsOneWidget);

      await tester.tap(find.text('安装').last);
      await tester.pumpAndSettle();

      expect(requests.length, 1);
      expect(requests.first.name, '@deepseek-ai/dsh-client-ui-goal');
      expect(requests.first.title, '目标条');
      expect(requests.first.version.version, '2.4.0');
    });

    testWidgets('安装抛错时页面显示失败块（原版 installFailedTitle）', (
      WidgetTester tester,
    ) async {
      final _FakeSource source = _FakeSource(
        indexes: <MarketIndexSummary>[_index()],
        result: _listing(<MarketListingEntry>[_entry()]),
      );
      await tester.pumpWidget(_host(PluginMarketPage(
        source: source,
        actions: PluginMarketActions(
          install: (MarketInstallRequest request) async =>
              throw StateError('transport/error 网络失败'),
        ),
        dateFormatter: _fixedDate,
        showHeader: false,
      )));
      await tester.pumpAndSettle();

      await tester.tap(find.text('安装'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('安装').last);
      await tester.pumpAndSettle();

      expect(find.text('插件安装失败'), findsOneWidget);
      expect(find.textContaining('transport/error'), findsOneWidget);
      // 失败后条目仍然在，用户可重试。
      expect(find.text('目标条'), findsOneWidget);
    });

    testWidgets('注入的失败上报口返回 true 时页面不画失败块', (
      WidgetTester tester,
    ) async {
      final _FakeSource source = _FakeSource(
        indexes: <MarketIndexSummary>[_index()],
        result: _listing(<MarketListingEntry>[_entry()]),
      );
      final List<MarketInstallFailure> reported = <MarketInstallFailure>[];
      await tester.pumpWidget(_host(PluginMarketPage(
        source: source,
        actions: PluginMarketActions(
          install: (MarketInstallRequest request) async =>
              throw StateError('boom'),
          onInstallFailed: (String name, MarketInstallFailure failure) {
            reported.add(failure);
            return true;
          },
        ),
        dateFormatter: _fixedDate,
        showHeader: false,
      )));
      await tester.pumpAndSettle();

      await tester.tap(find.text('安装'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('安装').last);
      await tester.pumpAndSettle();

      expect(reported.length, 1);
      expect(reported.first.message, isNotNull);
      expect(find.text('插件安装失败'), findsNothing);
    });

    testWidgets('不兼容且无豁免：安装按钮禁用并给出提示', (WidgetTester tester) async {
      final _FakeSource source = _FakeSource(
        indexes: <MarketIndexSummary>[_index()],
        result: _listing(<MarketListingEntry>[
          _entry(
            versions: <MarketListingVersion>[_version('2.4.0', compatible: false)],
          ),
        ]),
      );
      await tester.pumpWidget(_host(PluginMarketPage(
        source: source,
        actions: const PluginMarketActions(install: _noInstall),
        dateFormatter: _fixedDate,
        showHeader: false,
      )));
      await tester.pumpAndSettle();

      expect(find.text('安装'), findsOneWidget);
      // 点击不触发确认框（按钮被 blocked 挡住）。
      await tester.tap(find.text('安装'));
      await tester.pumpAndSettle();
      expect(find.text('安装「目标条」？'), findsNothing);
    });

    testWidgets('列表读取失败：失败条 + 重试重新读同一页', (WidgetTester tester) async {
      final _FakeSource source = _FakeSource(
        indexes: <MarketIndexSummary>[_index()],
      );
      await tester.pumpWidget(_host(PluginMarketPage(
        source: source,
        actions: const PluginMarketActions(install: _noInstall),
        dateFormatter: _fixedDate,
        showHeader: false,
      )));
      await tester.pumpAndSettle();

      expect(find.text('无法读取此索引'), findsOneWidget);
      final int before = source.searchCalls.length;
      await tester.tap(find.text('重试'));
      await tester.pumpAndSettle();
      expect(source.searchCalls.length, before + 1);
    });

    testWidgets('「显示更多」按 nextOffset 翻页并追加条目', (WidgetTester tester) async {
      final _FakeSource source = _FakeSource(
        indexes: <MarketIndexSummary>[_index()],
        pages: <MarketPageResult>[
          // 首页必须装满一页（原版 PAGE_SIZE=50）才会出现「显示更多」：
          // load() 会一直补到 count 条为止。
          MarketPageResult.success(_listing(
            <MarketListingEntry>[
              for (int i = 0; i < 50; i++)
                _entry(name: 'pkg-$i', title: '插件$i'),
            ],
            total: 51,
            nextOffset: 50,
          )),
          MarketPageResult.success(_listing(
            <MarketListingEntry>[
              _entry(name: '@deepseek-ai/dsh-client-ui-skill', title: '技能'),
            ],
            fetchedAt: 1700000000000,
            total: 51,
          )),
        ],
      );
      await tester.pumpWidget(_host(PluginMarketPage(
        source: source,
        actions: const PluginMarketActions(install: _noInstall),
        dateFormatter: _fixedDate,
        showHeader: false,
      )));
      await tester.pumpAndSettle();

      expect(find.text('插件0'), findsOneWidget);
      expect(find.text('显示更多'), findsOneWidget);

      // 51 条时「显示更多」在列表底部，先滚到可见再点。
      await tester.ensureVisible(find.text('显示更多'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('显示更多'));
      await tester.pumpAndSettle();

      expect(find.text('技能'), findsOneWidget);
      expect(find.text('插件0'), findsOneWidget);
      expect(find.text('显示更多'), findsNothing);
      // 第二页带的是首页的 fetchedAt 与 offset=50。
      expect(source.searchCalls.last.offset, 50);
      expect(source.searchCalls.last.fetchedAt, 1700000000000);
    });
  });

  group('索引源管理', () {
    testWidgets('空索引源时「添加索引源」打开对话框并可添加', (
      WidgetTester tester,
    ) async {
      final _FakeSource source = _FakeSource();
      await tester.pumpWidget(_host(PluginMarketPage(
        source: source,
        actions: const PluginMarketActions(install: _noInstall),
        dateFormatter: _fixedDate,
        showHeader: false,
      )));
      await tester.pumpAndSettle();

      await tester.tap(find.text('添加索引源'));
      await tester.pumpAndSettle();

      expect(find.text('索引源'), findsOneWidget);
      expect(find.text('插件索引以一个索引文件的 URL 提供，「发现」从这里列出的索引浏览插件'),
          findsOneWidget);
      expect(find.text('索引由第三方提供。只添加你信任的来源：其中的插件安装后以你的权限运行'),
          findsOneWidget);

      await tester.enterText(find.byType(TextField).last, 'https://example.com/b.json');
      await tester.pumpAndSettle();
      await tester.tap(find.text('添加'));
      await tester.pumpAndSettle();

      expect(source.savedSources.length, 1);
      expect(source.savedSources.first,
          <String>['https://example.com/b.json']);
    });

    testWidgets('内置索引源列表显示标题与 URL，并可移除', (WidgetTester tester) async {
      final _FakeSource source = _FakeSource(
        indexes: <MarketIndexSummary>[
          _index(),
          const MarketIndexSummary(url: 'https://other.example.com/i.json'),
        ],
      );
      await tester.pumpWidget(_host(PluginMarketPage(
        source: source,
        actions: const PluginMarketActions(install: _noInstall),
        dateFormatter: _fixedDate,
        showHeader: false,
      )));
      await tester.pumpAndSettle();
      expect(find.text('示例索引'), findsOneWidget);

      // 「管理索引源…」在索引源菜单的尾部动作行里（原版 Menu footer）。
      await tester.tap(find.text('示例索引'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('管理索引源…'));
      await tester.pumpAndSettle();

      expect(find.text('https://other.example.com/i.json'), findsOneWidget);

      await tester.tap(find.byTooltip('移除 https://other.example.com/i.json'));
      await tester.pumpAndSettle();

      expect(source.savedSources.last, <String>['https://example.com/index.json']);
    });
  });

  group('安装失败详情模型', () {
    test('有消息就用消息，没有就用通用文案', () {
      expect(
        const MarketInstallFailure(message: 'network down').text,
        'network down',
      );
      expect(
        const MarketInstallFailure().text,
        '安装命令失败，原因见安装详情',
      );
    });
  });

}

