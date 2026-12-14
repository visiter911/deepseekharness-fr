/// 模型徽标（badge）与目录加载失败的重试条，逐条照抄原版
/// `dsh-client-ui-model-selection` 的数据口径。
///
/// W7 条 3「模型徽标 badge」与条 4「目录/分组加载失败的重试条」的缺口都在
/// **数据面**，不在画法：
///   * 徽标：原版徽标是 provider 在 `GET /models` 的
///     `client_metadata["dsh"].badge` 里声明的（`dsh-llm-deepseek/src/listing.ts:150-170`），
///     经 `ModelCatalogModel.badge`（`dsh-api-session-controller/src/types.ts:110-118`）
///     上到模型目录。本内核的 `session/modelCatalog` 条目（`dsh-core-cpp/src/core/
///     endpoints.cc:902-941` 的 `make_entry`）**没有 badge 字段**，也从不读上游的
///     `client_metadata`——徽标文案在内核里根本不存在，客户端无从渲染。
///     详见报告「阻塞：内核缺 modelCartCatalog 的 badge 字段」。
///   * 分组失败条：原版逐 provider 一条 `warning.groupLoad`（`ModelSelect.tsx:556-561`），
///     数据来自 `directory.failures`（`client/directory.ts` 的 `ModelCatalogFailure`）。
///     本内核 `session/modelCatalog` 是**一次全量**调用，没有 per-provider 失败面；
///     客户端只有整次失败一个字符串（`lib/dsh/client.dart:431` 的 `_modelCatalogFailure`），
///     所以那条「整次失败」的 error.action 条已经在了（`ui/composer_controls.dart:1979`），
///     而**逐分组**那条没有数据源。
///
/// 本文件提供的是两点：
///   1. [ModelBadgeView]：徽标胶囊的**单一画法**——调用方拿到的就是原版的
///      `label + tone` 二元组，不自己拼尺寸；
///   2. [modelBadgeIndexOf]：把「内核条目 + 外部徽标表」合成 `ModelOption` 的纯函数，
///      将来内核一旦回传 badge，宿主只要把目录里的 `badge` 原样塞进
///      `ModelOption.fromJson`（`lib/dsh/models.dart:443` 已实现解析）即可。
///
/// 原版画法（全部在 `ModelSelect.module.css`）：
///   * `.badge { flex: none }`（:323-325）；
///   * `.badgedName { display:inline-flex; align-items:center; gap:4px; white-space:nowrap }`
///     （:308-315）；
///   * 位置：trigger 上徽标在名字**之前**、menu/option 在名字**之后**
///     （`ModelSelect.tsx:416-421`）。
library;

import 'package:material_ui/material_ui.dart';

import '../dsh/models.dart';
import '../dsh/theme.dart';
import 'composer_controls.dart'
    show ModelLabelPlacement, dshTagToneOf, modelRetryLabel;
import 'plugin_market_page.dart' show DshTag;

/// 徽标胶囊：文案 + 语义色，尺寸与 `DshTag` 同一组（圆角 999、padding 1×8、
/// 字号 11、行高 17、w500 —— `ui/plugin_market_page.dart:1500-1555` 的 `DshTag`，
/// 原版 `Tag.module.css:4-56`）。
///
/// 与 `ui/composer_controls.dart:1504` 的 `ModelLabel` 的分工：那个组件已经画出
/// 「名字 + 徽标」的组合（三种 placement）；本组件只负责**单独一枚徽标**，供
/// 其它宿主（设置页模型卡、轨迹页、侧栏）复用同一画法，避免各画各的尺寸。
class ModelBadgeView extends StatelessWidget {
  const ModelBadgeView({super.key, required this.badge, this.locale = 'zh'});

  final ModelBadge badge;

  /// 当前界面语言（原版 `resolveText` 按它取字典译文，`dsh-client-locale/src/client/
  /// index.ts:215-221`）。空串 = 缺省 zh。
  final String locale;

  @override
  Widget build(BuildContext context) {
    final String text = badge.resolveText(locale: locale.isEmpty ? 'zh' : locale);
    // 解析不出文案（词条缺 en / 空串）：按原版「不显示徽标」处理，
    // 而不是画一个空胶囊（`ModelSelect.tsx:416` 的 `badge === undefined` 同一结果）。
    if (text.isEmpty) return const SizedBox.shrink();
    return DshTag(label: text, tone: dshTagToneOf(badge.tone));
  }
}

