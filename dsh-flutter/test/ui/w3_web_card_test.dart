/// W3 批次：web_search / web_fetch 结果卡（原版 web-card-model.ts + web-row.tsx）。
///
/// 测真实行为：卡模型的五步判定、来源条目收窄、fetch 的 url+statusCode 两支、
/// 截断标记、href 只认 http(s)，以及找不到 web 工具时退回通用行。
library;

import 'package:dsh_flutter/dsh/theme.dart';
import 'package:dsh_flutter/ui/read_image_card.dart';
import 'package:dsh_flutter/ui/web_card.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

Map<String, dynamic> _searchMeta({
  List<Map<String, dynamic>>? sources,
  bool truncated = false,
  String? answer,
}) {
  final meta = <String, dynamic>{
    'sources': sources ??
        [
          {
            'url': 'https://example.com/a',
            'title': 'A 页面',
            'snippet': '摘要 A',
            'publishedAt': '2026-01-01',
          },
        ],
    'truncated': truncated,
  };
  if (answer != null) meta['answer'] = answer;
  return meta;
}

Map<String, dynamic> _fetchMeta({
  String url = 'https://example.com/page',
  int statusCode = 200,
  bool truncated = false,
}) => {
  'url': url,
  'statusCode': statusCode,
  'truncated': truncated,
};

const String kSearchArgs = '{"queries":["DSH 安卓"]}';
const String kFetchArgs = '{"url":"https://example.com/page"}';

