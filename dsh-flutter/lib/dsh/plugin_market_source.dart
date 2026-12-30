/// 插件市场的浏览器侧数据源：索引文档的校验、分页查询、条目详细介绍。
///
/// 原版依据（路径相对 node_modules/@deepseek-ai/）：
///   * 页面拿数据只经 remote.pluginMarket（listIndexes / search / setIndexes / readEntryDetail）——
///     dsh-client-ui-plugin-market/src/client/market-store.ts:172-175、380-387、405、
///     dsh-client-ui-plugin-market/src/client/DiscoverSection.tsx:266。
///   * search 的参数形状：text/category/labels 只在非空时出现，sort/offset/limit 恒在，
///     fetchedAt 可选、refresh 为真才带 —— market-store.ts:380-387。
///   * 索引文档格式 1 的校验规则（format 1 / title 必填且带 en / plugins 非空且名字合法 /
///     版本别重复、按 SemVer 降序 / 来源只有 npm 与 git / git commit 40 位小写 /
///     engines.dsh 不能是 workspace: / 图标可以是 data: 内联或包内相对路径）——
///     dsh-plugin-market-index/src/index.ts:303-320 与 34-209。
///   * 详细介绍正文与图片解析 —— dsh-plugin-detail/src/document.ts:16-140。
///
/// 本机内核没有 plugin-market-index 服务（dsh-core-cpp 全树 `pluginMarket` 0 命中），
/// 所以这里把原版宿主做的事**按原版规则**在客户端补齐：只读用户自己配置的索引 URL，
/// 不内置任何索引地址、不扫本地插件目录。网络用 dart:io 的 HttpClient（不经任何代理）。
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data' show BytesBuilder;

import 'package:flutter/foundation.dart';

/// 索引源保存失败的种类（market-store.ts:14-17 的 SourceFailure）。
enum MarketSourceProblem { invalid, duplicate, unavailable, other }

/// 索引文档里一处不合规（对应原版 MarketIndexError 的 path + reason）。
class MarketIndexViolation implements Exception {
  const MarketIndexViolation(this.path, this.reason);

  final String path;
  final String reason;

  @override
  String toString() => '$path $reason';
}

/// 内置图标的最大解码字节数（index.ts:42 的 MAX_INLINE_ICON_BYTES）。
const int kMaxInlineIconBytes = 32 * 1024;

/// 发布时间的上限（index.ts:43 的 MAX_PUBLISH_TIMESTAMP）。
const int kMaxPublishTimestamp = 100000000000;

final RegExp _packageName = RegExp(r'^(?:@[a-z0-9][a-z0-9._~-]*/)?[a-z0-9][a-z0-9._~-]*$');
final RegExp _commit = RegExp(r'^[0-9a-f]{40}$');
final RegExp _pathSegment = RegExp(r'^[A-Za-z0-9._@+-]+$');
final RegExp _dataIcon =
    RegExp(r'^data:(?:image/svg\+xml|image/png|image/jpeg|image/webp);base64,([A-Za-z0-9+/]*={0,2})$');
final RegExp _base64Payload = RegExp(r'^(?:[A-Za-z0-9+/]{4})*(?:[A-Za-z0-9+/]{2}==|[A-Za-z0-9+/]{3}=)?$');
final RegExp _semver = RegExp(
  r'^(?:0|[1-9]\d*)\.(?:0|[1-9]\d*)\.(?:0|[1-9]\d*)'
  r'(?:-(?:0|[1-9]\d*|\d*[a-zA-Z-][0-9a-zA-Z-]*)(?:\.(?:0|[1-9]\d*|\d*[a-zA-Z-][0-9a-zA-Z-]*))*)?'
  r'(?:\+[0-9a-zA-Z-]+(?:\.[0-9a-zA-Z-]+)*)?$',
);

/// 局部化文本：字符串，或「所有键都是语言 id 且含 en」的对象（index.ts:65-75）。
Object? _localizedText(Object? value, String path) {
  if (value is String) {
    if (value.trim().isEmpty) throw MarketIndexViolation(path, 'must be a string with a non-whitespace character');
    return value;
  }
  if (value is Map) {
    final Map<String, String> out = <String, String>{};
    for (final MapEntry<dynamic, dynamic> e in value.entries) {
      final String key = e.key.toString();
      if (!RegExp(r'^[a-z]{2,8}(?:-[a-z0-9]{1,8})*$').hasMatch(key)) {
        throw MarketIndexViolation('$path.$key', 'must be keyed by a lowercase language id');
      }
      if (e.value is! String || (e.value as String).trim().isEmpty) {
        throw MarketIndexViolation('$path.$key', 'must be a string with a non-whitespace character');
      }
      out[key] = e.value as String;
    }
    if (!out.containsKey('en')) throw MarketIndexViolation(path, 'must contain en');
    return out;
  }
  throw MarketIndexViolation(path, 'must be a string or an object of language texts');
}

