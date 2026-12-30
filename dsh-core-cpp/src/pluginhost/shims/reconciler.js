// SPDX-License-Identifier: Apache-2.0
// src/pluginhost/shims/reconciler.js —— 最小 React 协调器（fiber 树 -> 宿主元素树）。
//
// 为什么需要它：
//   插件里的组件是真的 React 组件（函数组件 + hooks + memo/forwardRef/context），
//   宿主（Flutter/Dart）不跑 JS，拿到的必须是**宿主元素树**而不是 DOM。所以
//   JS 侧要有一套自己的协调器：执行组件、维护 hooks 槽、diff 子树、产出
//   {type, props, children} 形状的纯数据树。
//
// 支持：
//   * 首次挂载 render(element, container) / createRoot(container).render(...)
//   * setState / setState(fn) / useReducer dispatch 触发重渲染（脏 fiber 队列，
//     微任务批量 flush，也可以 flushSync 同步刷）
//   * key + type 双维度 diff；key 移位保留组件状态；type 变化整棵子树重挂
//   * 函数组件 / 类组件 / memo / forwardRef / lazy / Fragment / Context
//     Provider+Consumer / portal（降级成带标记的宿主节点）
//   * useEffect / useLayoutEffect：cleanup 先跑后建，卸载时全部 cleanup
//
// 明确不做：并发渲染（时间切片）、Suspense 挂起、错误边界、hydration、
//   Server Components、Profiler 采样。原版插件不依赖这些。
//
// 宿主树形状（与 serialize.h 的 SerializeElement 对齐）：
//   { type: 'div', props: {...}, children: [ {type:'#text', props:{value}} ] }
//   portal 节点：{ type: '#portal', props: { portal:true, container }, children }
(function (global) {
  'use strict';

  var I = global.__dshInternal;
  // QuickJS 里没有 CommonJS require：优先用 loader 装好的模块表，
  // 只有 Node 直测（没有 __dshRequire）才走 require。
  if (!I) I = typeof global.__dshRequire === 'function' ? global.__dshRequire('_internal') : require('./_internal.js');

  var REACT_ELEMENT = I.REACT_ELEMENT;
  var REACT_FRAGMENT = I.REACT_FRAGMENT;
  var REACT_PROVIDER = I.REACT_PROVIDER;
  var REACT_CONTEXT = I.REACT_CONTEXT;
  var REACT_MEMO = I.REACT_MEMO;
  var REACT_FORWARD_REF = I.REACT_FORWARD_REF;
  var REACT_LAZY = I.REACT_LAZY;
  var REACT_PORTAL = I.REACT_PORTAL;

  var nextFiberId = 1;


  /// lazy 的身份键：已解析就用**解析后的类型**，还在加载/失败就用 lazy 对象本身。
  ///
  /// 为什么要归约：lazy 解析后 processFiber 会把 fiber.typeKey 写成解析出的函数，
  /// 若这里仍返回 lazy 对象，同一个 <L/> 在父组件重渲染时会被判成「换了类型」，
  /// 于是 unmount + mount —— 子组件 state 丢光（审计 #53）。
  function lazyIdentity(type) {
    var payload = type._payload;
    if (payload !== null && typeof payload === 'object' && payload.status === 'done') {
      return payload.value;
    }
    return type;
  }

  /// 复用判定用的身份键：lazy 已解析就取解析后的类型（与矢志渲染时写入的
  /// fiber.typeKey 一致），否则就是普通 typeKey。
  function matchTypeKey(element) {

    var tk = typeKeyOf(element);
    if (tk !== null && typeof tk === 'object' && tk.$typeof === REACT_LAZY) {
      var padded = lazyIdentity(tk);
      if (padded !== tk) return padded;
    }
    return tk;
  }

  function typeKeyOf(element) {
    if (element == null || typeof element === 'boolean') return '#empty';
    if (typeof element === 'string') return '#text';
    if (typeof element === 'number') return '#text';
    // Portal 没有 type 字段，靠 $$typeof 识别（React 的 ReactPortal 也是这个形状）。
    if (element.$$typeof === REACT_PORTAL) return '#portal';
    var type = element.type;
    if (type == null) return '#fragment';
    if (typeof type === 'string') return type;
    if (type === REACT_FRAGMENT) return '#fragment';
    if (typeof type === 'function') return type;
    if (typeof type === 'object') {
      if (type.$$typeof === REACT_MEMO) return typeKeyOf({ type: type.type });
      if (type.$$typeof === REACT_FORWARD_REF) return type;
      if (type.$$typeof === REACT_LAZY) return lazyIdentity(type);
      if (type.$$typeof === REACT_PROVIDER) return type;
      if (type.$$typeof === REACT_CONTEXT) return type;
      if (type.$$typeof === REACT_PORTAL) return '#portal';
    }
    return '#fragment';
  }

  function keyOf(element) {
    if (element === null || typeof element !== 'object') return null;
    if (element.$$typeof === REACT_ELEMENT && element.key != null) {
      return String(element.key);
    }
    if (element.key != null) return String(element.key);
    return null;
  }

  function childElements(children) {
    return I.flattenChildren(children);
  }

  // Fiber

  function createFiber(element, parent) {
    var key = keyOf(element);
    var typeKey = typeKeyOf(element);
    var fiber = {
      id: nextFiberId++,
      element: element,
      key: key,
      typeKey: typeKey,
      kind: kindOf(element, typeKey),
      parent: parent,
      children: [],
      hosts: [],
      hostNode: null,
      // 组件状态
      hooks: [],
      hookIndex: 0,
      pendingEffects: [],
      mounted: false,
      dirty: false,
      memoizedProps: null,
      // 类组件
      instance: null,
      classQueue: [],
      // context provider
      providerContext: null,
      providerValue: undefined,
      // forwardRef / memo 元信息
      meta: metaOf(element),
    };
    return fiber;
  }

  function kindOf(element, typeKey) {
    if (typeKey === '#text') return 'text';
    if (typeKey === '#empty') return 'empty';
    if (typeKey === '#fragment') return 'fragment';
    if (typeKey === '#portal') return 'portal';
    if (typeof typeKey === 'string') return 'host';
    return 'component';
  }

  function metaOf(element) {
    var type = element !== null && typeof element === 'object' ? element.type : null;
    if (type == null || typeof type !== 'object') return null;
    if (type.$$typeof === REACT_MEMO) return { kind: 'memo', type: type };
    if (type.$$typeof === REACT_FORWARD_REF) return { kind: 'forwardRef', type: type };
    if (type.$$typeof === REACT_LAZY) return { kind: 'lazy', type: type };
    if (type.$$typeof === REACT_PROVIDER) return { kind: 'provider', type: type };
    if (type.$$typeof === REACT_CONTEXT) return { kind: 'consumer', type: type };
    return null;
  }

  function sameType(a, b) {
    return a.typeKey === b.typeKey;
  }

  // 组件调用

  /// 渲染期异常上报：把「哪个组件、错误首行」记进 loader 的 report()。
  ///
  /// 为什么在这里记而不是让异常一路冒出去：宿主一次只渲染一个组件，
  /// 整棵树由本协调器展开，崩溃点若不就地记账，设备侧只看得到「这次渲染没结果」。
  /// 记完仍然重抛 —— 语义不变，只是可观测。
  function noteRenderFailure(error, type) {
    if (typeof global.__dshRecordRenderFailure !== 'function') return;
    try { global.__dshRecordRenderFailure(error, type); } catch (ignored) { /* 记账失败不能盖掉原异常 */ }
  }

  /// 最近一个渲染崩溃的 fiber：错误边界要靠它往上找归属的 Boundary 组件。
  var lastFailedFiber = null;

  function callComponent(fiber, type, props) {

    var prev = I.currentFiber;
    I.currentFiber = fiber;
    fiber.hookIndex = 0;
    try {
      return type(props, undefined);
    } catch (error) {
      lastFailedFiber = fiber;
      noteRenderFailure(error, fiber.element ? fiber.element.type : type);
      throw error;
    } finally {
      I.currentFiber = prev;
    }
  }

  /// 错误边界：从崩溃的 fiber 往上找最近一个实现了 getDerivedStateFromError /
  /// componentDidCatch 的类组件，把错误交给它并安排局部重绘（React 的语义）。
  ///
  /// 为什么必须有：原版 web-react 的 SlotErrorBoundary 就是这么写的 —— 一个注册
  /// 者崩了不能带崩兄弟槽位，也不能让整次渲染没结果。宿主没有错误边界时，
  /// 任何一条 slot 里的一次抛错都会让整个 root.render 失效。
  /// @param error 抛出的异常。
  /// @returns 是否已被某个边界接管（false 表示要原样重抛）。
  function handleBoundary(error) {
    for (var node = lastFailedFiber; node !== null && node !== undefined; node = node.parent) {
      var instance = node.instance;
      if (instance === null || instance === undefined) continue;
      // 用 fiber 上记的**组件类型**，不是 instance.constructor：
      // 原版插件写 `X.prototype = Object.create(React.Component.prototype)` 时
      // 不重置 prototype.constructor，于是 instance.constructor 是 Component，
      // 静态的 getDerivedStateFromError 读不到（React 也是按 type 读的）。
      var ctor = node.classType;
      if (typeof ctor !== 'function') continue;
      var derived = typeof ctor.getDerivedStateFromError === 'function'
        ? ctor.getDerivedStateFromError(error) : null;
      if (derived === null && typeof instance.componentDidCatch !== 'function') continue;
      if (derived !== null && derived !== undefined) {
        instance.state = Object.assign({}, instance.state, derived);
      } else {
        instance.state = Object.assign({}, instance.state, { failed: true });
      }
      node.selfUpdate = true;
      node.dirty = true;
      if (dirtySet.indexOf(node) < 0) dirtySet.push(node);
      if (typeof instance.componentDidCatch === 'function') {
        try { instance.componentDidCatch(error, { componentStack: '' }); } catch (ignored) { /* 边界自己崩了：交给上层 */ }
      }
      return true;
    }
    return false;
  }

  function resolveElementType(fiber) {
    var element = fiber.element;
    var type = element.type;
    var meta = fiber.meta;
    // lazy 解析：**幂等**。_init 只在第一次真的调 factory，之后直接给已解析值。
    //
    // 注意不要把结果写回 fiber.meta = null：memo(lazy(...)) 这类元素下一次渲染
    // 仍会从元素重新算 meta，于是每次都要再走一遍 lazy 分支。只要 _init 幂等，
    // 重复走这条分支是安全的（审计 #53 的关键不是「清 meta」，而是身份判定）。
    while (meta && meta.kind === 'lazy') {
      var resolved = meta.type._init(fiber);
      // _init 在 factory 返回 thenable（动态 import）且还没 resolve 时返回 null。
      if (typeof resolved !== 'function') return { type: function LazyPending() { return null; }, meta: null };
      type = resolved;
      // 身份落定成**解析出的类型**（审计 #53）：同一位置的 <L/> 下次重渲染时，
      // 元素上的 lazy 对象仍是同一个包装，但它的 _payload 已 done，
      // typeKeyOf 会归约出同一个函数 —— 两边的身份键因此一致，fiber 被复用而不是重挂。
      fiber.typeKey = resolved;
      fiber.lazyResolved = true;
      meta = metaOf({ type: type });
      if (meta !== null && meta.kind === 'memo') {
        // memo(lazy(...))：继续往下拆，交给下面 memo 分支处理。
        return { type: type, meta: meta };
      }
    }
    return { type: type, meta: meta };
  }

  function classOf(type) {
    return typeof type === 'function' && type.prototype &&
           type.prototype.isReactComponent && typeof type.prototype.render === 'function';
  }

  // 渲染一个 fiber（挂载或更新）

  /// 处理 fiber 自身：执行组件 / 展开 fragment / 产出宿主节点，
  /// 并协调它的子元素。结束时 fiber.hosts 是它贡献的宿主节点数组。
  function processFiber(fiber) {
    var element = fiber.element;
    var kind = fiber.kind;

    if (kind === 'empty') {
      fiber.hosts = [];
      fiber.children = unmountChildren(fiber);
      return;
    }

    if (kind === 'text') {
      var value = typeof element === 'number' ? String(element) : element;
      fiber.hostNode = { type: '#text', props: { value: value }, children: [] };
      decorateHostNode(fiber.hostNode);
      fiber.hosts = [fiber.hostNode];
      fiber.children = unmountChildren(fiber);
      return;
    }

    if (kind === 'host') {
      fiber.hostNode = {
        type: fiber.typeKey,
        props: hostProps(element.props),
        children: [],
      };
      decorateHostNode(fiber.hostNode);
      var hostKids = reconcileChildren(fiber, childElements(element.props && element.props.children));
      fiber.hostNode.children = collectHosts(hostKids);
      fiber.hosts = [fiber.hostNode];
      applyRef(fiber);
      return;
    }

    if (kind === 'fragment') {
      var fragEls = childElements(element.props ? element.props.children : element.children);
      var fragKids = reconcileChildren(fiber, fragEls);
      fiber.hosts = collectHosts(fragKids);
      return;
    }

    if (kind === 'portal') {
      var portalKidsSrc = element.children !== undefined
        ? element.children
        : (element.props ? element.props.children : null);
      var portalEls = childElements(portalKidsSrc);
      var portalKids = reconcileChildren(fiber, portalEls);
      fiber.hostNode = {
        type: '#portal',
        props: { portal: true, container: element.container },
        children: collectHosts(portalKids),
      };
      decorateHostNode(fiber.hostNode);
      fiber.hosts = [fiber.hostNode];
      return;
    }

    var resolved = resolveElementType(fiber);
    var type = resolved.type;
    var meta = resolved.meta;

    if (meta && meta.kind === 'memo') {
      // 浅比较（或自定义 compare）：相等就复用上一次的子树，连 hooks 都不跑。
      var compare = meta.type.compare;
      var nextProps = element.props || {};
      // selfUpdate 为真表示这次重绘来自组件自己的 setState —— props 没变也必须
      // 重跑，否则 memo 组件永远无法响应内部状态（React 也是这个语义）。
      if (fiber.mounted && fiber.memoizedProps && !fiber.selfUpdate) {
        var equal = typeof compare === 'function'
          ? compare(fiber.memoizedProps, nextProps)
          : I.shallowEqual(fiber.memoizedProps, nextProps);
        if (equal) {
          fiber.memoizedProps = nextProps;
          fiber.selfUpdate = false;
          return;  // hosts / children 原样保留
        }
      }
      fiber.memoizedProps = nextProps;
      fiber.selfUpdate = false;
      type = meta.type.type;
      // memo(forwardRef(...)) / memo(lazy(...)) 这类组合：继续往下拆。
      meta = metaOf({ type: type });
      while (meta && meta.kind === 'memo') {
        type = meta.type.type;
        meta = metaOf({ type: type });
      }
    }

    if (meta && meta.kind === 'forwardRef') {
      var ref = element.props ? element.props.ref : null;
      var renderFn = meta.type.render;
      var output;
      try {
        output = callComponent(fiber, function (props) {
          return renderFn(props, props ? props.ref : undefined);
        }, element.props || {});
      } catch (error) {
        if (handleBoundary(error)) { fiber.hosts = []; fiber.children = unmountChildren(fiber); return; }
        throw error;
      }
      commitComponentOutput(fiber, output);
      // forwardRef 的 ref 指向它渲染出的宿主节点（第一个），与 React 的
      // "ref 落在宿主实例上"一致。没有宿主节点时退化成 null。
      attachComponentRef(fiber, ref);
      return;
    }

    if (meta && meta.kind === 'lazy') {

      var lazyType = meta.type._init(fiber);
      if (typeof lazyType !== 'function') return;  // 还在加载：先渲染空
      meta = metaOf({ type: lazyType });
      type = lazyType;
    }

    if (meta && meta.kind === 'provider') {
      fiber.providerContext = meta.type._context;
      fiber.providerValue = element.props ? element.props.value : undefined;
      var provKids = reconcileChildren(fiber, childElements(element.props && element.props.children));
      fiber.hosts = collectHosts(provKids);
      return;
    }

    if (meta && meta.kind === 'consumer') {
      var ctxValue = lookupContext(fiber, meta.type._context);
      var consumerOutput = typeof element.props.children === 'function'
        ? element.props.children(ctxValue)
        : element.props.children;
      commitComponentOutput(fiber, consumerOutput);
      return;
    }

    if (classOf(type)) {
      // 类组件与函数组件一样要兜住渲染期抛错（审计 #56）：SlotErrorBoundary
      // 本身可能就是类组件，它包裹的坏子树（也可能写成类）必须能被边界接管，
      // 而不是一路冒上去让整棵 root.render 白屏。
      try {
        renderClassComponent(fiber, type);
      } catch (error) {
        // 先记下「崩在哪条 fiber」：handleBoundary 从 lastFailedFiber 往上找边界，
        // 不记的话它拿到的是上一次（甚至 null）的失败点，边界永远接不住（审计 #56）。
        lastFailedFiber = fiber;
        noteRenderFailure(error, type);
        if (handleBoundary(error)) {
          fiber.hosts = [];
          fiber.children = unmountChildren(fiber);
          return;
        }
        throw error;
      }
      return;
    }

    var result;
    try {
      result = callComponent(fiber, type, element.props || {});
    } catch (error) {
      // 边界接管：把本 fiber 记为「没有产出」，由边界组件那棵子树重绘出来。
      if (handleBoundary(error)) {
        fiber.hosts = [];
        fiber.children = unmountChildren(fiber);
        return;
      }
      throw error;
    }
    commitComponentOutput(fiber, result);
  }

  function commitComponentOutput(fiber, output) {
    var kids = reconcileChildren(fiber, childElements(output));
    fiber.hosts = collectHosts(kids);
  }

  function lookupContext(fiber, context) {
    for (var node = fiber.parent; node != null; node = node.parent) {
      if (node.providerContext === context) return node.providerValue;
    }
    if (context._currentValue !== undefined) return context._currentValue;
    return context.defaultValue;
  }

  // -------------------------------------------------------------- 类组件

  /// 一次「已挂载过的类组件」重渲染要做的事，`renderClassComponent` 与内核展开
  /// 路径（expandResolve）共用：应用 setState 队列 -> 浅比较 / shouldComponentUpdate
  /// -> getDerivedStateFromProps -> componentWillUpdate -> render -> 记 pendingEffect。
  ///
  /// @param forceSkip 为真时调用方已决定不重渲染（Probe/PureComponent 的提前退出）。
  /// @returns false 表示本次跳过 render（宿主节点沿用上一次的）。
  function prepareClassUpdate(fiber, type, instance, props, isMounting) {
    var isPure = type.prototype.isPureReactComponent === true;
    var prevProps = instance.__lastProps !== undefined ? instance.__lastProps : instance.props;
    var prevState = instance.__lastState !== undefined ? instance.__lastState : instance.state;
    // 注意：instance.props 只在 render 之前才换成新值。
    //   * shouldComponentUpdate(nextProps, nextState) 里的 this.props/this.state 必须仍是上一轮
    //     的（React 语义）。早期实现先赋值再调用，于是 `sCU(np){ return np.v !== this.props.v }`
    //     恒为 false，组件永远不更新（审计 #52 的第二层缺陷）。
    //   * PureComponent 的浅比较读的也正是 this.props/this.state。

    // setState 队列
    var callbacks = [];
    if (fiber.classQueue.length > 0) {
      var queue = fiber.classQueue;
      fiber.classQueue = [];
      for (var i = 0; i < queue.length; i++) {
        var item = queue[i];
        if (item.partial != null) {
          var next = typeof item.partial === 'function'
            ? item.partial(instance.state, instance.props)
            : item.partial;
          if (next != null) {
            instance.state = Object.assign({}, instance.state, next);
          }
        }
        if (typeof item.callback === 'function') callbacks.push(item.callback);
      }
    }

    // ── 提前退出：PureComponent 的浅比较。
    //
    // selfUpdate 必须让路：setState 必然会改 state，浅比较本身就过不去；但如果
    // setState 的 partial 是 null（forceUpdate），state 没变，这时要靠 selfUpdate
    // 放行，否则 forceUpdate 会被吃掉。
    if (!isMounting && isPure && !fiber.selfUpdate &&
        instance.__lastProps !== undefined &&
        I.shallowEqual(prevProps, props) &&
        I.shallowEqual(prevState, instance.state)) {
      // 跳过 render，但 state/props 已经落定；回调仍按 React 的语义执行。
      if (callbacks.length > 0) {
        fiber.pendingEffects.push({ kind: 'class', instance: instance, callbacks: callbacks,
                                   prevProps: prevProps, prevState: prevState, skipped: true });
      }
      return false;
    }

    // ── shouldComponentUpdate（审计 #52）：之前完全没调用过，依赖 sCU 做优化/守卫的
    // 插件组件每次父更新都全量重绘，且 sCU 里的副作用（取消走位之类）不执行。
    if (!isMounting && typeof instance.shouldComponentUpdate === 'function') {
      var s = instance.shouldComponentUpdate(props, instance.state);
      if (s === false) {
        if (callbacks.length > 0) {
          fiber.pendingEffects.push({ kind: 'class', instance: instance, callbacks: callbacks,
                                     prevProps: prevProps, prevState: prevState, skipped: true });
        }
        return false;
      }
    }

    // ── getDerivedStateFromProps（审计 #55）：React 在**每次**渲染前都调用，
    // 不只是挂载。派生 state 落在 render 之前，或自身 state 更新之后。
    if (typeof type.getDerivedStateFromProps === 'function' && instance.state) {
      var derived = type.getDerivedStateFromProps(props, instance.state);
      if (derived != null && typeof derived === 'object') {
        instance.state = Object.assign({}, instance.state, derived);
      }
    }

    if (!isMounting) {
      if (typeof instance.UNSAFE_componentWillUpdate === 'function') instance.UNSAFE_componentWillUpdate(props, instance.state);
      if (typeof instance.componentWillUpdate === 'function') instance.componentWillUpdate(props, instance.state);
    }
    // 到这为止都是「更新前」的钩子（sCU / gDSFP / willUpdate）：this.props 必须是旧值。
    // render 之前才落定新 props。
    instance.props = props;

    // componentDidUpdate 要拿到**上一轮**的 props/state（审计 #51）：之前 __lastProps
    // 在 render 前就被覆盖成新值，回调里读到的是 (新, 新)。
    fiber.pendingEffects.push({
      kind: 'class',
      instance: instance,
      callbacks: callbacks,
      prevProps: prevProps,
      prevState: prevState,
      skipped: false,
      isMount: isMounting,
    });

    return true;
  }

  /// 提交阶段把「上一轮 props/state」落定（componentDidUpdate 已经拿到旧值）。
  function settleClassSnapshot(entry) {
    var instance = entry.instance;
    if (instance === null || instance === undefined) return;
    instance.__lastProps = instance.props;
    instance.__lastState = instance.state;
  }

  function renderClassComponent(fiber, type) {
    var props = fiber.element.props || {};
    var instance = fiber.instance;
    fiber.classType = type;
    var isMounting = instance === null;
    if (isMounting) {
      instance = new type(props);
      instance.props = props;
      instance.context = lookupContext(fiber, null);
      instance.__fiber = fiber;
      fiber.instance = instance;
      // 默认 state 是空对象，不是 null。
      //   早期写的是 instance.state == null ? {} : instance.state，但三元里判断成
      //   「== null 时给 null、否则给 {}」，于是没写 constructor 的组件 state 直接是 null：
      //   gDSFP 的对象守卫跳过、this.state.xxx 直接 TypeError（审计 #55 的一半）。
      if (instance.state === undefined || instance.state === null) instance.state = {};
    }
    // 更新前的钩子（sCU / gDSFP / willUpdate）与 setState 队列都在 prepareClassUpdate 里；
    // 它返回 false 表示本次跳过 render（Probe/Pure/sCU 提前退出）。
    var shouldRender = prepareClassUpdate(fiber, type, instance, props, isMounting);
    if (shouldRender) {
      var output = instance.render();
      commitComponentOutput(fiber, output);
    }
    if (isMounting) {
      if (typeof instance.UNSAFE_componentWillMount === 'function') instance.UNSAFE_componentWillMount();
      if (typeof instance.componentWillMount === 'function') instance.componentWillMount();
      // 挂载期的 willMount 里 push 的 setState 也要生效（React legacy 语义）。
      if (fiber.classQueue.length > 0) {
        var queue = fiber.classQueue;
        fiber.classQueue = [];
        for (var q = 0; q < queue.length; q++) {
          var partial = queue[q].partial;
          if (partial == null) continue;
          var nv = typeof partial === 'function' ? partial(instance.state, instance.props) : partial;
          if (nv != null) instance.state = Object.assign({}, instance.state, nv);
        }
      }
    }
  }

  function reconcileChildren(parent, elements) {
    var prev = parent.children || [];
    var used = [];
    var next = [];
    for (var j = 0; j < prev.length; j++) used.push(false);

    for (var i = 0; i < elements.length; i++) {
      var element = elements[i];
      if (element == null || typeof element === 'boolean') continue;
      var key = keyOf(element);
      var matchIndex = -1;
      if (key !== null) {
        for (var a = 0; a < prev.length; a++) {
          if (!used[a] && prev[a].key === key) { matchIndex = a; break; }
        }
      } else if (i < prev.length && !used[i] && prev[i].key === null) {
        matchIndex = i;
      }

      if (matchIndex >= 0) {
        used[matchIndex] = true;
        var old = prev[matchIndex];
        // 类型是否相同：**不能**先建一个 candidate 再比较 ——
        //
        // 早期实现是「新建 candidate -> sameType(old, candidate) -> 把状态拷到
        // candidate -> 用它当新 fiber」。那意味着父组件每更新一次，子组件就换一个
        // fiber 对象；而 hooks 槽里共享的 setState/useReducer dispatch 闭包着**第一次**
        // 那个 fiber（#50）。之后 dispatch 触发 markDirty(旧 fiber)，flush 重算的是一颗
        // 已经脱离树的 fiber，rebuildHosts(rootFiber) 遍历到的是新树 —— 宿主树纹丝不动，
        // 只能等父组件下一次重渲染才把值带出来。
        //
        // 现在改为**原地复用**：同一个对象，element / typeKey 就地更新，parent 链、
        // hooks、dispatch 闭包全部保持有效。
        var nextKey = matchTypeKey(element);
    
        if (old.typeKey === nextKey) {
          updateFiber(old, element);
          next.push(old);
          continue;
        }
        unmountFiber(old);
      }
      // 新建
      var created = createFiber(element, parent);
      mountFiber(created);
      next.push(created);
    }

    // 没被用到的旧 fiber：卸载（跑 cleanup）
    for (var b = 0; b < prev.length; b++) {
      if (!used[b]) unmountFiber(prev[b]);
    }
    parent.children = next;
    return next;
  }

  function mountFiber(fiber) {
    fiber.mounted = true;
    fiber.dirty = false;
    processFiber(fiber);
  }

  function updateFiber(fiber, element) {
    fiber.element = element;
    fiber.key = keyOf(element);
    fiber.typeKey = matchTypeKey(element);
    fiber.mounted = true;
    fiber.dirty = false;
    fiber.selfUpdate = false;  // 来自父级的 props 更新
    fiber.hookIndex = 0;
    // 复用同一条 fiber 后 dispatch 闭包自动仍然有效（schedulableFiber 会解析到它）；
    // 这里再显式重绑一次，覆盖「lazy 解析前建槽、解析后换了目标」的历史槽。
    rebindFiberDispatches(fiber);

    processFiber(fiber);

  }

  /// 让某条 fiber 的**所有** hook 槽都把 dispatch 重新绑到这条 fiber 上。
  ///
  /// react.js 的 dispatch 不再闭包 fiber，而是调用 I.scheduleUpdate(slot.fiber)，
  /// 槽里的 slot.fiber 由 useState/useReducer 每次渲染时刷新；这里只对被复用/被
  /// 边界重算的 fiber 做一次兜底重绑（例如 slot 是在另一条 fiber 上建立的）。
  function rebindFiberDispatches(fiber) {
    var hooks = fiber.hooks;
    if (hooks === null || hooks === undefined) return;
    for (var i = 0; i < hooks.length; i++) {
      var slot = hooks[i];
      if (slot !== null && typeof slot === 'object') slot.fiber = fiber;
    }
  }

  /// 取「当前真正挂在这棵树上的 fiber」。
  ///
  /// dispatch 可能被子组件在挂载时闭包住，而那条 fiber 后来被原地复用了（同一个
  /// 对象，所以通常它就是自己）；但 lazy / 错误边界重算等路径可能留下指向已卸载
  /// fiber 的槽，所以再沿 parent 链走到根、确认根仍是某个 activeRoot 的 fiber。
  /// 找不到就把 fiber 在它的（已失效的）树上重算一遍，至少保证状态值不丢。
  function schedulableFiber(fiber) {
    if (fiber === null || fiber === undefined) return null;
    var node = fiber;
    while (node.parent != null) node = node.parent;
    for (var i = 0; i < activeRoots.length; i++) {
      if (activeRoots[i].fiber === node) return fiber;
    }
    return fiber;  // expand 会话（无 root）或已卸载：按原 fiber 处理
  }


  function unmountChildren(fiber) {
    var kids = fiber.children || [];
    for (var i = 0; i < kids.length; i++) unmountFiber(kids[i]);
    fiber.children = [];
    return fiber.children;
  }

  function unmountFiber(fiber) {

    if (fiber == null) return;
    if (!fiber.mounted) return;
    // 先卸载子树（子组件的 cleanup 先跑，React 的顺序）
    for (var i = 0; i < fiber.children.length; i++) unmountFiber(fiber.children[i]);
    // 再跑本 fiber 的 effect cleanup（后建先清）
    for (var h = fiber.hooks.length - 1; h >= 0; h--) {
      var slot = fiber.hooks[h];
      if (slot && typeof slot.cleanup === 'function') {
        try { slot.cleanup(); } catch (err) { reportError(err); }
        slot.cleanup = undefined;
      }
    }
    fiber.pendingEffects = [];
    if (fiber.instance && typeof fiber.instance.componentWillUnmount === 'function') {
      try { fiber.instance.componentWillUnmount(); } catch (err) { reportError(err); }
    }
    if (fiber.ref) detachRef(fiber);
    fiber.mounted = false;
    fiber.hosts = [];
    fiber.children = [];
  }

  function reportError(err) {
    if (global.console && typeof global.console.error === 'function') {
      global.console.error('[react shim] effect threw:', err && err.message ? err.message : err);
    }
  }


  function collectHosts(fibers) {
    var out = [];
    for (var i = 0; i < fibers.length; i++) {
      var hosts = fibers[i].hosts || [];
      for (var j = 0; j < hosts.length; j++) out.push(hosts[j]);
    }
    return out;
  }

  /// 给宿主节点挂一组「DOM 形状」的只读方法（不可枚举，不参与 JSON/序列化）。
  ///
  /// 为什么需要：插件用 useRef 拿到宿主节点后会在 effect 里当 DOM 用 ——
  /// ui-sidebar 的 useModalLayer 读 ref.current.getAttribute('aria-controls') 并
  /// addEventListener，ui-commands 的 PopupSelectView 读 cardRef.current.querySelector。
  /// 宿主树是纯数据节点，没有这些方法，effect 就抛 "element.addEventListener is
  /// not a function"（渲染结果没错，但诊断里多一条假错误）。
  ///
  /// 只做「读到、调到、不抛」：查询恒空、事件只登记不派发。属性读回落到 props。
  function decorateHostNode(node) {
    if (node === null || node === undefined) return node;
    if (node.__dshDecorated === true) return node;
    var listeners = Object.create(null);
    function define(name, value) {
      Object.defineProperty(node, name, { value: value, enumerable: false, configurable: true, writable: true });
    }
    function readProp(name) {
      var props = node.props || {};
      if (Object.prototype.hasOwnProperty.call(props, name)) {
        var direct = props[name];
        return direct === undefined || direct === null ? null : String(direct);
      }
      if (name.length > 5 && name.slice(0, 5) === 'data-') {
        var camel = name.slice(5).replace(/-([a-z])/g, function (_m, c) { return c.toUpperCase(); });
        if (Object.prototype.hasOwnProperty.call(props, camel)) return String(props[camel]);
      }
      return null;
    }
    define('addEventListener', function (type, handler) {
      var key = String(type);
      if (listeners[key] === undefined) listeners[key] = [];
      listeners[key].push(handler);
    });
    define('removeEventListener', function (type, handler) {
      var list = listeners[String(type)];
      if (list === undefined) return;
      var at = list.indexOf(handler);
      if (at >= 0) list.splice(at, 1);
    });
    define('dispatchEvent', function () { return false; });
    define('getAttribute', readProp);
    define('hasAttribute', function (name) { return readProp(name) !== null; });
    define('setAttribute', function (name, value) {
      if (node.props === undefined) node.props = {};
      node.props[String(name)] = String(value);
    });
    define('removeAttribute', function (name) {
      if (node.props !== undefined) delete node.props[String(name)];
    });
    define('querySelector', function () { return null; });
    define('querySelectorAll', function () { return []; });
    define('getElementsByTagName', function () { return []; });
    define('closest', function () { return null; });
    define('contains', function () { return false; });
    define('focus', function () {});
    define('blur', function () {});
    define('click', function () {});
    define('scrollIntoView', function () {});
    define('getBoundingClientRect', function () {
      return { x: 0, y: 0, top: 0, left: 0, right: 0, bottom: 0, width: 0, height: 0 };
    });
    define('__dshDecorated', true);
    return node;
  }

  function hostProps(props) {
    var out = {};
    if (props == null) return out;
    for (var name in props) {
      if (!Object.prototype.hasOwnProperty.call(props, name)) continue;
      if (name === 'children' || name === 'key' || name === 'ref') continue;
      out[name] = props[name];
    }
    return out;
  }

  function applyRef(fiber) {
    var element = fiber.element;
    var ref = element.ref != null
      ? element.ref
      : (element.props ? element.props.ref : null);
    if (ref == null) return;
    fiber.ref = ref;
    // 宿主节点还没有真正的实例：给一个可赋值的占位对象（Dart 侧按 ref 里的
    // type 找控件；插件里 ref 主要用于读取 current 或挂事件，不依赖 DOM 方法）。
    var instance = fiber.hostNode;
    try {
      if (typeof ref === 'function') ref(instance);
      else ref.current = instance;
    } catch (err) {
      reportError(err);
    }
  }

  /// 组件级 ref（forwardRef）：挂到它产出的第一个宿主节点上。
  function attachComponentRef(fiber, ref) {
    if (ref == null) return;
    fiber.ref = ref;
    var instance = (fiber.hosts && fiber.hosts.length > 0) ? fiber.hosts[0] : null;
    try {
      if (typeof ref === 'function') ref(instance);
      else ref.current = instance;
    } catch (err) {
      reportError(err);
    }
  }

  function detachRef(fiber) {
    var ref = fiber.ref;
    if (ref == null) return;
    try {
      if (typeof ref === 'function') ref(null);
      else ref.current = null;
    } catch (err) {
      reportError(err);
    }
  }

  /// 后序遍历收集要跑 effect 的 fiber（子先于父，与 React 的提交顺序一致）。
  function commitTree(fiber, layoutQueue, passiveQueue) {
    for (var i = 0; i < fiber.children.length; i++) {
      commitTree(fiber.children[i], layoutQueue, passiveQueue);
    }
    if (!fiber.mounted) return;
    var effects = fiber.pendingEffects;
    for (var e = 0; e < effects.length; e++) {
      var entry = effects[e];
      if (entry.kind === 'class') {
        // 类生命周期放进 layout 队列，按后序执行。
        layoutQueue.push({ classEntry: entry });
      } else if (entry.layout) {
        layoutQueue.push(entry);
      } else {
        passiveQueue.push(entry);
      }
    }
    fiber.pendingEffects = [];
  }

  function runEffectEntry(entry) {
    var slot = entry.slot;
    if (typeof slot.cleanup === 'function') {
      try { slot.cleanup(); } catch (err) { reportError(err); }
      slot.cleanup = undefined;
    }
    if (typeof entry.create !== 'function') return;
    try {
      var cleanup = entry.create();
      slot.cleanup = typeof cleanup === 'function' ? cleanup : undefined;
    } catch (err) {
      reportError(err);
    }
  }

  function runClassEntry(entry) {
    var instance = entry.instance;
    if (!instance) return;
    var mounting = instance.__didMount !== true;
    if (mounting) {
      instance.__didMount = true;
      if (typeof instance.componentDidMount === 'function') {
        try { instance.componentDidMount(); } catch (err) { reportError(err); }
      }
      // 挂载完成即基线：PureComponent / sCU 下一次拿它当「上一轮」比较。
      // 不落定的话 __lastProps 永远是 undefined，浅比较的提前退出条件永远不成立，
      // 父组件每次重渲染都会把只改了无关 props 的纯组件整棵重跑。
      settleClassSnapshot(entry);
    } else if (entry.prevProps !== undefined || entry.prevState !== undefined) {
      // 更新：先给 componentDidUpdate 上一轮的 props/state（审计 #51 —— 早期实现传的
      // 是 render 时已经覆盖成新值的 __lastProps/__lastState），再把快照落定。
      if (typeof instance.componentDidUpdate === 'function') {
        try { instance.componentDidUpdate(entry.prevProps, entry.prevState); } catch (err) { reportError(err); }
      }
      settleClassSnapshot(entry);
    } else if (typeof instance.componentDidUpdate === 'function') {
      // 老式 entry（没有 prev 快照）：退回 __lastProps/__lastState。
      try { instance.componentDidUpdate(instance.__lastProps, instance.__lastState); } catch (err) { reportError(err); }
    }
    for (var i = 0; i < entry.callbacks.length; i++) {
      try { entry.callbacks[i].call(instance); } catch (err) { reportError(err); }
    }
  }

  function commitEffects(rootFiber) {
    var layoutQueue = [];
    var passiveQueue = [];
    commitTree(rootFiber, layoutQueue, passiveQueue);
    for (var i = 0; i < layoutQueue.length; i++) {
      if (layoutQueue[i].classEntry) runClassEntry(layoutQueue[i].classEntry);
      else runEffectEntry(layoutQueue[i]);
    }
    for (var j = 0; j < passiveQueue.length; j++) runEffectEntry(passiveQueue[j]);
  }


  var activeRoots = [];

  // -------------------------------------- 内核驱动的「就地展开」（嵌套组件）
  //
  // plugin/render 由 Dart 侧发起，内核（serialize.cc）拿到顶层组件返回的元素树后
  // 需要把其中的函数组件也展开成宿主节点，否则只会产出 {"type":"comp:fn:N"} 引用。
  // 展开必须发生在**协调器的 fiber 上下文**里：组件里的 useState/useEffect 走
  // react.js 的 requireFiber()，读的是 I.currentFiber；没有 fiber 就会报
  // "hook 在 fiber 外"（实测 GoalBar 就是这样）。
  //
  // 这里给内核三个入口（serialize.cc / render_rpc.cc 通过全局函数调用）：
  //   __dshExpandBegin(rootKey)                 开始一次渲染，复位「本次见过」标记
  //   __dshExpandComponent(type, props, path, parentPath)
  //                                             取（或建）path 对应的 fiber 并调用组件
  //   __dshExpandEnd()                          卸载本次没出现的 fiber、跑 effects
  //
  // fiber 按「根 + 路径」缓存：同一位置的组件跨渲染复用同一个 fiber，hooks 槽
  // （useState 当前值、useEffect 上次 deps、useRef 对象）因此能跨请求保留。
  var expandRoots = {};
  var activeExpandRoot = null;

  /// 内核用它判断「现在是不是在一个展开会话里」。
  /// 有会话才就地展开函数组件；没有（探针直接调 SerializeElement）就退回
  /// "comp:fn:N" 引用，保持旧行为。
  function expandActive() { return activeExpandRoot !== null; }

  function expandBegin(rootKey, pluginId) {
    var key = rootKey == null ? '' : String(rootKey);
    var root = expandRoots[key];
    if (root === undefined) {
      root = { key: key, fibers: {}, seen: {} };
      expandRoots[key] = root;
    }
    // 根组件的 pluginId：直接渲染导出组件时要按它找 slot 登记项补 inject 面。
    root.pluginId = typeof pluginId === 'string' ? pluginId : '';
    // 本轮的会话 id（根组件 props.sessionId）：重绘通知要带上它，客户端才能
    // 只重渲染那一会话的这个 slot，而不是把同插件的其它会话槽位一起刷。
    root.sessionId = '';
    // 进入渲染期：直到 __dshExpandEnd，setState 不再触发客户端重绘（循环保护）。
    //
    // 顶层渲染前先归零：上一次若在 begin 之后没走到 end（宿主中途异常退出），
    // 残留的计数会让后续所有 setState 都被当成「渲染期」而永不通知客户端。
    // 没有嵌套渲染（QuickJS 单线程 + 内核持 plugin_mu_ 串行），所以这是安全的。
    if (activeExpandRoot === null) renderDepth = 0;
    renderDepth += 1;
    // 上一次渲染如果没走到 end（宿主中途失败），残留的 seen 必须清掉，
    // 否则这些 fiber 永远不会被当作「本次见过」。
    root.seen = {};
    activeExpandRoot = root;
    return root;
  }

  /// 取（或建）某个路径上的 fiber。
  ///
  /// 同一路径换了组件类型：旧 fiber 先整棵卸载（跑 hooks cleanup），再建新的。
  /// 父 fiber 按 parentPath 接上，这样 useContext 能沿着 fiber 链找到 Provider。
  function expandFiberFor(root, path, type, parentPath) {
    var fiber = root.fibers[path];
    // 身份用原始 type 比较：memo(...) 的 typeKey 是内层函数，直接比 typeKey
    // 会让每次渲染都被当成「换了组件」而整棵重挂（hooks 状态被清空）。
    if (fiber !== undefined && fiber.expandType !== type) {
      unmountFiber(fiber);
      delete root.fibers[path];
      fiber = undefined;
    }
    if (fiber === undefined) {
      fiber = createFiber(
        { $$typeof: REACT_ELEMENT, type: type, key: null, props: null }, null);
      fiber.mounted = true;
      fiber.expandType = type;
      fiber.expandPath = path;
      // 归属：重绘通知靠它从 fiber 反查插件（见 notifyNeedsRender）。
      fiber.expandRoot = root;
      root.fibers[path] = fiber;
    }
    fiber.parent = parentPath === '' ? null : (root.fibers[parentPath] || null);
    root.seen[path] = true;
    return fiber;
  }

  /// 「不产生宿主节点、只摊平 children」的元素类型（Fragment 一族）。
  ///
  /// React.Fragment 是 Symbol（Symbol.for('react.fragment')）；serialize.cc 判定
  /// 「type 不是字符串」就交给这里展开，所以这里认不出就必须退化成 children
  /// 透传，否则整棵子树被 #error 打断（实测 conversation.session.header /
  /// ui-layout root / sidebar.settings 三个槽位就是这个报错）。
  /// 「<></>」简写走 jsx-runtime 的同一个 Fragment 符号，因此也落在这条路径上。
  /// 另外 serialize.cc 的 InstallElementShim 在没有 React shim 时会把
  /// React.Fragment 设成字符串 "#fragment"，这个标记也必须按同一语义处理。
  /// StrictMode / Profiler / Suspense 在原版也是纯透传（react.js 里是直通组件），
  /// 但它们的 Symbol 形态落到这里时必须同语义，不能退化成抛错。
  function isTransparentType(type) {
    return type === REACT_FRAGMENT || type === '#fragment' ||
           type === I.REACT_STRICT_MODE || type === I.REACT_PROFILER ||
           type === I.REACT_SUSPENSE;
  }

  /// 把一个 type 归纳成「可调用的函数 + 身份标识」，并处理 memo / forwardRef /
  /// lazy / 类组件 / Provider / Consumer / Fragment。认不出来的类型直接抛错——由内核把它
  /// 变成带原因的错误节点，绝不糊成一个空 fragment。
  function expandResolve(fiber, type, props) {
    // Fragment 一族：原版不产生任何宿主节点，只把 children 摊平给父层
    // （调用方把数组写回元素树，由 serializer 逐项递归）。
    if (isTransparentType(type)) {
      fiber.providerContext = null;
      fiber.providerValue = undefined;
      return {
        identity: type,
        call: function (p) { return p == null ? null : p.children; },
      };
    }
    if (typeof type === 'function') {
      if (classOf(type)) {
        var instance = fiber.instance;
        var mounting = instance === null;
        if (mounting) {
          instance = new type(props);
          instance.props = props;
          if (instance.state === undefined || instance.state === null) instance.state = {};
          instance.__fiber = fiber;
          fiber.instance = instance;
        }
        // 内核实际渲染走的就是这条路径（render_rpc.cc 的 ExpandSession），所以
        // 类生命周期必须在这里也和 processFiber 一致（审计 #57：早期只在首次挂载
        // 时 push pendingEffect，于是 expand 模式下 componentDidUpdate 一次都不跑）。
        //
        // 这里不直接 render：把「准备 + render」包成 call，由 expandComponent 在 fiber
        // 上下文（I.currentFiber）里执行 —— 类组件的 render 里也可能调用 hook。
        var didRender = false;
        return {
          identity: type,
          call: function () {
            if (didRender) return fiber.expandOutput;
            didRender = true;
            if (!expandClassPrepare(fiber, type, instance, props, mounting)) {
              return fiber.expandOutput;  // sCU/Pure 跳过：沿用上一次的宿主树
            }
            try {
              fiber.expandOutput = instance.render();
            } catch (error) {
              // 与 processFiber 同语义：先交给错误边界，边界不存在才往上抛。
              lastFailedFiber = fiber;
              noteRenderFailure(error, type);
              if (handleBoundary(error)) {
                fiber.expandOutput = null;
                return null;
              }
              throw error;
            }
            return fiber.expandOutput;
          },
        };
      }
      return { call: type, identity: type };
    }
    if (type !== null && typeof type === 'object') {
      if (type.$$typeof === REACT_MEMO) {
        return expandResolve(fiber, type.type, props);
      }
      if (type.$$typeof === REACT_FORWARD_REF) {
        return {
          identity: type,
          call: function (p) { return type.render(p, p ? p.ref : undefined); },
        };
      }
      if (type.$$typeof === REACT_LAZY) {
        var resolved = type._init(fiber);
        if (typeof resolved !== 'function') {
          return { identity: type, call: function () { return null; } };
        }
        return expandResolve(fiber, resolved, props);
      }
      if (type.$$typeof === REACT_PROVIDER) {
        fiber.providerContext = type._context;
        fiber.providerValue = props ? props.value : undefined;
        return {
          identity: type,
          call: function (p) { return p ? p.children : null; },
        };
      }
      if (type.$$typeof === REACT_CONTEXT) {
        var ctxValue = lookupContext(fiber, type._context);
        return {
          identity: type,
          call: function (p) {
            return p && typeof p.children === 'function' ? p.children(ctxValue) : (p ? p.children : null);
          },
        };
      }
    }
    throw new Error('不支持的元素类型：' + String(type));
  }

  // ------------------------------------------------- 直渲染的「站席 kit」补齐
  //
  // plugin/render 允许直接把一个导出组件当根（componentPath: "GoalDock"）。
  // 原版这个组件是从 slot 渲染的：框架在那一层铺了 inject 面（onEdit/onPause、
  // useGoalActivation…）与会话标准 kit（useProjection/useSession）。直接渲染
  // 没有人铺，组件第一句就 "not a function"。
  //
  // 这里按「插件登记表里同一个组件」找回它的 inject 工厂，把注入面补齐；
  // 只补 props 里没有的键，调用方显式传的一律优先。inject 抛错照原样抛出，
  // 由内核变成带组件名的错误节点，不糊成空树。
  function hasOwnProp(obj, name) {
    return Object.prototype.hasOwnProperty.call(obj, name);
  }

  function hookPropName(name) {
    return 'use' + String(name).charAt(0).toUpperCase() + String(name).slice(1);
  }

  function findSlotEntry(pluginId, type) {
    var registry = global.__dshCtxRegistry;
    if (registry === null || registry === undefined || typeof pluginId !== 'string') return null;
    var rec = registry[pluginId];
    if (rec === undefined || rec === null || !Array.isArray(rec.slots)) return null;
    for (var i = 0; i < rec.slots.length; i++) {
      if (rec.slots[i] !== null && rec.slots[i].component === type) return rec.slots[i];
    }
    return null;
  }

  /// expand 路径的类组件准备：与 processFiber 用**同一份** prepareClassUpdate。
  ///
  /// 拆成「准备（提前退出 / sCU / gDSFP / willUpdate / 记 pendingEffect）」+「render」，
  /// 因为 class render 也可能调用 hook，必须在 I.currentFiber 指向本 fiber 时执行。
  /// @returns true 表示本次需要 render（false 则沿用上一次的宿主树）。
  function expandClassPrepare(fiber, type, instance, props, mounting) {
    return prepareClassUpdate(fiber, type, instance, props, mounting) !== false;
  }

  /// 观测源 -> use<Name> 形式的 hook（选择器可选，与 slot-props.js 同语义）。
  function selectorHook(source) {
    return function (selector) {
      var React = global.__dshReact;
      var snapshot;
      if (React !== null && React !== undefined &&
          typeof React.useSyncExternalStore === 'function' &&
          source !== null && source !== undefined &&
          typeof source.subscribe === 'function') {
        snapshot = React.useSyncExternalStore(
          source.subscribe, source.getSnapshot, source.getSnapshot);
      } else {
        snapshot = source !== null && source !== undefined &&
                   typeof source.getSnapshot === 'function' ? source.getSnapshot() : undefined;
      }
      return typeof selector === 'function' ? selector(snapshot) : snapshot;
    };
  }

  /// 直渲染根组件时补齐 props；找不到登记项就原样返回。
  function expandDirectProps(pluginId, type, props) {
    var own = props !== null && typeof props === 'object' ? props : {};
    var entry = findSlotEntry(pluginId, type);
    var ctx = null;
    var data = global.__dshCtxData;
    if (data !== null && data !== undefined && data.contexts !== null &&
        data.contexts !== undefined) {
      ctx = data.contexts[pluginId] || null;
    }
    var sessionId = typeof own.sessionId === 'string' ? own.sessionId : '';
    var out = null;
    function ensureOut() {
      if (out !== null) return out;
      out = {};
      for (var name in own) {
        if (hasOwnProp(own, name)) out[name] = own[name];
      }
      return out;
    }
    // 1) 会话标准 kit：useProjection / useSession（真实投影，缺失时保持 undefined）。
    if (ctx !== null && ctx.sessions !== undefined && typeof ctx.sessions.binding === 'function' &&
        sessionId !== '') {
      var binding = ctx.sessions.binding(sessionId);
      if (binding !== undefined && binding !== null) {
        if (own.useProjection === undefined) {
          ensureOut().useProjection = function (key) {
            var face = binding.session.projections.faceOf(key);
            return face !== null && face !== undefined && typeof face.getSnapshot === 'function'
              ? face.getSnapshot() : undefined;
          };
        }
        if (own.useSession === undefined) {
          ensureOut().useSession = function (selector) {
            var snapshot = binding.session.getSnapshot();
            return typeof selector === 'function' ? selector(snapshot) : snapshot;
          };
        }
      }
    }
    if (entry === null || typeof entry.inject !== 'function') {
      return out === null ? own : out;
    }
    // 2) 注册项自己的 inject 面（原版在 slot 渲染层调用它）。
    var injected = entry.inject(sessionId);
    injected = injected === null || injected === undefined ? {} : injected;
    var hooks = injected.hooks;
    for (var key in injected) {
      if (!hasOwnProp(injected, key) || key === 'hooks') continue;
      if (own[key] === undefined) ensureOut()[key] = injected[key];
    }
    if (hooks !== null && typeof hooks === 'object') {
      for (var hookName in hooks) {
        if (!hasOwnProp(hooks, hookName)) continue;
        var propName = hookPropName(hookName);
        if (own[propName] === undefined) ensureOut()[propName] = selectorHook(hooks[hookName]);
      }
    }
    // 3) 文案：注册项声明了 locale 就用它的 t。
    if (own.t === undefined && ctx !== null && cntxHasLocale(ctx) && typeof entry.locale === 'string') {
      ensureOut().t = ctx.locale.bind(entry.locale);
    }
    return out === null ? own : out;
  }

  function cntxHasLocale(ctx) {
    return ctx.locale !== undefined && ctx.locale !== null &&
           typeof ctx.locale.bind === 'function';
  }

  function expandComponent(type, props, path, parentPath) {
    var root = activeExpandRoot;
    if (root === null) {
      throw new Error('__dshExpandComponent: 没有活跃的渲染根' +
                      '（内核没有调用 __dshExpandBegin）');
    }
    var ownProps = props == null ? {} : props;
    var fiberPath = String(path);
    var parentFiberPath = parentPath == null ? '' : String(parentPath);
    // 根组件（没有父组件）是 plugin/render 直接指定的导出组件：原版它由 slot
    // 渲染层铺 props，这里补上（只补缺的键）。
    if (parentFiberPath === '' && root.pluginId !== '') {
      ownProps = expandDirectProps(root.pluginId, type, ownProps);
    }
    // 根组件的 sessionId 是本轮重绘的定位信息（子组件不再覆盖）。
    if (parentFiberPath === '') {
      root.sessionId = ownProps !== null && typeof ownProps === 'object' &&
                       typeof ownProps.sessionId === 'string' ? ownProps.sessionId : '';
    }
    // 身份判定用 type 本身；resolve 之后再判等会让 memo 包装每次都被当成新类型。
    var fiber = expandFiberFor(root, fiberPath, type, parentFiberPath);
    var resolved = expandResolve(fiber, type, ownProps);
    var prev = I.currentFiber;
    I.currentFiber = fiber;
    fiber.hookIndex = 0;
    fiber.dirty = false;
    try {
      return resolved.call(ownProps);
    } finally {
      I.currentFiber = prev;
    }
  }

  /// 渲染收尾：卸载本次没出现的 fiber（跑 cleanup）、执行本次的 effects。
  function expandEnd() {
    // 渲染期结束（先减计数，收尾里的 cleanup/effect 可能又 setState）。
    if (renderDepth > 0) renderDepth -= 1;
    var root = activeExpandRoot;
    activeExpandRoot = null;
    if (root === null) return;
    for (var path in root.fibers) {
      if (root.seen[path] === true) continue;
      unmountFiber(root.fibers[path]);
      delete root.fibers[path];
    }
    // 子先于父：按路径长度倒序近似 React 的后序提交顺序。
    var order = [];
    for (var key in root.fibers) order.push(key);
    order.sort(function (a, b) {
      return b.length - a.length || (a < b ? 1 : a > b ? -1 : 0);
    });
    var layout = [];
    var passive = [];
    for (var i = 0; i < order.length; i++) {
      var fiber = root.fibers[order[i]];
      var effects = fiber.pendingEffects;
      fiber.pendingEffects = [];
      for (var e = 0; e < effects.length; e++) {
        if (effects[e].kind === 'class') layout.push({ classEntry: effects[e] });
        else if (effects[e].layout) layout.push(effects[e]);
        else passive.push(effects[e]);
      }
    }
    for (var l = 0; l < layout.length; l++) {
      if (layout[l].classEntry) runClassEntry(layout[l].classEntry);
      else runEffectEntry(layout[l]);
    }
    for (var q = 0; q < passive.length; q++) runEffectEntry(passive[q]);
  }

  function createRoot(container) {
    var rootFiber = createFiber(null, null);
    rootFiber.kind = 'root';
    rootFiber.typeKey = '#root';
    rootFiber.mounted = true;
    rootFiber.children = [];
    rootFiber.element = null;

    var root = {
      container: container === undefined ? null : container,
      fiber: rootFiber,
      hostTree: null,
      render: function (element) {
        rootFiber.element = element;
        var kids = reconcileChildren(rootFiber, childElements(element));
        rootFiber.children = kids;
        rebuildHosts(rootFiber);
        root.hostTree = buildHostTree(rootFiber);
        commitEffects(rootFiber);
        flushPendingUpdates();
        return root;
      },
      toHostTree: function () { return root.hostTree; },
      toJSON: function () { return root.hostTree; },
      flushSync: function () { flushSync(); return root; },
      unmount: function () {
        for (var i = 0; i < rootFiber.children.length; i++) unmountFiber(rootFiber.children[i]);
        rootFiber.children = [];
        root.hostTree = null;
        var at = activeRoots.indexOf(root);
        if (at >= 0) activeRoots.splice(at, 1);
      },
    };
    activeRoots.push(root);
    return root;
  }

  /// 把 root 的宿主节点整理成一棵树：
  ///   0 个 -> 空 fragment（组件返回 null 时宿主树仍可读，不是 undefined）
  ///   1 个 -> 那个节点
  ///   多个 -> 外面包一层 #fragment
  function buildHostTree(rootFiber) {
    var hosts = collectHosts(rootFiber.children);
    if (hosts.length === 0) return { type: '#fragment', props: {}, children: [] };
    if (hosts.length === 1) return hosts[0];
    return { type: '#fragment', props: {}, children: hosts };
  }

  /// 从 fiber 往下重算 hosts（重渲染之后调用）。
  function rebuildHosts(fiber) {
    for (var i = 0; i < fiber.children.length; i++) rebuildHosts(fiber.children[i]);
    if (fiber.kind === 'root') return;
    if (fiber.kind === 'host') {
      if (fiber.hostNode) fiber.hostNode.children = collectHosts(fiber.children);
      fiber.hosts = fiber.hostNode ? [fiber.hostNode] : [];
    } else if (fiber.kind === 'portal') {
      if (fiber.hostNode) fiber.hostNode.children = collectHosts(fiber.children);
      fiber.hosts = fiber.hostNode ? [fiber.hostNode] : [];
    } else if (fiber.kind === 'component' || fiber.kind === 'fragment' || fiber.kind === 'root') {
      fiber.hosts = collectHosts(fiber.children);
    }
  }


  var dirtySet = [];
  var flushScheduled = false;
  var flushing = false;

  /// 渲染深度（>0 表示「现在正在渲染/提交」）。
  ///
  /// 用途只有一个：**循环保护**。渲染期里的 setState 不许再触发客户端重绘 ——
  /// 否则「客户端重绘 -> 组件渲染 -> effect 里 setState -> 再通知客户端」会变成
  /// 一个 16ms 一圈的死循环，把 RPC 打满而界面永远停不下来。
  /// 渲染期的 setState 照旧进 hook 的更新队列（值不会丢），只是不推重绘；
  /// 下一次客户端驱动的 plugin/render 会把它算进新状态。
  var renderDepth = 0;

  function isRendering() { return renderDepth > 0; }

  /// 把「这个 fiber 所属的插件脏了」交给内核（event_bus 节流后推给客户端）。
  ///
  /// 归属：fiber 在 expandFiberFor 里被登记过 expandRoot，root.key 形如
  /// "<pluginId>|<componentPath>"（render_rpc.cc 的 ExpandSession 就是这么拼的），
  /// pluginId 由 expandBegin 单独传入，sessionId 由根组件的 props 记下。
  /// 拿不到能力（内核没装 __dshPluginNeedsRender）就静默 —— 重绘通道缺失不该
  /// 让 setState 本身报错。
  function notifyNeedsRender(fiber) {
    var root = fiber.expandRoot;
    if (root === undefined || root === null) return;
    var notify = global.__dshPluginNeedsRender;
    if (typeof notify !== 'function') return;
    var pluginId = typeof root.pluginId === 'string' ? root.pluginId : '';
    if (pluginId === '') return;
    var key = typeof root.key === 'string' ? root.key : '';
    var bar = key.indexOf('|');
    var componentPath = bar >= 0 ? key.slice(bar + 1) : '';
    var sessionId = typeof root.sessionId === 'string' ? root.sessionId : '';
    try {
      notify(pluginId, componentPath, sessionId);
    } catch (error) {
      if (global.console && typeof global.console.error === 'function') {
        global.console.error('[reconciler] needsRender 通知失败:', error);
      }
    }
  }
  // QuickJS 不会自己跑微任务：宿主必须每轮调用 JS_ExecutePendingJob，否则
  // Promise.then 里的 flush 永远不会发生。PluginHost 会 drain（见 host.cc），
  // 但任何忘了 drain 的载体都会让 setState "看起来没反应"——所以给显式开关：
  //   setSyncUpdates(true)  -> 每次 scheduleUpdate 立即同步 flush（无批量）
  // 默认 false：保持 React 的批量语义（同一轮里多次 setState 合并成一次渲染）。
  var syncUpdates = false;

  function markDirty(fiber) {
    fiber.dirty = true;
    // 内核展开会话里的 fiber 没有 root：它们的重绘由下一次 plugin/render
    // 重新求值（fiber 按路径复用，hooks 槽照旧保留）。排进 dirtySet 只会
    // 攒出没人消费的引用。
    //
    // 但它们**要通知客户端**：这就是「setState 之后界面自己刷新」的通路。
    // 通知只落在插件归属上（event_bus 按插件节流），不区分具体 fiber ——
    // 客户端一次重绘会把该插件的 slot 整块重新 plugin/render，所有 dirty
    // 的 fiber 都会在那一次里被重新求值。
    if (fiber.expandPath !== undefined) {
      if (!isRendering()) notifyNeedsRender(fiber);
      return;
    }
    if (dirtySet.indexOf(fiber) < 0) dirtySet.push(fiber);
    scheduleFlush();
  }

  function scheduleFlush() {
    if (flushScheduled || flushing) return;
    // 没有 Promise（或宿主明确要求同步）：就地 flush，保证状态一定生效。
    if (syncUpdates || typeof Promise !== 'function') {
      flushScheduled = true;
      try {
        flush();
      } finally {
        flushScheduled = false;
      }
      return;
    }
    flushScheduled = true;
    // 微任务批量：QuickJS 的 job 队列由宿主 drain（JS_ExecutePendingJob）。
    Promise.resolve().then(function () {
      flushScheduled = false;
      flush();
    });
  }

  /// 让宿主选择更新时机：
  ///   true  —— 每次 scheduleUpdate 立即同步 flush（没有 job drain 的载体用）；
  ///   false —— 微任务批量（默认，需要宿主 drain job 队列）。
  function setSyncUpdates(enabled) {
    var previous = syncUpdates;
    syncUpdates = enabled === true;
    return previous;  // 便于调用方在 finally 里还原
  }

  function hasDirtyAncestor(fiber, set) {
    for (var node = fiber.parent; node != null; node = node.parent) {
      if (set.indexOf(node) >= 0) return true;
    }
    return false;
  }

  function owningRoot(fiber) {
    var node = fiber;
    while (node.parent != null) node = node.parent;
    for (var i = 0; i < activeRoots.length; i++) {
      if (activeRoots[i].fiber === node) return activeRoots[i];
    }
    return null;
  }

  function flush() {
    if (flushing) return;
    flushing = true;
    try {
      var guard = 0;
      while (dirtySet.length > 0 && guard++ < 100) {
        var batch = dirtySet.slice();
        dirtySet.length = 0;
        var live = [];
        for (var i = 0; i < batch.length; i++) {
          if (batch[i].mounted) live.push(batch[i]);
        }
        for (var j = 0; j < live.length; j++) {
          var fiber = live[j];
          if (!fiber.mounted) continue;
          if (hasDirtyAncestor(fiber, live)) continue;
          var root = owningRoot(fiber);
          if (root === null) continue;
          fiber.hookIndex = 0;
          fiber.dirty = false;
          // 这是"自身状态变了"触发的重绘：memo/PureComponent 的提前退出要让路。
          fiber.selfUpdate = true;
          processFiber(fiber);
          fiber.selfUpdate = false;
          rebuildHosts(root.fiber);
          root.hostTree = buildHostTree(root.fiber);
          commitEffects(root.fiber);
        }
      }
    } finally {
      flushing = false;
    }
  }

  function flushSync() {
    flushScheduled = false;
    flush();
  }

  function flushPendingUpdates() {
    flushSync();
  }

  /// REACTDOM.render 的 legacy 形态（原版少数插件用它做 portal 之外的挂载）。
  function render(element, container) {
    var root = createRoot(container);
    root.render(element);
    return root;
  }

  // 把调度器挂进共享内核：react.js 的 setState 只需 I.scheduleUpdate(fiber)。
  I.scheduleUpdate = markDirty;
  I.flushAll = flushSync;

  var api = {
    createRoot: createRoot,
    render: render,
    flushSync: flushSync,
    flush: flush,
    markDirty: markDirty,
    setSyncUpdates: setSyncUpdates,
    unmountFiber: unmountFiber,
    reconcileChildren: reconcileChildren,
    // 内核（serialize.cc）驱动嵌套组件展开用的三个入口。
    expandBegin: expandBegin,
    expandComponent: expandComponent,
    expandEnd: expandEnd,
    __activeRoots: activeRoots,
  };

  // 内核走 C API（JS_Call）调这些全局函数：不依赖 loader 的模块表，
  // 插件装没装 react shim 都能用。
  global.__dshExpandBegin = expandBegin;
  global.__dshExpandActive = expandActive;
  global.__dshExpandComponent = expandComponent;
  global.__dshExpandEnd = expandEnd;

  if (typeof global.__dshRegister === 'function') {
    global.__dshRegister('reconciler', function (module) { module.exports = api; });
  }
  if (typeof module === 'object' && module !== null && module.exports) {
    module.exports = api;
  }
  global.__dshReconciler = api;
})(typeof globalThis !== 'undefined' ? globalThis : this);