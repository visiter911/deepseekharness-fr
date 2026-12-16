// SPDX-License-Identifier: Apache-2.0
// src/pluginhost/shims/_internal.js —— 三个 shim 共享的最小内核。
//
// 单独一层的原因：
//   * react.js 与 react/jsx-runtime 必须产出**同一个** $$typeof 与同一种元素形状，
//     否则 isValidElement / 协调器会各认一套；
//   * hooks 要知道"当前正在渲染哪个 fiber"（相当于 React 的 dispatcher），
//     这个指针由协调器写、由 react.js 读；
//   * setState 要能通知协调器安排重绘，但 react.js 不能反向依赖协调器，
//     所以调度器是一组可被协调器覆盖的函数槽。
(function (global) {
  'use strict';

  var hasOwn = Object.prototype.hasOwnProperty;

  // 用 Symbol.for 而不是字符串：与 React 官方一致，跨 realm 也能识别，
  // 也不会被 JSON 序列化成可见字段。
  var REACT_ELEMENT = Symbol.for('react.element');
  var REACT_FRAGMENT = Symbol.for('react.fragment');
  var REACT_STRICT_MODE = Symbol.for('react.strict_mode');
  var REACT_PROVIDER = Symbol.for('react.provider');
  var REACT_CONTEXT = Symbol.for('react.context');
  var REACT_MEMO = Symbol.for('react.memo');
  var REACT_FORWARD_REF = Symbol.for('react.forward_ref');
  var REACT_LAZY = Symbol.for('react.lazy');
  var REACT_PORTAL = Symbol.for('react.portal');
  var REACT_PROFILER = Symbol.for('react.profiler');
  var REACT_SUSPENSE = Symbol.for('react.suspense');

  /// 构造 React 元素描述对象。props 不做深拷贝（React 也不做）。
  function makeElement(type, key, ref, props) {
    return { $$typeof: REACT_ELEMENT, type: type, key: key, ref: ref, props: props };
  }

  function isObjectLike(value) {
    return value !== null && typeof value === 'object';
  }

  /// React 的浅比较：键集合相同、每个值 Object.is 相等。
  function shallowEqual(a, b) {
    if (Object.is(a, b)) return true;
    if (!isObjectLike(a) || !isObjectLike(b)) return false;
    var ka = Object.keys(a);
    if (ka.length !== Object.keys(b).length) return false;
    for (var i = 0; i < ka.length; i++) {
      var k = ka[i];
      if (!hasOwn.call(b, k) || !Object.is(a[k], b[k])) return false;
    }
    return true;
  }

  /// deps 数组比较（React 的 areHookInputsEqual）。
  function depsEqual(a, b) {
    if (!Array.isArray(a) || !Array.isArray(b) || a.length !== b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (!Object.is(a[i], b[i])) return false;
    }
    return true;
  }

  function isElementLike(value) {
    return value !== null && typeof value === 'object' && value.$$typeof === REACT_ELEMENT;
  }

  /// 把 children 摊平成一维数组，丢掉 null/undefined/boolean（React 的"不渲染"）。
  function flattenChildren(input, out) {
    var list = out === undefined ? [] : out;
    if (input == null || typeof input === 'boolean') return list;
    if (Array.isArray(input)) {
      for (var i = 0; i < input.length; i++) flattenChildren(input[i], list);
      return list;
    }
    if (typeof input === 'object' && !isElementLike(input) &&
        typeof input[Symbol.iterator] === 'function') {
      var items = Array.from(input);
      for (var j = 0; j < items.length; j++) flattenChildren(items[j], list);
      return list;
    }
    list.push(input);
    return list;
  }

  var internals = {
    REACT_ELEMENT: REACT_ELEMENT,
    REACT_FRAGMENT: REACT_FRAGMENT,
    REACT_STRICT_MODE: REACT_STRICT_MODE,
    REACT_PROVIDER: REACT_PROVIDER,
    REACT_CONTEXT: REACT_CONTEXT,
    REACT_MEMO: REACT_MEMO,
    REACT_FORWARD_REF: REACT_FORWARD_REF,
    REACT_LAZY: REACT_LAZY,
    REACT_PORTAL: REACT_PORTAL,
    REACT_PROFILER: REACT_PROFILER,
    REACT_SUSPENSE: REACT_SUSPENSE,
    makeElement: makeElement,
    shallowEqual: shallowEqual,
    depsEqual: depsEqual,
    flattenChildren: flattenChildren,
    isElementLike: isElementLike,
    // 渲染期状态：协调器在调用组件前后设置/清空。
    currentFiber: null,
    // 由协调器覆盖：标记 fiber 脏并安排一次 flush。
    scheduleUpdate: function () {
      throw new Error('react shim: no reconciler is attached (cannot schedule an update)');
    },
    // 由协调器覆盖：同步跑完所有待处理重绘。
    flushAll: function () {},
  };

  // 两种载体都要能拿到：
  //   Node（跑单测）：module.exports；
  //   QuickJS（插件宿主）：global.__dshInternal —— 其它模块第一句就读它，
  //   读不到才退回 require，避免 QuickJS 里出现 "require is not defined"。
  global.__dshInternal = internals;
  if (typeof global.__dshRegister === 'function') {
    global.__dshRegister('_internal', function (module) { module.exports = internals; });
  }
  if (typeof module === 'object' && module !== null && module.exports) module.exports = internals;
})(typeof globalThis !== 'undefined' ? globalThis : this);
