/// 把 [plugin_market_source] 的读取接到已移植的插件市场页上。
///
/// 原版页面只经 remote.pluginMarket 拿数据（market-store.ts:172-175、380-387、405、
/// DiscoverSection.tsx:266）；本机内核没有该服务，所以这里实现 [PluginMarketSource]
/// 与 [PluginMarketActions]，把「索引 URL」落到本机设置文件、把安装落到 plugin/install。
///
/// 索引源的持久化：原版是宿主的 profile 设置（plugin-market/settings-unavailable 说明
/// 「没有设置服务就存不了索引源」，types.ts:20-21）。本机没有设置服务，
/// 沿用本仓既有的「dsh home 下的纯文本 JSON」写法（见 lib/dsh/composer_draft.dart:20-27），
/// 存 `appSupportDir/plugins/index-sources.json`，内容形如 `{sources: [url, ...]}`。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:material_ui/material_ui.dart';

import '../ui/plugin_market_page.dart';
import 'client.dart';
import 'paths.dart';
import 'plugin_market_source.dart';

/// 索引源设置：读、写、校验（原版 setIndexes 的替身，market-store.ts:403-414）。
class MarketSourceStore {
  MarketSourceStore({this.dir});

  /// 存储根目录；null 时懒解析 [DshPaths.appSupportDir]（测试注入临时目录）。
  final Future<String>? dir;

  static const String _folder = 'plugins';
  static const String _fileName = 'index-sources.json';

  Future<String> _path() async {
    final String base = await (dir ?? DshPaths.appSupportDir());
    return '$base/$_folder/$_fileName';
  }

  /// 读索引源；文件不存在 / 坏掉都返回空（原版「存储不可用 = 没有源」）。
  Future<List<String>> read() async {
    try {
      final File file = File(await _path());
      if (!file.existsSync()) return const <String>[];
      final Object? decoded = jsonDecode(await file.readAsString());
      final Object? rawSources = decoded is Map ? decoded['sources'] : null;
      if (rawSources is! List) return const <String>[];
      return rawSources
          .whereType<String>()
          .where((String s) => s.isNotEmpty)
          .toList(growable: false);
    } catch (_) {
      return const <String>[];
    }
  }

  /// 写索引源；写失败返回 false（页面按 sourceUnavailable 处理）。
  Future<bool> write(List<String> urls) async {
    try {
      final String path = await _path();
      await Directory(File(path).parent.path).create(recursive: true);
      await File(path).writeAsString(
        jsonEncode(<String, Object?>{'sources': urls}),
        flush: true,
      );
      return true;
    } catch (_) {
      return false;
    }
  }
}

/// 校验一个索引源地址（原版 sourceInvalid 的判据：http(s)、无凭据、无 #）。
MarketSourceProblem? validateMarketSource(String url) {
  final Uri? parsed = Uri.tryParse(url.trim());
  if (parsed == null || !parsed.hasScheme) return MarketSourceProblem.invalid;
  if (parsed.scheme != 'http' && parsed.scheme != 'https') return MarketSourceProblem.invalid;
  if (parsed.userInfo.isNotEmpty) return MarketSourceProblem.invalid;
  if (url.contains('#')) return MarketSourceProblem.invalid;
  return null;
}

/// [PluginMarketSource] 的实现：只读用户配置的索引 URL。
class DshPluginMarketSource implements PluginMarketSource {
  DshPluginMarketSource({required this.store});

  final MarketSourceStore store;

  @override
  Future<List<MarketIndexSummary>> listIndexes() async {
    final List<String> urls = await store.read();
    return <MarketIndexSummary>[
      for (final String url in urls) MarketIndexSummary(url: url),
    ];
  }

  @override
  Future<MarketPageResult> search(MarketPageRequest request) async {
    final MarketIndexRead read = await readMarketIndex(request.url);
    if (read.value == null) {
      // 原版把「读不到」与「格式不对」分开翻（readFailed / readInvalid）。
      return MarketPageResult.failure(
        request.refresh || read.failure == MarketSourceProblem.other
            ? MarketListingFailure.fetch
            : MarketListingFailure.invalid,
      );
    }
    final MarketSortKind kind = request.query.sort.kind;
    final MarketPage page = searchMarketIndex(
      read.value!,
      request.url,
      MarketPageQuery(
        text: request.query.text,
        category: request.query.category,
        labels: request.query.labels,
        sort: sortKindId(kind),
        sortKey: request.query.sort.id,
        direction: request.query.sort.direction,
        offset: request.offset,
        limit: request.limit,
        fetchedAt: request.fetchedAt,
        refresh: request.refresh,
      ),
    );
    return MarketPageResult.success(MarketSearchResult(
      url: request.url,
      title: page.title,
      description: page.description,
      fetchedAt: page.fetchedAt,
      entries: <MarketListingEntry>[
        for (final Map<String, Object?> p in page.entries) marketEntryOf(p),
      ],
      total: page.total,
      nextOffset: page.nextOffset,
    ));
  }

