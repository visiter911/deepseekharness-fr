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
  Future<List<MarketIndexSummary>> listIndexes({
    MarketCancelToken? cancelToken,
  }) async {
    final List<String> urls = await store.read();
    return <MarketIndexSummary>[
      for (final String url in urls) MarketIndexSummary(url: url),
    ];
  }

  @override
  Future<MarketPageResult> search(
    MarketPageRequest request, {
    MarketCancelToken? cancelToken,
  }) async {
    if (cancelToken != null && cancelToken.isCancelled) {
      throw const MarketSourceCancelled();
    }
    MarketIndexRead read;
    try {
      read = await readMarketIndex(request.url, cancelToken: cancelToken);
    } on MarketCancelled {
      // 网络层取消 -> 翻成市场层的取消异常，控制器据此静默退出。
      throw const MarketSourceCancelled();
    }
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
  ///
  /// **防御式读取**：这些是公开的 static 方法，不能假设入参一定已过
  /// `parseMarketIndex`（未来放宽字段、或新调用方直接喂原始 JSON 都会打破）。
  /// 缺字段走默认、形状不对就跳过，绝不抛 `TypeError`。
  static MarketListingEntry marketEntryOf(
    Map<String, Object?> plugin, {
    String? currentDshVersion,
  }) {
    final Map<String, Object?> meta = _mapOrEmpty(plugin['metadata']);
    final List<Map<String, Object?>> versions = <Map<String, Object?>>[
      for (final Object? v in _listOrEmpty(plugin['versions']))
        if (v is Map) Map<String, Object?>.from(v),
    ];
    return MarketListingEntry(
      name: _stringOf(plugin['name']) ?? '',
      title: plugin['title'],
      description: plugin['description'],
      icon: _stringOf(plugin['icon']),
      author: _stringOf(plugin['author']),
      homepage: _stringOf(plugin['homepage']),
      // URL 缺失的 repository 当作「没有仓库」：url 是承重字段，没有它无法指路。
      repository: _repositoryOf(plugin['repository']),
      metadata: MarketPluginMetadata(
        category: _stringOf(meta['category']),
        keywords: _stringListOf(meta['keywords']),
        labels: _stringListOf(meta['labels']),
      ),
      versions: <MarketListingVersion>[
        for (final Map<String, Object?> v in versions)
          marketVersionOf(
            v,
            pluginName: _stringOf(plugin['name']) ?? '',
            currentDshVersion: currentDshVersion,
          ),
      ],
      defaultVersion:
          versions.isEmpty ? null : _stringOf(versions.first['version']),
    );
  }

  /// 版本：npm 来源拼 `name@version`，git 来源拼 `git+url#commit`（index.ts:322-334）。
  /// [pluginName] 是该版本所属插件名：npm 的 install spec 必须是 `name@version`，
  /// 写死空串会得到 `'@1.2.3'`（展示/复制安装命令全都错）。
  ///
  /// [currentDshVersion] 是当前 dsh 版本；给了就按 `engines.dsh` 判兼容，
  /// 没给（null）则视为「无从判断」，保持 compatible（不谎报不兼容）。
  static MarketListingVersion marketVersionOf(
    Map<String, Object?> version, {
    String pluginName = '',
    String? currentDshVersion,
  }) {
    final Map<String, Object?> source = _mapOrEmpty(version['source']);
    final String name = pluginName;
    final String ver = _stringOf(version['version']) ?? '';
    final Map<String, Object?> engines = _mapOrEmpty(version['engines']);
    final String? dshRange = _stringOf(engines['dsh']);
    final bool git = source['type'] != 'npm';
    return MarketListingVersion(
      version: ver,
      publishTimestamp: _intOf(version['publishTimestamp']),
      source: git
          ? MarketSource.git(
              url: _stringOf(source['url']) ?? '',
              commit: _stringOf(source['commit']) ?? '',
              path: _stringOf(source['path']),
            )
          : MarketSource.npm(_stringOf(source['registry'])),
      install: git
          ? MarketInstallTarget(
              spec: 'git+${_stringOf(source['url']) ?? ''}'
                  '#${_stringOf(source['commit']) ?? ''}'
                  '${_stringOf(source['path']) == null ? '' : '&path:/${_stringOf(source['path'])}'}',
            )
          : MarketInstallTarget(
              spec: name.isEmpty ? '@$ver' : '$name@$ver',
              registry: _stringOf(source['registry']),
            ),
      compatibility: marketCompatibilityOf(
        engines: dshRange,
        currentDshVersion: currentDshVersion,
      ),
    );
  }

  /// 按 `engines.dsh` 判断该插件是否能在当前 dsh 上跑。
  ///
  /// 支持常见范围写法（与 npm semver 的最小子集一致）：
  ///   * `>=x.y.z` / `>x.y.z` / `<=x.y.z` / `<x.y.z` / `=x.y.z`；
  ///   * `^x` / `^x.y` / `^x.y.z`（允许不写小数点后的段）；
  ///   * `~x.y.z`；
  ///   * `*` / `x` / 空串 → 任意版本；
  ///   * `a || b`（任一满足）、余下空格分隔的项按**全部满足**（AND）。
  ///
  /// 判断不了（当前版本缺失、或范围写法不认识）一律返回 compatible ——
  /// 「不知道」不该谎报成不兼容，否则会把能用的插件挡在门外。
  static MarketCompatibility marketCompatibilityOf({
    required String? engines,
    required String? currentDshVersion,
  }) {
    final String? range = engines?.trim();
    final String? current = currentDshVersion?.trim();
    if (range == null || range.isEmpty) return const MarketCompatibility.compatible();
    if (current == null || current.isEmpty) {
      return const MarketCompatibility.compatible();
    }
    final List<int>? own = _parseSemverCore(current);
    if (own == null) return const MarketCompatibility.compatible();
    for (final String alternative in range.split('||')) {
      final List<String> terms = alternative
          .trim()
          .split(RegExp(r'\s+'))
          .where((String t) => t.isNotEmpty)
          .toList(growable: false);
      if (terms.isEmpty) continue;
      var allMatch = true;
      for (final String term in terms) {
        final bool? ok = _satisfiesTerm(term, own);
        if (ok == null) {
          // 写法不认识：整条范围作废，按「不知道」处理。
          allMatch = true;
          break;
        }
        if (!ok) {
          allMatch = false;
          break;
        }
      }
      if (allMatch) return const MarketCompatibility.compatible();
    }
    return MarketCompatibility.incompatible(
      runtimeVersion: current,
      requirements: <String, String>{'dsh': range},
      exempted: false,
    );
  }
}



