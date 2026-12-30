/// 插件市场审计 #18-#21、#23、#38-#40 的回归证据。
library;

import 'package:dsh_flutter/dsh/plugin_market_adapter.dart';
import 'package:dsh_flutter/dsh/plugin_market_source.dart';
import 'package:flutter_test/flutter_test.dart';

/// 一个合法版本的索引形状。
Map<String, Object?> _version({
  String version = '1.2.3',
  Object? engines,
  Map<String, Object?>? source,
}) => <String, Object?>{
  'version': version,
  'publishTimestamp': 1700000000,
  'source': source ?? <String, Object?>{'type': 'npm', 'registry': 'https://r.example'},
  'engines': ?engines,
};

Map<String, Object?> _plugin({
  String name = 'dsh-demo',
  List<Map<String, Object?>>? versions,
}) => <String, Object?>{
  'name': name,
  'versions': versions ?? <Map<String, Object?>>[_version()],
};

void main() {
  group('#18 防御式读取：形状不对也不抛', () {
    test('versions 缺失 / 不是 List：给出空版本表', () {
      final e = DshPluginMarketSource.marketEntryOf(<String, Object?>{'name': 'x'});
      expect(e.name, 'x');
      expect(e.versions, isEmpty);
      expect(e.defaultVersion, isNull);
    });

    test('versions 里有非 Map 项：只跳过坏项', () {
      final e = DshPluginMarketSource.marketEntryOf(<String, Object?>{
        'name': 'x',
        'versions': <Object?>[_version(), 'not-a-map', 42],
      });
      expect(e.versions, hasLength(1));
    });

    test('repository 缺 url、keywords 含非字符串：不炸', () {
      final e = DshPluginMarketSource.marketEntryOf(<String, Object?>{
        'name': 'x',
        'repository': <String, Object?>{'directory': 'sub'},
        'metadata': <String, Object?>{
          'keywords': <Object?>['a', 1, null],
          'labels': 'not-a-list',
        },
        'versions': <Object?>[_version()],
      });
      expect(e.metadata.keywords, <String>['a'], reason: '保留字符串项，丢弃 1 与 null，不 cast');
      expect(e.metadata.labels, isEmpty, reason: '不是 List 时给空表');
      expect(e.repository, isNull, reason: '缺 url 的 repository 视为没有仓库');
    });

    test('source 不是 Map / publishTimestamp 是 double：按默认处理', () {
      final v = DshPluginMarketSource.marketVersionOf(
        <String, Object?>{'version': '1.0.0', 'publishTimestamp': 1.0, 'source': 'x'},
      );
      expect(v.publishTimestamp, 1);
      expect(v.version, '1.0.0');
    });
  });

  group('#39 install.spec 带上插件名', () {
    test('npm 来源：name@version 而不是 @version', () {
      final v = DshPluginMarketSource.marketVersionOf(
        _version(),
        pluginName: 'dsh-demo',
      );
      expect(v.install.spec, 'dsh-demo@1.2.3');
    });

    test('marketEntryOf 把插件名透传下去', () {
      final e = DshPluginMarketSource.marketEntryOf(_plugin(name: 'dsh-foo'));
      expect(e.versions.single.install.spec, 'dsh-foo@1.2.3');
    });
  });

  group('#19 engines.dsh 参与兼容判断', () {
    test('不满足 >= 要求：incompatible 且带上要求', () {
      final v = DshPluginMarketSource.marketVersionOf(
        _version(engines: <String, Object?>{'dsh': '>=0.5.0'}),
        currentDshVersion: '0.4.2',
      );
      expect(v.compatibility.compatible, isFalse);
      expect(v.compatibility.requirements['dsh'], '>=0.5.0');
      expect(v.compatibility.runtimeVersion, '0.4.2');
    });

    test('满足 >= 要求：compatible', () {
      final v = DshPluginMarketSource.marketVersionOf(
        _version(engines: <String, Object?>{'dsh': '>=0.4.0'}),
        currentDshVersion: '0.4.2',
      );
      expect(v.compatibility.compatible, isTrue);
    });

    test('^0.4.0 不跨主版本；当前 1.0.0 不满足', () {
      final v = DshPluginMarketSource.marketVersionOf(
        _version(engines: <String, Object?>{'dsh': '^0.4.0'}),
        currentDshVersion: '1.0.0',
      );
      expect(v.compatibility.compatible, isFalse);
    });

    test('没有 engines：一律 compatible', () {
      final v = DshPluginMarketSource.marketVersionOf(
        _version(),
        currentDshVersion: '0.4.2',
      );
      expect(v.compatibility.compatible, isTrue);
    });

    test('没给当前版本：不谎报不兼容', () {
      final v = DshPluginMarketSource.marketVersionOf(
        _version(engines: <String, Object?>{'dsh': '>=9.0.0'}),
      );
      expect(v.compatibility.compatible, isTrue,
          reason: '「不知道当前版本」不等于「不兼容」');
    });
  });

  group('#20 compareSemver 对异常版本号不抛', () {
    test('超长数字段：不再 FormatException', () {
      expect(() => compareSemver('99999999999999999999.0.0', '1.0.0'), returnsNormally);
    });

    test('缺段 / 空段：仍能比较', () {
      expect(() => compareSemver('1', '1.0.1'), returnsNormally);
      expect(compareSemver('1', '1.0.0'), 0);
      expect(compareSemver('1.0.1', '1'), greaterThan(0));
    });

    test('常规比较仍正确（含预发布）', () {
      expect(compareSemver('1.2.3', '1.2.4'), lessThan(0));
      expect(compareSemver('1.0.0-alpha', '1.0.0'), lessThan(0));
    });
  });

  group('#40 searchMarketIndex 负 limit', () {
    test('负 limit 返回空页，不抛 RangeError', () {
      final index = <String, Object?>{
        'title': 't',
        'plugins': <Object?>[_plugin()],
      };
      expect(
        () => searchMarketIndex(index, 'https://i.example', const MarketPageQuery(
          offset: 0,
          limit: -5,
        )),
        returnsNormally,
      );
      final page = searchMarketIndex(index, 'https://i.example', const MarketPageQuery(
        offset: 0,
        limit: -5,
      ));
      expect(page.entries, isEmpty);
    });
  });
}