/// 取本地化文本的当前语言值（zh → en 兜底）。
String resolveLocalizedText(Object? value, {String language = 'zh'}) {
  if (value is String) return value;
  if (value is Map<String, String>) {
    final String? exact = value[language];
    if (exact != null && exact.isNotEmpty) return exact;
    String? prefix;
    for (final String k in value.keys) {
      if (k.startsWith('$language-')) {
        prefix = value[k];
        break;
      }
    }
    if (prefix != null && prefix.isNotEmpty) return prefix;
    final String? en = value['en'];
    if (en != null && en.isNotEmpty) return en;
    final String? first = value.values.isEmpty ? null : value.values.first;
    return first ?? '';
  }
  return '';
}

/// http(s) 绝对地址，无凭据、无 query 或 fragment（index.ts:146-159 的 httpUrl）。
String _httpUrl(Object? value, String path, {List<String> protocols = const <String>['https:', 'http:']}) {
  if (value is! String || value.trim().isEmpty) throw MarketIndexViolation(path, 'must be a string with a non-whitespace character');
  final Uri? url = Uri.tryParse(value);
  if (url == null || !url.hasScheme) throw MarketIndexViolation(path, 'must be an absolute URL');
  // Uri.scheme 不带冒号，原版比较的是 URL.protocol（带冒号）。
  if (!protocols.contains('${url.scheme}:')) throw MarketIndexViolation(path, 'must use ${protocols.join(' or ')}');
  if (url.userInfo.isNotEmpty) throw MarketIndexViolation(path, 'must not contain credentials');
  if (url.hasQuery || value.contains('#')) throw MarketIndexViolation(path, 'must not contain a query or fragment');
  return value;
}

/// 包内相对目录（index.ts:178-185 的 packagePath）。
String _packagePath(Object? value, String path) {
  if (value is! String || value.trim().isEmpty) throw MarketIndexViolation(path, 'must be a string with a non-whitespace character');
  final List<String> segments = value.split('/');
  for (final String s in segments) {
    if (s == '.' || s == '..' || !_pathSegment.hasMatch(s)) {
      throw MarketIndexViolation(path, 'must be a relative directory of letters, digits, and ._@+- segments without . or ..');
    }
  }
  return value;
}

/// 一个版本的来源（index.ts:194-209）。
Map<String, Object?> _source(Object? value, String path) {
  if (value is! Map) throw MarketIndexViolation(path, 'must be an object');
  switch (value['type']) {
    case 'npm':
      final Object? registry = value['registry'];
      return <String, Object?>{
        'type': 'npm',
        if (registry != null) 'registry': _httpUrl(registry, '$path.registry'),
      };
    case 'git':
      final Object? commit = value['commit'];
      if (commit is! String || !_commit.hasMatch(commit)) {
        throw MarketIndexViolation('$path.commit', 'must be a lowercase 40-hex-digit commit SHA');
      }
      final String url = _httpUrl(value['url'], '$path.url', protocols: const <String>['https:']);
      final Uri parsed = Uri.parse(url);
      if (!RegExp(r'^(?:/[^/]+){2,}$').hasMatch(parsed.path)) {
        throw MarketIndexViolation('$path.url', 'must name a repository with at least two path segments');
      }
      final Object? dir = value['path'];
      return <String, Object?>{
        'type': 'git',
        'url': url,
        'commit': commit,
        if (dir != null) 'path': _packagePath(dir, '$path.path'),
      };
    default:
      throw MarketIndexViolation('$path.type', 'must be "npm" or "git"');
  }
}

