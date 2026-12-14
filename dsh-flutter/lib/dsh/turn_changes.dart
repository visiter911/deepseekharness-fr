/// 一轮对话里的文件变更摘要。
///
/// 内核在写过文件时于轮末追加一条 `workspace/changes` 事件：
/// `{files:[{path, added, removed}], added, removed}`。
/// 原版对应 `ui-deliverables` 的 `ChangedFiles`：
///   * 事件判定与轮归属：`turn-deliverables.ts:179,190`；
///   * 汇总行 + 折叠：`ChangedFiles.tsx:18`（`COLLAPSED_ROWS = 4`）、
///     `Deliverables.tsx:21`（`COLLAPSED_PRESENTED_COUNT = 4`）、`89-91`；
///   * 单个文件的 +/− 计数：`ChangedFiles.tsx:22-39`（`Counts`）。
library;

/// 一个被改动的文件。
///
/// `path` 保留内核给的原始写法（可能是绝对路径，也可能是相对 cwd 的路径），
/// 展示用 [display]：由 [TurnChanges.fromEvent] 的 `root` 去掉 workspace
/// 前缀后的相对路径。原版对应 `ChangedFiles.tsx:87` 的 `file.display`，
/// 它等于 `resolveWorkspacePath(changes.cwd, file.path)`（`ChangedFiles.tsx:81`）。
class ChangedFile {
  const ChangedFile({
    required this.path,
    required this.added,
    required this.removed,
    this.displayPath,
  });

  final String path;
  final int added;
  final int removed;

  /// 预计算好的展示路径；为空时回落到 [path]。
  final String? displayPath;

  /// 展示路径（相对 workspace root；拿不到 root 时就是原样路径）。
  String get display {
    final d = displayPath;
    return (d == null || d.isEmpty) ? path : d;
  }

  factory ChangedFile.fromJson(Map<String, dynamic> json, {String? root}) {
    final path = json['path'] as String? ?? '';
    return ChangedFile(
      path: path,
      added: (json['added'] as num?)?.toInt() ?? 0,
      removed: (json['removed'] as num?)?.toInt() ?? 0,
      displayPath: relativizeWorkspacePath(path, root),
    );
  }
}

/// 一轮的全部文件变更。
class TurnChanges {
  const TurnChanges({
    required this.files,
    required this.added,
    required this.removed,
    this.root,
  });

  final List<ChangedFile> files;
  final int added;
  final int removed;

  /// 解析时使用的 workspace root（可空；用于重新相对化）。
  final String? root;

  bool get isEmpty => files.isEmpty;

  /// 从 `workspace/changes` 的 `data` 解析。
  ///
  /// [root] 是当前 workspace 路径：给了就把文件路径转成相对路径展示
  /// （原版 `resolveWorkspacePath(cwd, ...)` 的效果）；不给则保持原样。
  factory TurnChanges.fromEvent(Map<String, dynamic> data, {String? root}) {
    final raw = data['files'];
    final files = <ChangedFile>[];
    if (raw is List) {
      for (final e in raw) {
        if (e is Map) {
          files.add(
            ChangedFile.fromJson(Map<String, dynamic>.from(e), root: root),
          );
        }
      }
    }
    return TurnChanges(
      files: files,
      added: (data['added'] as num?)?.toInt() ?? 0,
      removed: (data['removed'] as num?)?.toInt() ?? 0,
      root: root,
    );
  }

  /// 换一个 root 重新算展示路径（拿到 workspace 后补一次即可）。
  TurnChanges withRoot(String? root) {
    if (root == null || root.isEmpty) return this;
    return TurnChanges(
      files: files
          .map(
            (f) => ChangedFile(
              path: f.path,
              added: f.added,
              removed: f.removed,
              displayPath: relativizeWorkspacePath(f.path, root),
            ),
          )
          .toList(growable: false),
      added: added,
      removed: removed,
      root: root,
    );
  }
}

/// 把绝对路径转成相对 workspace root 的展示路径。
///
/// 原版 `resolveWorkspacePath(cwd, path)` 的等价物（只做展示层裁剪，
/// 不改真实路径）。处理三件事：
///   1. 路径已在 root 下 → 去掉前缀（并去掉多余分隔符）；
///   2. Windows 分隔符（`\\`）与 `/` 混用 → 统一按 `/` 比较，输出保留原分隔符；
///   3. 相对路径 / root 为空 / 不在 root 下 → 原样返回。
String relativizeWorkspacePath(String path, String? root) {
  if (path.isEmpty) return path;
  final r = root?.trim() ?? '';
  if (r.isEmpty) return path;
  final normRoot = r.replaceAll('\\', '/');
  final normPath = path.replaceAll('\\', '/');
  final withSlash = normRoot.endsWith('/') ? normRoot : '$normRoot/';
  if (!normPath.startsWith(withSlash)) return path;
  final rel = normPath.substring(withSlash.length);
  return rel.isEmpty ? path : rel;
}
