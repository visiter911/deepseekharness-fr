/// 插件「详细介绍」文档的选取规则：客户端侧纯函数，不发网络、不碰 UI。
///
/// 原版依据（路径相对 node_modules/@deepseek-ai/）：
///   * 文档来源两档：locale 的 `meta.detail` 命名的 Markdown，否则包根 README
///     —— dsh-plugin-detail/src/document.ts:87-111（readPackageDocument）。
///   * 语言链：完整语言 id → 逐级短前缀 → en —— document.ts:16-22（languageChain）。
///   * locale 文件命名：小写 id，外加「两位小写语种 + 两位大写地区」的别名 ——
///     document.ts:46-49（localeDetail）。
///   * `meta.detail` 必须是包根内、以 / 分隔、以 .md/.markdown 结尾的相对路径 ——
///     document.ts:31-40（detailPath）。
///   * 正文解码：去 UTF-8 BOM、去开头 YAML front matter（那是文件元信息不是正文）
///     —— document.ts:67-75（markdownOf）。
///   * 失败种类：too-large / network / denied / git-unavailable / invalid 五档 ——
///     dsh-plugin-detail/src/types.ts:3-9（DetailFailureReason）。
///   * 五档各自的中文那句话 —— dsh-client-ui-plugin-manager/src/client/locales.ts:296-302
///     （detailTitle/detailLoading/detailTooLarge/detailNetwork/detailInvalid/detailFailed）。
///
/// 内核侧只用 fs/readFile（dsh-core-cpp/src/core/shell_ops.cc:305-339，扁平
/// `{path, maxBytes}`，回 `{content, size, truncated, binary}`）：它是「直接读原文」，
/// 正是这里要的语义。调用方只负责把路径喂进来。
library;

import 'dart:convert';

/// 原版 detailPath 接受的扩展名（document.ts:38：`.md|.markdown`）。
const Set<String> kDetailDocumentExtensions = <String>{'.md', '.markdown'};

/// 语言 id 的合法形状（document.ts:8 的 LANGUAGE_ID）。
final RegExp kDetailLanguageId = RegExp(r'^[a-z]{2,8}(?:-[a-z0-9]{1,8})*$');

/// 语言链：完整 id → 逐级短前缀 → en（document.ts:16-22）。
///
/// 非法语言 id 在原版抛错；这里退回只用 en，避免一个坏设置把整页弄崩。
List<String> detailLanguageChain(String language) {
  final id = language.toLowerCase();
  if (!kDetailLanguageId.hasMatch(id)) return const <String>['en'];
  final parts = id.split('-');
  final chain = <String>[
    for (var i = 0; i < parts.length; i++) parts.sublist(0, parts.length - i).join('-'),
  ];
  final seen = <String>{};
  final out = <String>[];
  for (final entry in <String>[...chain, 'en']) {
    if (seen.add(entry)) out.add(entry);
  }
  return out;
}

/// 一个语言在 locale 目录下可能的两个文件名（document.ts:46-49）。
///
/// 例：`zh-cn` → [`zh-cn.json`, `zh-CN.json`]；`zh` → [`zh.json`]。
/// 注意 Dart 的 [RegExp] 不支持 `u` 标志，规则本身与原版等价：
/// 原版用 `replace(/^([a-z]{2,3})-([a-z]{2})/u, ...)` 只换前缀、不去锚尾，
/// 这里同一条正则换前缀后拼回剩余部分。
List<String> detailLocaleFileNames(String language) {
  final region = RegExp(r'^([a-z]{2,3})-([a-z]{2})').firstMatch(language);
  final alternate = region == null
      ? null
      : '${region[1]}-${region[2]!.toUpperCase()}${language.substring(region.end)}';
  if (alternate == null || alternate == language) return <String>[language];
  return <String>[language, alternate];
}

/// 校验 `meta.detail`：包根内、/ 分隔、.md/.markdown 结尾的相对路径
/// （document.ts:31-40）。返回规范后的路径；非法返回 null（原版抛 invalid）。
String? detailDocumentPath(Object? value) {
  if (value is! String) return null;
  final text = value.trim();
  if (text.isEmpty) return null;
  if (text.contains('\\')) return null;
  // 带协议头就把读者带出包外（document.ts:35 的 `^[A-Za-z][A-Za-z\d+.-]*:`）。
  if (RegExp(r'^[A-Za-z][A-Za-z0-9+.-]*:').hasMatch(text)) return null;
  final segments = text.split('/');
  if (segments.any((s) => s.isEmpty || s == '.' || s == '..')) return null;
  final lower = text.toLowerCase();
  if (!kDetailDocumentExtensions.any(lower.endsWith)) return null;
  return text;
}

/// 正文解码：去 BOM、去开头 front matter（document.ts:73-75）。
String detailMarkdown(String bytesAsText) {
  var text = bytesAsText;
  if (text.isNotEmpty && text.codeUnitAt(0) == 0xFEFF) {
    // 0xFEFF 是 UTF-8 BOM 的码位（原版 replace(/^\uFEFF/u, '')）。
    text = text.substring(1);
  }
  final front = RegExp(r'^---\r?\n[\s\S]*?\r?\n---[ \t]*(?:\r?\n|$)');
  return text.replaceFirst(front, '');
}

/// 失败种类：原版五档 + 客户端自己的 other（detail-store.ts:8）。
enum DetailFailureKind { tooLarge, network, denied, gitUnavailable, invalid, other }