/// 一个版本（index.ts:243-256）。
Map<String, Object?> _marketVersion(Object? value, String path) {
  if (value is! Map) throw MarketIndexViolation(path, 'must be an object');
  final Object? version = value['version'];
  if (version is! String || !_semver.hasMatch(version)) {
    throw MarketIndexViolation('$path.version', 'must be an exact SemVer version');
  }
  final Object? ts = value['publishTimestamp'];
  if (ts is! int || ts < 0 || ts >= kMaxPublishTimestamp) {
    throw MarketIndexViolation('$path.publishTimestamp', 'must be an integer number of Unix seconds in [0, 10^11)');
  }
  final Object? engines = value['engines'];
  final Map<String, Object?> enginesOut = <String, Object?>{};
  if (engines != null) {
    if (engines is! Map) throw MarketIndexViolation('$path.engines', 'must be an object');
    final Object? dsh = engines['dsh'];
    if (dsh != null) {
      if (dsh is! String || dsh.trim().isEmpty) throw MarketIndexViolation('$path.engines.dsh', 'must be a string with a non-whitespace character');
      if (dsh.startsWith('workspace:')) throw MarketIndexViolation('$path.engines.dsh', 'must not be a workspace: range');
      enginesOut['dsh'] = dsh;
    }
  }
  return <String, Object?>{
    'version': version,
    'publishTimestamp': ts,
    'source': _source(value['source'], '$path.source'),
    if (enginesOut.isNotEmpty) 'engines': enginesOut,
  };
}

/// 版本的 SemVer 比较键：主.次.修 + 预发布（无预发布者更大）。
///
/// 原版用 semver.rcompare 排版本（index.ts:268）；本包只依赖 dart:core，
/// 这里实现同一比较（预发布按点分标识逐段比，纯数字按数值比）。
({List<int> core, List<String> pre}) _semverParts(String version) {
  final String withoutBuild = version.split('+').first;
  final int dash = withoutBuild.indexOf('-');
  final String core = dash < 0 ? withoutBuild : withoutBuild.substring(0, dash);
  final String pre = dash < 0 ? '' : withoutBuild.substring(dash + 1);
  // **不能用 int.parse**：`_semver` 正则允许任意位数的数字（如
  // `99999999999999999999.0.0`），`int.parse` 会抛 FormatException 并绕过
  // `readMarketIndex` 的 `on MarketIndexViolation`，整份索引读取以未处理异常结束。
  // 这里用 BigInt 解析、按 2^53 上限夹住；缺段按 0 补；解析不了按 0 处理，
  // 保证 compareSemver 是**全定义**的（只用于排序，不承担校验职责）。
  final List<int> parsed = <int>[];
  for (final String s in core.split('.').take(3)) {
    parsed.add(_safeSemverNumber(s));
  }
  while (parsed.length < 3) {
    parsed.add(0);
  }
  return (
    core: parsed,
    pre: pre.isEmpty ? const <String>[] : pre.split('.'),
  );
}

/// 一段 semver 数字的安全解析：非数字 / 溢出 int 都按 0（排序用，不抛）。
int _safeSemverNumber(String s) {
  final String trimmed = s.trim();
  if (trimmed.isEmpty || !RegExp(r'^\d+$').hasMatch(trimmed)) return 0;
  final BigInt v = BigInt.parse(trimmed);
  // BigInt.from 不是 const 构造，这里用局部值比较（每段调用一次，开销可忽略）。
  final BigInt maxSafe = BigInt.from(9007199254740991);
  if (v > maxSafe) return 9007199254740991;
  return v.toInt();
}

/// 比较两个精确版本：>0 表示 [a] 更高。
int compareSemver(String a, String b) {
  final ({List<int> core, List<String> pre}) x = _semverParts(a);
  final ({List<int> core, List<String> pre}) y = _semverParts(b);
  for (var i = 0; i < 3; i++) {
    final int c = x.core[i].compareTo(y.core[i]);
    if (c != 0) return c;
  }
  if (x.pre.isEmpty && y.pre.isEmpty) return 0;
  if (x.pre.isEmpty) return 1;
  if (y.pre.isEmpty) return -1;
  final int len = x.pre.length < y.pre.length ? x.pre.length : y.pre.length;
  for (var i = 0; i < len; i++) {
    final String p = x.pre[i];
    final String q = y.pre[i];
    final bool pNum = RegExp(r'^\d+$').hasMatch(p);
    final bool qNum = RegExp(r'^\d+$').hasMatch(q);
    if (pNum && qNum) {
      final int c = int.parse(p).compareTo(int.parse(q));
      if (c != 0) return c;
    } else if (pNum != qNum) {
      // 数字标识比字母标识低（SemVer 2.0.0 §11.4.3）。
      return pNum ? -1 : 1;
    } else {
      final int c = p.compareTo(q);
      if (c != 0) return c;
    }
  }
  return x.pre.length.compareTo(y.pre.length);
}