/// 原版 `renderModelLabel` 的 badge 位置（`ModelSelect.tsx:418` / `:420`）。
///
/// 注意语义：`trigger` 时徽标在名字**前**，`menu`/`option` 时在名字**后**
/// —— 原版就是这么写的，不是笔误。
bool modelBadgePrecedesName(ModelLabelPlacement placement) =>
    placement == ModelLabelPlacement.trigger;

/// 把内核条目里可能出现的 `badge` 读成 [ModelBadge]；其它任何一个键缺失/非法都回 null。
///
/// 复用 `ModelBadge.fromJson`（`lib/dsh/models.dart:443-459`，逐条对应
/// `listing.ts:150-170` 的 `badgeOf`）：非法徽标 = 这一条不显示徽标，绝不影响模型本身。
ModelBadge? modelBadgeOf(Map<String, dynamic> catalogEntry) =>
    ModelBadge.fromJson(catalogEntry['badge']);

/// 目录加载失败的两档文案，逐字取自原版 `model` 命名空间字典
/// （`dsh-client-ui-model-selection/src/client/locales.ts:16` 与 `:30`）：
///   * 整次失败：`error.action` = 「模型操作失败：{message}」
///   * 逐分组失败：`warning.groupLoad` = 「{name} 加载失败：{message}」
///
/// 右边那颗按钮的文案是共享字典 `retry`（`dsh-client-locale/src/locales/zh.ts` 的
/// 「重试」，与 `ui/composer_controls.dart:1477` 同一个常量）。
class ModelCatalogFailureLocale {
  ModelCatalogFailureLocale._();

  /// 整次加载失败（`error.action`）。
  static String action(String message) => '模型操作失败：$message';

  /// 某 provider 分组加载失败（`warning.groupLoad`）。
  static String groupLoad({required String name, required String message}) =>
      '$name 加载失败：$message';
}

/// 一条「分组加载失败」条目（原版 `ModelCatalogFailure`，
/// `dsh-api-session-controller/src/types.ts:127-132`：`{id, name, message}`）。
@immutable
class ModelGroupFailure {
  const ModelGroupFailure({
    required this.id,
    required this.name,
    required this.message,
  });

  /// provider id。
  final String id;

  /// provider 显示名（原版在「DeepSeek 账号」这个 id 上换成 `provider.account` 的本地化名，
  /// `ModelSelect.tsx:558`）。
  final String name;

  final String message;

  /// 原版渲染这一行时的标题：`deepseek-account` 换成字典里的 `provider.account`
  /// （「DeepSeek 账号」，`locales.ts:13`），其它 provider 用 catalog 给的名字
  /// （`ModelSelect.tsx:558`）。
  String displayName() => id == 'deepseek-account' ? providerAccountName : name;

  /// 这一行要画的整句（`warning.groupLoad`）。
  String warningText() =>
      ModelCatalogFailureLocale.groupLoad(name: displayName(), message: message);

  /// 原版 `provider.account`（`locales.ts:13`）。
  static const String providerAccountName = 'DeepSeek 账号';

  /// 从 wire 形状解析（`{id, name, message}`）；任何一个字段不是字符串就跳过。
  static ModelGroupFailure? fromJson(Map<String, dynamic> json) {
    final Object? id = json['id'];
    final Object? name = json['name'];
    final Object? message = json['message'];
    if (id is! String || id.isEmpty) return null;
    if (name is! String || message is! String) return null;
    return ModelGroupFailure(id: id, name: name, message: message);
  }
}

/// 从 `session/modelCatalog` 的回包里读逐分组失败表；内核不回该键时返回空表。
///
/// 原版 `directory.failures` 的形状（`ModelSelect.tsx:68-74` 把它拼成 `failure/{id}` 行）；
/// 本内核目前从不发这个键，所以这里恒空——**不编数据**。
List<ModelGroupFailure> modelGroupFailuresOf(Object? catalogResult) {
  if (catalogResult is! Map) return const <ModelGroupFailure>[];
  final Object? raw = catalogResult['failures'];
  if (raw is! List) return const <ModelGroupFailure>[];
  final List<ModelGroupFailure> out = <ModelGroupFailure>[];
  for (final Object? item in raw) {
    if (item is! Map) continue;
    final ModelGroupFailure? failure =
        ModelGroupFailure.fromJson(Map<String, dynamic>.from(item));
    if (failure != null) out.add(failure);
  }
  return out;
}

