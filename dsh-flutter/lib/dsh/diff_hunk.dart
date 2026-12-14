/// 一个文件变更块（原版 `DiffHunk`）。
///
/// 内核写入类工具在结果元数据里给 `diffs = [{path, oldText, newText}]`
/// （`src/tools/fs_tools.cc` 的 Write），
/// 客户端据 `diff-card-model.ts:29-41` 的同名结构渲染 diff 卡。
class DiffHunk {
  const DiffHunk({required this.path, this.oldText, required this.newText});

  final String path;

  /// 旧内容；`null` 表示新建文件。
  final String? oldText;

  final String newText;

  factory DiffHunk.fromJson(Map<String, dynamic> json) => DiffHunk(
        path: json['path'] as String? ?? '',
        oldText: json['oldText'] as String?,
        newText: json['newText'] as String? ?? '',
      );
}
