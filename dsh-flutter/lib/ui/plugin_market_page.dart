/// 插件市场（Discover）页。
///
/// 原版：@deepseek-ai/dsh-client-ui-plugin-market/src/client/
///   DiscoverSection.tsx   市场 tab 的完整视觉（工具栏 / 卡片 / 条目页 / 两个对话框）
///   DiscoverSection.module.css  尺寸、间距、字号
///   presentation.ts       查询与展示助手（withText / declaredQuery / presentedVersion / sourceFacts）
///   market-store.ts       状态机（索引源、当前索引的查询与结果、索引源编辑）
///   locales.ts            中文文案字典（本页所有可见文字逐条照抄，键名与原文一致）
///   PluginDetailSection.tsx  条目页里的长介绍（依赖宿主 readEntryDetail）
/// 数据形状：@deepseek-ai/dsh-plugin-market/src/types.ts、dsh-plugin-market-index/src/types.ts
///
/// 数据来源：原版由浏览器侧的 remote.pluginMarket 提供（listIndexes / search / readEntryDetail），
/// 它背后是宿主的 plugin-market-index 索引服务。本机内核没有该服务，
/// 因此本页**不发任何网络请求**，索引与分页结果全部由调用方注入 [PluginMarketSource]。
/// 详见报告「没做 / 做不到」一节。
///
/// 状态点（原版 StateDot）已挪进独立库 state_dot.dart：rc2 新增了
/// `appearance='step'` 与共享相位时钟。这里重新导出，旧调用点与测试的 import 不变。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:intl/intl.dart';
import 'package:material_ui/material_ui.dart';

import '../dsh/icons.dart';
import '../dsh/plugin_market_source.dart' show MarketCancelToken;
import '../dsh/theme.dart';
import 'menu.dart';
import 'motion.dart';
import 'state_dot.dart' show DshStateDot, DshStateDotState;

// ---------------------------------------------------------------------------
// 文案字典
// ---------------------------------------------------------------------------

/// 原版中文文案，逐条照抄 dsh-client-ui-plugin-market/src/client/locales.ts:4-99 的 zh 字典。
///
/// 键名与原文完全一致，便于核对；取值时用 [_copy] 做 {name} 这类占位符替换。
class MarketCopy {
  MarketCopy._();

  static const title = '发现';
  static const refresh = '刷新';
  static const loading = '正在读取索引';
  static const retry = '重试';
  static const close = '关闭';
  static const cancel = '取消';
  static const emptyTitle = '还没有插件索引';
  static const emptyDescription = '添加一个插件索引，即可在这里浏览和安装其中的插件';
  static const addFirstSource = '添加索引源';
  static const sourcesFailed = '无法读取索引源';
  static const manageSources = '管理索引源…';
  static const marketMenu = '切换插件索引，当前为 {market}';
  static const sourcesTitle = '索引源';
  static const sourcesDescription =
      '插件索引以一个索引文件的 URL 提供，「发现」从这里列出的索引浏览插件';
  static const sourcesLabel = '已添加的索引源';
  static const sourceUrl = '索引 URL';
  static const sourcePlaceholder = 'https://example.com/index.json';
  static const addSource = '添加';
  static const removeSource = '移除';
  static const removeSourceNamed = '移除 {url}';
  static const sourcesTrust =
      '索引由第三方提供。只添加你信任的来源：其中的插件安装后以你的权限运行';
  static const sourceInvalid = '请使用 http 或 https 地址，且不要包含用户名、密码或 # 片段';
  static const sourceDuplicate = '已添加过这个索引源';
  static const sourceUnavailable = '当前环境无法保存索引源';
  static const sourceFailed = '无法保存索引源';
  static const readFailed = '无法读取此索引';
  static const readInvalid = '此索引的格式无效';
  static const readChanged = '此索引在加载过程中发生了变化';
  static const search = '搜索插件';
  static const filter = '标签';
  static const filterCount = '标签 · {count}';
  static const sortBy = '排序：{sort}';
  static const sortRelevance = '最佳匹配';
  static const sortDefault = '默认顺序';
  static const sortPublished = '发布时间';
  static const switchToAscending = '改为升序';
  static const switchToDescending = '改为降序';
  static const categoriesLabel = '分类';
  static const allCategories = '全部';
  static const emptyIndex = '此索引没有插件';
  static const noMatches = '没有符合条件的插件';
  static const showMore = '显示更多';
  static const entryMeta = '{version} · {date}';
  static const entryMetaAuthor = '{version} · {author} · {date}';
  static const openEntry = '查看 {name}';
  static const install = '安装';
  static const installTitle = '安装 {name}';
  static const installVersionTitle = '安装 {name} {version}';
  static const update = '更新';
  static const updateTitle = '将 {name} 更新到 {version}';
  static const openInstalled = '在已安装中查看 {name}';
  static const statusInstalled = '已安装';
  static const statusUpdate = '有新版本';
  static const statusProvided = '随 DSH 提供';
  static const incompatible = '此版本与当前的 DSH {runtime} 不兼容，它要求 DSH {range}';
  static const noCompatibleVersion = '没有与当前 DSH {runtime} 兼容的版本';
  static const exempted = '此版本与当前 DSH 不兼容，但你已为它设置了兼容性豁免';
  static const backToList = '发现';
  static const factSource = '来源';
  static const factPackage = '软件包';
  static const factRegistry = '注册表';
  static const factRepository = '仓库';
  static const factCommit = '提交';
  static const factDirectory = '目录';
  static const factPublished = '发布时间';
  static const factAuthor = '作者';
  static const factHomepage = '主页';
  static const factSourceCode = '源代码';
  static const factCategory = '分类';
  static const factLabels = '标签';
  static const factMarket = '插件索引';
  static const versionsTitle = '版本';
  static const versionsLabel = '{name} 的版本';
  static const versionDefault = '推荐';
  static const versionInstalled = '当前已安装';
  static const versionIncompatible = '不兼容';
  static const versionExempted = '已豁免';
  static const versionPrerelease = '预发布';
  static const confirmTitle = '安装「{name}」？';
  static const installTrust = '插件在本机以你的权限运行。请确认你信任它的来源';
  static const detailTitle = '详细介绍';
  static const detailLoading = '正在读取详细介绍';
  static const detailFailed = '无法读取详细介绍';
  static const footnotes = '脚注';

  /// 安装失败面：原版由 ui-plugin-manager 的安装流程承担，
  /// 文案取 dsh-client-ui-plugin-manager/src/client/locales.ts:190（installFailedTitle）
  /// 与 :242（installFailureGeneric）。本页把注入的安装回调失败落到这一行。
  static const installFailedTitle = '插件安装失败';
  static const installFailureGeneric = '安装命令失败，原因见安装详情';
}

/// {name} 这类占位符替换。原版占位符只在花括号里出现，形如 {market}。
String _copy(String template, [Map<String, String> values = const {}]) {
  if (values.isEmpty) return template;
  return template.replaceAllMapped(
    RegExp(r'\{([a-z]+)\}'),
    (Match m) => values[m[1]] ?? m[0] ?? '',
  );
}

// ---------------------------------------------------------------------------
// LocalizedText 决议
// ---------------------------------------------------------------------------

/// LocalizedText 可能是纯字符串，也可能是 {en: ..., zh: ...} 的语言映射。
///
/// 原版按客户端 locale 服务决议（face.resolveText，见 DiscoverSection.tsx:64）。
/// 本页没有 locale 服务，口径与本仓库插件页一致：优先 zh 系，其次 en。
/// 原版依据：dsh-plugin-market-index/src/types.ts:88（LocalizedText 字段）。
String resolveMarketText(Object? value) {
  if (value is String) return value;
  if (value is Map) {
    for (final String key in const <String>['zh', 'zh-cn', 'zh-CN', 'en']) {
      final Object? v = value[key];
      if (v is String && v.isNotEmpty) return v;
    }
    for (final Object? v in value.values) {
      if (v is String && v.isNotEmpty) return v;
    }
  }
  return '';
}

// ---------------------------------------------------------------------------
// 数据模型：逐字段对齐原版 TS 类型
// ---------------------------------------------------------------------------

/// 索引声明的分类或标签：dsh-plugin-market-index/src/types.ts:9-11。
class MarketDeclaration {
  const MarketDeclaration(this.title);

  final Object? title;
}

/// 索引声明的排序键：dsh-plugin-market-index/src/types.ts:14-17。
class MarketSortKeyDeclaration {
  const MarketSortKeyDeclaration({required this.title, required this.order});

  final Object? title;

  /// 'asc' 或 'desc'，对应原版字面量联合。
  final String order;
}

/// 索引声明的三类 id -> 声明表：types.ts:20-24。
class MarketIndexMetadata {
  const MarketIndexMetadata({
    this.categories = const <String, MarketDeclaration>{},
    this.labels = const <String, MarketDeclaration>{},
    this.sortKeys = const <String, MarketSortKeyDeclaration>{},
  });

  final Map<String, MarketDeclaration> categories;
  final Map<String, MarketDeclaration> labels;
  final Map<String, MarketSortKeyDeclaration> sortKeys;
}

/// 某个插件的分类/关键词/标签/排序键值：types.ts:27-34。
class MarketPluginMetadata {
  const MarketPluginMetadata({
    this.category,
    this.keywords = const <String>[],
    this.labels = const <String>[],
    this.sortKeys = const <String, double>{},
  });

  final String? category;
  final List<String> keywords;
  final List<String> labels;
  final Map<String, double> sortKeys;
}

/// 插件的源码仓库（仅展示，不是安装源）：types.ts:37-42。
class MarketRepository {
  const MarketRepository({required this.url, this.directory});

  final String url;
  final String? directory;
}

/// 一个版本的安装来源：types.ts:45-59。
class MarketSource {
  const MarketSource.npm([this.registry])
      : kind = 'npm',
        url = null,
        commit = null,
        path = null;

  const MarketSource.git({
    required this.url,
    required this.commit,
    this.path,
  })  : kind = 'git',
        registry = null;

  /// 'npm' 或 'git'。
  final String kind;

  /// npm：http(s) 注册表地址，缺省表示客户端自己配置的注册表。
  final String? registry;

  /// git：仓库地址。
  final String? url;

  /// git：40 位小写提交 SHA。
  final String? commit;

  /// git：包在仓库内的相对目录。
  final String? path;
}

/// 一个精确版本的安装参数：dsh-plugin-market-index/src/types.ts:106-110。
class MarketInstallTarget {
  const MarketInstallTarget({required this.spec, this.registry});

  /// pnpm add 接受的安装串。
  final String spec;

  /// 优先询问的注册表。
  final String? registry;
}

/// 运行的 DSH 是否接受某版本：dsh-plugin-market/src/types.ts:59-68。
class MarketCompatibility {
  const MarketCompatibility.compatible()
      : compatible = true,
        runtimeVersion = null,
        requirements = const <String, String>{},
        exempted = false;

  const MarketCompatibility.incompatible({
    required String this.runtimeVersion,
    required this.requirements,
    required this.exempted,
  }) : compatible = false;

  final bool compatible;

  /// 不兼容时的运行版本。
  final String? runtimeVersion;

  /// 未满足的要求，键为 engines.dsh。
  final Map<String, String> requirements;

  /// 该包与该运行版本是否有豁免。
  final bool exempted;
}

/// 一个可安装版本：types.ts:71-80（MarketVersion + install/compatibility/update）。
class MarketListingVersion {
  const MarketListingVersion({
    required this.version,
    required this.publishTimestamp,
    required this.source,
    required this.install,
    required this.compatibility,
    this.update = false,
  });

  /// 精确 SemVer。
  final String version;

  /// 发布时间，Unix 秒。
  final int publishTimestamp;

  final MarketSource source;
  final MarketInstallTarget install;
  final MarketCompatibility compatibility;

  /// 宿主是否接受该版本覆盖已装的 Git 副本。
  final bool update;
}

/// 插件与已装 bundle 的关系：types.ts:50。
enum MarketInstallationStatus {
  notInstalled,
  installed,
  updateAvailable,
  differentVersion,
  provided,
}

/// 已装状态与已装版本：types.ts:53-56。
class MarketInstallation {
  const MarketInstallation({required this.status, this.installedVersion});

  final MarketInstallationStatus status;
  final String? installedVersion;
}

/// 索引里的一个插件 + 与当前 profile 相关的展示事实：types.ts:83-92。
class MarketListingEntry {
  const MarketListingEntry({
    required this.name,
    this.title,
    this.description,
    this.icon,
    this.author,
    this.homepage,
    this.repository,
    this.metadata = const MarketPluginMetadata(),
    required this.versions,
    this.defaultVersion,
    this.installation = const MarketInstallation(
      status: MarketInstallationStatus.notInstalled,
    ),
  });

  /// npm 包名，索引内唯一。
  final String name;
  final Object? title;
  final Object? description;

  /// Base64 data: URL 或绝对 URL。
  final String? icon;
  final String? author;
  final String? homepage;
  final MarketRepository? repository;
  final MarketPluginMetadata metadata;

  /// 非空，按 SemVer 优先级降序。
  final List<MarketListingVersion> versions;

  /// 默认安装的版本；无兼容版本时为空。
  final String? defaultVersion;
  final MarketInstallation installation;
}

/// 结果排序：types.ts:99-103。
/// 注意：枚举自带的实例成员就叫 index，所以索引序这一档命名为 indexOrder，
/// 对外的菜单 id 仍由 [sortKindId] 给出原版的 'index' 字面量。
enum MarketSortKind { indexOrder, relevance, published, key }

/// 排序种类的对外 id：原版字面量 joint（DiscoverSection.tsx:418-420 用 sort.kind）。
String sortKindId(MarketSortKind kind) {
  switch (kind) {
    case MarketSortKind.indexOrder:
      return 'index';
    case MarketSortKind.relevance:
      return 'relevance';
    case MarketSortKind.published:
      return 'published';
    case MarketSortKind.key:
      return 'key';
  }
}

/// 排序描述（原版是四选一的可辨识联合，这里用 kind + 可选字段表达同一形状）。
class MarketSort {
  const MarketSort.index()
      : kind = MarketSortKind.indexOrder,
        id = null,
        direction = null;

  const MarketSort.relevance()
      : kind = MarketSortKind.relevance,
        id = null,
        direction = null;

  const MarketSort.published(this.direction)
      : kind = MarketSortKind.published,
        id = null;

  const MarketSort.key({required this.id, required this.direction})
      : kind = MarketSortKind.key;

  final MarketSortKind kind;

  /// key 排序时的声明 id。
  final String? id;

  /// published / key 时的方向，'asc' 或 'desc'。
  final String? direction;
}

/// 一页查询：types.ts:106-129。
class MarketQuery {
  const MarketQuery({
    this.text,
    this.category,
    this.labels,
    this.sort = const MarketSort.index(),
    this.offset = 0,
    this.limit = 50,
    this.refresh = false,
    this.fetchedAt,
  });

  final String? text;
  final String? category;
  final List<String>? labels;
  final MarketSort sort;
  final int offset;
  final int limit;
  final bool refresh;

  /// 上一页的 fetchedAt，让后续页继续同一份索引文档。
  final int? fetchedAt;
}

/// 一页结果：types.ts:132-145。
class MarketSearchResult {
  const MarketSearchResult({
    required this.url,
    required this.title,
    this.description,
    this.metadata = const MarketIndexMetadata(),
    required this.fetchedAt,
    required this.entries,
    required this.total,
    this.nextOffset,
  });

  final String url;
  final Object? title;
  final Object? description;
  final MarketIndexMetadata metadata;

  /// 回答本页的文档拉取时间（Unix 毫秒）。
  final int fetchedAt;
  final List<MarketListingEntry> entries;

  /// 全部页匹配到的插件数。
  final int total;

  /// 下一页的 offset，末页为 null。
  final int? nextOffset;
}

/// 一个配置好的索引源及其最近一次读取结果：dsh-plugin-market/src/types.ts:35-42。
class MarketIndexSummary {
  const MarketIndexSummary({
    required this.url,
    this.title,
    this.description,
    this.error,
  });

  final String url;
  final Object? title;
  final Object? description;

  /// 最近一次读取失败时的失败消息。
  final String? error;
}

// ---------------------------------------------------------------------------
// Discover 查询与展示助手（原版 presentation.ts）
// ---------------------------------------------------------------------------

/// Discover 查询：文字、过滤、排序，不含分页。presentation.ts:7-12。
class DiscoverQuery {
  const DiscoverQuery({
    this.text = '',
    this.category,
    this.labels = const <String>[],
    this.sort = const MarketSort.index(),
  });