/// 一条失败条（原版菜单里的 `.error` / `.warning` 条）。
///
/// 尺寸逐条取自 `ModelSelect.module.css:140-169`：
///   * 条：display flex、align-items flex-start、justify-content space-between、
///     `gap: 6px`、`margin-bottom: 3px`、`padding: 6px 7px`、圆角 `--dsw-radius-md`(12)、
///     `font-size: 11px` / `line-height: 16px`；
///   * `.error`：底 `--dsw-alias-interactive-bg-hover-danger`、字 `state-error-primary`；
///   * `.warning`：底 `--dsw-alias-bg-module-platform`、字 `state-warn-label`；
///   * `.retry`：`font-weight: 600`、透明底、文字与条同色、`cursor: pointer`。
///
/// 两种颜色本仓的取值：error 与 `ui/composer_controls.dart:1983-1986` 同一组
/// （design-platform.css:240/:392 的 rgba 字面）；warning 的底色取语义别名
/// `pal.modulePlatform`，字色取 `ui/skill_view.dart:101` 的 `stateWarnLabel`
/// （amber-600 rgb(221,134,41)，design-platform.css:294/:446）。
class ModelFailureStrip extends StatelessWidget {
  const ModelFailureStrip({
    super.key,
    required this.pal,
    required this.text,
    this.onRetry,
    this.tone = ModelFailureTone.error,
  });

  final DshPalette pal;

  /// 整句文案（[ModelCatalogFailureLocale] 或 [ModelGroupFailure.warningText]）。
  final String text;

  /// 右侧「重试」；null = 不画按钮（原版 `.retry` 只在 entries 里同处出现）。
  final VoidCallback? onRetry;

  /// `error` = 整次失败，`warning` = 逐分组失败。
  final ModelFailureTone tone;

  @override
  Widget build(BuildContext context) {
    // --dsw-alias-state-error-primary：亮 rgb(236,19,19) / 暗 rgb(242,90,90)
    // （design-platform.css:288/:440，与 composer_controls.dart:1985-1986 同值）。
    final Color errorTone =
        pal.dark ? const Color(0xFFF25A5A) : const Color(0xFFEC1313);
    // --dsw-alias-interactive-bg-hover-danger：亮 rgba(236,19,19,.05) /
    // 暗 rgba(242,90,90,.15)（design-platform.css:240/:392）。
    final Color errorFill =
        pal.dark ? const Color(0x26F25A5A) : const Color(0x0DEC1313);
    // --dsw-alias-state-warn-label：amber-600 rgb(221,134,41)，亮暗同值
    // （design-platform.css:294/:446）；底色 --dsw-alias-bg-module-platform = pal.modulePlatform。
    const Color warnTone = Color(0xFFDD8629);
    final Color fill =
        tone == ModelFailureTone.warning ? pal.modulePlatform : errorFill;
    final Color ink = tone == ModelFailureTone.warning ? warnTone : errorTone;
    return Container(
      margin: const EdgeInsets.only(bottom: 3),
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 6),
      decoration: BoxDecoration(
        color: fill,
        borderRadius: BorderRadius.circular(DshRadius.md),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Expanded(
            child: Text(
              text,
              style: TextStyle(fontSize: 11, height: 16 / 11, color: ink),
            ),
          ),
          if (onRetry != null) ...<Widget>[
            const SizedBox(width: 6),
            Semantics(
              button: true,
              label: modelRetryLabel,
              child: GestureDetector(
                onTap: onRetry,
                behavior: HitTestBehavior.opaque,
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 2),
                  child: Text(
                    modelRetryLabel,
                    style: TextStyle(
                      fontSize: 11,
                      height: 16 / 11,
                      fontWeight: FontWeight.w600,
                      color: ink,
                    ),
                  ),
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

/// 失败条的两档（原版 `.error` / `.warning`）。
enum ModelFailureTone { error, warning }

