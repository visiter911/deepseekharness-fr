/// W3 批次：web_search / web_fetch 结果卡（原版 web-card-model.ts + web-row.tsx）。
///
/// 测真实行为：卡模型的五步判定、来源条目收窄、fetch 的 url+statusCode 两支、
/// 截断标记、href 只认 http(s)，以及找不到 web 工具时退回通用行。
library;

import 'package:dsh_flutter/ui/read_image_card.dart';
import 'package:dsh_flutter/ui/web_card.dart';
import 'package:flutter_test/flutter_test.dart';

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
}