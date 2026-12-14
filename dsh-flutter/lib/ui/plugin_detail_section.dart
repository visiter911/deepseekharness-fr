/// 插件条目详情查看器：市场「查看详情 / 点卡片标题」与推荐卡「查看详情」共用的那一页。
///
/// 原版依据（路径相对 node_modules/@deepseek-ai/）：
///   * 条目标题是打开条目页的**按钮**：dsh-client-ui-plugin-market/src/client/DiscoverSection.tsx:153
///     （`aria-label={t('openEntry', { name: title })}` 与 `onClick={onOpen}`）；
///     打开的是同一张卡的条目页 —— DiscoverSection.tsx:218 的 EntryDetail，
///     挂载点 DiscoverSection.tsx:453-459（`opened` 变 null 就回列表）。
///   * 条目页结构：面包屑「发现」→ 头（48 图标 + 标题 20/28 500 + 版本 Tag +
///     动作）→ 描述 14/22 secondary → 兼容性提示 → 详细介绍 → 版本段 ——
///     DiscoverSection.tsx:218-310，尺寸见 DiscoverSection.module.css:242-305。
///   * 详细介绍块由 PluginDetailSection 读该版本 Markdown ——
///     dsh-client-ui-plugin-market/src/client/PluginDetailSection.tsx:25-46；
///     文案键 detailTitle/detailLoading/detailFailed/retry —— plugin-market locales.ts:8,94-96。
///   * 推荐卡点标题 → pluginNavigation.openBundle(packageName) ——
///     dsh-client-ui-plugin-recommendations/src/client/Card.tsx:131-137 与 mount.ts:41；
///     它落到插件页的 package 视图 —— dsh-client-ui-plugin-manager/src/client/index.ts:159-163
///     （`setTab('installed')` + `setView({kind:'package', name})`）。
///
/// 这里做的是「手机上的那一层壳」：左上返回 + 条目正文，正文是从已移植的
/// [PluginMarketPage] 里**复用**的（自己另起一份卡片/版本列表就会与市场页不一致）。
library;

import 'package:material_ui/material_ui.dart';

import '../dsh/icons.dart';
import '../dsh/theme.dart';
import 'motion.dart';
import 'plugin_detail_document.dart';
import 'plugin_market_page.dart';

/// 面包屑「发现」的返回键（DiscoverSection.module.css:242-269）。
class DetailBackCrumb extends StatelessWidget {
  const DetailBackCrumb({super.key, this.label = MarketCopy.backToList, this.onTap});

  final String label;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final DshPalette pal = DshPalette.of(context);
    return Pressable(
      enableHaptic: false,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            // 原版 .crumb 的 chevron 顺时针转 90 度（CSS:245-250）。
            Transform.rotate(
              angle: 1.5707963267948966,
              child: DshIcon(
                path: DshIcons.chevronDown,
                viewBox: DshIcons.chevronDownVb,
                size: 14,
                color: pal.labelTertiary,
              ),
            ),
            const SizedBox(width: 6),
            Text(
              label,
              style: TextStyle(
                fontSize: 12.5,
                height: 18 / 12.5,
                color: pal.labelTertiary,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 详细介绍块的读取与渲染（PluginDetailSection.tsx:25-46 的替身）。
///
/// 原版 state 三态：loading / ready(found|empty) / error(failureKind)。
/// 这里把「读」抽到 [Future] 上，UI 只负责画；`null` 表示这一版本没有文档，
/// 整块不渲染（PluginDetailSection.tsx:46 / DetailDocument 的 null 分支）。
class PluginDetailSection extends StatefulWidget {
  const PluginDetailSection({
    super.key,
    required this.pal,
    required this.read,
    this.title = true,
  });

  final DshPalette pal;

  /// 一次读取；抛 [DshRpcError] 由本组件翻成失败文案。
  final Future<String?> Function() read;

  /// 是否画「详细介绍」小标题（原版 DetailDocument 自带该标题）。
  final bool title;

  @override
  State<PluginDetailSection> createState() => _PluginDetailSectionState();
}

class _PluginDetailSectionState extends State<PluginDetailSection> {
  String? _markdown;
  bool _loading = true;
  DetailFailureKind? _failure;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _failure = null;
    });
    try {
      final String? markdown = await widget.read();
      if (!mounted) return;
      setState(() {
        _loading = false;
        _markdown = markdown;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _failure = _kindOf(e);
      });
    }
  }

  /// 错误 → 原版五档（dsh-plugin-detail/src/types.ts:3-9 + 客户端 other）。
  static DetailFailureKind _kindOf(Object error) {
    if (error is DetailReadException) return error.kind;
    return DetailFailureKind.network;
  }

  @override
  Widget build(BuildContext context) {
    final DshPalette pal = widget.pal;
    final String? markdown = _markdown;
    if (_loading) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          if (widget.title) _sectionTitle(pal),
          Text(
            DetailCopy.loading,
            style: TextStyle(fontSize: 13, height: 18 / 13, color: pal.labelTertiary),
          ),
        ],
      );
    }
    final DetailFailureKind? failure = _failure;
    if (failure != null) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          if (widget.title) _sectionTitle(pal),
          Text(
            detailFailureText(failure),
            style: TextStyle(fontSize: 13, height: 18 / 13, color: DshColors.error),
          ),
          const SizedBox(height: 6),
          // 原版 DetailDocument 的错误态带「重试」（labels.retry）。
          DshButton(
            label: DetailCopy.retry,
            size: DshButtonSize.sm,
            variant: DshButtonVariant.outline,
            onPressed: _load,
          ),
        ],
      );
    }
    if (markdown == null || markdown.trim().isEmpty) {
      // 没有文档：整块不渲染（PluginDetailSection.tsx:46）。
      return const SizedBox.shrink();
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        if (widget.title) _sectionTitle(pal),
        // 正文 14/24（DetailDocument 的 MarkdownText 排版；纯文本兜底）。
        Text(
          markdown,
          style: TextStyle(fontSize: 14, height: 24 / 14, color: pal.labelSecondary),
        ),
      ],
    );
  }

  Widget _sectionTitle(DshPalette pal) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Text(
        DetailCopy.title,
        style: TextStyle(
          fontSize: 14,
          height: 20 / 14,
          fontWeight: FontWeight.w500,
          color: pal.labelPrimary,
        ),
      ),
    );
  }
}

/// 详情读取失败时带种类的异常（[PluginDetailSection] 的 `_kindOf` 认它）。
class DetailReadException implements Exception {
  const DetailReadException(this.kind, this.message);

  final DetailFailureKind kind;
  final String message;

  @override
  String toString() => 'DetailReadException($kind): $message';
}
