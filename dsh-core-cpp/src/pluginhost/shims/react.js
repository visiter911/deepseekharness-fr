// SPDX-License-Identifier: Apache-2.0
// src/pluginhost/shims/react.js —— React 核心 API 的 QuickJS 实现（元素工厂 + hooks）。
//
// 实现范围（按原版 69 个客户端插件的实测引用面裁剪）：
//   元素：createElement / cloneElement / isValidElement / createRef / Fragment
//   类型：StrictMode / memo / forwardRef / lazy / Component / PureComponent
//   上下文：createContext / useContext / Context.Provider / Context.Consumer
//   hooks：useState / useReducer / useEffect / useLayoutEffect / useMemo /
//          useCallback / useRef / useId / useTransition / useDeferredValue /
//          useImperativeHandle / useSyncExternalStore / useDebugValue
//   工具：Children.map/toArray/count/forEach/only、startTransition
//
// 刻意没做（原版也没用到的部分）：
//   Profiler（渲染期不采样，导出成透传组件）、Suspense（协调器把它的 children
//   直接渲染，不做挂起等待）、错误边界、useInsertionEffect、cache()。
//
// hooks 状态存在 JS 侧：协调器在调用组件前把 `_internal.currentFiber` 指向该
// 组件实例，hook 用 fiber.hooks[i] 存取。这与 React 的 dispatcher 模型同构，
// 所以组件代码完全不用改。
(function (global) {
  'use strict';

  var I = global.__dshInternal;
  // QuickJS 里没有 CommonJS require：优先用 loader 装好的模块表，
  // 只有 Node 直测（没有 __dshRequire）才走 require。
  if (!I) I = typeof global.__dshRequire === 'function' ? global.__dshRequire('_internal') : require('./_internal.js');

  var REACT_ELEMENT = I.REACT_ELEMENT;
  var REACT_FRAGMENT = I.REACT_FRAGMENT;
  var REACT_STRICT_MODE = I.REACT_STRICT_MODE;
  var REACT_PROVIDER = I.REACT_PROVIDER;
  var REACT_CONTEXT = I.REACT_CONTEXT;
  var REACT_MEMO = I.REACT_MEMO;
  var REACT_FORWARD_REF = I.REACT_FORWARD_REF;
  var REACT_LAZY = I.REACT_LAZY;
  var REACT_PROFILER = I.REACT_PROFILER;
  var REACT_SUSPENSE = I.REACT_SUSPENSE;

  var hasOwn = Object.prototype.hasOwnProperty;

  // 元素工厂

  /// createElement(type, props, ...children)
  ///
  /// 与官方一致的几处细节：
  ///   * props 里显式给的 children 会被第 3 个及之后的实参**覆盖**（React 同）；
  ///   * key / ref 从 props 里取出来放到元素顶层，props 上保留 ref（React 19 起
  ///     ref 可以留在 props 里，forwardRef 与协调器两处都读）；
  ///   * 只有一个 children 时 props.children 是标量，多个时才是数组（协调器两种都吃）。
  function createElement(type, config) {
    var props = {};
    var key = null;
    var ref = null;
    var hasChildrenArg = arguments.length > 2;

    if (config != null) {
      if (config.key != null) key = String(config.key);
      if (config.ref !== undefined) ref = config.ref;
      for (var name in config) {
        if (!hasOwn.call(config, name)) continue;
        if (name === 'key' || name === '__self' || name === '__source') continue;
        props[name] = config[name];
      }
    }
    if (type != null && type.defaultProps) {
      var defaults = type.defaultProps;
      for (var d in defaults) {
        if (props[d] === undefined) props[d] = defaults[d];
      }
    }
    if (hasChildrenArg) {
      if (arguments.length === 3) {
        props.children = arguments[2];
      } else {
        var list = new Array(arguments.length - 2);
        for (var i = 2; i < arguments.length; i++) list[i - 2] = arguments[i];
        props.children = list;
      }
    }
    return I.makeElement(type, key, ref, props);
  }

  /// cloneElement(element, overrideProps, ...children)
  function cloneElement(element, config) {
    if (!I.isElementLike(element)) {
      throw new Error('React.cloneElement: first argument must be a React element');
    }
    var props = Object.assign({}, element.props);
    var key = element.key;
    var ref = element.ref;
    if (config != null) {
      if (config.key != null) key = String(config.key);
      if (config.ref !== undefined) ref = config.ref;
      for (var name in config) {
        if (!hasOwn.call(config, name)) continue;
        if (name === 'key') continue;
        props[name] = config[name];
      }
    }
    if (arguments.length > 2) {
      var extra = new Array(arguments.length - 2);
      for (var i = 2; i < arguments.length; i++) extra[i - 2] = arguments[i];
      props.children = extra.length === 1 ? extra[0] : extra;
    }
    return I.makeElement(element.type, key, ref, props);
  }

  function isValidElement(value) { return I.isElementLike(value); }

  function createRef() { return { current: null }; }

  // 特殊类型

  var Fragment = REACT_FRAGMENT;

  /// StrictMode：只做透传。原版用它来在开发期暴露副作用，这里没有 dev 构建，
  /// 直接渲染 children（协调器把它当 fragment 处理，不产生额外节点）。
  function StrictMode(props) { return props ? props.children : null; }
  StrictMode.displayName = 'StrictMode';

  /// Profiler：不采样，透传 children（原版只在测试里用）。
  function Profiler(props) { return props ? props.children : null; }

  /// Suspense：不实现挂起协议，直接渲染 children（原版用它包懒加载组件，
  /// lazily 组件在我们的 lazy() 里同步解析，所以不会真挂起）。
  function Suspense(props) { return props ? props.children : null; }

  function memo(type, compare) {
    var elementType = {
      $$typeof: REACT_MEMO,
      type: type,
      compare: typeof compare === 'function' ? compare : null,
    };
    return elementType;
  }

  function forwardRef(render) {
    return { $$typeof: REACT_FORWARD_REF, render: render };
  }

  /// lazy(factory)
  ///
  /// 原版插件是在浏览器里做动态 import，一定会返回 Promise（thenable）。这里
  /// 支持两种 factory：
  ///   * 同步返回 { default: Component }：第一次渲染就直接解析；
  ///   * 返回 thenable：先渲染 null，等 promise settle 后调用
  ///     I.scheduleUpdate(waitingFiber) 触发整树重绘（不实现 Suspense 挂起）。
  function lazy(factory) {
    var payload = { status: 'pending', value: undefined, waiting: null };
    return {
      $$typeof: REACT_LAZY,
      _payload: payload,
      _init: function (fiber) {
        if (payload.status === 'done') return payload.value;
        if (payload.status === 'pending') {
          payload.status = 'loading';
          var loaded = factory();
          if (loaded != null &&
              typeof loaded.then === 'function') {
            payload.status = 'loading';
            loaded.then(function (mod) {
              payload.value = mod != null &&
                              mod['default'] !== undefined ? mod['default'] : mod;
              payload.status = 'done';
              var waiting = payload.waiting;
              if (waiting != null) {
                payload.waiting = null;
                I.scheduleUpdate(waiting);
              }
            }, function (err) {
              payload.status = 'error';
              payload.error = err;
            });
            if (fiber != null) payload.waiting = fiber;
            return null;
          }
          payload.value = loaded != null &&
                          loaded['default'] !== undefined ? loaded['default'] : loaded;
          payload.status = 'done';
          return payload.value;
        }
        if (payload.status === 'error') throw payload.error;
        // loading：记住等待的 fiber，settle 时安排重绘。
        if (fiber != null) payload.waiting = fiber;
        return null;
      },
    };
  }

  // Context

  function createContext(defaultValue) {
    var context = {
      $$typeof: REACT_CONTEXT,
      // serialize.cc 会先读 defaultValue、再退回 _currentValue，两个都给。
      defaultValue: defaultValue,
      _currentValue: defaultValue,
    };
    context.Provider = { $$typeof: REACT_PROVIDER, _context: context };
    context.Consumer = {
      $$typeof: REACT_CONTEXT,
      _context: context,
      // Consumer 不在这里执行，协调器识别 $$typeof + _context 即可。
    };
    return context;
  }

  /// 当前 fiber 往上找最近一个 value 匹配的 Provider。
  /// 找不到就用 context 的默认值（createContext 的入参）。
  function useContext(context) {
    var fiber = requireFiber('useContext');
    for (var node = fiber; node != null; node = node.parent) {
      if (node.providerContext === context) return node.providerValue;
    }
    return context != null && context._currentValue !== undefined
      ? context._currentValue
      : (context ? context.defaultValue : undefined);
  }


  /// 取当前 fiber；没有就抛。
  ///
  /// 内核（serialize.cc）调用组件时会把 I.currentFiber 指向该组件的 fiber，
  /// 所以「hook 在 fiber 外」这条报错只会出现在真正没有组件上下文的时候
  /// （例如有人直接拿 state 设值函数去跑 hook）。错误文本带上 hook 名，
  /// 方便对上是哪个 hook 越界。
  function requireFiber(name) {
    var fiber = I.currentFiber;
    if (fiber == null) {
      throw new Error('React hook ' + name + '() can only be called inside a function ' +
                      'component body (no fiber is being rendered)');
    }
    return fiber;
  }

  /// 取下一个 hook 槽位序号。顺序必须在每次渲染里保持一致（React 的规则）。
  function nextSlot(fiber) {
    return fiber.hookIndex++;
  }

  function slotAt(fiber, index) {
    var hooks = fiber.hooks;
    return hooks[index];
  }

  function setSlot(fiber, index, slot) {
    fiber.hooks[index] = slot;
    return slot;
  }

  /// 把 setState 队列里的更新应用到当前值。
  function drainQueue(slot, reducer, dispatchArg) {
    var queue = slot.queue;
    if (!queue || queue.length === 0) return slot.value;
    slot.queue = [];
    for (var i = 0; i < queue.length; i++) {
      var action = queue[i];
      if (reducer) {
        slot.value = reducer(slot.value, action);
      } else {
        slot.value = typeof action === 'function' ? action(slot.value) : action;
      }
    }
    return slot.value;
  }

  function scheduleFiber(fiber) {
    I.scheduleUpdate(fiber);
  }

  /// 把 dispatch 的调度对象刷新成**本次渲染**的 fiber。
  ///
  /// 为什么不能只在建槽时绑一次（审计 #50）：早期 dispatch 闭包着第一次渲染的 fiber，
  /// 而父组件重渲染可能让子组件换 fiber 对象；dispatch 于是 markDirty 到一颗脱离树的
  /// 旧 fiber，宿主树照旧。现在 dispatch 只读 slot.fiber，每次渲染都覆盖成当前 fiber。
  function bindSlotFiber(fiber, slot) {
    slot.fiber = fiber;
    return slot;
  }

  // ---------------------------------------------------------------- useState

  function useState(initial) {
    var fiber = requireFiber('useState');
    var index = nextSlot(fiber);
    var slot = slotAt(fiber, index);
    if (slot === undefined) {
      var value = typeof initial === 'function' ? initial() : initial;
      slot = setSlot(fiber, index, {
        kind: 'useState',
        value: value,
        queue: [],
        dispatch: null,
      });
    }
    if (slot.kind !== 'useState') {
      throw new Error('React: hook order changed between renders (slot ' + index +
                      ' was ' + slot.kind + ', now useState)');
    }
    bindSlotFiber(fiber, slot);
    drainQueue(slot, null);
    if (slot.dispatch === null) {
      slot.dispatch = makeStateDispatch(slot);
    }
    return [slot.value, slot.dispatch];
  }

  /// dispatch 的身份跨渲染保持不变（React 同理），但它调度的是 slot.fiber ——
  /// 每次渲染都会刷新成当前 fiber，所以父组件重渲染后 setState 依然有效。
  function makeStateDispatch(slot) {
    return function dispatch(action) {
      slot.queue.push(action);
      if (slot.fiber != null) scheduleFiber(slot.fiber);
    };
  }

  // --------------------------------------------------------------- useReducer

  function useReducer(reducer, initialArg, init) {
    var fiber = requireFiber('useReducer');
    var index = nextSlot(fiber);
    var slot = slotAt(fiber, index);
    if (slot === undefined) {
      var value = init !== undefined ? init(initialArg) : initialArg;
      slot = setSlot(fiber, index, {
        kind: 'useReducer',
        value: value,
        queue: [],
        reducer: reducer,
        dispatch: null,
      });
    }
    slot = slotAt(fiber, index);
    if (slot.kind !== 'useReducer') {
      throw new Error('React: hook order changed between renders (slot ' + index +
                      ' was ' + slot.kind + ', now useReducer)');
    }
    // 用**本次渲染传入的** reducer（审计 #54）：reducer 经常闭包外部变量（缩进倍数、
    // 过滤条件…），只认建槽时那一个会让 dispatch 永远按第一次的闭包算。
    slot.reducer = reducer;
    bindSlotFiber(fiber, slot);
    drainQueue(slot, slot.reducer);
    if (slot.dispatch === null) {
      slot.dispatch = makeStateDispatch(slot);
    }
    return [slot.value, slot.dispatch];
  }

  // ------------------------------------------------------- useEffect 家族

  function useEffectImpl(layout, create, deps) {
    var fiber = requireFiber(layout ? 'useLayoutEffect' : 'useEffect');
    var index = nextSlot(fiber);
    var slot = slotAt(fiber, index);
    if (slot === undefined) {
      slot = setSlot(fiber, index, {
        kind: layout ? 'useLayoutEffect' : 'useEffect',
        deps: undefined,
        cleanup: undefined,
        mounted: false,
      });
    }
    if (slot.kind !== (layout ? 'useLayoutEffect' : 'useEffect')) {
      throw new Error('React: hook order changed between renders (slot ' + index +
                      ' was ' + slot.kind + ')');
    }
    var changed = !slot.mounted || deps == null ||
                  !I.depsEqual(deps, slot.deps);
    if (changed) {
      slot.deps = deps;
      slot.mounted = true;
      if (typeof create === 'function') {
        fiber.pendingEffects.push({ slot: slot, create: create, layout: layout });
      }
    }
  }

  function useEffect(create, deps) {
    useEffectImpl(false, create, deps);
  }

  function useLayoutEffect(create, deps) {
    useEffectImpl(true, create, deps);
  }

  // -------------------------------------------------------------- useMemo 等

  function useMemo(factory, deps) {
    var fiber = requireFiber('useMemo');
    var index = nextSlot(fiber);
    var slot = slotAt(fiber, index);
    if (slot === undefined) {
      slot = setSlot(fiber, index, {
        kind: 'useMemo',
        value: undefined,
        deps: undefined,
        mounted: false,
      });
    }
    if (slot.kind !== 'useMemo') {
      throw new Error('React: hook order changed between renders (slot ' + index + ')');
    }
    var changed = !slot.mounted || deps == null ||
                  !I.depsEqual(deps, slot.deps);
    if (changed) {
      slot.value = typeof factory === 'function' ? factory() : undefined;
      slot.deps = deps;
      slot.mounted = true;
    }
    return slot.value;
  }

  function useCallback(callback, deps) {
    return useMemo(function () { return callback; }, deps);
  }

  function useRef(initial) {
    var fiber = requireFiber('useRef');
    var index = nextSlot(fiber);
    var slot = slotAt(fiber, index);
    if (slot === undefined) {
      slot = setSlot(fiber, index, { kind: 'useRef', ref: { current: initial } });
    }
    if (slot.kind !== 'useRef') {
      throw new Error('React: hook order changed between renders (slot ' + index + ')');
    }
    return slot.ref;
  }

  function useId() {
    var fiber = requireFiber('useId');
    // 先占槽位，序号用 fiber.id + 槽位号；同一 fiber 每次渲染都会落在同一槽位，
    // 所以 id 稳定（React 用树路径，这里用 fiber 自增 id，效果等价）。
    var index = nextSlot(fiber);
    var slot = slotAt(fiber, index);
    if (slot === undefined) {
      slot = setSlot(fiber, index, {
        kind: 'useId',
        id: ':' + fiber.id.toString(36) + ':' + index.toString(36) + ':',
      });
    }
    return slot.id;
  }

  function useTransition() {
    requireFiber('useTransition');
    // 没有并发调度器：startTransition 立即执行并返回 isPending=false。
    return [false, function startTransition(callback) {
      if (typeof callback === 'function') callback();
    }];
  }

  function useDeferredValue(value) {
    requireFiber('useDeferredValue');
    return value;
  }

  function useDebugValue() {
    // 只记录槽位，保证 hook 顺序一致；没有 DevTools 可展示。
    var fiber = requireFiber('useDebugValue');
    nextSlot(fiber);
  }

  function useImperativeHandle(ref, create, deps) {
    useLayoutEffect(function () {
      if (ref == null) return undefined;
      var value = typeof create === 'function' ? create() : create;
      if (typeof ref === 'function') {
        ref(value);
        return function () { ref(null); };
      }
      ref.current = value;
      return function () { ref.current = null; };
    }, deps);
  }

  /// useSyncExternalStore：订阅 + 快照比较。
  ///
  /// 只在快照真的变了时才 scheduleUpdate，避免 store 每次 notify 都重绘。
  /// 订阅回调里读 getSnapshot 与当前槽值比较（React 的 checkIfSnapshotChanged）。
  function useSyncExternalStore(subscribe, getSnapshot, getServerSnapshot) {
    var fiber = requireFiber('useSyncExternalStore');
    var value = typeof getSnapshot === 'function' ? getSnapshot() : undefined;
    var index = nextSlot(fiber);
    var slot = slotAt(fiber, index);
    if (slot === undefined) {
      slot = setSlot(fiber, index, {
        kind: 'useSyncExternalStore',
        value: value,
        // 最新的 subscribe/getSnapshot 存在槽里，effect 永远调它们（见下）。
        subscribe: subscribe,
        getSnapshot: getSnapshot,
      });
    }
    if (slot.kind !== 'useSyncExternalStore') {
      throw new Error('React: hook order changed between renders (slot ' + index +
                      ' was ' + slot.kind + ', now useSyncExternalStore)');
    }
    slot.value = value;
    slot.subscribe = subscribe;
    slot.getSnapshot = getSnapshot;
    bindSlotFiber(fiber, slot);
    // deps 恒为 []：审计 #58 —— 插件最常见的写法是内联箭头函数
    // `useSyncExternalStore(s => {...}, () => x)`，若把这两个函数放进 deps，
    // 每帧都不等 -> 每帧 cleanup + unsubscribe + subscribe + check()；而快照
    // 不稳定时 check() 又 scheduleUpdate，就变成「渲染→重订阅→再渲染」的抖动。
    // React 的实现同样是「订阅一次，回调里读最新引用」。
    useEffectImpl(false, function () {
      function check() {
        var read = slot.getSnapshot;
        if (typeof read !== 'function') return;
        var next = read();
        if (!Object.is(next, slot.value)) {
          slot.value = next;
          if (slot.fiber != null) scheduleFiber(slot.fiber);
        }
      }
      var sub = slot.subscribe;
      if (typeof sub !== 'function') return undefined;
      var unsubscribe = sub(check);
      check();
      return typeof unsubscribe === 'function' ? unsubscribe : undefined;
    }, []);
    return value;
  }

  function startTransition(callback) {
    if (typeof callback === 'function') callback();
  }

  // 类组件

  function Component(props) {
    this.props = props;
    this.context = undefined;
    this.refs = {};
    this.state = null;
  }
  Component.prototype.isReactComponent = {};
  Component.prototype.setState = function setState(partial, callback) {
    var fiber = this.__fiber;
    if (fiber == null) {
      // 组件还没挂载：合并进 state，等首次渲染生效。
      this.state = Object.assign({}, this.state, typeof partial === 'function'
        ? partial(this.state) : partial);
      return;
    }
    fiber.classQueue.push({ partial: partial, callback: callback });
    I.scheduleUpdate(fiber);
  };
  Component.prototype.forceUpdate = function forceUpdate(callback) {
    var fiber = this.__fiber;
    if (fiber == null) return;
    if (typeof callback === 'function') fiber.classQueue.push({ partial: null, callback: callback });
    I.scheduleUpdate(fiber);
  };

  function PureComponent(props) { Component.call(this, props); }
  PureComponent.prototype = Object.create(Component.prototype);
  PureComponent.prototype.constructor = PureComponent;
  PureComponent.prototype.isPureReactComponent = true;

  // Children

  function childrenList(children) {
    return I.flattenChildren(children);
  }

  var Children = {
    map: function (children, fn, context) {
      if (children == null) return null;
      var list = childrenList(children);
      var out = new Array(list.length);
      for (var i = 0; i < list.length; i++) {
        out[i] = fn.call(context, list[i], i);
      }
      return out;
    },
    forEach: function (children, fn, context) {
      if (children == null) return;
      var list = childrenList(children);
      for (var i = 0; i < list.length; i++) fn.call(context, list[i], i);
    },
    count: function (children) {
      return children == null ? 0 : childrenList(children).length;
    },
    toArray: function (children) {
      return children == null ? [] : childrenList(children);
    },
    only: function (children) {
      var list = childrenList(children);
      if (list.length !== 1) {
        throw new Error('React.Children.only expected to receive a single React element child');
      }
      return list[0];
    },
  };

  // 导出

  var React = {
    version: '18.3.1-dsh-qjs',
    createElement: createElement,
    cloneElement: cloneElement,
    isValidElement: isValidElement,
    createRef: createRef,
    Fragment: Fragment,
    StrictMode: StrictMode,
    Profiler: Profiler,
    Suspense: Suspense,
    memo: memo,
    forwardRef: forwardRef,
    lazy: lazy,
    createContext: createContext,
    useContext: useContext,
    useState: useState,
    useReducer: useReducer,
    useEffect: useEffect,
    useLayoutEffect: useLayoutEffect,
    useMemo: useMemo,
    useCallback: useCallback,
    useRef: useRef,
    useId: useId,
    useTransition: useTransition,
    useDeferredValue: useDeferredValue,
    useDebugValue: useDebugValue,
    useImperativeHandle: useImperativeHandle,
    useSyncExternalStore: useSyncExternalStore,
    startTransition: startTransition,
    Children: Children,
    Component: Component,
    PureComponent: PureComponent,
    // 标记：协调器用它识别"这是一个 context 的 Consumer 元素"。
    __isContextConsumer: function (type) {
      return type !== null && typeof type === 'object' &&
             type.$$typeof === REACT_CONTEXT && type._context !== undefined;
    },
  };

  if (typeof global.__dshRegister === 'function') {
    global.__dshRegister('react', function (module) { module.exports = React; });
  }
  if (typeof module === 'object' && module !== null && module.exports) {
    module.exports = React;
  }
  global.__dshReact = React;
})(typeof globalThis !== 'undefined' ? globalThis : this);