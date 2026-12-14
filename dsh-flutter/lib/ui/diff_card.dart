import 'package:material_ui/material_ui.dart';

import '../dsh/diff_hunk.dart';
import '../dsh/theme.dart';

/// 聊天页的 diff 卡：写/编辑类工具的展开体里显示增删行。
///
/// 原版 `ui-tool/.../models/diff-card-model.ts:29-41` 从工具结果元数据的
/// `diffs = [{path, oldText, newText}]` 里取出 hunk，交给 `DiffBlock` 画；
/// `CHAT_DIFF_MAX_LINES = 9` 限制聊天里最多显示 9 行（`:8`）。
///
/// 内核侧 `fs_tools.cc` 的 Write 已经把 `diffs` 写进 `meta`，所以这里
/// 只负责渲染：新增行用 `DshColors.success` 底、删除行用 `DshColors.error` 底，
/// 行首 +/− 标记，等宽 12/18。
class DiffCard extends StatelessWidget {
  const DiffCard({super.key, required this.pal, required this.diffs});

  final DshPalette pal;
  final List<DiffHunk> diffs;

  /// 聊天里最多显示 9 行（原版 `CHAT_DIFF_MAX_LINES`）。
  static const int _maxLines = 9;

  @override
  Widget build(BuildContext context) {
    if (diffs.isEmpty) return const SizedBox.shrink();
    final rows = _buildRows();
    final shown = rows.length > _maxLines ? rows.sublist(0, _maxLines) : rows;
    final hidden = rows.length - shown.length;

    return Container(
      margin: const EdgeInsets.only(top: 6),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(DshRadius.sm),
        border: Border.all(color: pal.borderL1, width: 0.5),
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          for (final r in shown) _row(r),
          if (hidden > 0)
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
              color: pal.dark ? DshColors.nb900 : DshColors.nb50,
              child: Text(
                '还有 $hidden 行',
                style: TextStyle(
                  fontSize: 11,
                  height: 16 / 11,
                  color: pal.labelCaption,
                ),
              ),
            ),
        ],
      ),
    );
  }

  /// 把每个 hunk 摊平成「一行一条」的增删列表。
  ///
  /// 不做真正的 LCS diff：内核已经把 `oldText`/`newText` 都给了，
  /// 这里按行做朴素比较，足够画「整块新增」与「整块删除」两种常见情况。
  List<_DiffRow> _buildRows() {
    final rows = <_DiffRow>[];
    for (final d in diffs) {
      final oldLines = (d.oldText ?? '').split('\n');
      final newLines = d.newText.split('\n');
      if (d.oldText == null || d.oldText!.isEmpty) {
        for (final line in newLines) {
          if (line.isEmpty) continue;
          rows.add(_DiffRow(line, _DiffKind.add));
        }
        continue;
      }
      // 找公共前后缀，中间部分整块标成删/增。
      var prefix = 0;
      while (prefix < oldLines.length &&
          prefix < newLines.length &&
          oldLines[prefix] == newLines[prefix]) {
        prefix++;
      }
      var suffix = 0;
      while (suffix < oldLines.length - prefix &&
          suffix < newLines.length - prefix &&
          oldLines[oldLines.length - 1 - suffix] ==
              newLines[newLines.length - 1 - suffix]) {
        suffix++;
      }
      for (var i = prefix; i < oldLines.length - suffix; i++) {
        rows.add(_DiffRow(oldLines[i], _DiffKind.remove));
      }
      for (var i = prefix; i < newLines.length - suffix; i++) {
        rows.add(_DiffRow(newLines[i], _DiffKind.add));
      }
    }
    return rows;
  }

  Widget _row(_DiffRow r) {
    final isAdd = r.kind == _DiffKind.add;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 1),
      color: isAdd
          ? DshColors.success.withValues(alpha: pal.dark ? 0.16 : 0.10)
          : DshColors.error.withValues(alpha: pal.dark ? 0.16 : 0.08),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            isAdd ? '+' : '−',
            style: TextStyle(
              fontFamily: DshFonts.code,
              fontSize: 12,
              height: 18 / 12,
              color: isAdd ? DshColors.success : DshColors.error,
            ),
          ),
          const SizedBox(width: 6),
          Expanded(
            child: Text(
              r.text,
              style: TextStyle(
                fontFamily: DshFonts.code,
                fontSize: 12,
                height: 18 / 12,
                color: pal.labelSecondary,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

enum _DiffKind { add, remove }

class _DiffRow {
  const _DiffRow(this.text, this.kind);
  final String text;
  final _DiffKind kind;
}
