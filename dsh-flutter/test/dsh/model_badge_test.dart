/// 模型 badge 与 agent-preset 的 requiresCodingTools 过滤：**逐值**证据。
///
/// 期望值全部来自原版源码，不是手写的：
///   * badge 类型与 tone 域：`dsh-llm/src/types.ts:354-366`；
///   * badge 的解析规则（缺 en 判非法、tone 不认得回落 neutral）：
///     `dsh-llm-deepseek/src/listing.ts:117-170`；
///   * badge 在目录上的位置：`dsh-api-session-controller/src/types.ts:110-118`
///     （`ModelCatalogModel.badge?`）；
///   * `resolveText` 的回落链：`dsh-client-locale/src/client/index.ts:215-221`；
///   * `requiresCodingTools` 与 `isBuiltInPreset`：
///     `dsh-client-ui-agent-preset/src/client/settings-store.ts:53-55` +
///     `dsh-agent-preset-registry/src/display.ts:53-55`；
///   * `ui-settings.enabled` 的命名空间与默认值：
///     `dsh-client-ui-settings/src/developer-tools-settings.ts:5,10,14-16`。
library;

import 'package:dsh_flutter/dsh/developer_tools.dart';
import 'package:dsh_flutter/dsh/models.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('ModelBadge.fromJson（原版 listing.ts:150-170 的 badgeOf）', () {
    test('字面串 text：原样成为文案，tone 缺省 neutral', () {
      final ModelBadge? badge =
          ModelBadge.fromJson(<String, dynamic>{'text': 'NEW'});
      expect(badge, isNotNull);
      expect(badge!.tone, 'neutral');
      expect(badge.resolveText(), 'NEW');
    });

    test('四个合法 tone 全部保留（types.ts:358 只有这四个）', () {
      for (final String tone in <String>[
        'neutral',
        'info',
        'success',
        'warning',
      ]) {
        final ModelBadge? badge = ModelBadge.fromJson(
          <String, dynamic>{'text': 'BETA', 'tone': tone},
        );
        expect(badge!.tone, tone, reason: 'tone $tone 不该被改写');
      }
    });

    test('不认得的 tone 回落 neutral（listing.ts:168）', () {
      final ModelBadge? badge = ModelBadge.fromJson(
        <String, dynamic>{'text': 'X', 'tone': 'danger'},
      );
      expect(badge!.tone, 'neutral');
    });

    test('没有 badge 字段 -> null（原版「无 badge 不画」）', () {
      expect(ModelBadge.fromJson(null), isNull);
      expect(
        ModelOption.fromJson(<String, dynamic>{'id': 'm1', 'name': 'M1'}).badge,
        isNull,
      );
    });

    test('badge 不是对象 -> null（listing.ts:156-157 判非法后整枚不显示）', () {
      expect(ModelBadge.fromJson('NEW'), isNull);
      expect(ModelBadge.fromJson(<String, dynamic>{}), isNull);
    });

    test('字典缺 en -> null（listing.ts:137-140）', () {
      expect(
        ModelBadge.fromJson(<String, dynamic>{
          'text': <String, dynamic>{'zh': '新'},
        }),
        isNull,
      );
    });

    test('字典含 en 才收；按 locale 取、缺则回落 en（locale resolveText:215-221）', () {
      final ModelBadge? badge = ModelBadge.fromJson(
        <String, dynamic>{
          'text': <String, dynamic>{'en': 'New', 'zh': '新'},
          'tone': 'info',
        },
      );
      expect(badge!.resolveText(locale: 'zh'), '新');
      expect(badge.resolveText(locale: 'en'), 'New');
      // 没有 ja 的译文 -> 回落 en（原版 fallbackChain 的终点就是 text.en）。
      expect(badge.resolveText(locale: 'ja'), 'New');
    });
  });

  group('ModelOption.fromJson 读 badge（目录条目带 badge 就显示）', () {
    test('条目带 badge -> 解析出来；不带 -> null', () {
      final ModelOption withBadge = ModelOption.fromJson(<String, dynamic>{
        'id': 'deepseek-v4',
        'name': 'DeepSeek V4',
        'badge': <String, dynamic>{'text': 'NEW', 'tone': 'success'},
      });
      expect(withBadge.badge, isNotNull);
      expect(withBadge.badge!.tone, 'success');
      expect(withBadge.badge!.resolveText(), 'NEW');

      final ModelOption plain = ModelOption.fromJson(<String, dynamic>{
        'id': 'deepseek-v3',
        'name': 'DeepSeek V3',
      });
      expect(plain.badge, isNull);
    });
  });

  group('requiresCodingTools（settings-store.ts:53-55）', () {
    test('内置 ptc / minimal 需要 Coding Tools', () {
      expect(requiresCodingTools('ptc'), isTrue);
      expect(requiresCodingTools('minimal'), isTrue);
    });

    test('内置 standard / cordis 不需要', () {
      expect(requiresCodingTools('standard'), isFalse);
      expect(requiresCodingTools('cordis'), isFalse);
    });

    test('自定义预设（发布了 name）永远不需要 —— 即使 id 撞上 ptc', () {
      // display.ts:53-55：isBuiltInPreset 要求 name === undefined。
      expect(requiresCodingTools('ptc', hasPublishedName: true), isFalse);
      expect(requiresCodingTools('minimal', hasPublishedName: true), isFalse);
    });

    test('未知 id 不需要', () {
      expect(requiresCodingTools('my-preset'), isFalse);
    });
  });

  group('visibleAgentPresetIds（两处消费点共用的过滤）', () {
    const List<String> all = <String>['standard', 'ptc', 'minimal', 'cordis'];

    test('偏好开启 -> 四档全出（AgentPresetSeat.tsx:106 的 developerTools 分支）', () {
      expect(
        visibleAgentPresetIds(all, developerTools: true),
        all,
      );
    });

    test('偏好关闭 -> 只剩 standard / cordis，顺序不变', () {
      expect(
        visibleAgentPresetIds(all, developerTools: false),
        <String>['standard', 'cordis'],
      );
    });
  });

  group('偏好本身的命名空间与默认值（developer-tools-settings.ts:5,10,14-16）', () {
    test('命名空间是 ui-settings、字段是 enabled、schema 默认 true', () {
      expect(developerToolsNamespace, 'ui-settings');
      expect(developerToolsEnabledKey, 'enabled');
      expect(developerToolsDefaultEnabled, isTrue);
    });

    test('内置 id 集合恰好是 display.ts:40-45 的那四个', () {
      expect(
        builtInAgentPresetIds,
        <String>{'standard', 'ptc', 'minimal', 'cordis'},
      );
    });
  });
}