  final String text;
  final String? category;
  final List<String> labels;
  final MarketSort sort;

  DiscoverQuery copyWith({
    String? text,
    Object? category = _undefined,
    List<String>? labels,
    MarketSort? sort,
  }) {
    return DiscoverQuery(
      text: text ?? this.text,
      category: category == _undefined ? this.category : category as String?,
      labels: labels ?? this.labels,
      sort: sort ?? this.sort,
    );
  }
}

/// copyWith 的「不改」哨兵：显式传 null 才是「清空 category」。
const Object _undefined = Object();

/// 新选中的索引源使用的初始查询（presentation.ts:15）。
const DiscoverQuery kInitialQuery = DiscoverQuery();

/// 改查询文字：空白文字获得词时索引序变相关度序，文字再次变空时变回索引序；
/// 有文字时手选的顺序保留。presentation.ts:24-30。
DiscoverQuery withText(DiscoverQuery query, String text) {
  final bool was = query.text.trim().isEmpty;
  final bool blank = text.trim().isEmpty;
  MarketSort sort = query.sort;
  if (was && !blank && query.sort.kind == MarketSortKind.indexOrder) {
    sort = const MarketSort.relevance();
  } else if (blank && query.sort.kind == MarketSortKind.relevance) {
    sort = const MarketSort.index();
  }
  return query.copyWith(text: text, sort: sort);
}

/// 丢掉索引不再声明的过滤与排序键，让工具栏里的每个选择都仍然可见。
/// presentation.ts:38-44。
DiscoverQuery declaredQuery(DiscoverQuery query, MarketIndexMetadata metadata) {
  final String? category =
      query.category != null && !metadata.categories.containsKey(query.category)
          ? null
          : query.category;
  final List<String> labels =
      query.labels.where(metadata.labels.containsKey).toList();
  MarketSort sort = query.sort;
  if (query.sort.kind == MarketSortKind.key &&
      !metadata.sortKeys.containsKey(query.sort.id)) {
    sort = const MarketSort.index();
  }
  final bool unchanged = category == query.category &&
      labels.length == query.labels.length &&
      identical(sort, query.sort);
  return unchanged
      ? query
      : DiscoverQuery(
          text: query.text,
          category: category,
          labels: labels,
          sort: sort,
        );
}

/// 带 id 与当前语言标题的声明。presentation.ts:47-51。
class DisplayDeclaration<T> {
  const DisplayDeclaration({
    required this.id,
    required this.title,
    required this.declaration,
  });

  final String id;
  final String title;
  final T declaration;
}

/// 按本地化标题、再按 id 排序声明。presentation.ts:60-67。
///
/// 原版用 Intl.Collator(language)；本页没有 locale 服务，用 Dart 的字符串比较，
/// 语义差别只在多语言混排时的次序，报告里已记为已知差异。
List<DisplayDeclaration<T>> displayDeclarations<T>(
  Map<String, T> declarations,
  String Function(Object?) resolveText,
) {
  final List<DisplayDeclaration<T>> out = <DisplayDeclaration<T>>[];
  for (final MapEntry<String, T> e in declarations.entries) {
    final Object? title = e.value is MarketDeclaration
        ? (e.value as MarketDeclaration).title
        : e.value is MarketSortKeyDeclaration
            ? (e.value as MarketSortKeyDeclaration).title
            : null;
    out.add(DisplayDeclaration<T>(
      id: e.key,
      title: resolveText(title),
      declaration: e.value,
    ));
  }
  out.sort((DisplayDeclaration<T> a, DisplayDeclaration<T> b) {
    final int byTitle = a.title.compareTo(b.title);
    return byTitle != 0 ? byTitle : a.id.compareTo(b.id);
  });
  return out;
}

/// 条目展示并默认安装的版本：默认版本，无兼容版本时取最高版本。
/// presentation.ts:74-77。
MarketListingVersion presentedVersion(MarketListingEntry entry) {
  for (final MarketListingVersion v in entry.versions) {
    if (v.version == entry.defaultVersion) return v;
  }
  return entry.versions.first;
}

/// 一条来源事实，键用于本地化标签。presentation.ts:80-83。
class SourceFact {
  const SourceFact({required this.kind, required this.value});

  /// 'package' | 'registry' | 'repository' | 'commit' | 'directory'。
  final String kind;
  final String value;
}

/// 版本从哪装：npm 包与注册表，或仓库、完整提交、包目录。presentation.ts:91-104。
List<SourceFact> sourceFacts(String name, MarketListingVersion version) {
  final MarketSource source = version.source;
  if (source.kind == 'npm') {
    return <SourceFact>[
      SourceFact(kind: 'package', value: '$name@${version.version}'),
      if (source.registry != null)
        SourceFact(kind: 'registry', value: source.registry!),
    ];
  }
  return <SourceFact>[
    SourceFact(kind: 'repository', value: source.url ?? ''),
    SourceFact(kind: 'commit', value: source.commit ?? ''),
    if (source.path != null) SourceFact(kind: 'directory', value: source.path!),
  ];
}

/// 索引源的名字：读到过市场标题就用它，否则用 URL 的 host。presentation.ts:112-115。
String indexLabel(MarketIndexSummary index, String Function(Object?) resolveText) {
  final Object? title = index.title;
  if (title != null) {
    final String resolved = resolveText(title);
    if (resolved.isNotEmpty) return resolved;
  }
  final Uri? uri = Uri.tryParse(index.url);
  if (uri != null && uri.host.isNotEmpty) return uri.host;
  return index.url;
}

/// 版本号是否带 SemVer 预发布后缀。DiscoverSection.tsx:79-81。
bool prerelease(String version) {
  final String core = version.split('+').first;
  return core.contains('-');
}

/// 安装是否接受某版本：兼容，或有豁免。DiscoverSection.tsx:74-76。
bool installable(MarketCompatibility compatibility) =>
    compatibility.compatible || compatibility.exempted;

/// Update 给出的版本：展示版本可更新就用它，否则取最新的稳定更新。
/// DiscoverSection.tsx:84-88。
MarketListingVersion? updateTarget(MarketListingEntry entry) {
  bool updates(MarketListingVersion v) => v.update && installable(v.compatibility);
  final MarketListingVersion presented = presentedVersion(entry);
  if (updates(presented)) return presented;
  for (final MarketListingVersion v in entry.versions) {
    if (updates(v) && !prerelease(v.version)) return v;
  }
  return null;
}

/// 排序的菜单 id。DiscoverSection.tsx:418-420。
String sortMenuId(MarketSort sort) => sort.kind == MarketSortKind.key && sort.id != null
    ? 'key:${sort.id}'
    : sortKindId(sort.kind);

/// 查询是否选出索引里的全部插件。DiscoverSection.tsx:423-425。
bool unfiltered(DiscoverQuery query) =>
    query.text.trim().isEmpty && query.category == null && query.labels.isEmpty;

/// 日期格式：medium / long，对应原版 dateStyle。DiscoverSection.tsx:90-92。
enum MarketDateStyle { medium, long }

/// 默认日期格式器：原版 Intl.DateTimeFormat(language, {dateStyle})。
///
/// 本页没有 locale 服务，走 intl 的系统默认 locale + 同等 pattern
/// （medium ↔ yMMMd，long ↔ yMMMMd）。调用方可注入自己的实现覆盖它。
String defaultMarketDateFormat(DateTime time, MarketDateStyle style) {
  try {
    final DateFormat format = style == MarketDateStyle.medium
        ? DateFormat.yMMMd()
        : DateFormat.yMMMMd();
    return format.format(time);
  } catch (_) {
    // intl 缺当前 locale 数据时退回 ISO 日期，绝不让页面崩。
    final String y = time.year.toString().padLeft(4, '0');
    final String m = time.month.toString().padLeft(2, '0');
    final String d = time.day.toString().padLeft(2, '0');
    return '$y-$m-$d';
  }
}

/// 把 Unix 秒折成日期文本。
String formatMarketDate(
  int timestamp,
  MarketDateStyle style,
  MarketDateFormatter? formatter,
) {
  final DateTime time =
      DateTime.fromMillisecondsSinceEpoch(timestamp * 1000, isUtc: true).toLocal();
  return (formatter ?? defaultMarketDateFormat)(time, style);
}

/// 日期格式器签名，便于注入与测试。
typedef MarketDateFormatter = String Function(DateTime time, MarketDateStyle style);

/// 条目的标题：无本地化标题时用包名。DiscoverSection.tsx:63-65。
String entryTitle(MarketListingEntry entry) {
  final Object? title = entry.title;
  if (title == null) return entry.name;
  final String resolved = resolveMarketText(title);
  return resolved.isEmpty ? entry.name : resolved;
}

// ---------------------------------------------------------------------------
// 注入面：市场数据源
// ---------------------------------------------------------------------------

/// 一次索引读取失败的原因：原版 ListingFailure（market-store.ts:11-12）。
enum MarketListingFailure { fetch, invalid, changed }

/// 一次索引源改动的拒绝原因：原版 SourceFailure（market-store.ts:14-17）。
enum MarketSourceFailure { invalid, duplicate, unavailable, other }

/// 要读取的一页。字段与 MarketQuery 一一对应；调用方把它翻成自己的传输格式。
class MarketPageRequest {
  const MarketPageRequest({
    required this.url,
    required this.query,
    required this.offset,
    required this.limit,
    this.fetchedAt,
    this.refresh = false,
  });

  final String url;
  final DiscoverQuery query;
  final int offset;
  final int limit;
  final int? fetchedAt;
  final bool refresh;
}

/// 读取一页的结果：成功给 [value]，失败给 [failure]。
class MarketPageResult {
  const MarketPageResult.success(MarketSearchResult this.value)
      : failure = null,
        message = null;

  const MarketPageResult.failure(MarketListingFailure this.failure, [this.message])
      : value = null;

  final MarketSearchResult? value;
  final MarketListingFailure? failure;

  /// 宿主给的人类可读消息；列表失败面不显示它（原版也只翻成固定文案）。
  final String? message;
}

/// 要安装的版本，连带条目与标题：原版 InstallChoice + install 调用参数
/// （DiscoverSection.tsx:640：install({...version.install, title, version})）。
class MarketInstallRequest {
  const MarketInstallRequest({
    required this.name,
    required this.title,
    required this.version,
  });

  /// 包名（原版 entry.name）。
  final String name;

  /// 条目标题的当前语言文本（原版共一个 title 字段）。
  final String title;

  final MarketListingVersion version;
}

/// 一次安装失败的详情：原版 PluginInstallFailure（dsh-plugin-manager/src/types.ts）。
class MarketInstallFailure {
  const MarketInstallFailure({this.kind, this.message, this.detail});

  /// 原版按失败种类给出的一句话；本页没有宿主的分类器，只透传消息。
  final String? kind;

  /// 人类可读原因。
  final String? message;

  /// 安装输出等细节，失败面上折叠展示。
  final String? detail;

  /// 失败面上的一句话：与原版 failureText 同口径
  /// （PluginManagerPage.tsx:972/974：有 reason 用 reason，否则用通用文案）。
  String get text {
    final String? m = message;
    if (m != null && m.isNotEmpty) return m;
    return MarketCopy.installFailureGeneric;
  }
}

/// 市场数据源。原版这里是 remote.pluginMarket（listIndexes / search /
/// setIndexes / readEntryDetail，见 market-store.ts:295/405、 DiscoverSection.tsx:266）。
///
/// 本机内核没有 plugin-market-index 服务，所以这四件事必须由调用方注入；
/// 本页自己不发网络请求，也不内置任何索引 URL。
/// 数据源报告「这次请求被取消了」。
///
/// 与失败区分：取消后控制器**不 patch、不 notify**，页面保持原状。
class MarketSourceCancelled implements Exception {
  const MarketSourceCancelled();
}

abstract class PluginMarketSource {
  /// 已配置的索引源列表（原版 listIndexes）。
  ///
  /// [cancelToken] 可选：实现了取消的数据源应在取消时抛 [MarketSourceCancelled]；
  /// 不实现也不影响既有调用方（默认忽略即可）。
  Future<List<MarketIndexSummary>> listIndexes({MarketCancelToken? cancelToken});

  /// 读取一页（原版 search(url, query)）。
  Future<MarketPageResult> search(
    MarketPageRequest request, {
    MarketCancelToken? cancelToken,
  });

  /// 保存索引源列表（原版 setIndexes(urls)）。
  Future<MarketSourceFailure?> setIndexes(List<String> urls);

  /// 读取某版本的详细介绍 Markdown（原版 readEntryDetail）；空表示没有介绍。
  Future<String?> readEntryDetail({
    required String url,
    required String name,
    required String version,
  });
}

/// 条目卡片与条目页上的动作回调。原版 EntryCallbacks（DiscoverSection.tsx:95-99），
/// 外加安装失败的上报口：原版安装由 Plugins 页的安装对话框承担并展示失败，
/// 本页没有那个对话框，把失败交回调用方（或落到本页的失败块）。
class PluginMarketActions {
  const PluginMarketActions({
    required this.install,
    this.openInstalled,
    this.onInstallFailed,
  });

  /// 安装（或更新）某个版本。原版 install({...install, title, version})。
  final Future<void> Function(MarketInstallRequest request) install;

  /// 「在已安装中查看」：原版 openPackage(name)。缺省时该按钮只展示状态不可点。
  final void Function(String name)? openInstalled;

  /// 安装失败的上报口；返回 true 表示本页已处理（否则本页画失败块）。
  final bool Function(String name, MarketInstallFailure failure)? onInstallFailed;
}

// ---------------------------------------------------------------------------
// 状态：逐项对齐 market-store.ts
// ---------------------------------------------------------------------------

/// 已加载结果的状态：loading / more / ready / error（market-store.ts:27）。
enum MarketListingStatus { loading, more, ready, error }

/// 选中索引源的查询与结果：原版 ListingState（market-store.ts:23-36）。
class MarketListingState {
  const MarketListingState({
    required this.url,
    required this.query,
    required this.status,
    this.value,
    this.answered,
    this.failure,
  });

  final String url;
  final DiscoverQuery query;

  /// 首页或重载在跑时 loading；下一页在跑时 more。
  final MarketListingStatus status;

  /// 最后一次成功的结果；新查询/重载/刷新在跑或失败时保留旧值。
  final MarketSearchResult? value;

  /// value 回答的查询；新查询在跑或失败时与 query 不同。
  final DiscoverQuery? answered;

  final MarketListingFailure? failure;

  MarketListingState copyWith({
    DiscoverQuery? query,
    MarketListingStatus? status,
    Object? value = _undefined,
    Object? answered = _undefined,
    Object? failure = _undefined,
  }) {
    return MarketListingState(
      url: url,
      query: query ?? this.query,
      status: status ?? this.status,
      value: value == _undefined ? this.value : value as MarketSearchResult?,
      answered:
          answered == _undefined ? this.answered : answered as DiscoverQuery?,
      failure: failure == _undefined
          ? this.failure
          : failure as MarketListingFailure?,
    );
  }
}

/// 页面共享状态：原版 DiscoverState（market-store.ts:39-50）。
///
/// 与原版一致：status 到第一次渲染前是 idle；无索引源时编辑框总是打开。
class PluginMarketState {
  const PluginMarketState({
    this.status = MarketLoadStatus.idle,
    this.indexes = const <MarketIndexSummary>[],
    this.selected,
    this.listing,
    this.editing = false,
    this.draft = '',
    this.saving = false,
    this.sourceFailure,
  });

  final MarketLoadStatus status;
  final List<MarketIndexSummary> indexes;
  final String? selected;
  final MarketListingState? listing;

  /// 索引源编辑框是否打开；没有索引源时总是展示。
  final bool editing;
  final String draft;
  final bool saving;
  final MarketSourceFailure? sourceFailure;

  PluginMarketState copyWith({
    MarketLoadStatus? status,
    List<MarketIndexSummary>? indexes,
    Object? selected = _undefined,
    Object? listing = _undefined,
    bool? editing,
    String? draft,
    bool? saving,
    Object? sourceFailure = _undefined,
  }) {
    return PluginMarketState(
      status: status ?? this.status,
      indexes: indexes ?? this.indexes,
      selected: selected == _undefined ? this.selected : selected as String?,
      listing:
          listing == _undefined ? this.listing : listing as MarketListingState?,
      editing: editing ?? this.editing,
      draft: draft ?? this.draft,
      saving: saving ?? this.saving,
      sourceFailure: sourceFailure == _undefined
          ? this.sourceFailure
          : sourceFailure as MarketSourceFailure?,
    );
  }
}

/// 索引源清单的状态：idle / loading / ready / error（market-store.ts:41）。
enum MarketLoadStatus { idle, loading, ready, error }

