/// W4 文件树自动刷新状态机测试：逐条对着原版 `DirectoryNode` 的行为。
///
/// 对应关系：
///   * `open()` 幂等起 watch（`directory-node.ts:31-34`）；
///   * 首帧就绪即首列（`:118-123`）；
///   * 自动刷新开：每帧重列（`:122` + `:135`）；
///   * 关掉开关：帧只置 dirty，不重列；重新打开立刻补刷（`:92-96`）；
///   * 读中再来帧：同一轮 `do…while` 里重读，不另起一轮（`:134-151`）；
///   * watch 抛 `watch-unsupported`：不报失败，照样能列（`:127`）；
///   * 目录消失时已展开的孩子被收起、级联到子节点（`:142-149`）。
library;

import 'dart:async';

import 'package:dsh_flutter/dsh/w4_file_tree.dart';
import 'package:flutter_test/flutter_test.dart';

/// 一个可手动推帧的 watch。
class _FakeWatch {
  final StreamController<String> controller =
      StreamController<String>.broadcast();
  int _calls = 0;
  String? seenPath;

  Stream<String> open(String path, W4Abort signal) {
    _calls++;
    seenPath = path;
    signal.onAbort(() {
      if (!controller.isClosed) controller.close();
    });
    return controller.stream;
  }

  int get opened => _calls;

  void frame(String kind) {
    if (!controller.isClosed) controller.add(kind);
  }
}

