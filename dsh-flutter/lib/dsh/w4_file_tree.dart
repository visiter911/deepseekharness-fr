/// 文件树的「watch 驱动重列」状态机，逐行照抄原版 `DirectoryNode`。
///
/// 原版依据 `dsh-client-ui-sidebar-files/src/client/directory-node.ts`：
///   * `:31-34`  `open()` 幂等地起 `follow()`，就绪首帧触发首列；
///   * `:118-132` `follow()`：watch 每来一帧 → `dirty = true` →
///     `if (!initialized || automatic) refresh()`；`watch-unsupported` 不算失败；
///   * `:92-96`  `setAutomatic(enabled)`：立刻对孩子下发；重新打开时若 `dirty` 就补一次刷新；
///   * `:98-103` `refresh()`：置 dirty 并把 `reading` 合并到同一次读；
///   * `:105-109` `refreshTree()`：先自己、再全部已展开孩子；
///   * `:134-151` `read()`：`do { dirty = false; load() } while (dirty && automatic)`；
///     一次读里再来一帧就**不**另起一轮，直接重读
///   * `:142-149` 目录消失 → `collapse`；`restore` 命中 → `expand`。
///
/// 宿主侧对应关系：原版经 `remote.workspaceFiles.changes()` 拿 `ready`/`change` 帧
/// （`face.ts:44-80`、`dsh-api-workspace-files/src/changes.ts:39-109`）。
/// 内核**没有**这个端点（见报告「阻塞」一节），所以本文件只提供状态机本身：
/// 生产代码一侧用「面板重新可见 / 生命周期恢复」作为伪帧来接
/// （`lib/dsh/w4_local_store.dart` 的 `W4TreeRefreshPump`），语义与原版一致——
/// 帧只表达「这个目录可能变了」，读到的永远是最新一次列举。
library;

import 'dart:async';

/// 一次列目录的结果（原版 `DirLevel`，`store.ts:66-71`）。
class W4DirLevel {
  const W4DirLevel({required this.entries, required this.truncated});

  /// 直接子项，按后端稳定名序。
  final List<W4DirChild> entries;

  /// 是否因为条目上限被截断。
  final bool truncated;
}

/// 一个直接子项（原版 `WorkspaceDirectoryEntry`，`types.ts:97-109`：
/// `type` 取 `file` / `directory` / `other`）。
class W4DirChild {
  const W4DirChild({required this.name, required this.isDirectory, this.size});
  final String name;
  final bool isDirectory;
  final int? size;
}

/// 一个已打开目录节点，对应原版 `DirectoryNode`。
class W4DirectoryNode {
  W4DirectoryNode({
    required this.path,
    required this.load,
    required this.watch,
    this.onFailed,
    this.lifetime,
    List<String> restore = const <String>[],
  }) : _restore = List<String>.unmodifiable(restore);

  /// 绝对目录路径。
  final String path;

  /// 列举函数（带取消信号，同 `DirectoryNode.load`）。
  final Future<W4DirLevel?> Function(String path, W4Abort signal) load;

  /// watch 帧流；`ready` 表示 watcher 已就绪，`change` 表示可能有变化。
  final Stream<String> Function(String path, W4Abort signal) watch;

  /// watch 真失败时的回报（`DirectoryNode.failed`）。
  final void Function(String path, Object error)? onFailed;

  /// 节点生存期：abort 之后读写一律不再落。
  final W4Abort? lifetime;

  /// 打开的子目录，按绝对路径索引（`DirectoryNode.children`）。
  final Map<String, W4DirectoryNode> children = <String, W4DirectoryNode>{};

  final W4Abort _self = W4Abort();
  late final W4Abort _signal = lifetime == null ? _self : W4Abort.any(<W4Abort>[_self, lifetime!]);
  List<String> _restore;
  Future<void>? _task;
  Future<void>? _reading;
  bool _dirty = false;
  bool _initialized = false;
  bool _automatic = true;

  /// 是否已经完成过至少一次列举。
  bool get initialized => _initialized;

  /// 当前自动刷新开关。
  bool get automatic => _automatic;

  /// 是否有挂起的变更帧。
  bool get dirty => _dirty;

  /// 以最后一次读到的列举为准（每次读都会刷新它）。
  W4DirLevel? level;

  /// `open()`（`directory-node.ts:31-34`）。
  W4DirectoryNode open() {
    _task ??= _follow();
    return this;
  }

  /// `find()`（`directory-node.ts:41-48`）：在本子树里按绝对路径找活动节点。
  W4DirectoryNode? find(String target) {
    if (target == path) return this;
    for (final W4DirectoryNode child in children.values) {
      final W4DirectoryNode? found = child.find(target);
      if (found != null) return found;
    }
    return null;
  }

  /// `setExpanded()`（`directory-node.ts:54-57`）：把展开偏好下发给已开的孩子。
  void setExpanded(List<String> expanded) {
    _restore = List<String>.unmodifiable(expanded);
    for (final W4DirectoryNode child in children.values) {
      child.setExpanded(expanded);
    }
  }

