/// 输入卡控件行「左右各自贴边」的几何回归（fix/composer-row）。
///
/// 原版依据（路径相对 `G:\deepseekharness_promote\deepseek-harness`）：
///   * `packages/client/ui-conversation/src/client/skeleton/InputBar.module.css:273-286`
///     —— `.row`：`display:flex; flex-wrap:wrap; align-items:center;
///     justify-content:space-between; gap:12px; padding:4px 8px 8px; min-width:0;
///     container-type:inline-size`；
///   * 同文件 `:293-310` —— `.tools` / `.modes`：`display:flex; align-items:center;
///     min-width:0`，`.tools` gap 12；
///   * 同文件 `:312-321` —— `.trailing`：`flex:none; margin-left:auto; gap:12px`，
///     注释写明「on a single line space-between already pins it right」；
///   * 同文件 `:324-330` —— `@container (max-width:560px)` 把三组 gap 降到 8。
///
/// 缺陷（用户真机 + 模拟器复现）：本仓早先用 `Wrap(spaceBetween)` 复现两端对齐，
/// 两组都停在各自**自然宽**，控件挤在左半边（1080 宽实测 x=85..745，右侧空 335）。
/// 用户的原话是「左侧元素和右侧不要共用布局，容易不是左边就是右边有空隙」。
///
/// 回归（CR 首版）：改成 Row + Spacer 后，窄到放不下时 Spacer 拿 0、剩下仍超宽，
/// 于是 RenderFlex 溢出（544 档 6.8px）。本文件把这几种宽度一起钉死：
///   1. 六档宽度（含 **544** = 560 视口 - 行内边距 16，`permission_chip_test` 用的就是它）
///      都不许有 RenderFlex overflow；
///   2. 右组右边缘贴可用区右边缘（容差 1px）；左组贴左；
///   3. 两组不相交；1080 档中间必须留出超过半屏的空白；
///   4. 权限 chip 在位（与 544 回归同形态）时同样成立。
library;

import 'package:dsh_flutter/dsh/models.dart';
import 'package:dsh_flutter/dsh/theme.dart';
import 'package:dsh_flutter/ui/composer_controls.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// 六档宽度：用户点名的五档 + 544（560 视口扣 8+8 行内边距后的真实可用宽，
/// 也是 `permission_chip_test.dart` 的宿主宽度）。
const List<double> _widths = <double>[360, 460, 544, 560, 620, 1080];

/// 行内边距左右各 8（原版 `.row` 的 `padding: 4px 8px 8px`，
/// InputBar.module.css:279；本仓 `_C.rowPadding` 同值）。
const double _sideInset = 8.0;

/// 与 `permission_chip_test` 同形态的权限读写口（一个假的服务端）。
class _FakePermission implements PermissionAccess {
  @override
  Future<PermissionSnapshot> load() async => PermissionSnapshot(
        writable: true,
        current: 'workspace-write',
        options: const <PermissionOption>[
          PermissionOption(value: 'read-only', label: '仅可查看'),
          PermissionOption(value: 'workspace-write', label: '工作区内修改'),
          PermissionOption(value: 'danger-full-access', label: '完全权限'),
        ],
      );

  @override
  Future<PermissionSnapshot> save(String mode) => load();
}

Widget _host({
  required double width,
  required ComposerRowKeys keys,
  bool inert = false,
  bool planActive = false,
  bool withPermission = false,
}) {
  return MaterialApp(
    home: Builder(
      builder: (BuildContext context) {
        return Scaffold(
          body: Align(
            alignment: Alignment.topLeft,
            child: SizedBox(
              width: width,
              child: ComposerControls(
                rowKeys: keys,
                pal: DshPalette.of(context),
                models: <ModelOption>[ModelOption(id: 'm1', name: 'deepseek-chat')],
                selectedModel: 'm1',
                canSend: true,
                sending: false,
                modelCompact: false,
                reasoning: 'none',
                reasoningChoices: const <String>['none'],
                running: false,
                inert: inert,
                planActive: planActive,
                permission: withPermission ? _FakePermission() : null,
              ),
            ),
          ),
        );
      },
    ),
  );
}

Future<void> _pump(
  WidgetTester tester,
  Widget host,
  double width,
) async {
  tester.view.physicalSize = Size(width, 300);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(host);
  await tester.pumpAndSettle();
}

