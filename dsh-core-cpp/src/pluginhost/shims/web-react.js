// SPDX-License-Identifier: Apache-2.0
// src/pluginhost/shims/web-react.js —— @deepseek-ai/dsh-client-web-react 的替身。
//
// 原版 0.0.1-rc.1 的 lib/index.js 运行期导出（7 个，其余是类型）：
//   SessionProvider / SlotAssemblyError / SlotOwnershipError /
//   StaleAuthorizationError / bindSnapshotSelector / createSlotRenderer / useInvoke
//
// 实现状态：
// | 导出 | 状态 |
// |---|---|
// | bindSnapshotSelector | 实现：uSES + selector + 自定义相等（原版走 use-sync-external-store/shim） |
// | useInvoke | 真实现：并发计数、pending 外部 store、最新 fn 引用 |
// | SessionProvider | 实现（退化在数据源）：订阅 host.sessions.provideInfo，按 sessionId 重挂载 |
// | createSlotRenderer | 实现（退化在 kit 完整度）：root 出海口 + 递归 renderSlot + 四种分发 |
// | SlotAssemblyError | 真实现（同名 Error 子类；边界组件据它 fail-loud） |
// | SlotOwnershipError / StaleAuthorizationError | 从 ui-slots 再导出（与原版同一身份） |
//
// 与真实现的差异（退化清单）：
//   * 没有 useFlushSync 之类的 web 专属优化；没有 directDomUpdates。
//   * inject 面只支持 { hooks: {...} } 与普通 props；deferred slot-hook factories
//     （hookContext）按「调用即绑定」处理，不做 useMemo 缓存键。
//   * 错误边界只把崩溃条目渲染成 <div data-slot-error="key">（与原版同形）。
//   * 没有 locales 的 revision 哈希表；t 直接取 host.locale.bind(ns)（原版按
//     revision 换引用，这里每次渲染取一次，语义等价、只是少了 memo 优化）。
(function (global) {
  'use strict';

  var hasOwn = Object.prototype.hasOwnProperty;

  function runtimeOf() {
    if (typeof global.__dshRequire === 'function') return global.__dshRequire;
    if (typeof require === 'function') return require;
    return null;
  }

  function requireShim(name) {
    var runtime = runtimeOf();
    if (runtime === null) throw new Error('web-react shim: no module system is available');
    return runtime(name);
  }

  /// 取 react / jsx-runtime：优先已装的全局（QuickJS 里由 react.js 挂），
  /// 其次走模块注册表，最后退回同目录文件（Node 直测/单独 require 的场景）。
  function resolveRuntime(name, globalKey, sibling) {
    if (global[globalKey] !== undefined) return global[globalKey];
    try {
      var loaded = requireShim(name);
      if (loaded !== null && loaded !== undefined) return loaded;
    } catch (error) { /* 注册表里没有：继续往下退 */ }
    if (typeof require === 'function') return require(sibling);
    throw new Error('web-react shim: cannot resolve ' + name);
  }

  var React = resolveRuntime('react', '__dshReact', './react.js');
  var JSX = resolveRuntime('react/jsx-runtime', '__dshJsxRuntime', './jsx-runtime.js');
  var uiSlots = null;
  try { uiSlots = requireShim('@deepseek-ai/dsh-client-ui-slots'); } catch (error) { uiSlots = null; }

  var jsx = JSX.jsx;
  var jsxs = JSX.jsxs;
  var Fragment = JSX.Fragment;

  // ------------------------------------------------------------- 错误类

  function SlotAssemblyError(message) {
    this.name = 'SlotAssemblyError';
    this.message = message === undefined ? '' : String(message);
    var stack = new Error(this.message).stack;
    if (stack !== undefined) this.stack = stack;
  }
  SlotAssemblyError.prototype = Object.create(Error.prototype);
  SlotAssemblyError.prototype.constructor = SlotAssemblyError;

  var SlotOwnershipError = uiSlots !== null && typeof uiSlots.SlotOwnershipError === 'function'
    ? uiSlots.SlotOwnershipError
    : (function () {
      function E(message) {
        this.name = 'SlotOwnershipError';
        this.message = message === undefined ? '' : String(message);
      }
      E.prototype = Object.create(Error.prototype);
      E.prototype.constructor = E;
      return E;
    })();

  var StaleAuthorizationError = uiSlots !== null && typeof uiSlots.StaleAuthorizationError === 'function'
    ? uiSlots.StaleAuthorizationError
    : (function () {
      function E(message) {
        this.name = 'StaleAuthorizationError';
        this.message = message === undefined ? '' : String(message);
      }
      E.prototype = Object.create(Error.prototype);
      E.prototype.constructor = E;
      return E;
    })();

  // ------------------------------------------------ uSES 绑定（真实现）

  /// useSyncExternalStoreWithSelector 的等价实现。
  ///
  /// 原版直接用 use-sync-external-store 的 shim；本宿主只有 React 的
  /// useSyncExternalStore，所以在它之上补「选择器 + 自定义相等」两层：
  /// 订阅只随 store 变化触发重绘，选择器每渲染算一次，相等则沿用上次引用。
  function useSyncExternalStoreWithSelector(subscribe, getSnapshot, selector, isEqual) {
    var snapshot = React.useSyncExternalStore(subscribe, getSnapshot, getSnapshot);
    var ref = React.useRef(undefined);
    var hasValue = React.useRef(false);
    var selected = selector === undefined ? snapshot : selector(snapshot);
    if (!hasValue.current) {
      hasValue.current = true;
      ref.current = selected;
      return selected;
    }
    if (isEqual !== undefined && isEqual !== null) {
      if (isEqual(ref.current, selected)) return ref.current;
    } else if (Object.is(ref.current, selected)) {
      return ref.current;
    }
    ref.current = selected;
    return selected;
  }

  /// 把一个裸可观察源绑成选择器 hook（每个源只建一次 subscribe/getSnapshot 闭包）。
  function bindSnapshotSelector(w) {
    if (w === null || w === undefined) {
      throw new SlotAssemblyError('bindSnapshotSelector: source is required');
    }
    var target = w;
    var subscribe = function (fn) { return target.subscribe(fn); };
    var getSnapshot = function () { return target.getSnapshot(); };
    return function useSelector(selector, isEqual) {
      return useSyncExternalStoreWithSelector(subscribe, getSnapshot, selector, isEqual);
    };
  }

  /// 按源身份缓存绑定后的 hook（sources 是宿主拥有的单例）。
  var hookCache = new Map();
  function observableHook(source) {
    var hook = hookCache.get(source);
    if (hook === undefined) {
      hook = bindSnapshotSelector(source);
      hookCache.set(source, hook);
    }
    return hook;
  }

  var absentSource = {
    getSnapshot: function () { return undefined; },
    subscribe: function () { return function () {}; },
  };
  function maybeObservableHook(source) {
    return source === undefined ? observableHook(absentSource) : observableHook(source);
  }

  // ------------------------------------------------------- 上下文

  var HostContext = React.createContext(null);
  var BindingContext = React.createContext(null);

  function useHost() {
    var host = React.useContext(HostContext);
    if (!host) throw new SlotAssemblyError('slot machinery rendered outside the installed renderer tree');
    return host;
  }

  function useSessionMaybeProvideInfo() {
    var info = React.useContext(BindingContext);
    if (!info) throw new SlotAssemblyError('session-aware slot rendered outside the root binding provider');
    return info;
  }

  /// SessionProvider：跟随当前会话；无会话时渲染 empty()。
  function SessionProvider(props) {
    var host = useHost();
    var info = observableHook(host.sessions.provideInfo)(function (s) { return s; });
    if (info === undefined || info === null || info.sessionId === undefined) {
      if (typeof props.empty === 'function') return props.empty();
      return null;
    }
    if (typeof props.children !== 'function') return null;
    return jsx(BindingContext.Provider, {
      value: info,
      children: props.children(info.sessionId),
    }, info.sessionId);
  }

  /// SessionMaybeProvider：没有会话时也挂上 BindingContext（sessionId 为 undefined）。
  function SessionMaybeProvider(props) {
    var host = useHost();
    var info = observableHook(host.sessions.provideInfo)(function (s) { return s; });
    return jsx(BindingContext.Provider, { value: info, children: props.children });
  }

  // ------------------------------------------------------- 标准 kit

  var rootPropsCache = new Map();
  function rootStandardProps(host) {
    var cached = rootPropsCache.get(host);
    if (cached !== undefined) return cached;
    cached = {
      useSessions: observableHook(host.sessions.list),
      useWorkspaces: observableHook(host.workspaces.list),
    };
    rootPropsCache.set(host, cached);
    return cached;
  }

  /// 会话侧标准 kit：hooks 里每个源都绑成 use<Name>，props 原样铺开。
  function sessionStandardProps(host, info) {
    var standard = {};
    var rootProps = rootStandardProps(host);
    for (var name in rootProps) {
      if (hasOwn.call(rootProps, name)) standard[name] = rootProps[name];
    }
    var hooks = info !== undefined && info.hooks !== undefined ? info.hooks : {};
    for (var hookName in hooks) {
      if (!hasOwn.call(hooks, hookName)) continue;
      var useName = 'use' + hookName.charAt(0).toUpperCase() + hookName.slice(1);
      standard[useName] = maybeObservableHook(hooks[hookName]);
    }
    if (info !== undefined && info.props !== undefined) {
      for (var propName in info.props) {
        if (hasOwn.call(info.props, propName)) standard[propName] = info.props[propName];
      }
    }
    if (info !== undefined) standard.sessionId = info.sessionId;
    standard.useProjection = function useProjection(key, selector, eq) {
      var face = info !== undefined && info.projections !== undefined
        ? info.projections.faceOf(key) : absentSource;
      return observableHook(face)(selector === undefined ? function (v) { return v; } : selector, eq);
    };
    return standard;
  }

  /// 组装一个条目实际收到的 props（kit + inject + owner，owner 优先）。
  function entryProps(host, entry, ownerProps, info) {
    var kit = info === undefined ? rootStandardProps(host) : sessionStandardProps(host, info);
    var props = {};
    var name;
    for (name in kit) {
      if (hasOwn.call(kit, name)) props[name] = kit[name];
    }
    if (entry.locale !== undefined) {
      var face = host.locale;
      if (face === undefined) {
        throw new SlotAssemblyError('entry declares locale namespace "' + entry.locale +
          '" but no locale face is installed (locale plugin missing from the composition?)');
      }
      var bound = face.bind(entry.locale);
      props.t = function t(key, params) { return bound(key, params); };
    }
    var store = host.storeOf === undefined ? undefined
      : host.storeOf(entry, info === undefined ? undefined : info.sessionId);
    if (store !== undefined) {
      props.useStore = observableHook(store);
      props.actions = store.actions;
    }
    if (entry.children !== undefined) {
      props.renderSlot = function renderSlot(key, owner, opts) {
        if (!host.isLive(entry)) {
          throw new StaleAuthorizationError("renderSlot('" + key + "') from a disposed registration");
        }
        var declared = entry.children[key];
        if (declared === undefined) {
          throw new SlotOwnershipError("slot '" + key + "' is not declared by this entry's children");
        }
        if (declared.kind === 'chain') {
          throw new SlotOwnershipError("slot '" + key + "' is declared 'chain' — use renderSlotChain");
        }
        return jsx(SlotOutlet, { slotKey: key, ownerProps: owner, opts: opts });
      };
      var hasChain = false;
      var hasSessionChild = false;
      for (var childKey in entry.children) {
        if (!hasOwn.call(entry.children, childKey)) continue;
        if (entry.children[childKey].kind === 'chain') hasChain = true;
        if (entry.children[childKey].scope === 'session') hasSessionChild = true;
      }
      if (hasChain) {
        props.renderSlotChain = function renderSlotChain(key, owner, opts) {
          if (!host.isLive(entry)) {
            throw new StaleAuthorizationError("renderSlotChain('" + key + "') from a disposed registration");
          }
          var declared = entry.children[key];
          if (declared === undefined) {
            throw new SlotOwnershipError("slot '" + key + "' is not declared by this entry's children");
          }
          if (declared.kind !== 'chain') {
            throw new SlotOwnershipError("slot '" + key + "' is declared '" + declared.kind +
              "', not 'chain' — use renderSlot");
          }
          return jsx(SlotOutlet, { slotKey: key, ownerProps: owner, opts: opts });
        };
      }
      if (hasSessionChild) props.SessionProvider = SessionProvider;
    }
    var injected = typeof entry.inject === 'function'
      ? entry.inject(info === undefined ? undefined : info.sessionId, props.actions)
      : undefined;
    if (injected !== null && injected !== undefined && typeof injected === 'object') {
      var sources = injected.hooks;
      for (var injectedName in injected) {
        if (!hasOwn.call(injected, injectedName) || injectedName === 'hooks') continue;
        props[injectedName] = injected[injectedName];
      }
      if (sources !== undefined) {
        for (var hookBase in sources) {
          if (!hasOwn.call(sources, hookBase)) continue;
          props['use' + hookBase.charAt(0).toUpperCase() + hookBase.slice(1)] =
            observableHook(sources[hookBase]);
        }
      }
    }
    if (ownerProps !== null && ownerProps !== undefined) {
      for (var ownerName in ownerProps) {
        if (hasOwn.call(ownerProps, ownerName)) props[ownerName] = ownerProps[ownerName];
      }
    }
    return props;
  }

  // ------------------------------------------------------- 错误边界

  /// 单条目隔离：一个注册者崩了不能带崩兄弟；装配错误必须 fail-loud 重抛。
  function SlotErrorBoundary(props) {
    React.Component.call(this, props);
    this.state = { failed: false };
  }
  SlotErrorBoundary.prototype = Object.create(React.Component.prototype);
  SlotErrorBoundary.prototype.constructor = SlotErrorBoundary;
  SlotErrorBoundary.getDerivedStateFromError = function getDerivedStateFromError(error) {
    if (error instanceof SlotAssemblyError) throw error;
    return { failed: true };
  };
  SlotErrorBoundary.prototype.componentDidCatch = function componentDidCatch(error) {
    if (global.console && typeof global.console.error === 'function') {
      global.console.error("slot entry crashed in '" + this.props.slotKey + "':", error);
    }
  };
  SlotErrorBoundary.prototype.render = function render() {
    if (this.state.failed) return jsx('div', { 'data-slot-error': this.props.slotKey });
    return this.props.children;
  };

  // ------------------------------------------------------- 槽位出海口

  var entryKeys = new Map();
  var nextEntryKey = 0;
  function stableEntryKey(entry) {
    var key = entryKeys.get(entry);
    if (key === undefined) {
      key = 'e' + nextEntryKey;
      nextEntryKey += 1;
      entryKeys.set(entry, key);
    }
    return key;
  }

  /// 渲染单个条目（session 作用域在无会话时不渲染）。
  function RenderEntry(props) {
    var host = useHost();
    var info = useSessionMaybeProvideInfo();
    var entry = props.entry;
    var spec = props.spec;
    var scope = spec === undefined || spec === null ? 'root' : spec.scope;
    if (scope === 'session' && (info === undefined || info.sessionId === undefined)) return null;
    var allProps = entryProps(host, entry, props.ownerProps, scope === 'root' ? undefined : info);
    var component = entry.component;
    if (typeof component === 'function') return jsx(component, allProps);
    if (component !== null && component !== undefined && typeof component.render === 'function') {
      return jsx(component, allProps);
    }
    return null;
  }

  /// 槽位出海口：订阅版本、按 spec.kind 分发（single / keyed / chain / list）。
  function SlotOutlet(props) {
    var host = useHost();
    var slotKey = props.slotKey;
    var opts = props.opts;
    React.useSyncExternalStore(
      function (fn) { return host.subscribe(slotKey, fn); },
      function () { return host.getVersion(slotKey); });
    var spec = host.specOf(slotKey);
    if (spec === undefined || spec === null) {
      return opts !== undefined && opts.fallback !== undefined ? opts.fallback : null;
    }
    var entries = host.entriesOf(slotKey) || [];
    var ownerProps = props.ownerProps;

    function fallback() {
      return opts !== undefined && opts.fallback !== undefined ? opts.fallback : null;
    }
    function guarded(entry, entrySpec, owner) {
      return jsx(SlotErrorBoundary, {
        slotKey: slotKey,
        children: jsx(RenderEntry, {
          entry: entry,
          spec: entrySpec,
          ownerProps: owner === undefined ? ownerProps : owner,
        }),
      }, stableEntryKey(entry));
    }

    if (spec.kind === 'single') {
      var single = entries[0];
      if (single === undefined) return fallback();
      return guarded(single, spec);
    }
    if (spec.kind === 'keyed') {
      var wanted = opts !== undefined ? opts.entryKey : undefined;
      var keyed;
      for (var k = 0; k < entries.length; k++) {
        if (entries[k].options !== undefined && entries[k].options.key === wanted) {
          keyed = entries[k];
          break;
        }
      }
      if (keyed === undefined) return fallback();
      return guarded(keyed, spec);
    }
    if (spec.kind === 'chain') {
      var elected = null;
      var matchedProps;
      for (var c = 0; c < entries.length; c++) {
        var entry = entries[c];
        var matched;
        try {
          matched = typeof entry.select === 'function' ? entry.select(ownerProps) : null;
        } catch (error) {
          if (global.console && typeof global.console.error === 'function') {
            global.console.error("chain selector crashed in '" + slotKey + "', treating as declined:", error);
          }
          continue;
        }
        if (matched !== null && matched !== undefined) {
          elected = entry;
          matchedProps = {};
          if (ownerProps !== null && ownerProps !== undefined) {
            for (var pn in ownerProps) {
              if (hasOwn.call(ownerProps, pn)) matchedProps[pn] = ownerProps[pn];
            }
          }
          matchedProps.matched = matched;
          break;
        }
      }
      if (opts !== undefined && opts.overlay === true) {
        return jsxs(Fragment, { children: [
          jsx('div', {
            'data-chain-overlay-fallback': slotKey,
            style: { display: elected === null ? 'contents' : 'none' },
            children: opts.fallback !== undefined ? opts.fallback : null,
          }),
          elected === null ? null : guarded(elected, spec, matchedProps),
        ] });
      }
      if (elected === null) return fallback();
      return guarded(elected, spec, matchedProps);
    }
    // list
    var list = entries.slice();
    list.sort(function (a, b) {
      var ao = a.options !== undefined && a.options.order !== undefined ? a.options.order : 0;
      var bo = b.options !== undefined && b.options.order !== undefined ? b.options.order : 0;
      return ao - bo;
    });
    if (opts !== undefined && opts.only !== undefined) {
      var only = opts.only;
      list = list.filter(function (item) {
        return item.options !== undefined && item.options.id === only;
      });
    }
    if (list.length === 0) return fallback();
    return jsx(Fragment, {
      children: list.map(function (item) {
        return guarded(item, spec);
      }),
    });
  }

  /// root 出海口：外壳唯一的 ctx 级渲染入口。
  function RootOutlet(props) {
    var host = useHost();
    React.useSyncExternalStore(
      function (fn) { return host.subscribe('root', fn); },
      function () { return host.getVersion('root'); });
    var entries = host.entriesOf('root') || [];
    if (entries.length === 0) {
      throw new SlotAssemblyError("renderSlot('root') before any 'root' registration (boot order)");
    }
    return jsx(SlotErrorBoundary, {
      slotKey: 'root',
      children: jsx(RenderEntry, {
        entry: entries[0],
        spec: host.specOf('root'),
        ownerProps: props.ownerProps,
      }),
    }, stableEntryKey(entries[0]));
  }

  /// 构建外壳装进 runtime SlotsService 的渲染器。
  function createSlotRenderer() {
    return {
      renderRoot: function renderRoot(host, ownerProps) {
        return jsx(HostContext.Provider, {
          value: host,
          children: jsx(SessionMaybeProvider, {
            children: jsx(RootOutlet, { ownerProps: ownerProps }),
          }),
        });
      },
    };
  }

  // ------------------------------------------------------------- useInvoke

  /// useInvoke(fn)：把异步动作包成稳定的 invoke 回调 + pending 标志。
  ///
  /// pending 走 useSyncExternalStore 读外部 cell（渲染体保持无副作用），
  /// 并发调用计数：最后一个 in-flight 结算前 pending 恒 true。
  function useInvoke(fn) {
    var ref = React.useRef(null);
    if (ref.current === null) ref.current = createCell(fn);
    var cell = ref.current;
    cell.fn = fn;
    var pending = React.useSyncExternalStore(cell.subscribe, cell.getPending);
    return [cell.invoke, pending];
  }

  function createCell(fn) {
    var cell = {
      inflight: 0,
      listeners: [],
      fn: fn,
      invoke: null,
      subscribe: null,
      getPending: null,
    };
    cell.invoke = function invoke() {
      bump(cell, 1);
      var result;
      try {
        result = cell.fn();
      } catch (error) {
        bump(cell, -1);
        throw error;
      }
      Promise.resolve(result).catch(function (error) {
        if (global.console && typeof global.console.error === 'function') {
          global.console.error('useInvoke action failed:', error);
        }
      }).then(function () {
        bump(cell, -1);
      });
    };
    cell.subscribe = function subscribe(listener) {
      cell.listeners.push(listener);
      return function () {
        var at = cell.listeners.indexOf(listener);
        if (at >= 0) cell.listeners.splice(at, 1);
      };
    };
    cell.getPending = function getPending() { return cell.inflight > 0; };
    return cell;
  }

  function bump(cell, delta) {
    var wasPending = cell.inflight > 0;
    cell.inflight += delta;
    var isPending = cell.inflight > 0;
    if (wasPending !== isPending) {
      var listeners = cell.listeners.slice();
      for (var i = 0; i < listeners.length; i++) listeners[i]();
    }
  }

  var api = {
    SessionProvider: SessionProvider,
    SlotAssemblyError: SlotAssemblyError,
    SlotOwnershipError: SlotOwnershipError,
    StaleAuthorizationError: StaleAuthorizationError,
    bindSnapshotSelector: bindSnapshotSelector,
    createSlotRenderer: createSlotRenderer,
    useInvoke: useInvoke,
    // 原版内部使用、但宿主/测试有时会读的几个（非原版导出名，集中在这里便于辨识）
    __internal: {
      useHost: useHost,
      SlotOutlet: SlotOutlet,
      observableHook: observableHook,
      HostContext: HostContext,
      BindingContext: BindingContext,
    },
  };

  if (typeof global.__dshRegister === 'function') {
    global.__dshRegister('@deepseek-ai/dsh-client-web-react', function (module) { module.exports = api; });
    global.__dshRegister('@deepseek-ai/dsh-client-web-react/client', function (module) { module.exports = api; });
  }
  global.__dshWebReact = api;
  if (typeof module === 'object' && module !== null && module.exports) module.exports = api;
})(typeof globalThis !== 'undefined' ? globalThis : this);
