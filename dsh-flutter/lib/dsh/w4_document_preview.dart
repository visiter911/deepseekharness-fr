/// 文档预览的查看器选择、后缀匹配、二进制判定、已更新/自动刷新状态。
///
/// 原版依据：
///   * 候选计算：`dsh-client-ui-sidebar-documentpreview/src/client/TextPreview.tsx:81-88`
///     （candidates / selected）；排序 `document/registry.ts:41-54`
///     （`matchingDocumentPreviews`：priority band → 后缀长的先 → 注册顺序）；
///   * 后缀匹配：`document/suffix.ts:11-36`（normalizeSuffix / documentFileName /
///     matchedSuffixLength，复合后缀如 `tar.gz` 支持）；
///   * 二进制不可预览名单：`document/unviewable.ts:10-37`；
///   * 菜单出现条件：`TextPreview.tsx:300-317`（candidates 多于一个才给）；
///   * 纯文本兜底：`text/index.ts:15-17`（`extensions: []`、`priority: 'builtin'`）；
///   * 已更新判定与自动刷新：`TextPreview.tsx:188-201`；
///   * 状态字段：`store.ts:33-64` 的 `TextTabState`。
library;

import 'w4_locale.dart';

/// 内容加载方式（`registry.ts:6`）。
enum W4LoadMode {
  /// 分页读文本（纯文本查看器）。
  textPages,

  /// 整块读字节（图片 / PDF）。
  bytesComplete,

  /// 由渲染器自己取内容（Office / Excel）。
  renderer,
}

/// 一个查看器实现（`registry.ts:9-33` 的 `DocumentPreviewDefinition`）。
class W4ViewerDef {
  const W4ViewerDef({
    required this.id,
    this.extensions = const <String>[],
    this.binaryExtensions = const <String>[],
    this.builtin = false,
    required this.title,
    this.loading = W4LoadMode.textPages,
    this.wrap = false,
    this.sourceLines = false,
  });

  /// 唯一实现名，也是文档槽的 key。
  final String id;

  /// 不带点的后缀；允许 `tar.gz` 这种复合后缀。
  final List<String> extensions;

  /// `extensions` 里字节不可当文本读的那些后缀（`registry.ts:14-19`）。
  final List<String> binaryExtensions;

  /// `priority: 'builtin'`（`registry.ts:21`，排序时排在 extension 之后）。
  final bool builtin;

  /// 本地化实现名（`registry.ts:23`）。
  final String title;

  final W4LoadMode loading;

  /// 是否消费换行偏好（`registry.ts:27`）。
  final bool wrap;

  /// 是否支持源码行锚点（`registry.ts:32`）。
  final bool sourceLines;
}

/// 纯文本兜底的注册 id（逐字照抄 `text/index.ts:8`）。
const String kW4PlainBodyId =
    '@deepseek-ai/dsh-client-ui-sidebar-documentpreview/text';

/// 原版 `textBodyDefinition()`（`text/index.ts:15-17`）：`extensions: []`、
/// `priority: 'builtin'`、`loading: 'text-pages'`、`wrap: true`、`sourceLines: true`，
/// title 绑到 `t('viewer.text')`。
const W4ViewerDef kW4PlainTextViewer = W4ViewerDef(
  id: kW4PlainBodyId,
  builtin: true,
  title: kW4ViewerText,
  loading: W4LoadMode.textPages,
  wrap: true,
  sourceLines: true,
);

/// `normalizeSuffix`（`document/suffix.ts:11-13`）：小写并去前导点。
String w4NormalizeSuffix(String extension) {
  final String lower = extension.toLowerCase();
  return lower.startsWith('.') ? lower.substring(1) : lower;
}

