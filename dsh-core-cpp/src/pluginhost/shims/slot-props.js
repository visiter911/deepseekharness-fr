// SPDX-License-Identifier: Apache-2.0
// src/pluginhost/shims/slot-props.js —— 槽位组件的「全局标准 kit」与 provideRoot 汇总。
//
// 原版渲染一个 slot 条目时，组件拿到的 props 由四份合成：
//   1) owner props（父组件 renderSlot 调用点传入，例如 conversation 节点的 `node`）；
//   2) 全局标准 kit（GlobalStandardProps：useRemoteAccess / useResource / useSessions /
//      usePanelInfo / useWorkspaces / useContextMenu / useSessionStatus …），
//      由各域插件通过 ctx.slots.provideRoot({hooks, keyedHooks, props}) 贡献；
//   3) 会话标准 kit（SessionStandardProps：useSession / useProjection / sessionId …）；
//   4) 注册项自己的 inject(sessionId) 返回值 + hooks 折叠成 use<Name>。
//
// 本宿主以前只做了第 4 份，于是 ui-sidebar 的 HeaderLeadingControls 在渲染里
// 第一句 useRemoteAccess("session/create") 就 "not a function"。这个文件补上 2、3 两份，
// 并把 provideRoot 的贡献真的收集起来（以前只记录、不消费）。
//
// 语义边界（明确的退化）：
//   * 没有宿主域插件提供某个 hook 时，用「恒空/恒允许」的稳定源兜底 —— 组件因此
//     能渲染出骨架，而不是崩在第一条 hook 上；
//   * 访问控制类 hook（useRemoteAccess/useSessionAccess/useWorkspaceAccess）兜底为
//     true（本宿主不实现 peer 授权表）；
//   * keyedHooks 按 key 调工厂，工厂返回同一个源就复用（原版契约）。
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
    if (runtime === null) throw new Error('slot-props shim: no module system is available');
    return runtime(name);
  }

  function ReactApi() {
    if (global.__dshReact !== undefined) return global.__dshReact;
    return requireShim('react');
  }

  /// pluginId -> { hooks: {}, keyedHooks: {}, props: {} }：provideRoot 的累计贡献。
  /// 键按插件隔离（每个插件的 ctx.slots 是独立门面，与原版一个插件一份 ctx 一致）。
  var contributions = global.__dshSlotContributions || (global.__dshSlotContributions = {});

  function ensure(pluginId) {
    var id = typeof pluginId === 'string' && pluginId.length > 0 ? pluginId : '(anonymous)';
    if (contributions[id] === undefined) {
      contributions[id] = { hooks: {}, keyedHooks: {}, props: {}, order: [] };
    }
    return contributions[id];
  }

  /// 把一次 provideRoot 的贡献装进登记表，返回撤销函数（原版契约：返回 disposer）。
  function attachContribution(pluginId, contribution) {
    if (contribution === null || contribution === undefined || typeof contribution !== 'object') {
      return function () {};
    }
    var rec = ensure(pluginId);
    var added = { hooks: [], keyedHooks: [], props: [] };
    var name;
    if (contribution.hooks) {
      for (name in contribution.hooks) {
        if (!hasOwn.call(contribution.hooks, name)) continue;
        rec.hooks[name] = contribution.hooks[name];
        added.hooks.push(name);
      }
    }
    if (contribution.keyedHooks) {
      for (name in contribution.keyedHooks) {
        if (!hasOwn.call(contribution.keyedHooks, name)) continue;
        rec.keyedHooks[name] = contribution.keyedHooks[name];
        added.keyedHooks.push(name);
      }
    }
    if (contribution.props) {
      for (name in contribution.props) {
        if (!hasOwn.call(contribution.props, name)) continue;
        rec.props[name] = contribution.props[name];
        added.props.push(name);
      }
    }
    return function () {
      for (var i = 0; i < added.hooks.length; i++) delete rec.hooks[added.hooks[i]];
      for (var j = 0; j < added.keyedHooks.length; j++) delete rec.keyedHooks[added.keyedHooks[j]];
      for (var k = 0; k < added.props.length; k++) delete rec.props[added.props[k]];
    };
  }

  // ---------------------------------------------------------- 兜底观测源
  //
  // 兜底源必须**身份稳定**：useSyncExternalStore 每次渲染拿到的 subscribe/
  // getSnapshot 身份一变就会取消订阅再重订阅（原版契约要求同一事实返回同一引用）。
  // 所以每个「事实」只建一份，值恒为 undefined（缺省）或显式的常量。

  var constantSources = {};
  function constantSource(name, value) {
    if (constantSources[name] !== undefined) return constantSources[name];
    var source = {
      getSnapshot: function () { return value; },
      subscribe: function () { return function () {}; },
    };
    constantSources[name] = source;
    return source;
  }

  /// 把一个裸观测源绑成选择器 hook（与 web-react 的 observableHook 同语义，
  /// 但按 (源, 选择器) 现算，不引入缓存键，免得源被替换后读到旧值）。
  function selectorHook(source) {
    return function (selector, isEqual) {
      var React = ReactApi();
      var snapshot = React.useSyncExternalStore(source.subscribe, source.getSnapshot, source.getSnapshot);
      if (typeof selector !== 'function') return snapshot;
      var selected = selector(snapshot);
      // 自定义相等只在同一 fiber 内稳定（用 ref 记住上次值），否则每次渲染都返回新对象。
      var ref = React.useRef(undefined);
      var has = React.useRef(false);
      if (!has.current) { has.current = true; ref.current = selected; return selected; }
      if (typeof isEqual === 'function') {
        if (isEqual(ref.current, selected)) return ref.current;
      } else if (Object.is(ref.current, selected)) {
        return ref.current;
      }
      ref.current = selected;
      return selected;
    };
  }

  /// 访问控制类 hook 的兜底：恒 true（本宿主没有 peer 授权表）。
  function allowAll(action) { return true; }

  function noop() {}
  function noopSubscribe() { return noop; }

  // ---------------------------------------------- 结构等价的空快照
  //
  // 「本宿主读不到这份数据」不等于「这份数据的形状不存在」。组件拿到 undefined
  // 会在第一句就崩（`chat.nodes.get(...)`、`session.running`、
  // `policy.foldCompletedTurns`），而拿到**同形状的空快照**会走原版自己的空态
  // 分支 —— 那正是「没有会话 / 没有消息」时它本来就该走的路。
  //
  // 下面每份都按原版契约逐字段给出（ChatSnapshot / ConversationSnapshot /
  // InputState / SessionSnapshot / ChatPresentationPolicy），字段名与默认值取自
  // packages/client 的 contract 文件；缺字段同样是崩因，所以宁可写全。

  var EMPTY_LIST = [];

  /// 单项观测源：值恒 undefined（None 语义，如「这一类节点还没有」）。
  var EMPTY_NODE_SOURCE = { getSnapshot: function () { return undefined; }, subscribe: noopSubscribe };
  var EMPTY_FALSE_SOURCE = { getSnapshot: function () { return false; }, subscribe: noopSubscribe };
  var EMPTY_LIST_SOURCE = { getSnapshot: function () { return EMPTY_LIST; }, subscribe: noopSubscribe };
  var EMPTY_COUNT_SOURCE = { getSnapshot: function () { return 0; }, subscribe: noopSubscribe };
  var EMPTY_NULL_SOURCE = { getSnapshot: function () { return null; }, subscribe: noopSubscribe };

  /// 空 Chat 快照（ui-chat contract/snapshot.ts:111-118 + 其 EMPTY_CHAT_SNAPSHOT）。
  ///
  /// 为什么不能只给 { messages: [] }：ui-chat 的 ChatView 第一句是
  /// `useChat(s => s.order)`，随后读 `s.nodes`、`s.navigation.items()`、
  /// `s.timeline`、`s.legacy.nodes`、`s.turnProcesses`（store）。少一个成员
  /// 就是一次 TypeError，而不是一个空对话。
  function emptyChatSnapshot() {
    return {
      order: EMPTY_LIST,
      nodes: {
        get: function () { return undefined; },
        source: function () { return EMPTY_NODE_SOURCE; },
        bottomSource: function () { return EMPTY_FALSE_SOURCE; },
        turnDataSource: function () { return EMPTY_LIST_SOURCE; },
        processSource: function () { return EMPTY_NODE_SOURCE; },
        values: function () { return EMPTY_LIST; },
      },
      locations: {
        getTurn: function () { return EMPTY_LIST; },
        getStep: function () { return EMPTY_LIST; },
      },
      navigation: { items: function () { return EMPTY_LIST; } },
      timeline: { turnOrder: EMPTY_LIST, turns: new Map() },
      legacy: {
        nodes: EMPTY_LIST,
        turnTimings: new Map(),
        turnEnds: new Map(),
        partial: null,
        runningCalls: EMPTY_LIST,
      },
    };
  }

  /// 空 Conversation 快照（ui-conversation contract/snapshot.ts:6-15）。
  function emptyConversationSnapshot() {
    return {
      views: {
        get: function () { return undefined; },
        grouped: function () { return undefined; },
      },
      activeTargets: new Set(),
    };
  }

  /// 空 InputState（ui-conversation contract/input.ts:319-339）。
  function emptyInputState() {
    return {
      draft: '',
      attachmentIds: EMPTY_LIST,
      draftRev: 0,
      phase: 'plain',
      occurrences: EMPTY_LIST,
      queue: EMPTY_LIST,
      // 0.0.1-rc.x 的 InputState 用 imageIds（InputBar 读 input.imageIds 并交给
      // ConversationService.draftImages 迭代），1.x 改名 attachmentIds。
      // 两个名字都给：任何一个版本读到的都是「没有附件」这个真实值。
      imageIds: EMPTY_LIST,
    };
  }

  /// 空 SessionSnapshot（api/session-controller contract/snapshot.ts:69-94）。
  ///
  /// openState 取 'open' 而不是 'cold'：本宿主只有「会话存在/不存在」，没有惰性
  /// 打开阶段；'open' 让组件走正常渲染分支（'cold' 会让头部整块不画）。
  /// 会话不存在时 ctx-data 的包装组件会用真实快照覆盖这一份，所以这里的值只
  /// 在「没有数据桥 / 会话还没绑上」时可见。
  function emptySessionSnapshot() {
    return {
      sessionId: '',
      pendingSubmissions: EMPTY_LIST,
      running: false,
      subagent: null,
      removed: false,
      openState: 'open',
      openError: null,
      hasMore: false,
      historyWasPartial: false,
      loadingOlder: false,
      historyLoadStatus: 'idle',
      promptError: null,
      blank: true,
      lastAgentError: null,
      promptAttempted: false,
      awaitingFirstTurn: false,
      // 0.0.1-rc.x 的 SessionSnapshot 把待发消息放在 session.queue 里
      // （旧版 QueueDock 读 useSession(s => s.queue)），保留空数组。
      queue: EMPTY_LIST,
      // ui-conversation 把 Conversation 的目标快照 merge 进 SessionSnapshot
      // （contract/slots.ts 的 SessionStandardProps 之外还有会话扩展字段：
      // ChatView 第一句就是 useSession(s => s.chat.order)，StatsLine 读
      // s.chat.legacy.nodes）。缺 chat 就是 "reading 'order' of undefined"。
      chat: emptyChatSnapshot(),
      // Shell 阶段（blank / engaging / active）：ConversationSessionHeader 的
      // useSession(s => s.composerPhase) 用它决定是否隐藏整块头部。
      composerPhase: 'blank',
    };
  }

  /// 给任意 SessionSnapshot 补齐 ui-conversation 依赖的扩展字段（chat /
  /// composerPhase），已有的一律保留。
  ///
  /// 为什么集中在这里：原版由 ui-conversation 在装配期 merge 进会话快照，
  /// 本宿主两处都要用（slot-props 的兜底、ctx-data 的真实快照），分开实现会
  /// 漂移成两套字段。
  /// @param snapshot - 真实或空的 SessionSnapshot；undefined / null 原样返回。
  /// @returns 同一个对象（就地补字段，调用方持有引用）。
  function withSessionExtras(snapshot) {
    if (snapshot === null || snapshot === undefined || typeof snapshot !== 'object') return snapshot;
    if (snapshot.chat === undefined || snapshot.chat === null) snapshot.chat = emptyChatSnapshot();
    if (snapshot.composerPhase === undefined) snapshot.composerPhase = 'blank';
    return snapshot;
  }

  /// 空 SessionListState（ui-session sessions/service.ts:62-71）。
  function emptySessionList() {
    return {
      current: undefined,
      ids: EMPTY_LIST,
      byId: {},
      items: EMPTY_LIST,
      phase: 'ready',
      projectionsBySession: {},
      state: 'idle',
      error: null,
    };
  }

  /// 空 presentation policy（ui-chat presentation-policy.ts:8-23，standard 档）。
  function emptyPresentationPolicy() {
    return {
      mode: 'standard',
      collapseTiming: 'completion',
      foldedReplies: 'all',
      foldCompletedTurns: true,
      stepGrouping: 'collapsed',
      liveProcessDetail: true,
      settledReasoningPreview: true,
    };
  }

  /// 共享的「空 store」：DetailsPanel / ConversationSession / ChatView 都读它。
  ///
  /// 原版这些组件读的是注册时声明的 store（chatStore / conversationStore），
  /// 本宿主没有 store 运行时接线，所以给一份**同形状**的可写快照：读到的 selection
  /// 是 null（= 没有选中项）、view 是 null（= 默认视图）、turnProcesses 空（= 全折叠
  /// 都按默认策略）。actions 是 Proxy：任何 `actions.setXxx(...)` 都成功返回
  /// undefined —— 交互无效但不崩，符合「先能渲染」的验收口径。
  var EMPTY_STORE_STATE = {
    selection: null,
    turnProcesses: EMPTY_LIST,
    view: null,
    viewRequest: null,
    unfolded: EMPTY_LIST,
    draft: { text: '', occurrences: EMPTY_LIST, quotes: EMPTY_LIST, attachmentIds: EMPTY_LIST },
  };

  function createEmptyStore() {
    var listeners = [];
    var state = EMPTY_STORE_STATE;
    var source = {
      getSnapshot: function () { return state; },
      subscribe: function (fn) {
        listeners.push(fn);
        return function () {
          var at = listeners.indexOf(fn);
          if (at >= 0) listeners.splice(at, 1);
        };
      },
    };
    var noopActions = new Proxy({}, {
      get: function (target, name) {
        if (typeof name !== 'string') return undefined;
        if (name === 'then') return undefined;
        return noop;
      },
    });
    return { source: source, actions: noopActions };
  }

  /// 每个插件一份的空 store（身份稳定：同一插件内两个组件读同一个 store）。
  function emptyStoreFor(pluginId) {
    var rec = ensure(pluginId);
    if (rec.emptyStore === undefined) rec.emptyStore = createEmptyStore();
    return rec.emptyStore;
  }

  /// 会话列表观测源：空壳字段 + 真实 jobsBySession 面。
  ///
  /// 为什么不是纯常量：ui-jobs 0.0.1-rc.x 的 JobListAction 读
  ///    useSessions(state => state.jobsBySession[sessionId])
  /// 而 useSessions 在没有 ui-session 的 provideRoot 时落到本文件的兜底源。
  /// 只给空壳字段时 state.jobsBySession 是 undefined，选择器里就是
  /// "Cannot read properties of undefined (reading '<sessionId>')"，
  /// 整个会话头部动作条被打掉。
  ///
  /// 数据从 ctx-data 的 jobs 源现取（与 ctx.jobs 同一份行缓存，不另开轮询）。
  /// 引用只在行集合变化时换新，满足 useSyncExternalStore 的同一引用要求。
  function liveSessionsSource() {
    var shell = emptySessionList();
    var lastSignature = null;
    var lastSnapshot = null;
    return {
      getSnapshot: function () {
        var rows = {};
        var data = global.__dshCtxData;
        if (data !== null && data !== undefined &&
            typeof data.jobsSourceForEvaluation === 'function') {
          var source = data.jobsSourceForEvaluation();
          if (source !== null && source !== undefined && typeof source.composeAll === 'function') {
            try { rows = source.composeAll() || {}; } catch (error) { rows = {}; }
          }
        }
        var keys = Object.keys(rows);
        var signature = keys.map(function (key) {
          return key + ':' + ((rows[key] || []).length);
        }).join('|');
        if (lastSnapshot === null || signature !== lastSignature) {
          var merged = {};
          for (var key in shell) {
            if (hasOwn.call(shell, key)) merged[key] = shell[key];
          }
          merged.jobsBySession = rows;
          lastSignature = signature;
          lastSnapshot = merged;
        }
        return lastSnapshot;
      },
      subscribe: function () { return function () {}; },
    };
  }

  /// 已知全局标准 hook 的兜底值。键是标准名（不加 use 前缀）。
  var DEFAULT_SOURCES = {
    sessions: liveSessionsSource(),
    sessionRetainInfo: constantSource('sessionRetainInfo', { referenceCount: 0, retainedBy: {} }),
    sessionStatus: constantSource('sessionStatus', new Map()),
    panelInfo: constantSource('panelInfo', { activePanelId: null }),
    workspaces: constantSource('workspaces', { items: [], phase: 'ready' }),
    resource: constantSource('resource', { status: 'none' }),
    contextMenu: constantSource('contextMenu', { getTriggerProps: function () { return {}; } }),
    // 会话级单 slot 的数据面（ui-chat / ui-conversation）：
    // chat / conversation / input / details 都必须有**结构**，不是 undefined。
    chat: constantSource('chat', emptyChatSnapshot()),
    conversation: constantSource('conversation', emptyConversationSnapshot()),
    input: constantSource('input', emptyInputState()),
    details: constantSource('details', { selection: null, material: null }),
    session: constantSource('session', emptySessionSnapshot()),
    presentation: constantSource('presentation', emptyPresentationPolicy()),
    transcriptView: constantSource('transcriptView', 'standard'),
    connectionState: constantSource('connectionState', 'connected'),
    interactionIds: constantSource('interactionIds', EMPTY_LIST),
    composerBlock: constantSource('composerBlock', undefined),
    inputActions: { attach: noop, submit: noop, setDraft: noop, removeAttachment: noop, addAttachment: noop },
  };

  /// 标准名 -> use<Name> 的 prop 名（与 ui-slots 的 standardHookPropName 一致）。
  function hookPropName(name) {
    return 'use' + String(name).charAt(0).toUpperCase() + String(name).slice(1);
  }

  /// 造一份全局标准 kit（hooks + keyedHooks + props）。
  ///
  /// 顺序：先把兜底源铺开（组件一定拿得到 hook），再用插件自己的 provideRoot 覆盖。
  /// 这样缺哪个域插件都只是「读到空数据」，不是「读到 undefined 的函数」。
  function standardProps(pluginId) {
    var rec = ensure(pluginId);
    var props = {};
    var name;
    var fallbacks = [
      ['sessions', DEFAULT_SOURCES.sessions],
      ['sessionRetainInfo', DEFAULT_SOURCES.sessionRetainInfo],
      ['sessionStatus', DEFAULT_SOURCES.sessionStatus],
      ['panelInfo', DEFAULT_SOURCES.panelInfo],
      ['workspaces', DEFAULT_SOURCES.workspaces],
      ['resource', DEFAULT_SOURCES.resource],
      ['contextMenu', DEFAULT_SOURCES.contextMenu],
      // 会话级单 slot 的数据面：uic-chat 的 ChatView / DetailsPanel / ApprovalCommand
      // 第一句就是这些 hook，缺一个就 "useChat is not a function"。
      ['chat', DEFAULT_SOURCES.chat],
      ['conversation', DEFAULT_SOURCES.conversation],
      ['input', DEFAULT_SOURCES.input],
      ['details', DEFAULT_SOURCES.details],
      ['session', DEFAULT_SOURCES.session],
      ['presentation', DEFAULT_SOURCES.presentation],
      ['transcriptView', DEFAULT_SOURCES.transcriptView],
      ['connectionState', DEFAULT_SOURCES.connectionState],
      ['interactionIds', DEFAULT_SOURCES.interactionIds],
      ['composerBlock', DEFAULT_SOURCES.composerBlock],
    ];
    for (var i = 0; i < fallbacks.length; i++) {
      props[hookPropName(fallbacks[i][0])] = selectorHook(fallbacks[i][1]);
    }
    for (name in rec.hooks) {
      if (!hasOwn.call(rec.hooks, name)) continue;
      if (rec.hooks[name] === null || rec.hooks[name] === undefined) continue;
      props[hookPropName(name)] = selectorHook(rec.hooks[name]);
    }
    for (name in rec.keyedHooks) {
      if (!hasOwn.call(rec.keyedHooks, name)) continue;
      (function (factory) {
        var cache = new Map();
        props[hookPropName(name)] = function (key, member) {
          var source = cache.get(key);
          if (source === undefined) {
            source = typeof factory === 'function' ? factory(key) : factory;
            if (source !== null && source !== undefined) cache.set(key, source);
          }
          if (source === null || source === undefined) return undefined;
          var hook = selectorHook(source);
          return member === undefined ? hook(undefined) : hook(member);
        };
      })(rec.keyedHooks[name]);
    }
    for (name in rec.props) {
      if (hasOwn.call(rec.props, name)) props[name] = rec.props[name];
    }
    // 会话标准 kit 的兜底。原版这里由 ui-session 的 provide 通道供真值；没有数据
    // 桥时给**结构等价的空快照**（不是 undefined）：组件因此走自己的空态分支。
    // 有数据桥时 ctx-data 的包装组件会用真实实现覆盖它们。
    //
    // useProjection 保持 undefined 是有意的：原版语义里 undefined = 「投影还没到」，
    // 组件（GoalBar / StatsLine）据此走 loading 分支，读到 null 反而会被当成
    // 「没有目标」。这是唯一一个「缺值比空值正确」的 hook。
    props.useProjection = function () { return undefined; };
    props.useSession = selectorHook(DEFAULT_SOURCES.session);
    // store 面：DetailsPanel / ConversationSession / ChatView 都读 props.useStore。
    // 没有 store 运行时接线时给一份空快照 + 空动作表（身份按插件稳定）。
    var emptyStore = emptyStoreFor(pluginId);
    props.useStore = selectorHook(emptyStore.source);
    props.actions = emptyStore.actions;
    props.inputActions = DEFAULT_SOURCES.inputActions;
    // 访问控制类 hook 没有观测源，直接是布尔函数。
    props.useRemoteAccess = allowAll;
    props.useSessionAccess = allowAll;
    props.useWorkspaceAccess = allowAll;
    props.useAccess = allowAll;
    // 渲染子槽位的三种席位。原版由渲染机提供（子槽位没登记时返回 null/fallback，
    // 与这里一致）；缺了它们 ChatView / ReasoningRow / ApprovalCard 都会在第一句
    // 调用处崩成 "renderSlot is not a function"。
    props.renderSlot = noopRenderSlot;
    props.renderSlotChain = noopRenderSlot;
    props.renderFactorySlot = noopRenderSlot;
    // 其余 owner/inject 面里被组件无条件调用的回调（各自是明确的空操作，
    // 语义 = 「本宿主不做这件事」，不是「假装做成了」）。
    props.openView = noop;
    props.openDetails = noop;
    props.closeDetails = noop;
    props.completeViewRequest = noop;
    props.openFile = noop;
    props.openExternalLink = noop;
    props.resolveFilePath = function (path) { return String(path); };
    props.inspectCall = undefined;
    props.forkAt = noop;
    props.dispatchInteraction = function () { return null; };
    props.loadImage = emptyImageLoader;
    props.chatScroll = { save: noop, read: function () { return null; } };
    props.loadOlder = noop;
    props.consumeOlder = function () { return false; };
    props.loadThrough = function () { return Promise.resolve(); };
    props.fileDrag = { start: noop, end: noop, cancel: noop };
    props.fileMentions = function () { return undefined; };
    props.moveDraft = noop;
    props.openWorkspace = function () { return Promise.resolve(); };
    props.startSession = noop;
    props.toggleSidebar = noop;
    props.selectWorkspace = function () { return Promise.resolve(); };
    props.views = { list: function () { return []; }, subscribe: noopSubscribe, version: function () { return 0; } };
    props.bindDraftMirror = noop;
    props.releaseSessionImages = noop;
    props.viewRequest = null;
    return props;
  }

  /// 子槽位渲染席位的退化实现：**返回 null 而不是抛错**。
  ///
  /// 原版语义：子槽位没有登记项 / 没有匹配的 key 时，renderSlot 返回 null，
  /// renderSlotChain 走 fallback。本宿主没有子槽位渲染机，所以对这三种调用
  /// 一律返回 null（chain 的 fallback 也不取：取 fallback 需要在渲染期调用
  /// 调用方闭包，而它们常把 ReactNode 直接返回，语义上等价于「这一格没有内容」）。
  function noopRenderSlot() { return null; }

  /// 图片加载器的空实现：契约要求它返回 Promise（组件会 await），且 peek 存在。
  var emptyImageLoader = (function () {
    var loader = function () { return Promise.resolve(''); };
    loader.peek = function () { return undefined; };
    return loader;
  })();

  /// 会话标准 kit：sessionId + useProjection + useSession。
  ///
  /// projectionSource(sessionId, key) 由调用方（ctx-data 的 binding 面）注入，
  /// 这里只负责把它包成 hook。缺省时 useProjection 恒返回 undefined（加载中）。
  function sessionProps(sessionId, projectionSource) {
    var props = {};
    props.sessionId = sessionId;
    props.useProjection = function (key) {
      var source = typeof projectionSource === 'function'
        ? projectionSource(key)
        : DEFAULT_SOURCES.conversation;
      if (source === null || source === undefined) return undefined;
      return selectorHook(source)(undefined);
    };
    props.useSession = function (selector) {
      var source = DEFAULT_SOURCES.sessions;
      var snapshot = typeof source.getSnapshot === 'function' ? source.getSnapshot() : undefined;
      return typeof selector === 'function' ? selector(snapshot) : snapshot;
    };
    return props;
  }

  /// 包一层 ctx.slots.provideRoot：真的收集贡献（以前只记录不消费）。
  function wrapProvideRoot(ctx, pluginId) {
    var slots = ctx.slots;
    if (slots === null || slots === undefined || typeof slots.provideRoot !== 'function') return;
    if (slots.__dshProvideRootWrapped === true) return;
    var original = slots.provideRoot;
    slots.provideRoot = function (contribution) {
      var disposeAttach = attachContribution(pluginId, contribution);
      var disposeOriginal = original.apply(slots, arguments);
      return function () {
        disposeAttach();
        if (typeof disposeOriginal === 'function') disposeOriginal();
      };
    };
    slots.__dshProvideRootWrapped = true;
  }

  var api = {
    standardProps: standardProps,
    sessionProps: sessionProps,
    hookPropName: hookPropName,
    selectorHook: selectorHook,
    attachContribution: attachContribution,
    contributions: contributions,
    // 结构等价的空快照：ctx-data 的包装组件用它补会话级 inject 面
    // （包装组件拿不到 standardProps 的全部席位时逐项兜底）。
    emptyChatSnapshot: emptyChatSnapshot,
    emptyConversationSnapshot: emptyConversationSnapshot,
    emptyInputState: emptyInputState,
    emptySessionSnapshot: emptySessionSnapshot,
    withSessionExtras: withSessionExtras,
    emptySessionList: emptySessionList,
    emptyPresentationPolicy: emptyPresentationPolicy,
    emptyStore: emptyStoreFor,
    noopRenderSlot: noopRenderSlot,
    noop: noop,
    noopSubscribe: noopSubscribe,
  };

  // 链在 ctx-compat 的 __dshExtendContext 之后：ctx.slots 由它建出来。
  function wrapExtend() {
    var previous = global.__dshExtendContext;
    if (typeof previous !== 'function') return false;
    if (previous.__dshSlotPropsWrapped === true) return true;
    var wrapped = function (ctx, pluginId) {
      var out = previous(ctx, pluginId);
      try { wrapProvideRoot(out === undefined ? ctx : out, pluginId); } catch (error) {
        if (global.console && typeof global.console.error === 'function') {
          global.console.error('[slot-props] provideRoot wrap failed:',
            error && error.message ? error.message : error);
        }
      }
      return out;
    };
    wrapped.__dshSlotPropsWrapped = true;
    global.__dshExtendContext = wrapped;
    return true;
  }

  global.__dshSlotProps = api;
  global.__dshSlotStandardProps = standardProps;
  if (typeof global.__dshRegister === 'function') {
    global.__dshRegister('dsh/slot-props', function (module) { module.exports = api; });
  }
  if (typeof module === 'object' && module !== null && module.exports) module.exports = api;
  wrapExtend();
})(typeof globalThis !== 'undefined' ? globalThis : this);
