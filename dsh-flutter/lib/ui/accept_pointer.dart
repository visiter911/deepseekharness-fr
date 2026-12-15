/// 一个「只在自身矩形内收事件」的容器。
///
/// 背景（1.9.16 真机回归）：会话恢复卡挂在页面 Stack 的顶层，原本是
/// `Positioned(满屏) → IgnorePointer(ignoring: 空视图) → Align(topRight) → 卡片`。
/// 卡片非空时这层铺满整屏的 IgnorePointer 变成「不忽略」，整页的点击都被它吃掉
/// —— 表现为强杀重启后回不到会话、历史会话点开仍是首页。
///
/// 修法两层：
///   1. `Positioned` 去掉 width/bottom：非满屏定位在 Stack 的 loose 约束下收缩
///      到子件尺寸，卡片只占右上角那块矩形；
///   2. 外层仍是 `IgnorePointer(ignoring: true)`，只当位置容器；卡片自己套本
///      组件按需接管命中测试，于是「忽略区」与「接收区」不再重叠，
///      卡片之外的点击照旧落到下层。
library;

import 'package:material_ui/material_ui.dart';

/// [accepting] 为 false 时等同透明（事件落到下层）；为 true 时在自身矩形内
/// 正常参与命中测试。超出本组件矩形的区域一律由外层 IgnorePointer 忽略，
/// 不会吞掉下层的事件。
class AcceptPointer extends StatelessWidget {
  const AcceptPointer({
    super.key,
    required this.accepting,
    required this.child,
  });

  final bool accepting;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return IgnorePointer(ignoring: !accepting, child: child);
  }
}