/// 图标：data: 内联或用索引地址解析的相对 URL（index.ts:222-241）。
String? _icon(Object? value, String path, Uri indexUrl) {
  if (value is! String || value.trim().isEmpty) throw MarketIndexViolation(path, 'must be a string with a non-whitespace character');
  if (value.startsWith('data:')) {
  final Match? m = _dataIcon.firstMatch(value);
  final String? payload = m?.group(1);
  if (payload == null || payload.isEmpty || !_base64Payload.hasMatch(payload)) {
    throw MarketIndexViolation(path, 'must be a base64 SVG, PNG, JPEG, or WebP data URL');
  }
  final int bytes = payload.length ~/ 4 * 3 - (payload.endsWith('==') ? 2 : payload.endsWith('=') ? 1 : 0);
  if (bytes > kMaxInlineIconBytes) throw MarketIndexViolation(path, 'must not exceed 32 KiB of decoded bytes');
  return value;
  }
  Uri resolved;
  try {
    resolved = indexUrl.resolve(value);
  } catch (_) {
    throw MarketIndexViolation(path, 'must be a URL reference');
  }
  // 相对引用必须落在 https 或索引自身的 origin 上（index.ts:239）。
  if (resolved.scheme != 'https' &&
      (resolved.origin.isEmpty || resolved.origin != indexUrl.origin)) {
    throw MarketIndexViolation(path, 'must resolve to https or the index origin');
  }
  return resolved.toString();
}

/// 一个插件（index.ts:271-292）。
Map<String, Object?> _plugin(Object? value, String path, Map<String, Object?> metadata, Uri indexUrl) {
  if (value is! Map) throw MarketIndexViolation(path, 'must be an object');
  final Object? name = value['name'];
  if (name is! String || name.length > 214 || !_packageName.hasMatch(name)) {
    throw MarketIndexViolation('$path.name', 'must be a valid npm package name');
  }
  final Object? versionsRaw = value['versions'];
  if (versionsRaw is! List || versionsRaw.isEmpty) throw MarketIndexViolation('$path.versions', 'must be a non-empty array');
  final Set<String> seen = <String>{};
  final List<Map<String, Object?>> versions = <Map<String, Object?>>[];
  for (var i = 0; i < versionsRaw.length; i++) {
    final Map<String, Object?> parsed = _marketVersion(versionsRaw[i], '$path.versions[$i]');
    final String v = parsed['version']! as String;
    if (!seen.add(v)) throw MarketIndexViolation('$path.versions[$i].version', 'duplicates $v');
    versions.add(parsed);
  }
  versions.sort((Map<String, Object?> a, Map<String, Object?> b) =>
      compareSemver(b['version']! as String, a['version']! as String));
  final Object? title = value['title'];
  final Object? description = value['description'];
  final Object? icon = value['icon'];
  final Object? author = value['author'];
  final Object? homepage = value['homepage'];
  final Object? repo = value['repository'];
  return <String, Object?>{
    'name': name,
    if (title != null) 'title': _localizedText(title, '$path.title'),
    if (description != null) 'description': _localizedText(description, '$path.description'),
    if (icon != null) 'icon': _icon(icon, '$path.icon', indexUrl),
    if (author is String && author.trim().isNotEmpty) 'author': author,
    if (homepage is String) 'homepage': homepage,
    if (repo is Map)
      'repository': <String, Object?>{
        'url': _httpUrl(repo['url'], '$path.repository.url'),
        if (repo['directory'] != null) 'directory': _packagePath(repo['directory'], '$path.repository.directory'),
      },

    'metadata': <String, Object?>{
      if (value['metadata'] is Map)
        'category': () {
          final Object? category = (value['metadata'] as Map)['category'];
          if (category is! String || category.isEmpty) return null;
          final Object? declared = metadata['categories'];
          if (declared is! Map || !declared.containsKey(category)) {
            throw MarketIndexViolation('$path.metadata.category', 'references undeclared id "$category"');
          }
          return category;
        }(),
      if (value['metadata'] is Map && (value['metadata'] as Map)['keywords'] is List)
        'keywords': ((value['metadata'] as Map)['keywords'] as List)
            .map((Object? e) => e is String ? e : throw MarketIndexViolation('$path.metadata.keywords', 'must be an array of strings'))
            .toList(growable: false),
      if (value['metadata'] is Map && (value['metadata'] as Map)['labels'] is List)
        'labels': () {
          final List<dynamic> raw = (value['metadata'] as Map)['labels'] as List;
          final List<String> ids = <String>[];
          for (final Object? label in raw) {
            if (label is! String || label.isEmpty) throw MarketIndexViolation('$path.metadata.labels', 'must be an array of strings');
            final Object? declared = metadata['labels'];
            if (declared is! Map || !declared.containsKey(label)) {
              throw MarketIndexViolation('$path.metadata.labels', 'references undeclared id "$label"');
            }
            ids.add(label);
          }
          if (ids.toSet().length != ids.length) throw MarketIndexViolation('$path.metadata.labels', 'must not repeat a label');
          return ids;
        }(),
    },
    // 版本按 SemVer 降序（index.ts:268）。
    'versions': versions,
  };
}