/// 种类 → 中文那句话（locales.ts:296-302；denied/git-unavailable 归到 detailFailed，
/// 同 BundleDetailSection.tsx:9-16 的 FAILURE_KEYS）。
String detailFailureText(DetailFailureKind kind) {
  switch (kind) {
    case DetailFailureKind.tooLarge:
      return '详细介绍超过大小限制，未加载';
    case DetailFailureKind.network:
      return '无法连接到详细介绍的来源';
    case DetailFailureKind.invalid:
      return '插件声明的详细介绍文件无效';
    case DetailFailureKind.denied:
    case DetailFailureKind.gitUnavailable:
    case DetailFailureKind.other:
      return '无法读取详细介绍';
  }
}

/// 读取器用到的固定文案（locales.ts:296-302 与 plugin-market locales.ts:8 的 retry）。
class DetailCopy {
  DetailCopy._();

  static const String title = '详细介绍';
  static const String loading = '正在读取详细介绍';
  static const String retry = '重试';
}

/// 一次 fs/readFile 的回包，解析成「读到了什么」。
///
/// 原版 readPackageDocument 在没有文档时返回 undefined（document.ts:95/110），
/// 这里用 [DetailDocumentRead.missing] 表达同一件事。
class DetailDocumentRead {
  const DetailDocumentRead._({
    this.markdown,
    this.path = '',
    this.origin,
    this.failure,
    this.absent = false,
  });

  /// 读到了正文（已过 [detailMarkdown]）。
  factory DetailDocumentRead.found(String path, String bytesAsText) =>
      DetailDocumentRead._(
        markdown: detailMarkdown(bytesAsText),
        path: path,
        origin: 'locale',
      );

  /// 名词对应的文件不存在：原版会抛 invalid（document.ts:106）。
  static const DetailDocumentRead namedMissing = DetailDocumentRead._(
    failure: DetailFailureKind.invalid,
  );

  /// 包没有 locale 声明，README 也不在（原版返回 undefined）。
  static const DetailDocumentRead missing = DetailDocumentRead._(absent: true);

  /// 读失败（网络 / 权限 / 太大）。
  factory DetailDocumentRead.failed(DetailFailureKind kind) =>
      DetailDocumentRead._(failure: kind);

  final String? markdown;
  final String path;

  /// 'locale' 或 'readme'（document.ts:79-80）。
  final String? origin;
  final DetailFailureKind? failure;
  final bool absent;
}

/// `fs/readFile` 的 value → 文档读取结果。
///
/// 三件事：
///   1. `binary === true` 或 `content` 为空且 `size > 0`：不是文本，按 invalid；
///   2. `truncated === true`：超过内核 maxBytes，按 too-large（原版同义）；
///   3. 否则按 [detailMarkdown] 解码。
DetailDocumentRead detailReadFromFsValue(String path, Map<String, dynamic> value) {
  final binary = value['binary'] == true;
  final content = value['content'];
  final truncated = value['truncated'] == true;
  if (binary) return DetailDocumentRead.failed(DetailFailureKind.invalid);
  if (truncated) return DetailDocumentRead.failed(DetailFailureKind.tooLarge);
  if (content is! String) return DetailDocumentRead.failed(DetailFailureKind.invalid);
  return DetailDocumentRead.found(path, content);
}

/// `fs/readFile` 抛出的错误码 → 失败种类。
///
/// 内核 shell_ops.cc:314-323 只回 not-found / io 两档（网关把
/// not-found 记为 gateway/not-found、io 记为 io/error）。
DetailFailureKind detailFailureFromCode(String? code) {
  switch (code) {
    case 'gateway/not-found':
      return DetailFailureKind.invalid;
    case 'io/error':
      return DetailFailureKind.denied;
    case 'transport/error':
    case 'transport/disconnected':
      return DetailFailureKind.network;
    case 'gateway/arguments-invalid':
      return DetailFailureKind.tooLarge;
    default:
      return DetailFailureKind.other;
  }
}

/// 从 locale 文件文本里取 `meta.detail`。
///
/// 原版只认「第一个声明了 detail 的语言」；文件坏了抛 invalid
/// （document.ts:54-61）。这里把「坏文件」和「没有声明」分开表达。
class DetailLocaleDeclaration {
  const DetailLocaleDeclaration({this.path, this.invalid = false});

  static const DetailLocaleDeclaration none = DetailLocaleDeclaration();

  /// 已校验的文档相对路径。
  final String? path;

  /// 这个 locale 文件存在但不可解析 / meta.detail 非法。
  final bool invalid;

  factory DetailLocaleDeclaration.fromLocaleFile(String text) {
    Object? parsed;
    try {
      parsed = jsonDecode(text);
    } catch (_) {
      return const DetailLocaleDeclaration(invalid: true);
    }
    if (parsed is! Map) return const DetailLocaleDeclaration(invalid: true);
    final meta = parsed['meta'];
    if (meta is! Map) return const DetailLocaleDeclaration();
    final raw = meta['detail'];
    if (raw == null) return const DetailLocaleDeclaration();
    final path = detailDocumentPath(raw);
    return path == null
        ? const DetailLocaleDeclaration(invalid: true)
        : DetailLocaleDeclaration(path: path);
  }
}

/// README 的文件名候选（document.ts:72 的 README_NAMES 首项）。
const List<String> kReadmeNames = <String>['README.md', 'readme.md'];

/// 由包目录与相对路径拼出绝对路径，只做字符串层面的事（不做 IO）。
String detailJoinPath(String dir, String relative) {
  if (relative.startsWith('/')) return relative; // 绝对路径（fs/readFile 的 path 是绝对路径）
  if (dir.isEmpty) return relative;
  return dir.endsWith('/') ? '$dir$relative' : '$dir/$relative';
}