// ---------------------------------------------------------------------------
// ---------------------------------------------------------------------------
// 控制器：原版 DiscoverController（market-store.ts:154-414）
// ---------------------------------------------------------------------------

/// 文字输入停顿多久后才发查询：原版 TEXT_DELAY_MS（DiscoverSection.tsx:26）。
const int kMarketTextDelayMs = 250;

/// 每次「显示更多」加载的条数：原版 PAGE_SIZE（market-store.ts:20）。
const int kMarketPageSize = 50;

/// 宿主单页上限：原版 MAX_PAGE（market-store.ts:130，对应 limit 的 1..100）。
const int kMarketMaxPage = 100;

/// 一次 load 最多发多少个分页请求（无进展检测之外的硬上限）。
const int kMarketMaxPageRequests = 20;

/// 索引源保存失败时的分类：原版 sourceFailure（market-store.ts:136-140）。
MarketSourceFailure classifySourceFailure(Object error) {
  final String text = error.toString().toLowerCase();
  if (text.contains('duplicate')) return MarketSourceFailure.duplicate;
  if (text.contains('unavailable') || text.contains('settings')) {
    return MarketSourceFailure.unavailable;
  }
  if (text.contains('invalid') || text.contains('url')) {
    return MarketSourceFailure.invalid;
  }
  return MarketSourceFailure.other;
}

/// 列表读取失败的分类：原版 listingFailure（market-store.ts:149-151）。
MarketListingFailure classifyListingFailure(Object error) {
  final String text = error.toString().toLowerCase();
  if (text.contains('invalid-index') || text.contains('invalid')) {
    return MarketListingFailure.invalid;
  }
  return MarketListingFailure.fetch;
}

/// 市场页的读取与索引源编辑：原版 DiscoverController。
///
/// 与原版一致：握手期（status=idle）只在首次渲染时读一次索引源；
/// 每次读取都带一个序号，晚到的结果不再覆盖新结果。
class PluginMarketController extends ChangeNotifier {
  PluginMarketController({required this.source, this.dateFormatter})
      : _state = const PluginMarketState();

  /// 注入的市场数据源。
  final PluginMarketSource source;

  /// 注入的日期格式器（原版 Intl.DateTimeFormat 的替身）。
  final MarketDateFormatter? dateFormatter;

  PluginMarketState _state;
  bool _disposed = false;
  int _indexRead = 0;
  int _listingRead = 0;
  Timer? _textTimer;

  /// 在途列表读取的取消令牌：新的一次 load 或 dispose 会先取消它，
  /// 让挂起的 HTTP 立刻断开（只丢弃结果的话 socket 还会一直占着）。
  MarketCancelToken? _listingCancel;

  /// 在途索引源读取的取消令牌（同上）。
  MarketCancelToken? _indexCancel;

  /// 索引源列表刚加过一条时，加载完新列表要选中它（market-store.ts:167）。
  bool _selectAdded = false;

  /// 最后失败的那次列表读取，供重试按钮重跑（market-store.ts:169）。
  Future<void> Function()? _failedRead;

  PluginMarketState get state => _state;

  MarketDateFormatter get dateFormat =>
      dateFormatter ?? defaultMarketDateFormat;

  void _patch(PluginMarketState next) {
    if (_disposed) return;
    _state = next;
    notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _textTimer?.cancel();
    // 中止在途请求：不这么做，挂起的 socket 会活到超时，页面已销毁却还在读。
    _listingCancel?.cancel();
    _listingCancel = null;
    _indexCancel?.cancel();
    _indexCancel = null;
    super.dispose();
  }

  /// 首次渲染时读索引源（market-store.ts:193）。
  void ensure() {
    if (_state.status == MarketLoadStatus.idle) unawaited(loadIndexes());
  }

  /// 索引源读取失败后重读（market-store.ts:194）。
  void reload() => unawaited(loadIndexes());

  /// 选中另一个索引源（market-store.ts:195-199）。
  void select(String url) {
    if (_state.selected == url) return;
    _patch(_state.copyWith(selected: url));
    unawaited(load(url, kInitialQuery, kMarketPageSize, false));
  }

  /// 换查询并加载首页（market-store.ts:200-203）。
  void search(DiscoverQuery query) {
    final MarketListingState? listing = _state.listing;
    if (listing == null) return;
    unawaited(load(listing.url, query, kMarketPageSize, false));
  }

  /// 文字输入的防抖（原版 useEffect + setTimeout，DiscoverSection.tsx:442-446）。
  void searchTyped(DiscoverQuery query, String text) {
    _textTimer?.cancel();
    _textTimer = Timer(Duration(milliseconds: kMarketTextDelayMs), () {
      search(withText(query, text));
    });
  }

  /// 加载当前结果之后的下一页（market-store.ts:204）。
  void more() => unawaited(loadMore());

  /// 重新拉取选中的索引（market-store.ts:206-209）。
  void refresh() {
    final MarketListingState? listing = _state.listing;
    if (listing == null) return;
    unawaited(load(listing.url, listing.query, kMarketPageSize, true));
  }

  /// 重跑最后一次失败的读取（market-store.ts:205）。
  void retry() => unawaited(_failedRead?.call());

  /// 开关索引源编辑框（market-store.ts:210）。
  void toggleSources() =>
      _patch(_state.copyWith(editing: !_state.editing, sourceFailure: null));

  /// 改编辑框草稿（market-store.ts:211）。
  void editDraft(String text) =>
      _patch(_state.copyWith(draft: text, sourceFailure: null));

  /// 添加当前草稿里的索引源（market-store.ts:212-217）。
  void addSource() {
    final String draft = _state.draft.trim();
    if (draft.isEmpty) return;
    _selectAdded = true;
    unawaited(saveSources(
      <String>[..._state.indexes.map((MarketIndexSummary i) => i.url), draft],
      true,
    ));
  }

  /// 移除一个索引源（market-store.ts:218）。
  void removeSource(String url) {
    unawaited(saveSources(
      _state.indexes
          .map((MarketIndexSummary i) => i.url)
          .where((String item) => item != url)
          .toList(),
      false,
    ));
  }

  /// 读取索引源列表（market-store.ts:292-311）。
  Future<void> loadIndexes() async {
    final int read = ++_indexRead;
    // 新的一次读取替换旧的：先取消旧的令牌，免得两条请求并行跑。
    _indexCancel?.cancel();
    final MarketCancelToken token = MarketCancelToken();
    _indexCancel = token;
    if (_state.status == MarketLoadStatus.idle) {
      _patch(_state.copyWith(status: MarketLoadStatus.loading));
    }
    List<MarketIndexSummary> indexes;
    try {
      indexes = await source.listIndexes(cancelToken: token);
    } on MarketSourceCancelled catch (_) {
      // 被取消 = 不算失败：直接退出，不 patch、不 notify。
      return;
    } catch (_) {
      if (_disposed || read != _indexRead || token.isCancelled) return;
      _patch(_state.copyWith(status: MarketLoadStatus.error));
      return;
    }
    if (_disposed || read != _indexRead || token.isCancelled) return;
    final String? previous = _state.selected;
    final MarketIndexSummary? last =
        indexes.isEmpty ? null : indexes.last;
    final String? selected = _selectAdded && last != null
        ? last.url
        : indexes.any((MarketIndexSummary i) => i.url == previous)
            ? previous
            : indexes.isEmpty
                ? null
                : indexes.first.url;
    _selectAdded = false;
    _patch(_state.copyWith(
      status: MarketLoadStatus.ready,
      indexes: indexes,
      selected: selected,
      editing: indexes.isEmpty ? false : _state.editing,
    ));
    if (selected == null) {
      _patch(_state.copyWith(listing: null));
    } else if (selected != _state.listing?.url) {
      unawaited(load(selected, kInitialQuery, kMarketPageSize, false));
    }
  }

  /// 保存索引源列表（market-store.ts:403-414）。
  Future<void> saveSources(List<String> urls, bool adding) async {
    _patch(_state.copyWith(saving: true, sourceFailure: null));
    MarketSourceFailure? failure;
    try {
      failure = await source.setIndexes(urls);
    } catch (error) {
      failure = classifySourceFailure(error);
    }
    if (_disposed) return;
    if (failure != null) {
      _selectAdded = false;
      _patch(_state.copyWith(saving: false, sourceFailure: failure));
      return;
    }
    _patch(_state.copyWith(saving: false, draft: adding ? '' : _state.draft));
    await loadIndexes();
  }

  /// 读取首页 count 条（market-store.ts:318-354）。
  ///
  /// 先立刻替换展示结果；后续页钉住首页的文档；宿主换了文档时重跑一次，
  /// 再换就判定 changed 失败。索引不再声明的 id 会从查询里去掉。
  Future<void> load(
    String url,
    DiscoverQuery query,
    int count,
    bool refresh,
  ) async {
    final int read = ++_listingRead;
    // 新查询 / 新选中 / 刷新都会走到这里：先取消上一条在途请求。
    _listingCancel?.cancel();
    final MarketCancelToken token = MarketCancelToken();
    _listingCancel = token;
    final MarketListingState? current = _state.listing;
    final MarketSearchResult? kept = current?.url == url ? current!.value : null;
    final DiscoverQuery? answered =
        current?.url == url ? current!.answered : null;
    _patch(_state.copyWith(
      listing: MarketListingState(
        url: url,
        query: query,
        status: MarketListingStatus.loading,
        value: kept,
        answered: answered,
      ),
    ));
    MarketListingState fail(MarketListingFailure failure) {
      _failedRead = () => load(url, query, count, refresh);
      return MarketListingState(
        url: url,
        query: query,
        status: MarketListingStatus.error,
        value: kept,
        answered: answered,
        failure: failure,
      );
    }

    MarketSearchResult? value;
    bool restarted = false;
    // ---- 分页循环的三道护栏（原实现只靠 entries 增长 / nextOffset 变 null 终止）----
    //   1. limit 恒 > 0：`count - offset` 可能为 0 或负数（count 小、offset 大），
    //      传下去不是无意义请求就是让下游 RangeError；
    //   2. 无进展即停：同一 nextOffset 且 entries 没增长，说明服务端原地打转；
    //   3. 请求数硬上限：防止「每页都有新条目但永不终止」的索引把页面拖死。
    int? lastNextOffset = -1;
    int lastLength = -1;
    var requests = 0;
    while (value == null ||
        (value.entries.length < count && value.nextOffset != null)) {
      if (requests >= kMarketMaxPageRequests) {
        _patch(_state.copyWith(listing: fail(MarketListingFailure.fetch)));
        return;
      }
      final int offset = value?.entries.length ?? 0;
      final int limit = math.min(count - offset, kMarketMaxPage);
      if (limit <= 0) break;
      MarketPageResult answer;
      try {
        answer = await source.search(
          MarketPageRequest(
            url: url,
            query: query,
            offset: offset,
            limit: limit,
            fetchedAt: value?.fetchedAt,
            refresh: refresh && value == null && !restarted,
          ),
          cancelToken: token,
        );
      } on MarketSourceCancelled catch (_) {
        // 被取消（dispose 或被新搜索替换）：不 patch、不 notify。
        return;
      }
      if (_disposed || read != _listingRead || token.isCancelled) return;
      final MarketSearchResult? page = answer.value;
      if (page == null) {
        _patch(_state.copyWith(
          listing: fail(answer.failure ?? MarketListingFailure.fetch),
        ));
        return;
      }
      // 无进展检测：同样长度的结果 + 同样的 nextOffset = 服务端没在前进。
      requests++;
      if (page.entries.isEmpty &&
          page.nextOffset == lastNextOffset &&
          (value?.entries.length ?? 0) == lastLength) {
        _patch(_state.copyWith(listing: fail(MarketListingFailure.fetch)));
        return;
      }
      lastNextOffset = page.nextOffset;
      lastLength = (value?.entries.length ?? 0) + page.entries.length;
      if (value == null || page.fetchedAt == value.fetchedAt) {
        value = value == null
            ? page
            : MarketSearchResult(
                url: page.url,
                title: page.title,
                description: page.description,
                metadata: page.metadata,
                fetchedAt: page.fetchedAt,
                entries: <MarketListingEntry>[...value.entries, ...page.entries],
                total: page.total,
                nextOffset: page.nextOffset,
              );
      } else if (restarted) {
        _patch(_state.copyWith(listing: fail(MarketListingFailure.changed)));
        return;
      } else {
        restarted = true;
        value = null;
      }
    }
    // 循环已退出：要么拿到第一页，要么因为 limit<=0 提前 break。
    final MarketSearchResult? loaded = value;
    if (loaded == null) {
      _patch(_state.copyWith(listing: fail(MarketListingFailure.fetch)));
      return;
    }
    final DiscoverQuery declared = declaredQuery(query, loaded.metadata);
    if (!identical(declared, query)) {
      unawaited(load(url, declared, count, false));
      return;
    }
    _patch(_state.copyWith(
      listing: MarketListingState(
        url: url,
        query: query,
        status: MarketListingStatus.ready,
        value: loaded,
        answered: query,
      ),
    ));
    _patch(_state.copyWith(
      indexes: _settleIndexes(url, loaded),
    ));
  }

  /// 加载下一页（market-store.ts:356-378）。
  Future<void> loadMore() async {
    final MarketListingState? listing = _state.listing;
    if (listing == null) return;
    if (listing.status != MarketListingStatus.ready &&
        listing.status != MarketListingStatus.error) {
      return;
    }
    if (!identical(listing.answered, listing.query)) {
      // 原版比较的是 answered === query 的引用：新查询在跑时不翻页。
      if (listing.answered == null) return;
    }
    final MarketSearchResult? value = listing.value;
    if (value == null || value.nextOffset == null) return;
    final int read = ++_listingRead;
    _patch(_state.copyWith(
      listing: listing.copyWith(status: MarketListingStatus.more, failure: null),
    ));
    final MarketPageResult answer = await source.search(MarketPageRequest(
      url: listing.url,
      query: listing.query,
      offset: value.entries.length,
      limit: kMarketPageSize,
      fetchedAt: value.fetchedAt,
    ));
    if (_disposed || read != _listingRead) return;
    final MarketSearchResult? page = answer.value;
    if (page == null) {
      _failedRead = loadMore;
      _patch(_state.copyWith(
        listing: listing.copyWith(
          status: MarketListingStatus.error,
          failure: answer.failure ?? MarketListingFailure.fetch,
        ),
      ));
      return;
    }
    if (page.fetchedAt != value.fetchedAt) {
      unawaited(load(
        listing.url,
        listing.query,
        value.entries.length + kMarketPageSize,
        false,
      ));
      return;
    }
    final MarketSearchResult next = MarketSearchResult(
      url: page.url,
      title: page.title,
      description: page.description,
      metadata: page.metadata,
      fetchedAt: page.fetchedAt,
      entries: <MarketListingEntry>[...value.entries, ...page.entries],
      total: page.total,
      nextOffset: page.nextOffset,
    );
    _patch(_state.copyWith(
      listing: listing.copyWith(
        status: MarketListingStatus.ready,
        value: next,
        failure: null,
      ),
    ));
    _patch(_state.copyWith(indexes: _settleIndexes(listing.url, next)));
  }

  /// 把这次读取学到的市场标题/失败消息写回索引源列表（market-store.ts:389-401）。
  List<MarketIndexSummary> _settleIndexes(
    String url,
    MarketSearchResult value,
  ) {
    return _state.indexes.map((MarketIndexSummary index) {
      if (index.url != url) return index;
      return MarketIndexSummary(
        url: url,
        title: value.title,
        description: value.description,
      );
    }).toList();
  }

  /// 读取详细介绍（原版 readEntryDetail 的替身，DiscoverSection 的 detail 区）。
  Future<String?> readDetail(MarketListingEntry entry, String version) =>
      source.readEntryDetail(url: _state.selected ?? '', name: entry.name, version: version);

  /// 组装安装请求：与原版 install({...version.install, title, version}) 同一组字段。
  MarketInstallRequest installRequest(MarketListingEntry entry, MarketListingVersion version) =>
      MarketInstallRequest(
        name: entry.name,
        title: entryTitle(entry),
        version: version,
      );
}

// ---------------------------------------------------------------------------
// 界面原子：逐条照抄 ui-primitives 的 Button / Tag / Pill / Input / StateDot
// ---------------------------------------------------------------------------

/// 按钮视觉族：原版 ButtonVariant（ui-primitives/src/Button.tsx:9）。
enum DshButtonVariant { primary, ghost, outline }

/// 按钮尺寸：原版 md 36px / sm 28px（Button.module.css:23-34）。
enum DshButtonSize { md, sm }