/// 校验一份格式 1 索引（index.ts:303-320）。
Map<String, Object?> parseMarketIndex(Object? value, String indexUrl) {
  final Uri? base = Uri.tryParse(indexUrl);
  if (base == null || !base.hasScheme) {
    throw MarketIndexViolation(r'$', 'index URL "$indexUrl" must be an absolute URL');
  }
  if (value is! Map) throw MarketIndexViolation(r'$', 'must be an object');
  if (value['format'] != 1) throw MarketIndexViolation(r'$.format', 'must be 1');
  final Object? pluginsRaw = value['plugins'];
  if (pluginsRaw is! List) throw MarketIndexViolation(r'$.plugins', 'must be an array');
  final Map<String, Object?> metadata = <String, Object?>{
    'categories': <String, Object?>{}, 'labels': <String, Object?>{}, 'sortKeys': <String, Object?>{},
  };
  final Map<String, Object?> metaIn = value['metadata'] is Map ? Map<String, dynamic>.from(value['metadata'] as Map) : <String, dynamic>{};
  for (final String group in <String>['categories', 'labels', 'sortKeys']) {
    final Object? raw = metaIn[group];
    if (raw == null) continue;
    if (raw is! Map) throw MarketIndexViolation(r'$.metadata.' + group, 'must be an object');
    final Map<String, Object?> entries = <String, Object?>{};
    for (final MapEntry<dynamic, dynamic> e in raw.entries) {
      final String id = e.key.toString();
      if (id.isEmpty) throw MarketIndexViolation(r'$.metadata.' + group, 'must not declare an empty id');
      final Map<dynamic, dynamic> member = e.value is Map ? e.value as Map : <dynamic, dynamic>{};
      final Map<String, Object?> decl = <String, Object?>{
        'title': _localizedText(
          member['title'],
          '\$.metadata.$group.$id.title',
        ),
      };
      if (group == 'sortKeys') {
        final Object? order = member['order'];
        if (order != 'asc' && order != 'desc') {
          throw MarketIndexViolation('\$.metadata.$group.$id.order', 'must be "asc" or "desc"');
        }
        decl['order'] = order as String;
      }
      entries[id] = decl;
    }
    metadata[group] = entries;
  }
  final Set<String> names = <String>{};
  final List<Map<String, Object?>> plugins = <Map<String, Object?>>[];
  for (var i = 0; i < pluginsRaw.length; i++) {
    final Map<String, Object?> parsed = _plugin(pluginsRaw[i], '\$.plugins[$i]', metadata, base);
    final String name = parsed['name']! as String;
    if (!names.add(name)) throw MarketIndexViolation('\$.plugins[$i].name', 'duplicates $name');
    plugins.add(parsed);
  }
  return <String, Object?>{
    'format': 1,
    'title': _localizedText(value['title'], r'$.title'),
    if (value['description'] != null) 'description': _localizedText(value['description'], r'$.description'),
    'metadata': metadata,
    'plugins': plugins,
  };
}

// ---------------------------------------------------------------------------
// 网络：索引文档与文件
// ---------------------------------------------------------------------------

/// 一次市场网络请求的取消令牌。
///
/// 取消语义（与 `CancelToken` 在其它 Dart 生态库里的约定一致）：
///   * [cancel] 立即让 `fetchText` 抛 [MarketCancelled]（内部还会 `close(force:true)`
///     正在用的 HttpClient，把 socket 直接断掉，不必等对端回包）；
///   * 取消后再发起的 `fetchText` 也会立刻抛 [MarketCancelled]（不会偷偷继续跑）。
///
/// 为什么需要它：控制器 `dispose` 或新搜索替换旧请求时，只「丢弃结果」是不够的 ——
/// 挂起的 socket 会一直占着连接、并把页面拖在 loading。
class MarketCancelToken {
  bool _cancelled = false;
  final List<void Function()> _hooks = <void Function()>[];

  bool get isCancelled => _cancelled;

  /// 取消：执行全部注销钩子（关闭在途 client）并标记为已取消。可重复调用。
  void cancel() {
    if (_cancelled) return;
    _cancelled = true;
    final List<void Function()> hooks = List<void Function()>.of(_hooks);
    _hooks.clear();
    for (final void Function() hook in hooks) {
      // 钩子只做 close，不允许因它抛异常影响取消本身。
      try {
        hook();
      } catch (_) {}
    }
  }

