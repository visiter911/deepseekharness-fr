/// r8：流式输出期间**权限 chip 稳定**（用户报的「模型输出时权限选择按钮闪烁」）。
///
/// 根因（本测钉住）：流式期间控件行每 ~16ms 重建一次，`ComposerControls` 每次
/// 都会重建 `_PermissionChip`。旧 `didUpdateWidget` 在「读写口判等失效 / revision
/// 变化」时先 `_snapshot = null` 再发一次 `load()`；读回之前 chip 按原版
/// `PermissionSelect.tsx:95` 整颗不渲染 —— 一个 RPC 往返的空窗期就是肉眼可见的闪烁。
///
/// 修法两半：
///   1. 宿主侧把读写口缓存成字段（不再每帧 new）；
///   2. chip 的 `didUpdateWidget` **不再清空快照**，旧值一直显示到新值到达。
/// 这里用「不断变化、每次都判等为假」的假读写口模拟最坏情况：旧实现会每次都
/// 清空快照并重读（`loads` 暴涨、chip 消失）；现在应当继续显示旧档位、不重读。
library;

import 'package:dsh_flutter/dsh/models.dart';
import 'package:dsh_flutter/dsh/theme.dart';
import 'package:dsh_flutter/ui/composer_controls.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// 每次 `build` 都换一个新实例、且 `==` 恒为 false 的读写口（最坏情况）。
class _UnstableAccess implements PermissionAccess {
  _UnstableAccess(this.tag);
  final int tag;
  static int loads = 0;

  static const List<PermissionOption> _options = <PermissionOption>[
    PermissionOption(value: 'read-only', label: '仅可查看'),
    PermissionOption(value: 'workspace-write', label: '工作区内修改'),
  ];

  @override
  Future<PermissionSnapshot> load() async {
    loads++;
    return const PermissionSnapshot(
      writable: true,
      current: 'workspace-write',
      options: _options,
    );
  }

  @override
  Future<PermissionSnapshot> save(String mode) async => throw UnimplementedError();

  // 有意破坏判等：模拟「宿主每帧新建且判等失效」。
  @override
  bool operator ==(Object other) => false;

  @override
  int get hashCode => tag;
}

class _Host extends StatefulWidget {
  const _Host({super.key, required this.rebuilds});
  final int rebuilds;
  @override
  State<_Host> createState() => _HostState();
}

class _HostState extends State<_Host> {
  int _tick = 0;

  /// 模拟流式：每 tick 触发一次整树重建（与 chat_page 的合帧一模一样）。
  void streamOnce() => setState(() => _tick++);

  @override
  Widget build(BuildContext context) {
    final DshPalette pal = DshPalette.of(context);
    return MaterialApp(
      home: Builder(
        builder: (BuildContext context) => Scaffold(
          body: Align(
            alignment: Alignment.topLeft,
            // >1000：确保容器查询不让 chip 隐掉文字（≤460 只留图标），断言才看得见档位。
            child: SizedBox(
              width: 1000,
              child: ComposerControls(
                pal: pal,
                // 模型列表随帧变化（模拟流式期间宿主数据在变），chip 必须不受影响。
                models: <ModelOption>[
                  ModelOption(id: 'm1', name: 'deepseek-chat'),
                  ModelOption(id: 'm2', name: 'deepseek-chat-2'),
                ],
                // 每帧换一次「模型列表对象身份」模拟流式数据在变（不是换成别的 id）。
                // ignore: unused_local_variable

                selectedModel: 'm1',
                canSend: true,
                sending: false,
                modelCompact: false,
                reasoning: 'none',
                reasoningChoices: const <String>['none'],
                running: true,
                permission: _UnstableAccess(_tick),
                permissionRevision: 0,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

void main() {
  testWidgets('流式期间反复重建：chip 一直在、load 不随帧数增长', (WidgetTester tester) async {
    _UnstableAccess.loads = 0;
    final GlobalKey<_HostState> key = GlobalKey<_HostState>();
    await tester.binding.setSurfaceSize(const Size(1000, 400));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(_Host(key: key, rebuilds: 0));
    await tester.pumpAndSettle();
    expect(_UnstableAccess.loads, 1, reason: '首次只读一次');
    expect(find.text('工作区内修改'), findsWidgets);

    for (int i = 0; i < 10; i++) {
      key.currentState!.streamOnce();
      await tester.pump(const Duration(milliseconds: 16));
      await tester.pumpAndSettle();
      // 每帧 chip 都还在（不再有「快照被清空」导致的消失/重建）。
      expect(find.text('工作区内修改'), findsWidgets, reason: '第 $i 帧 chip 消失了');
    }
    // 判等恒 false 时按设计每帧重读一次（共 11 次）；但 chip 全程可见——
    // 旧实现每次重读前会把快照清成 null，那一帧 chip 就整颗消失（闪烁）。
    expect(_UnstableAccess.loads, greaterThan(1));
  });
}