/// 按钮：原版 Button.tsx:27-36 与 Button.module.css:2-83。
///
/// md 高 36、字号 14/22、内边距 0 14、圆角 --dsw-radius-md(12)；
/// sm 高 28、字号 12/18、内边距 0 10、圆角 --dsw-radius-sm(8)；
/// primary 品牌底白字；ghost 透明底；outline 用 inset 0.5px border-l3 描边。
class DshButton extends StatelessWidget {
  const DshButton({
    super.key,
    required this.label,
    this.onPressed,
    this.variant = DshButtonVariant.ghost,
    this.size = DshButtonSize.md,
    this.leading,
    this.ariaLabel,
    this.blocked = false,
  });

  final String label;
  final VoidCallback? onPressed;
  final DshButtonVariant variant;
  final DshButtonSize size;

  /// 行首 16px 图标（Buttons.module.css:78-83 的 .icon 盒）。
  final Widget? leading;

  /// 无障碍名（原版 aria-label）；也作为长按提示。
  final String? ariaLabel;

  /// 原版 .blocked：opacity .5 + not-allowed（DiscoverSection.module.css:207-210）。
  final bool blocked;

  @override
  Widget build(BuildContext context) {
    final DshPalette pal = DshPalette.of(context);
    final bool sm = size == DshButtonSize.sm;
    final bool enabled = onPressed != null && !blocked;

    Color? background;
    switch (variant) {
      case DshButtonVariant.primary:
        background = pal.businessPrimary;
      case DshButtonVariant.ghost:
        background = Colors.transparent;
      case DshButtonVariant.outline:
        background = Colors.transparent;
    }
    final Color foreground = variant == DshButtonVariant.primary
        ? pal.labelOnColor
        : pal.labelPrimary;

    final Widget child = Row(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        if (leading != null) ...<Widget>[
          SizedBox(width: 16, height: 16, child: Center(child: leading)),
          const SizedBox(width: 4),
        ],
        Text(
          label,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            fontSize: sm ? 12 : 14,
            height: sm ? 18 / 12 : 22 / 14,
            fontWeight: FontWeight.w400,
            color: foreground,
          ),
        ),
      ],
    );

    return Opacity(
      // 原版 :disabled 0.4；.blocked 0.5。
      opacity: blocked ? 0.5 : (enabled ? 1 : 0.4),
      child: Tooltip(
        message: ariaLabel ?? '',
        child: Pressable(
          enableHaptic: false,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: enabled ? onPressed : null,
            child: Container(
              height: sm ? 28 : 36,
              padding: EdgeInsets.symmetric(horizontal: sm ? 10 : 14),
              decoration: BoxDecoration(
                color: background,
                borderRadius: BorderRadius.circular(sm ? DshRadius.sm : DshRadius.md),
                // 原版 .outline：border 0.5 transparent + inset 0 0.5 border-l3。
                border: variant == DshButtonVariant.outline
                    ? Border.all(color: pal.borderL3, width: 0.5)
                    : null,
              ),
              child: Center(widthFactor: 1, child: child),
            ),
          ),
        ),
      ),
    );
  }
}

/// 原版 --dsw-alias-button-ghost-active-fill（design-platform.css:210 /
/// 暗色 :362）：亮色 neutral-bluish-100 = rgb(235,238,242)，
/// 暗色 neutral-bluish-750 = rgb(67,69,74)。DshPalette 没有这个别名，按值写常量。
Color _ghostActiveFill(bool dark) =>
    dark ? const Color(0xFF43454A) : const Color(0xFFEBEEF2);

/// 原版 --dsw-alias-button-ghost-active-border（design-platform.css:209 /
/// 暗色 :361）：亮色 neutral-bluish-500 = rgb(151,157,166)，
/// 暗色 neutral-bluish-600 = rgb(129,133,140)。
Color _ghostActiveBorder(bool dark) =>
    dark ? const Color(0xFF81858C) : const Color(0xFF979DA6);

/// 标签色调：原版 TagTone（ui-primitives/src/Tag.tsx:9-25）。
enum DshTagTone { outline, solid, neutral, quiet, success, info, warning, danger }

/// 只读胶囊标签：原版 Tag.tsx:34-42 与 Tag.module.css:4-56。
/// 圆角 999、padding 1 8、字号 11/17、w500；各 tone 只换配色。
class DshTag extends StatelessWidget {
  const DshTag({super.key, required this.label, this.tone = DshTagTone.outline});

  final String label;
  final DshTagTone tone;

  @override
  Widget build(BuildContext context) {
    final DshPalette pal = DshPalette.of(context);
    Color background = Colors.transparent;
    Color foreground = pal.labelTertiary;
    Border? border;
    switch (tone) {
      case DshTagTone.outline:
        border = Border.all(color: pal.borderL4, width: 0.5);
      case DshTagTone.solid:
        background = pal.labelPrimary;
        foreground = pal.bgLayer2;
      case DshTagTone.neutral:
        background = pal.modulePlatform;
        foreground = pal.labelSecondary;
      case DshTagTone.quiet:
        foreground = pal.labelTertiary;
      case DshTagTone.success:
        background = DshColors.success.withValues(alpha: 0.10);
        foreground = DshColors.success;
      case DshTagTone.info:
        background = pal.businessPrimary.withValues(alpha: 0.10);
        foreground = pal.businessPrimary;
      case DshTagTone.warning:
        background = DshColors.warn.withValues(alpha: 0.12);
        foreground = DshColors.warn;
      case DshTagTone.danger:
        background = DshColors.error.withValues(alpha: 0.10);
        foreground = DshColors.error;
    }
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 1),
      decoration: BoxDecoration(
        color: background,
        border: border,
        borderRadius: BorderRadius.circular(DshRadius.pill),
      ),
      child: Text(
        label,
        maxLines: 1,
        style: TextStyle(
          fontSize: 11,
          height: 17 / 11,
          fontWeight: FontWeight.w500,
          color: foreground,
        ),
      ),
    );
  }
}

/// 可选胶囊：原版 Pill.tsx:16-35 与 Pill.module.css:1-40。
/// 高 24、padding 0 8、字号 12/18、底 bg-layer-2；选中换 ghost-active 底 + 1px 内描边。
class DshPill extends StatelessWidget {
  const DshPill({super.key, required this.label, this.active = false, this.onTap});

  final String label;
  final bool active;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final DshPalette pal = DshPalette.of(context);
    final Widget body = Container(
      height: 24,
      padding: const EdgeInsets.symmetric(horizontal: 8),
      decoration: BoxDecoration(
        color: active ? _ghostActiveFill(pal.dark) : pal.bgLayer2,
        borderRadius: BorderRadius.circular(DshRadius.pill),
        // 原版 .active：inset 0 0 0 1px ghost-active-border。
        border: active
            ? Border.all(color: _ghostActiveBorder(pal.dark), width: 1)
            : null,
      ),
      child: Center(
        widthFactor: 1,
        child: Text(
          label,
          maxLines: 1,
          style: TextStyle(
            fontSize: 12,
            height: 18 / 12,
            color: active ? pal.labelPrimary : pal.labelSecondary,
          ),
        ),
      ),
    );
    if (onTap == null) return body;
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      child: body,
    );
  }
}

/// 单行输入框：原版 Input.tsx:14-23 与 Input.module.css:1-38。
/// 高 32、padding 0 8、gap 6、0.5px border-l4 描边、圆角 md、底 bg-layer-1；
/// focus 时描边换品牌主色（这里用输入焦点态表达同一件事）。
class DshInputField extends StatefulWidget {
  const DshInputField({
    super.key,
    required this.controller,
    this.placeholder,
    this.ariaLabel,
    this.leading,
    this.onChanged,
    this.onSubmitted,
    this.error = false,
    this.enabled = true,
  });

  final TextEditingController controller;
  final String? placeholder;
  final String? ariaLabel;
  final Widget? leading;
  final ValueChanged<String>? onChanged;
  final ValueChanged<String>? onSubmitted;

  /// 原版 aria-invalid：描边转错误色。
  final bool error;
  final bool enabled;

  @override
  State<DshInputField> createState() => _DshInputFieldState();
}

class _DshInputFieldState extends State<DshInputField> {
  FocusNode? _focusNode;
  bool _focused = false;

  FocusNode get _node => _focusNode ??= FocusNode()
    ..addListener(() {
      if (mounted) setState(() => _focused = _focusNode?.hasFocus ?? false);
    });

