import 'package:material_ui/material_ui.dart';

import '../dsh/client.dart';
import '../dsh/theme.dart';
import 'diff_review_page.dart';
import '../dsh/turn_changes.dart';
import 'motion.dart';

/// 轮末变更卡：把一轮写过哪些文件、加删多少行摊成一张卡片。
///
/// 原版 `ui-deliverables` 的 `ChangedFiles`：
///   * 卡片容器：`ChangedFiles.module.css:2`——0.5px `border-l2`、
///     `--dsw-radius-lg`(16)、底色 `--dsw-alias-bg-layer-1`；
///   * 头行：`ChangedFiles.module.css:4,13-18`——40px 图标块 + 13/20 w500 标题；
///     计数 `Counts` 在 `ChangedFiles.tsx:22-39`，加绿减红；
///   * 文件行：`ChangedFiles.module.css:33,41-42`——12px 等宽/`--dsw-font-family`
///     路径单行省略，右侧 +N −M；
///   * 折叠：`ChangedFiles.tsx:18` 的 `COLLAPSED_ROWS = 4`
///     （`Deliverables.tsx:21` 同名常量 `COLLAPSED_PRESENTED_COUNT = 4`），
///     超出时底部一行折叠开关（`ChangedFiles.module.css:43`）；
///   * 空摘要不出卡片：`Deliverables.tsx:86-88`。
///
/// 本移植版按 320dp 窄屏收敛：卡片内边距 12、行高 60、只保留路径与计数，
/// 展开后不再做悬停 diff 预览。
class ChangesCard extends StatefulWidget {
  const ChangesCard({
    super.key,
    required this.pal,
    required this.changes,
    this.client,
  });

  /// 主题色板：原版所有颜色取语义别名，这里同样不写字面量。
  final DshPalette pal;

  /// 客户端：点文件行要读文件内容做 diff。为空则退化成只读展示。
  final DshClient? client;

  /// 一轮的变更摘要。
  final TurnChanges changes;

  @override
  State<ChangesCard> createState() => _ChangesCardState();
}

class _ChangesCardState extends State<ChangesCard> {
  /// 折叠阈值：原版 `COLLAPSED_ROWS` / `COLLAPSED_PRESENTED_COUNT` 都是 4。
  static const int _collapsedCount = 4;

  bool _expanded = false;