void main() {
  group('webCardModel（web-card-model.ts:58-82）', () {
    test('web_search happy path：来源 + 截断 + 答案', () {
      final m = webCardModel(
        toolName: 'web_search',
        argsJson: kSearchArgs,
        isError: false,
        settled: true,
        meta: _searchMeta(truncated: true, answer: '结论'),
      );
      expect(m, isNotNull);
      expect(m!.kind, 'search');
      expect(m.sources.single.title, 'A 页面');
      expect(m.sources.single.publishedAt, '2026-01-01');
      expect(m.truncated, isTrue);
      expect(m.answer, '结论');
    });

    test('web_fetch happy path：url + HTTP 状态', () {
      final m = webCardModel(
        toolName: 'web_fetch',
        argsJson: kFetchArgs,
        isError: false,
        settled: true,
        meta: _fetchMeta(statusCode: 404),
      );
      expect(m!.kind, 'fetch');
      expect(m.url, 'https://example.com/page');
      expect(m.statusCode, 404);
    });

    test('嵌套调用 / 未结算 / 失败调用都不出卡（:59）', () {
      final base = {
        'toolName': 'web_search',
        'argsJson': kSearchArgs,
        'isError': false,
        'settled': true,
        'meta': _searchMeta(),
      };
      expect(
        webCardModel(
          toolName: 'web_search',
          argsJson: kSearchArgs,
          isError: false,
          settled: true,
          meta: _searchMeta(),
          parentCallId: 'outer',
        ),
        isNull,
      );
      expect(webCardModel(
        toolName: 'web_search',
        argsJson: kSearchArgs,
        isError: false,
        settled: false,
        meta: base['meta'],
      ), isNull);
      expect(webCardModel(
        toolName: 'web_search',
        argsJson: kSearchArgs,
        isError: true,
        settled: true,
        meta: base['meta'],
      ), isNull);
    });

    test('参数不合法不出卡：queries 空 / 含空串 / url 空（:11-24）', () {
      expect(webCardModel(
        toolName: 'web_search',
        argsJson: '{"queries":[]}',
        isError: false,
        settled: true,
        meta: _searchMeta(),
      ), isNull);
      expect(webCardModel(
        toolName: 'web_search',
        argsJson: '{"queries":["a","  "]}',
        isError: false,
        settled: true,
        meta: _searchMeta(),
      ), isNull);
      expect(webCardModel(
        toolName: 'web_fetch',
        argsJson: '{"url":""}',
        isError: false,
        settled: true,
        meta: _fetchMeta(),
      ), isNull);
    });

    test('meta 缺布尔 truncated 整卡放弃（:63）', () {
      expect(
        webCardModel(
          toolName: 'web_search',
          argsJson: kSearchArgs,
          isError: false,
          settled: true,
          meta: {'sources': <Map<String, dynamic>>[]},
        ),
        isNull,
      );
    });

    test('来源条目缺 url 或字段类型不对：整份放弃（:33-51）', () {
      expect(
        webCardModel(
          toolName: 'web_search',
          argsJson: kSearchArgs,
          isError: false,
          settled: true,
          meta: _searchMeta(sources: [
            {'title': '没有 url'},
          ]),
        ),
        isNull,
      );
      expect(
        webCardModel(
          toolName: 'web_search',
          argsJson: kSearchArgs,
          isError: false,
          settled: true,
          meta: _searchMeta(sources: [
            {'url': 'https://a', 'snippet': 42},
          ]),
        ),
        isNull,
      );
    });

    test('answer 非字符串整卡放弃；null 可以（:66）', () {
      expect(
        webCardModel(
          toolName: 'web_search',
          argsJson: kSearchArgs,
          isError: false,
          settled: true,
          meta: _searchMeta(answer: 'ok'),
        ),
        isNotNull,
      );
      expect(
        webCardModel(
          toolName: 'web_search',
          argsJson: kSearchArgs,
          isError: false,
          settled: true,
          meta: {'sources': [
            {'url': 'https://a'},
          ], 'truncated': false, 'answer': 1},
        ),
        isNull,
      );
    });

    test('fetch 缺 url 或 statusCode 非整数：放弃（:74-81）', () {
      expect(
        webCardModel(
          toolName: 'web_fetch',
          argsJson: kFetchArgs,
          isError: false,
          settled: true,
          meta: {'url': 'https://a', 'truncated': false},
        ),
        isNull,
      );
      expect(
        webCardModel(
          toolName: 'web_fetch',
          argsJson: kFetchArgs,
          isError: false,
          settled: true,
          meta: {'url': 'https://a', 'statusCode': 200.5, 'truncated': false},
        ),
        isNull,
      );
    });
  });
  group('webFetchHref（web-card-model.ts:89-100）', () {
    test('http 与 https 原样返回', () {
      expect(webFetchHref(toolName: 'web_fetch', argsJson: kFetchArgs), 'https://example.com/page');
      expect(
        webFetchHref(toolName: 'web_fetch', argsJson: '{"url":"http://a.b"}'),
        'http://a.b',
      );
    });

    test('其它协议与非 web_fetch 一律 null', () {
      expect(
        webFetchHref(toolName: 'web_fetch', argsJson: '{"url":"file:///etc/passwd"}'),
        isNull,
      );
      expect(
        webFetchHref(toolName: 'web_fetch', argsJson: '{"url":"mailto:a@b"}'),
        isNull,
      );
      expect(webFetchHref(toolName: 'web_search', argsJson: kSearchArgs), isNull);
    });
  });

  group('文案（ui-conversation/src/client/locales.ts:351-352、:371-374）', () {
    test('四句 web.* 与两个标题逐字', () {
      expect(WebLocale.noResults, '未找到结果');
      expect(WebLocale.sourcesTruncated, '来源列表已截断');
      expect(WebLocale.http, 'HTTP');
      expect(WebLocale.contentTruncated, '内容已截断');
      expect(webToolTitle('web_search', '工具调用'), '网页搜索');
      expect(webToolTitle('web_fetch', '工具调用'), '网页获取');
      expect(webToolTitle('read', '工具调用'), '工具调用');
    });
  });

  group('toolResultMeta（调试用：内核信封里的 meta）', () {
    test('从 data.result.meta 取', () {
      final meta = toolResultMeta({
        'result': {
          'ok': true,
          'text': 'x',
          'meta': {'truncated': false, 'sources': <Object>[]},
        },
      });
      expect(meta, isNotNull);
      expect(meta!['truncated'], isFalse);
    });

    test('没有 meta / result 不是对象时返回 null', () {
      expect(toolResultMeta({}), isNull);
      expect(toolResultMeta({'result': 'text'}), isNull);
    });
  });

  group('image_search（DeepSeek Search API 的 text_to_image / image_to_image）', () {
    Map<String, dynamic> imageMeta({
      List<Map<String, dynamic>>? sources,
      bool truncated = false,
      Object? searchType = 'text_to_image',
    }) => <String, dynamic>{
      'sources': sources ??
          <Map<String, dynamic>>[
            <String, dynamic>{
              'url': 'https://example.com/post/1',
              'title': '一张猫图',
              'snippet': '橘猫',
              'publishedAt': '2026-02-02',
              'image': <String, dynamic>{
                'url': 'https://img.example.com/cat.jpg',
                'thumbnailUrl': 'https://img.example.com/cat-thumb.jpg',
                'originUrl': 'https://example.com/post/1',
                'alt': '橘猫趴在窗台',
              },
            },
          ],
      'truncated': truncated,
      'searchType': ?searchType,
    };

    const String kTextArgs = '{"type":"text_to_image","query":"橘猫"}';
    const String kImageArgs = '{"type":"image_to_image","image":{"url":"https://img.example.com/x.jpg"}}';

    test('text_to_image：searchType + 来源 + 配图全字段解析', () {
      final m = webCardModel(
        toolName: 'image_search',
        argsJson: kTextArgs,
        isError: false,
        settled: true,
        meta: imageMeta(),
      );
      expect(m, isNotNull);
      expect(m!.kind, 'image');
      expect(m.searchType, 'text_to_image');
      expect(m.answer, isNull, reason: '图片搜索没有 answer');
      expect(m.truncated, isFalse);
      final source = m.sources.single;
      expect(source.title, '一张猫图');
      expect(source.snippet, '橘猫');
      expect(source.publishedAt, '2026-02-02');
      final image = source.image!;
      expect(image.url, 'https://img.example.com/cat.jpg');
      expect(image.thumbnailUrl, 'https://img.example.com/cat-thumb.jpg');
      expect(image.originUrl, 'https://example.com/post/1');
      expect(image.alt, '橘猫趴在窗台');
    });

    test('image_to_image：image 对象是必需的', () {
      expect(webCardModel(
        toolName: 'image_search',
        argsJson: kImageArgs,
        isError: false,
        settled: true,
        meta: imageMeta(searchType: 'image_to_image'),
      )!.searchType, 'image_to_image');
      // image 缺席 / 不是对象 -> 不出卡
      expect(webCardModel(
        toolName: 'image_search',
        argsJson: '{"type":"image_to_image"}',
        isError: false,
        settled: true,
        meta: imageMeta(),
      ), isNull);
      expect(webCardModel(
        toolName: 'image_search',
        argsJson: '{"type":"image_to_image","image":"x"}',
        isError: false,
        settled: true,
        meta: imageMeta(),
      ), isNull);
    });

    test('参数不合法不出卡：type 未知 / text 缺 query / query 空', () {
      for (final args in <String>[
        '{"type":"video"}',
        '{"type":"text_to_image"}',
        '{"type":"text_to_image","query":"   "}',
        '{}',
      ]) {
        expect(
          webCardModel(
            toolName: 'image_search',
            argsJson: args,
            isError: false,
            settled: true,
            meta: imageMeta(),
          ),
          isNull,
          reason: args,
        );
      }
      // 嵌套调用 / 未结算 / 失败同样不出卡（与 web_search 同口径）
      expect(webCardModel(
        toolName: 'image_search',
        argsJson: kTextArgs,
        isError: false,
        settled: true,
        meta: imageMeta(),
        parentCallId: 'outer',
      ), isNull);
    });

    test('meta 形状：无 truncated / sources 非法 -> 放弃', () {
      expect(webCardModel(
        toolName: 'image_search',
        argsJson: kTextArgs,
        isError: false,
        settled: true,
        meta: <String, dynamic>{'sources': <Object>[]},
      ), isNull);
      expect(webCardModel(
        toolName: 'image_search',
        argsJson: kTextArgs,
        isError: false,
        settled: true,
        meta: <String, dynamic>{'truncated': false, 'sources': 'x'},
      ), isNull);
      // sources 为空数组是合法的（只是没结果）
      final empty = webCardModel(
        toolName: 'image_search',
        argsJson: kTextArgs,
        isError: false,
        settled: true,
        meta: imageMeta(sources: <Map<String, dynamic>>[]),
      );
      expect(empty!.sources, isEmpty);
    });

    test('无图回退：image 缺席 / null / 空对象 / 全是非 http 地址', () {
      Map<String, dynamic> srcWith(Object? image) => <String, dynamic>{
        'url': 'https://example.com/post/2',
        'title': '没有图的条目',
        'image': ?image,
      };
      List<WebSource>? parse(Object? image) => webCardModel(
        toolName: 'image_search',
        argsJson: kTextArgs,
        isError: false,
        settled: true,
        meta: imageMeta(sources: <Map<String, dynamic>>[srcWith(image)]),
      )?.sources;

      expect(parse(null)!.single.image, isNull, reason: '缺 image 字段');
      expect(parse(<String, dynamic>{})!.single.image, isNull, reason: '空对象');
      expect(
        parse(<String, dynamic>{'url': 'data:image/png;base64,AAAA'})!
            .single
            .image!
            .renderUrl,
        isNull,
        reason: 'data: 不是可拉的 http(s) 地址');
      expect(
        parse(<String, dynamic>{'thumbnailUrl': 'file:///tmp/a.jpg'})!
            .single
            .image!
            .renderUrl,
        isNull,
      );
      expect(parse(<Map<String, dynamic>>[])!.single.image, isNull,
          reason: '真的给了 [] 也要当成没有图');
    });

    test('renderUrl：缩略图优先，缺失或非 http 时回落原图', () {
      const both = WebImage(
        url: 'https://img.example.com/orig.jpg',
        thumbnailUrl: 'https://img.example.com/thumb.jpg',
      );
      expect(both.renderUrl, 'https://img.example.com/thumb.jpg');

      const onlyOrig = WebImage(url: 'https://img.example.com/orig.jpg');
      expect(onlyOrig.renderUrl, 'https://img.example.com/orig.jpg');

      const badThumb = WebImage(
        url: 'https://img.example.com/orig.jpg',
        thumbnailUrl: 'ftp://img.example.com/thumb.jpg',
      );
      expect(badThumb.renderUrl, 'https://img.example.com/orig.jpg',
          reason: '缩略图不是 http(s) 时回落原图，而不是整条放弃');

      const none = WebImage(originUrl: 'https://example.com/page');
      expect(none.renderUrl, isNull, reason: 'originUrl 是原页面，不是图片');

      const blank = WebImage(url: '   ', thumbnailUrl: '');
      expect(blank.renderUrl, isNull, reason: '空白串不算地址');
    });

    test('标题：图片搜索', () {
      expect(webToolTitle('image_search', '工具调用'), '图片搜索');
      // web_search / web_fetch 的既有标题不受影响
      expect(webToolTitle('web_search', 'x'), '网页搜索');
      expect(webToolTitle('web_fetch', 'x'), '网页获取');
      expect(webToolTitle('read', 'x'), 'x');
    });
  });

  group('WebCard 渲染', () {

    /// 直接泵卡片（ChatMetricsScope 用默认口径）。
    Future<void> pumpCard(WidgetTester tester, WebCardModel model) async {
      await tester.pumpWidget(MaterialApp(
        theme: buildDshTheme(Brightness.light),
        home: Scaffold(
          body: Builder(
            builder: (BuildContext ctx) =>
                WebCard(pal: DshPalette.of(ctx), model: model),
          ),
        ),
      ));
      await tester.pump();
    }

    testWidgets('image_search：有 http 缩略图就画 Image.network，文字字段保留',
        (WidgetTester tester) async {
      final model = webCardModel(
        toolName: 'image_search',
        argsJson: '{"type":"text_to_image","query":"橘猫"}',
        isError: false,
        settled: true,
        meta: <String, dynamic>{
          'searchType': 'text_to_image',
          'truncated': false,
          'sources': <Map<String, dynamic>>[
            <String, dynamic>{
              'url': 'https://example.com/post/1',
              'title': '一张猫图',
              'snippet': '橘猫',
              'publishedAt': '2026-02-02',
              'image': <String, dynamic>{
                'url': 'https://img.example.com/cat.jpg',
                'thumbnailUrl': 'https://img.example.com/cat-thumb.jpg',
              },
            },
          ],
        },
      )!;
      await pumpCard(tester, model);

      expect(find.byType(Image), findsOneWidget);
      // 缩略图地址是 thumbnailUrl（省流量），不是原图
      final img = tester.widget<Image>(find.byType(Image));
      expect((img.image as NetworkImage).url,
          'https://img.example.com/cat-thumb.jpg');
      expect(img.width, WebThumbnail.size);
      expect(img.height, WebThumbnail.size);

      expect(find.text('一张猫图'), findsOneWidget);
      expect(find.text('https://example.com/post/1'), findsOneWidget);
      expect(find.text('橘猫'), findsOneWidget);
      expect(find.text('2026-02-02'), findsOneWidget);
    });

    testWidgets('image_search：没有可用图时不画 Image（不占位、不崩）',
        (WidgetTester tester) async {
      final model = webCardModel(
        toolName: 'image_search',
        argsJson: '{"type":"text_to_image","query":"猫"}',
        isError: false,
        settled: true,
        meta: <String, dynamic>{
          'truncated': false,
          'sources': <Map<String, dynamic>>[
            <String, dynamic>{
              'url': 'https://example.com/post/2',
              'title': '只有文字',
              'image': <String, dynamic>{'url': 'data:image/png;base64,AAAA'},
            },
            <String, dynamic>{
              'url': 'https://example.com/post/3',
              'title': '根本没有图',
            },
          ],
        },
      )!;
      await pumpCard(tester, model);
      expect(find.byType(Image), findsNothing);
      expect(find.text('只有文字'), findsOneWidget);
      expect(find.text('根本没有图'), findsOneWidget);
    });

    testWidgets('image_to_image：显示「以图搜图」标签', (WidgetTester tester) async {
      final model = webCardModel(
        toolName: 'image_search',
        argsJson: '{"type":"image_to_image","image":{"url":"https://i/x.jpg"}}',
        isError: false,
        settled: true,
        meta: <String, dynamic>{
          'searchType': 'image_to_image',
          'truncated': false,
          'sources': <Map<String, dynamic>>[],
        },
      )!;
      await pumpCard(tester, model);
      expect(find.text(WebLocale.imageToImage), findsOneWidget);
      expect(find.text(WebLocale.noResults), findsOneWidget);
    });

    testWidgets('image_search 截断标记', (WidgetTester tester) async {
      final model = webCardModel(
        toolName: 'image_search',
        argsJson: '{"type":"text_to_image","query":"猫"}',
        isError: false,
        settled: true,
        meta: <String, dynamic>{
          'truncated': true,
          'sources': <Map<String, dynamic>>[],
        },
      )!;
      await pumpCard(tester, model);
      expect(find.text(WebLocale.sourcesTruncated), findsOneWidget);
    });

    testWidgets('web_search 不受影响：不画 Image', (WidgetTester tester) async {
      final model = webCardModel(
        toolName: 'web_search',
        argsJson: '{"queries":["x"]}',
        isError: false,
        settled: true,
        meta: <String, dynamic>{
          'truncated': false,
          'sources': <Map<String, dynamic>>[
            <String, dynamic>{
              'url': 'https://example.com/a',
              'title': 'A',
              // 即使误带了 image，web_search 也不解析
              'image': <String, dynamic>{'url': 'https://i/x.jpg'},
            },
          ],
        },
      )!;
      await pumpCard(tester, model);
      expect(find.byType(Image), findsNothing);
      expect(find.text('A'), findsOneWidget);
    });
  });

  group('WebThumbnail（加载 / 失败占位）', () {
    testWidgets('非 http 地址：直接是占位，不发请求', (WidgetTester tester) async {
      await tester.pumpWidget(MaterialApp(
        theme: buildDshTheme(Brightness.light),
        home: Scaffold(
          body: Builder(
            builder: (BuildContext ctx) => WebThumbnail(
              pal: DshPalette.of(ctx),
              image: const WebImage(url: 'data:image/png;base64,AA'),
            ),
          ),
        ),
      ));
      await tester.pump();
      expect(find.byType(Image), findsNothing);
      final box = tester.getSize(find.byType(WebThumbnail));
      expect(box.width, WebThumbnail.size);
      expect(box.height, WebThumbnail.size);
    });
  });
}