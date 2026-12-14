import 'dart:io';

import 'package:dsh_flutter/dsh/plugin_market_adapter.dart';
import 'package:dsh_flutter/dsh/plugin_market_source.dart';
import 'package:dsh_flutter/ui/plugin_detail_document.dart';
import 'package:dsh_flutter/ui/plugin_market_page.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('detailLanguageChain（document.ts:16-22）', () {
    test('完整 id → 逐级前缀 → en，去重保序', () {
      expect(detailLanguageChain('zh-CN'), <String>['zh-cn', 'zh', 'en']);
      expect(detailLanguageChain('en'), <String>['en']);
      expect(detailLanguageChain('ZH'), <String>['zh', 'en']);
      expect(detailLanguageChain('pt-br-x'), <String>['pt-br-x', 'pt-br', 'pt', 'en']);
    });

    test('非法语言 id 退回只用 en', () {
      expect(detailLanguageChain(''), <String>['en']);
      expect(detailLanguageChain('中文'), <String>['en']);
    });
  });

  group('detailLocaleFileNames（document.ts:46-49）', () {
    test('两位地区给出大写别名', () {
      expect(detailLocaleFileNames('zh-cn'), <String>['zh-cn', 'zh-CN']);
      // 原版正则只换前缀不去锚尾：pt-br-x → pt-BR-x。
      expect(detailLocaleFileNames('pt-br-x'), <String>['pt-br-x', 'pt-BR-x']);
      expect(detailLocaleFileNames('en'), <String>['en']);
    });
  });

  group('detailDocumentPath（document.ts:31-40）', () {
    test('接受包根内的 Markdown 相对路径', () {
      expect(detailDocumentPath('README.md'), 'README.md');
      expect(detailDocumentPath('docs/guide.markdown'), 'docs/guide.markdown');
      expect(detailDocumentPath('  docs/a.MD '), 'docs/a.MD');
    });

    test('拒绝绝对路径 / 上跳 / 协议头 / 非 Markdown', () {
      expect(detailDocumentPath('/etc/passwd.md'), isNull);
      expect(detailDocumentPath('a/../b.md'), isNull);
      expect(detailDocumentPath('https://x.com/a.md'), isNull);
      expect(detailDocumentPath('docs/a.txt'), isNull);
      expect(detailDocumentPath('a\\b.md'), isNull);
      expect(detailDocumentPath(''), isNull);
      expect(detailDocumentPath(42), isNull);
    });
  });

  group('detailMarkdown（document.ts:67-75）', () {
    test('去 BOM 与开头 front matter', () {
      expect(detailMarkdown('﻿# 标题'), '# 标题');
      expect(detailMarkdown('---\ntitle: x\n---\n正文'), '正文');
    });

    test('没有 front matter 时原样返回', () {
      expect(detailMarkdown('# 标题'), '# 标题');
    });
  });

  group('detailFailureText（locales.ts:296-302）', () {
    test('五档各自的句子', () {
      expect(detailFailureText(DetailFailureKind.tooLarge), '详细介绍超过大小限制，未加载');
      expect(detailFailureText(DetailFailureKind.network), '无法连接到详细介绍的来源');
      expect(detailFailureText(DetailFailureKind.invalid), '插件声明的详细介绍文件无效');
      expect(detailFailureText(DetailFailureKind.denied), '无法读取详细介绍');
      expect(detailFailureText(DetailFailureKind.gitUnavailable), '无法读取详细介绍');
      expect(detailFailureText(DetailFailureKind.other), '无法读取详细介绍');
    });
  });

  group('detailReadFromFsValue（fs/readFile 回包）', () {
    test('纯文本 → 读到了正文', () {
      final DetailDocumentRead read = detailReadFromFsValue('locale/zh.json', <String, dynamic>{
        'content': '# 标题',
        'size': 5,
        'truncated': false,
        'binary': false,
      });
      expect(read.markdown, '# 标题');
      expect(read.failure, isNull);
    });

    test('truncated → too-large；binary / 非字符串 → invalid', () {
      expect(
        detailReadFromFsValue('a.md', <String, dynamic>{'content': 'x', 'truncated': true}).failure,
        DetailFailureKind.tooLarge,
      );
      expect(
        detailReadFromFsValue('a.md', <String, dynamic>{'content': '', 'binary': true}).failure,
        DetailFailureKind.invalid,
      );
      expect(
        detailReadFromFsValue('a.md', <String, dynamic>{'content': 3}).failure,
        DetailFailureKind.invalid,
      );
    });
  });

  group('detailFailureFromCode', () {
    test('内核错误码映射到种类', () {
      expect(detailFailureFromCode('gateway/not-found'), DetailFailureKind.invalid);
      expect(detailFailureFromCode('io/error'), DetailFailureKind.denied);
      expect(detailFailureFromCode('transport/error'), DetailFailureKind.network);
      expect(detailFailureFromCode('gateway/arguments-invalid'), DetailFailureKind.tooLarge);
      expect(detailFailureFromCode('weird'), DetailFailureKind.other);
      expect(detailFailureFromCode(null), DetailFailureKind.other);
    });
  });

  group('DetailLocaleDeclaration（document.ts:54-61）', () {
    test('声明了合法 detail', () {
      final DetailLocaleDeclaration d = DetailLocaleDeclaration.fromLocaleFile(
        '{"meta": {"detail": "docs/zh.md"}}',
      );
      expect(d.path, 'docs/zh.md');
      expect(d.invalid, isFalse);
    });

    test('没有 meta.detail → none；坏 JSON / 非法 detail → invalid', () {
      expect(DetailLocaleDeclaration.fromLocaleFile('{"meta": {}}').path, isNull);
      expect(DetailLocaleDeclaration.fromLocaleFile('not json').invalid, isTrue);
      expect(
        DetailLocaleDeclaration.fromLocaleFile('{"meta": {"detail": "../x.md"}}').invalid,
        isTrue,
      );
    });
  });

  group('detailJoinPath', () {
    test('拼包目录；绝对路径原样', () {
      expect(detailJoinPath('/data/plugin', 'docs/a.md'), '/data/plugin/docs/a.md');
      expect(detailJoinPath('/data/plugin/', 'docs/a.md'), '/data/plugin/docs/a.md');
      expect(detailJoinPath('/data/plugin', '/abs/a.md'), '/abs/a.md');
    });
  });

  group('compareSemver（原版 semver.rcompare）', () {
    test('主版本 > 次版本 > 修版本 > 预发布', () {
      expect(compareSemver('1.2.0', '1.1.9'), greaterThan(0));
      expect(compareSemver('2.0.0', '1.9.9'), greaterThan(0));
      expect(compareSemver('1.0.0', '1.0.0-rc.1'), greaterThan(0));
      expect(compareSemver('1.0.0-rc.2', '1.0.0-rc.10'), lessThan(0));
      expect(compareSemver('1.0.0-alpha', '1.0.0-alpha.1'), lessThan(0));
      expect(compareSemver('1.0.0', '1.0.0'), 0);
    });
  });

  group('parseMarketIndex（index.ts:303-320）', () {
    Map<String, Object?> validIndex() => <String, Object?>{
          'format': 1,
          'title': <String, String>{'zh': '测试', 'en': 'Test'},
          'plugins': <Object?>[
            <String, Object?>{
              'name': 'dsh-plugin-demo',
              'versions': <Object?>[
                <String, Object?>{
                  'version': '1.0.0',
                  'publishTimestamp': 1700000000,
                  'source': <String, Object?>{'type': 'npm'},
                },
                <String, Object?>{
                  'version': '1.2.0',
                  'publishTimestamp': 1710000000,
                  'source': <String, Object?>{'type': 'npm', 'registry': 'https://npm.example.com/'},
                },
              ],
              'metadata': <String, Object?>{'keywords': <String>['demo']},
            },
          ],
        };

    test('合法索引：版本按 SemVer 降序', () {
      final Map<String, Object?> parsed =
          parseMarketIndex(validIndex(), 'https://example.com/index.json');
      final List<Object?> plugins = (parsed['plugins']! as List<Object?>).cast<Object?>();
      expect(plugins, hasLength(1));
      final Map<Object?, Object?> plugin = plugins.first! as Map<Object?, Object?>;
      expect(plugin['name'], 'dsh-plugin-demo');
      final List<Object?> versions = (plugin['versions']! as List<Object?>).cast<Object?>();
      expect(versions, hasLength(2));
      expect((versions.first! as Map<Object?, Object?>)['version'], '1.2.0');
      expect((versions.last! as Map<Object?, Object?>)['version'], '1.0.0');
    });

    test('format 不是 1 / plugins 不是数组 → 违规', () {
      expect(
        () => parseMarketIndex(<String, Object?>{'format': 2}, 'https://e.com/a'),
        throwsA(isA<MarketIndexViolation>()),
      );
      expect(
        () => parseMarketIndex(
          <String, Object?>{'format': 1, 'title': 'x', 'plugins': 1},
          'https://e.com/a',
        ),
        throwsA(isA<MarketIndexViolation>()),
      );
    });

    test('标题对象必须含 en', () {
      expect(
        () => parseMarketIndex(
          <String, Object?>{
            'format': 1,
            'title': <String, String>{'zh': '只有中文'},
            'plugins': <Object?>[],
          },
          'https://e.com/a',
        ),
        throwsA(isA<MarketIndexViolation>()),
      );
    });

    test('版本重复 / 非法 SemVer → 违规', () {
      final Map<String, Object?> dup = validIndex();
      (dup['plugins']! as List<Object?>).first = <String, Object?>{
        'name': 'x',
        'versions': <Object?>[
          <String, Object?>{
            'version': '1.0.0',
            'publishTimestamp': 1,
            'source': <String, Object?>{'type': 'npm'},
          },
          <String, Object?>{
            'version': '1.0.0',
            'publishTimestamp': 2,
            'source': <String, Object?>{'type': 'npm'},
          },
        ],
      };
      expect(() => parseMarketIndex(dup, 'https://e.com/a'), throwsA(isA<MarketIndexViolation>()));

      final Map<String, Object?> badVer = <String, Object?>{
        'format': 1,
        'title': 't',
        'plugins': <Object?>[
          <String, Object?>{
            'name': 'p',
            'versions': <Object?>[
              <String, Object?>{
                'version': 'v1',
                'publishTimestamp': 1,
                'source': <String, Object?>{'type': 'npm'},
              },
            ],
          },
        ],
      };
      expect(() => parseMarketIndex(badVer, 'https://e.com/a'), throwsA(isA<MarketIndexViolation>()));
    });

    test('git 来源要求 40 位小写 commit', () {
      final Map<String, Object?> git = <String, Object?>{
        'format': 1,
        'title': 't',
        'plugins': <Object?>[
          <String, Object?>{
            'name': 'p',
            'versions': <Object?>[
              <String, Object?>{
                'version': '1.0.0',
                'publishTimestamp': 1,
                'source': <String, Object?>{
                  'type': 'git',
                  'url': 'https://github.com/o/r',
                  'commit': 'ABCDEF',
                },
              },
            ],
          },
        ],
      };
      expect(() => parseMarketIndex(git, 'https://e.com/a'), throwsA(isA<MarketIndexViolation>()));
    });
  });

  group('searchMarketIndex（分页与过滤）', () {
    Map<String, Object?> index() => <String, Object?>{
          'format': 1,
          'title': <String, String>{'zh': '索引', 'en': 'Index'},
          'plugins': <Object?>[
            for (var i = 0; i < 5; i++)
              <String, Object?>{
                'name': 'plugin-$i',
                'metadata': <String, Object?>{'keywords': <String>['k$i']},
                'versions': <Object?>[
                  <String, Object?>{
                    'version': '1.0.0',
                    'publishTimestamp': 1000 + i,
                    'source': <String, Object?>{'type': 'npm'},
                  },
                ],
              },
          ],
        };

    test('分页：limit 2 → nextOffset 与末页 null', () {
      final MarketPage first = searchMarketIndex(
        index(),
        'https://e.com/a',
        const MarketPageQuery(limit: 2),
      );
      expect(first.total, 5);
      expect(first.entries.length, 2);
      expect(first.nextOffset, 2);
      final MarketPage second = searchMarketIndex(
        index(),
        'https://e.com/a',
        const MarketPageQuery(limit: 2, offset: 4),
      );
      expect(second.entries.length, 1);
      expect(second.nextOffset, isNull);
    });

    test('按发布时间的升 / 降序', () {
      final MarketPage asc = searchMarketIndex(
        index(),
        'https://e.com/a',
        const MarketPageQuery(sort: 'published', direction: 'asc', limit: 10),
      );
      expect(asc.entries.first['name'], 'plugin-0');
      final MarketPage desc = searchMarketIndex(
        index(),
        'https://e.com/a',
        const MarketPageQuery(sort: 'published', direction: 'desc', limit: 10),
      );
      expect(desc.entries.first['name'], 'plugin-4');
    });

    test('文字过滤命中关键词', () {
      final MarketPage page = searchMarketIndex(
        index(),
        'https://e.com/a',
        const MarketPageQuery(text: 'k3', limit: 10),
      );
      expect(page.total, 1);
      expect(page.entries.first['name'], 'plugin-3');
    });
  });

  group('MarketSourceStore（索引源持久化）', () {
    test('写入后能读回；非法 JSON 当没有源', () async {
      final Directory tmp = await Directory.systemTemp.createTemp('w8_market');
      addTearDown(() => tmp.delete(recursive: true));
      final MarketSourceStore store = MarketSourceStore(dir: Future<String>.value(tmp.path));
      expect(await store.read(), isEmpty);
      expect(await store.write(<String>['https://a.example/index.json']), isTrue);
      expect(await store.read(), <String>['https://a.example/index.json']);
      await File('${tmp.path}/plugins/index-sources.json').writeAsString('garbage');
      expect(await store.read(), isEmpty);
    });
  });

  group('validateMarketSource', () {
    test('只收 http(s)，无凭据、无 #', () {
      expect(validateMarketSource('https://a.example/index.json'), isNull);
      expect(validateMarketSource('ftp://a.example/i.json'), MarketSourceProblem.invalid);
      expect(validateMarketSource('https://u:p@a.example/i.json'), MarketSourceProblem.invalid);
      expect(validateMarketSource('https://a.example/i.json#x'), MarketSourceProblem.invalid);
      expect(validateMarketSource('not a url'), MarketSourceProblem.invalid);
    });
  });

  group('marketInstallTarget（index.ts:329-334）', () {
    test('npm 来源拼 name@version，并带上注册表', () {
      final MarketListingVersion v = DshPluginMarketSource.marketVersionOf(<String, Object?>{
        'version': '1.2.0',
        'publishTimestamp': 1,
        'source': <String, Object?>{'type': 'npm', 'registry': 'https://npm.example.com/'},
      });
      expect(v.install.registry, 'https://npm.example.com/');
      expect(v.source.kind, 'npm');
    });

    test('git 来源拼 git+https#commit&path', () {
      final MarketListingVersion v = DshPluginMarketSource.marketVersionOf(<String, Object?>{
        'version': '0.1.0',
        'publishTimestamp': 1,
        'source': <String, Object?>{
          'type': 'git',
          'url': 'https://github.com/o/r',
          'commit': '0123456789012345678901234567890123456789',
          'path': 'pkg',
        },
      });
      expect(
        v.install.spec,
        'git+https://github.com/o/r#0123456789012345678901234567890123456789&path:/pkg',
      );
    });
  });
}