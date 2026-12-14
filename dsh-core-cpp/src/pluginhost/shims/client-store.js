// SPDX-License-Identifier: Apache-2.0
// src/pluginhost/shims/client-store.js —— @deepseek-ai/dsh-client-store 的最小实现。
//
// 原版接口（packages/client/store/src/index.ts，已逐条对照）：
//   createSnapshotStore(init, opts?) -> { getSnapshot, subscribe, update, set }
//   defineStore({ init, persist?, actions }) -> StoreHandle（.spec / .create(scopeKey)）
//   shallowEqual(a, b) -> boolean
// 原版依赖 zustand + immer；这里只保留可观察契约：
//   * update(mutator)：mutator 直接改 state（不复制、不做 immer draft 的只读代理）；
//   * set(next)：整体替换并通知；
//   * subscribe 通知是同步的（原版 flush:'sync' 的默认路径）；
//   * persist 退化为内存 Map（宿主没有 localStorage），clearPersisted 清对应键。
(function (global) {
  'use strict';

  var hasOwn = Object.prototype.hasOwnProperty;
  var memoryStorage = new Map();

  function shallowEqual(a, b) {
    if (Object.is(a, b)) return true;
    if (a === null || b === null || typeof a !== 'object' || typeof b !== 'object') return false;
    var ka = Object.keys(a);
    if (ka.length !== Object.keys(b).length) return false;
    for (var i = 0; i < ka.length; i++) {
      if (!hasOwn.call(b, ka[i]) || !Object.is(a[ka[i]], b[ka[i]])) return false;
    }
    return true;
  }

  function createSnapshotStore(init, opts) {
    var state = init;
    var listeners = [];
    var persistName = opts && opts.persist && opts.persist.name ? opts.persist.name : null;
    if (persistName !== null && memoryStorage.has(persistName)) {
      state = memoryStorage.get(persistName);
    }
    function notify() {
      var snapshot = listeners.slice();
      for (var i = 0; i < snapshot.length; i++) {
        try { snapshot[i](); } catch (error) {
          if (global.console && typeof global.console.error === 'function') {
            global.console.error('[client-store] subscriber failed:', error && error.message ? error.message : error);
          }
        }
      }
    }
    function save() {
      if (persistName !== null) memoryStorage.set(persistName, state);
    }
    return {
      getSnapshot: function () { return state; },
      subscribe: function (fn) {
        listeners.push(fn);
        return function () {
          var at = listeners.indexOf(fn);
          if (at >= 0) listeners.splice(at, 1);
        };
      },
      update: function (mutator) {
        if (typeof mutator === 'function') mutator(state);
        save();
        notify();
      },
      set: function (next) {
        state = next;
        save();
        notify();
      },
    };
  }

  /// defineStore：把 init/actions 烘成 handle；create() 产出一个裸快照源 + 烘焙 action。
  function defineStore(decl) {
    var spec = decl || {};
    return {
      spec: spec,
      create: function (scopeKey) {
        var persistKey = spec.persist === undefined
          ? null
          : (scopeKey === undefined ? spec.persist : spec.persist + '.' + scopeKey);
        var store = createSnapshotStore(typeof spec.init === 'function' ? spec.init() : {},
          persistKey === null ? undefined : { persist: { name: persistKey } });
        var actions = {};
        var table = spec.actions || {};
        for (var key in table) {
          if (!hasOwn.call(table, key)) continue;
          (function (name, mutate) {
            actions[name] = function () {
              var params = Array.prototype.slice.call(arguments);
              store.update(function (draft) { mutate.apply(null, [draft].concat(params)); });
            };
          })(key, table[key]);
        }
        return {
          actions: actions,
          getSnapshot: function () { return store.getSnapshot(); },
          subscribe: function (fn) { return store.subscribe(fn); },
          store: store,
          clearPersisted: function () {
            if (persistKey !== null) memoryStorage.delete(persistKey);
          },
        };
      },
    };
  }

  /// 观测辅助（原版同文件导出）：逐个通知并隔离单个订阅者的异常。
  function notifySubscribers(listeners, label) {
    var args = Array.prototype.slice.call(arguments, 2);
    var snapshot = Array.from(listeners);
    for (var i = 0; i < snapshot.length; i++) {
      try { snapshot[i].apply(null, args); } catch (error) {
        if (global.console && typeof global.console.error === 'function') {
          global.console.error((label || '[client-store]') + ' subscriber failed:', error);
        }
      }
    }
  }

  var api = {
    createSnapshotStore: createSnapshotStore,
    defineStore: defineStore,
    shallowEqual: shallowEqual,
    notifySubscribers: notifySubscribers,
  };

  if (typeof global.__dshRegister === 'function') {
    global.__dshRegister('@deepseek-ai/dsh-client-store', function (module) { module.exports = api; });
    global.__dshRegister('@deepseek-ai/dsh-client-store/client', function (module) { module.exports = api; });
  }
  global.__dshClientStore = api;
  if (typeof module === 'object' && module !== null && module.exports) module.exports = api;
})(typeof globalThis !== 'undefined' ? globalThis : this);
