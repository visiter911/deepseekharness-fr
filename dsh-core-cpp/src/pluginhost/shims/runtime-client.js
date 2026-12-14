// SPDX-License-Identifier: Apache-2.0
// src/pluginhost/shims/runtime-client.js —— @deepseek-ai/dsh-client-runtime/client 的替身。
//
// 原版包 0.0.1-rc.1 的 lib/client.js（449 KB）共导出 35 个运行期名字（逐个
// 从构建产物的 exports.X = 提取）。本文件**全部导出**，按实现质量分三档：
//
// | 导出 | 档次 | 说明 |
// |---|---|---|
// | createSnapshotStore / defineStore / shallowEqual | 真实现 | 与 client-store 同一套语义（原版也是从 contract/store 导出的同一份） |
// | toAssistantBlocks / toAssistantBlock / emptyAssistantBlock | 真实现 | 逐 case 照抄原版的内容块分类 |
// | isTokenDelta | 真实现 | 原版的三种 delta 判定 |
// | isAppendSurfaceEvent / isReplacementSurfaceEvent | 真实现 | 依赖 surfaceOp 标记，判定与原版一致 |
// | contextForm / contextProvenance | 真实现 | 原版的字段投影（含 supported forms 白名单） |
// | displayFailureMessage | 真实现 | AUTH -> 固定文案，其余取 message |
// | conversationContextKey | 真实现 | <len>:<kind><id> |
// | workspaceTitleOf / resolveWorkspacePath | 真实现 | 路径 basename / 相对路径拼接 |
// | indexSubagentDescendants | 真实现 | 沿 parentId 链回溯计数 |
// | EMPTY_CHAT_SNAPSHOT | 真实现 | 空 Chat 目标的同形状常量 |
// | SessionCreateError / WorkspaceCreateError / DirectoryBrowseError | 真实现 | 同名 Error 子类（instanceof 判别有效） |
// | scopeOf / createScope | 退化 | 用 Symbol 标签读 ctx 上的会话作用域；createScope 不挂 cordis fiber |
// | bindSettingsScope / SettingsScopeController | 退化 | 保留「队列化读写 + 代次抑制」契约，走 connection.api.settings |
// | SlotsService | 半实现 | 委托 ui-slots 的 SlotCore（注册/查询真语义）；install/renderSlot 只登记渲染器 |
// | SessionsService / WorkspacesService / SessionHistoryService | 退化 | 结构等价壳：方法齐、快照恒定空、不抛 |
// | ConversationEventRegistry / ConversationViewRegistry / ConversationLocationIndex / ConversationNodeAssembler | 退化 | 只做 register/lookup 的注册表 |
// | SessionProvideChannel / PendingWait | 退化 | 数据载体（字段齐、构造签名同原版） |
// | apply / inject | 退化 | 只补缺服务，不建连接流 |
//
// 明确没做：连接流（connection stream）、会话对象图、投影 store、真实 RPC。
// 这些属于宿主（Dart/PluginHost）的责任，本文件只保证插件 apply 阶段的读取不抛。
(function (global) {
  'use strict';

  var hasOwn = Object.prototype.hasOwnProperty;

  function requireOrNull(name) {
    var runtime = typeof global.__dshRequire === 'function'
      ? global.__dshRequire
      : (typeof require === 'function' ? require : null);
    if (runtime === null) return null;
    try { return runtime(name); } catch (error) { return null; }
  }

  // ------------------------------------------------------- store 契约（真实现）

  var memoryStorage = new Map();

  function shallowEqual(a, b) {
    if (Object.is(a, b)) return true;
    if (a === null || b === null || typeof a !== 'object' || typeof b !== 'object') return false;
    var keys = Object.keys(a);
    if (keys.length !== Object.keys(b).length) return false;
    for (var i = 0; i < keys.length; i++) {
      if (!hasOwn.call(b, keys[i]) || !Object.is(a[keys[i]], b[keys[i]])) return false;
    }
    return true;
  }

  /// createSnapshotStore(init, opts?) -> { getSnapshot, subscribe, update, set }
  ///
  /// 与原版一致的三点：update 的 mutator 直接改 state（无 immer draft）、
  /// 通知同步、persist 走内存 Map（宿主没有 localStorage）。
  function createSnapshotStore(init, opts) {
    var state = init;
    var listeners = [];
    var persistName = opts && opts.persist && opts.persist.name ? opts.persist.name : null;
    if (persistName !== null && memoryStorage.has(persistName)) state = memoryStorage.get(persistName);
    function save() { if (persistName !== null) memoryStorage.set(persistName, state); }
    function notify() {
      var snapshot = listeners.slice();
      for (var i = 0; i < snapshot.length; i++) {
        try { snapshot[i](); } catch (error) {
          if (global.console && typeof global.console.error === 'function') {
            global.console.error('[runtime-client] subscriber failed:', error && error.message ? error.message : error);
          }
        }
      }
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
      set: function (next) { state = next; save(); notify(); },
    };
  }

  /// defineStore({ init, persist?, actions }) -> { spec, create(scopeKey) }
  function defineStore(decl) {
    var spec = decl || {};
    return {
      spec: spec,
      create: function (scopeKey) {
        var persistKey = spec.persist === undefined
          ? null
          : (scopeKey === undefined ? spec.persist : spec.persist + '.' + scopeKey);
        var store = createSnapshotStore(
          typeof spec.init === 'function' ? spec.init() : {},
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
          clearPersisted: function () { if (persistKey !== null) memoryStorage.delete(persistKey); },
        };
      },
    };
  }

  // ----------------------------------------------------- 作用域标签（退化）

  var kScope = typeof Symbol === 'function' ? Symbol('dsh.client.scope') : '__dshClientScope';

  /// scopeOf(ctx)：读最近的会话作用域标签（根 ctx 上是 undefined）。
  function scopeOf(ctx) {
    if (ctx === null || ctx === undefined) return undefined;
    return ctx[kScope];
  }

  /// createScope(ctx, key)：给 ctx 打上会话标签。
  ///
  /// 原版会挂一个 cordis fiber 并装事件过滤器；宿主没有 fiber 拓扑，所以只做
  /// 标签 + 一个带 get/set 的轻壳（有 ctx.extend 就借它，否则打在原对象上）。
  function createScope(ctx, key) {
    var tag = {};
    tag[kScope] = key;
    var scoped = ctx;
    if (ctx !== null && ctx !== undefined && typeof ctx.extend === 'function') {
      try { scoped = ctx.extend(tag); } catch (error) { scoped = ctx; }
    }
    if (scoped === ctx && scoped !== null && scoped !== undefined) scoped[kScope] = key;
    return { fiber: undefined, ctx: scoped };
  }

  // ------------------------------------------------------ 内容块分类（真实现）

  /// core ContentBlock[] -> UI AssistantBlock[]。
  function toAssistantBlocks(content) {
    if (!Array.isArray(content)) return [];
    var out = new Array(content.length);
    for (var i = 0; i < content.length; i++) out[i] = toAssistantBlock(content[i]);
    return out;
  }

  /// 单块分类：text / reasoning / image / tool-call，其余落 other。
  function toAssistantBlock(block) {
    if (block === null || typeof block !== 'object') return { kind: 'other', block: block };
    switch (block.type) {
      case 'text': return { kind: 'text', text: block.text };
      case 'reasoning': return { kind: 'reasoning', text: block.text };
      case 'image': return { kind: 'image', attachment: block.attachment };
      case 'tool-call': return {
        kind: 'tool-call',
        callId: String(block.id),
        name: block.name,
        argsRaw: block.arguments,
      };
      default: return { kind: 'other', block: block };
    }
  }

  /// 流式块的初始形态（准备接收 delta）。
  function emptyAssistantBlock(blockType) {
    switch (blockType) {
      case 'text': return { kind: 'text', text: '' };
      case 'reasoning': return { kind: 'reasoning', text: '' };
      case 'tool-call': return { kind: 'tool-call', callId: '', name: '', argsRaw: '' };
      default: return { kind: 'other', block: null };
    }
  }

  /// 这个 chunk 是否携带可见输出（首 token 判定用）。
  function isTokenDelta(chunk) {
    if (chunk === null || typeof chunk !== 'object') return false;
    switch (chunk.type) {
      case 'text-delta':
      case 'reasoning-delta': return chunk.text !== '';
      case 'tool-call-delta': return chunk.argumentsDelta !== '' || chunk.name !== undefined;
      default: return false;
    }
  }

  // -------------------------------------------------- 表面事件判定（真实现）

  var SURFACE_EVENT_TYPES = ['user/message', 'assistant/message', 'tool/result'];

  function isSurfaceEligibleType(type) {
    return SURFACE_EVENT_TYPES.indexOf(type) >= 0;
  }

  function isSurfaceEvent(event) {
    if (event === null || typeof event !== 'object') return false;
    if (!isSurfaceEligibleType(event.type)) return false;
    return event.surfaceOp !== undefined;
  }

  function isAppendSurfaceEvent(event) {
    return isSurfaceEvent(event) && event.surfaceOp === 'append';
  }

  function isReplacementSurfaceEvent(event) {
    return isSurfaceEvent(event) && event.surfaceOp !== 'append';
  }

  // ------------------------------------------------ 上下文来源展示（真实现）

  function asRecord(value) {
    return value !== null && typeof value === 'object' && !Array.isArray(value) ? value : null;
  }

  function readString(record, key) {
    var value = record[key];
    return typeof value === 'string' && value.length > 0 ? value : null;
  }

  function collect(source, member, field) {
    var list = source[member];
    if (!Array.isArray(list)) return [];
    var seen = [];
    for (var i = 0; i < list.length; i++) {
      var record = asRecord(list[i]);
      var value = record === null ? null : readString(record, field);
      if (value !== null && seen.indexOf(value) < 0) seen.push(value);
    }
    return seen;
  }

  function joined(names) { return names.length > 0 ? names.join(', ') : null; }

  /// 一条 durable user-message 来源 -> 转录里的角色与生产者名。
  function contextProvenance(source) {
    var record = asRecord(source);
    var kind = record === null ? null : readString(record, 'kind');
    if (record === null || kind === null) return { role: 'inject', label: null };
    switch (kind) {
      case 'session-reference':
        return { role: 'recall', label: joined(collect(record, 'references', 'label')) || kind };
      case 'workspace-instructions':
        return { role: 'inject', label: joined(collect(record, 'changes', 'path')) || kind };
      case 'plugin':
        return { role: 'inject', label: readString(record, 'plugin') || kind };
      case 'skill-invocation':
        return { role: 'inject', label: readString(record, 'name') || kind };
      default:
        return { role: 'inject', label: kind };
    }
  }

  var KNOWN_FORMS = ['instructions', 'catalog', 'snapshot', 'notice', 'relay', 'recall'];

  /// 生产者声明的 form（认不出就返回 null，让它走不透明展示）。
  function contextForm(source) {
    var record = asRecord(source);
    var form = record === null ? null : readString(record, 'form');
    return form !== null && KNOWN_FORMS.indexOf(form) >= 0 ? form : null;
  }

  /// 失败信息转成可展示文案（AUTH 有固定说法）。
  function displayFailureMessage(failure) {
    if (failure === null || typeof failure !== 'object') return String(failure);
    if (failure.code === 'AUTH') return 'API key is invalid';
    return typeof failure.message === 'string' ? failure.message : JSON.stringify(failure);
  }

  /// Definition 局部业务身份的稳定键：<kind 长度>:<kind><id>。
  function conversationContextKey(kind, id) {
    return String(kind.length) + ':' + kind + id;
  }

  // --------------------------------------------------------- 路径（真实现）

  /// 会话 cwd 的展示标题：最后一个非空路径段（两种分隔符都认）。
  function workspaceTitleOf(cwd) {
    if (typeof cwd !== 'string') return '';
    var parts = cwd.replace(/[/\\]+$/, '').split(/[/\\]/);
    var last = parts[parts.length - 1];
    return last === undefined ? '' : last;
  }

  /// 工作区相对路径 -> 宿主可打开的绝对写法。
  function resolveWorkspacePath(cwd, path) {
    if (typeof path !== 'string') return path;
    if (path.charAt(0) === '/' || /^[A-Za-z]:[/\\]/.test(path) || path.slice(0, 2) === '\\\\') return path;
    if (cwd === undefined || cwd === null || cwd === '') return path;
    return cwd.replace(/[/\\]+$/, '') + '/' + path.replace(/^[/\\]+/, '');
  }

  /// 子代理后代索引：沿 subagent 来源链回溯，累计每个祖先的计数。
  function indexSubagentDescendants(summaries) {
    var indexed = new Map();
    var ids = Object.keys(summaries || {});
    for (var i = 0; i < ids.length; i++) {
      var descendant = summaries[ids[i]];
      if (descendant === null || descendant === undefined || descendant.origin !== 'subagent') continue;
      var visited = new Set();
      var current = descendant;
      while (current && current.origin === 'subagent' &&
             current.parentId !== undefined && !visited.has(current.id)) {
        visited.add(current.id);
        var aggregate = indexed.get(current.parentId);
        if (aggregate === undefined) {
          indexed.set(current.parentId, { count: 1, runningCount: descendant.running ? 1 : 0 });
        } else {
          aggregate.count += 1;
          if (descendant.running) aggregate.runningCount += 1;
        }
        // 走到链条上一跳继续累加；同一祖先被多个后裔共享时各自计一次（原版同）。
        var next = summaries[current.parentId];
        if (next === undefined) break;
        current = next;
      }
    }
    return indexed;
  }

  /// 空 Chat 目标：视图构建器注册之前用它占位。
  var EMPTY_LIST = [];
  var EMPTY_CHAT_SNAPSHOT = {
    order: EMPTY_LIST,
    nodes: {
      get: function () { return undefined; },
      values: function () { return EMPTY_LIST; },
    },
    locations: {
      getTurn: function () { return EMPTY_LIST; },
      getStep: function () { return EMPTY_LIST; },
    },
    timeline: {
      turnOrder: EMPTY_LIST,
      turns: new Map(),
    },
    legacy: {
      nodes: EMPTY_LIST,
      turnTimings: new Map(),
      turnEnds: new Map(),
      partial: null,
      runningCalls: EMPTY_LIST,
    },
  };

  // ------------------------------------------------------- 错误类（真实现）

  function makeErrorClass(name) {
    function Ctor(message) {
      this.name = name;
      this.message = message === undefined ? '' : String(message);
      var stack = new Error(this.message).stack;
      if (stack !== undefined) this.stack = stack;
    }
    Ctor.prototype = Object.create(Error.prototype);
    Ctor.prototype.constructor = Ctor;
    return Ctor;
  }

  var SessionCreateError = makeErrorClass('SessionCreateError');
  var WorkspaceCreateError = makeErrorClass('WorkspaceCreateError');
  var DirectoryBrowseError = makeErrorClass('DirectoryBrowseError');

  /// PendingWait：一个待响应交互的不可变展示面 + 回执通道。
  function PendingWait(kind, rpcId, sessionId, payload, respond) {
    this.kind = kind;
    this.key = (kind === 'approval' ? 'a' : 'q') + ':' + rpcId;
    this.sessionId = sessionId;
    this.payload = payload;
    this.rpcId = rpcId;
    this._respond = respond;
    this.settled = false;
  }
  PendingWait.prototype.respond = function respond(result) {
    if (this.settled === true) throw new Error('pending wait ' + this.key + ' is already settled');
    if (typeof this._respond === 'function') {
      return this._respond({ type: 'client-response', rpcId: this.rpcId, result: result });
    }
    return undefined;
  };
  PendingWait.prototype.markSettled = function markSettled() { this.settled = true; };
  // -------------------------------------------------- 服务壳（退化实现）

  /// SlotsService：原版把它做成 cordis Service 并委托 SlotCore。
  ///
  /// 这里同样委托 ui-slots 的 SlotCore（装了 shim 就是真语义）：register /
  /// entries / spec / subscribe / getVersion 全走 SlotCore；install/renderSlot
  /// 只登记渲染器（渲染机在宿主侧）。
  function SlotsService(ctx) {
    var slots = requireOrNull('@deepseek-ai/dsh-client-ui-slots');
    this.ctx = ctx;
    this.name = 'slots';
    this._core = slots !== null && slots.SlotCore !== undefined ? new slots.SlotCore() : null;
    this._renderer = undefined;
    this._locale = undefined;
    if (this._core !== null) {
      var self = this;
      this._core.onMutate(function (key) {
        if (ctx !== null && ctx !== undefined && typeof ctx.emit === 'function') {
          try { ctx.emit('slots/changed', key); } catch (error) { /* 事件桥失败不影响注册表 */ }
        }
      });
    }
  }
  SlotsService.prototype.register = function register(options, component) {
    if (this._core === null) return function () {};
    var core = this._core;
    var ctx = this.ctx;
    var dispose = core.register(options, component);
    if (ctx !== null && ctx !== undefined && typeof ctx.effect === 'function') {
      try { ctx.effect(function () { return dispose; }); } catch (error) { /* 无 fiber：忽略 */ }
    }
    return dispose;
  };
  SlotsService.prototype.inject = function inject(key, callback) {
    if (this._core === null) {
      try { return callback(); } catch (error) { return function () {}; }
    }
    if (this._core.specDynamic(key) === undefined) return function () {};
    try { return callback(); } catch (error) { return function () {}; }
  };
  SlotsService.prototype.install = function install(renderer) { this._renderer = renderer; };
  SlotsService.prototype.installLocale = function installLocale(face) { this._locale = face; };
  SlotsService.prototype.renderSlot = function renderSlot(key, owner) {
    if (this._renderer === undefined) return null;
    return this._renderer.renderRoot(this, owner);
  };
  SlotsService.prototype.pruneStoreScope = function pruneStoreScope() {};
  SlotsService.prototype.entries = function entries(key) {
    return this._core === null ? [] : this._core.entries(key);
  };
  SlotsService.prototype.spec = function spec(key) {
    return this._core === null ? undefined : this._core.spec(key);
  };
  SlotsService.prototype.subscribe = function subscribe(key, fn) {
    return this._core === null ? function () {} : this._core.subscribe(key, fn);
  };
  SlotsService.prototype.getVersion = function getVersion(key) {
    return this._core === null ? 0 : this._core.getVersion(key);
  };

  /// 一个恒定快照的可观察源（宿主注入真实源之后由宿主覆盖）。
  function emptyObservable(snapshot) {
    return {
      getSnapshot: function () { return snapshot; },
      subscribe: function () { return function () {}; },
    };
  }

  /// SessionsService：结构等价壳。真实数据在宿主，这里只保证「读得到、调不抛」。
  ///
  /// list 的两个成员：
  ///   * 外壳字段（byId / order / phase …）—— 本文件自己维护，恒定空；
  ///   * \`jobsBySession\` —— 由 ctx-data.js 的真实 jobs 源现算并入。
  ///
  /// 为什么 jobsBySession 必须在这里：ui-jobs 0.0.1-rc.3 的 JobListAction 读的是
  ///   \`useSessions(state => state.jobsBySession[sessionId])\`
  /// 而 useSessions 绑定的是**本类的 list**（web-react 的 rootStandardProps），
  /// 不是 ctx.sessions.list。ctx-data 的 makeSessions 是另一条链路，改它没用。
  /// 少了这个键，选择器里的 state.jobsBySession 就是 undefined，
  /// "cannot read property of undefined" 会把整个会话头部动作条打掉。
  function SessionsService(ctx) {
    this.ctx = ctx;
    this.name = 'sessions';
    this._shell = { byId: {}, order: [], current: undefined, phase: 'idle' };
    this._lastJobs = null;
    this._lastSignature = null;
    this._lastMerged = null;
    var self = this;
    this.list = {
      getSnapshot: function () {
        var rows = jobsRowsFromHost();
        var signature = Object.keys(rows).map(function (key) {
          return key + ':' + (rows[key] || []).length;
        }).join('|');
        if (self._lastMerged === null || signature !== self._lastSignature) {
          var merged = {};
          for (var key in self._shell) {
            if (hasOwn.call(self._shell, key)) merged[key] = self._shell[key];
          }
          merged.jobsBySession = rows;
          self._lastSignature = signature;
          self._lastMerged = merged;
        }
        return self._lastMerged;
      },
      subscribe: function () { return function () {}; },
    };
    this.currentProvideInfo = emptyObservable({ sessionId: undefined, hooks: {}, props: {} });
  }

  /// 从 ctx-data 的真实 jobs 源取 \`{sessionId: JobView[]}\`。
  ///
  /// 拿不到就回空表 —— 组件画「没有后台作业」，而不是崩。这里不做缓存：
  /// ctx-data 的 makeJobs 自己按 K_REFRESH_MS 记账，同一帧多次调用只会打一次 RPC。
  function jobsRowsFromHost() {
    var data = global.__dshCtxData;
    if (data === null || data === undefined) return {};
    var source = data.jobsSourceForEvaluation;
    if (typeof source !== 'function') return {};
    try {
      var jobs = source();
      if (jobs !== null && jobs !== undefined && typeof jobs.composeAll === 'function') {
        return jobs.composeAll();
      }
    } catch (error) {
      return {};
    }
    return {};
  }
  SessionsService.prototype.binding = function binding() { return undefined; };
  SessionsService.prototype.resolve = function resolve() { return undefined; };
  SessionsService.prototype.require = function requireSession() {
    throw new Error('sessions.require: no session is available in the QuickJS plugin host');
  };
  SessionsService.prototype.listScopes = function listScopes() { return []; };
  SessionsService.prototype.provideInfo = function provideInfo() { return undefined; };
  SessionsService.prototype.maybeProvideInfo = function maybeProvideInfo() { return undefined; };
  SessionsService.prototype.open = function open() { return Promise.resolve(undefined); };
  SessionsService.prototype.fork = function fork() { return Promise.resolve(undefined); };
  SessionsService.prototype.create = function create() {
    return Promise.reject(new SessionCreateError('session creation is not wired in the QuickJS plugin host'));
  };
  SessionsService.prototype.scope = function scope() { return undefined; };
  SessionsService.prototype.provide = function provide() { return function () {}; };
  SessionsService.prototype.subscribe = function subscribe() { return function () {}; };
  SessionsService.prototype.getSnapshot = function getSnapshot() {
    return { phase: 'idle', order: [], byId: {} };
  };

  /// WorkspacesService：同上。
  function WorkspacesService(ctx) {
    this.ctx = ctx;
    this.name = 'workspaces';
    this.list = emptyObservable({ phase: 'idle', order: [], byId: {} });
  }
  WorkspacesService.prototype.openPath = function openPath() { return Promise.resolve(undefined); };
  WorkspacesService.prototype.open = function open() { return Promise.resolve(undefined); };
  WorkspacesService.prototype.create = function create() {
    return Promise.reject(new WorkspaceCreateError('workspace creation is not wired in the QuickJS plugin host'));
  };
  WorkspacesService.prototype.browse = function browse() {
    return Promise.reject(new DirectoryBrowseError('directory browsing is not wired in the QuickJS plugin host'));
  };
  WorkspacesService.prototype.connect = function connect() { return Promise.resolve(undefined); };
  WorkspacesService.prototype.subscribe = function subscribe() { return function () {}; };
  WorkspacesService.prototype.getSnapshot = function getSnapshot() {
    return { phase: 'idle', order: [], byId: {} };
  };

  /// SessionHistoryService：只读历史源（退化：无宿主回填）。
  function SessionHistoryService(ctx) {
    this.ctx = ctx;
    this.name = 'sessionHistory';
  }
  SessionHistoryService.prototype.load = function load() { return Promise.resolve(undefined); };
  SessionHistoryService.prototype.handleDisconnected = function handleDisconnected() {};
  SessionHistoryService.prototype.source = function source() { return undefined; };
  SessionHistoryService.prototype.subscribe = function subscribe() { return function () {}; };
  SessionHistoryService.prototype.getSnapshot = function getSnapshot() {
    return { phase: 'idle', entries: [] };
  };

  /// SessionProvideChannel：会话标准 kit 的「提供者通道」。
  ///
  /// 原版把各插件 provide 的 hooks/props 合成 provideInfo；宿主没有这套合成
  /// 逻辑，所以这里退化成「登记但不发布」，provideInfo 恒定空 roster。
  function SessionProvideChannel() {
    this.currentProvideInfo = emptyObservable({ sessionId: undefined, hooks: {}, props: {} });
    this.maybeInfo = { sessionId: undefined, hooks: {}, props: {} };
    this.contributions = new Map();
  }
  SessionProvideChannel.prototype.materializeInfo = function materializeInfo(binding) {
    return binding === undefined
      ? this.maybeInfo
      : { sessionId: binding.id, hooks: {}, props: {} };
  };
  SessionProvideChannel.prototype.provide = function provide(key, contribution) {
    this.contributions.set(key, contribution);
    var self = this;
    return function () { self.contributions.delete(key); };
  };

  /// 两个 Conversation 注册表：register / lookup / unregister 的注册表语义。
  function ConversationDefinitionRegistry() {
    this.definitions = new Map();
  }
  ConversationDefinitionRegistry.prototype.registerDefinition =
    function registerDefinition(target, definition, duplicateMessage) {
      if (this.definitions.has(target)) {
        throw new Error(duplicateMessage === undefined
          ? 'conversation definition "' + target + '" is already registered'
          : duplicateMessage);
      }
      this.definitions.set(target, definition);
      var self = this;
      return function () { self.definitions.delete(target); };
    };
  ConversationDefinitionRegistry.prototype.get = function get(target) {
    return this.definitions.get(target);
  };
  ConversationDefinitionRegistry.prototype.entries = function entries() {
    return Array.from(this.definitions.entries());
  };
  ConversationDefinitionRegistry.prototype.values = function values() {
    return Array.from(this.definitions.values());
  };
  ConversationDefinitionRegistry.prototype.keys = function keys() {
    return Array.from(this.definitions.keys());
  };
  ConversationDefinitionRegistry.prototype.has = function has(target) {
    return this.definitions.has(target);
  };

  function ConversationEventRegistry(ctx) {
    ConversationDefinitionRegistry.call(this);
    this.ctx = ctx;
  }
  ConversationEventRegistry.prototype = Object.create(ConversationDefinitionRegistry.prototype);
  ConversationEventRegistry.prototype.constructor = ConversationEventRegistry;
  ConversationEventRegistry.prototype.register = function register(definition) {
    var target = definition !== null && definition !== undefined && definition.type !== undefined
      ? definition.type : definition;
    return this.registerDefinition(target, definition, 'conversation event is already registered');
  };

  function ConversationViewRegistry(ctx) {
    ConversationDefinitionRegistry.call(this);
    this.ctx = ctx;
  }
  ConversationViewRegistry.prototype = Object.create(ConversationDefinitionRegistry.prototype);
  ConversationViewRegistry.prototype.constructor = ConversationViewRegistry;
  ConversationViewRegistry.prototype.register = function register(definition) {
    var target = definition === undefined || definition === null ? undefined : definition.target;
    return this.registerDefinition(target, definition, 'conversation view target is already registered');
  };

  /// ConversationLocationIndex：位置索引（同一键只能有一个 owner，与原版一致）。
  function ConversationLocationIndex() {
    this.entries = new Map();
  }
  ConversationLocationIndex.prototype.set = function set(owner, key, value) {
    var current = this.entries.get(key);
    if (current !== undefined && current.owner !== owner) {
      throw new Error('conversation Location data "' + key + '" is already owned by ' + current.owner);
    }
    this.entries.set(key, { owner: owner, value: value });
    return current === undefined || current.value !== value;
  };
  ConversationLocationIndex.prototype.get = function get(key) {
    var entry = this.entries.get(key);
    return entry === undefined ? undefined : entry.value;
  };
  ConversationLocationIndex.prototype.remove = function remove(owner, key) {
    var entry = this.entries.get(key);
    if (entry === undefined || entry.owner !== owner) return false;
    this.entries.delete(key);
    return true;
  };

  /// ConversationNodeAssembler：把事件折成 Chat 节点（退化：只保留快照引用）。
  function ConversationNodeAssembler() {
    this.nodes = [];
  }
  ConversationNodeAssembler.prototype.apply = function apply() { return false; };
  ConversationNodeAssembler.prototype.snapshot = function snapshot() { return EMPTY_CHAT_SNAPSHOT; };
  ConversationNodeAssembler.prototype.reset = function reset() { this.nodes = []; };

  // ------------------------------------------------- 设置命名空间（退化实现）

  /// SettingsScopeController：把一个设置命名空间串行化在 store 后面。
  ///
  /// 保留原版的三条契约：读写都排队（tail）、代次抑制旧结果、dispose 等尾部。
  /// 退化点：persistence 为 memory 时不做远端回退；api 缺失时停在 unavailable。
  function SettingsScopeController(api, spec, persistence) {
    this.api = api;
    this.spec = spec || {};
    this.persistence = persistence === undefined ? 'host' : persistence;
    this.tail = Promise.resolve();
    this.readGeneration = 0;
    this.writeGeneration = 0;
    this.disposed = false;
    this.store = createSnapshotStore({
      status: this.persistence === 'host' && api !== undefined ? 'loading' : 'unavailable',
      value: undefined,
      revision: undefined,
      writable: false,
      mode: this.persistence,
    });
  }
  SettingsScopeController.prototype.getSnapshot = function getSnapshot() {
    return this.store.getSnapshot();
  };
  SettingsScopeController.prototype.subscribe = function subscribe(listener) {
    return this.store.subscribe(listener);
  };
  SettingsScopeController.prototype.load = function load() {
    var generation = ++this.readGeneration;
    return this.enqueue(this.read.bind(this, generation));
  };
  SettingsScopeController.prototype.set = function set(field, value) {
    this.readGeneration += 1;
    var generation = ++this.writeGeneration;
    var self = this;
    return this.enqueue(function () {
      return self.writeField(field, value, generation);
    });
  };
  SettingsScopeController.prototype.writeField = async function writeField(field, value, generation) {
    if (this.api === undefined || this.api === null) return;
    var revision = this.getSnapshot().revision;
    var response;
    try {
      response = await this.api.settings.mutate({
        ns: this.spec.namespace,
        ops: [{ op: 'set', path: [field], value: value }],
        expectedRevision: revision === undefined ? undefined : revision,
      });
    } catch (error) {
      if (!this.disposed && generation === this.writeGeneration) await this.read(++this.readGeneration);
      return;
    }
    if (response === undefined || response === null || !response.result || !response.result.ok) {
      if (!this.disposed && generation === this.writeGeneration) await this.read(++this.readGeneration);
      return;
    }
    this.accept(response.result.value, generation === this.writeGeneration);
  };
  SettingsScopeController.prototype.dispose = function dispose() {
    this.disposed = true;
    this.readGeneration += 1;
    this.writeGeneration += 1;
    return this.tail;
  };
  SettingsScopeController.prototype.enqueue = function enqueue(operation) {
    if (this.persistence === 'memory' || this.disposed) return Promise.resolve();
    var self = this;
    var task = this.tail.then(function () {
      if (self.disposed) return undefined;
      return operation();
    });
    this.tail = task.catch(function () {});
    return task;
  };
  SettingsScopeController.prototype.read = async function read(generation) {
    if (this.api === undefined || this.api === null) return;
    var response;
    try {
      response = await this.api.settings.describe({});
    } catch (error) {
      return;
    }
    if (response === undefined || response === null || !response.result || !response.result.ok) return;
    if (this.disposed) return;
    var namespaces = response.result.value.namespaces || [];
    var writable = response.result.value.writable;
    var view;
    for (var i = 0; i < namespaces.length; i++) {
      if (namespaces[i].ns === this.spec.namespace) { view = namespaces[i]; break; }
    }
    var publish = generation === this.readGeneration;
    if (view === undefined) {
      if (publish) {
        this.store.update(function (draft) {
          draft.status = 'unavailable';
          draft.writable = writable;
        });
      }
      return;
    }
    this.accept(view, publish, writable);
  };
  SettingsScopeController.prototype.accept = function accept(view, publish, writable) {
    var decoded = publish ? this.decode(view) : undefined;
    this.store.update(function (draft) {
      draft.revision = view.revision;
      if (writable !== undefined) draft.writable = writable;
      if (decoded === undefined) return;
      draft.status = 'ready';
      draft.value = decoded;
    });
  };
  SettingsScopeController.prototype.decode = function decode(view) {
    if (typeof this.spec.decode === 'function') return this.spec.decode(view.value);
    if (typeof view.value !== 'object' || view.value === null || Array.isArray(view.value)) return undefined;
    var schemaForm = requireOrNull('@deepseek-ai/dsh-client-schema-form');
    if (schemaForm === null) return view.value;
    var failure;
    try {
      failure = schemaForm.validateDraft(schemaForm.rehydrateSchema(view.schema), view.value);
    } catch (error) {
      return undefined;
    }
    return failure === undefined ? view.value : undefined;
  };

  /// bindSettingsScope(ctx, spec)：把命名空间绑到调用方的插件生命周期上。
  ///
  /// 退化的点：连接不可用时 controller 停在 memory 模式（原版在远端浏览器上
  /// 也是这个降级路径）。
  function bindSettingsScope(ctx, spec) {
    var connection = ctx !== null && ctx !== undefined && typeof ctx.get === 'function'
      ? ctx.get('connection') : undefined;
    var api = connection === undefined || connection === null ? undefined : connection.api;
    var loopback = connection !== undefined && connection !== null && connection.isLoopback === true;
    var controller = new SettingsScopeController(api, spec, loopback ? 'host' : 'memory');
    if (ctx !== null && ctx !== undefined && typeof ctx.effect === 'function') {
      ctx.effect(function () {
        controller.load();
        return function () { controller.dispose(); };
      }, 'runtime: ' + (spec && spec.namespace) + ' settings scope');
    }
    return controller;
  }

  // -------------------------------------------------------------- apply / inject

  /// 原版要求 connection + typert 两个服务。
  var inject = ['connection', 'typert'];

  /// 挂载浏览器运行时服务。
  ///
  /// 原版会 new 出 SlotsService/SessionsService/... 并挂到 ctx 上；本宿主的 ctx
  /// 由 C++ 注入（已有 slots/sessions 等门面），所以这里只**补缺**：缺什么补
  /// 一个结构等价的实例，已有的不覆盖。幂等（重复 apply 无副作用）。
  function apply(ctx) {
    if (ctx === null || ctx === undefined) return;
    if (ctx.slots === undefined) ctx.slots = new SlotsService(ctx);
    if (ctx.sessions === undefined) ctx.sessions = new SessionsService(ctx);
    if (ctx.workspaces === undefined) ctx.workspaces = new WorkspacesService(ctx);
    if (ctx.sessionHistory === undefined) ctx.sessionHistory = new SessionHistoryService(ctx);
    if (ctx.conversationEvents === undefined) ctx.conversationEvents = new ConversationEventRegistry(ctx);
    if (ctx.conversationViews === undefined) ctx.conversationViews = new ConversationViewRegistry(ctx);
  }

  var api = {
    // ---- 真实现 ----
    createSnapshotStore: createSnapshotStore,
    defineStore: defineStore,
    shallowEqual: shallowEqual,
    toAssistantBlock: toAssistantBlock,
    toAssistantBlocks: toAssistantBlocks,
    emptyAssistantBlock: emptyAssistantBlock,
    isTokenDelta: isTokenDelta,
    isAppendSurfaceEvent: isAppendSurfaceEvent,
    isReplacementSurfaceEvent: isReplacementSurfaceEvent,
    contextForm: contextForm,
    contextProvenance: contextProvenance,
    displayFailureMessage: displayFailureMessage,
    conversationContextKey: conversationContextKey,
    workspaceTitleOf: workspaceTitleOf,
    resolveWorkspacePath: resolveWorkspacePath,
    indexSubagentDescendants: indexSubagentDescendants,
    EMPTY_CHAT_SNAPSHOT: EMPTY_CHAT_SNAPSHOT,
    SessionCreateError: SessionCreateError,
    WorkspaceCreateError: WorkspaceCreateError,
    DirectoryBrowseError: DirectoryBrowseError,
    // ---- 退化 ----
    scopeOf: scopeOf,
    createScope: createScope,
    bindSettingsScope: bindSettingsScope,
    SettingsScopeController: SettingsScopeController,
    SlotsService: SlotsService,
    SessionsService: SessionsService,
    WorkspacesService: WorkspacesService,
    SessionHistoryService: SessionHistoryService,
    SessionProvideChannel: SessionProvideChannel,
    ConversationEventRegistry: ConversationEventRegistry,
    ConversationViewRegistry: ConversationViewRegistry,
    ConversationLocationIndex: ConversationLocationIndex,
    ConversationNodeAssembler: ConversationNodeAssembler,
    PendingWait: PendingWait,
    apply: apply,
    inject: inject,
  };

  if (typeof global.__dshRegister === 'function') {
    global.__dshRegister('@deepseek-ai/dsh-client-runtime', function (module) { module.exports = api; });
    global.__dshRegister('@deepseek-ai/dsh-client-runtime/client', function (module) { module.exports = api; });
  }
  global.__dshRuntimeClient = api;
  if (typeof module === 'object' && module !== null && module.exports) module.exports = api;
})(typeof globalThis !== 'undefined' ? globalThis : this);