  /// 登记一个「取消时要执行」的动作（用于关闭在途 socket）；已取消则立刻执行。
  void onCancel(void Function() hook) {
    if (_cancelled) {
      try {
        hook();
      } catch (_) {}
      return;
    }
    _hooks.add(hook);
  }

  /// 请求结束时注销钩子（正常完成后不该再被取消动作影响）。
  void _detach(void Function() hook) => _hooks.remove(hook);

  /// 已取消时抛异常（在请求的每个 await 前后检查）。
  void throwIfCancelled() {
    if (_cancelled) throw const MarketCancelled();
  }
}

/// 请求被取消（不是失败）。调用方按「没有结果」处理，不展示给用户。
class MarketCancelled implements Exception {
  const MarketCancelled();

  @override
  String toString() => 'MarketCancelled';
}

/// 取回一份文本（原版 maxBytes 上限 128MB，index.ts:114）。
Future<String> fetchText(
  String url, {
  int maxBytes = 128 * 1024 * 1024,
  Duration connectionTimeout = const Duration(seconds: 10),
  Duration readTimeout = const Duration(seconds: 30),
  MarketCancelToken? cancelToken,
}) async {
  final Uri uri = Uri.parse(url);
  cancelToken?.throwIfCancelled();
  final HttpClient client = HttpClient()
    ..connectionTimeout = connectionTimeout;
  // 取消即强制关闭：socket 立刻断，挂起的 `getUrl`/`close`/流读全部以异常结束，
  // 不必等 30s 读超时。钩子在 finally 里注销，正常完成时不会误关后续连接。
  void closeNow() => client.close(force: true);
  cancelToken?.onCancel(closeNow);
  try {
    // 每个可能挂住的 await 都套一个超时：索引服务器不回包时，市场页会永远停在
    // loading，而页面 dispose 也没有取消通路（这里至少保证 30s 内必然失败）。
    final HttpClientRequest req = await client.getUrl(uri).timeout(connectionTimeout);
    req.headers.set(HttpHeaders.acceptHeader, 'application/json, text/plain, */*');
    final HttpClientResponse res = await req.close().timeout(readTimeout);
    cancelToken?.throwIfCancelled();
    if (res.statusCode < 200 || res.statusCode >= 300) {
      throw HttpException('status ${res.statusCode}', uri: uri);
    }
    // BytesBuilder(copy: false)：逐块搬入，不再对累积数组反复 realloc/copy
    // （原来的 `List<int>` + `addAll` 在大响应上是 O(n²)）。
    final BytesBuilder builder = BytesBuilder(copy: false);
    await for (final List<int> chunk in res.timeout(readTimeout)) {
      builder.add(chunk);
      if (builder.length > maxBytes) {
        throw HttpException('body over the size limit', uri: uri);
      }
    }
    cancelToken?.throwIfCancelled();
    return utf8.decode(builder.takeBytes(), allowMalformed: true);
  } finally {
    cancelToken?._detach(closeNow);
    client.close(force: true);
  }
}

/// 一次索引读取的结果（index.ts:446-448 的 body 上限 128MB）。
class MarketIndexRead {
  const MarketIndexRead({this.value, this.raw, this.failure, this.fetchedAt = 0});

  final Map<String, Object?>? value;

  /// 原文（分页与「同一份索引」判断用 fetchedAt）。
  final Object? raw;
  final MarketSourceProblem? failure;

  /// 这次读取的时间（Unix 毫秒），后续页用它对齐同一份索引。
  final int fetchedAt;
}

/// 读并校验一份索引（index.ts:303-320）。
Future<MarketIndexRead> readMarketIndex(
  String url, {
  MarketCancelToken? cancelToken,
}) async {
  Object? decoded;
  try {
    decoded = jsonDecode(await fetchText(url, cancelToken: cancelToken));
  } on MarketCancelled {
    // 取消不是失败：原样上抛，让调用方按「没有结果」处理。
    rethrow;
  } catch (_) {
    return const MarketIndexRead(failure: MarketSourceProblem.other);
  }
  try {
    return MarketIndexRead(
      value: parseMarketIndex(decoded, url),
      raw: decoded,
      fetchedAt: DateTime.now().millisecondsSinceEpoch,
    );
  } on MarketIndexViolation {
    return const MarketIndexRead(failure: MarketSourceProblem.invalid);
  }
}

/// 索引里的一页（原版 search 的返回：MarketSearchResult，types.ts:132-145）。
class MarketPage {
  const MarketPage({
    required this.url,
    required this.entries,
    required this.total,
    required this.nextOffset,
    required this.fetchedAt,
    this.title,
    this.description,
  });

