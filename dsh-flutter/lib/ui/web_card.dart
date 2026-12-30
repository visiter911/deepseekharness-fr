/// web_search / web_fetch 结果卡（来源列表 + HTTP 状态），逐字段照抄桌面版。
///
/// 原版链路：
///   1. toolview 注册 —— dsh-client-ui-tool/src/client/tool/toolviews/web-row.tsx:18-43
///      （key web_search / web_fetch，图标 globe / browse，标题 webSearch / webFetch）；
///   2. 卡模型 —— models/web-card-model.ts:58-82（meta 校验 + 两支数据），
///      :33-51（来源条目收窄），:89-100（webFetchHref 只认 http(s)）；
///   3. 渲染 —— components/ToolRow.tsx:408-409（WebBlock 走共享原语）；
///   4. 文案 —— dsh-client-ui-conversation/src/client/locales.ts:371-374
///      （web.noResults / sourcesTruncated / http / contentTruncated）与
///      :351-352（tool.title.webSearch / webFetch）。
///
/// 内核侧：dsh-core-cpp/src/tools/web_tools.cc:1337-1359 发的
/// presentationMeta 恰是 {sources, truncated, answer?}（与 searchMetaFromValue
/// search.ts:186-192 同键），web_fetch 是 {url, statusCode, truncated}
/// （fetch.ts:392-394，web_tools.cc:1397-1400）。所以**整套卡模型可落地**；
/// 唯一缺口是共享原语 WebBlock 的视觉规格：本机 @deepseek-ai 只装了
/// dsh-client-ui-tool，dsh-client-ui-primitives 包未随安装目录下发
/// （全树搜 WebBlock/WebBlock.module.css 均 0 命中），CSS px 值无从照抄。
/// 因此几何按本工程既有 IN/OUT 卡片口径（tool_row.dart:621-657 的 .ioSection）
/// 落地，并在报告「没做 / 做不到」里记为偏差。
library;

import 'dart:convert';

import 'package:material_ui/material_ui.dart';

import '../dsh/theme.dart';
import 'chat_metrics.dart';

/// 一条来源里的图片（`image_search` 的 `meta.sources[*].image`）。
///
/// 三个 URL 字段全部可空：提供方给哪张就用哪张，都没有时该来源退回纯文字条目。
/// `url` 通常是原图，`thumbnailUrl` 是缩略图（优先用它，省流量），
/// `originUrl` 是图片所在的原页面（不是图片本身）。
@immutable
class WebImage {
  const WebImage({this.url, this.thumbnailUrl, this.originUrl, this.alt});

  final String? url;
  final String? thumbnailUrl;
  final String? originUrl;
  final String? alt;

  /// 真正拿去渲染的地址：缩略图优先，回落原图；两者都没有时 null。
  ///
  /// 只认 http(s)（与 [webFetchHref] 同一口径）：`data:` / `file:` 等协议
  /// 在 `Image.network` 下既拉不动也不该拉，直接当成没有图。
  String? get renderUrl {
    for (final candidate in <String?>[thumbnailUrl, url]) {
      if (candidate == null || candidate.trim().isEmpty) continue;
      if (_isHttpUrl(candidate)) return candidate;
    }
    return null;
  }

  /// 三份 URL 与 alt 都缺席时，等价于「这条来源没有图」。
  bool get isEmpty =>
      url == null && thumbnailUrl == null && originUrl == null && alt == null;
}

/// 一条来源（原版 WebSource，web-card-model.ts:26-31）。
@immutable
class WebSource {
  const WebSource({
    required this.url,
    this.title,
    this.snippet,
    this.publishedAt,
    this.image,
  });

  final String url;
  final String? title;
  final String? snippet;
  final String? publishedAt;

  /// `image_search` 才有：该来源的配图。缺席 = 纯文字条目（web_search 恒缺席）。
  final WebImage? image;
}

/// 卡数据（原版 WebCardModelProps 的两支，web-card-model.ts:8-9、:64-82）。
@immutable
class WebCardModel {
  const WebCardModel.search({
    required this.sources,
    required this.truncated,
    this.answer,
  })  : kind = 'search',
        url = null,
        statusCode = null,
        searchType = null;

  /// `image_search`：来源带配图。与 search 同属「来源列表」一支，
  /// 差别只在于渲染缩略图、以及标题/标签取 `searchType`。
  const WebCardModel.image({
    required this.sources,
    required this.truncated,
    this.searchType,
  })  : kind = 'image',
        url = null,
        statusCode = null,
        answer = null;

  const WebCardModel.fetch({
    required this.url,
    required this.statusCode,
    required this.truncated,
  })  : kind = 'fetch',
        sources = const <WebSource>[],
        answer = null,
        searchType = null;

