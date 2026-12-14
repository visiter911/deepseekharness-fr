// SPDX-License-Identifier: Apache-2.0
// src/pluginhost/shims/react-dom.js —— react-dom / react-dom/client 的 QuickJS 替身。
//
// 原版 14 个插件用到 react-dom，实测只有三处真实用途（grep 全部 client 源码）：
//   * createPortal —— 把菜单/弹层挂到别处（121 处引用，最多）
//   * flushSync    —— 少数需要同步刷新的交互（16 处）
//   * 测试里的 render / unmountComponentAtNode
// findDOMNode 在原版源码里**没有**调用点，仍保留一个明确抛错的实现，
// 免得运行期才发现 "undefined is not a function"。
//
// createPortal 的降级：没有 DOM 可挂，所以 portal 是一个**带标记的宿主节点**
//   { type:'#portal', props:{ portal:true, container:<容器标识> }, children:[...] }
// Dart 侧看到 portal:true 就把 children 挂到 container 指定的宿主容器（例如
// overlay 层）。逻辑父子关系保留（事件冒泡语义不变），只是物理挂载点变了。
// type 必须是字符串：serialize.cc 的类型判定只认字符串 type，否则 portal 会退化成
// #fragment、标记丢失。
(function (global) {
  'use strict';

  var I = global.__dshInternal;
  if (!I) {
    I = typeof global.__dshRequire === 'function'
      ? global.__dshRequire('_internal')
      : require('./_internal.js');
  }
  var reconciler = global.__dshReconciler;
  if (!reconciler) {
    reconciler = typeof global.__dshRequire === 'function'
      ? global.__dshRequire('reconciler')
      : require('./reconciler.js');
  }

  /// createPortal(children, container, key?)：container 原样透传，解析归 Dart。
  function createPortal(children, container, key) {
    return {
      $$typeof: I.REACT_PORTAL,
      type: '#portal',
      key: key == null ? null : String(key),
      children: children,
      containerInfo: container,
      container: container,
      props: { portal: true, container: container, children: children },
    };
  }

  function flushSync(callback) {
    var out;
    if (typeof callback === 'function') out = callback();
    reconciler.flushSync();
    return out;
  }

  function findDOMNode() {
    throw new Error('ReactDOM.findDOMNode is not supported by the QuickJS plugin host ' +
                    '(there are no DOM nodes; use a ref and read ref.current)');
  }

  // 一个容器对应一个 root（与 React 18 的 createRoot 语义一致）。
  var rootsByContainer = new Map();

  function rootFor(container) {
    var existing = rootsByContainer.get(container);
    if (existing !== undefined) return existing;
    var created = reconciler.createRoot(container);
    rootsByContainer.set(container, created);
    return created;
  }

  function createRoot(container) { return rootFor(container); }

  function render(element, container) { rootFor(container).render(element); }

  function unmountComponentAtNode(container) {
    var root = rootsByContainer.get(container);
    if (root === undefined) return false;
    root.unmount();
    rootsByContainer.delete(container);
    return true;
  }

  var ReactDOM = {
    version: '18.3.1-dsh-qjs',
    createPortal: createPortal,
    flushSync: flushSync,
    findDOMNode: findDOMNode,
    render: render,
    hydrate: render,
    unmountComponentAtNode: unmountComponentAtNode,
    createRoot: createRoot,
  };

  // react-dom/server 在原版只有一个测试 import；给个明确报错的最小实现。
  var ReactDOMServer = {
    renderToString: function () {
      throw new Error('ReactDOMServer.renderToString is not supported by the QuickJS ' +
                      'plugin host (there is no markup renderer)');
    },
  };

  var ReactDOMClient = {
    createRoot: createRoot,
    hydrateRoot: function (container) { return rootFor(container); },
  };

  if (typeof global.__dshRegister === 'function') {
    global.__dshRegister('react-dom', function (module) { module.exports = ReactDOM; });
    global.__dshRegister('react-dom/client', function (module) { module.exports = ReactDOMClient; });
    global.__dshRegister('react-dom/server', function (module) { module.exports = ReactDOMServer; });
  }
  if (typeof module === 'object' && module !== null && module.exports) {
    module.exports = ReactDOM;
    module.exports.client = ReactDOMClient;
    module.exports.server = ReactDOMServer;
  }
  global.__dshReactDOM = ReactDOM;
})(typeof globalThis !== 'undefined' ? globalThis : this);
