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

/// 一条来源（原版 WebSource，web-card-model.ts:26-31）。
@immutable
class WebSource {
  const WebSource({
    required this.url,
    this.title,
    this.snippet,
    this.publishedAt,
  });

  final String url;
  final String? title;
  final String? snippet;
  final String? publishedAt;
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
        statusCode = null;

  const WebCardModel.fetch({
    required this.url,
    required this.statusCode,
    required this.truncated,
  })  : kind = 'fetch',
        sources = const <WebSource>[],
        answer = null;

  /// 'search'（web_search）或 'fetch'（web_fetch）。
  final String kind;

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

/// 来源条目收窄（原版 webSources，web-card-model.ts:33-51）：
/// 任一条目不是对象或缺字符串 url、或可选字段类型不对，整份放弃。
List<WebSource>? _webSources(Object? value) {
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
      ),
    );
  }
  return sources;
}

/// 调用参数是否合法（原版 validWebCall，web-card-model.ts:11-24）：
///   * web_search：queries 是非空数组、且每一项非空字符串；
///   * web_fetch：url 是非空字符串；
///   * 其它工具名一律 null。
String? _validWebCall(String toolName, Object? args) {
  if (args is! Map) return null;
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

  /// web.noResults（:371）。
  static const String noResults = '未找到结果';

  /// web.sourcesTruncated（:372）。
  static const String sourcesTruncated = '来源列表已截断';

  /// web.http（:373）。
  static const String http = 'HTTP';

  /// web.contentTruncated（:374）。
  static const String contentTruncated = '内容已截断';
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
    if (model.kind == 'search') {
      final answer = model.answer;
      if (answer != null && answer.isNotEmpty) {
        children.add(SelectableText(answer.trim(), style: bodyStyle));
        children.add(const SizedBox(height: 8));
      }
      if (model.sources.isEmpty) {
        children.add(Text(WebLocale.noResults, style: mutedStyle));
      } else {
        for (final source in model.sources) {
          children.add(
            Padding(
              padding: const EdgeInsets.only(bottom: 6),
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
                  if (source.publishedAt != null && source.publishedAt!.isNotEmpty)
                    Text(source.publishedAt!, style: mutedStyle),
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
  return fallback;
}