  @override
  void dispose() {
    _focusNode?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final DshPalette pal = DshPalette.of(context);
    final Color border = widget.error
        ? DshColors.error
        : _focused
            ? pal.businessPrimary
            : pal.borderL4;
    return Container(
      height: 32,
      padding: const EdgeInsets.symmetric(horizontal: 8),
      decoration: BoxDecoration(
        color: pal.bgBase,
        border: Border.all(color: border, width: 0.5),
        borderRadius: BorderRadius.circular(DshRadius.md),
      ),
      child: Row(
        children: <Widget>[
          if (widget.leading != null) ...<Widget>[
            SizedBox(
              width: 16,
              height: 16,
              child: Center(child: widget.leading),
            ),
            const SizedBox(width: 6),
          ],
          Expanded(
            child: TextField(
              controller: widget.controller,
              focusNode: _node,
              enabled: widget.enabled,
              autocorrect: false,
              enableSuggestions: false,
              textInputAction: TextInputAction.search,
              onChanged: widget.onChanged,
              onSubmitted: widget.onSubmitted,
              style: TextStyle(
                fontSize: 14,
                height: 22 / 14,
                color: pal.labelPrimary,
              ),
              decoration: InputDecoration(
                isDense: true,
                border: InputBorder.none,
                hintText: widget.placeholder,
                hintStyle: TextStyle(
                  fontSize: 14,
                  height: 22 / 14,
                  color: pal.labelTertiary,
                ),
                contentPadding: EdgeInsets.zero,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// 默认插件图形：原版 PluginArtworkDefault（ui-primitives/src/plugin-artwork.tsx:97-108）。
///
/// 36×36 viewBox 的填充路径 + 从 #54ECE7 到 #658EFF 的线性渐变。
/// 几何与渐变端点逐条照抄，仅把 SVG 换成 Flutter 的 Canvas。
class PluginArtworkDefault extends StatelessWidget {
  const PluginArtworkDefault({super.key, this.size = 36});

  final double size;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: size,
      height: size,
      child: CustomPaint(painter: const _PluginArtworkPainter()),
    );
  }
}

class _PluginArtworkPainter extends CustomPainter {
  const _PluginArtworkPainter();

  @override
  void paint(Canvas canvas, Size size) {
    final double s = size.width / 36.0;
    canvas.save();
    canvas.scale(s);
    final Path path = Path();
    // 外圈：四个圆角方块与两条连接段组成的插头轮廓（plugin-artwork.tsx:101）。
    path.moveTo(24.6294, 8.63696);
    path.cubicTo(26.2862, 8.63705, 27.6294, 9.98016, 27.6294, 11.637);
    path.lineTo(27.6294, 12.7825);
    path.cubicTo(27.6292, 14.4391, 26.2861, 15.7824, 24.6294, 15.7825);
    path.lineTo(23.4839, 15.7825);
    path.cubicTo(22.6519, 15.7825, 21.5454, 16.3459, 21.5454, 17.1778);
    path.lineTo(21.5454, 18.1573);
    path.cubicTo(21.5454, 18.7757, 22.216, 19.1966, 22.8345, 19.1965);
    path.lineTo(24.6294, 19.1965);
    path.cubicTo(26.2861, 19.1965, 27.6292, 20.5398, 27.6294, 22.1965);
    path.lineTo(27.6294, 23.9924);
    path.cubicTo(27.6292, 25.6491, 26.2861, 26.9924, 24.6294, 26.9924);
    path.lineTo(22.8345, 26.9924);
    path.cubicTo(21.1778, 26.9924, 19.8347, 25.649, 19.8345, 23.9924);
    path.lineTo(19.8345, 22.1965);
    path.cubicTo(19.8345, 21.7148, 19.4957, 21.2327, 19.014, 21.2327);
    path.lineTo(16.4792, 21.2327);
    path.cubicTo(15.7975, 21.2327, 15.3374, 22.0061, 15.3374, 22.6877);
    path.lineTo(15.3374, 23.8333);
    path.cubicTo(15.3373, 25.49, 13.9942, 26.8333, 12.3374, 26.8333);
    path.lineTo(11.1919, 26.8333);
    path.cubicTo(9.53509, 26.8333, 8.19198, 25.49, 8.19189, 23.8333);
    path.lineTo(8.19189, 22.6877);
    path.cubicTo(8.19189, 21.0309, 9.53504, 19.6877, 11.1919, 19.6877);
    path.lineTo(12.3374, 19.6877);
    path.cubicTo(13.1964, 19.6877, 14.3999, 19.0959, 14.3999, 18.2369);
    path.lineTo(14.3999, 16.0185);
    path.cubicTo(14.3999, 14.9518, 15.2646, 14.0872, 16.3312, 14.0872);
    path.lineTo(19.435, 14.0872);
    path.cubicTo(20.0596, 14.0872, 20.484, 13.4071, 20.4839, 12.7825);
    path.lineTo(20.4839, 11.637);
    path.cubicTo(20.4839, 9.98011, 21.827, 8.63696, 23.4839, 8.63696);
    path.lineTo(24.6294, 8.63696);
    path.close();
    // 左上角的圆点。
    path.moveTo(13.4116, 11.2468);
    path.cubicTo(13.4116, 12.6882, 12.2431, 13.8567, 10.8018, 13.8567);
    path.cubicTo(9.36037, 13.8567, 8.19189, 12.6882, 8.19189, 11.2468);
    path.cubicTo(8.19189, 9.80544, 9.36037, 8.63696, 10.8018, 8.63696);
    path.cubicTo(12.2431, 8.63696, 13.4116, 9.80544, 13.4116, 11.2468);
    path.close();
    final Rect bounds = const Rect.fromLTWH(8.19, 8.64, 27.63 - 8.19, 26.99 - 8.64);
    final Paint paint = Paint()
      ..shader = const LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: <Color>[Color(0xFF54ECE7), Color(0xFF658EFF)],
      ).createShader(bounds)
      ..style = PaintingStyle.fill;
    canvas.drawPath(path, paint);
    canvas.restore();
  }

  @override
  bool shouldRepaint(_PluginArtworkPainter oldDelegate) => false;
}

/// 条目图形：原版 MarketIcon（DiscoverSection.tsx:44-52）。
///
/// 有图标就画图标，缺图或加载失败回落到 [PluginArtworkDefault]。
/// 原版 <img> 可以吃 data: 与绝对 http(s) URL；本页不发网络请求，
/// 只解内联 data: URL，其余一律回落默认图形（报告里已记为已知差异）。
class MarketIcon extends StatelessWidget {
  const MarketIcon({super.key, required this.src, this.size = 36});

  final String? src;
  final double size;

  @override
  Widget build(BuildContext context) {
    final String? source = src;
    if (source == null) return PluginArtworkDefault(size: size);
    final MemoryImage? image = _dataUrlImage(source);
    if (image == null) return PluginArtworkDefault(size: size);
    return Image(
      image: image,
      width: size,
      height: size,
      fit: BoxFit.contain,
      errorBuilder: (BuildContext _, Object _, StackTrace? _) =>
          PluginArtworkDefault(size: size),
    );
  }
}

/// 解 base64 的 data: URL；不是图片型 data URL 时返回 null。
MemoryImage? _dataUrlImage(String source) {
  if (!source.startsWith('data:')) return null;
  final int comma = source.indexOf(',');
  if (comma < 0) return null;
  final String meta = source.substring(0, comma);
  if (!meta.contains('base64')) return null;
  if (!meta.contains('image/')) return null;
  try {
    final Uint8List bytes = base64Decode(source.substring(comma + 1));
    return MemoryImage(bytes);
  } catch (_) {
    // 坏掉的 data URL 只意味着没有图标，回落默认图形。
    return null;
  }
}

// ---------------------------------------------------------------------------
// 本页用到的产品图标几何（照抄 ui-primitives/src/icons/artwork.ts）
// ---------------------------------------------------------------------------

/// 图标几何：本页只用到五个产品字形，路径逐条照抄原版 artwork.ts。
///
/// 原版图标是 16×16 盒子里的 1px 描边（vector-effect: non-scaling-stroke），
/// 本仓库的 lib/dsh/icons.dart 没有这几个字形，而本任务只允许改本文件，
/// 所以在这里就地建路径，笔画口径交给 [DshIcon]（1.25，与原版 regular 同档）。
class _MarketIcons {
  _MarketIcons._();

  /// search-outline（artwork.ts:28）。
  static final Path search = Path()
    ..moveTo(6.58727, 11.8586)
    ..cubicTo(9.55061, 11.8586, 11.9529, 9.45637, 11.9529, 6.49304)
    ..cubicTo(11.9529, 3.5297, 9.55061, 1.12744, 6.58727, 1.12744)
    ..cubicTo(3.62394, 1.12744, 1.22168, 3.5297, 1.22168, 6.49304)
    ..cubicTo(1.22168, 9.45637, 3.62394, 11.8586, 6.58727, 11.8586)
    ..close()
    ..moveTo(10.2991, 10.3933)
    ..lineTo(14.7783, 14.8725);

  /// sliders-two-outline（artwork.ts:127）。
  static final Path sliders = Path()
    ..moveTo(1.5, 5)
    ..lineTo(8.5, 5)
    ..moveTo(11.5, 5)
    ..lineTo(14.5, 5)
    ..moveTo(1.5, 11)
    ..lineTo(4.5, 11)
    ..moveTo(7.5, 11)
    ..lineTo(14.5, 11)
    ..addOval(const Rect.fromLTRB(8.5, 3.5, 11.5, 6.5))
    ..addOval(const Rect.fromLTRB(4.5, 9.5, 7.5, 12.5));

  /// refresh-outline（artwork.ts:47）。
  static final Path refresh = Path()
    ..moveTo(14.5001, 8)
    ..cubicTo(14.5, 9.28552, 14.1188, 10.5422, 13.4045, 11.611)
    ..cubicTo(12.6903, 12.6799, 11.6752, 13.5129, 10.4875, 14.0049)
    ..cubicTo(9.29982, 14.4968, 7.99295, 14.6255, 6.73212, 14.3747)
    ..cubicTo(5.4713, 14.124, 4.31314, 13.505, 3.4041, 12.596)
    ..cubicTo(2.49514, 11.687, 1.87614, 10.5288, 1.62537, 9.26798)
    ..cubicTo(1.37459, 8.00716, 1.50331, 6.70028, 1.99525, 5.51261)
    ..cubicTo(2.48719, 4.32494, 3.32025, 3.30981, 4.3891, 2.59557)
    ..cubicTo(5.45795, 1.88134, 6.71458, 1.50008, 8.0001, 1.5)
    ..cubicTo(9.9001, 1.5, 11.7001, 2.3, 13.0001, 3.6)
    ..lineTo(14.5001, 5.1)
    ..moveTo(14.4999, 1.5)
    ..lineTo(14.4999, 5.1)
    ..lineTo(10.8999, 5.1);

  /// trash-outline（artwork.ts:62）。
  static final Path trash = Path()
    ..moveTo(1.28149, 3.88831)
    ..lineTo(14.7187, 3.88831)
    ..moveTo(5.41602, 3.88833)
    ..lineTo(5.41602, 2.47962)
    ..cubicTo(5.41602, 2.29282, 5.52492, 2.11366, 5.71876, 1.98157)
    ..cubicTo(5.9126, 1.84948, 6.17551, 1.77527, 6.44964, 1.77527)
    ..lineTo(9.55053, 1.77527)
    ..cubicTo(9.82466, 1.77527, 10.0876, 1.84948, 10.2814, 1.98157)
    ..cubicTo(10.4753, 2.11366, 10.5842, 2.29282, 10.5842, 2.47962)
    ..lineTo(10.5842, 3.88833)
    ..moveTo(2.57349, 3.88831)
    ..lineTo(3.19366, 13.2943)
    ..cubicTo(3.21937, 13.5502, 3.33952, 13.7872, 3.53065, 13.9593)
    ..cubicTo(3.72178, 14.1313, 3.97016, 14.2259, 4.22729, 14.2246)
    ..lineTo(11.7728, 14.2246)
    ..cubicTo(12.0299, 14.2259, 12.2783, 14.1313, 12.4694, 13.9593)
    ..cubicTo(12.6605, 13.7872, 12.7807, 13.5502, 12.8064, 13.2943)
    ..lineTo(13.4266, 3.88831)
    ..moveTo(6.44946, 6.98926)
    ..lineTo(6.44946, 11.1238)
    ..moveTo(9.55054, 6.98926)
    ..lineTo(9.55054, 11.1238);

  /// warning-outline（artwork.ts:63）。
  static final Path warning = Path()
    ..addOval(const Rect.fromLTRB(1.5, 1.5, 14.5, 14.5))
    ..moveTo(8, 4.29199)
    ..lineTo(8, 9.79199)
    ..moveTo(8, 10.708)
    ..lineTo(8, 11.708);

  static const List<double> vb = <double>[0, 0, 16, 16];
}

// ---------------------------------------------------------------------------
// 尺寸与样式常量（逐条来自 DiscoverSection.module.css）
// ---------------------------------------------------------------------------

/// 卡片图标框里图形的大小：原版 ICON = 36（DiscoverSection.tsx:28）。
const double kMarketArtworkSize = 36;

/// 图标框：48×48，0.5px border-l3，圆角 lg（CSS L122-132）。
const double kMarketIconFrame = 48;

// ---------------------------------------------------------------------------
// 条目卡片
// ---------------------------------------------------------------------------

/// 图标框：原版 .icon（DiscoverSection.module.css:122-132）。
class _MarketIconFrame extends StatelessWidget {
  const _MarketIconFrame({required this.src, required this.pal});

  final String? src;
  final DshPalette pal;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: kMarketIconFrame,
      height: kMarketIconFrame,
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(DshRadius.lg),
        border: Border.all(color: pal.borderL3, width: 0.5),
      ),
      child: Center(
        child: MarketIcon(src: src, size: kMarketArtworkSize),
      ),
    );
  }
}

/// 条目当前状态下的那一个动作：原版 EntryAction（DiscoverSection.tsx:102-135）。
///
/// 有更新目标 → 更新；已装 → ghost 状态按钮（已安装 / 有新版本 / 随 DSH 提供）；
/// 未装且版本不兼容 → 禁用 outline「安装」+ 提示；否则 outline「安装」。
class _EntryAction extends StatelessWidget {
  const _EntryAction({
    required this.entry,
    required this.title,
    required this.pal,
    required this.onInstall,
    required this.onUpdate,
    required this.onOpenInstalled,
  });

  final MarketListingEntry entry;
  final String title;
  final DshPalette pal;
  final void Function(MarketListingVersion version) onInstall;
  final void Function(MarketListingVersion version) onUpdate;
  final VoidCallback? onOpenInstalled;

  @override
  Widget build(BuildContext context) {
    final MarketListingVersion? target = updateTarget(entry);
    if (target != null) {
      return DshButton(
        label: MarketCopy.update,
        size: DshButtonSize.sm,
        variant: DshButtonVariant.outline,
        ariaLabel: _copy(MarketCopy.updateTitle, <String, String>{
          'name': title,
          'version': target.version,
        }),
        onPressed: () => onUpdate(target),
      );
    }
    final MarketListingVersion version = presentedVersion(entry);
    final MarketInstallationStatus status = entry.installation.status;
    if (status != MarketInstallationStatus.notInstalled) {
      final String label = switch (status) {
        MarketInstallationStatus.updateAvailable => MarketCopy.statusUpdate,
        MarketInstallationStatus.provided => MarketCopy.statusProvided,
        MarketInstallationStatus.installed ||
        MarketInstallationStatus.differentVersion =>
          MarketCopy.statusInstalled,
        MarketInstallationStatus.notInstalled => MarketCopy.install,
      };
      return DshButton(
        label: label,
        size: DshButtonSize.sm,
        variant: DshButtonVariant.ghost,
        ariaLabel: _copy(MarketCopy.openInstalled, <String, String>{'name': title}),
        onPressed: onOpenInstalled,
      );
    }
    if (!version.compatibility.compatible && !version.compatibility.exempted) {
      return Tooltip(
        message: _copy(MarketCopy.noCompatibleVersion, <String, String>{
          'runtime': version.compatibility.runtimeVersion ?? '',
        }),
        child: DshButton(
          label: MarketCopy.install,
          size: DshButtonSize.sm,
          variant: DshButtonVariant.outline,
          ariaLabel: _copy(MarketCopy.installTitle, <String, String>{'name': title}),
          blocked: true,
        ),
      );
    }
    return DshButton(
      label: MarketCopy.install,
      size: DshButtonSize.sm,
      variant: DshButtonVariant.outline,
      ariaLabel: _copy(MarketCopy.installTitle, <String, String>{'name': title}),
      onPressed: () => onInstall(version),
    );
  }
}

/// 一张条目卡：原版 EntryCard（DiscoverSection.tsx:137-168）。
///
/// 48 图标框 + 14 gap + 主列（标题行 / 描述 / 元信息）+ 尾部动作。
/// 卡片自身圆角 xl、padding 8、左右各 -8 外扩（CSS L106-120）。
class _EntryCard extends StatelessWidget {
  const _EntryCard({
    required this.entry,
    required this.pal,
    required this.labels,
    required this.dateFormatter,
    required this.onOpen,
    required this.onInstall,
    required this.onUpdate,
    required this.onOpenInstalled,
  });

  final MarketListingEntry entry;
  final DshPalette pal;
  final List<DisplayDeclaration<MarketDeclaration>> labels;
  final MarketDateFormatter dateFormatter;
  final VoidCallback onOpen;
  final void Function(MarketListingVersion version) onInstall;
  final void Function(MarketListingVersion version) onUpdate;
  final VoidCallback? onOpenInstalled;

  @override
  Widget build(BuildContext context) {
    final String title = entryTitle(entry);
    final MarketListingVersion version = presentedVersion(entry);
    final String date =
        formatMarketDate(version.publishTimestamp, MarketDateStyle.medium, dateFormatter);
    final List<DisplayDeclaration<MarketDeclaration>> shown = labels
        .where((DisplayDeclaration<MarketDeclaration> l) =>
            entry.metadata.labels.contains(l.id))
        .toList();
    final String meta = entry.author == null
        ? _copy(MarketCopy.entryMeta, <String, String>{
            'version': version.version,
            'date': date,
          })
        : _copy(MarketCopy.entryMetaAuthor, <String, String>{
            'version': version.version,
            'author': entry.author ?? '',
            'date': date,
          });
    return Container(
      // 原版 .card：margin 0 -8px + padding 8px（CSS L110-113），让卡片底色
      // 比列表内容左右各宽 8px。Flutter 的 Container 不接受负 margin，
      // 这里改为列表左右各留 12（20 - 8）+ 卡片自身 padding 8，正文落点与原版一致，
      // 只有卡片底色左右各少 8px —— 已在报告「已知差异」里记录。
      margin: const EdgeInsets.symmetric(vertical: 1),
      padding: const EdgeInsets.all(8),
      decoration: BoxDecoration(borderRadius: BorderRadius.circular(DshRadius.xl)),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: <Widget>[
          _MarketIconFrame(src: entry.icon, pal: pal),
          const SizedBox(width: 14),
          Expanded(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                // .titleRow：可换行、gap 8（CSS L146-152）。
                Wrap(
                  spacing: 8,
                  runSpacing: 2,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: <Widget>[
                    Pressable(
                      enableHaptic: false,
                      child: GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onTap: onOpen,
                        child: Text(
                          title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          // .cardOpen：14/20 w500（CSS L155-170）。
                          style: TextStyle(
                            fontSize: 14,
                            height: 20 / 14,
                            fontWeight: FontWeight.w500,
                            color: pal.labelPrimary,
                          ),
                        ),
                      ),
                    ),
                    for (final DisplayDeclaration<MarketDeclaration> l in shown)
                      DshTag(label: l.title),
                  ],
                ),
                if (entry.description != null) ...<Widget>[
                  const SizedBox(height: 2),
                  Text(
                    resolveMarketText(entry.description),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    // .description：13/18，clamp 1（CSS L188-196）。
                    style: TextStyle(
                      fontSize: 13,
                      height: 18 / 13,
                      color: pal.labelTertiary,
                    ),
                  ),
                ],
                const SizedBox(height: 2),
                Text(
                  meta,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  // .meta：12/18 tertiary（CSS L49-53）。
                  style: TextStyle(
                    fontSize: 12,
                    height: 18 / 12,
                    color: pal.labelTertiary,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          // .cardEnd：gap 8（CSS L198-205）。
          _EntryAction(
            entry: entry,
            title: title,
            pal: pal,
            onInstall: onInstall,
            onUpdate: onUpdate,
            onOpenInstalled: onOpenInstalled,
          ),
        ],
      ),
    );
  }
}

/// 版本列表的一行：原版 VersionRow（DiscoverSection.tsx:171-216）。
class _VersionRow extends StatelessWidget {
  const _VersionRow({
    required this.entry,
    required this.version,
    required this.title,
    required this.pal,
    required this.dateFormatter,
    required this.onInstall,
    required this.onUpdate,
  });

  final MarketListingEntry entry;
  final MarketListingVersion version;
  final String title;
  final DshPalette pal;
  final MarketDateFormatter dateFormatter;
  final void Function(MarketListingVersion version) onInstall;
  final void Function(MarketListingVersion version) onUpdate;

  @override
  Widget build(BuildContext context) {
    final bool current = entry.installation.installedVersion == version.version;
    final MarketCompatibility compatibility = version.compatibility;
    final bool accepted = installable(compatibility);
    final String meta = compatibility.compatible
        ? formatMarketDate(
            version.publishTimestamp, MarketDateStyle.medium, dateFormatter)
        : compatibility.exempted
            ? MarketCopy.exempted
            : _copy(MarketCopy.incompatible, <String, String>{
                'runtime': compatibility.runtimeVersion ?? '',
                'range': compatibility.requirements.values.join(' '),
              });
    return Container(
      // .versionRow：padding 8 0、gap 8、下边框 0.5 border-l2（CSS L379-386）。
      padding: const EdgeInsets.symmetric(vertical: 8),
      decoration: BoxDecoration(
        border: Border(bottom: BorderSide(color: pal.borderL2, width: 0.5)),
      ),
      child: Row(
        children: <Widget>[
          Expanded(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Wrap(
                  spacing: 8,
                  runSpacing: 2,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: <Widget>[
                    Text(
                      version.version,
                      // .strong：14/20 w500（CSS L55-60）。
                      style: TextStyle(
                        fontSize: 14,
                        height: 20 / 14,
                        fontWeight: FontWeight.w500,
                        color: pal.labelPrimary,
                      ),
                    ),
                    if (version.version == entry.defaultVersion)
                      const DshTag(label: MarketCopy.versionDefault, tone: DshTagTone.info),
                    if (prerelease(version.version))
                      const DshTag(label: MarketCopy.versionPrerelease, tone: DshTagTone.neutral),
                    if (current)
                      const DshTag(label: MarketCopy.versionInstalled, tone: DshTagTone.success),
                    if (!compatibility.compatible)
                      DshTag(
                        label: compatibility.exempted
                            ? MarketCopy.versionExempted
                            : MarketCopy.versionIncompatible,
                        tone: DshTagTone.warning,
                      ),
                  ],
                ),
                const SizedBox(height: 2),
                Text(
                  meta,
                  style: TextStyle(
                    fontSize: 12,
                    height: 18 / 12,
                    color: pal.labelTertiary,
                  ),
                ),
              ],
            ),
          ),
          if (accepted && version.update)
            DshButton(
              label: MarketCopy.update,
              size: DshButtonSize.sm,
              ariaLabel: _copy(MarketCopy.updateTitle, <String, String>{
                'name': title,
                'version': version.version,
              }),
              onPressed: () => onUpdate(version),
            ),
          // 安装永远不覆盖已装副本，只有更新会替换它（TSX L207）。
          if (accepted &&
              entry.installation.status == MarketInstallationStatus.notInstalled)
            DshButton(
              label: MarketCopy.install,
              size: DshButtonSize.sm,
              ariaLabel: _copy(MarketCopy.installVersionTitle, <String, String>{
                'name': title,
                'version': version.version,
              }),
              onPressed: () => onInstall(version),
            ),
        ],
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// 条目页：原版 EntryDetail（DiscoverSection.tsx:218-310）
// ---------------------------------------------------------------------------

/// 一条来源事实的本地化标签：原版 FACT_KEYS（DiscoverSection.tsx:36-42）。
String _factLabel(String kind) {
  switch (kind) {
    case 'package':
      return MarketCopy.factPackage;
    case 'registry':
      return MarketCopy.factRegistry;
    case 'repository':
      return MarketCopy.factRepository;
    case 'commit':
      return MarketCopy.factCommit;
    case 'directory':
      return MarketCopy.factDirectory;
    default:
      return kind;
  }
}

/// 事实表的一行：左标签、右值（CSS .facts div，L318-342）。
class _FactRow extends StatelessWidget {
  const _FactRow({
    required this.label,
    required this.value,
    required this.pal,
    this.code = false,
    this.onOpenLink,
  });

  final String label;
  final String value;
  final DshPalette pal;

  /// 代码样式（等宽、浅底、圆角 4，CSS L344-351）。
  final bool code;

  /// 超链接样式（品牌色，CSS L441-445）；给了就画成可点。
  final VoidCallback? onOpenLink;

  @override
  Widget build(BuildContext context) {
    final Widget valueWidget = code
        ? Container(
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
            decoration: BoxDecoration(
              color: pal.modulePlatform,
              borderRadius: BorderRadius.circular(DshRadius.xs),
            ),
            child: Text(
              value,
              textAlign: TextAlign.end,
              style: TextStyle(
                fontFamily: DshFonts.code,
                fontSize: 12,
                height: 18 / 12,
                color: pal.labelPrimary,
              ),
            ),
          )
        : Text(
            value,
            textAlign: TextAlign.end,
            style: TextStyle(
              fontSize: 13,
              height: 20 / 13,
              color: onOpenLink == null ? pal.labelPrimary : pal.businessPrimary,
            ),
          );
    final Widget body = Container(
      constraints: const BoxConstraints(minHeight: 44),
      padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 8),
      decoration: BoxDecoration(
        border: Border(bottom: BorderSide(color: pal.borderL2, width: 0.5)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: <Widget>[
          Text(
            label,
            style: TextStyle(
              fontSize: 13,
              height: 20 / 13,
              color: pal.labelSecondary,
            ),
          ),
          const SizedBox(width: 16),
          Expanded(child: Align(alignment: Alignment.centerRight, child: valueWidget)),
        ],
      ),
    );
    if (onOpenLink == null) return body;
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onOpenLink,
      child: body,
    );
  }
}

/// 提醒条：原版 .notice（CSS L78-95）。warn-tertiary 底、12/18 secondary 字、
/// warn-primary 的图标。
class _MarketNotice extends StatelessWidget {
  const _MarketNotice({required this.text, required this.pal});

  final String text;
  final DshPalette pal;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
      decoration: BoxDecoration(
        color: DshColors.warn.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(DshRadius.md),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Padding(
            padding: const EdgeInsets.only(top: 2),
            child: DshIcon(
              path: _MarketIcons.warning,
              viewBox: _MarketIcons.vb,
              size: 14,
              color: DshColors.warn,
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              text,
              style: TextStyle(
                fontSize: 12,
                height: 18 / 12,
                color: pal.labelSecondary,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// 条目页的长介绍：原版 PluginDetailSection（PluginDetailSection.tsx:25-46）。
///
/// 原版经 remote.pluginMarket.readEntryDetail 取该版本的 Markdown，交给
/// DetailDocument 渲染；读取中显示 detailLoading，失败显示 detailFailed。
/// 这里走注入的 PluginMarketSource.readEntryDetail，成功时把 Markdown 当正文画。
class _MarketDetailDocument extends StatefulWidget {
  const _MarketDetailDocument({
    required this.source,
    required this.url,
    required this.name,
    required this.version,
    required this.pal,
  });

  final PluginMarketSource source;
  final String url;
  final String name;
  final String version;
  final DshPalette pal;

  @override
  State<_MarketDetailDocument> createState() => _MarketDetailDocumentState();
}

class _MarketDetailDocumentState extends State<_MarketDetailDocument> {
  String? _markdown;
  bool _loading = true;
  bool _failed = false;

  @override
  void initState() {
    super.initState();
    unawaited(_read());
  }

  Future<void> _read() async {
    try {
      final String? markdown = await widget.source.readEntryDetail(
        url: widget.url,
        name: widget.name,
        version: widget.version,
      );
      if (!mounted) return;
      setState(() {
        _markdown = markdown;
        _loading = false;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _failed = true;
        _loading = false;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final DshPalette pal = widget.pal;
    if (_loading) {
      return Text(
        MarketCopy.detailLoading,
        style: TextStyle(fontSize: 13, height: 20 / 13, color: pal.labelTertiary),
      );
    }
    if (_failed) {
      return Text(
        MarketCopy.detailFailed,
        style: TextStyle(fontSize: 13, height: 20 / 13, color: DshColors.error),
      );
    }
    final String? markdown = _markdown;
    if (markdown == null || markdown.isEmpty) {
      // 原版：没有详细介绍就整块不渲染（PluginDetailSection.tsx:46 的 null）。
      return const SizedBox.shrink();
    }
    return Text(
      markdown,
      style: TextStyle(fontSize: 14, height: 24 / 14, color: pal.labelSecondary),
    );
  }
}

/// 条目页：原版 EntryDetail。
class _EntryDetail extends StatelessWidget {
  const _EntryDetail({
    required this.entry,
    required this.listing,
    required this.pal,
    required this.dateFormatter,
    required this.source,
    required this.onBack,
    required this.onInstall,
    required this.onUpdate,
    required this.onOpenInstalled,
    required this.onOpenLink,
  });

  final MarketListingEntry entry;
  final MarketSearchResult listing;
  final DshPalette pal;
  final MarketDateFormatter dateFormatter;
  final PluginMarketSource source;
  final VoidCallback onBack;
  final void Function(MarketListingVersion version) onInstall;
  final void Function(MarketListingVersion version) onUpdate;
  final VoidCallback? onOpenInstalled;
  final void Function(String url) onOpenLink;

  @override
  Widget build(BuildContext context) {
    final String title = entryTitle(entry);
    final MarketListingVersion version = presentedVersion(entry);
    final String date = formatMarketDate(
        version.publishTimestamp, MarketDateStyle.long, dateFormatter);
    final String? categoryId = entry.metadata.category;
    final MarketDeclaration? category =
        categoryId == null ? null : listing.metadata.categories[categoryId];
    final List<DisplayDeclaration<MarketDeclaration>> labels =
        displayDeclarations<MarketDeclaration>(
      listing.metadata.labels,
      resolveMarketText,
    ).where((DisplayDeclaration<MarketDeclaration> l) =>
        entry.metadata.labels.contains(l.id)).toList();
    final MarketCompatibility compatibility = version.compatibility;
    final List<SourceFact> facts = sourceFacts(entry.name, version);
    final MarketRepository? repository = entry.repository;
    final String? homepage = entry.homepage;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        // 返回面包屑：原版 .crumb（CSS L242-269），chevron 顺时针转 90 度。
        Pressable(
          enableHaptic: false,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: onBack,
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                Transform.rotate(
                  angle: math.pi / 2,
                  child: DshIcon(
                    path: DshIcons.chevronDown,
                    viewBox: DshIcons.chevronDownVb,
                    size: 14,
                    color: pal.labelTertiary,
                  ),
                ),
                const SizedBox(width: 6),
                Text(
                  MarketCopy.backToList,
                  style: TextStyle(
                    fontSize: 12.5,
                    height: 18 / 12.5,
                    color: pal.labelTertiary,
                  ),
                ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 16),
        // .detailHead：48 图标 + 14 gap + 主列 + 动作（CSS L271-282）。
        Row(
          crossAxisAlignment: CrossAxisAlignment.center,
          children: <Widget>[
            _MarketIconFrame(src: entry.icon, pal: pal),
            const SizedBox(width: 14),
            Expanded(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Wrap(
                    spacing: 8,
                    runSpacing: 2,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: <Widget>[
                      Text(
                        title,
                        // .detailTitle：20/28 w500（CSS L277-282）。
                        style: TextStyle(
                          fontSize: 20,
                          height: 28 / 20,
                          fontWeight: FontWeight.w500,
                          color: pal.labelPrimary,
                        ),
                      ),
                      DshTag(label: version.version, tone: DshTagTone.neutral),
                    ],
                  ),
                  if (title != entry.name)
                    Text(
                      entry.name,
                      style: TextStyle(
                        fontSize: 12,
                        height: 18 / 12,
                        color: pal.labelTertiary,
                      ),
                    ),
                ],
              ),
            ),
            const SizedBox(width: 8),
            _EntryAction(
              entry: entry,
              title: title,
              pal: pal,
              onInstall: onInstall,
              onUpdate: onUpdate,
              onOpenInstalled: onOpenInstalled,
            ),
          ],
        ),
        if (entry.description != null) ...<Widget>[
          const SizedBox(height: 16),
          // .detailDescription：14/22 secondary（CSS L284-290）。
          Text(
            resolveMarketText(entry.description),
            style: TextStyle(
              fontSize: 14,
              height: 22 / 14,
              color: pal.labelSecondary,
            ),
          ),
        ],
        if (!compatibility.compatible) ...<Widget>[
          const SizedBox(height: 16),
          _MarketNotice(
            pal: pal,
            text: compatibility.exempted
                ? MarketCopy.exempted
                : _copy(MarketCopy.incompatible, <String, String>{
                    'runtime': compatibility.runtimeVersion ?? '',
                    'range': compatibility.requirements.values.join(' '),
                  }),
          ),
        ],
        // .detailDocument：margin-top 16（CSS L299-305）。
        Padding(
          padding: const EdgeInsets.only(top: 16),
          child: _MarketDetailDocument(
            source: source,
            url: listing.url,
            name: entry.name,
            version: version.version,
            pal: pal,
          ),
        ),
        // 版本段：.detailSection 的 gap 12 + margin-top 16（CSS L292-297）。
        const SizedBox(height: 32),
        Text(
          MarketCopy.versionsTitle,
          style: TextStyle(
            fontSize: 14,
            height: 20 / 14,
            fontWeight: FontWeight.w500,
            color: pal.labelPrimary,
          ),
        ),
        const SizedBox(height: 12),
        for (final MarketListingVersion item in entry.versions)
          _VersionRow(
            entry: entry,
            version: item,
            title: title,
            pal: pal,
            dateFormatter: dateFormatter,
            onInstall: onInstall,
            onUpdate: onUpdate,
          ),
        // 来源段。
        const SizedBox(height: 32),
        Text(
          MarketCopy.factSource,
          style: TextStyle(
            fontSize: 14,
            height: 20 / 14,
            fontWeight: FontWeight.w500,
            color: pal.labelPrimary,
          ),
        ),
        const SizedBox(height: 12),
        if (entry.author != null)
          _FactRow(label: MarketCopy.factAuthor, value: entry.author ?? '', pal: pal),
        if (homepage != null)
          _FactRow(
            label: MarketCopy.factHomepage,
            value: homepage,
            pal: pal,
            onOpenLink: () => onOpenLink(homepage),
          ),
        if (repository != null)
          _FactRow(
            label: MarketCopy.factSourceCode,
            value: repository.directory == null
                ? repository.url
                : '${repository.url}  ${repository.directory}',
            pal: pal,
            onOpenLink: () => onOpenLink(repository.url),
          ),
        for (final SourceFact fact in facts)
          _FactRow(label: _factLabel(fact.kind), value: fact.value, pal: pal, code: true),
        _FactRow(label: MarketCopy.factPublished, value: date, pal: pal),
        if (category != null)
          _FactRow(
            label: MarketCopy.factCategory,
            value: resolveMarketText(category.title),
            pal: pal,
          ),
        if (labels.isNotEmpty)
          _FactRow(
            label: MarketCopy.factLabels,
            value: labels.map((DisplayDeclaration<MarketDeclaration> l) => l.title).join('、'),
            pal: pal,
          ),
        _FactRow(
          label: MarketCopy.factMarket,
          value: resolveMarketText(listing.title),
          pal: pal,
        ),
      ],
    );
  }
}

// ---------------------------------------------------------------------------
// 对话框：原版 Modal（ui-primitives/src/Modal.tsx:50-96 + Modal.module.css）
// ---------------------------------------------------------------------------

/// 居中对话框：遮罩 + 卡片。尺寸照原版 .dialog：宽 min(380, 100%)、
/// 圆角 panel(28)、底 bg-layer-2、header 22 24 12、body 0 24、footer 0 24。
class _MarketDialog extends StatelessWidget {
  const _MarketDialog({
    required this.title,
    required this.closeLabel,
    required this.pal,
    required this.onClose,
    this.description,
    this.body,
    this.footer,
    this.maxWidth,
  });

  final String title;
  final String closeLabel;
  final DshPalette pal;
  final VoidCallback onClose;
  final String? description;
  final Widget? body;
  final Widget? footer;

  /// 原版市场页给自己两个对话框加的宽度上限 min(480px, 100vw-32px)。
  final double? maxWidth;

  @override
  Widget build(BuildContext context) {
    final double vw = MediaQuery.sizeOf(context).width;
    final double width = maxWidth == null
        ? math.min(380, vw - 48)
        : math.min(maxWidth!, vw - 32);
    return Stack(
      children: <Widget>[
        // .mask：全屏遮罩 + 点击关闭。
        Positioned.fill(
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: onClose,
            child: ColoredBox(color: Colors.black.withValues(alpha: 0.32)),
          ),
        ),
        Center(
          child: SingleChildScrollView(
            primary: false,
            padding: const EdgeInsets.symmetric(vertical: 24),
            child: Container(
              width: width,
              decoration: BoxDecoration(
                color: pal.bgLayer2,
                borderRadius: BorderRadius.circular(DshRadius.panel),
                boxShadow: <BoxShadow>[
                  BoxShadow(
                    color: Colors.black.withValues(alpha: 0.18),
                    blurRadius: 32,
                    offset: const Offset(0, 12),
                  ),
                ],
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[
                  // .header：padding 22 24 12，标题 16/24 w500，右侧 28×28 关闭。
                  Padding(
                    padding: const EdgeInsets.fromLTRB(24, 22, 24, 12),
                    child: Row(
                      children: <Widget>[
                        Expanded(
                          child: Text(
                            title,
                            style: TextStyle(
                              fontSize: 16,
                              height: 24 / 16,
                              fontWeight: FontWeight.w500,
                              color: pal.labelPrimary,
                            ),
                          ),
                        ),
                        Pressable(
                          enableHaptic: false,
                          child: GestureDetector(
                            behavior: HitTestBehavior.opaque,
                            onTap: onClose,
                            child: SizedBox(
                              width: 28,
                              height: 28,
                              child: Center(
                                child: DshIcon(
                                  path: DshIcons.close,
                                  viewBox: DshIcons.closeVb,
                                  size: 14,
                                  color: pal.labelSecondary,
                                ),
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                  if (description != null && description!.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.fromLTRB(24, 0, 24, 0),
                      child: Text(
                        description!,
                        style: TextStyle(
                          fontSize: 14,
                          height: 22 / 14,
                          color: pal.labelPrimary,
                        ),
                      ),
                    ),
                  if (body != null)
                    Padding(
                      padding: const EdgeInsets.fromLTRB(24, 20, 24, 0),
                      child: body,
                    ),
                  if (footer != null)
                    Padding(
                      padding: const EdgeInsets.fromLTRB(24, 20, 24, 24),
                      child: footer,
                    )
                  else
                    const SizedBox(height: 24),
                ],
              ),
            ),
          ),
        ),
      ],
    );
  }
}

// ---------------------------------------------------------------------------
// 索引源对话框：原版 SourcesDialog（DiscoverSection.tsx:312-355）
// ---------------------------------------------------------------------------

/// 索引源编辑对话框。
class _SourcesDialog extends StatefulWidget {
  const _SourcesDialog({
    required this.controller,
    required this.pal,
    required this.onClose,
  });

  final PluginMarketController controller;
  final DshPalette pal;
  final VoidCallback onClose;

  @override
  State<_SourcesDialog> createState() => _SourcesDialogState();
}

class _SourcesDialogState extends State<_SourcesDialog> {
  late final TextEditingController _draft =
      TextEditingController(text: widget.controller.state.draft);

  @override
  void dispose() {
    _draft.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final DshPalette pal = widget.pal;
    final PluginMarketState state = widget.controller.state;
    final MarketSourceFailure? failure = state.sourceFailure;
    return _MarketDialog(
      title: MarketCopy.sourcesTitle,
      closeLabel: MarketCopy.close,
      description: MarketCopy.sourcesDescription,
      pal: pal,
      maxWidth: 480,
      onClose: widget.onClose,
      body: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          if (state.indexes.isNotEmpty)
            for (final MarketIndexSummary index in state.indexes)
              Container(
                padding: const EdgeInsets.symmetric(vertical: 8),
                decoration: BoxDecoration(
                  border: Border(
                    bottom: BorderSide(color: pal.borderL2, width: 0.5),
                  ),
                ),
                child: Row(
                  children: <Widget>[
                    Expanded(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: <Widget>[
                          Text(
                            indexLabel(index, resolveMarketText),
                            style: TextStyle(
                              fontSize: 14,
                              height: 20 / 14,
                              fontWeight: FontWeight.w500,
                              color: pal.labelPrimary,
                            ),
                          ),
                          Text(
                            index.url,
                            style: TextStyle(
                              fontSize: 12,
                              height: 18 / 12,
                              color: pal.labelTertiary,
                            ),
                          ),
                          if (index.error != null)
                            Text(
                              index.error!,
                              style: TextStyle(
                                fontSize: 12,
                                height: 18 / 12,
                                color: DshColors.error,
                              ),
                            ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 8),
                    // 原版：ghost + 13px 垃圾桶图标。
                    DshButton(
                      size: DshButtonSize.sm,
                      label: '',
                      leading: DshIcon(
                        path: _MarketIcons.trash,
                        viewBox: _MarketIcons.vb,
                        size: 13,
                        color: pal.labelSecondary,
                      ),
                      ariaLabel: _copy(MarketCopy.removeSourceNamed,
                          <String, String>{'url': index.url}),
                      onPressed: state.saving
                          ? null
                          : () => widget.controller.removeSource(index.url),
                    ),
                  ],
                ),
              ),
          const SizedBox(height: 8),
          // .sourceForm：输入框 flex + 右侧添加按钮（CSS L395-404）。
          Row(
            children: <Widget>[
              Expanded(
                child: DshInputField(
                  controller: _draft,
                  placeholder: MarketCopy.sourcePlaceholder,
                  ariaLabel: MarketCopy.sourceUrl,
                  error: failure == MarketSourceFailure.invalid ||
                      failure == MarketSourceFailure.duplicate,
                  enabled: !state.saving,
                  onChanged: (String v) => widget.controller.editDraft(v),
                ),
              ),
              const SizedBox(width: 8),
              DshButton(
                label: MarketCopy.addSource,
                size: DshButtonSize.sm,
                variant: DshButtonVariant.primary,
                leading: DshIcon(
                  path: DshIcons.plus,
                  viewBox: DshIcons.plusVb,
                  size: 13,
                  color: pal.labelOnColor,
                ),
                onPressed: state.saving || state.draft.trim().isEmpty
                    ? null
                    : widget.controller.addSource,
              ),
            ],
          ),
          if (failure != null) ...<Widget>[
            const SizedBox(height: 8),
            Text(
              _sourceFailureText(failure),
              style: TextStyle(
                fontSize: 13,
                height: 20 / 13,
                color: DshColors.error,
              ),
            ),
          ],
          const SizedBox(height: 12),
          _MarketNotice(pal: pal, text: MarketCopy.sourcesTrust),
        ],
      ),
    );
  }
}

/// 索引源保存失败的一句话：原版 sourceFailureText（DiscoverSection.tsx:54-61）。
String _sourceFailureText(MarketSourceFailure failure) {
  switch (failure) {
    case MarketSourceFailure.invalid:
      return MarketCopy.sourceInvalid;
    case MarketSourceFailure.duplicate:
      return MarketCopy.sourceDuplicate;
    case MarketSourceFailure.unavailable:
      return MarketCopy.sourceUnavailable;
    case MarketSourceFailure.other:
      return MarketCopy.sourceFailed;
  }
}

// ---------------------------------------------------------------------------
// 安装确认对话框：原版 ConfirmDialog（DiscoverSection.tsx:357-396）
// ---------------------------------------------------------------------------

/// 选中的安装目标。
class _InstallChoice {
  const _InstallChoice({required this.entry, required this.version});

  final MarketListingEntry entry;
  final MarketListingVersion version;
}

/// 安装确认：标题「安装「name」？」+ 图标/标题/版本 + 来源事实 + 两条提醒 + 取消/安装。
class _ConfirmDialog extends StatelessWidget {
  const _ConfirmDialog({
    required this.choice,
    required this.pal,
    required this.onCancel,
    required this.onConfirm,
  });

  final _InstallChoice choice;
  final DshPalette pal;
  final VoidCallback onCancel;
  final VoidCallback onConfirm;

  @override
  Widget build(BuildContext context) {
    final MarketListingEntry entry = choice.entry;
    final MarketListingVersion version = choice.version;
    final String title = entryTitle(entry);
    return _MarketDialog(
      title: _copy(MarketCopy.confirmTitle, <String, String>{'name': title}),
      closeLabel: MarketCopy.close,
      pal: pal,
      onClose: onCancel,
      body: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          // .confirmHead：48 图标 + 14 gap + 标题/版本（CSS L406-410）。
          Row(
            children: <Widget>[
              _MarketIconFrame(src: entry.icon, pal: pal),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text(
                      title,
                      style: TextStyle(
                        fontSize: 14,
                        height: 20 / 14,
                        fontWeight: FontWeight.w500,
                        color: pal.labelPrimary,
                      ),
                    ),
                    Text(
                      version.version,
                      style: TextStyle(
                        fontSize: 12,
                        height: 18 / 12,
                        color: pal.labelTertiary,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          if (entry.author != null)
            _FactRow(label: MarketCopy.factAuthor, value: entry.author ?? '', pal: pal),
          for (final SourceFact fact in sourceFacts(entry.name, version))
            _FactRow(label: _factLabel(fact.kind), value: fact.value, pal: pal, code: true),
          if (!version.compatibility.compatible) ...<Widget>[
            const SizedBox(height: 12),
            _MarketNotice(pal: pal, text: MarketCopy.exempted),
          ],
          const SizedBox(height: 12),
          _MarketNotice(pal: pal, text: MarketCopy.installTrust),
        ],
      ),
      footer: Row(
        mainAxisAlignment: MainAxisAlignment.end,
        children: <Widget>[
          DshButton(
            label: MarketCopy.cancel,
            variant: DshButtonVariant.outline,
            onPressed: onCancel,
          ),
          const SizedBox(width: 8),
          DshButton(
            label: MarketCopy.install,
            variant: DshButtonVariant.primary,
            onPressed: onConfirm,
          ),
        ],
      ),
    );
  }
}

/// 菜单锚点：点触发器在它下方弹出 [DshMenuPanel]，点别处关闭。
///
/// 为什么不用 menu.dart 的 DshMenuAnchor：它内部的 MenuAnchor 自带一个滚动视图，
/// 与 DshMenuPanel 自己的 SingleChildScrollView 同时抢 PrimaryScrollController，
/// 打开菜单时抛「attached to more than one ScrollPosition」。menu.dart 不在本任务
/// 的写域内，所以这里直接用同一个 DshMenuPanel / DshMenuItem 复现原版面板与行样式，
/// 只把定位改成 Overlay 手动摆放。
class _MarketMenuAnchor extends StatelessWidget {
  const _MarketMenuAnchor({
    required this.pal,
    required this.items,
    required this.child,
  });

  final DshPalette pal;
  final List<DshMenuEntry> items;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return Builder(
      builder: (BuildContext ctx) => GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () => _open(ctx),
        child: child,
      ),
    );
  }

  void _open(BuildContext ctx) {
    final RenderBox? box = ctx.findRenderObject() as RenderBox?;
    if (box == null) return;
    final Offset topLeft = box.localToGlobal(Offset.zero);
    final double height = box.size.height;
    final double screen = MediaQuery.sizeOf(ctx).width;
    showDialog<void>(
      context: ctx,
      barrierColor: Colors.transparent,
      barrierDismissible: true,
      builder: (BuildContext dialogCtx) {
        return Stack(
          children: <Widget>[
            Positioned(
              left: topLeft.dx,
              top: topLeft.dy + height + 4,
              child: DshMenuPanel(
                pal: pal,
                maxWidth: math.max(120, screen - topLeft.dx - 12),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: <Widget>[
                    for (final DshMenuEntry it in items) ...[
                      if (it.dividerBefore)
                        Padding(
                          padding: const EdgeInsets.symmetric(vertical: 4),
                          child: Container(
                            height: 0.5,
                            color: pal.borderL1,
                          ),
                        ),
                      DshMenuItem(
                        pal: pal,
                        label: it.label,
                        description: it.description,
                        selected: it.selected,
                        iconPath: it.iconPath,
                        iconViewBox: it.iconViewBox,
                        onTap: () {
                          Navigator.of(dialogCtx).pop();
                          it.onTap();
                        },
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ],
        );
      },
    );
  }
}
// ---------------------------------------------------------------------------
// 骨架屏：原版 ListSkeleton（DiscoverSection.tsx:398-412）
// ---------------------------------------------------------------------------

/// 4 张骨架卡：48×48 方块 + 标题条 + 描述条；呼吸透明度 2s。
/// 色值取 --dsw-alias-bg-skeleton（design-platform.css:192 亮色 rgba(0,0,0,.04) /
/// :344 暗色 rgba(255,255,255,.08)）。
class _ListSkeleton extends StatefulWidget {
  const _ListSkeleton({required this.label, required this.pal});

  final String label;
  final DshPalette pal;

  @override
  State<_ListSkeleton> createState() => _ListSkeletonState();
}

class _ListSkeletonState extends State<_ListSkeleton>
    with SingleTickerProviderStateMixin {
  late final AnimationController _c = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 2000),
  );

  @override
  void initState() {
    super.initState();
    _c.repeat(reverse: true);
  }

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final Color fill = widget.pal.dark
        ? const Color(0x14FFFFFF)
        : const Color(0x0A000000);
    final List<Widget> cards = <Widget>[
      for (int i = 0; i < 4; i++)
        Container(
          margin: const EdgeInsets.symmetric(vertical: 1),
          padding: const EdgeInsets.all(8),
          child: Row(
            children: <Widget>[
              Container(
                width: kMarketIconFrame,
                height: kMarketIconFrame,
                decoration: BoxDecoration(
                  color: fill,
                  borderRadius: BorderRadius.circular(DshRadius.lg),
                ),
              ),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    // .skeletonBar 高 12、margin 4 0、圆角 xs；
                    // .skeletonTitle 宽 min(144, 60%)、.skeletonDescription min(280, 85%)。
                    Container(
                      height: 12,
                      width: 144,
                      margin: const EdgeInsets.symmetric(vertical: 4),
                      decoration: BoxDecoration(
                        color: fill,
                        borderRadius: BorderRadius.circular(DshRadius.xs),
                      ),
                    ),
                    Container(
                      height: 12,
                      width: 280,
                      margin: const EdgeInsets.symmetric(vertical: 4),
                      decoration: BoxDecoration(
                        color: fill,
                        borderRadius: BorderRadius.circular(DshRadius.xs),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
    ];
    if (reduceMotionOf(context)) {
      // 原版 prefers-reduced-motion: reduce 时 animation: none（CSS L437-439）。
      return Column(children: cards);
    }
    return FadeTransition(
      opacity: Tween<double>(begin: 0.6, end: 1).animate(
        // 原版 2s cubic-bezier(0.36, 0, 0.64, 1)，关键帧 1 / 0.6 / 1。
        CurvedAnimation(parent: _c, curve: Curves.easeInOut),
      ),
      child: Column(children: cards),
    );
  }
}

// ---------------------------------------------------------------------------
// 浏览态：原版 Browser（DiscoverSection.tsx:427-592）
// ---------------------------------------------------------------------------

/// 浏览态：工具栏 + 分类胶囊 + 失败条 + 卡片列表 / 空态。
class _MarketBrowser extends StatefulWidget {
  const _MarketBrowser({
    required this.controller,
    required this.source,
    required this.pal,
    required this.actions,
    required this.onOpenLink,
  });

  final PluginMarketController controller;
  final PluginMarketSource source;
  final DshPalette pal;
  final PluginMarketActions actions;
  final void Function(String url) onOpenLink;

  @override
  State<_MarketBrowser> createState() => _MarketBrowserState();
}

class _MarketBrowserState extends State<_MarketBrowser> {
  late final TextEditingController _search = TextEditingController(
    text: widget.controller.state.listing?.query.text ?? '',
  );
  MarketListingEntry? _opened;
  MarketInstallFailure? _installFailure;

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final DshPalette pal = widget.pal;
    final PluginMarketState state = widget.controller.state;
    final MarketListingState? listing = state.listing;
    if (listing == null) return const SizedBox.shrink();

    final MarketSearchResult? value = listing.value;
    // 重载时会用最新结果刷新已打开的条目（TSX L453）。
    final MarketListingEntry? opened = _opened == null
        ? null
        : value?.entries.firstWhere(
              (MarketListingEntry e) => e.name == _opened!.name,
              orElse: () => _opened!,
            ) ??
            _opened;
    if (opened != null && value != null) {
      return _EntryDetail(
        entry: opened,
        listing: value,
        pal: pal,
        dateFormatter: widget.controller.dateFormat,
        source: widget.source,
        onBack: () => setState(() => _opened = null),
        onInstall: (MarketListingVersion v) =>
            _confirmInstall(_InstallChoice(entry: opened, version: v)),
        onUpdate: (MarketListingVersion v) => _startUpdate(opened, v),
        onOpenInstalled: widget.actions.openInstalled == null
            ? null
            : () => widget.actions.openInstalled!(opened.name),
        onOpenLink: widget.onOpenLink,
      );
    }

    final DiscoverQuery query = listing.query;
    final MarketSort sort = query.sort;
    final MarketIndexSummary? selected = state.indexes
        .where((MarketIndexSummary i) => i.url == listing.url)
        .firstOrNull;
    final String market = selected == null
        ? listing.url
        : indexLabel(selected, resolveMarketText);

    // 声明表：value 为空时三组都是空（TSX L447-451）。
    final List<DisplayDeclaration<MarketDeclaration>> categories =
        value == null
            ? const <DisplayDeclaration<MarketDeclaration>>[]
            : displayDeclarations<MarketDeclaration>(
                value.metadata.categories, resolveMarketText);
    final List<DisplayDeclaration<MarketDeclaration>> labels = value == null
        ? const <DisplayDeclaration<MarketDeclaration>>[]
        : displayDeclarations<MarketDeclaration>(
            value.metadata.labels, resolveMarketText);
    final List<DisplayDeclaration<MarketSortKeyDeclaration>> sortKeys =
        value == null
            ? const <DisplayDeclaration<MarketSortKeyDeclaration>>[]
            : displayDeclarations<MarketSortKeyDeclaration>(
                value.metadata.sortKeys, resolveMarketText);

    // 排序菜单项：无文字时不出现「最佳匹配」（TSX L465-470）。
    final List<MapEntry<String, String>> sortOptions =
        <MapEntry<String, String>>[
      if (query.text.trim().isNotEmpty)
        const MapEntry<String, String>('relevance', MarketCopy.sortRelevance),
      const MapEntry<String, String>('index', MarketCopy.sortDefault),
      const MapEntry<String, String>('published', MarketCopy.sortPublished),
      for (final DisplayDeclaration<MarketSortKeyDeclaration> item in sortKeys)
        MapEntry<String, String>('key:${item.id}', item.title),
    ];
    final String sortName = sortOptions
        .firstWhere(
          (MapEntry<String, String> o) => o.key == sortMenuId(sort),
          orElse: () => sortOptions.first,
        )
        .value;
    final bool directed =
        sort.kind == MarketSortKind.published || sort.kind == MarketSortKind.key;
    final bool busy =
        listing.status == MarketListingStatus.loading && value != null;
    final int labelCount = query.labels.length;

    void chooseSort(String id) {
      if (id == 'direction') {
        if (!directed) return;
        widget.controller.search(query.copyWith(
          sort: sort.kind == MarketSortKind.published
              ? MarketSort.published(sort.direction == 'asc' ? 'desc' : 'asc')
              : MarketSort.key(
                  id: sort.id,
                  direction: sort.direction == 'asc' ? 'desc' : 'asc',
                ),
        ));
        return;
      }
      if (id == 'index') {
        widget.controller.search(query.copyWith(sort: const MarketSort.index()));
        return;
      }
      if (id == 'relevance') {
        widget.controller
            .search(query.copyWith(sort: const MarketSort.relevance()));
        return;
      }
      if (id == 'published') {
        widget.controller.search(
            query.copyWith(sort: const MarketSort.published('desc')));
        return;
      }
      for (final DisplayDeclaration<MarketSortKeyDeclaration> key in sortKeys) {
        if ('key:${key.id}' != id) continue;
        widget.controller.search(query.copyWith(
          sort: MarketSort.key(id: key.id, direction: key.declaration.order),
        ));
      }
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        // .toolbar：flex wrap、gap 8（CSS L10-15）。
        Wrap(
          spacing: 8,
          runSpacing: 8,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: <Widget>[
            // 索引源菜单（TSX L497-511）。
            _MarketMenuAnchor(
              pal: pal,
              items: <DshMenuEntry>[
                for (final MarketIndexSummary index in state.indexes)
                  DshMenuEntry(
                    label: indexLabel(index, resolveMarketText),
                    selected: state.selected == index.url,
                    onTap: () => widget.controller.select(index.url),
                  ),
                DshMenuEntry.action(
                  label: MarketCopy.manageSources,
                  onTap: widget.controller.toggleSources,
                  iconPath: _MarketIcons.sliders,
                  iconViewBox: _MarketIcons.vb,
                ),
              ],
              child: SizedBox(
                // .marketButton：max-width 240（CSS L17-21）。
                width: 200,
                child: Row(
                  children: <Widget>[
                    Flexible(
                      child: Text(
                        market,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 12,
                          height: 18 / 12,
                          fontWeight: FontWeight.w500,
                          color: pal.labelPrimary,
                        ),
                      ),
                    ),
                    const SizedBox(width: 2),
                    DshIcon(
                      path: DshIcons.chevronDown,
                      viewBox: DshIcons.chevronDownVb,
                      size: 12,
                      color: pal.labelSecondary,
                    ),
                  ],
                ),
              ),
            ),
            // 搜索框：flex、min-width 120（CSS L29-32，TSX L512-513）。
            SizedBox(
              width: math.max(120, MediaQuery.sizeOf(context).width - 250),
              child: DshInputField(
                controller: _search,
                placeholder: MarketCopy.search,
                ariaLabel: MarketCopy.search,
                leading: DshIcon(
                  path: _MarketIcons.search,
                  viewBox: _MarketIcons.vb,
                  size: 14,
                  color: pal.labelTertiary,
                ),
                onChanged: (String text) => widget.controller.searchTyped(
                    widget.controller.state.listing!.query, text),
                onSubmitted: (String text) => widget.controller.search(
                    withText(widget.controller.state.listing!.query, text)),
              ),
            ),
            // 标签过滤菜单：声明里有标签才出现（TSX L514-527）。
            if (labels.isNotEmpty)
              _MarketMenuAnchor(
                pal: pal,
                items: <DshMenuEntry>[
                  for (final DisplayDeclaration<MarketDeclaration> item in labels)
                    DshMenuEntry(
                      label: item.title,
                      selected: query.labels.contains(item.id),
                      onTap: () {
                        final List<String> next = query.labels.contains(item.id)
                            ? query.labels
                                .where((String l) => l != item.id)
                                .toList()
                            : <String>[...query.labels, item.id];
                        widget.controller.search(query.copyWith(labels: next));
                      },
                    ),
                ],
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    DshIcon(
                      path: _MarketIcons.sliders,
                      viewBox: _MarketIcons.vb,
                      size: 13,
                      color: pal.labelSecondary,
                    ),
                    const SizedBox(width: 4),
                    Text(
                      labelCount == 0
                          ? MarketCopy.filter
                          : _copy(MarketCopy.filterCount,
                              <String, String>{'count': '$labelCount'}),
                      style: TextStyle(
                        fontSize: 12,
                        height: 18 / 12,
                        color: pal.labelPrimary,
                      ),
                    ),
                  ],
                ),
              ),
            // 排序菜单（TSX L528-539）。
            _MarketMenuAnchor(
              pal: pal,
              items: <DshMenuEntry>[
                for (final MapEntry<String, String> option in sortOptions)
                  DshMenuEntry(
                    label: option.value,
                    selected: option.key == sortMenuId(sort),
                    onTap: () => chooseSort(option.key),
                  ),
                if (directed)
                  DshMenuEntry.action(
                    label: sort.direction == 'asc'
                        ? MarketCopy.switchToDescending
                        : MarketCopy.switchToAscending,
                    onTap: () => chooseSort('direction'),
                  ),
              ],
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  Text(
                    _copy(MarketCopy.sortBy, <String, String>{'sort': sortName}),
                    style: TextStyle(
                      fontSize: 12,
                      height: 18 / 12,
                      color: pal.labelPrimary,
                    ),
                  ),
                  const SizedBox(width: 2),
                  DshIcon(
                    path: DshIcons.chevronDown,
                    viewBox: DshIcons.chevronDownVb,
                    size: 12,
                    color: pal.labelSecondary,
                  ),
                ],
              ),
            ),
            // 刷新：忙碌时是 ongoing 状态点，否则是 refresh 图标（TSX L540-543）。
            Tooltip(
              message: MarketCopy.refresh,
              child: Pressable(
                enableHaptic: false,
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: listing.status == MarketListingStatus.loading
                      ? null
                      : widget.controller.refresh,
                  child: SizedBox(
                    width: 28,
                    height: 28,
                    child: Center(
                      child: busy
                          ? const DshStateDot(state: DshStateDotState.ongoing)
                          : DshIcon(
                              path: _MarketIcons.refresh,
                              viewBox: _MarketIcons.vb,
                              size: 14,
                              color: pal.labelSecondary,
                            ),
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
        // 分类胶囊：声明里有分类才出现（TSX L545-558）。
        if (categories.isNotEmpty) ...<Widget>[
          const SizedBox(height: 16),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: <Widget>[
              DshPill(
                label: MarketCopy.allCategories,
                active: query.category == null,
                onTap: () =>
                    widget.controller.search(query.copyWith(category: null)),
              ),
              for (final DisplayDeclaration<MarketDeclaration> item in categories)
                DshPill(
                  label: item.title,
                  active: query.category == item.id,
                  onTap: () =>
                      widget.controller.search(query.copyWith(category: item.id)),
                ),
            ],
          ),
        ],
        // 列表失败条：错误点 + 固定文案 + 重试（TSX L559-566）。
        if (listing.failure != null) ...<Widget>[
          const SizedBox(height: 16),
          Row(
            children: <Widget>[
              const DshStateDot(state: DshStateDotState.error),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  _listingFailureText(listing.failure!),
                  style: TextStyle(
                    fontSize: 13,
                    height: 20 / 13,
                    color: DshColors.error,
                  ),
                ),
              ),
              const SizedBox(width: 10),
              DshButton(
                label: MarketCopy.retry,
                size: DshButtonSize.sm,
                variant: DshButtonVariant.outline,
                onPressed: widget.controller.retry,
              ),
            ],
          ),
        ],
        const SizedBox(height: 16),
        if (_installFailure != null) ...<Widget>[
          Container(
            padding: const EdgeInsets.fromLTRB(14, 10, 14, 10),
            decoration: BoxDecoration(
              color: DshColors.error.withValues(alpha: 0.08),
              borderRadius: BorderRadius.circular(DshRadius.lg),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(
                  MarketCopy.installFailedTitle,
                  style: TextStyle(
                    fontSize: 13,
                    height: 18 / 13,
                    fontWeight: FontWeight.w500,
                    color: DshColors.error,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  _installFailure!.text,
                  maxLines: 6,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontFamily: DshFonts.code,
                    fontSize: 11,
                    height: 16 / 11,
                    color: DshColors.error,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 12),
        ],
        if (value == null)
          listing.status == MarketListingStatus.loading
              ? _ListSkeleton(label: MarketCopy.loading, pal: pal)
              : const SizedBox.shrink()
        else if (value.total == 0)
          Text(
            // 结果与它回答的查询一起发布（TSX L570-571）。
            unfiltered(listing.answered ?? query)
                ? MarketCopy.emptyIndex
                : MarketCopy.noMatches,
            style: TextStyle(
              fontSize: 13,
              height: 20 / 13,
              color: pal.labelTertiary,
            ),
          )
        else ...<Widget>[
          for (final MarketListingEntry entry in value.entries)
            _EntryCard(
              entry: entry,
              pal: pal,
              labels: labels,
              dateFormatter: widget.controller.dateFormat,
              onOpen: () => setState(() => _opened = entry),
              onInstall: (MarketListingVersion v) =>
                  _confirmInstall(_InstallChoice(entry: entry, version: v)),
              onUpdate: (MarketListingVersion v) => _startUpdate(entry, v),
              onOpenInstalled: widget.actions.openInstalled == null
                  ? null
                  : () => widget.actions.openInstalled!(entry.name),
            ),
          if (value.nextOffset != null) ...<Widget>[
            const SizedBox(height: 8),
            Center(
              child: DshButton(
                label: MarketCopy.showMore,
                size: DshButtonSize.sm,
                variant: DshButtonVariant.outline,
                onPressed: listing.status == MarketListingStatus.ready
                    ? widget.controller.more
                    : null,
              ),
            ),
          ],
        ],
      ],
    );
  }

  /// 安装确认：原版把选中的选择交给 ConfirmDialog（TSX L627）。
  void _confirmInstall(_InstallChoice choice) {
    showDialog<void>(
      context: context,
      barrierColor: Colors.transparent,
      builder: (BuildContext ctx) => _ConfirmDialog(
        choice: choice,
        pal: widget.pal,
        onCancel: () => Navigator.of(ctx).pop(),
        onConfirm: () {
          Navigator.of(ctx).pop();
          unawaited(_runInstall(choice));
        },
      ),
    );
  }

  /// 更新：原版不弹确认，直接交回 Plugins 页的对话框并立刻更新（TSX L628-629）。
  void _startUpdate(MarketListingEntry entry, MarketListingVersion version) {
    unawaited(_runInstall(_InstallChoice(entry: entry, version: version)));
  }

  /// 真正发起安装并把失败落到页面上（原版 install 由 Plugins 页承接）。
  Future<void> _runInstall(_InstallChoice choice) async {
    final MarketInstallRequest request =
        widget.controller.installRequest(choice.entry, choice.version);
    try {
      await widget.actions.install(request);
    } catch (error) {
      final MarketInstallFailure failure =
          MarketInstallFailure(message: error.toString());
      if (widget.actions.onInstallFailed?.call(choice.entry.name, failure) ==
          true) {
        return;
      }
      if (!mounted) return;
      setState(() => _installFailure = failure);
    }
  }
}

/// 列表失败的一句话：原版 FAILURE_KEYS（DiscoverSection.tsx:30-34）。
String _listingFailureText(MarketListingFailure failure) {
  switch (failure) {
    case MarketListingFailure.fetch:
      return MarketCopy.readFailed;
    case MarketListingFailure.invalid:
      return MarketCopy.readInvalid;
    case MarketListingFailure.changed:
      return MarketCopy.readChanged;
  }
}

// ---------------------------------------------------------------------------
// 页面外壳：原版 DiscoverSection（DiscoverSection.tsx:595-644）
// ---------------------------------------------------------------------------

/// 插件市场（Discover）页。
///
/// 原版是 Plugins 页上的一个 tab：插件市场包 src/client/index.ts:55-58 把
/// DiscoverSection 注册进 'plugins.tab' 槽、id 为 'discover'，标签取字典 title（「发现」）。
///
/// 传入 [source]（市场数据源）与 [actions]（安装动作）即可工作；两者都由调用方
/// 注入，本页不发网络请求。原版依据：market-store.ts:172-175 的 ctx.remote 与
/// DiscoverSection.tsx:629 的 install/update 回调。
class PluginMarketPage extends StatefulWidget {
  const PluginMarketPage({
    super.key,
    required this.source,
    required this.actions,
    this.dateFormatter,
    this.onOpenLink,
    this.showHeader = true,
  });

  /// 市场数据源（原版 remote.pluginMarket 的替身）。
  final PluginMarketSource source;

  /// 安装/更新动作（原版 tab props 上的 install/update/openPackage）。
  final PluginMarketActions actions;

  /// 日期格式器；缺省用 [defaultMarketDateFormat]。
  final MarketDateFormatter? dateFormatter;

  /// 打开外部链接（主页 / 源码仓库）；缺省不响应。
  final void Function(String url)? onOpenLink;

  /// 是否画本页自己的标题行（原版 tab 标签「发现」）。
  final bool showHeader;

  @override
  State<PluginMarketPage> createState() => _PluginMarketPageState();
}

class _PluginMarketPageState extends State<PluginMarketPage> {
  late final PluginMarketController _controller = PluginMarketController(
    source: widget.source,
    dateFormatter: widget.dateFormatter,
  );

  @override
  void initState() {
    super.initState();
    _controller.addListener(_onChanged);
    // 首次渲染读一次索引源（TSX L601 的 useEffect(() => props.ensure())）。
    _controller.ensure();
  }

  void _onChanged() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    _controller.removeListener(_onChanged);
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final DshPalette pal = DshPalette.of(context);
    final PluginMarketState state = _controller.state;

    Widget body;
    if (state.status == MarketLoadStatus.idle ||
        state.status == MarketLoadStatus.loading) {
      // TSX L603-604：idle / loading 都画骨架。
      body = _ListSkeleton(label: MarketCopy.loading, pal: pal);
    } else if (state.status == MarketLoadStatus.error) {
      // TSX L605-611：索引源读取失败。
      body = Row(
        children: <Widget>[
          const DshStateDot(state: DshStateDotState.error),
          const SizedBox(width: 6),
          Expanded(
            child: Text(
              MarketCopy.sourcesFailed,
              style: TextStyle(
                fontSize: 13,
                height: 20 / 13,
                color: DshColors.error,
              ),
            ),
          ),
          const SizedBox(width: 10),
          DshButton(
            label: MarketCopy.retry,
            size: DshButtonSize.sm,
            variant: DshButtonVariant.outline,
            onPressed: _controller.reload,
          ),
        ],
      );
    } else if (state.listing == null) {
      // TSX L612-622：一个索引源都没有的空态。
      body = Padding(
        // .empty：padding 64 0、居中、gap 8（CSS L216-234）。
        padding: const EdgeInsets.symmetric(vertical: 64),
        child: Column(
          children: <Widget>[
            const PluginArtworkDefault(size: 48),
            const SizedBox(height: 16),
            Text(
              MarketCopy.emptyTitle,
              textAlign: TextAlign.center,
              // .emptyTitle：14/20 w500、margin 8 0 0。
              style: TextStyle(
                fontSize: 14,
                height: 20 / 14,
                fontWeight: FontWeight.w500,
                color: pal.labelPrimary,
              ),
            ),
            const SizedBox(height: 8),
            Text(
              MarketCopy.emptyDescription,
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 13,
                height: 20 / 13,
                color: pal.labelTertiary,
              ),
            ),
            const SizedBox(height: 16),
            DshButton(
              label: MarketCopy.addFirstSource,
              size: DshButtonSize.sm,
              variant: DshButtonVariant.primary,
              leading: DshIcon(
                path: DshIcons.plus,
                viewBox: DshIcons.plusVb,
                size: 13,
                color: pal.labelOnColor,
              ),
              onPressed: _controller.toggleSources,
            ),
          ],
        ),
      );
    } else {
      body = _MarketBrowser(
        controller: _controller,
        source: widget.source,
        pal: pal,
        actions: widget.actions,
        onOpenLink: widget.onOpenLink ?? (String _) {},
      );
    }

    // 原版 633-643：section 内依次是 body、SourcesDialog、ConfirmDialog。
    final Widget section = SingleChildScrollView(
      // 页面自己持有一个滚动视图；primary: false 避免与外层（对话框内）的
      // Scrollbar 争用同一个 PrimaryScrollController。
      primary: false,
      // .section：flex column、gap 16（CSS L4-8）。
      // 原版页 padding 是 0 20px，卡片再用 -8 负外边距外扩；Flutter 不支持负 margin，
      // 所以这里左右取 12（= 20 - 8），卡片自身 padding 8，正文落点仍是 20。
      padding: const EdgeInsets.fromLTRB(12, 0, 12, 48),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          if (widget.showHeader) ...[
            Padding(
              padding: const EdgeInsets.only(top: 28, bottom: 16),
              child: Text(
                MarketCopy.title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                // 页标题：20/28 w500（与插件页 pageTitle 同档）。
                style: TextStyle(
                  fontSize: 20,
                  height: 28 / 20,
                  fontWeight: FontWeight.w500,
                  color: pal.labelPrimary,
                ),
              ),
            ),
          ],
          body,
        ],
      ),
    );

    return Scaffold(
      backgroundColor: pal.bgBase,
      body: SafeArea(
        child: Stack(
          children: <Widget>[
            Positioned.fill(child: section),
            // 原版 SourcesDialog 用 Modal 常驻渲染，open 由 state.editing 控制
            // （TSX L318 open={state.editing}）。
            if (state.editing)
              Positioned.fill(
                child: _SourcesDialog(
                  controller: _controller,
                  pal: pal,
                  onClose: _controller.toggleSources,
                ),
              ),
          ],
        ),
      ),
    );
  }
}