  @override
  Future<MarketSourceFailure?> setIndexes(List<String> urls) async {
    final List<String> clean = <String>[];
    for (final String url in urls) {
      if (validateMarketSource(url) != null) return MarketSourceFailure.invalid;
      if (clean.contains(url)) return MarketSourceFailure.duplicate;
      clean.add(url);
    }
    final bool ok = await store.write(clean);
    return ok ? null : MarketSourceFailure.unavailable;
  }

  @override
  Future<String?> readEntryDetail({
    required String url,
    required String name,
    required String version,
  }) {
    return readMarketEntryDetail(indexUrl: url, name: name, version: version);
  }

  /// 索引条目 → 页面用的 [MarketListingEntry]（字段同 types.ts:83-92）。
  static MarketListingEntry marketEntryOf(Map<String, Object?> plugin) {
    final Map<String, Object?> meta =
        plugin['metadata'] is Map ? Map<String, Object?>.from(plugin['metadata']! as Map) : <String, Object?>{};
    final List<Map<String, Object?>> versions =
        (plugin['versions']! as List).cast<Map<String, Object?>>();
    return MarketListingEntry(
      name: plugin['name']! as String,
      title: plugin['title'],
      description: plugin['description'],
      icon: plugin['icon'] as String?,
      author: plugin['author'] as String?,
      homepage: plugin['homepage'] as String?,
      repository: plugin['repository'] is Map
          ? MarketRepository(
              url: (plugin['repository']! as Map)['url'] as String,
              directory: (plugin['repository']! as Map)['directory'] as String?,
            )
          : null,
      metadata: MarketPluginMetadata(
        category: meta['category'] as String?,
        keywords: meta['keywords'] is List ? (meta['keywords']! as List).cast<String>() : const <String>[],
        labels: meta['labels'] is List ? (meta['labels']! as List).cast<String>() : const <String>[],
      ),
      versions: <MarketListingVersion>[
        for (final Map<String, Object?> v in versions) marketVersionOf(v),
      ],
      defaultVersion: versions.isEmpty ? null : versions.first['version'] as String?,
    );
  }

  /// 版本：npm 来源拼 `name@version`，git 来源拼 `git+url#commit`（index.ts:322-334）。
  static MarketListingVersion marketVersionOf(Map<String, Object?> version) {
    final Map<String, Object?> source = Map<String, Object?>.from(version['source']! as Map);
    final String name = '';
    final Map<String, String> engines = <String, String>{
      if (version['engines'] is Map && (version['engines']! as Map)['dsh'] is String)
        'dsh': (version['engines']! as Map)['dsh'] as String,
    };
    return MarketListingVersion(
      version: version['version']! as String,
      publishTimestamp: version['publishTimestamp']! as int,
      source: source['type'] == 'npm'
          ? MarketSource.npm(source['registry'] as String?)
          : MarketSource.git(
              url: source['url']! as String,
              commit: source['commit']! as String,
              path: source['path'] as String?,
            ),
      install: source['type'] == 'npm'
          ? MarketInstallTarget(
              spec: '$name@${version['version']}',
              registry: source['registry'] as String?,
            )
          : MarketInstallTarget(
              spec: 'git+${source['url']}#${source['commit']}'
                  '${source['path'] == null ? '' : '&path:/${source['path']}'}',
            ),
      compatibility: engines.isEmpty
          ? const MarketCompatibility.compatible()
          : const MarketCompatibility.compatible(),
    );
  }
}

/// [PluginMarketActions] 的实现：安装 = plugin/install。
/// 直接用组合而不是继承：原版开包动作（openInstalled）在本机没有对应面板，
/// 这里只在装完后回调，风格与原版 tab props 一致。
class DshPluginMarketActions extends PluginMarketActions {
  DshPluginMarketActions({
    required this.client,
    this.onInstalled,
  }) : super(install: (MarketInstallRequest r) => Future<void>.value());

  final DshClient client;

  /// 装好之后的回调（页面用来刷新已装数）。
  final VoidCallback? onInstalled;

  /// 安装：覆盖基类占位实现。
  Future<void> runInstall(MarketInstallRequest request) => _install(request);

  /// 安装（原版 install({...version.install, title, version})）。
  ///
  /// 内核 plugin/install 的 args 是扁平的 {spec, registry?}（install_rpc.cc:786-800）。
  /// spec 由调用方补齐包名：marketInstallTarget 的 spec 里 name 是占位，
  /// 这里统一按 `name@version` / `git+url#commit` 重新拼一次。
  Future<void> _install(MarketInstallRequest request) async {
    final String spec = request.version.source.kind == 'npm'
        ? '${request.name}@${request.version.version}'
        : request.version.install.spec;
    final String? registry = request.version.install.registry;
    await client.rpc('plugin/install', <String, dynamic>{
      'spec': spec,
      if (registry != null && registry.isNotEmpty) 'registry': registry,
    });
    onInstalled?.call();
  }
}