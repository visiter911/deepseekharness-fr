// SPDX-License-Identifier: Apache-2.0
// src/pluginhost/shims/clsx.js —— 最小 clsx / classnames 实现。
//
// 原版插件大量用 clsx 拼 className（ui-primitives 的每个控件都有）。纯函数，
// 几行就能实现，没必要为它引包。
//
// 语义（与 clsx@2 一致）：
//   clsx('a', null, false, undefined, 0, '', ['b', { c: true, d: false }], { e: 1 })
//   -> 'a b c e'
//   字符串原样收；数字只在非 0 时收；对象按"值为真则收键"；数组递归。
(function (global) {
  'use strict';

  function collect(arg, out) {
    if (arg == null || arg === false || arg === '') return;
    if (typeof arg === 'string') { out.push(arg); return; }
    if (typeof arg === 'number') { if (arg !== 0) out.push(arg); return; }
    if (Array.isArray(arg)) {
      for (var i = 0; i < arg.length; i++) collect(arg[i], out);
      return;
    }
    if (typeof arg === 'object') {
      for (var key in arg) {
        if (Object.prototype.hasOwnProperty.call(arg, key) && arg[key]) out.push(key);
      }
    }
  }

  function clsx() {
    var out = [];
    for (var i = 0; i < arguments.length; i++) collect(arguments[i], out);
    return out.join(' ');
  }

  clsx.clsx = clsx;

  if (typeof global.__dshRegister === 'function') {
    global.__dshRegister('clsx', function (module) { module.exports = clsx; });
    global.__dshRegister('classnames', function (module) { module.exports = clsx; });
  }
  if (typeof module === 'object' && module !== null && module.exports) module.exports = clsx;
})(typeof globalThis !== 'undefined' ? globalThis : this);
