/// 一个工作区，对应远程 `WorkspaceView`。
///
/// 字段照抄 `packages/api/workspace-controller/src/types.ts` 的
/// `WorkspaceView`：`workspaceId / path / title / sessionIds / createdAt / updatedAt`。
/// **没有** `cwd`，也没有会话计数——原版就没有。
class WorkspaceInfo {
  const WorkspaceInfo({
    required this.id,
    required this.path,
    required this.title,
    this.sessionIds = const [],
    this.createdAt = '',
    this.updatedAt = '',
  });

  final String id;
  final String path;

  /// 展示名。原版未命名时由 Host 回落到目录名，这里直接用返回值。
  final String title;

  final List<String> sessionIds;
  final String createdAt;
  final String updatedAt;

  /// 从 `workspace/follow` 的 `baseline.value.items[]` 或 `upsert.workspace` 解析。
  factory WorkspaceInfo.fromJson(Map<String, dynamic> json) {
    final rawIds = json['sessionIds'];
    return WorkspaceInfo(
      id: json['workspaceId'] as String? ?? '',
      path: json['path'] as String? ?? '',
      title: json['title'] as String? ?? '',
      sessionIds: rawIds is List
          ? rawIds.whereType<String>().toList(growable: false)
          : const [],
      createdAt: json['createdAt'] as String? ?? '',
      updatedAt: json['updatedAt'] as String? ?? '',
    );
  }

  /// 胶囊上显示的文案：优先路径末段，其次 title。
  ///
  /// 原版 `workspaceDisplayTitle` 也是优先目录名——因为 Host 自动生成的
  /// title 就是目录名，直接用它会得到一长串下划线连写的名字，在 320dp
  /// 屏上必然被省略成「选择工…」，观感差。取末段更短也更符合直觉。
  String get label {
    // 共享存储根 `/storage/emulated/0` 的末段是 `0`，直接显示会变成无意义的
    // 「0」。用户选「全访问」时看到的应该是能理解的词。
    if (path == '/storage/emulated/0' || path == '/sdcard') {
      return '全部文件';
    }
    final parts = path.split(RegExp(r'[\\/]')).where((p) => p.isNotEmpty);
    if (parts.isNotEmpty) return parts.last;
    return title.trim().isNotEmpty ? title.trim() : path;
  }
}
