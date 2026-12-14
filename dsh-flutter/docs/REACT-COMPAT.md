# React 兼容层：跑原版插件的可行性结论

## 实测数据

原版 70 个客户端插件编译后（`lib/client.js`）：

| 采样插件 | 依赖 | 大小 |
|---|---|---|
| `ui-agent-preset` | react, react/jsx-runtime, client-store, ui-primitives | 143.1 KB |
| `ui-locale` | react, react/jsx-runtime, client-store, ui-primitives | 49.4 KB |
| `shortcuts` | cordis, client-store, ui-primitives | 38.1 KB |
| `ui-modules` | 动态 `require(spec)` | 30.5 KB |

React 18.3.1 生产版：`react.production.min.js` **6.8 KB** + `jsx-runtime` **0.8 KB**。

**结论：React 本身很小（7.6 KB），大头在插件自己的代码里。**

## 编译产物的真实形态

```javascript
window.__ModuleLoader__.load({
  id: `@deepseek-ai/dsh-client-ui-goal`,
  factory: require => {
    var module = { exports: {} };
    var exports = module.exports;
    let react_jsx_runtime = require("react/jsx-runtime");
    let react = require("react");
    let primitives = require("@deepseek-ai/dsh-client-ui-primitives");
    // ... 业务代码 ...
  }
});
```

关键点：
1. **外层是 CJS 风格的 `factory(require)`**，不是 ESM
2. `require` 由宿主提供 —— 我可以在 QuickJS 里实现这个 `require`
3. JSX 已编译成 `react_jsx_runtime.jsx(...)` 调用，**不需要 JSX 编译器**

## 所以原版插件能跑！前提是实现这 4 个模块

| 模块 | 必须提供 | 工作量 |
|---|---|---|
| `react` | 组件/片段/Fragment/createElement/各类 hooks 的**协调器** | 中 |
| `react/jsx-runtime` | `jsx` 与 `jsxs`（返回元素描述对象） | 极小 |
| `@deepseek-ai/cordis` | 依赖注入容器（ctx / effect / on / plugin） | 中 |
| `@deepseek-ai/dsh-client-ui-primitives` | 原子组件库（Button/Menu/Tooltip…） | 大 |
| `@deepseek-ai/dsh-client-store` | snapshot store | 小 |

## 架构修正：React 应该跑在 JS 侧，不是 Dart 侧

之前的设计错了。原版插件是**真的 React 代码**，它调用 `useState` 时需要的是 React 的调度器语义，不是 Dart 里的模拟。

正确分层：

```
插件 JS（原版代码）
   ↓ 调用 react / jsx-runtime（我提供的实现，跑在 QuickJS 里）
React reconciler（JS，我需要实现或移植）
   ↓ 产出「宿主元素树」{type:'div', props:{...}, children:[...]}
JSON 过 RPC
   ↓
Dart：CSS 引擎 + 布局 + Flutter 渲染
```

**React 协调器在 JS 里**，Dart 只负责「把宿主树画出来」。这跟 React Native 的架构一样（RN 的 reconciler 在 JS，Shadow Tree 在 C++）。

## 三个约定

1. **`react` 的实现是我写的**，不是移植 React 源码——因为原版只用到其中很小一部分（`createElement`、`Fragment`、`useState`/`useEffect`/`useMemo`/`useRef`/`useContext`/`useCallback`/`useReducer`）。React 生产版 7.6 KB，我可以写一个语义等价的 5 KB 版本。
2. **`ui-primitives` 是最重的活**。它是原版的原子组件库（Button/Menu/Modal/Tooltip/Dialog…），每个插件都用它。我先做最常用的 15 个，其余按需补。
3. **`cordis` 的 DI 我实现一个子集**：`ctx.effect`、`ctx.on`、`ctx.plugin`、`ctx.get`、`ctx.set`。不做 Service 拓扑重排。

## 分阶段

| 阶段 | 目标 | 验收 |
|---|---|---|
| 1 | `react` + `jsx-runtime` 在 QuickJS 里跑通，产出宿主树 | 单测：`jsx('div', {className:'a'}, 'hi')` → `{type:'div',props:{className:'a'},children:['hi']}` |
| 2 | CSS + 布局 + 渲染三层把宿主树画出来 | 手写一棵宿主树 → 屏幕出现正确的方框 |
| 3 | `cordis` 子集 + `ui-primitives` 15 个 | 一个真实插件（`ui-goal`）能 `apply(ctx)` 并注册 slot |
| 4 | 端到端：原版 `ui-goal` 完整渲染 | 截图与原版对比 |

当前在阶段 2（css/layout/render 在并行写），阶段 1 需要单独开工。