  /// 'search'（web_search）/ 'image'（image_search）/ 'fetch'（web_fetch）。
  final String kind;

  /// image 支：内核回传的 `searchType`（'text_to_image' / 'image_to_image'），
  /// 缺席或不是这两个值时 null。用于标题旁的标签。
  final String? searchType;

  /// search 支：来源列表。
  final List<WebSource> sources;

  /// search 支：提供方生成的答案（可以缺席，web-card-model.ts:66、:69）。
  final String? answer;

  /// fetch 支：抓取的 URL。
  final String? url;

  /// fetch 支：HTTP 状态码（必须是整数，web-card-model.ts:75）。
  final int? statusCode;

  /// 两支都有：是否被截断。
  final bool truncated;
}

/// 只认 http / https（与 [webFetchHref] 同一口径）。
bool _isHttpUrl(String raw) {
  try {
    final parsed = Uri.parse(raw);
    return parsed.scheme == 'http' || parsed.scheme == 'https';
  } catch (_) {
    return false;
  }
}

/// 来源里的 `image` 对象（四字段全可空；全缺席视为没有图）。
WebImage? _webImage(Object? value) {
  if (value is! Map) return null;
  String? pick(String key) {
    final v = value[key];
    // 类型不对不算错，只是这个字段没有用（图片是展示性数据，
    // 不该因为一条来源的 alt 类型异常就把整张卡判废）。
    return v is String && v.trim().isNotEmpty ? v : null;
  }

  final image = WebImage(
    url: pick('url'),
    thumbnailUrl: pick('thumbnailUrl'),
    originUrl: pick('originUrl'),
    alt: pick('alt'),
  );
  return image.isEmpty ? null : image;
}

/// 来源条目收窄（原版 webSources，web-card-model.ts:33-51）：
/// 任一条目不是对象或缺字符串 url、或可选字段类型不对，整份放弃。
///
/// [withImage] 为真时（`image_search`）额外解析 `image`：它不是必需字段，
/// 缺席或形状不对都只是「这条来源没有配图」，不影响整份收窄。
List<WebSource>? _webSources(Object? value, {bool withImage = false}) {
  if (value is! List) return null;
  final sources = <WebSource>[];
  for (final source in value) {
    if (source is! Map) return null;
    final url = source['url'];
    if (url is! String) return null;
    final title = source['title'];
    if (title != null && title is! String) return null;
    final snippet = source['snippet'];
    if (snippet != null && snippet is! String) return null;
    final publishedAt = source['publishedAt'];
    if (publishedAt != null && publishedAt is! String) return null;
    sources.add(
      WebSource(
        url: url,
        title: title as String?,
        snippet: snippet as String?,
        publishedAt: publishedAt as String?,
        image: withImage ? _webImage(source['image']) : null,
      ),
    );
  }
  return sources;
}

/// 调用参数是否合法（原版 validWebCall，web-card-model.ts:11-24）：
///   * web_search：queries 是非空数组、且每一项非空字符串；
///   * web_fetch：url 是非空字符串；
///   * image_search：`type` 是 'text_to_image' / 'image_to_image' 之一；
///     text_to_image 要求非空 `query`，image_to_image 要求 `image` 是对象；
///   * 其它工具名一律 null。
String? _validWebCall(String toolName, Object? args) {
  if (args is! Map) return null;
  if (toolName == 'image_search') {
    final type = args['type'];
    if (type == 'text_to_image') {
      final query = args['query'];
      return (query is String && query.trim() != '') ? toolName : null;
    }
    if (type == 'image_to_image') {
      final image = args['image'];
      return image is Map ? toolName : null;
    }
    return null;
  }
  if (toolName == 'web_search') {
    final queries = args['queries'];
    if (queries is! List || queries.isEmpty) return null;
    final ok = queries.every((q) => q is String && q.trim() != '');
    return ok ? toolName : null;
  }
  if (toolName == 'web_fetch') {
    final url = args['url'];
    return (url is String && url.trim() != '') ? toolName : null;
  }
  return null;
}
/// 卡模型推导（原版 webCardModel，web-card-model.ts:58-82）。
///
/// 顺序逐条照抄：
///   1. 只对**根调用**（无 parentCallId）、已结算、非错误的调用出卡（:59）；
///   2. 调用参数合法（:60）；
///   3. meta 必须是对象且带布尔 truncated（:61-63）；
///   4. search：sources 收窄成功、answer 若在场必须是字符串（:64-72）；
///   5. fetch：url 字符串、statusCode 整数（:74-81）。
/// 任一步不满足返回 null = 退回通用工具行（原版 :58 的 null 语义）。
WebCardModel? webCardModel({
  required String toolName,
  required String argsJson,
  required bool isError,
  required bool settled,
  Object? meta,
  String? parentCallId,
}) {
  // 1. 结果侧、根调用、非错误（:59）。
  if (parentCallId != null || !settled || isError) return null;
  Object? args;
  try {
    args = jsonDecode(argsJson);
  } catch (_) {
    return null;
  }
  // 2. 参数合法（:60）。
  final tool = _validWebCall(toolName, args);
  if (tool == null) return null;
  // 3. meta 形状（:61-63）。
  if (meta is! Map) return null;
  final truncated = meta['truncated'];
  if (truncated is! bool) return null;
  if (tool == 'web_search') {
    final sources = _webSources(meta['sources']);
    if (sources == null) return null;
    final answer = meta['answer'];
    if (answer != null && answer is! String) return null;
    return WebCardModel.search(
      sources: sources,
      truncated: truncated,
      answer: answer as String?,
    );
  }
  if (tool == 'image_search') {
    // 图片搜索没有 answer（内核不发），sources 形状与 web_search 相同，只是每条
    // 来源可能带 `image`。`searchType` 形状不对不影响出卡：它只用于标题标签。
    final sources = _webSources(meta['sources'], withImage: true);
    if (sources == null) return null;
    final searchType = meta['searchType'];
    final acceptType = searchType == 'text_to_image' ||
        searchType == 'image_to_image';
    return WebCardModel.image(
      sources: sources,
      truncated: truncated,
      searchType: acceptType ? searchType as String : null,
    );
  }
  final url = meta['url'];
  if (url is! String) return null;
  final statusCode = meta['statusCode'];
  if (statusCode is! int) return null;
  return WebCardModel.fetch(
    url: url,
    statusCode: statusCode,
    truncated: truncated,
  );
}

