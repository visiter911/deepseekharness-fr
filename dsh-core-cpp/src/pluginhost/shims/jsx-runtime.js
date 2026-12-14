// SPDX-License-Identifier: Apache-2.0
// src/pluginhost/shims/jsx-runtime.js —— 自动 JSX 运行时（jsx / jsxs / Fragment）。
//
// 56/69 插件的第一依赖。语义对齐 React 19 的 jsx-runtime，**只构造描述对象、不渲染**：
//   * key 是第三参数，放进 element.key 并从 props 剔除；
//   * props.children 已在 props 里就直接用（jsx 与 jsxs 同一条路径）；
//   * ref 留在 props 里并复制到 element.ref；
//   * __source / __self 剥掉（否则会泄漏进宿主树）。
// 没做 jsxDEV 的 dev 诊断：生产构建不调用它，这里给等价实现防止 dev 产物崩。
(function (global) {
  'use strict';

  var I = global.__dshInternal;
  if (!I) {
    I = typeof global.__dshRequire === 'function'
      ? global.__dshRequire('_internal')
      : require('./_internal.js');
  }

  /// jsx(type, props, key)：构造元素，不做渲染。
  function jsx(type, props, key) {
    var out = {};
    var ref = null;
    if (props != null) {
      for (var name in props) {
        if (!Object.prototype.hasOwnProperty.call(props, name)) continue;
        if (name === 'key') {
          if (key == null) key = props[name];
          continue;
        }
        if (name === '__self' || name === '__source') continue;
        if (name === 'ref') ref = props[name];
        out[name] = props[name];
      }
    }
    return I.makeElement(type, key == null ? null : String(key), ref, out);
  }

  // jsxs 只用于 children 是数组的情形，实现与 jsx 相同。
  function jsxs(type, props, key) { return jsx(type, props, key); }
  function jsxDEV(type, props, key) { return jsx(type, props, key); }

  var Fragment = I.REACT_FRAGMENT;
  var api = { jsx: jsx, jsxs: jsxs, jsxDEV: jsxDEV, Fragment: Fragment };

  if (typeof global.__dshRegister === 'function') {
    global.__dshRegister('react/jsx-runtime', function (module) { module.exports = api; });
    // 少数包直接 require('react/jsx-dev-runtime')，同一份实现即可。
    global.__dshRegister('react/jsx-dev-runtime', function (module) { module.exports = api; });
  }
  if (typeof module === 'object' && module !== null && module.exports) module.exports = api;
  global.__dshJsxRuntime = api;
})(typeof globalThis !== 'undefined' ? globalThis : this);