  /// `expand()`（`directory-node.ts:65-74`）：开一个直接子目录并继承 automatic。
  W4DirectoryNode? expand(String childPath, [List<String> restore = const <String>[]]) {
    if (_signal.aborted) return null;
    W4DirectoryNode? child = children[childPath];
    if (child == null) {
      child = W4DirectoryNode(
        path: childPath,
        load: load,
        watch: watch,
        onFailed: onFailed,
        lifetime: _signal,
        restore: restore,
      );
      child._automatic = _automatic;
      children[childPath] = child;
    }
    return child.open();
  }

  /// `collapse()`（`directory-node.ts:81-86`）。
  Future<void> collapse(String childPath) async {
    _restore = _restore
        .where((String v) => v != childPath && !v.startsWith('$childPath/'))
        .toList();
    final W4DirectoryNode? child = children.remove(childPath);
    await child?.close();
  }

  /// `setAutomatic()`（`directory-node.ts:92-96`）：开关下发；重新打开时若 dirty 补刷。
  void setAutomatic(bool enabled) {
    _automatic = enabled;
    if (enabled && _dirty) {
      unawaited(refresh());
    }
    for (final W4DirectoryNode child in children.values) {
      child.setAutomatic(enabled);
    }
  }

  /// `refresh()`（`directory-node.ts:98-103`）：置 dirty，并把新读合并进在读的那一轮。
  Future<void> refresh() {
    _dirty = true;
    _reading ??= _read();
    return _reading!;
  }

  /// `refreshTree()`（`directory-node.ts:105-109`）：自己 + 全部已开孩子。
  Future<void> refreshTree() async {
    await refresh();
    await Future.wait(<Future<void>>[
      for (final W4DirectoryNode child in children.values) child.refreshTree(),
    ]);
  }

  /// `close()`（`directory-node.ts:112-116`）。
  Future<void> close() async {
    _self.abort();
    await Future.wait(<Future<void>>[
      ?_task,
      ?_reading,
      for (final W4DirectoryNode child in children.values) child.close(),
    ]);
    children.clear();
  }

  /// `follow()`（`directory-node.ts:118-132`）。
  Future<void> _follow() async {
    try {
      await for (final String frame in watch(path, _signal)) {
        if (_signal.aborted) return;
        _dirty = true;
        if (!_initialized || _automatic) unawaited(refresh());
        if (frame == 'ready' && _initialized) continue;
      }
    } catch (error) {
      if (_signal.aborted) return;
      if (!_initialized) await refresh();
      // watch-unsupported 不算失败：树照样能读，只是不再自动更新（`directory-node.ts:127`）。
      final String message = error.toString();
      if (!message.contains('watch-unsupported')) {
        onFailed?.call(path, error);
      }
    }
  }

  /// `read()`（`directory-node.ts:134-155`）。
  Future<void> _read() async {
    try {
      bool again = _dirty && _automatic && !_signal.aborted;
      do {
        _dirty = false;
        final W4DirLevel? level = await load(path, _signal);
        if (_signal.aborted || level == null) return;
        _initialized = true;
        this.level = level;
        final Set<String> directories = <String>{
          for (final W4DirChild e in level.entries)
            if (e.isDirectory) w4ChildPath(path, e.name),
        };
        for (final String child in children.keys.toList()) {
          if (!directories.contains(child)) await collapse(child);
        }
        for (final String child in directories) {
          if (_restore.contains(child)) expand(child, _restore);
        }
        _restore = const <String>[];
        again = _dirty && _automatic && !_signal.aborted;
      } while (again);
    } finally {
      _reading = null;
    }
  }
}

/// `childPath()`（`store.ts:178-180`）：父路径去尾分隔符后拼 `/name`。
String w4ChildPath(String parent, String name) {
  String trimmed = parent;
  while (trimmed.endsWith('/') || trimmed.endsWith(r'\')) {
    trimmed = trimmed.substring(0, trimmed.length - 1);
  }
  return '$trimmed/$name';
}

/// 一个可中止的取消位（原版 `AbortSignal` 的最小子集）。
class W4Abort {
  W4Abort();

  /// 合并多个信号：任一 abort 即 abort（原版 `AbortSignal.any`，`directory-node.ts:24`）。
  factory W4Abort.any(List<W4Abort> signals) {
    final W4Abort merged = W4Abort();
    for (final W4Abort s in signals) {
      if (s.aborted) {
        merged.abort();
        break;
      }
      s._listeners.add(() {
        merged.abort();
      });
    }
    return merged;
  }

  final List<void Function()> _listeners = <void Function()>[];
  bool _aborted = false;

  bool get aborted => _aborted;

  void abort() {
    if (_aborted) return;
    _aborted = true;
    final List<void Function()> callbacks = List<void Function()>.of(_listeners);
    _listeners.clear();
    for (final void Function() cb in callbacks) {
      cb();
    }
  }

  void onAbort(void Function() callback) {
    if (_aborted) {
      callback();
      return;
    }
    _listeners.add(callback);
  }
}