/// web_fetch 可打开的 URL（原版 webFetchHref，web-card-model.ts:89-100）：
/// 只认 http / https，其它协议与解析失败一律 undefined。
String? webFetchHref({
  required String toolName,
  required String argsJson,
}) {
  if (toolName != 'web_fetch') return null;
  Object? args;
  try {
    args = jsonDecode(argsJson);
  } catch (_) {
    return null;
  }
  if (args is! Map) return null;
  final url = args['url'];
  if (url is! String) return null;
  try {
    final parsed = Uri.parse(url);
    return (parsed.scheme == 'http' || parsed.scheme == 'https') ? url : null;
  } catch (_) {
    return null;
  }
}

/// 文案常量（locales.ts:351-352 与 :371-374 的 zh 值）。
class WebLocale {
  WebLocale._();

  /// tool.title.webSearch（:351）。
  static const String searchTitle = '网页搜索';

  /// tool.title.webFetch（:352）。
  static const String fetchTitle = '网页获取';

  /// `image_search` 的标题（本移植版新增工具，沿用同一「动词短语」口径）。
  static const String imageTitle = '图片搜索';

  /// `searchType` 的标签：按图搜图的入口提示（text_to_image 不额外标注）。
  static const String imageToImage = '以图搜图';

  /// web.noResults（:371）。
  static const String noResults = '未找到结果';

  /// web.sourcesTruncated（:372）。
  static const String sourcesTruncated = '来源列表已截断';

  /// web.http（:373）。
  static const String http = 'HTTP';

  /// web.contentTruncated（:374）。
  static const String contentTruncated = '内容已截断';
}
/// 图片搜索结果的缩略图。
///
/// 只画 [WebImage.renderUrl]（缩略图优先、回落原图、且必须是 http(s)）。
/// 加载中显示同尺寸占位，加载失败保留占位并显示破图图标 —— 远程图片
/// 不可达/404/非图片响应都不该让整张卡崩。
///
/// 尺寸固定成一格：列表里有图没图各条高度不一致会显得乱，且流式卡片
/// 高度上限只有 150，缩略图必须小而确定。
class WebThumbnail extends StatelessWidget {
  const WebThumbnail({super.key, required this.pal, required this.image});

  final DshPalette pal;
  final WebImage image;

  /// 缩略图边长（方形）。
  static const double size = 48;

  @override
  Widget build(BuildContext context) {
    final url = image.renderUrl;
    final placeholder = Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        color: pal.dark ? DshColors.nb800 : DshColors.nb100,
        borderRadius: BorderRadius.circular(DshRadius.sm),
      ),
    );
    if (url == null) return placeholder;
    return ClipRRect(
      borderRadius: BorderRadius.circular(DshRadius.sm),
      child: Image.network(
        url,
        width: size,
        height: size,
        fit: BoxFit.cover,
        // alt 走 semanticLabel，读屏能念出图片描述。
        semanticLabel: image.alt,
        loadingBuilder: (context, child, progress) =>
            progress == null ? child : placeholder,
        errorBuilder: (context, error, stack) => Container(
          width: size,
          height: size,
          decoration: BoxDecoration(
            color: pal.dark ? DshColors.nb800 : DshColors.nb100,
            borderRadius: BorderRadius.circular(DshRadius.sm),
          ),
          child: Icon(
            Icons.broken_image_outlined,
            size: size / 2,
            color: pal.labelTertiary,
          ),
        ),
      ),
    );
  }
}

