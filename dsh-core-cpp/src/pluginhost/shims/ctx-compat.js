// SPDX-License-Identifier: Apache-2.0
// src/pluginhost/shims/ctx-compat.js —— 把最小 ctx（log/endpoint/settings/on）
// 扩展成原版插件期望的 cordis 形态。
//
// 为什么需要它：原版客户端插件都是 cordis 插件，apply(ctx) 里会调
//   ctx.effect / ctx.slots.inject / ctx.slots.register / ctx.locale.register /
//   ctx.uiConversation.events.register / ctx.sessions.binding / ctx.remote.*
// 而 C++ 注入的 ctx 只有四个方法（context.cc）。冻结插件代码是硬约束，
// 所以适配只能加在这一层：由宿主编译期把本文件装进 context，运行期在
// apply 之前调用 __dshExtendContext(ctx, pluginId) 补齐缺的成员。
//
// 语义边界（明确的退化，不是假装实现）：
//   * effect(fn)：立即执行并登记 disposer；不做 cordis 的依赖重排。
//   * slots.register：只登记（name/key/id/order/parent 等元数据）+ 记下组件，
//     不做 SlotMap 声明校验（原版在加载期校验，这里宿主没有声明图）。
//   * slots.inject(name, fn)：立即调用一次 fn（返回值当作 disposer），
//     因为本宿主没有「稍后声明」的时序。
//   * locale.register：存字典；t() 取当前语言（缺省 zh）。
//   * sessions/remote：提供结构等价的最小对象，真实数据由宿主后续接线；
//     取不到时返回 undefined，让插件自己走它的兜底分支。
(function (global) {
  'use strict';

  var hasOwn = Object.prototype.hasOwnProperty;

  function listPush(map, key, item) {
    if (map[key] === undefined) map[key] = [];
    map[key].push(item);
  }

  /// 登记表：pluginId -> 各类注册项（诊断/宿主读取用）。
  var registry = global.__dshCtxRegistry || (global.__dshCtxRegistry = {});

  function ensure(id) {
    if (registry[id] === undefined) {
      registry[id] = {
        effects: [],
        slots: [],
        slotInjects: [],
        locales: {},
        localeListeners: [],
        slotListeners: {},
        conversationEvents: [],
        conversationViews: [],
        userTextRules: [],
        dispose: [],
      };
    }
    return registry[id];
  }

  /// 通知某个槽位的订阅者（原版 subscribe(key, fn) 的语义：登记变化时回调）。
  ///
  /// 同步通知：宿主没有微任务批量队列，而插件（ui-sidebar 同步 panels 快照）
  /// 期望「登记后立刻能读到」。回调异常隔离，一个订阅者崩不掉注册流程。
  function notifySlot(rec, name) {
    if (typeof name !== 'string') return;
    var list = rec.slotListeners[name];
    if (list === undefined || list.length === 0) return;
    var snapshot = list.slice();
    for (var i = 0; i < snapshot.length; i++) {
      try { snapshot[i](); } catch (error) {
        if (global.console && typeof global.console.error === 'function') {
          global.console.error('[slots] subscriber failed for "' + name + '":',
            error && error.message ? error.message : error);
        }
      }
    }
  }

  /// 判断一个值是不是可以渲染的组件类型。
  ///
  /// 原版注册的「组件」有三种形态，全都合法：
  ///   1) 函数组件 / 类组件；
  ///   2) React.memo(...) 的产物（{ $$typeof: REACT_MEMO, type }）；
  ///   3) React.forwardRef(...) 的产物（{ $$typeof, render }）。
  /// 只认 typeof === 'function' 会把 2、3 判成「没有组件」，宿主于是渲染空白 ——
  /// 本目录下载的 ui-chat / ui-conversation 里绝大多数节点视图都是 memo(...)。
  function isRenderableComponent(value) {
    if (typeof value === 'function') return true;
    if (value === null || typeof value !== 'object') return false;
    if (value.$$typeof === undefined) return false;
    return true;
  }

  /// 注册项的 slug：`__dshSlots.<slug>` 的后半段。
  ///
  /// 规则必须与 ctx-data.js 的 slugOf 完全一致（id 优先，其次 key，最后 name；
  /// 非 [A-Za-z0-9_] 一律换成下划线）——Dart 侧按同一规则做兜底推导，两侧算出
  /// 不同的路径就等于渲染空白。
  function slotSlug(spec) {
    var raw = spec && (spec.id || spec.key || spec.name);
    if (raw === undefined || raw === null || raw === '') raw = 'slot';
    return String(raw).replace(/[^A-Za-z0-9_]/g, '_');
  }

  /// 造一个最小可用的 slots 门面。
  ///
  /// registerFactory 走**同一个** register 入口（见下面的 register）：
  /// 以前它新建一个门面再调 register，于是 ctx-data 对 ctx.slots.register 的
  /// 包装被绕开，工厂定义永远不发布 `__dshSlots.<slug>` 组件。
  function makeSlots(id) {
    var rec = ensure(id);
    var api = {
      /// @param spec - 注册项声明（name/key/id/order/locale/inject…）。
      /// @param Component - 组件（函数 / memo / forwardRef 产物）。
      /// @param meta - 宿主内部的可选元数据：{factory, componentPath}。
      ///        由 ctx-data 的包装与 registerFactory 传入，插件不会自己给。
      /// @returns disposer。
      register: function (spec, Component, meta) {
        var renderable = isRenderableComponent(Component);
        // 组件路径是**确定性**的：ctx-data.js 发布包装组件时用的是同一条
        // slug 规则（见 slotSlug），所以这里可以先算出来。是否真的发布了
        // 由 ctx-data 在包装后回填 published（无数据桥时就是 false）。
        var componentPath = '__dshSlots.' + slotSlug(spec);
        var entry = {
          name: spec && spec.name,
          key: spec && spec.key,
          id: spec && spec.id,
          order: spec && spec.order,
          priority: spec && spec.priority,
          locale: spec && spec.locale,
          hasComponent: renderable,
          component: renderable ? Component : null,
          // 宿主与探针用：这个注册项对应的 __dshSlots.<x> 路径、它是不是
          // registerFactory 的工厂定义、包装组件是否真的发布了。
          componentPath: renderable ? componentPath : undefined,
          factory: meta !== undefined && meta !== null && meta.factory === true,
          published: false,
          // 原版 StoredEntry 的 options 视图：插件（ui-sidebar 的 panels 同步、
          // ui-conversation 的 actions 探针）直接按 `entriesOfSlot(k).map(({options}) => ...)`
          // 读这些字段。以前只留扁平副本，插件拿到 undefined，槽位列表恒空。
          options: {
            key: spec && spec.key,
            id: spec && spec.id,
            order: spec && spec.order,
            priority: spec && spec.priority,
            label: spec && spec.label,
          },
          // 原版 inject 是**渲染期**才调用的工厂（拿 sessionId 产出 props）。
          // 以前在这里丢掉，宿主侧就没有任何入口能拿到它，带 inject 的注册项
          // 只能渲染成「缺 props 崩溃」——ui-goal 的 GoalDock 就是这种。
          inject: spec && typeof spec.inject === 'function' ? spec.inject : undefined,
          children: spec && spec.children,
          select: spec && spec.select,
          store: spec && spec.store,
        };
        rec.slots.push(entry);
        notifySlot(rec, entry.name);
        return function () {
          var at = rec.slots.indexOf(entry);
          if (at < 0) return;
          rec.slots.splice(at, 1);
          notifySlot(rec, entry.name);
        };
      },
      inject: function (name, fn) {
        var entry = { name: name, ran: false, ok: false, error: null };
        rec.slotInjects.push(entry);
        // 没有声明时序：立即尝试。抛错不阻断 apply（原版是等声明后才跑）。
        //
        // 回调可能返回 generator（原版契约：`function* () { yield register(...) }`，
        // 用来原子地装多条贡献）。ui-sidebar 的 `sidebar` 主注册就是这种形态 ——
        // 以前只把它当 disposer 丢掉，于是整块侧栏从来没注册过。这里把 yield 出来的
        // disposer 全收集起来，返回一个合成 disposer。
        try {
          var produced = typeof fn === 'function' ? fn() : undefined;
          var disposer = produced;
          if (produced !== null && typeof produced === 'object' &&
              typeof produced.next === 'function') {
            var collected = [];
            var step = produced.next();
            while (step !== null && typeof step === 'object' && step.done !== true) {
              if (typeof step.value === 'function') collected.push(step.value);
              step = produced.next();
            }
            disposer = function () {
              for (var i = collected.length - 1; i >= 0; i--) {
                try { collected[i](); } catch (error) { /* 逐条隔离 */ }
              }
            };
          }
          entry.ran = true;
          entry.ok = true;
          if (typeof disposer === 'function') rec.dispose.push(disposer);
          return disposer;
        } catch (error) {
          entry.ran = true;
          entry.error = error && error.message ? error.message : String(error);
          return function () {};
        }
      },
      /// registerFactory(spec, Component)：工厂定义，走**同一个** register 入口。
      ///
      /// 以前这里 `return makeSlots(id).register(spec, Component)` —— 新建一个门面
      /// 再登记，于是 ctx-data 对 ctx.slots.register 的包装被绕开：工厂定义永远
      /// 不发布 `__dshSlots.<slug>` 包装组件，plugin/slots 里 hasComponent=true
      /// 但 plugin/render 一律「找不到组件」。
      ///
      /// 现在直接调**本门面的** register（api.register），包装器就能看到这次调用。
      /// 它比 register 多带一条 meta.factory=true：宿主据此知道这条登记项来自工厂
      /// 定义（__dshSlotSpecs 里的 factory 标记和 componentPath 都靠它）。
      /// 注意 spec 的语义完全不变：name/key/id/order/locale 原样透传，所以
      /// slug 与以前 ctx-data 包装 register 时算出来的完全一致，编号不变。
      registerFactory: function (spec, Component) {
        return api.register(spec, Component, { factory: true });
      },
      // ---- 原版 SlotMap 运行时的其余成员 ----
      // 全部是「读得到、调用不抛」的退化：本宿主按登记元数据渲染，
      // 不走插件自带的槽位运行时（ui-renderer 会 install 自己的渲染器）。
      install: function (renderer) {
        rec.slotRenderer = renderer === undefined ? null : true;
        return function () { rec.slotRenderer = null; };
      },
      installScope: function () { return function () {}; },
      provideRoot: function (name, value) {
        if (rec.slotRoots === undefined) rec.slotRoots = {};
        rec.slotRoots[name] = value;
        return function () {};
      },
      enter: function (name) { return null; },
      exit: function () {},
      renderSlot: function () { return null; },
      bindStoreScope: function () { return function () {}; },
      /// subscribe(key, fn)：某槽位登记变化时回调，返回 disposer。
      ///
      /// 原版是微任务批量通知；宿主不做批处理（没有 job 队列保证），同步通知。
      /// 只按 key 订阅，不区分 slot/工厂 —— 插件侧用的都是槽位名。
      subscribe: function (key, fn) {
        if (typeof key !== 'string' || typeof fn !== 'function') return function () {};
        if (rec.slotListeners[key] === undefined) rec.slotListeners[key] = [];
        var list = rec.slotListeners[key];
        list.push(fn);
        return function () {
          var at = list.indexOf(fn);
          if (at >= 0) list.splice(at, 1);
        };
      },
      getVersion: function (key) {
        if (typeof key === 'string') return rec.slots.filter(function (s) { return s.name === key; }).length;
        return rec.slots.length;
      },
      entries: function (key) {
        if (typeof key === 'string') {
          return rec.slots.filter(function (s) { return s.name === key; });
        }
        return rec.slots.slice();
      },
      /// entriesOfSlot(key)：原版 SlotRegistry 的成员，插件直接调它做
      /// 「某槽位有哪些登记项」的判断（ui-sidebar 的 panels 列表、ui-conversation
      /// 的 action 探针）。缺了就是 "entriesOfSlot is not a function"。
      entriesOfSlot: function (key) {
        if (typeof key !== 'string') return [];
        return rec.slots.filter(function (s) { return s.name === key; });
      },
      /// specOf(key)：登记项声明的 spec（kind/scope 等）。宿主不维护声明图，
      /// 从已登记条目里推断不出 spec，返回 undefined 让调用方走兜底分支。
      specOf: function () { return undefined; },
      /// __dshMarkPublished(spec, published)：内部钩子，ctx-data.js 在发布
      /// （或确认发布不了）`__dshSlots.<slug>` 包装组件后回填状态。
      /// 从后往前找第一条 matching 且还没标记过的登记项 —— 登记顺序就是调用顺序，
      /// 同一次 register 刚 push 的条目一定是最后一条匹配。
      __dshMarkPublished: function (spec, published) {
        var path = '__dshSlots.' + slotSlug(spec);
        for (var i = rec.slots.length - 1; i >= 0; i--) {
          var candidate = rec.slots[i];
          if (candidate.componentPath !== path) continue;
          if (candidate.__dshPublishMarked === true) continue;
          candidate.published = published === true;
          candidate.__dshPublishMarked = true;
          return;
        }
      },
    };
    return api;
  }

  /// 造一个最小 locale 门面：register(ns, dict)、bind(ns) -> t、t(ns, key)。
  ///
  /// bind() 是插件高频用法（apply 一开始就 `const t = ctx.locale.bind(NS)`），
  /// 缺了它 apply 会直接 TypeError。返回的 t 在字典缺失时回退成 key 本身 ——
  /// 与原版「缺词条显示 key」的行为一致，不会渲染成 undefined。
  function makeLocale(id) {
    var rec = ensure(id);
    function translateFrom(ns, key, params) {
      var table = rec.locales[ns];
      var text;
      if (table !== undefined && table !== null) {
        if (typeof table === 'string') text = undefined;
        else if (table[key] !== undefined) text = table[key];
      }
      if (text === undefined) {
        // 原版字典结构是 {zh:{...}, en:{...}}；没 bind 的 ns 直接查当前语言。
        var dicts = table;
        var lang = rec.language || 'zh';
        if (dicts !== undefined && dicts !== null && dicts[lang] !== undefined &&
            dicts[lang][key] !== undefined) {
          text = dicts[lang][key];
        }
      }
      if (text === undefined) return key;
      if (typeof text === 'function') return text(params || {});
      if (params !== undefined && text !== null && typeof text === 'object') return text;
      var out = String(text);
      // 参数插值：原版字典用 {name} 占位（todo.progress.done = '{done} 已完成'），
      // 直接返回原文会让界面显示未替换的花括号（真机实测：todo 条的进度行）。
      if (params !== undefined && params !== null && typeof params === 'object') {
        for (var paramName in params) {
          if (!Object.prototype.hasOwnProperty.call(params, paramName)) continue;
          out = out.split('{' + paramName + '}').join(String(params[paramName]));
        }
      }
      return out;
    }
    /// 通知语言面订阅者（原版 LocaleFace.subscribe 的语义：切换语言或登记字典
    /// 都会回调 —— 晚到的字典也要已经渲染出来的槽位重取文案）。
    function notifyLocale() {
      rec.localeRevision = (rec.localeRevision || 0) + 1;
      var list = rec.localeListeners;
      if (list === undefined || list.length === 0) return;
      var snapshot = list.slice();
      for (var i = 0; i < snapshot.length; i++) {
        try { snapshot[i](); } catch (error) {
          if (global.console && typeof global.console.error === 'function') {
            global.console.error('[locale] subscriber failed:',
              error && error.message ? error.message : error);
          }
        }
      }
    }
    var api = {
      register: function (ns, dictionaries) {
        rec.locales[ns] = dictionaries || {};
        notifyLocale();
        return function () { delete rec.locales[ns]; notifyLocale(); };
      },
      /// bind(ns) -> (key, params) => string
      bind: function (ns) {
        return function (key, params) { return translateFrom(ns, key, params); };
      },
      /// t(ns, key, params)：宿主侧没有引号约定的直读。
      t: function (ns, key, params) { return translateFrom(ns, key, params); },
      /// getSnapshot()/subscribe(fn)：原版 LocaleFace 是裸观测源（uSES 兼容）。
      /// ui-sidebar 在 apply 里直接 ctx.locale.subscribe(syncPanels)，缺了就是
      /// "ctx.locale.subscribe is not a function"，整个 apply 直接失败。
      getSnapshot: function () {
        rec.localeSnapshot = {
          active: { id: rec.language || 'zh' },
          locales: [],
          revision: rec.localeRevision || 0,
        };
        return rec.localeSnapshot;
      },
      subscribe: function (fn) {
        if (typeof fn !== 'function') return function () {};
        rec.localeListeners.push(fn);
        return function () {
          var at = rec.localeListeners.indexOf(fn);
          if (at >= 0) rec.localeListeners.splice(at, 1);
        };
      },
      getLocale: function () { return api.getSnapshot(); },
      language: function () { return rec.language || 'zh'; },
      setLanguage: function (lang) { rec.language = lang; notifyLocale(); },
      setLocale: function (lang) { rec.language = lang; notifyLocale(); },
    };
    return api;
  }

  /// 造一个最小 sessions 门面。
  ///
  /// 覆盖原版插件实际用到的成员（binding/list/open/provide/scope/fork/using）：
  /// 宿主没有会话对象图，所以取「值是空的安全容器、动作是空操作」的退化：
  ///   * list/provide 返回空数组/空对象，插件遍历得到 0 项而不是抛错；
  ///   * open/scope/fork 返回 undefined —— 原版对 undefined 有自己的兜底分支。
  function makeSessions(ownerCtx) {
    // 会话作用域句柄缓存：scope(sessionId) 必须身份稳定（sessionOf 与插件的
    // 身份比较都依赖同一个对象），并且带 get/set/bail —— 插件的会话作用域
    // 消费者（QueueDock 的 inject）第一句就是 actx.get('conversation')。
    var scopes = {};
    function makeScopeHandle(sessionId) {
      function serviceTable() {
        if (ownerCtx === null || ownerCtx === undefined) return undefined;
        return ownerCtx.__dshServices;
      }
      return {
        sessionId: sessionId,
        effect: function (fn) {
          var disposer = typeof fn === 'function' ? fn() : undefined;
          return function () { if (typeof disposer === 'function') disposer(); };
        },
        get: function (name) {
          var table = serviceTable();
          return table === undefined ? undefined : table[name];
        },
        set: function (name, value) {
          var table = serviceTable();
          if (table !== undefined) table[name] = value;
          return value;
        },
        bail: function () { return false; },
        /// on(name, handler) -> disposer：会话作用域事件登记。
        ///
        /// 退化门面里没有事件源（数据桥缺失时 ui-conversation 就是走这条路），
        /// 但**登记动作本身必须可用**：输入 shell 在 binding.ctx.effect 里一次登记
        /// 四条 slash/input-*，缺 on 会让整个 conversation.composer.bar 的 inject
        /// 抛 TypeError（真机表现为一条红条而不是输入框）。登记只留痕，不投递。
        on: function (name, handler) {
          if (!Array.isArray(ownerCtx.__dshScopedEvents)) {
            if (ownerCtx === null || typeof ownerCtx !== 'object') return function () {};
            ownerCtx.__dshScopedEvents = [];
          }
          var record = { name: name, handler: handler };
          ownerCtx.__dshScopedEvents.push(record);
          return function () {
            var at = ownerCtx.__dshScopedEvents.indexOf(record);
            if (at >= 0) ownerCtx.__dshScopedEvents.splice(at, 1);
          };
        },
      };
    }
    var emptySnapshot = { current: undefined, items: [], order: [] };
    var listStore = {
      getSnapshot: function () { return emptySnapshot; },
      subscribe: function () { return function () {}; },
    };
    /// 退化 binding：没有数据桥时也要给一个**形状完整**的会话面。
    ///
    /// 原版的 inject 工厂在渲染期读 binding.session.projections.faceOf(key)，
    /// 并做 `sessions.binding(id)!==binding` 的身份比较。返回 undefined 会让
    /// 组件在第一句就 "cannot read property 'projections' of undefined"；
    /// 给一个「一切为空、订阅空转」的稳定对象，组件就能渲染出骨架。
    var bindings = {};
    function emptySource(value) {
      return {
        getSnapshot: function () { return value; },
        subscribe: function () { return function () {}; },
      };
    }
    function emptyProjection() { return emptySource(undefined); }
    function makeBinding(sessionId) {
      if (bindings[sessionId] !== undefined) return bindings[sessionId];
      var binding = {
        sessionId: sessionId,
        session: {
          sessionId: sessionId,
          getSnapshot: (function () {
            var snap = {
              sessionId: sessionId,
              running: false,
              blank: true,
              openState: 'open',
              openError: null,
              removed: false,
              pendingSubmissions: [],
            };
            return function () { return snap; };
          })(),
          subscribe: function () { return function () {}; },
          projections: { faceOf: emptyProjection },
          prompt: function () { return Promise.resolve({ ok: false, error: { code: 'unavailable', message: 'host compat: sessions are not wired' } }); },
          cancel: function () { return Promise.resolve({ ok: false, error: { code: 'unavailable', message: 'host compat: sessions are not wired' } }); },
        },
        eventSource: emptySource({ events: [], cursor: 0 }),
        // 会话作用域 ctx：原版 binding.ctx（effect/get/bail）。ui-commands 的
        // popupFor 里要 binding.ctx.effect(...)，给 null 就是
        // "Cannot read properties of null (reading 'effect')"。
        ctx: {
          effect: function (fn) {
            var disposer = typeof fn === 'function' ? fn() : undefined;
            return function () { if (typeof disposer === 'function') disposer(); };
          },
          get: function () { return undefined; },
          set: function (name, value) { return value; },
          bail: function () { return false; },
          /// on(name, handler) -> disposer：会话作用域事件登记（只留痕，不投递）。
          /// binding.ctx 是 ui-conversation 输入 shell 唯一拿得到的 actx，缺 on 会
          /// 让 conversation.composer.bar 的 inject 直接抛 TypeError。
          on: function (name, handler) {
            var record = { name: name, handler: handler };
            if (!Array.isArray(binding.__events)) binding.__events = [];
            binding.__events.push(record);
            return function () {
              var at = binding.__events.indexOf(record);
              if (at >= 0) binding.__events.splice(at, 1);
            };
          },
        },
      };
      bindings[sessionId] = binding;
      return binding;
    }
    return {
      /// list 是**快照源**（原版 ui-session 直接 this.sessions.list.getSnapshot()），
      /// 不是函数 —— 早期写成函数，插件会在 apply 里报
      /// "this.sessions.list.getSnapshot is not a function"。
      list: listStore,
      binding: function (sessionId) {
        if (typeof sessionId !== 'string' || sessionId.length === 0) return undefined;
        return makeBinding(sessionId);
      },
      using: function (sessionId, options, fn) {
        if (typeof fn === 'function') {
          var reference = {
            binding: makeBinding(sessionId),
            sessionId: sessionId,
            options: options,
            ready: Promise.resolve(undefined),
            release: function () {},
          };
          try { return Promise.resolve(fn(reference)); } catch (error) { return Promise.reject(error); }
        }
        return Promise.resolve(undefined);
      },
      getSnapshot: function () { return { running: false }; },
      subscribe: function () { return function () {}; },
      provide: function () { return {}; },
      open: function () { return undefined; },
      sessionOf: function (scope) {
        if (scope === null || scope === undefined) return undefined;
        var id = typeof scope === 'string' ? scope : scope.sessionId;
        if (typeof id !== 'string' || id.length === 0) return undefined;
        return makeBinding(id).session;
      },
      /// scope(sessionId)：会话作用域 ctx 句柄。
      ///
      /// 必须带 get/set/bail/effect：插件的会话作用域消费者第一句就是
      /// actx.get('conversation')（ui-conversation 的 QueueDock inject），
      /// 只回 {sessionId} 会抛 TypeError。get 落到本插件 ctx 的服务表。
      /// 句柄按 sessionId 缓存，身份稳定（sessionOf / 插件身份比较依赖它）。
      scope: function (sessionId) {
        if (typeof sessionId !== 'string' || sessionId.length === 0) return undefined;
        if (scopes[sessionId] === undefined) {
          scopes[sessionId] = makeScopeHandle(sessionId);
        }
        return scopes[sessionId];
      },
      /// scopeOf(scope)：原版签名是 scopeOf(agentCtx) —— 从作用域 ctx 上读会话
      /// 标签，根 ctx 上是 undefined。会话作用域句柄自己就带 sessionId，
      /// 也接受裸 id（宿主内部调用用得上）。
      scopeOf: function (scope) {
        if (scope === null || scope === undefined) return undefined;
        var id = typeof scope === 'string' ? scope : scope.sessionId;
        return typeof id === 'string' && id.length > 0 ? id : undefined;
      },
      fork: function () { return undefined; },
    };
  }

  /// 造一个最小 workspaces 门面（items/openPath/phase/connectWorkspace）。
  function makeWorkspaces() {
    return {
      items: function () { return []; },
      phase: function () { return 'ready'; },
      openPath: function () { return undefined; },
      connectWorkspace: function () { return Promise.resolve(undefined); },
      subscribe: function () { return function () {}; },
    };
  }

  /// 造一个最小 layout 门面（openDetails/closeDetails/toggleSidebar/selectPanel）。
  ///
  /// ui-sidebar 在 injectProps 里把它们当回调下发给组件（点击时调用）。宿主没有
  /// 布局引擎，所以是空操作 —— 但必须存在：组件在**渲染**里只读它们、事件里才调，
  /// 缺了就是 apply 阶段的 "ctx.layout.toggleSidebar is not a function"。
  function makeLayout() {
    return {
      openDetails: function () {},
      closeDetails: function () {},
      toggleSidebar: function () {},
      selectPanel: function () {},
      subscribe: function () { return function () {}; },
    };
  }

  /// 造一个最小 shortcuts 门面。
  ///
  /// ui-sidebar 把 `ctx.shortcuts.catalog` 作为 hooks 源下发（useShortcuts），
  /// 组件用 useShortcuts(rows => ...) 读快捷键标签。宿主没有键位注册表，
  /// 所以 catalog 是一个恒空、身份稳定的观测源 —— uSES 每次渲染重新订阅是同
  /// 一个 subscribe 函数，不会因为身份变化而抖动。
  function makeShortcuts() {
    var empty = [];
    var catalog = {
      getSnapshot: function () { return empty; },
      subscribe: function () { return function () {}; },
    };
    return {
      catalog: catalog,
      register: function () { return function () {}; },
      subscribe: function () { return function () {}; },
    };
  }

  /// 造一个最小 conversation 门面。
  ///
  /// 原版 ui-conversation 的 apply 会读 ctx.conversation 的十几个成员
  /// （chat/composer/input/hero/details/send/session/view…）。这里只保证
  /// 「读得到、调用不抛」：取成员返回空对象/空操作，宿主接线后自然被真实实现
  /// 覆盖。刻意不实现任何业务语义（发送/取消会话不是这一层的事）。
  function makeConversation(id) {
    var rec = ensure(id);
    function noop() {}
    function emptyObject() { return {}; }
    function emptyList() { return []; }
    return {
      chat: emptyObject,
      composer: emptyObject,
      input: emptyObject,
      hero: emptyObject,
      details: emptyObject,
      view: emptyObject,
      session: function () { return undefined; },
      send: function () { return Promise.resolve(undefined); },
      sendSession: function () { return Promise.resolve(undefined); },
      cancel: function () { return Promise.resolve(undefined); },
      createDraftImages: function () { return Promise.resolve([]); },
      draftImages: emptyList,
      releaseDraftImage: noop,
      releaseDraftImages: noop,
      releaseSessionImages: noop,
      resolveImage: function () { return undefined; },
      updateQueue: noop,
      subscribe: function () { return function () {}; },
    };
  }

  /// 造一个最小 uiSession 门面（registerPendingInteraction 等）。
  ///
  /// 原版 ui-approval 在 apply 里调 registerPendingInteraction(() => 0)，拿回一个
  /// 选择器函数。宿主没有审批队列，所以选择器恒返回 null（「当前没有待审批」），
  /// 这正是插件在空闲状态下的期望值。
  function makeUiSession(id) {
    var rec = ensure(id);
    if (rec.pendingInteractionSelectors === undefined) rec.pendingInteractionSelectors = [];
    return {
      registerPendingInteraction: function (selector) {
        rec.pendingInteractionSelectors.push(selector);
        return function () { return null; };
      },
      registerComposerAction: function (action) {
        rec.userTextRules.push({ id: action && action.id });
        return function () {};
      },
      /// provide({hooks, resolve})：ui-chat 声明「本插件向会话视图提供 chat hook」。
      /// 本宿主不渲染会话，所以只登记声明；resolve 仍可被诊断读回。
      provide: function (spec) {
        if (rec.uiSessionProvides === undefined) rec.uiSessionProvides = [];
        rec.uiSessionProvides.push({ hooks: spec && spec.hooks });
        return function () {};
      },
      subscribe: function () { return function () {}; },
    };
  }

  /// 造一个最小 theme 门面（ui-layout 的 ThemePresenter 要 getTheme()）。
  ///
  /// 返回的是宿主侧最保守的快照：system 主题、无自定义 token。原版
  /// ThemePresenter.apply(snapshot) 会按它写 documentElement 的属性 —— 无头 DOM
  /// 只是把值记下来，不影响渲染。
  function makeTheme() {
    var snapshot = {
      active: { id: 'system', colorScheme: 'light', tokens: {} },
      available: [],
    };
    return {
      getTheme: function () { return snapshot; },
      applyTheme: function () { return snapshot; },
      subscribe: function () { return function () {}; },
    };
  }

  /// 造一个最小 connection 门面：api 的每个成员都是「异步空结果」的桩。
  ///
  /// 原版插件的用法基本是 `const x = ctx.get("connection").api.skills` 然后
  /// `await x.list(...)`。桩返回 {result:{ok:false,error:{code:'unavailable'}}}，
  /// 插件自己的失败分支会把这一项显示成不可用（而不是崩在 apply 里）。
  function makeConnection() {
    function serviceStub(name) {
      return new Proxy({}, {
        get: function (target, key) {
          if (typeof key !== 'string') return undefined;
          if (key === '__dshStub') return name;
          return function () {
            return Promise.resolve({
              result: {
                ok: false,
                error: { code: 'unavailable', message: 'host compat: ' + name + '.' + key + ' is not wired' },
              },
            });
          };
        },
      });
    }
    return {
      api: new Proxy({}, {
        get: function (target, key) {
          if (typeof key !== 'string') return undefined;
          if (key === 'then') return undefined;
          return serviceStub('api.' + key);
        },
      }),
      isLoopback: false,
      start: function () { return function () {}; },
      subscribe: function () { return function () {}; },
    };
  }

  /// 造一个「只登记」的注册表门面：register/registerFallback 都只记录并返回 disposer。
  ///
  /// 用于 ctx.conversationEvents / ctx.conversationViews —— 原版这两个服务是
  /// ui-conversation 一类插件在 apply 里第一时间注册 Definition 的入口，缺了
  /// 就是 TypeError: cannot read property 'register' of undefined。
  /// 本宿主不渲染会话节点，所以登记项只用于诊断（__dshCtxReport 里能看到数量）。
  function makeRegistry(id, bucket) {
    var rec = ensure(id);
    if (rec[bucket] === undefined) rec[bucket] = [];
    function register(definition) {
      var entry = { kind: definition !== null && definition !== undefined ? definition.kind : undefined };
      rec[bucket].push(entry);
      return function () {
        var at = rec[bucket].indexOf(entry);
        if (at >= 0) rec[bucket].splice(at, 1);
      };
    }
    return {
      // 标记「这是兜底替身」：真实服务（ctx.plugin(ServiceClass)）挂上来时应该覆盖它。
      __dshCompatStub: true,
      register: register,
      registerFallback: register,
      entries: function () { return rec[bucket].slice(); },
      subscribe: function () { return function () {}; },
    };
  }

  /// 造一个真 logger：把 debug/info/warn/error 转发到内核日志。
  ///
  /// 为什么必须有：本轮矩阵里 6 个插件全部把 ctx.logger 判定成 "stub" —— 它以前
  /// 只是 REGISTRY_SERVICES 里那张「只登记」的空桩表的一项，所以
  ///   ctx.logger.info(...) / ctx.logger.warn(error)
  /// 要么在空对象上取不到方法（dsh-session-firstpaint 直接 `ctx.logger.warn(...)`
  /// 不带 ?.，于是 "ctx.logger.warn is not a function"），要么日志全部丢进空桩。
  ///
  /// 转发目标：ctx.log（C++ ContextBinder::Log，见 context.cc）。它把消息打成
  /// "[<pluginId>] <msg>" 并进 PluginHost::Log 的环形缓冲，诊断端点读得到。
  /// 为什么不用 console：console 是 loader.js 里那个吞掉输出的空桩，
  /// 走它等于把插件的运行日志丢掉，而这正是「logger(stub)」要修的问题本身。
  ///
  /// 支持的调用形态（全部来自真实插件源码）：
  ///   * logger.info('msg %s', x)  —— printf 风格占位（lceda / thinking-guard 在用）
  ///   * logger.warn(new Error(...)) —— 直接传 Error（live-tps 在用）
  ///   * logger.child(bindings)      —— cordis 的子 logger；这里退化为「加前缀」
  function formatLogArgs(args) {
    var parts = [];
    for (var i = 0; i < args.length; i++) parts.push(args[i]);
    if (parts.length === 0) return '';
    var head = parts[0];
    if (head instanceof Error) {
      head = (head.stack !== undefined && head.stack !== null && head.stack !== '')
        ? String(head.stack) : String(head);
      return head + (parts.length > 1 ? ' ' + restText(parts, 1) : '');
    }
    var template = String(head);
    if (parts.length === 1) return template;
    var at = 1;
    var out = template.replace(/%[sdifjoO%]/g, function (token) {
      if (token === '%%') return '%';
      if (at >= parts.length) return token;
      var value = parts[at++];
      if (token === '%s') return String(value);
      if (token === '%d' || token === '%i') {
        var number = Number(value);
        return isFinite(number) ? String(token === '%i' ? Math.floor(number) : number) : 'NaN';
      }
      if (token === '%j') {
        try { return JSON.stringify(value); } catch (error) { return String(value); }
      }
      try { return String(value); } catch (error) { return '[unprintable]'; }
    });
    return at < parts.length ? out + ' ' + restText(parts, at) : out;
  }
  function restText(parts, from) {
    var out = '';
    for (var i = from; i < parts.length; i++) {
      if (i > from) out += ' ';
      try {
        out += typeof parts[i] === 'string' ? parts[i] : String(parts[i]);
      } catch (error) {
        out += '[unprintable]';
      }
    }
    return out;
  }
  function makeLogger(ctx, id, prefix) {
    var lead = prefix === undefined || prefix === null ? '' : String(prefix);
    function emit(level, args) {
      var text = formatLogArgs(args);
      var line = lead === '' ? text : lead + ' ' + text;
      var sink = ctx !== null && ctx !== undefined && typeof ctx.log === 'function' ? ctx.log : null;
      try {
        if (sink !== null) sink.call(ctx, '[' + level + '] ' + line);
        else if (global.console && typeof global.console.error === 'function') {
          global.console.error('[logger/' + level + '] ' + line);
        }
      } catch (error) { /* 日志绝不能反过来打断插件 */ }
    }
    var api = {
      debug: function () { emit('debug', arguments); },
      info: function () { emit('info', arguments); },
      warn: function () { emit('warn', arguments); },
      error: function () { emit('error', arguments); },
      /// child(bindings)：cordis 的 fork；这里只把 bindings 折成一段前缀。
      /// 名字/字段都可能出现（{ name: 'x' } 之类），统一成 "name=值" 的形态。
      child: function (bindings) {
        var extra = '';
        if (typeof bindings === 'string') {
          extra = bindings;
        } else if (bindings !== null && bindings !== undefined && typeof bindings === 'object') {
          var keys = Object.keys(bindings);
          for (var i = 0; i < keys.length; i++) {
            if (i > 0) extra += ' ';
            extra += '[' + keys[i] + '=' + String(bindings[keys[i]]) + ']';
          }
        }
        return makeLogger(ctx, id, lead === '' ? extra : lead + ' ' + extra);
      },
    };
    return api;
  }

  /// 造一个最小 remote 门面（goals/... 与 $on 事件订阅）。
  function makeRemote() {
    function method() { return Promise.resolve({ ok: false, error: { code: 'no-current-goal', message: 'host compat: remote is not wired' } }); }
    return {
      goals: { get: method, edit: method, pause: method, resume: method, clear: method },
      $on: function () { return function () {}; },
    };
  }

  /// 造一个最小 uiConversation 门面。
  function makeUiConversation(id) {
    var rec = ensure(id);
    function registerDefinition(definition) {
      rec.conversationEvents.push(definition);
      return function () {
        var at = rec.conversationEvents.indexOf(definition);
        if (at >= 0) rec.conversationEvents.splice(at, 1);
      };
    }
    return {
      events: {
        register: registerDefinition,
        // ui-chat 用 registerFallback 注册「兜底节点」，语义与 register 同（只登记）。
        registerFallback: registerDefinition,
        unregister: function () {},
      },
      // views：ui-chat 在 apply 里 ctx.uiConversation.views.register(chatViewDefinition)。
      views: {
        register: registerDefinition,
        unregister: function () {},
      },
      userText: {
        register: function (rule) {
          rec.userTextRules.push(rule);
          return function () {
            var at = rec.userTextRules.indexOf(rule);
            if (at >= 0) rec.userTextRules.splice(at, 1);
          };
        },
        read: function () { return []; },
      },
    };
  }

  // ---- webServer：真挂 HTTP 路由（不是「只登记」的空桩）----
  //
  // 三个原版插件（dsh-live-tps / dsh-thinking-guard / dsh-custom-sysprompt）的全部
  // 功能都压在 ctx.webServer.register({kind, path, handler}) 上。所以这一层必须
  // 真的把路由交给内核，而不是记一笔就完事。
  //
  // 分工（与 host.h 的 WebRoute 注释一致）：
  //   * handler 是**本 context 里的 JS 函数**，只能在这里跑。内核不认识它，所以
  //     这里把它登记进 global.__dshWebRoutes（handleId -> handler）；
  //   * 内核那边只记 (handleId, kind, path, pluginId)，并在收到请求时回调
  //     global.__dshWebDispatch(handleId, reqJson)（见下面的实现）；
  //   * 路由身份与 handler 都不跨边界：插件卸载 = context 销毁，两边一起消失，
  //     内核侧的登记由 PluginHost::DropRegistrations 清掉。
  //
  // 句柄 id 由 JS 侧生成并**作为 id 提示**传给内核（内核优先用提示值）：
  // 这样同一份注册表既是 JS 的查找键、也是内核的路由键，不需要两边对号。
  var webRoutes = global.__dshWebRoutes || (global.__dshWebRoutes = Object.create(null));
  var webRouteSeq = global.__dshWebRouteSeq || 0;

  /// 把一条插件路由登记进内核；失败时抛（插件能看见 register 失败而不是静默）。
  function invokeWebServer(method, args) {
    var bridge = global.__dshHostBridge;
    if (bridge === undefined || bridge === null || typeof bridge.invoke !== 'function') {
      throw new Error('webServer: 宿主数据桥不可用（__dshHostBridge.invoke 缺失）');
    }
    var text;
    try {
      text = bridge.invoke(method, JSON.stringify(args));
    } catch (error) {
      throw new Error('webServer: ' + method + ' 调用失败: ' +
        (error && error.message ? error.message : String(error)));
    }
    var result;
    try {
      result = JSON.parse(text);
    } catch (error) {
      throw new Error('webServer: ' + method + ' 返回的不是合法 JSON');
    }
    if (result === null || typeof result !== 'object' || result.ok !== true) {
      var detail = result && result.error ? result.error : result;
      throw new Error('webServer: ' + method + ' 失败: ' + JSON.stringify(detail));
    }
    return result.value;
  }

  // ---- systemPrompt：具名段落的注册（真进内核段落表）----
  //
  // 桌面 @deepseek-ai/dsh-system-prompt 的服务面（dsh-custom-sysprompt 的全部功能
  // 压在这里）：
  //   section({name, order, text, interpolate?, complete?}) -> disposer
  //   context({name, order, text}) -> disposer      （本内核未实现，见下）
  //   getSectionOrder(name) -> number
  //
  // 分工与 webServer 同形：
  //   * text 可能是**函数**（每次组装求值），所以文本留在本 context 的
  //     global.__dshSysPromptProviders（key -> 函数/字符串）；
  //   * 内核只记 (name, order, pluginId, providerKey)，组装时回到这个 context
  //     按 providerKey 求值（见 PluginHost::EvalSystemPromptProvider）。
  var sysPromptProviders =
    global.__dshSysPromptProviders || (global.__dshSysPromptProviders = Object.create(null));
  var sysPromptKeySeq = 0;

  /// 把一条段落登记进内核；失败时抛（插件能看见重名等错误，而不是静默丢掉）。
  function invokeSystemPrompt(method, args) {
    var bridge = global.__dshHostBridge;
    if (bridge === undefined || bridge === null || typeof bridge.invoke !== 'function') {
      throw new Error('systemPrompt: 宿主数据桥不可用（__dshHostBridge.invoke 缺失）');
    }
    var text;
    try {
      text = bridge.invoke(method, JSON.stringify(args));
    } catch (error) {
      throw new Error('systemPrompt: ' + method + ' 调用失败: ' +
        (error && error.message ? error.message : String(error)));
    }
    var result;
    try {
      result = JSON.parse(text);
    } catch (error) {
      throw new Error('systemPrompt: ' + method + ' 返回的不是合法 JSON');
    }
    if (result === null || typeof result !== 'object' || result.ok !== true) {
      var detail = result && result.error ? result.error : result;
      var message = detail && detail.message ? detail.message : JSON.stringify(detail);
      throw new Error('systemPrompt: ' + method + ' 失败: ' + message);
    }
    return result.value;
  }

  /// 造一个 systemPrompt 服务门面。
  function makeSystemPrompt(pluginId) {
    var ordersCache = null;
    var api = {
      /// section(spec) -> disposer
      section: function (spec) {
        if (spec === null || spec === undefined || typeof spec !== 'object') {
          throw new TypeError('systemPrompt.section(spec): spec must be an object');
        }
        var name = spec.name;
        if (typeof name !== 'string' || name.length === 0) {
          throw new TypeError('systemPrompt.section: name must be a non-empty string');
        }
        var order = spec.order;
        if (typeof order !== 'number' || !isFinite(order)) {
          throw new TypeError('prompt section "' + name + '" order must be a finite number');
        }
        var text = spec.text;
        if (typeof text !== 'string' && typeof text !== 'function') {
          throw new TypeError('systemPrompt.section: text must be a string or function (section "' +
            name + '")');
        }
        var providerKey = 'sys-' + pluginId + '-' + (++sysPromptKeySeq);
        // 文本（或求值函数）落在本 context 的注册表里：内核只拿 key。
        sysPromptProviders[providerKey] = text;
        var accepted;
        try {
          accepted = invokeSystemPrompt('plugin/systemPrompt/section', {
            pluginId: pluginId,
            name: name,
            order: order,
            providerKey: providerKey,
            complete: spec.complete === true,
          });
        } catch (error) {
          delete sysPromptProviders[providerKey];
          throw error;
        }
        var disposed = false;
        return function disposeSystemPromptSection() {
          if (disposed) return;
          disposed = true;
          delete sysPromptProviders[providerKey];
          try {
            invokeSystemPrompt('plugin/systemPrompt/unregister', { name: name });
          } catch (error) {
            // 卸载路径上内核可能已经先一步清掉整张表：这里静默是对的，
            // 把异常抛出去只会让 ctx.effect 的清理链断在半路。
            if (global.console && typeof global.console.error === 'function') {
              global.console.error('[systemPrompt] unregister failed:',
                error && error.message ? error.message : error);
            }
          }
        };
      },
      /// context(spec)：桌面契约里是「运行时上下文快照」（存进 user-role 快照，
      /// 不是系统提示本身）。本内核没有运行时上下文快照这一层，所以这里只做
      /// 形状兼容的最小登记：不报错、返回 disposer、不参与系统提示组装。
      /// 明确退化，不假装实现 —— 插件若真依赖它，效果是「这段不出现」。
      context: function (spec) {
        if (spec === null || spec === undefined || typeof spec !== 'object') {
          throw new TypeError('systemPrompt.context(spec): spec must be an object');
        }
        var name = spec.name;
        if (typeof name !== 'string' || name.length === 0) {
          throw new TypeError('systemPrompt.context: name must be a non-empty string');
        }
        if (typeof spec.order !== 'number' || !isFinite(spec.order)) {
          throw new TypeError('prompt context "' + name + '" order must be a finite number');
        }
        return function disposeSystemPromptContext() {};
      },
      /// getSectionOrder(name)：SECTION_ORDERS 里那批名字的数值（内核给表）。
      /// 未知名字返回 undefined 并 warn（桌面是直接取对象下标，给 undefined）。
      getSectionOrder: function (name) {
        if (ordersCache === null) {
          try {
            ordersCache = invokeSystemPrompt('plugin/systemPrompt/orders', {}) || {};
          } catch (error) {
            ordersCache = {};
            if (global.console && typeof global.console.warn === 'function') {
              global.console.warn('[systemPrompt] 读取 SECTION_ORDERS 失败:',
                error && error.message ? error.message : error);
            }
          }
        }
        if (Object.prototype.hasOwnProperty.call(ordersCache, name)) {
          return ordersCache[name];
        }
        if (global.console && typeof global.console.warn === 'function') {
          global.console.warn('[systemPrompt] getSectionOrder: 未知段落名 "' + String(name) + '"');
        }
        return undefined;
      },
      getContextOrder: function (name) {
        // 与 getSectionOrder 同一口径的退化：本内核没有运行时上下文，
        // 这里给桌面 CONTEXT_ORDERS 的固定值，未知名字 undefined。
        var CONTEXT_ORDERS = {
          WORKING_DIRECTORY: 100, SANDBOX_POLICY: 110, APPROVAL_POLICY: 115,
          SUBAGENT_DELEGATION: 120, HARNESS_SOURCE: 200, WEB_SURFACE: 210,
        };
        return Object.prototype.hasOwnProperty.call(CONTEXT_ORDERS, name)
          ? CONTEXT_ORDERS[name] : undefined;
      },
    };
    return api;
  }

  /// 造 agentPresets 的**只读**桩。
  ///
  /// dsh-custom-sysprompt 的 host 角色只用它的两个读方法（list / inspectCompositions）
  /// 来画预设行，全都有判空；拿到空数组它会正常降级（显示缺省预设、enabled 按
  /// 插件 config 声明）。内核没有「agent 预设组合」这一层（预设由 CurrentPreset
  /// 直接决定），所以这里只做只读桩：不假装能注册组合。
  function makeAgentPresets() {
    return {
      list: function () { return Promise.resolve([]); },
      inspectCompositions: function () { return []; },
      /// 桌面还有 get(name)/compose 等写入面；这里明确给「不支持」的拒绝，
      /// 而不是静默成功（插件若真调，能看见原因）。
      get: function () { return undefined; },
      register: function () {
        throw new Error('agentPresets.register: 本内核不支持注册预设组合');
      },
      unregister: function () {
        throw new Error('agentPresets.unregister: 本内核不支持预设组合');
      },
    };
  }

  /// 内核侧唯一入口：global.__dshSysPromptEval(providerKey, contextJson) -> state
  ///
  /// 返回的 state 由 C++ 读：text / error / missing / promise。语义与
  /// __dshWebDispatch 同一套（promise 存在时宿主用 DrivePromise 等它 settle）：
  ///   * key 不在注册表 -> {missing:true}（C++ 据此把这条段落判失效并摘表）；
  ///   * 值是函数 -> 调起来（参数是组装上下文 JSON 解析出的对象）；
  ///   * 值是字符串 -> 原样返回（桌面契约允许 text 是静态字符串）；
  ///   * 求值抛错 -> {error:"..."}（C++ 记日志并跳过该段，绝不挂掉整轮）；
  ///   * 返回 Promise -> 挂到 state.promise 并由宿主 drain（async provider 的兜底）。
  function sysPromptState() {
    return { text: '', error: null, missing: false, promise: undefined };
  }

  function evalSystemPromptText(value, contextJson) {
    var context = {};
    try { context = JSON.parse(String(contextJson || '{}')) || {}; } catch (error) { context = {}; }
    if (typeof value === 'function') return value(context);
    return value;
  }

  function stringifyPromptValue(value) {
    if (value === undefined || value === null) return '';
    if (typeof value === 'string') return value;
    return String(value);
  }

  global.__dshSysPromptEval = function (providerKey, contextJson) {
    var state = sysPromptState();
    var table = global.__dshSysPromptProviders;
    if (table === undefined || table === null) {
      state.missing = true;
      return state;
    }
    var key = String(providerKey);
    if (!Object.prototype.hasOwnProperty.call(table, key)) {
      state.missing = true;
      return state;
    }
    var value = table[key];
    var out;
    try {
      out = evalSystemPromptText(value, contextJson);
    } catch (error) {
      state.error = error && error.message ? String(error.message) : String(error);
      return state;
    }
    if (out !== null && out !== undefined && typeof out.then === 'function') {
      // async provider：桌面契约不支持，但既然插件写了就诚实等它 settle 一次。
      state.promise = out.then(
        function (resolved) { state.text = stringifyPromptValue(resolved); },
        function (error) { state.error = error && error.message ? String(error.message) : String(error); }
      );
      return state;
    }
    state.text = stringifyPromptValue(out);
    return state;
  };

  /// 造一个 webServer 门面（register 真挂路由，返回 disposer）。
  ///
  /// 兼容面：原版插件还会读 server.exact / server.prefixes（两个 Map）判断
  /// 「这条路由是不是已经注册过」（dsh-live-tps 的 hasUsageRoute 就这么查）。
  /// 这里维护同名 Map，键是 path，值是登记项 —— 与内核路由表同步。
  function makeWebServer(pluginId) {
    var exact = new Map();
    var prefixes = new Map();
    var api = {
      exact: exact,
      prefixes: prefixes,
      /// register({kind, path, handler}) -> disposer
      register: function (route) {
        if (route === null || route === undefined || typeof route !== 'object') {
          throw new TypeError('webServer.register(route): route must be an object');
        }
        var kind = route.kind;
        if (kind !== 'exact' && kind !== 'prefix') {
          throw new TypeError("webServer.register: kind must be 'exact' or 'prefix', got '" +
            String(kind) + "'");
        }
        var routePath = route.path;
        if (typeof routePath !== 'string' || routePath.length === 0) {
          throw new TypeError('webServer.register: path must be a non-empty string');
        }
        if (routePath.charAt(0) !== '/') {
          routePath = '/' + routePath;
        }
        if (typeof route.handler !== 'function') {
          throw new TypeError("webServer.register: handler must be a function (path '" +
            routePath + "')");
        }
        var handleId = 'web-' + pluginId + '-' + (++webRouteSeq);
        global.__dshWebRouteSeq = webRouteSeq;
        var value = invokeWebServer('plugin/webServer/register', {
          kind: kind,
          path: routePath,
          pluginId: pluginId,
          id: handleId,
          handler: true,
        });
        var accepted = (value !== null && typeof value === 'object' && typeof value.id === 'string')
          ? value.id
          : handleId;
        webRoutes[accepted] = {
          kind: kind,
          path: routePath,
          pluginId: pluginId,
          handler: route.handler,
        };
        var table = kind === 'exact' ? exact : prefixes;
        table.set(routePath, webRoutes[accepted]);
        var disposed = false;
        return function disposeWebRoute() {
          if (disposed) return;
          disposed = true;
          delete webRoutes[accepted];
          table.delete(routePath);
          try {
            invokeWebServer('plugin/webServer/unregister', { id: accepted });
          } catch (error) {
            // 卸载路径上内核宿主可能已经先一步摘掉了路由：这里静默是对的，
            // 把异常抛出去只会让 ctx.effect 的清理链断在半路。
            if (global.console && typeof global.console.error === 'function') {
              global.console.error('[webServer] unregister failed:',
                error && error.message ? error.message : error);
            }
          }
        };
      },
    };
    return api;
  }

  /// 造请求对象（Connect/Express 形状）。
  ///
  /// 内核已经把 body 整块读完了（HTTP 层不做流式），所以这里给一个**已完整**的
  /// 请求：body 一次性给出。插件有两种读法，都要能满足：
  ///   * live-tps：req.on('data') / req.on('end')（EventEmitter 风格）；
  ///   * thinking-guard / custom-sysprompt：for await (const chunk of req)。
  /// 事件在下一个微任务里投递（不是同步）：插件通常在 readBody() 里先注册监听
  /// 再 await 它，同步投递会让「先注册」的那一方拿不到数据。
  function makeWebRequest(desc) {
    var chunks = [];
    var body = typeof desc.body === 'string' ? desc.body : '';
    if (body.length > 0) {
      // 用真 Buffer：think-guard 的 readBody 直接 chunk.length + Buffer.concat，
      // 给字符串会让 concat 抛 "not a Buffer"。
      chunks.push(typeof Buffer === 'function' && typeof Buffer.from === 'function'
        ? Buffer.from(body)
        : body);
    }
    var listeners = Object.create(null);
    var ended = false;
    function on(name, fn) {
      if (typeof fn !== 'function') return req;
      if (listeners[name] === undefined) listeners[name] = [];
      if (ended && (name === 'end' || name === 'close')) {
        // 已经投递过：补一次（否则后注册的监听永远等不到）。
        fn();
        return req;
      }
      listeners[name].push(fn);
      return req;
    }
    function emit(name, arg) {
      var list = listeners[name];
      if (list === undefined) return;
      for (var i = 0; i < list.length; i++) {
        try { list[i](arg); } catch (error) { /* 插件回调抛错不该打断别的监听 */ }
      }
    }
    function drain() {
      if (ended) return;
      ended = true;
      for (var i = 0; i < chunks.length; i++) emit('data', chunks[i]);
      emit('end');
      emit('close');
    }
    var headers = (desc.headers !== null && typeof desc.headers === 'object') ? desc.headers : {};
    var query = (desc.query !== null && typeof desc.query === 'object') ? desc.query : {};
    var req = {
      method: desc.method,
      url: desc.url,
      path: desc.path,
      headers: headers,
      query: query,
      body: body,
      // live-tps 的 isTrustedLocalApiRequest 读 req.socket.remoteAddress 判回环。
      // 内核只监听具体本机 IP（bind_host 默认 127.0.0.1），所以这个值是事实。
      socket: { remoteAddress: '127.0.0.1', remotePort: 0 },
      on: on,
      once: on,
      off: function () { return req; },
      removeListener: function () { return req; },
      addListener: on,
      pause: function () { return req; },
      resume: function () { return req; },
      destroy: function () {},
      setEncoding: function () { return req; },
    };
    // async iterator：body 一次性产出后结束。
    req[Symbol.asyncIterator] = function () {
      var index = 0;
      return {
        next: function () {
          if (index >= chunks.length) return Promise.resolve({ value: undefined, done: true });
          var value = chunks[index++];
          return Promise.resolve({ value: value, done: false });
        },
        return: function () { return Promise.resolve({ value: undefined, done: true }); },
      };
    };
    // 微任务里投递：保证插件先把监听/迭代器建好。
    Promise.resolve().then(drain);
    return req;
  }

  /// 造响应对象（Connect/Express 形状）
  ///
  /// res 不跨边界：writeHead/setHeader/end 都只改**同一个 state 对象**，内核在
  /// handler 的 Promise settle 之后一次性读 status/headers/body 写成 HTTP 响应。
  /// 为什么不做成「每个方法 invoke 一个内核端点」：HandleHttp 的调用点持有
  /// plugin_mu_（std::mutex 不可重入），handler 里再经数据桥回内核会自锁。
  function makeWebResponse(state) {
    function end(body) {
      if (state.ended) return res;  // end 只该生效一次
      state.ended = true;
      state.headersSent = true;
      if (body !== undefined && body !== null) {
        state.body = (typeof Buffer === 'function' && Buffer.isBuffer && Buffer.isBuffer(body))
          ? Buffer.from(body).toString('utf8')
          : String(body);
      }
      return res;
    }
    var res = {
      statusCode: 200,
      statusMessage: '',
      get headersSent() { return state.headersSent === true; },
      get finished() { return state.ended === true; },
      setHeader: function (name, value) {
        if (typeof name !== 'string' || name === '') return res;
        state.headers[name.toLowerCase()] = value;
        return res;
      },
      getHeader: function (name) {
        return state.headers[String(name).toLowerCase()];
      },
      removeHeader: function (name) {
        delete state.headers[String(name).toLowerCase()];
        return res;
      },
      writeHead: function (status, headers) {
        if (typeof status === 'number') {
          res.statusCode = status;
          state.status = status;
        }
        if (headers !== null && typeof headers === 'object') {
          var keys = Object.keys(headers);
          for (var i = 0; i < keys.length; i++) res.setHeader(keys[i], headers[keys[i]]);
        }
        state.headersSent = true;
        return res;
      },
      write: function (chunk) {
        if (chunk === undefined || chunk === null) return true;
        state.headersSent = true;
        state.body += (typeof Buffer === 'function' && Buffer.isBuffer && Buffer.isBuffer(chunk))
          ? Buffer.from(chunk).toString('utf8')
          : String(chunk);
        return true;
      },
      end: end,
      set: function (name, value) { return res.setHeader(name, value); },
      json: function (value) {
        res.setHeader('content-type', 'application/json; charset=utf-8');
        return end(JSON.stringify(value));
      },
      send: function (value) { return end(value); },
    };
    return res;
  }

  /// 内核侧唯一的入口：global.__dshWebDispatch(handleId, reqJson) -> state
  ///
  /// 返回的 state 由内核读：status / headers / body / headersSent / error，以及
  /// **promise**（handler 返回 Promise 时是它；内核用既有的 DrivePromise 等它
  /// settle 再读 state —— 与 InvokePluginTool 同一套推进方式）。
  global.__dshWebDispatch = function (handleId, reqJson) {
    var state = {
      status: 200,
      headers: Object.create(null),
      body: '',
      headersSent: false,
      ended: false,
      error: null,
      promise: undefined,
    };
    var route = webRoutes[handleId];
    if (route === undefined) {
      // 内核路由表和 JS 注册表不同步 = 上一次卸载的清理没跑全。给 404 而不是抛：
      // 抛出去会让内核把整次请求变成 500，丢掉「这条路由本来就不存在」的信息。
      state.status = 404;
      state.headers['content-type'] = 'application/json; charset=utf-8';
      state.body = JSON.stringify({ error: 'web-route-not-found', plugin: 'unknown' });
      state.headersSent = true;
      state.ended = true;
      return state;
    }
    var desc = {};
    try {
      desc = JSON.parse(reqJson);
    } catch (error) {
      desc = { method: 'GET', url: '/', path: '/', headers: {}, query: {}, body: '' };
    }
    var req = makeWebRequest(desc);
    var res = makeWebResponse(state);
    var ret;
    try {
      ret = route.handler(req, res);
    } catch (error) {
      failWebHandler(state, error);
      return state;
    }
    if (ret !== null && ret !== undefined && typeof ret.then === 'function') {
      // handler 明确 return 了 Promise（thinking-guard 的注释就是这个意思）：
      // 把它挂到 state 上让内核等；C++ 侧只认 state.promise 这一个字段。
      var guarded;
      try {
        guarded = ret.then(function () {}, function (error) {
          failWebHandler(state, error);
        });
      } catch (error) {
        failWebHandler(state, error);
        return state;
      }
      state.promise = guarded;
    }
    return state;
  };

  /// handler 抛错 / Promise 被拒时的收尾：写一个可读的 500，绝不把异常丢给内核。
  function failWebHandler(state, error) {
    state.error = error && error.message ? error.message : String(error);
    if (global.console && typeof global.console.error === 'function') {
      global.console.error('[webServer] handler failed:', state.error);
    }
    if (!state.headersSent) {
      state.status = 500;
      state.headers['content-type'] = 'application/json; charset=utf-8';
      state.body = JSON.stringify({ error: 'handler-failed', message: state.error });
    }
    state.headersSent = true;
    state.ended = true;
  }

  /// 扩展一个 ctx 对象（幂等：已扩展过就只补缺的成员）。
  function extendContext(ctx, pluginId) {
    if (ctx === null || ctx === undefined) return ctx;
    var id = typeof pluginId === 'string' && pluginId.length > 0 ? pluginId : '(anonymous)';
    var rec = ensure(id);

    // ---- cordis 最小子集 ----
    if (typeof ctx.effect !== 'function') {
      ctx.effect = function (fn, label) {
        rec.effects.push({ label: label === undefined ? null : label });
        var disposer = typeof fn === 'function' ? fn() : undefined;
        if (typeof disposer === 'function') rec.dispose.push(disposer);
        return function () {
          if (typeof disposer === 'function') disposer();
        };
      };
    }
    if (typeof ctx.get !== 'function') {
      var store = ctx.__dshServices || (ctx.__dshServices = {});
      ctx.get = function (name) { return store[name]; };
      ctx.set = function (name, value) { store[name] = value; return value; };
      ctx.provide = function (name, value) { if (value !== undefined) store[name] = value; return value; };
      ctx.inject = function (deps, fn) {
        if (typeof deps === 'function') { fn = deps; deps = []; }
        if (typeof fn !== 'function') return undefined;
        return fn(ctx);
      };
      /// ctx.plugin(mod)：cordis 的子插件挂载。
      ///
      /// 原版插件传进来的可能是三种东西，都要接住（否则 "Function.prototype.apply
      /// was called on undefined" 这种错误会淹没真正的失败点）：
      ///   1) 带 apply 的对象（函数插件）；
      ///   2) Service 类（ui-commands 的 CommandUiRuntime 之类），需要 new 出来；
      ///   3) 挂了 inject 声明的对象（只是声明依赖，无需立即执行）。
      ctx.plugin = function (mod, config) {
        if (mod === null || mod === undefined) return undefined;
        if (typeof mod === 'function') {
          try {
            // cordis 的 Service 构造签名是 (ctx, config)：ui-conversation 传
            // ctx.plugin(ConversationService, {...})，config 必须透传，否则
            // 构造体里读 config.input 会炸成 "cannot read property 'input' of
            // undefined"。
            var instance = new mod(ctx, config);
            // cordis 的 Service 子类在 super(ctx, 'name') 里声明服务名；原版
            // 挂上 Service 之后，同插件的其它代码（以及子插件）用 ctx.get('name')
            // 或 ctx.<name> 取它。宿主没有 fiber 拓扑，这里按名字直接登记进服务表。
            // 缺这一步：ui-commands 的 apply 里 `scope.commandUi` 恒 undefined，
            // 它的槽位 inject 每次都是 "command.popupFor is not a function"。
            if (instance !== null && instance !== undefined &&
                typeof instance.name === 'string' && instance.name.length > 0) {
              if (typeof ctx.provide === 'function') ctx.provide(instance.name, instance);
              // 属性面也要换掉：REGISTRY_SERVICES 先铺了一批兜底替身（标记
              // __dshCompatStub），真实服务必须覆盖它们，否则 scope.commandUi
              // 读到的还是那个只有 register 的空壳。
              var existing = ctx[instance.name];
              if (existing === undefined || existing === null ||
                  existing.__dshCompatStub === true) {
                ctx[instance.name] = instance;
              }
            }
            if (instance !== null && instance !== undefined &&
                typeof instance.apply === 'function') {
              return instance.apply(ctx);
            }
            return instance;
          } catch (error) {
            // 构造失败不阻断外层 apply：明确记一笔，便于诊断。
            ctx.log && ctx.log('ctx.plugin: construct failed: ' +
              (error && error.message ? error.message : String(error)));
            return undefined;
          }
        }
        if (typeof mod.apply === 'function') return mod.apply(ctx);
        return undefined;
      };
    }
    // ctx.on 的 C 实现返回 undefined；包一层让调用方拿到 disposer。
    // ctx.reflect：cordis 的反射面。原版 ui-layout 用 ctx.reflect.provide("layout", x)
    // 把服务挂到 scope 上（而不是 ctx.provide）。宿主没有 fiber 拓扑，退化到同一张
    // 服务表：provide/get/set 都落到 ctx.__dshServices。
    if (ctx.reflect === undefined) {
      ctx.reflect = {
        provide: function (name, value) {
          var table = ctx.__dshServices || (ctx.__dshServices = {});
          if (value !== undefined) table[name] = value;
          return function () { delete table[name]; };
        },
        get: function (name) {
          var table = ctx.__dshServices || (ctx.__dshServices = {});
          return table[name];
        },
        set: function (name, value) {
          var table = ctx.__dshServices || (ctx.__dshServices = {});
          table[name] = value;
          return value;
        },
      };
    }
    // ---- ctx.logger：真 logger（转发内核日志），放在服务门面之前 ----
    //
    // 位置很重要：必须在 ctx.log 还没被任何门面包装时取它（ctx.log 是 C++ 注入的
    // 原函数，ctx-compat 只读不改）。插件里 ctx.logger 的三种用法都要能接住：
    // 真 logger 覆盖掉了以前的空桩（见 REGISTRY_SERVICES 的说明），且要同时登记
    // 进服务表，让 ctx.get('logger') 也拿得到同一份实现。
    if (ctx.logger === undefined || ctx.logger === null ||
        ctx.logger.__dshCompatStub === true) {
      // 不加插件 id 前缀：ctx.log（C++ ContextBinder::Log）已经把每条消息打成
      // "[<pluginId>] ..."，再加一遍就是 "[dsh-thinking-guard] [warn] [dsh-thinking-guard] ..."。
      ctx.logger = makeLogger(ctx, id, '');
      if (typeof ctx.provide === 'function') ctx.provide('logger', ctx.logger);
    }
    // ---- ctx.webServer：真挂 HTTP 路由 ----
    //
    // 放在服务门面之前、logger 之后。两个面都要有：
    //   * 属性面 ctx.webServer（live-tps / thinking-guard 直接读它）；
    //   * 服务表 ctx.get('webServer')（custom-sysprompt 走 ctx.inject(['webServer'])，
    //     以及 vendor 的 dsh-all-usage 走 ctx.get('webServer')）。
    // inject 的实现（上面 ctx.inject）是「立即以同一个 ctx 调 fn」，所以只要
    // 这里把属性和服务表都填好，sub.webServer 与 sub.get('webServer') 都拿得到。
    // 只在缺失时造，不覆盖更早装上的实现（与其它门面同一条规矩）。
    if (ctx.webServer === undefined || ctx.webServer === null) {
      ctx.webServer = makeWebServer(id);
    }
    if (typeof ctx.provide === 'function' && ctx.get('webServer') === undefined) {
      ctx.provide('webServer', ctx.webServer);
    }
    // ---- ctx.systemPrompt：具名系统提示段落（真进内核段落表）----
    //
    // 与 webServer 同一套两个面：属性面 ctx.systemPrompt（插件直接读它）与服务表
    // ctx.get('systemPrompt')（dsh-custom-sysprompt 走 ctx.inject(['systemPrompt'])）。
    // inject 的实现是「立即以同一个 ctx 调 fn」，所以两个面都填好之后
    // sub.systemPrompt.section 才是函数。
    if (ctx.systemPrompt === undefined || ctx.systemPrompt === null) {
      ctx.systemPrompt = makeSystemPrompt(id);
    }
    if (typeof ctx.provide === 'function' && ctx.get('systemPrompt') === undefined) {
      ctx.provide('systemPrompt', ctx.systemPrompt);
    }
    // ---- ctx.agentPresets：只读桩（见 makeAgentPresets 的说明）----
    if (ctx.agentPresets === undefined || ctx.agentPresets === null) {
      ctx.agentPresets = makeAgentPresets();
    }
    if (typeof ctx.provide === 'function' && ctx.get('agentPresets') === undefined) {
      ctx.provide('agentPresets', ctx.agentPresets);
    }
    if (typeof ctx.on === 'function' && ctx.__dshOnWrapped !== true) {
      var rawOn = ctx.on;
      ctx.on = function (name, handler) {
        rawOn.call(ctx, name, handler);
        return function () {};
      };
      ctx.__dshOnWrapped = true;
    }

    // ---- 客户端服务门面 ----
    if (ctx.slots === undefined) ctx.slots = makeSlots(id);
    if (ctx.locale === undefined) ctx.locale = makeLocale(id);
    if (ctx.sessions === undefined) ctx.sessions = makeSessions(ctx);
    if (ctx.remote === undefined) ctx.remote = makeRemote();
    // 服务表登记：原版插件既可能用属性访问（ctx.locale），也可能用 cordis 的
    // ctx.get('locale')（ui-commands 的 CommandUiRuntime 构造里就是后者）。
    // 只设属性不登记服务表的话，后者拿到 undefined，apply 里直接 throw。
    // 只在槽位为空时补，不覆盖 ctx-data 装好的真实实现（它在包装后更晚跑）。
    if (typeof ctx.provide === 'function') {
      var facades = ['slots', 'locale', 'sessions', 'remote', 'uiConversation', 'uiSession', 'theme', 'workspaces', 'layout', 'settingsScope'];
      for (var fi = 0; fi < facades.length; fi++) {
        var facadeName = facades[fi];
        if (ctx[facadeName] !== undefined && typeof ctx.get === 'function' && ctx.get(facadeName) === undefined) {
          ctx.provide(facadeName, ctx[facadeName]);
        }
      }
    }
    if (ctx.uiConversation === undefined) ctx.uiConversation = makeUiConversation(id);
    // 原版 ui-conversation 一族在 apply 的第一句就读这些服务；缺一个就
    // "cannot read property 'x' of undefined"。它们全部是退化门面，
    // 语义见各 make* 的注释（只保证可读、可调用、不抛）。
    // ctx.uiSession：ui-approval 用 ctx.uiSession.registerPendingInteraction(fn)。
    if (ctx.uiSession === undefined) ctx.uiSession = makeUiSession(id);
    // ctx.theme：ui-layout 建 ThemePresenter 时读 ctx.theme.getTheme()。
    if (ctx.theme === undefined) ctx.theme = makeTheme();
    // ctx.settingsScope：ui-chat 用 ctx.settingsScope.bind({namespace}) 拿设置控制器。
    // 直接复用 runtime-client 的 bindSettingsScope（同一份退化语义）。
    if (ctx.settingsScope === undefined) {
      var runtimeClient = null;
      try {
        var req = typeof global.__dshRequire === 'function' ? global.__dshRequire : null;
        if (req !== null) runtimeClient = req('@deepseek-ai/dsh-client-runtime/client');
      } catch (error) {
        runtimeClient = null;
      }
      ctx.settingsScope = {
        bind: function (spec) {
          if (runtimeClient !== null && typeof runtimeClient.bindSettingsScope === 'function') {
            return runtimeClient.bindSettingsScope(ctx, spec);
          }
          return {
            getSnapshot: function () { return { status: 'unavailable', writable: false }; },
            subscribe: function () { return function () {}; },
            load: function () { return Promise.resolve(); },
            set: function () { return Promise.resolve(); },
            dispose: function () { return Promise.resolve(); },
          };
        },
      };
    }
    // ctx.connection：ui-skill 等直接 ctx.get("connection").api.skills 取远端 API。
    // 真实连接由宿主接线；这里给「api 里每个成员都是异步空结果」的桩，插件
    // 的 fetchCatalog 会拿到 result.ok=false 并走自己的失败分支，而不是崩溃。
    if (ctx.get && ctx.get('connection') === undefined) {
      var connection = makeConnection();
      ctx.set('connection', connection);
      ctx.provide('connection', connection);
      // 原版直接用 ctx.connection 的写法也要能读（属性 access 与 get 同源）。
      if (ctx.connection === undefined) ctx.connection = connection;
    }
    // ctx.configForms：ui-settings-shell 用 ctx.configForms.get(ns) 拿表单控制器，
    // 还用 whileServed([...], fn) 订阅「哪些命名空间当前被代理」。宿主没有配置
    // 表单服务，退化到「控制器恒 unavailable、订阅立即回调一次空集合」。
    if (ctx.configForms === undefined) {
      ctx.configForms = {
        get: function (ns) {
          return {
            namespace: ns,
            getSnapshot: function () { return { status: 'unavailable', value: undefined, writable: false }; },
            subscribe: function () { return function () {}; },
            load: function () { return Promise.resolve(); },
            set: function () { return Promise.resolve(); },
            dispose: function () { return Promise.resolve(); },
          };
        },
        whileServed: function (namespaces, fn) {
          if (typeof fn === 'function') {
            try { return fn({}) || function () {}; } catch (error) { return function () {}; }
          }
          return function () {};
        },
        subscribe: function () { return function () {}; },
      };
    }
    // 其余「服务名 → 注册表」的门面。原版插件把这些当成纯粹的登记入口
    // （register / provide / subscribe 三件套），宿主没有对应实现，统一退化成
    // 「只登记、返回 disposer、查询得到空结果」。名单来自已装插件实际读到的
    // ctx.<name>，少一个就会在 apply 里 "Cannot read properties of undefined"。
    var REGISTRY_SERVICES = [
      'documentPreviews', 'metadataRegistry', 'processors', 'commandUi',
      'sessionHistory', 'typert', 'events', 'io', 'external',
      'commands', 'connection2', 'resources', 'skills',
      // webServer 走**独立实现**（见下面 makeWebServer），不放进这张空桩表：
      // 原版插件的 webServer 不是「只登记」的门面，它要真挂 HTTP 路由，
      // 退化成空桩只能让 apply 不抛，功能仍然一条不通。
    ];
    for (var ri = 0; ri < REGISTRY_SERVICES.length; ri++) {
      (function (name) {
        if (ctx[name] !== undefined) return;
        var registry = makeRegistry(id, name);
        // ai-gateway 风格的 api 面：任意成员都是异步空结果的桩。
        registry.api = makeConnection().api;
        ctx[name] = registry;
        if (typeof ctx.provide === 'function') ctx.provide(name, registry);
      })(REGISTRY_SERVICES[ri]);
    }
    // ctx.sidebarRightTabs：ui-sidebar-documentpreview 等用它注册右侧面板页签。
    if (ctx.sidebarRightTabs === undefined) {
      var sidebarTabs = makeRegistry(id, 'sidebarRightTabs');
      sidebarTabs.registerSource = sidebarTabs.register;
      ctx.sidebarRightTabs = sidebarTabs;
    }
    // ctx.get("inputTriggers")：ui-reference 用它注册 `@` 文件提及源。
    if (ctx.get && ctx.get('inputTriggers') === undefined) {
      var inputTriggers = makeRegistry(id, 'inputTriggerSources');
      inputTriggers.registerSource = inputTriggers.register;
      ctx.set('inputTriggers', inputTriggers);
      ctx.provide('inputTriggers', inputTriggers);
    }
    // ctx.get("slash")：ui-subagent / ui-skill 用它注册 @ 与 / 的提示源。
    if (ctx.get && ctx.get('slash') === undefined) {
      var slashApi = makeRegistry(id, 'slashSources');
      // 原版名是 registerSource(source)；与 register(definition) 同义。
      slashApi.registerSource = slashApi.register;
      /// sessionOf(actx)：原版给「这个会话的 / 菜单控制器」。
      ///
      /// ui-conversation 的 InputHub.controller(actx) 第一句就是
      /// `ctx.get("slash")?.sessionOf(actx)`；返回 undefined 是**合法**的
      /// （原版没有挂 / 管道时也返回 undefined，调用方全部用 ?. 链），
      /// 而没有这个方法会让整个 conversation.composer.bar 的 inject 抛
      /// TypeError —— 一条红条取代整个输入框。
      slashApi.sessionOf = function () { return undefined; };
      /// launcher：ComposerBlock 的菜单启动器。原版缺省时用 ABSENT_MENU_LAUNCHER。
      slashApi.launcher = {
        open: function () { return false; },
        close: function () {},
        toggle: function () { return false; },
        isOpen: function () { return false; },
      };
      ctx.set('slash', slashApi);
      ctx.provide('slash', slashApi);
    }
    if (ctx.workspaces === undefined) ctx.workspaces = makeWorkspaces();
    if (ctx.layout === undefined) ctx.layout = makeLayout();
    // ctx.shortcuts：ui-sidebar 在 injectProps 里读 ctx.shortcuts.catalog。
    // 它在 inject 声明里列了 `shortcuts`，宿主没有该服务，缺了就是 apply 崩溃。
    if (ctx.shortcuts === undefined) {
      ctx.shortcuts = makeShortcuts();
      if (typeof ctx.provide === 'function') ctx.provide('shortcuts', ctx.shortcuts);
    }
    if (ctx.conversation === undefined) ctx.conversation = makeConversation(id);
    if (ctx.conversationEvents === undefined) {
      ctx.conversationEvents = makeRegistry(id, 'conversationEvents');
    }
    if (ctx.conversationViews === undefined) {
      ctx.conversationViews = makeRegistry(id, 'conversationViews');
    }
    // ctx.tools：宿主在 C++ 侧注入的**对象**（register/list/has/unregister）。
    // 放在最后：它要读 ctx.provide（上面刚装好），且必须晚于任何可能覆盖
    // ctx.tools 的兜底服务（那一批 REGISTRY_SERVICES 里没有 tools，见名单）。
    extendTools(ctx);
    return ctx;
  }

  /// 宿主读取登记结果（探针/诊断用）。
  function report(pluginId) {
    var rec = registry[pluginId];
    if (rec === undefined) return null;
    return {
      effects: rec.effects,
      /// 每条登记项带上组件路径与来源：plugin/slots 把它透传给 Flutter，
      /// 后者不再靠 \`__dshSlots.<slug>\` 猜路径（同一 key 在 ui-chat 与
      /// ui-conversation 下重名，只有 pluginId + componentPath 能区分）。
      slots: rec.slots.map(function (s, index) {
        return {
          index: index,
          name: s.name,
          key: s.key,
          id: s.id,
          order: s.order,
          priority: s.priority,
          locale: s.locale,
          hasComponent: s.hasComponent,
          componentPath: s.componentPath,
          factory: s.factory === true,
          published: s.published === true,
        };
      }),
      slotInjects: rec.slotInjects,
      locales: Object.keys(rec.locales),
      conversationEvents: (rec.conversationEvents || []).map(function (d) { return d && d.kind; }),
      conversationViews: (rec.conversationViews || []).map(function (d) { return d && d.kind; }),
      slashSources: (rec.slashSources || []).map(function (d) { return d && d.kind; }),
      inputTriggerSources: (rec.inputTriggerSources || []).map(function (d) { return d && d.kind; }),
      userTextRules: (rec.userTextRules || []).map(function (r) { return r && r.id; }),
    };
  }

  /// 在 ctx 上补齐 tools 服务（对象形态，宿主已在 C++ 侧注入 ctx.tools）。
  ///
  /// 为什么还要在 JS 侧补：桌面 DSH 的 ToolsService 除了 register 之外还暴露
  /// get/schemas/definitions 等读方法，而插件里确实会读到它们（例如按名字自查
  /// 「我的工具挂上了没有」）。C++ 侧只实现了模型真正需要的四个
  /// （register/list/has/unregister），这里把**只读**那几个按同一份登记表兜出来，
  /// 语义是「读得到、不抛、空结果稳定」，不假装支持真正不存在的东西。
  function extendTools(ctx) {
    if (ctx === null || ctx === undefined) return ctx;
    var tools = ctx.tools;
    if (tools === undefined || tools === null || typeof tools !== 'object') return ctx;
    if (typeof ctx.provide === 'function') {
      // cordis 的 ctx.get('tools') 也要拿到同一个对象。
      ctx.provide('tools', tools);
    }
    if (typeof tools.get !== 'function') {
      /// get(name)：原版返回登记项本身（含 execute）。手机宿主不把 JS 定义交回
      /// 通用查询路径，所以这里按「按名字可判存在」的语义给出登记项形状，
      /// 未注册回 undefined。
      tools.get = function (name) {
        var all = tools.list();
        for (var i = 0; i < all.length; i++) {
          if (all[i] !== null && all[i] !== undefined && all[i].name === name) return all[i];
        }
        return undefined;
      };
    }
    if (typeof tools.definitions !== 'function') {
      /// definitions()：与 list() 同义（模型侧可见的 name/description/parameters）。
      tools.definitions = function () { return tools.list(); };
    }
    if (typeof tools.schemas !== 'function') {
      /// schemas()：原版把它投影成 LLM 的 ToolSchema；手机侧同形。
      tools.schemas = function () {
        return tools.list().map(function (item) {
          return { name: item.name, description: item.description, parameters: item.parameters };
        });
      };
    }
    return ctx;
  }
  // -------------------------------------------------------------------------
  // llm/stream 中间件链（真流式；C++ 侧驱动见 PluginHost::OpenLlmStream）
  // -------------------------------------------------------------------------
  //
  // 桌面版 DSH 里 llm/stream 是 waterfall：handler 签名 (options, next)，next()
  // 返回源流（async iterable），handler 返回变换后的流。手机内核**不能**攒完整段
  // 再处理：插件逐 chunk 做缓冲/判定，客户端也要逐 token 渲染，攒到最后等于
  // 首字延迟 = 整段耗时。所以驱动权交给内核，JS 侧只持「源队列 + 待输入标志」：
  //   * C++ 每收到一个 provider delta 就 __dshLlmPush 一个 StreamChunk；
  //   * 再 __dshLlmPull 一次 iterator.next()，拿到值就转回内核 chunk 发帧；
  //   * 拿不到值且 state.wantInput 置真 = 源流在等下一个 chunk（正常态）。
  //
  // 状态表挂在 global.__dshLlmStates（handleId -> state）。
  var llmStates = global.__dshLlmStates || (global.__dshLlmStates = {});
  var llmHandleSeq = 0;

  /// 源流：队列有值就吐，空了就把 wantInput 置真并挂起等内核 push。
  function makeLlmSource(state) {
    return {
      async *[Symbol.asyncIterator]() {
        while (true) {
          if (state.queue.length > 0) {
            yield state.queue.shift();
            continue;
          }
          if (state.done) return;
          state.wantInput = true;
          await new Promise(function (resolve) { state.waiter = resolve; });
          state.wantInput = false;
          if (state.done && state.queue.length === 0) return;
        }
      },
    };
  }

  /// 按注册顺序把 handler 折成 next() 递归；同一层多次 next() 复用同一条流。
  function foldLlmHandlers(handlers, options, state) {
    function nextAt(index) {
      if (index >= handlers.length) return makeLlmSource(state);
      var made = null;
      var next = function () {
        if (made === null) made = nextAt(index + 1);
        return made;
      };
      var out = handlers[index](options, next);
      // handler 没返回可迭代的流（写漏了 return / 主动 return next() 之外的空值）：
      // 退回它下一层的源流，而不是抛出去把整轮模型调用弄挂。
      if (out === null || out === undefined || typeof out[Symbol.asyncIterator] !== 'function') {
        return next();
      }
      return out;
    }
    return nextAt(0);
  }

  /// global.__dshLlmOpen(optionsJson, handlers) -> JSON 文本
  ///   成功 {ok:true, handleId, messages:[...]}（messages 是 handler 就地改过的）
  ///   失败 {ok:false, error}（内核据此回退原路径，整轮模型调用照常进行）
  global.__dshLlmOpen = function (optionsJson, handlers) {
    var request;
    try {
      request = JSON.parse(String(optionsJson));
    } catch (error) {
      return JSON.stringify({ ok: false, error: 'options JSON 不合法' });
    }
    var handleId = 'llm-' + (++llmHandleSeq) + '-' + Math.random().toString(36).slice(2, 8);
    var options = {
      sessionId: typeof request.sessionId === 'string' ? request.sessionId : '',
      provider: typeof request.provider === 'string' ? request.provider : '',
      model: typeof request.model === 'string' ? request.model : '',
      // 只读对象：插件只能就地改这个数组（length=0 + push），不能给 options 赋值。
      messages: Array.isArray(request.messages) ? request.messages : [],
    };
    var state = {
      handleId: handleId,
      queue: [],
      done: false,
      wantInput: false,
      waiter: null,
      iterator: null,
    };
    llmStates[handleId] = state;
    var stream;
    var list = Array.isArray(handlers) ? handlers : [];
    try {
      stream = list.length > 0 ? foldLlmHandlers(list, options, state) : makeLlmSource(state);
      state.iterator = stream[Symbol.asyncIterator]();
    } catch (error) {
      delete llmStates[handleId];
      var text = error && error.message ? error.message : String(error);
      return JSON.stringify({ ok: false, error: 'llm/stream handler 抛错: ' + text });
    }
    return JSON.stringify({ ok: true, handleId: handleId, messages: options.messages });
  };

  /// global.__dshLlmPush(handleId, chunkJson)：喂一个 StreamChunk 并唤醒源流。
  global.__dshLlmPush = function (handleId, chunkJson) {
    var state = llmStates[handleId];
    if (state === undefined) return false;
    var chunk;
    try {
      chunk = JSON.parse(String(chunkJson));
    } catch (error) {
      return false;
    }
    state.queue.push(chunk);
    var waiter = state.waiter;
    if (waiter !== null) {
      state.waiter = null;
      waiter();
    }
    return true;
  };

  /// global.__dshLlmPull(handleId)：iterator.next() 的 Promise；无状态返回 null。
  global.__dshLlmPull = function (handleId) {
    var state = llmStates[handleId];
    if (state === undefined) return null;
    try {
      return state.iterator.next();
    } catch (error) {
      return Promise.reject(error);
    }
  };

  /// global.__dshLlmWantInput(handleId)：源流是否正 await 下一个 chunk。
  global.__dshLlmWantInput = function (handleId) {
    var state = llmStates[handleId];
    return state !== undefined && state.wantInput === true;
  };

  /// global.__dshLlmClose(handleId)：内核发完请求，让源流正常收尾（插件 flush）。
  global.__dshLlmClose = function (handleId) {
    var state = llmStates[handleId];
    if (state === undefined) return false;
    state.done = true;
    var waiter = state.waiter;
    if (waiter !== null) {
      state.waiter = null;
      waiter();
    }
    return true;
  };

  /// global.__dshLlmDrop(handleId)：异常/卸载路径直接丢状态（不跑插件 flush）。
  global.__dshLlmDrop = function (handleId) {
    if (llmStates[handleId] === undefined) return false;
    delete llmStates[handleId];
    return true;
  };

  /// 诊断：当前活跃的链数量（探针/插件面板可用）。
  global.__dshLlmStatesReport = function () {
    var out = [];
    for (var key in llmStates) {
      if (!Object.prototype.hasOwnProperty.call(llmStates, key)) continue;
      out.push({
        handleId: key,
        queued: llmStates[key].queue.length,
        wantInput: llmStates[key].wantInput === true,
        done: llmStates[key].done === true,
      });
    }
    return out;
  };

  global.__dshExtendContext = extendContext;
  global.__dshCtxReport = report;
  // 唯一的 slug 实现：ctx-data.js 发布包装组件时用它，宿主/探针/Dart 侧
  // 推导 __dshSlots.<x> 时也必须是同一条规则，否则路径对不上。
  global.__dshSlotSlug = slotSlug;
  if (typeof global.__dshRegister === 'function') {
    global.__dshRegister('dsh/ctx-compat', function (module) {
      module.exports = { extendContext: extendContext, report: report };
    });
  }
  if (typeof module === 'object' && module !== null && module.exports) {
    module.exports = { extendContext: extendContext, report: report };
  }
})(typeof globalThis !== 'undefined' ? globalThis : this);
