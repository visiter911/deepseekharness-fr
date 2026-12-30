/// 一个环境资源的引用（原版 `EnvironmentResource`，
/// `packages/api/workspace-controller/src/types.ts` 的 `{ kind: 'dir', path }`）。
///
/// 本内核只下发 `kind == 'dir'`（`dsh-core-cpp/src/core/endpoints.cc:1736` 的
/// `kind == "dir" && is_directory(path)`）；未知 kind 原样保留，不丢也不猜。
class EnvironmentResource {
  const EnvironmentResource({required this.kind, required this.path});

  final String kind;
  final String path;

  Map<String, dynamic> toJson() => <String, dynamic>{'kind': kind, 'path': path};

  static EnvironmentResource? fromJson(Object? v) {
    if (v is! Map) return null;
    final kind = v['kind'];
    final path = v['path'];
    if (kind is! String || path is! String || path.isEmpty) return null;
    return EnvironmentResource(kind: kind, path: path);
  }

  /// 资源列表的比较键：原版 `resourceListKey`（`kind` + `path`，按顺序、NUL 分隔）。
  String get key => '$kind\u0000$path';

  @override
  bool operator ==(Object other) =>
      other is EnvironmentResource && other.kind == kind && other.path == path;

  @override
  int get hashCode => Object.hash(kind, path);
}

/// 两个资源列表是否「同样的资源、同样的顺序」（原版 `sameResources`）。
bool sameResources(
  List<EnvironmentResource> a,
  List<EnvironmentResource> b,
) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

/// 一个已存环境（原版 `EnvironmentView`，
/// `packages/api/workspace-controller/src/types.ts`）：`environmentId`、
/// `resources`（至少一项，第一项是主目录）、`createdAt`、`updatedAt`。
class EnvironmentInfo {
  const EnvironmentInfo({
    required this.id,
    this.resources = const <EnvironmentResource>[],
    this.createdAt = '',
    this.updatedAt = '',
  });

  final String id;

  /// 有序非空；`resources.first` 是主目录，新会话从这里开始。
  final List<EnvironmentResource> resources;

  final String createdAt;
  final String updatedAt;

  /// 主目录路径（空表时为空串）。
  String get mainDirectory =>
      resources.isEmpty ? '' : resources.first.path;

  /// 从 `workspace/follow` 的 `baseline.environments[]` 或增量 `environment` 解析。
  factory EnvironmentInfo.fromJson(Map<String, dynamic> json) {
    final raw = json['resources'];
    final list = <EnvironmentResource>[];
    if (raw is List) {
      for (final item in raw) {
        final r = EnvironmentResource.fromJson(item);
        if (r != null) list.add(r);
      }
    }
    return EnvironmentInfo(
      id: json['environmentId'] as String? ?? '',
      resources: List<EnvironmentResource>.unmodifiable(list),
      createdAt: json['createdAt'] as String? ?? '',
      updatedAt: json['updatedAt'] as String? ?? '',
    );
  }

  EnvironmentInfo withResources(List<EnvironmentResource> next) => EnvironmentInfo(
    id: id,
    resources: List<EnvironmentResource>.unmodifiable(next),
    createdAt: createdAt,
    updatedAt: updatedAt,
  );
}

/// 一个工作区，对应远程 `WorkspaceView`。
///
/// 字段照抄 `packages/api/workspace-controller/src/types.ts` 的 `WorkspaceView`：
/// 0.4 起新增**必填** `defaultEnvironmentId`（`path` 语义不变，
/// 值改为「默认环境的主目录」——见 0.4 升级指南
/// `docs/upgrade-guide/v0.4.0-alpha.1/workspace-client-environments/guide.zh.md`）。
/// **没有** `cwd`，也没有会话计数——原版就没有。
class WorkspaceInfo {
  const WorkspaceInfo({
    required this.id,
    required this.path,
    required this.title,
    this.defaultEnvironmentId = '',
    this.sessionIds = const [],
    this.createdAt = '',
    this.updatedAt = '',
  });

  final String id;

  /// 默认环境的主目录（物理 host 目录）。
  final String path;

  /// 展示名。原版未命名时由 Host 回落到目录名，这里直接用返回值。
  final String title;

  /// 该工作区持有的默认环境 id；新会话从它的主目录开始。
  final String defaultEnvironmentId;

  final List<String> sessionIds;
  final String createdAt;
  final String updatedAt;

  /// 从 `workspace/follow` 的 `baseline.items[]` / 增量 `upsert.workspace` /
  /// `workspace/edit` 的 `workspace` 解析。
  factory WorkspaceInfo.fromJson(Map<String, dynamic> json) {
    final rawIds = json['sessionIds'];
    return WorkspaceInfo(
      id: json['workspaceId'] as String? ?? '',
      path: json['path'] as String? ?? '',
      title: json['title'] as String? ?? '',
      defaultEnvironmentId: json['defaultEnvironmentId'] as String? ?? '',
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
  ///
  /// 0.4：用户显式改过名的显示 `title`，否则仍是目录末段（`title` 与主目录
  /// 同名时视作未命名）。
  String get label {
    // 共享存储根 `/storage/emulated/0` 的末段是 `0`，直接显示会变成无意义的
    // 「0」。用户选「全访问」时看到的应该是能理解的词。
    if (path == '/storage/emulated/0' || path == '/sdcard') {
      return '全部文件';
    }
    final parts = path.split(RegExp(r'[\\/]')).where((p) => p.isNotEmpty);
    final directoryName = parts.isNotEmpty ? parts.last : '';
    final trimmedTitle = title.trim();
    if (trimmedTitle.isNotEmpty && trimmedTitle != directoryName) {
      return trimmedTitle;
    }
    if (directoryName.isNotEmpty) return directoryName;
    return trimmedTitle.isNotEmpty ? trimmedTitle : path;
  }
}