/// 网页卡展开体（原版 ToolRow.tsx:408-409 的 WebBlock 一支）。
///
/// 结构（原版 WebBlock 原语在本机不可读，所以按它消费的数据字段落地）：
///   * search：答案段（answer 在场时）→ 来源列表；空列表写「未找到结果」；
///     截断时补「来源列表已截断」；
///   * fetch：URL 行 → HTTP 状态码行 → 截断时补「内容已截断」。
/// 颜色与字号沿用工具行展开体口径（ToolRow.module.css:1-7 的 px delta 说明、
/// .ioCard 底色 markdown-code-block），与同目录其它卡一致。
class WebCard extends StatelessWidget {
  const WebCard({super.key, required this.pal, required this.model});

  final DshPalette pal;
  final WebCardModel model;

  @override
  Widget build(BuildContext context) {
    final metrics = ChatMetricsScope.of(context);
    final bodyStyle = TextStyle(
      fontSize: metrics.secondarySize(13),
      height: metrics.secondaryLine(20) / metrics.secondarySize(13),
      color: pal.labelSecondary,
    );
    final mutedStyle = bodyStyle.copyWith(color: pal.labelTertiary);
    final children = <Widget>[];
    if (model.kind == 'search' || model.kind == 'image') {
      final answer = model.answer;
      if (answer != null && answer.isNotEmpty) {
        children.add(SelectableText(answer.trim(), style: bodyStyle));
        children.add(const SizedBox(height: 8));
      }
      if (model.kind == 'image') {
        final type = model.searchType;
        if (type == 'image_to_image') {
          children.add(Text(WebLocale.imageToImage, style: mutedStyle));
          children.add(const SizedBox(height: 6));
        }
      }
      if (model.sources.isEmpty) {
        children.add(Text(WebLocale.noResults, style: mutedStyle));
      } else {
        for (final source in model.sources) {
          children.add(
            Padding(
              padding: const EdgeInsets.only(bottom: 6),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  // image_search 的缩略图：只有拿到 http(s) 地址才画，
                  // 其余来源保持纯文字条目（不占位、不崩）。
                  if (source.image?.renderUrl != null) ...[
                    WebThumbnail(
                      pal: pal,
                      image: source.image!,
                    ),
                    const SizedBox(width: 8),
                  ],
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        // 标题：有就用它，没有退回 URL（两者都必须是可点的 http(s)）。
                        Text(
                          (source.title ?? source.url),
                          style: bodyStyle,
                        ),
                        Text(source.url, style: mutedStyle),
                        if (source.snippet != null && source.snippet!.isNotEmpty)
                          Text(source.snippet!, style: mutedStyle),
                        if (source.publishedAt != null &&
                            source.publishedAt!.isNotEmpty)
                          Text(source.publishedAt!, style: mutedStyle),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          );
        }
      }
      if (model.truncated) {
        children.add(Text(WebLocale.sourcesTruncated, style: mutedStyle));
      }
    } else {
      children.add(Text(model.url ?? '', style: bodyStyle));
      children.add(
        Text('${WebLocale.http} ${model.statusCode}', style: mutedStyle),
      );
      if (model.truncated) {
        children.add(Text(WebLocale.contentTruncated, style: mutedStyle));
      }
    }
    return Padding(
      // 与其它卡体同一缩进（.webBody 的 margin 4 0 4 4，ToolRow.module.css:329-331）。
      padding: const EdgeInsets.fromLTRB(4, 4, 0, 4),
      child: Container(
        width: double.infinity,
        constraints: const BoxConstraints(maxHeight: 150),
        padding: const EdgeInsets.all(8),
        decoration: BoxDecoration(
          color: pal.dark ? DshColors.nb900 : DshColors.nb50,
          borderRadius: BorderRadius.circular(DshRadius.sm),
        ),
        child: SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: children,
          ),
        ),
      ),
    );
  }
}

/// 网页工具的标题（原版 web-row.tsx:32-34 的标题选择）。
String webToolTitle(String toolName, String fallback) {
  if (toolName == 'web_search') return WebLocale.searchTitle;
  if (toolName == 'web_fetch') return WebLocale.fetchTitle;
  if (toolName == 'image_search') return WebLocale.imageTitle;
  return fallback;
}