void main() {
  group('六档宽度：右组贴右、左组贴左、不溢出', () {
    for (final double width in _widths) {
      for (final String mode in <String>['常规', '占位(inert)', 'Plan 开']) {
        testWidgets('${width.toInt()} 宽 / $mode', (WidgetTester tester) async {
          final ComposerRowKeys keys = ComposerRowKeys('w${width.toInt()}-$mode');
          await _pump(
            tester,
            _host(
              width: width,
              keys: keys,
              inert: mode == '占位(inert)',
              planActive: mode == 'Plan 开',
            ),
            width,
          );

          // 1) 不许有 RenderFlex overflow（回归时这里是
          //    「A RenderFlex overflowed by 6.8 pixels」）。
          expect(tester.takeException(), isNull,
              reason: '${width.toInt()} 宽 / $mode 不该再有 RenderFlex overflow');

          final Rect tools = tester.getRect(find.byKey(keys.tools));
          final Rect trailing = tester.getRect(find.byKey(keys.trailing));

          // 2) 右组贴右：可用区右边缘 = 视口宽 - 行内边距 8。
          final double rightEdge = width - _sideInset;
          expect(trailing.right, closeTo(rightEdge, 1.0),
              reason: '${width.toInt()} 宽 / $mode：右组 right=${trailing.right}，'
                  '应在 $rightEdge（容差 1）');

          // 3) 左组贴左。
          expect(tools.left, closeTo(_sideInset, 1.0),
              reason: '${width.toInt()} 宽 / $mode：左组 left=${tools.left}，'
                  '应在 $_sideInset（容差 1）');

          // 4) 两组不相交。
          expect(tools.right, lessThanOrEqualTo(trailing.left),
              reason: '${width.toInt()} 宽 / $mode：两组重叠了');
        });
      }
    }
  });

  group('权限 chip 在位（544 回归同形态）', () {
    for (final double width in _widths) {
      testWidgets('${width.toInt()} 宽 + 权限 chip：不溢出且右组贴右',
          (WidgetTester tester) async {
        final ComposerRowKeys keys = ComposerRowKeys('perm-${width.toInt()}');
        await _pump(
          tester,
          _host(width: width, keys: keys, withPermission: true),
          width,
        );
        expect(tester.takeException(), isNull,
            reason: '${width.toInt()} 宽 + 权限 chip 不该溢出');
        final Rect trailing = tester.getRect(find.byKey(keys.trailing));
        expect(trailing.right, closeTo(width - _sideInset, 1.0),
            reason: '${width.toInt()} 宽 + 权限 chip：右组没贴右');
        debugPrint(
          'RECT-PERM w=${width.toInt()} '
          'tools=[${tester.getRect(find.byKey(keys.tools)).left},'
          '${tester.getRect(find.byKey(keys.tools)).right}] '
          'trailing=[${trailing.left},${trailing.right}]',
        );
      });
    }
  });

  group('1080 宽：中间空白必须落在两组之间（用户看到的缺陷形态）', () {
    testWidgets('1080 宽常规态：中间空白超过半屏', (WidgetTester tester) async {
      const double width = 1080;
      final ComposerRowKeys keys = ComposerRowKeys('wide');
      await _pump(tester, _host(width: width, keys: keys), width);
      expect(tester.takeException(), isNull);

      final Rect tools = tester.getRect(find.byKey(keys.tools));
      final Rect trailing = tester.getRect(find.byKey(keys.trailing));
      final double middleGap = trailing.left - tools.right;
      expect(middleGap, greaterThan(width / 2),
          reason: '1080 宽中间空白 $middleGap，应超过半屏（缺陷时几乎为 0）');
      expect(trailing.right, closeTo(width - _sideInset, 1.0));
    });

    testWidgets('360 宽（最窄档）：右组仍贴右、发送按钮不越界',
        (WidgetTester tester) async {
      const double width = 360;
      final ComposerRowKeys keys = ComposerRowKeys('narrow');
      await _pump(tester, _host(width: width, keys: keys), width);
      expect(tester.takeException(), isNull);
      final Rect trailing = tester.getRect(find.byKey(keys.trailing));
      // 老缺陷的形态：发送按钮被挤到 x=357.3..373.3（屏幕 360）。
      expect(trailing.right, lessThanOrEqualTo(width));
      expect(trailing.right, closeTo(width - _sideInset, 1.0));
      final Rect send = tester.getRect(find.byType(AnimatedContainer));
      expect(send.right, lessThanOrEqualTo(width),
          reason: '发送按钮 right=${send.right} 不该越过屏幕');
      expect(send.width, closeTo(34.0, 0.01));
    });
  });

  group('放不下时折行兜底（原版 flex-wrap 的等价物）', () {
    // 原版 `.row` 是 `flex-wrap: wrap`（InputBar.module.css:273-275）：空间不足时
    // 右组整组折到第二行，再靠 `.trailing` 的 `margin-left:auto` 贴右
    // （同文件 :314-318）。本仓实测触发边界：120 宽常规态、180 宽 + 权限 chip。
    for (final ({double width, bool permission}) c in <({double width, bool permission})>[
      (width: 120, permission: false),
      (width: 120, permission: true),
      (width: 180, permission: true),
    ]) {
      testWidgets('${c.width.toInt()} 宽（权限=${c.permission}）折成两行、右组仍贴右',
          (WidgetTester tester) async {
        final ComposerRowKeys keys =
            ComposerRowKeys('fold-${c.width.toInt()}-${c.permission}');
        await _pump(
          tester,
          _host(
            width: c.width,
            keys: keys,
            withPermission: c.permission,
          ),
          c.width,
        );
        expect(tester.takeException(), isNull,
            reason: '${c.width.toInt()} 宽折行后不该溢出');

        final Rect tools = tester.getRect(find.byKey(keys.tools));
        final Rect trailing = tester.getRect(find.byKey(keys.trailing));

        // 1) 两组确实在两行：右组顶边在左组底边之下。
        expect(trailing.top, greaterThanOrEqualTo(tools.bottom),
            reason: '右组没折到第二行（tools=$tools trailing=$trailing）');
        // 2) 第一行左组贴左。
        expect(tools.left, closeTo(_sideInset, 1.0));
        // 3) 第二行右组仍贴右（margin-left:auto 的等价物）。
        expect(trailing.right, closeTo(c.width - _sideInset, 1.0),
            reason: '折行后右组没贴右：right=${trailing.right}');
      });
    }
  });
}