/// repository：只有 url 是字符串时才成立（directory 可缺）。
MarketRepository? _repositoryOf(Object? raw) {
  if (raw is! Map) return null;
  final String? url = _stringOf(raw['url']);
  if (url == null) return null;
  return MarketRepository(url: url, directory: _stringOf(raw['directory']));
}

/// 字符串数组：非字符串项直接丢弃（不 cast，避免 TypeError）。
List<String> _stringListOf(Object? raw) {
  if (raw is! List) return const <String>[];
  final List<String> out = <String>[];
  for (final Object? v in raw) {
    if (v is String) out.add(v);
  }
  return out;
}

/// 防御式读取：只在形状对时返回，否则 null。
String? _stringOf(Object? v) {
  if (v is String) return v;
  return null;
}

int _intOf(Object? v) {
  if (v is int) return v;
  // JSON 里可能是 double（某些序列化端会把整数写成 1.0），取其整数部分。
  if (v is num && v.isFinite) return v.toInt();
  return 0;
}

Map<String, Object?> _mapOrEmpty(Object? v) {
  if (v is Map) return Map<String, Object?>.from(v);
  return const <String, Object?>{};
}

List<Object?> _listOrEmpty(Object? v) {
  if (v is List) return v;
  return const <Object?>[];
}

/// 解析 `x.y.z`（缺的段按 0 补；每段必须能用 BigInt 解析，避免 int 溢出）。
List<int>? _parseSemverCore(String text) {
  final String core = text.split('+').first.split('-').first.trim();
  final List<String> parts = core.split('.');
  if (parts.isEmpty || parts.length > 3) return null;
  final List<int> out = <int>[];
  for (final String p in parts) {
    if (p.isEmpty || !RegExp(r'^\d+$').hasMatch(p)) return null;
    final BigInt big = BigInt.parse(p);
    if (big > BigInt.from(9007199254740991)) return null;
    out.add(big.toInt());
  }
  while (out.length < 3) {
    out.add(0);
  }
  return out;
}

int _compareCore(List<int> a, List<int> b) {
  for (var i = 0; i < 3; i++) {
    final int c = a[i].compareTo(b[i]);
    if (c != 0) return c;
  }
  return 0;
}

/// 单个 range 项是否被 [own] 满足；返回 null 表示写法不认识。
bool? _satisfiesTerm(String term, List<int> own) {
  final String t = term.trim();
  if (t.isEmpty) return null;
  if (t == '*' || t == 'x' || t == 'X') return true;
  if (t.startsWith('^')) {
    final List<int>? v = _parseSemverCore(t.substring(1));
    if (v == null) return null;
    if (_compareCore(own, v) < 0) return false;
    // ^x.y.z：不跨主版本（x=0 时不跨次版本，与 npm 语义一致）。
    if (v[0] == 0) {
      if (v[1] == 0) return own[2] == v[2] && own[0] == 0 && own[1] == 0;
      return own[0] == 0 && own[1] == v[1];
    }
    return own[0] == v[0];
  }
  if (t.startsWith('~')) {
    final List<int>? v = _parseSemverCore(t.substring(1));
    if (v == null) return null;
    return _compareCore(own, v) >= 0 && own[0] == v[0] && own[1] == v[1];
  }
  for (final String op in const <String>['>=', '<=', '>', '<', '=']) {
    if (t.startsWith(op)) {
      final List<int>? v = _parseSemverCore(t.substring(op.length));
      if (v == null) return null;
      final int c = _compareCore(own, v);
      return switch (op) {
        '>=' => c >= 0,
        '<=' => c <= 0,
        '>' => c > 0,
        '<' => c < 0,
        _ => c == 0,
      };
    }
  }
  // 裸版本号（`1.2.3`）按精确匹配。
  final List<int>? exact = _parseSemverCore(t);
  if (exact == null) return null;
  return _compareCore(own, exact) == 0;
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