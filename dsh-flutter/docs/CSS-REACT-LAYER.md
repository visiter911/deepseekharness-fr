# CSS/React 解释执行层 —— 架构与分工

目标：让原版 DSH 的 70 个客户端插件（727 个 .tsx、30222 行 CSS）在 Flutter 里
**不改代码**直接跑。

## 运行时链路

```
plugin.tsx（已编译成 JS）
   ↓ QuickJS 执行（内核侧，C++）
   返回一棵 React 元素树（纯数据）
   ↓ 序列化成 JSON，走 RPC 到 Flutter
   ↓
CSS 引擎（Dart）：className → 计算后的样式（specificity/继承/变量/媒体查询）
   ↓
Flexbox 布局（Dart）：Yoga 算法的移植，输出绝对坐标
   ↓
Flutter 渲染：样式 + 坐标 → Widget 树
```

## 为什么分这四层

| 层 | 职责 | 为什么独立 |
|---|---|---|
| JS 宿主 | 跑插件、执行 hooks | 内核侧，C++ |
| React 运行时 | useState/useEffect/useContext → 重绘调度 | 纯状态机，可单独测 |
| CSS 引擎 | className → Style 结构体 | 纯函数，好测 |
| 布局引擎 | Style 树 → 绝对坐标 | Yoga 算法，好测 |
| 渲染器 | 坐标 → Flutter Widget | 纯映射 |

## 关键约束

1. **CSS 只用子集**：flexbox + position:absolute + 文本样式。不做 float、不做 table 布局（4 处 table 单独处理）。
2. **容器查询**（11 个文件）和 `@media`（132 个文件）在 Flutter 里靠 `LayoutBuilder` + 重算。
3. **伪元素**（58 个文件）映射成 Flutter 的 `Stack` 子层。
4. **React hooks** 必须真实现，不能糊——53/70 插件用了。
5. **不追求像素级 100%**，先做到结构正确 + 视觉接近，再用截图 diff 收敛。

## 目录

```
dsh-flutter/lib/css/
  tokenizer.dart       CSS 词法
  parser.dart          CSS 语法（选择器 + 声明块 + at-rule）
  selector.dart        选择器匹配 + specificity
  cascade.dart         层叠与继承、CSS 变量解析
  value.dart           属性值解析（长度/颜色/关键字/calc/clamp）
  style.dart           计算后的样式结构体
  media.dart           @media / @container 求值

dsh-flutter/lib/layout/
  node.dart            布局节点树
  flex.dart            flexbox 算法（Yoga 移植）
  absolute.dart        position:absolute 定位
  text.dart            文本测量与换行
  measure.dart         两趟测量（intrinsic size → final）

dsh-flutter/lib/render/
  widget_builder.dart  布局结果 → Widget
  text_style.dart      CSS 文本 → TextStyle
  decorations.dart     背景/边框/圆角/阴影
  pseudo.dart          ::before/::after

dsh-flutter/lib/react/
  element.dart         React 元素树（从 JS 反序列化）
  hooks.dart           useState/useEffect/useMemo/useRef/useContext
  reconciler.dart      diff + 重绘调度
  bridge.dart          与 QuickJS 的 RPC 通道

dsh-core-cpp/src/pluginhost/  （已在进行）
  host.cc              编译/载入/执行
  context.cc           ctx 注入
  render.cc            React 元素树序列化
```
