/// `@` 引用的候选项。
///
/// 原版 `ui-reference` 的候选来自两处（`index.ts:93,197`）：
///   * 文件系统：`fileReferences` 用 workspace root 列目录；
///   * 会话：`sessionReferenceResolver/candidates` 按标题模糊匹配。
/// 内核没有这两个命名空间的等价物，所以本实现用 `directoryPicker/list`
/// 列当前工作区目录 + 本地会话列表来近似。
enum ReferenceKind { file, session, directory }

class ReferenceItem {
  const ReferenceItem({
    required this.kind,
    required this.id,
    required this.label,
    this.description,
    this.isDirectory = false,
  });

  final ReferenceKind kind;

  /// 文件路径或会话 id；选中后插进草稿的也是它。
  final String id;

  /// 显示名（文件名 / 会话标题）。
  final String label;

  /// 次要信息：父目录路径 / 会话工作区。
  final String? description;

  /// 目录可「钻进」，行尾显示 Tab 键帽与箭头（原版 `MenuView.module.css:231-285`）。
  final bool isDirectory;

  /// 是否匹配当前输入。原版按「标签或 id 包含」做不区分大小写匹配。
  bool matches(String query) {
    if (query.isEmpty) return true;
    final q = query.toLowerCase();
    if (label.toLowerCase().contains(q)) return true;
    if (id.toLowerCase().contains(q)) return true;
    return false;
  }
}
