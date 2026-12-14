import 'package:material_ui/material_ui.dart';

import '../dsh/client.dart';
import '../dsh/theme.dart';

/// 单文件 diff 审查页：从变更卡点文件行进入。
///
/// 原版 `ui-deliverables` 的 `ChangedFiles.tsx:86` 点文件会在右侧栏
/// 打开该文件的 diff（`changes-review` tab）。这里做成整页：
/// 手机的窄屏放不下「列表 + diff」双栏，单独一页更好读。
///
/// 数据来源：内核写文件时在 `tool/result` 的 meta.diffs 里给
/// `{path, oldText, newText}`；这里按行做朴素 diff（公共前后缀 + 中间整块）。
class DiffReviewPage extends StatefulWidget {
  const DiffReviewPage({
    super.key,
    required this.pal,
    required this.client,
    required this.path,
    required this.name,
    this.oldText,
    this.newText,
  });

  final DshPalette pal;
  final DshClient client;
  final String path;
  final String name;

  /// 已知的旧/新内容（来自 tool/result 的 diffs）。
  /// 为空时退化为「读当前文件当新内容」。
  final String? oldText;
  final String? newText;

  @override
  State<DiffReviewPage> createState() => _DiffReviewPageState();
}

class _DiffReviewPageState extends State<DiffReviewPage> {
  String? _new;
  bool _loading = true;
  String? _error;

  @override
  void initState() {
    super.initState();
    _prepare();
  }

  Future<void> _prepare() async {
    if (widget.newText != null) {
      setState(() {
        _new = widget.newText;
        _loading = false;
      });
      return;
    }
    // 没有内联 diff：读当前文件当新内容，旧内容视为空（全新增）。
    //
    // 路径要拼成绝对路径：`workspace/changes` 事件里的 path 是**相对**
    // 工作区根的（内核这么给的），而 `fs/readFile` 需要绝对路径。
    // 不拼的话会落到进程 cwd 上，读不到就报「读取失败」（踩过）。
    final f = await widget.client.readFile(_absPath());
    if (!mounted) return;
    setState(() {
      _loading = false;
      if (f == null || f.binary) {
        _error = f == null ? '读取失败' : '二进制文件，无法按行比较';
      } else {
        _new = f.content;
      }
    });
  }

  /// 把相对路径补成绝对路径。
  String _absPath() {
    if (widget.path.startsWith('/')) return widget.path;
    final root = widget.client.currentWorkspacePath;
    if (root == null || root.isEmpty) return widget.path;
    return root.endsWith('/') ? '$root${widget.path}' : '$root/${widget.path}';
  }

  @override
  Widget build(BuildContext context) {
    final pal = widget.pal;
    return Scaffold(
      backgroundColor: pal.bgBase,
      appBar: PreferredSize(
        preferredSize: const Size.fromHeight(48),
        child: Container(
          height: 48,
          padding: const EdgeInsets.symmetric(horizontal: 8),
          decoration: BoxDecoration(
            border: Border(
              bottom: BorderSide(color: pal.borderL3, width: 0.5),
            ),
          ),
          child: Row(
            children: [
              GestureDetector(
                onTap: () => Navigator.of(context).pop(),
                behavior: HitTestBehavior.opaque,
                child: const SizedBox(
                  width: 40,
                  height: 40,
                  child: Icon(Icons.arrow_back, size: 20),
                ),
              ),
              const SizedBox(width: 4),
              Expanded(
                child: Text(
                  widget.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 15,
                    height: 22 / 15,
                    fontWeight: FontWeight.w500,
                    color: pal.labelPrimary,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
      body: SafeArea(child: _body(pal)),
    );
  }

  Widget _body(DshPalette pal) {
    if (_loading) {
      return Center(
        child: SizedBox(
          width: 18,
          height: 18,
          child: CircularProgressIndicator(strokeWidth: 1.6, color: pal.labelTertiary),
        ),
      );
    }
    if (_error != null) {
      return Center(
        child: Text(
          _error!,
          style: TextStyle(fontSize: 13, height: 20 / 13, color: pal.labelTertiary),
        ),
      );
    }
    final rows = _buildRows(widget.oldText ?? '', _new ?? '');
    if (rows.isEmpty) {
      return Center(
        child: Text(
          '没有差异',
          style: TextStyle(fontSize: 13, height: 20 / 13, color: pal.labelTertiary),
        ),
      );
    }
    return ListView.builder(
      padding: const EdgeInsets.symmetric(vertical: 8),
      itemCount: rows.length,
      itemBuilder: (context, i) => _row(pal, rows[i]),
    );
  }

  /// 朴素 diff：剥掉公共前后缀，中间整块标删然后标增。
  ///
  /// 不做 LCS：手机上几百行的 LCS 会卡，而实际场景里
  /// 「改了一段」比「交错修改」常见得多。
  List<_DiffLine> _buildRows(String oldText, String newText) {
    final a = oldText.split('\n');
    final b = newText.split('\n');
    var prefix = 0;
    while (prefix < a.length && prefix < b.length && a[prefix] == b[prefix]) {
      prefix++;
    }
    var suffix = 0;
    while (suffix < a.length - prefix &&
        suffix < b.length - prefix &&
        a[a.length - 1 - suffix] == b[b.length - 1 - suffix]) {
      suffix++;
    }
    final rows = <_DiffLine>[];
    // 前置上下文各留 3 行。
    for (var i = (prefix - 3 < 0 ? 0 : prefix - 3); i < prefix; i++) {
      rows.add(_DiffLine(' ${a[i]}', _DiffKind.context));
    }
    for (var i = prefix; i < a.length - suffix; i++) {
      rows.add(_DiffLine('-${a[i]}', _DiffKind.remove));
    }
    for (var i = prefix; i < b.length - suffix; i++) {
      rows.add(_DiffLine('+${b[i]}', _DiffKind.add));
    }
    // 后置上下文也留 3 行。
    for (var i = a.length - suffix;
        i < a.length - suffix + 3 && i < a.length;
        i++) {
      rows.add(_DiffLine(' ${a[i]}', _DiffKind.context));
    }
    return rows;
  }

  Widget _row(DshPalette pal, _DiffLine line) {
    final color = switch (line.kind) {
      _DiffKind.add => DshColors.success,
      _DiffKind.remove => DshColors.error,
      _DiffKind.context => pal.labelTertiary,
    };
    final bg = switch (line.kind) {
      _DiffKind.add => DshColors.success.withValues(alpha: pal.dark ? 0.16 : 0.10),
      _DiffKind.remove => DshColors.error.withValues(alpha: pal.dark ? 0.16 : 0.08),
      _DiffKind.context => Colors.transparent,
    };
    return Container(
      color: bg,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 1),
      child: Text(
        line.text,
        style: TextStyle(
          fontFamily: DshFonts.code,
          fontSize: 12,
          height: 18 / 12,
          color: line.kind == _DiffKind.context ? pal.labelSecondary : color,
        ),
      ),
    );
  }
}

enum _DiffKind { add, remove, context }

class _DiffLine {
  const _DiffLine(this.text, this.kind);
  final String text;
  final _DiffKind kind;
}