void main() {
  test('open 幂等：只起一次 watch，首帧就绪后立即首列', () async {
    final _FakeWatch watch = _FakeWatch();
    final List<String> loads = <String>[];
    final W4DirectoryNode node = W4DirectoryNode(
      path: '/w',
      load: (String path, W4Abort signal) async {
        loads.add(path);
        return const W4DirLevel(entries: <W4DirChild>[], truncated: false);
      },
      watch: watch.open,
    );
    node
      ..open()
      ..open();
    await Future<void>.delayed(Duration.zero);
    expect(watch.opened, 1);
    watch.frame('ready');
    await Future<void>.delayed(Duration.zero);
    await Future<void>.delayed(Duration.zero);
    expect(loads, <String>['/w']);
    expect(node.initialized, isTrue);
    await node.close();
  });

  test('自动刷新开：每来一帧就重列', () async {
    final _FakeWatch watch = _FakeWatch();
    int loads = 0;
    final W4DirectoryNode node = W4DirectoryNode(
      path: '/w',
      load: (String path, W4Abort signal) async {
        loads++;
        return const W4DirLevel(entries: <W4DirChild>[], truncated: false);
      },
      watch: watch.open,
    );
    node.open();
    watch.frame('ready');
    await Future<void>.delayed(Duration.zero);
    await Future<void>.delayed(Duration.zero);
    expect(loads, 1);
    for (int i = 0; i < 3; i++) {
      watch.frame('change');
      await Future<void>.delayed(Duration.zero);
      await Future<void>.delayed(Duration.zero);
    }
    expect(loads, 4);
    await node.close();
  });

  test('关掉自动刷新：帧不重列；重新打开立刻补刷', () async {
    final _FakeWatch watch = _FakeWatch();
    int loads = 0;
    final W4DirectoryNode node = W4DirectoryNode(
      path: '/w',
      load: (String path, W4Abort signal) async {
        loads++;
        return const W4DirLevel(entries: <W4DirChild>[], truncated: false);
      },
      watch: watch.open,
    );
    node.open();
    watch.frame('ready');
    await Future<void>.delayed(Duration.zero);
    await Future<void>.delayed(Duration.zero);
    expect(loads, 1);
    node.setAutomatic(false);
    watch.frame('change');
    await Future<void>.delayed(Duration.zero);
    expect(loads, 1);
    expect(node.dirty, isTrue);
    node.setAutomatic(true);
    await Future<void>.delayed(Duration.zero);
    await Future<void>.delayed(Duration.zero);
    expect(loads, 2);
    expect(node.dirty, isFalse);
    await node.close();
  });

  test('读中再来帧：同一轮重读，不叠加并发', () async {
    final _FakeWatch watch = _FakeWatch();
    int concurrent = 0;
    int maxConcurrent = 0;
    int loads = 0;
    final Completer<void> gate = Completer<void>();
    final W4DirectoryNode node = W4DirectoryNode(
      path: '/w',
      load: (String path, W4Abort signal) async {
        loads++;
        concurrent++;
        if (concurrent > maxConcurrent) maxConcurrent = concurrent;
        await gate.future;
        concurrent--;
        return const W4DirLevel(entries: <W4DirChild>[], truncated: false);
      },
      watch: watch.open,
    );
    node.open();
    watch.frame('ready');
    await Future<void>.delayed(Duration.zero);
    watch.frame('change');
    watch.frame('change');
    await Future<void>.delayed(Duration.zero);
    gate.complete();
    await Future<void>.delayed(Duration.zero);
    await Future<void>.delayed(Duration.zero);
    await Future<void>.delayed(Duration.zero);
    expect(maxConcurrent, 1);
    // 首列 + 合并后的一次重读。
    expect(loads, 2);
    await node.close();
  });

  test('watch 报 watch-unsupported：不报失败，且照样能列', () async {
    Stream<String> failingWatch(String path, W4Abort signal) =>
        Stream<String>.error(StateError('workspace-file/watch-unsupported'));
    final List<Object> failures = <Object>[];
    final W4DirectoryNode node = W4DirectoryNode(
      path: '/w',
      load: (String path, W4Abort signal) async =>
          const W4DirLevel(entries: <W4DirChild>[], truncated: false),
      watch: failingWatch,
      onFailed: (String path, Object error) => failures.add(error),
    );
    node.open();
    await Future<void>.delayed(Duration.zero);
    await Future<void>.delayed(Duration.zero);
    expect(failures, isEmpty);
    expect(node.initialized, isTrue);
    await node.close();
  });

  test('watch 真失败：回报给 onFailed', () async {
    Stream<String> crashing(String path, W4Abort signal) =>
        Stream<String>.error(StateError('boom'));
    final List<Object> failures = <Object>[];
    final W4DirectoryNode node = W4DirectoryNode(
      path: '/w',
      load: (String path, W4Abort signal) async =>
          const W4DirLevel(entries: <W4DirChild>[], truncated: false),
      watch: crashing,
      onFailed: (String path, Object error) => failures.add(error),
    );
    node.open();
    await Future<void>.delayed(Duration.zero);
    await Future<void>.delayed(Duration.zero);
    expect(failures.length, 1);
    await node.close();
  });

  test('重列后消失的子目录被收起（级联）', () async {
    final _FakeWatch watch = _FakeWatch();
    bool hasSub = true;
    final W4DirectoryNode node = W4DirectoryNode(
      path: '/w',
      load: (String path, W4Abort signal) async => W4DirLevel(
            entries: hasSub || path != '/w'
                ? <W4DirChild>[
                    const W4DirChild(name: 'sub', isDirectory: true),
                  ]
                : const <W4DirChild>[],
            truncated: false,
          ),
      watch: watch.open,
    );
    node.open();
    watch.frame('ready');
    await Future<void>.delayed(Duration.zero);
    await Future<void>.delayed(Duration.zero);
    final W4DirectoryNode? sub = node.expand('/w/sub');
    expect(sub, isNotNull);
    expect(node.find('/w/sub'), isNotNull);
    hasSub = false;
    watch.frame('change');
    await Future<void>.delayed(Duration.zero);
    await Future<void>.delayed(Duration.zero);
    await Future<void>.delayed(Duration.zero);
    expect(node.find('/w/sub'), isNull);
    await node.close();
  });

  test('expand 继承自动刷新开关（关态下孩子也不自动刷）', () async {
    final _FakeWatch watch = _FakeWatch();
    final Map<String, int> loadsByPath = <String, int>{};
    final W4DirectoryNode node = W4DirectoryNode(
      path: '/w',
      load: (String path, W4Abort signal) async {
        loadsByPath[path] = (loadsByPath[path] ?? 0) + 1;
        return const W4DirLevel(
          entries: <W4DirChild>[W4DirChild(name: 'sub', isDirectory: true)],
          truncated: false,
        );
      },
      watch: watch.open,
    );
    node.open();
    watch.frame('ready');
    await Future<void>.delayed(Duration.zero);
    await Future<void>.delayed(Duration.zero);
    node.setAutomatic(false);
    final W4DirectoryNode? sub = node.expand('/w/sub');
    expect(sub!.automatic, isFalse);
    await node.close();
  });

  test('careful: closed 之后不再接收帧', () async {
    final _FakeWatch watch = _FakeWatch();
    int loads = 0;
    final W4DirectoryNode node = W4DirectoryNode(
      path: '/w',
      load: (String path, W4Abort signal) async {
        loads++;
        return const W4DirLevel(entries: <W4DirChild>[], truncated: false);
      },
      watch: watch.open,
    );
    node.open();
    watch.frame('ready');
    await Future<void>.delayed(Duration.zero);
    await Future<void>.delayed(Duration.zero);
    await node.close();
    final int before = loads;
    // 关掉后推帧不该再触发重列。
    try {
      watch.frame('change');
    } catch (_) {}
    await Future<void>.delayed(Duration.zero);
    expect(loads, before);
  });

  test('childPath 去掉尾部斜杠后拼名字', () {
    expect(w4ChildPath('/w', 'a'), '/w/a');
    expect(w4ChildPath('/w/', 'a'), '/w/a');
    expect(w4ChildPath(r'/w\', 'a'), '/w/a');
  });

  test('W4Abort.any：任一中止即中止', () {
    final W4Abort a = W4Abort();
    final W4Abort b = W4Abort();
    final W4Abort merged = W4Abort.any(<W4Abort>[a, b]);
    expect(merged.aborted, isFalse);
    b.abort();
    expect(merged.aborted, isTrue);
  });
}