  final String url;
  final List<Map<String, Object?>> entries;
  final int total;
  final int? nextOffset;
  final int fetchedAt;
  final Object? title;
  final Object? description;
}

/// 一次分页查询的输入（market-store.ts:380-387 的 page 参数）。
class MarketPageQuery {
  const MarketPageQuery({
    this.text,
    this.category,
    this.labels = const <String>[],
    this.sort = 'index',
    this.sortKey,
    this.direction,
    this.offset = 0,
    this.limit = 50,
    this.fetchedAt,
    this.refresh = false,
  });

  final String? text;
  final String? category;
  final List<String> labels;

  /// 'index' | 'relevance' | 'published' | 'key'。
  final String sort;
  final String? sortKey;
  final String? direction;
  final int offset;
  final int limit;
  final int? fetchedAt;
  final bool refresh;
}

/// 按查询过滤并排序一页（原版宿主 search 的本地等价实现，见 dsh-plugin-market/src/search.ts）。
MarketPage searchMarketIndex(Map<String, Object?> index, String url, MarketPageQuery query, {int? fetchedAt}) {
  final List<Map<String, Object?>> plugins =
      (index['plugins']! as List).cast<Map<String, Object?>>();
  final String text = (query.text ?? '').trim().toLowerCase();
  final List<Map<String, Object?>> filtered = <Map<String, Object?>>[];
  for (final Map<String, Object?> plugin in plugins) {
    if (query.category != null) {
      final Object? meta = plugin['metadata'];
      if (meta is! Map || meta['category'] != query.category) continue;
    }
    if (query.labels.isNotEmpty) {
      final Object? meta = plugin['metadata'];
      final List<String> labels = meta is Map && meta['labels'] is List
          ? (meta['labels']! as List).cast<String>()
          : const <String>[];
      if (!query.labels.every(labels.contains)) continue;
    }
    if (text.isNotEmpty) {
      final String title = resolveLocalizedText(plugin['title']).toLowerCase();
      final String name = (plugin['name']! as String).toLowerCase();
      final String description = resolveLocalizedText(plugin['description']).toLowerCase();
      final List<String> keywords = () {
        final Object? meta = plugin['metadata'];
        if (meta is Map && meta['keywords'] is List) return (meta['keywords']! as List).cast<String>();
        return const <String>[];
      }();
      final bool hit = name.contains(text) ||
          title.contains(text) ||
          description.contains(text) ||
          keywords.any((String k) => k.toLowerCase().contains(text));
      if (!hit) continue;
    }
    filtered.add(plugin);
  }
  if (query.sort == 'published') {
    final bool asc = query.direction == 'asc';
    filtered.sort((Map<String, Object?> a, Map<String, Object?> b) {
      final int ta = _firstPublish(a);
      final int tb = _firstPublish(b);
      return asc ? ta.compareTo(tb) : tb.compareTo(ta);
    });
  } else if (query.sort == 'key' && query.sortKey != null) {
    final bool asc = query.direction == 'asc';
    final String key = query.sortKey!;
    filtered.sort((Map<String, Object?> a, Map<String, Object?> b) {
      final double ka = _sortKey(a, key);
      final double kb = _sortKey(b, key);
      return asc ? ka.compareTo(kb) : kb.compareTo(ka);
    });
  }
  final int start = query.offset.clamp(0, filtered.length);
  // limit 必须先夹到非负：负值时 `start + limit < start`，sublist 会抛 RangeError。
  // 这是公共函数，调用方传什么都不能炸。
  final int limit = query.limit < 0 ? 0 : query.limit;
  final int end = (start + limit).clamp(start, filtered.length);
  final List<Map<String, Object?>> page = filtered.sublist(start, end);
  return MarketPage(
    url: url,
    entries: page,
    total: filtered.length,
    nextOffset: end < filtered.length ? end : null,
    fetchedAt: fetchedAt ?? DateTime.now().millisecondsSinceEpoch,
    title: index['title'],
    description: index['description'],
  );
}

int _firstPublish(Map<String, Object?> plugin) {
  final List<Map<String, Object?>> versions = (plugin['versions']! as List).cast<Map<String, Object?>>();
  return versions.isEmpty ? 0 : versions.first['publishTimestamp']! as int;
}

double _sortKey(Map<String, Object?> plugin, String key) {
  final Object? meta = plugin['metadata'];
  if (meta is! Map) return 0;
  final Object? sortKeys = meta['sortKeys'];
  if (sortKeys is! Map) return 0;
  final Object? value = sortKeys[key];
  return value is num ? value.toDouble() : 0;
}