/// `documentFileName`（`document/suffix.ts:20-23`）：反斜杠当分隔符，取最后一段并小写。
String w4DocumentFileName(String path) {
  final String normalized = path.replaceAll(r'\', '/').toLowerCase();
  return normalized.substring(normalized.lastIndexOf('/') + 1);
}

/// `matchedSuffixLength`（`document/suffix.ts:31-36`）：最长的匹配后缀长度，0 表示不匹配。
int w4MatchedSuffixLength(String name, List<String> extensions) {
  int best = 0;
  for (final String extension in extensions) {
    final String norm = w4NormalizeSuffix(extension);
    if (name.endsWith('.$norm') && norm.length > best) best = norm.length;
  }
  return best;
}

/// `matchingDocumentPreviews`（`registry.ts:41-54`）：
/// 外部/扩展实现先（rank 1），再按后缀长度倒序，再按注册顺序。
List<W4ViewerDef> w4MatchingPreviews(List<W4ViewerDef> defs, String path) {
  final String name = w4DocumentFileName(path);
  final List<_W4Ranked> ranked = <_W4Ranked>[];
  for (int i = 0; i < defs.length; i++) {
    final W4ViewerDef d = defs[i];
    ranked.add(_W4Ranked(d, i,
        rank: d.builtin ? 0 : 1,
        length: w4MatchedSuffixLength(name, d.extensions)));
  }
  ranked.removeWhere((_W4Ranked c) => c.length <= 0);
  ranked.sort((_W4Ranked a, _W4Ranked b) {
    if (a.rank != b.rank) return b.rank - a.rank;
    if (a.length != b.length) return b.length - a.length;
    return a.order - b.order;
  });
  return ranked.map((_W4Ranked c) => c.def).toList();
}

/// `binaryDocumentPath`（`registry.ts:62-68`）：有没有实现把这个后缀声明成二进制。
bool w4BinaryDocumentPath(List<W4ViewerDef> defs, String path) {
  final String name = w4DocumentFileName(path);
  for (final W4ViewerDef d in defs) {
    if (w4MatchedSuffixLength(name, d.binaryExtensions) > 0) return true;
  }
  return false;
}

/// 已知二进制容器后缀、且没有任何渲染器认领的名单
/// （`document/unviewable.ts:10-28`，逐项照抄）。
const List<String> kW4UnviewableBinaryExtensions = <String>[
  // video
  'mp4', 'mov', 'avi', 'mkv', 'webm', 'flv', 'wmv', 'm4v',
  // audio
  'mp3', 'wav', 'flac', 'ogg', 'm4a', 'aac', 'wma', 'opus',
  // archives
  'zip', 'gz', 'tgz', 'bz2', 'xz', 'zst', '7z', 'rar', 'tar', 'jar',
  // office 文档；key 刻意不在表里（与可读的 key/凭据文件冲突）
  'doc', 'docx', 'xls', 'xlsx', 'ppt', 'pptx', 'odt', 'ods', 'odp', 'pages',
  'numbers',
  // 可执行文件与编译产物
  'exe', 'dll', 'so', 'dylib', 'bin', 'o', 'class', 'pyc', 'wasm',
  // 字体
  'ttf', 'otf', 'woff', 'woff2', 'eot',
  // 磁盘镜像与数据库
  'dmg', 'iso', 'img', 'sqlite', 'db',
  // 设计稿与没有渲染器的图片格式
  'psd', 'ai', 'sketch', 'tiff', 'tif', 'heic', 'heif', 'avif',
];

/// `unviewableBinaryPath`（`document/unviewable.ts:35-37`）。
bool w4UnviewableBinaryPath(String path) =>
    w4MatchedSuffixLength(
      w4DocumentFileName(path),
      kW4UnviewableBinaryExtensions,
    ) >
    0;

/// 一条菜单项（id + 显示名）。
class W4MenuOption {
  const W4MenuOption({required this.id, required this.label});
  final String id;
  final String label;
}

/// 一个文件在预览页上能选的全部查看器与最终选中的那个。
class W4PreviewChoice {
  const W4PreviewChoice({
    required this.candidates,
    required this.selected,
    required this.unviewable,
    required this.offerOpenWith,
  });

  /// 可切换的全部查看器（`TextPreview.tsx:81-87` 的 candidates）。
  final List<W4ViewerDef> candidates;

  /// 当前选中的那个；null = 已知二进制且无人认领（只给「无法预览」空态）。
  final W4ViewerDef? selected;

  /// 是否落在「已知二进制容器、无渲染器」名单（`TextPreview.tsx:230`）。
  final bool unviewable;

  /// 是否显示「打开方式」菜单（candidates 多于一个，`TextPreview.tsx:300`）。
  final bool offerOpenWith;

  /// 「打开方式」菜单项：id → 显示名（`TextPreview.tsx:309`）。
  List<W4MenuOption> get menuItems => candidates
      .map((W4ViewerDef d) => W4MenuOption(id: d.id, label: d.title))
      .toList();
}

/// 逐行实现 `TextPreview.tsx:81-88` 的候选/选中计算：
///
/// ```text
/// matched = matchingDocumentPreviews(definitions, file.path)
/// if (matched.length > 0 && binaryDocumentPath(definitions, file.path)) return matched
/// if (matched.length === 0 && unviewable) return matched
/// fallback = definitions.find(d => d.id === PLAIN_BODY_ID)
/// return fallback === undefined ? matched : [...matched, fallback]
/// ```
///
/// [rendererId] 是用户在「打开方式」里手选过的实现 id（`state.rendererId`，
/// `TextPreview.tsx:88`）；缺席或指向不在候选里的实现时回落到第一个候选。
W4PreviewChoice w4PreviewChoice(
  List<W4ViewerDef> definitions,
  String path, {
  String? rendererId,
}) {
  final bool unviewable = w4UnviewableBinaryPath(path);
  final List<W4ViewerDef> matched = w4MatchingPreviews(definitions, path);
  List<W4ViewerDef> candidates;
  if (matched.isNotEmpty && w4BinaryDocumentPath(definitions, path)) {
    candidates = matched;
  } else if (matched.isEmpty && unviewable) {
    candidates = matched;
  } else {
    W4ViewerDef? fallback;
    for (final W4ViewerDef d in definitions) {
      if (d.id == kW4PlainBodyId) {
        fallback = d;
        break;
      }
    }
    candidates = fallback == null
        ? matched
        : <W4ViewerDef>[...matched, fallback];
  }
  W4ViewerDef? selected;
  for (final W4ViewerDef c in candidates) {
    if (c.id == rendererId) {
      selected = c;
      break;
    }
  }
  selected ??= candidates.isEmpty ? null : candidates.first;
  return W4PreviewChoice(
    candidates: candidates,
    selected: selected,
    unviewable: unviewable,
    offerOpenWith: candidates.length > 1,
  );
}

/// 预览页空态文案：已知二进制且无人认领时给「该格式文件暂时无法预览」
/// （`TextPreview.tsx:230-243`），否则 null。
String? w4UnsupportedLine(W4PreviewChoice choice) =>
    choice.selected == null && choice.unviewable ? kW4UnsupportedFile : null;

/// 预览页的「已更新 / 自动刷新」状态，字段名与 `store.ts:33-64` 对齐。
class W4TextTabState {
  const W4TextTabState({
    this.autoRefresh = true,
    this.version,
    this.observedVersion,
    this.loading = false,
    this.wrap = true,
  });

  /// 自动刷新开关，新开一份时为 true（`store.ts:77`）。
  final bool autoRefresh;

  /// 已加载内容所属的文件版本；未读过为 null（`store.ts:47`）。
  final String? version;

  /// 本次读取开始时看到元数据版本（`store.ts:49`）。
  final String? observedVersion;

  /// 有一页在读（`store.ts:55`）。
  final bool loading;

  /// 长行是否折行（`store.ts:61`）。
  final bool wrap;

  W4TextTabState copyWith({
    bool? autoRefresh,
    String? version,
    String? observedVersion,
    bool? loading,
    bool? wrap,
  }) =>
      W4TextTabState(
        autoRefresh: autoRefresh ?? this.autoRefresh,
        version: version ?? this.version,
        observedVersion: observedVersion ?? this.observedVersion,
        loading: loading ?? this.loading,
        wrap: wrap ?? this.wrap,
      );
}

/// `TextPreview.tsx:189-191` 的 changed 判据：
///
/// ```text
/// (current.version !== undefined && observedVersion !== undefined
///   && observedVersion !== current.version && observedVersion !== current.observedVersion)
/// || state.resourcesDirty === true
/// ```
///
/// `resourcesDirty` 是渲染器依赖（Markdown 的图片、HTML 的 css/js）变更标记
/// （`store.ts:130`、`face.ts:122`），这里一并接受。
bool w4TextChanged(
  W4TextTabState state, {
  String? observedVersion,
  bool resourcesDirty = false,
}) {
  final bool versionChanged = state.version != null &&
      observedVersion != null &&
      observedVersion != state.version &&
      observedVersion != state.observedVersion;
  return versionChanged || resourcesDirty;
}

/// 是否显示「文件已更新」条（`TextPreview.tsx:285` 的 `changed && (...)`）。
bool w4ShowChangedBanner(
  W4TextTabState state, {
  String? observedVersion,
  bool resourcesDirty = false,
}) =>
    w4TextChanged(state,
        observedVersion: observedVersion, resourcesDirty: resourcesDirty);

/// 自动刷新是否该触发重载（`TextPreview.tsx:200`）：
/// `state.autoRefresh && changed && current !== undefined && !current.loading && meta.status === 'live'`。
bool w4ShouldAutoReload(
  W4TextTabState state, {
  String? observedVersion,
  bool resourcesDirty = false,
  bool hasContent = false,
  bool metaLive = true,
}) {
  if (!state.autoRefresh) return false;
  if (state.loading) return false;
  if (!hasContent) return false;
  if (!metaLive) return false;
  return w4TextChanged(state,
      observedVersion: observedVersion, resourcesDirty: resourcesDirty);
}

/// 自动刷新开关的 title（`TextPreview.tsx:342`：`state.autoRefresh ? 'autoRefresh.disable' : 'autoRefresh.enable'`）。
String w4AutoRefreshToggleLabel(bool autoRefresh) =>
    autoRefresh ? kW4AutoRefreshDisable : kW4AutoRefreshEnable;

class _W4Ranked {
  _W4Ranked(this.def, this.order, {required this.rank, required this.length});
  final W4ViewerDef def;
  final int order;
  final int rank;
  final int length;
}