  @override
  Widget build(BuildContext context) {
    final pal = widget.pal;
    final changes = widget.changes;
    // 原版在文件列表为空时根本不渲染这张卡（Deliverables.tsx:86-88）。
    if (changes.isEmpty) return const SizedBox.shrink();

    final total = changes.files.length;
    final foldable = total > _collapsedCount;
    final rows = foldable && !_expanded
        ? changes.files.take(_collapsedCount)
        : changes.files;

    return Padding(
      // 原版卡片 margin-top 4（ChangedFiles.module.css:2），其余留白由消息列给。
      padding: const EdgeInsets.only(top: 4),
      child: Container(
        width: double.infinity,
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          color: pal.inputMajor,
          borderRadius: BorderRadius.circular(DshRadius.lg),
          border: Border.all(color: pal.borderL2, width: 0.5),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            _header(pal, total, changes),
            const SizedBox(height: DshSpace.sm),
            // 原版列表顶边有一条 0.5px 分隔线（.list border-top）。
            Container(height: 0.5, color: pal.borderL2),
            for (final file in rows) _fileRow(context, pal, file),
            if (foldable) _toggle(pal, total),
          ],
        ),
      ),
    );
  }

  // ------------------------------------------------------------------ 头行

  /// 头行：文件图标 14 + 「N 个文件」13/20 + 右端 +加 −删（12/18 w500）。
  Widget _header(DshPalette pal, int total, TurnChanges changes) {
    return Row(
      children: [
        Icon(Icons.description_outlined, size: 14, color: pal.labelTertiary),
        const SizedBox(width: 6),
        Expanded(
          child: Text(
            '$total 个文件',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 13,
              height: 20 / 13,
              color: pal.labelPrimary,
            ),
          ),
        ),
        // 原版计数用等宽字体 + 6px 间距（ChangedFiles.module.css:17）。
        _counts(pal, changes.added, changes.removed, bold: true),
      ],
    );
  }

  /// 「+N −M」：加绿、删红（ChangedFiles.module.css:30-31）。
  Widget _counts(DshPalette pal, int added, int removed, {bool bold = false}) {
    final style = TextStyle(
      fontSize: 12,
      height: 18 / 12,
      fontWeight: bold ? FontWeight.w500 : FontWeight.w400,
      fontFamily: DshFonts.code,
    );
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          '+$added',
          style: style.copyWith(color: DshColors.success),
        ),
        const SizedBox(width: 6),
        Text(
          '−$removed',
          style: style.copyWith(color: DshColors.error),
        ),
      ],
    );
  }

  // ---------------------------------------------------------------- 文件行

  /// 一个文件：40×40 图标块 + 路径 13/20 单行省略 + 右端计数。
  ///
  /// 行高 60 是原版 `.row` 的移动端对应值（原版 `min-height: 24px`，
  /// 触摸端 `min-height: 44px`——`ChangedFiles.module.css:33,48-50`）；
  /// 40px 图标块与 `padding: 0 8` 取自同文件 `.tile`(13) 与窄屏收敛。
  Widget _fileRow(BuildContext context, DshPalette pal, ChangedFile file) {
    return Pressable(
      scale: 0.98,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        // 原版点击文件行会在右侧栏打开该文件的 diff（ChangedFiles.tsx:86）。
        // 手机窄屏放不下「列表 + diff」双栏，改成整页。
        onTap: widget.client == null
            ? null
            : () {
          final client = widget.client!;
          Navigator.of(context).push(
            MaterialPageRoute<void>(
              builder: (_) => DiffReviewPage(
                pal: pal,
                client: client,
                path: file.path,
                name: file.path.split('/').last,
              ),
            ),
          );
        },
        child: SizedBox(
          height: 60,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8),
            child: Row(
              children: [
                Container(
                  width: 40,
                  height: 40,
                  decoration: BoxDecoration(
                    color: pal.selector,
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Icon(
                    Icons.insert_drive_file_outlined,
                    size: 20,
                    color: pal.labelSecondary,
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    file.display,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 13,
                      height: 20 / 13,
                      color: pal.labelSecondary,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                _counts(pal, file.added, file.removed),
              ],
            ),
          ),
        ),
      ),
    );
  }

  // ---------------------------------------------------------------- 折叠行

  /// 底部折叠开关：13/20 tertiary（原版 `.toggle` 12/18，窄屏上抬一档）。
  Widget _toggle(DshPalette pal, int total) {
    // 原版文案：折叠态「全部 N 个文件」，展开态「收起」
    // （locales.ts:39-40 的 changes.all / changes.collapse）。
    // 320dp 上「全部 N 个文件」说不清还能展开多少，改成「展开其余 N 个」。
    final hidden = total - _collapsedCount;
    final label = _expanded ? '收起' : '展开其余 $hidden 个文件';
    return Pressable(
      scale: 0.98,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () => setState(() => _expanded = !_expanded),
        child: Padding(
          padding: const EdgeInsets.only(top: 10, bottom: 2),
          child: Row(
            children: [
              Text(
                label,
                style: TextStyle(
                  fontSize: 13,
                  height: 20 / 13,
                  color: pal.labelTertiary,
                ),
              ),
              const SizedBox(width: 4),
              // 原版折叠图标 14px（ChangedFiles.module.css:47）。
              AnimatedRotation(
                turns: _expanded ? 0.5 : 0,
                duration: const Duration(milliseconds: 120),
                curve: Curves.easeOut,
                child: Icon(
                  Icons.expand_more,
                  size: 14,
                  color: pal.labelTertiary,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