// ---------------------------------------------------------------------------
// 详细介绍：locale meta.detail → README → 图片（dsh-plugin-detail/src/document.ts:16-140）
// ---------------------------------------------------------------------------

/// 读某索引条目某版本的详细介绍（返回 null = 没有文档）。
///
/// 原版从包文件里找：locale/<语言>.json 的 meta.detail 命名的 Markdown，否则 README。
/// 本机没有 package 文件服务，唯一可读的远程文件就是**索引所在的同一 origin**：
/// 所以这里把 `readEntryDetail` 定义成「索引地址同级相对路径」的只读约定，
/// 找不到就返回 null（原版同样是「没有文档」而非报错）。
Future<String?> readMarketEntryDetail({
  required String indexUrl,
  required String name,
  required String version,
  String language = 'zh-CN',
  MarketCancelToken? cancelToken,
}) async {
  final Uri base = Uri.parse(indexUrl);
  final List<String> languages = detailLanguageChainOf(language);
  for (final String languageId in languages) {
    for (final String fileName in detailLocaleFileNameCandidates(languageId)) {
      // 每个大小写候选**独立判断**：「该后缀名的 locale 文件存在且给出 detail」才算命中。
      // 原来的 `break` 写在成功分支之后：只要首个候选拿到了 JSON（哪怕它没有 detail），
      // 第二个大小写候选（zh-CN vs zh-cn）就永远不试。
      final String docPath = 'detail/$name/$version/locale/$fileName.json';
      final String? text =
          await _tryFetchText(base.resolve(docPath).toString(), cancelToken);
      if (text == null) continue;
      final Object? decoded = _tryJsonDecode(text);
      final Object? meta = decoded is Map ? decoded['meta'] : null;
      final Object? detail = meta is Map ? meta['detail'] : null;
      // locale 文件存在但没写 detail：与「文件不存在」同义，继续试下一个候选。
      if (detail is! String || detail.isEmpty) continue;
      final String? body = await _tryFetchText(
        base.resolve('detail/$name/$version/$detail').toString(),
        cancelToken,
      );
      // 文档本身拉取失败 -> 本候选作废，继续找；不能让整次读取以异常结尾。
      if (body != null) return body;
      continue;
    }
  }
  for (final String readme in const <String>['README.md', 'readme.md']) {
    try {
      return await fetchText(
        base.resolve('detail/$name/$version/$readme').toString(),
        cancelToken: cancelToken,
      );
    } catch (_) {
      continue;
    }
  }
  return null;
}


/// 取文本；任何失败（网络/状态码/超时/大小）都返回 null，不抛。
Future<String?> _tryFetchText(String url, [MarketCancelToken? cancelToken]) async {
  try {
    return await fetchText(url, cancelToken: cancelToken);
  } catch (_) {
    return null;
  }
}

/// 解析 JSON；坏 JSON 返回 null。
Object? _tryJsonDecode(String text) {
  try {
    return jsonDecode(text);
  } catch (_) {
    return null;
  }
}

/// 语言链（同 document.ts:16-22；与 ui/plugin_detail_document.dart 的 detailLanguageChain 等价，
/// 数据层不依赖 ui 层，所以这里重复一份最小实现）。
List<String> detailLanguageChainOf(String language) {
  final String id = language.toLowerCase();
  if (!RegExp(r'^[a-z]{2,8}(?:-[a-z0-9]{1,8})*$').hasMatch(id)) return const <String>['en'];
  final List<String> parts = id.split('-');
  final List<String> chain = <String>[
    for (var i = 0; i < parts.length; i++) parts.sublist(0, parts.length - i).join('-'),
  ];
  final Set<String> seen = <String>{};
  final List<String> out = <String>[];
  for (final String entry in <String>[...chain, 'en']) {
    if (seen.add(entry)) out.add(entry);
  }
  return out;
}

/// locale 文件名的两种大小写（document.ts:46-49）。
List<String> detailLocaleFileNameCandidates(String language) {
  final Match? m = RegExp(r'^([a-z]{2,3})-([a-z]{2})').firstMatch(language);
  final String? alt = m == null
      ? null
      : '${m.group(1)}-${m.group(2)!.toUpperCase()}${language.substring(m.end)}';
  if (alt == null || alt == language) return <String>[language];
  return <String>[language, alt];
}

/// 这个构建是不是在跑单元测试（真网络在这类测试里应被禁用）。
bool get marketNetworkEnabled => !kDebugMode || !_inTest;

const bool _inTest = bool.fromEnvironment('FLUTTER_TEST');