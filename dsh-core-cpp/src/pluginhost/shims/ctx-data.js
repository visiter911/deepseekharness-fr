// SPDX-License-Identifier: Apache-2.0
// src/pluginhost/shims/ctx-data.js —— 把内核的真实数据接进 ctx.sessions / ctx.remote。
//
// 为什么单独一个文件（而不是继续塞进 ctx-compat.js）：
//   ctx-compat.js 只负责「把 C++ 的四个方法补成 cordis 形态」，它天然不知道
//   数据从哪来；本文件专门负责「数据怎么来、怎么转成原版形状」。两者分开后
//   ctx-compat 仍然可以在没有数据桥的宿主里工作（退化门面），而本文件只在
//   global.__dshHostBridge 存在且装上了 Provider 时才接管。
//
// 数据来源只有一条：global.__dshHostBridge.invoke(method, args) -> resultJson
// （C++ 侧实现见 src/pluginhost/data_bridge.cc）。它把调用转发给内核 Router，
// 所以「接一个新端点」不需要改 C++。
//
// 覆盖的真实契约（逐条读原版源码得出，见报告）：
//   ctx.sessions.list            ObservableSnapshot<SessionListState>
//                                { ids, byId, phase, projectionsBySession }
//   ctx.sessions.binding(id)     SessionBinding
//                                { sessionId, session, eventSource, ctx }
//                                session: ObservableSnapshot<SessionSnapshot>
//                                         + { projections: { faceOf(key) } }
//   ctx.sessions.using(id, opts, fn) -> Promise（回调拿到 reference.binding）
//   ctx.remote.goals.get(sessionId) -> Promise<RemoteResult<GoalView|undefined>>
//   ctx.remote.goals.{create,edit,pause,resume,clear} -> Promise<RemoteResult<...>>
//   ctx.remote.$on(name, handler)  -> disposer（真正投递：登记到本机监听表，并向
//                                     宿主 ctx.on 登记一次，宿主侧的
//                                     BroadcastPluginEvent 会调到它）
//
// 语义边界（明确的退化，不假装）：
//   * 推送：goal/activation-changed 由内核在 goals/* 写操作后真正推上来（见
//     agent_ops.cc:PublishGoalChanged + pluginhost/event_bus）。其余会话快照
//     仍靠惰性轮询：getSnapshot 时距上次超过 K_REFRESH_MS 就同步重新拉一次。
//   * goal 字段：内核 goals/get 现在回 GoalView 的全部 10 个字段
//     （agent_ops.cc:GoalViewJson：id/revision/objective/phase/maxGoalRounds/
//     blockedReason/roundsStarted/createdAt/updatedAt/activation）。其中
//     revision 由内核每次 durable 写操作 +1（create 从 1 起，与 fold.ts:292 一致）；
//     activation 是真实值（agent_ops.cc:ActivationFor）：goal 为 active 且
//     roundsStarted < maxGoalRounds 时是 "armed"，其余（paused/complete/
//     blocked/轮次耗尽）是 "disarmed"。内核的 goal-round 驱动会按这个判据
//     自动续跑，见 engine.cc:RunPrompt 末尾的续跑段。
//   * SessionSnapshot 的 20 个字段里有 7 个内核确实没有（removed/hasMore/
//     historyWasPartial/loadingOlder/historyLoadStatus/subagent/lastAgentError），
//     它们是本宿主的固定值，快照的 _derived.defaults 逐条列出；其余字段来自
//     内核（session/list + session/messages）或客户端本地状态（提交回声等）。
//   * 未知 remote 服务走通用转发：先按扁平参数调用；内核报 missing request 时
//     自动重试 {request:...}。这是对 Router 参数形状表（WIRE-CONTRACT 2）的
//     自适应，不是对所有端点都保证正确。
(function (global) {
  'use strict';

  var K_REFRESH_MS = 500;     // 快照惰性刷新间隔（毫秒）
  var K_EXISTS_MS = 5000;     // session/messages 探测间隔（毫秒，见 probeSession）
  // todo 投影的刷新间隔：比存在性/轮次探测短一个量级。
  //
  // 为什么单列一条：todo 是「模型随时会写」的易变数据（一轮里可能连写几次），
  // 而存在性/轮次是慢变量。共用一个 5 秒 TTL 的后果是清单最长 5 秒滞后 ——
  // 模型刚写完清单、界面还停在上一份，看起来就像工具没生效。两侧各自记账，
  // 但**共用同一次 session/messages 调用**：哪一侧过期就补哪一侧，不会因为
  // 两条 TTL 而多读一次日志。
  var K_TODO_MS = 1000;       // todo 投影刷新间隔（毫秒，见 probeSession）
  var K_BRIDGE_VERSION = 1;   // 与 C++ 侧 __dshHostBridge.version 对齐

  function bridge() {
    var b = global.__dshHostBridge;
    return b !== undefined && b !== null && typeof b.invoke === 'function' ? b : null;
  }

  function isUsable() {
    var b = bridge();
    if (b === null) return false;
    if (typeof b.available === 'function' && b.available() !== true) return false;
    if (b.version !== undefined && b.version < K_BRIDGE_VERSION) return false;
    return true;
  }

  /// 一次桥调用：返回内核 Router 的 result 对象 {ok, value} / {ok:false,error}。
  /// 桥自身出错（没装配、参数不可序列化）也折叠成同样的形状，调用方只需判 ok。
  function invoke(method, args) {
    var b = bridge();
    if (b === null) {
      return { ok: false, error: { code: 'host-bridge-missing', message: 'global.__dshHostBridge 不存在（宿主版本过旧）' } };
    }
    var text;
    try {
      text = b.invoke(method, args === undefined ? null : args);
    } catch (error) {
      return { ok: false, error: { code: 'host-bridge-threw', message: String(error && error.message ? error.message : error) } };
    }
    if (typeof text !== 'string') {
      return { ok: false, error: { code: 'host-bridge-bad-result', message: 'invoke 没有返回字符串' } };
    }
    try {
      var parsed = JSON.parse(text);
      if (parsed === null || typeof parsed !== 'object') {
        return { ok: false, error: { code: 'host-bridge-bad-result', message: '结果不是 JSON 对象：' + text.slice(0, 120) } };
      }
      return parsed;
    } catch (error) {
      return { ok: false, error: { code: 'host-bridge-bad-json', message: '结果不是合法 JSON：' + text.slice(0, 120) } };
    }
  }

  /// 转成原版 RemoteResult：内核已经把失败折叠成 {ok:false,error}，形状一致。
  function asResult(result) {
    return result && result.ok === true
      ? { ok: true, value: result.value }
      : { ok: false, error: result && result.error ? result.error : { code: 'host-bridge-bad-result', message: '未知失败' } };
  }

  function nowMs() { return Date.now(); }

  // ---------------------------------------------------------------- 会话数据层

  /// 一个插件一份的会话缓存：登记表按插件 id 隔离，避免插件之间互相污染
  /// 各自的快照引用（原版每个插件也有自己的 Session 对象图）。
  function ensureState(pluginId) {
    var all = global.__dshCtxDataState || (global.__dshCtxDataState = {});
    if (all[pluginId] === undefined) {
      all[pluginId] = {
        sessionsFetchedAt: 0,
        listSnapshot: null,
        listListeners: [],
        sessions: {},
        bindings: {},
        // 会话作用域句柄缓存（scope(sessionId)）：身份必须稳定，同一个
        // sessionId 每次都要拿到同一个对象 —— sessions.sessionOf(scope) 与
        // 插件的身份比较都依赖它。
        scopes: {},
        pluginId: pluginId,
        eventHandlers: {},
      };
    }
    return all[pluginId];
  }

  /// 内核 session/list 的一行 -> 原版 SessionSummary（sessions/service.ts:28-59）。
  ///
  /// 血缘两个键的**两侧键名不同**，这里做的是纯改名，不改插件侧契约：
  ///   * 内核（Host 侧，照原版 listFields 的形状：dsh-api-session-controller/src/list.ts:372-382）
  ///     发的是 **parentSessionId** / **origin**，且「没有就整条键不存在」（不是 null）——
  ///     见 dsh-core-cpp/src/session/events.cc:209-213。
  ///   * 插件侧（Client 侧 SessionSummary：sessions/service.ts:27-58）叫 **parentId** /
  ///     **origin**，由 service.ts:660-661 从 list 行的 parentSessionId/origin 改名而来：
  ///       ...(entry.parentSessionId !== undefined ? { parentId: entry.parentSessionId } : {})
  /// 以前这里读 row.parentId —— 内核从来不发这个键（发的是 parentSessionId），所以插件侧
  /// 血缘**恒为 undefined**：ui-reference 的父子分组（ui-reference/src/client/index.ts:109
  /// 读 summary.origin === 'subagent' && summary.parentId === session.sessionId）与
  /// runtime-client 的 indexSubagentDescendants（沿 parentId 链回溯计数）全都拿不到数据。
  ///
  /// delegationDepth **不透出**：它不是插件侧 SessionSummary 的字段（service.ts:27-58 无此键），
  /// 也没有任何 dsh-client-* 包读它（全仓 grep 零命中）。内核照样在 session/list 上发它
  /// （events.cc:219），留给需要持久深度的宿主侧逻辑，不改插件侧契约去加一个原版没有的键。
  function summaryOf(row) {
    var id = row && typeof row.sessionId === 'string' ? row.sessionId : '';
    var title;
    var projections = row && row.projections;
    if (projections && projections.values && typeof projections.values.title === 'string') {
      title = projections.values.title;
    }
    // 内核的 session/list 行：parentSessionId（原版 list.ts:378，有值才展开）。
    // 原版 Client 侧同一份数据叫 parentId（service.ts:34/660），键名在 service.ts:660 换掉。
    var parentId = row && typeof row.parentSessionId === 'string' ? row.parentSessionId : undefined;
    // origin：内核只在真的是子代理子级时才发这个键（events.cc:212；header 解析时
    // 只接受 "subagent"，见 session/store.cc:133-137），原版 SessionSummary 的取值域
    // 也只有 'subagent'（service.ts:36）。所以逐字透传，不做别的映射。
    var origin = row && row.origin === 'subagent' ? 'subagent' : undefined;
    return {
      id: id,
      title: title,
      displayTitle: title !== undefined && title !== '' ? title : id,
      cwd: typeof row.cwd === 'string' ? row.cwd : undefined,
      parentId: parentId,
      origin: origin,
      running: row && row.running === true,
      retainedBy: {},
      blank: row && row.blank === true,
      updatedAt: row && typeof row.updatedAt === 'number' ? row.updatedAt : 0,
      projectionValues: projections && projections.values ? projections.values : undefined,
    };
  }

  /// 拉一次会话列表，产出原版 SessionListState（sessions/service.ts:62-71）。
  function refreshSessions(state) {
    var result = invoke('session/list', { _request: {} });
    if (!result.ok) {
      state.listSnapshot = {
        ids: [],
        byId: {},
        phase: 'ready',
        projectionsBySession: {},
        items: [],
        state: 'error',
        error: result.error,
      };
      state.sessionsFetchedAt = nowMs();
      return state.listSnapshot;
    }
    var value = result.value || {};
    var rows = Array.isArray(value.items) ? value.items : [];
    var ids = [];
    var byId = {};
    var projectionsBySession = {};
    for (var i = 0; i < rows.length; i++) {
      var summary = summaryOf(rows[i]);
      if (summary.id === '') continue;
      ids.push(summary.id);
      byId[summary.id] = summary;
      projectionsBySession[summary.id] = {
        values: summary.projectionValues || {},
        state: 'ready',
        error: null,
      };
    }
    state.listSnapshot = {
      ids: ids,
      byId: byId,
      phase: 'ready',
      projectionsBySession: projectionsBySession,
      items: ids.map(function (id) { return byId[id]; }),
      state: 'idle',
      error: null,
    };
    state.sessionsFetchedAt = nowMs();
    return state.listSnapshot;
  }

  function listSnapshotFresh(state) {
    if (state.listSnapshot === null || nowMs() - state.sessionsFetchedAt > K_REFRESH_MS) {
      refreshSessions(state);
    }
    return withJobsBySession(state, state.listSnapshot);
  }

  /// 给会话列表快照补上 \`jobsBySession\` 这一面。
  ///
  /// 为什么需要：ui-jobs 0.0.1-rc.3 的 JobListAction 读的是
  ///   \`useSessions(state => state.jobsBySession[sessionId])\`
  /// 而不是 \`ctx.jobs\`（后者是 0.2.x 才改的口径，见本文件 makeJobs 的注释）。
  /// 会话列表快照原本只有 ids / byId / projectionsBySession 等字段，没有这个键，
  /// 选择器里的 state.jobsBySession 就是 undefined，于是
  /// "cannot read property of undefined" 把整个 header 动作条打掉。
  ///
  /// 数据来源与 ctx.jobs 是**同一份**（makeJobs 的行缓存），不另建一套轮询。
  /// 返回新对象只在行数据签名变化时发生，其余时刻沿用上一次的引用 —— 否则
  /// useSyncExternalStore 会判定每次渲染都变了。
  function withJobsBySession(state, snapshot) {
    if (snapshot === null) return snapshot;
    var jobs = state.jobsSource;
    if (jobs === undefined) {
      // 没有任何会话行可拉：给空表，让选择器拿得到空数组而不是 undefined。
      if (state.listSnapshotJobs === null || state.listSnapshotJobs === undefined) {
        state.listSnapshotJobs = {};
        state.listWithJobs = shallowMerge(snapshot, { jobsBySession: state.listSnapshotJobs });
      }
      return state.listWithJobs;
    }
    // 把快照里已有的会话纳入作业轮询：JobListAction 只读 jobsBySession，
    // 不会调 ctx.jobs.watchRows，否则 composeAll 永远是空表。
    var ids = snapshot.ids;
    if (Array.isArray(ids)) {
      for (var i = 0; i < ids.length; i++) jobs.watchSession(ids[i]);
      for (var j = 0; j < ids.length; j++) jobs.compose(ids[j], false);
    }
    var rows = jobs.composeAll();
    var signature = Object.keys(rows).map(function (key) {
      return key + ':' + (rows[key] || []).length;
    }).join('|');
    if (state.listJobsSignature !== signature || state.listWithJobsBase !== snapshot) {
      state.listJobsSignature = signature;
      state.listWithJobsBase = snapshot;
      state.listWithJobs = shallowMerge(snapshot, { jobsBySession: rows });
    }
    return state.listWithJobs;
  }

  /// 浅拷贝一个对象并覆盖给定键（不改原对象）。
  function shallowMerge(source, patch) {
    var out = {};
    for (var key in source) {
      if (Object.prototype.hasOwnProperty.call(source, key)) out[key] = source[key];
    }
    for (var patchKey in patch) {
      if (Object.prototype.hasOwnProperty.call(patch, patchKey)) out[patchKey] = patch[patchKey];
    }
    return out;
  }

  /// 一个会话的 live 状态缓存。
  function ensureSession(state, sessionId) {
    if (state.sessions[sessionId] === undefined) {
      state.sessions[sessionId] = {
        snapshot: null,
        fetchedAt: 0,
        listeners: [],
        goal: undefined,
        goalFetchedAt: 0,
        goalListeners: [],
        todos: undefined,
        todosFetchedAt: 0,
        todoListeners: [],
        goalError: null,
        // 下面四项是**客户端本地状态**（原版同样如此，不来自会话日志）：
        // 本宿主没有真实的提交/回执通道，但插件确实调了 prompt，因此这几个
        // 字段能给出真值而不是常量默认。
        exists: undefined,        // 内核里这个会话是否存在（未知为 undefined）
        existsCheckedAt: 0,
        existsError: null,
        turnsStarted: 0,
        pendingSubmissions: [],   // beginSubmission 登记、尚未落成持久事件的本地回声
        promptAttempted: false,
        promptError: null,
        activation: undefined,    // goals/get 给的进程内 activation（见 refreshGoal）
      };
    }
    return state.sessions[sessionId];
  }

  /// 探一次内核里的会话：是否存在 + 最近窗口里有没有 turn/start。
  ///
  /// 为什么不能只看 session/list：它不保证覆盖全部会话 —— 归档会话会被过滤
  /// （endpoints.cc 的 SessionList 只跳归档），列表的快照还有 TTL 与拉取失败
  /// 两种「本次没拿到」的形态。而空白会话是**合法的**、也能 set goal（探针就是
  /// 这么造的）。所以「不在列表里」不能推出「会话不存在」。session/messages 对
  /// 存在的会话回 ok（空白会话回空 records），对不存在的会话回
  /// session/not-found —— 它是内核里唯一能低成本区分这两者的端点。
  /// （task-107 之后 session/list **不再**过滤空白会话，行里带 blank:true。）
  ///
  /// 顺带数 turn/start：awaitingFirstTurn 的真定义是「prompt 已经发出、但还
  /// 没等到第一条 turn/start」（session.ts:1071）。刚发完第一条消息时
  /// user/message 已落盘、turn/start 还在后台线程手里，此时 blank 已经变假，
  /// 光靠 blank 会把这一段误判成「首轮已开始」。
  /// 取 200 条尾巴就够：真没开过轮次的会话只会有那条 user/message。
  ///
  /// 探测间隔比快照 TTL 长：session/messages 会读整个会话日志，按 500ms 去读
  /// 长会话会把磁盘打满；存在性与「有没有开过轮次」都不是秒级变化的事实。
  function probeSession(state, record, sessionId) {
    if (typeof sessionId !== 'string' || sessionId.length === 0) return record;
    // 两条 TTL 各自独立：存在性/轮次按 K_EXISTS_MS，todo 投影按 K_TODO_MS。
    // 只要有一条过期就重新拉一次 session/messages（同一次调用同时更新两者），
    // 都新鲜时什么都不做。
    var existsFresh = record.exists !== undefined &&
      nowMs() - record.existsCheckedAt <= K_EXISTS_MS;
    // 只按时间戳判新鲜，不用「todos 有没有值」：没写过清单的会话也必须有
    // 自己的刷新窗口，否则每次读快照都会重读一遍会话日志。
    var todosFresh = nowMs() - record.todosFetchedAt <= K_TODO_MS;
    if (existsFresh && todosFresh) return record;
    var result = invoke('session/messages', { request: { sessionId: sessionId, maxMessages: 200 } });
    record.exists = result.ok === true;
    record.existsCheckedAt = nowMs();
    record.existsError = result.ok ? null : result.error;
    record.turnsStarted = 0;
    // 顺手折叠 todo 投影：原版 todo 投影就是「最近一条 todo/write 的整份清单」
    // （Last-write-wins，见 packages/todo/tool-todo 的 projection）。内核没有
    // todo_write 工具，但会话日志里**可能有**历史 todo/write 事件（别的宿主写过），
    // 读出来给 dock 用是真数据，不是编的。没有就是 undefined（= 还没写过）。
    record.todos = undefined;
    record.todosFetchedAt = nowMs();
    if (result.ok && result.value && Array.isArray(result.value.records)) {
      for (var i = 0; i < result.value.records.length; i++) {
        var envelope = result.value.records[i];
        var event = envelope && envelope.event ? envelope.event : envelope;
        if (event && event.type === 'turn/start') record.turnsStarted++;
        if (event && event.type === 'todo/write' && event.data && Array.isArray(event.data.todos)) {
          record.todos = event.data.todos;
        }
      }
    }
    return record;
  }

  /// 拉一次会话状态：列表行（running/blank/title/updatedAt）+ 存在性 + 本地提交态
  /// 转成原版 SessionSnapshot（contract/snapshot.ts:69-94，共 20 个字段）。
  ///
  /// 三档来源，逐个字段标注在 _derived 上，读代码的人一眼能看出哪几个不是内核给的：
  ///   real   内核端点直接给的值；
  ///   local  客户端本地状态（原版同样不在会话日志里），本宿主真有；
  ///   default 内核确实没有，这里是固定默认值（不假装）。
  ///
  /// 特别注意 blank/removed 两个字段：
  ///   * blank —— 列表行直接给 blank（服务端不过滤：session/list 返回**全部未归档**
  ///     会话，空白会话带 blank:true，见 endpoints.cc 的 SessionList，口径同原版
  ///     dsh-api-session-controller/src/list.ts 的 list()）。显隐不在这里做：原版
  ///     由客户端 tree.ts:229-248 的 sessionVisible() 决定（blank 且不是当前会话
  ///     就隐藏），Flutter 侧对应 DshClient.visibleSessions。
  ///     所以本文件对 blank 只做**取值**、不做推断：列表里有该行就照抄 row.blank
  ///     （见 summaryOf 与 refreshSession）；列表里没有（归档 / 快照过期 / 拉取
  ///     失败）时，退回 session/messages 判定的存在性（见 probeSession）——
  ///     存在但列表缺席**不等于**空白，仅表示「本次列表没覆盖到它」。
  ///   * removed —— 原版的 removed 指「这个 Client 代际已释放」，与内核的归档
  ///     不是一回事。本宿主没有代际概念，恒 false；归档态走 removed 会误伤，
  ///     所以留 default。
  ///
  /// 空 Chat 快照：结构定义只有一份（slot-props.js 的 emptyChatSnapshot）。
  /// 本文件在调用时取全局，所以两个文件的装载顺序不影响结果。
  function emptyChatSnapshotForData() {
    var api = global.__dshSlotProps;
    if (api !== undefined && api !== null && typeof api.emptyChatSnapshot === 'function') {
      return api.emptyChatSnapshot();
    }
    var EMPTY = [];
    var none = function () { return undefined; };
    var noSub = function () { return function () {}; };
    return {
      order: EMPTY,
      nodes: {
        get: none,
        source: function () { return { getSnapshot: none, subscribe: noSub }; },
        bottomSource: function () { return { getSnapshot: function () { return false; }, subscribe: noSub }; },
        turnDataSource: function () { return { getSnapshot: function () { return EMPTY; }, subscribe: noSub }; },
        processSource: function () { return { getSnapshot: none, subscribe: noSub }; },
        values: function () { return EMPTY; },
      },
      locations: { getTurn: function () { return EMPTY; }, getStep: function () { return EMPTY; } },
      navigation: { items: function () { return EMPTY; } },
      timeline: { turnOrder: EMPTY, turns: new Map() },
      legacy: { nodes: EMPTY, turnTimings: new Map(), turnEnds: new Map(), partial: null, runningCalls: EMPTY },
    };
  }

  function refreshSession(state, sessionId) {
    var record = ensureSession(state, sessionId);
    var list = listSnapshotFresh(state);
    var summary = list.byId[sessionId];
    probeSession(state, record, sessionId);
    var exists = record.exists === true;
    // 列表里有的会话一定存在，blank 位直接照抄（服务端不再过滤空白会话）；
    // 列表里没有的（归档 / 快照过期 / 拉取失败）按 session/messages 判定存在性，
    // 「存在但列表缺席」不等于空白，只表示本次列表没覆盖到它。
    var blank = summary !== undefined ? summary.blank : exists;
    record.snapshot = {
      sessionId: sessionId,
      running: summary !== undefined ? summary.running : false,
      blank: blank,
      // openState：本宿主没有「惰性打开历史」的生命周期，读到快照时数据已经
      // 一次拉齐，所以只可能是 open（会话存在）或 error（会话不存在）。
      openState: exists ? 'open' : 'error',
      openError: exists ? null : (record.existsError || {
        code: 'session/not-found',
        message: '内核里没有这个会话：' + sessionId,
      }),
      removed: false,
      hasMore: false,
      historyWasPartial: false,
      loadingOlder: false,
      historyLoadStatus: 'idle',
      pendingSubmissions: record.pendingSubmissions,
      // queue：0.0.1-rc.x 的 SessionSnapshot 把待发消息放在 session.queue 里，
      // 1.x 改成了 inbox 投影。内核**完全没有排队通道**（session/updateQueue
      // 恒回 not-supported），所以这里回空数组是真实值而不是伪造：没有任何
      // 消息在排队。缺了这个字段，旧版 QueueDock 的 useSession(s => s.queue)
      // 拿到 undefined，渲染第一句就崩。
      queue: [],
      subagent: null,
      promptError: record.promptError,
      lastAgentError: null,
      promptAttempted: record.promptAttempted,
      // 「prompt 已发出、但内核里还看不到 turn/start」—— 首轮正在进行的那一小段。
      awaitingFirstTurn: record.promptAttempted === true && (record.turnsStarted || 0) === 0,
      title: summary !== undefined ? summary.title : undefined,
      updatedAt: summary !== undefined ? summary.updatedAt : 0,
      // ui-conversation 的原版装配会把 Chat 快照 merge 进 SessionSnapshot：
      // ChatView 第一句 useSession(s => s.chat.order)，StatsLine 读
      // s.chat.legacy.nodes，ConversationSessionHeader 读 s.composerPhase。
      // 本宿主没有那个 merge，缺字段就是 "reading 'order' of undefined"。
      // 空 Chat 快照的语义是真实的：这个会话还没有被 Chat 目标装配，
      // 消息流就是空的（不是「读不到」）。
      chat: emptyChatSnapshotForData(),
      composerPhase: 'blank',
      _derived: {
        from: 'session/list + session/messages',
        real: ['sessionId', 'running', 'blank', 'updatedAt', 'title', 'openState', 'openError'],
        local: ['pendingSubmissions', 'promptError', 'promptAttempted', 'awaitingFirstTurn'],
        defaults: ['removed', 'hasMore', 'historyWasPartial', 'loadingOlder',
          'historyLoadStatus', 'subagent', 'lastAgentError'],
        // 内核的 session/list 行只有 updatedAt，没有 createdAt；SessionSnapshot
        // 契约本身也不含 createdAt，所以这里显式列出而不是编一个 0。
        unsupported: ['createdAt'],
      },
    };
    record.fetchedAt = nowMs();
    return record.snapshot;
  }

  function sessionSnapshotFresh(state, sessionId) {
    var record = ensureSession(state, sessionId);
    if (record.snapshot === null || nowMs() - record.fetchedAt > K_REFRESH_MS) {
      return refreshSession(state, sessionId);
    }
    return record.snapshot;
  }

  /// 读目标：内核 goals/get（扁平 {sessionId}）-> 原版 GoalProjection | null。
  ///
  /// 原版 goal 投影的语义（goal/types.ts:107-116）：没有目标时值是 null，
  /// 不是 undefined —— 组件靠这个区分「加载中（undefined）」与「没有目标（null）」。
  ///
  /// 字段来源（GoalView = goal/types.ts:90-99，共 10 个）：
  ///   real   内核 goals/get 直接给：id / revision / objective / phase /
  ///          maxGoalRounds / blockedReason / roundsStarted / createdAt /
  ///          updatedAt / activation。revision 由内核每次写操作 +1
  ///          （agent_ops.cc:BumpRevision），activation 由 ActivationFor 算出
  ///          真实值（armed/disarmed），见 agent_ops.cc:GoalViewJson。
  /// 这里仍然做字段存在性检查：旧内核（没有 revision/createdAt/activation）
  /// 落后时会退化成「用 updatedAt 当 CAS 令牌 + activation 缺省」，而不是
  /// 把 undefined 直接塞进快照。
  function refreshGoal(state, sessionId) {
    var record = ensureSession(state, sessionId);
    var result = invoke('goals/get', { sessionId: sessionId });
    if (!result.ok) {
      record.goal = undefined;
      record.goalFetchedAt = nowMs();
      record.goalError = result.error;
      return record.goal;
    }
    var view = result.value && result.value.goal ? result.value.goal : null;
    record.goalError = null;
    if (view === null || view === undefined) {
      record.goal = null;
    } else {
      var snapshot = {
        id: view.id,
        revision: typeof view.revision === 'number' ? view.revision : (view.updatedAt || 0),
        objective: view.objective,
        phase: view.phase,
        maxGoalRounds: view.maxGoalRounds,
      };
      if (view.blockedReason !== undefined) snapshot.blockedReason = view.blockedReason;
      record.goal = {
        goal: snapshot,
        roundsStarted: view.roundsStarted || 0,
        createdAt: view.createdAt || 0,
        updatedAt: view.updatedAt || 0,
      };
      // activation 不在投影里（原版刻意如此，goal/types.ts:101-106：投影只反映
      // 持久 phase）。它通过 useGoalActivation hook 单独读 goals/get，所以这里
      // 只把它记在会话记录上，供 faceOf('goal')/诊断探针使用。
      record.activation = view.activation === 'armed' ? 'armed' : 'disarmed';
    }
    record.goalFetchedAt = nowMs();
    return record.goal;
  }

  function goalSnapshotFresh(state, sessionId) {
    var record = ensureSession(state, sessionId);
    if (nowMs() - record.goalFetchedAt > K_REFRESH_MS) return refreshGoal(state, sessionId);
    return record.goal;
  }

  /// 观测源：getSnapshot 返回同一个引用直到数据变化（原版契约，
  /// client/store/src/contract.ts:4-12）。这里用内容键判断是否有变化。
  function makeObservable(fetch, listenersOf, keyOf) {
    var last = null;
    return {
      getSnapshot: function () {
        var next = fetch();
        if (last === null || keyOf(next) !== keyOf(last)) last = next;
        return last;
      },
      subscribe: function (fn) {
        var list = listenersOf();
        list.push(fn);
        return function () {
          var at = list.indexOf(fn);
          if (at >= 0) list.splice(at, 1);
        };
      },
    };
  }

  // ------------------------------------------------------------- sessions 门面

  function makeSessionFace(state, sessionId) {
    var record = ensureSession(state, sessionId);
    var sessionObservable = makeObservable(
      function () { return sessionSnapshotFresh(state, sessionId); },
      function () { return record.listeners; },
      function (v) {
        return [v.running, v.blank, v.title, v.updatedAt, v.openState,
          v.promptAttempted, v.awaitingFirstTurn, v.pendingSubmissions.length,
          v.promptError === null ? '' : v.promptError.code, v.openError === null ? '' : v.openError.code].join('|');
      });
    /// todo 投影：身份稳定的裸观测源，值来自 probeSession 折叠的最近一条
    /// todo/write（没有写过就是 undefined，原版语义一致）。
    ///
    /// 这里**不**经过 sessionSnapshotFresh：那条快照有 500ms TTL，而 todo 自己
    /// 有更细的刷新窗口（K_TODO_MS）。走快照的话模型刚写完、界面重新渲染时
    /// 仍可能读到上一份清单（实测：工具已落盘、dock 还显示旧进度）。probeSession
    /// 自带两条 TTL（存在性 5s / todo 1s），直接调它既省一次快照构造，也让
    /// 「清单一变、下一次读就是新值」成为可达状态。
    var todoFace = makeObservable(
      function () {
        probeSession(state, record, sessionId);
        return record.todos;
      },
      function () { return record.todoListeners; },
      function (v) { return v === undefined ? 'undefined' : JSON.stringify(v); });
    var goalFace = makeObservable(
      function () { return goalSnapshotFresh(state, sessionId); },
      function () { return record.goalListeners; },
      function (v) {
        if (v === undefined) return 'undefined';
        if (v === null) return 'null';
        return [v.goal.id, v.goal.revision, v.goal.phase, v.goal.objective].join('|');
      });
    return {
      sessionId: sessionId,
      getSnapshot: sessionObservable.getSnapshot,
      subscribe: sessionObservable.subscribe,
      projections: {
        /// 原版 ProjectionsFace.faceOf(key)（contract/session.ts:56-65）：
        /// 身份稳定的裸观测源，缺值快照是 undefined。
        faceOf: function (key) {
          if (key === 'goal') return goalFace;
          if (key === 'todos') return todoFace;
          return { getSnapshot: function () { return undefined; }, subscribe: function () { return function () {}; } };
        },
      },
      // 行为动词：内核有对应端点的接上，没有的明确失败（不假装成功）。
      //
      // prompt 要顺手维护两个**本地**字段（原版同样由 Client 自己维护，见
      // session.ts:1069-1071）：promptAttempted 表示「调用发生过」，
      // awaitingFirstTurn 表示「还没等到第一条 turn/start」。内核的
      // session/messages 里能直接数到 turn/start，所以 awaitingFirstTurn
      // 是用真实事件判定的，不是凭调用成功猜的。
      prompt: function (content, mode) {
        var result = asResult(invoke('session/prompt', { request: { sessionId: sessionId, content: content, mode: mode } }));
        record.promptAttempted = true;
        if (result.ok !== true) {
          // 原版把失败原因放进 snapshot.promptError（RemoteFailure 原样）。
          record.promptError = result.error || { code: 'gateway/internal', message: 'prompt 失败' };
        } else {
          record.promptError = null;
          // 写入成功 = 那条 user/message 已经落盘，本地回声的使命结束
          // （原版也是在 observed 到持久事件后 retire 的）。
          if (record.pendingSubmissions.length > 0) record.pendingSubmissions.length = 0;
          // 立刻重算一遍快照：running/blank 与 awaitingFirstTurn 都变了。
          record.snapshot = null;
          record.fetchedAt = 0;
        }
        return Promise.resolve(result);
      },
      cancel: function () {
        return Promise.resolve(asResult(invoke('session/cancel', { request: { sessionId: sessionId } })));
      },
      rename: function (title) {
        return Promise.resolve(asResult(invoke('session/rename', { request: { sessionId: sessionId, title: title } })));
      },
      command: function (line) {
        return Promise.resolve(asResult(invoke('commands/execute', { sessionId: sessionId, line: line })));
      },
      // 本地提交回声（contract/session.ts:73-86）：原版在拿到 Host 回执前先发布
      // 一条 pending submission，让对话先显示这条消息。本宿主没有回执/队列通道，
      // 但「已登记、尚未落成持久事件」这一段是真的，所以照原版语义登记，
      // 并在 abandon/落成后移除 —— 不是伪造一个永远存在的回声。
      beginSubmission: function (input) {
        var requestId = 'local-' + nowMs() + '-' + (record.pendingSubmissions.length + 1);
        var text = '';
        var attachments = [];
        if (input && typeof input.text === 'string') text = input.text;
        if (input && Array.isArray(input.attachments)) {
          for (var i = 0; i < input.attachments.length; i++) attachments.push(input.attachments[i]);
        }
        var echo = {
          requestId: requestId,
          placement: input && typeof input.placement === 'string' ? input.placement : 'transcript',
          time: nowMs(),
          text: text,
          attachments: attachments,
        };
        record.pendingSubmissions.push(echo);
        record.snapshot = null;
        record.fetchedAt = 0;
        var settled = false;
        function retire() {
          if (settled) return;
          settled = true;
          var at = record.pendingSubmissions.indexOf(echo);
          if (at >= 0) record.pendingSubmissions.splice(at, 1);
          record.snapshot = null;
          record.fetchedAt = 0;
        }
        return { requestId: requestId, abandon: retire, settle: retire };
      },
      loadOlder: function () { return Promise.resolve(); },
      loadThrough: function () { return Promise.resolve(); },
      consumeOlder: function () { return false; },
      readAttachment: function () {
        return Promise.resolve({ ok: false, error: { code: 'not-supported', message: '本内核不支持附件读取' } });
      },
      updateQueue: function () {
        return Promise.resolve({ ok: false, error: { code: 'not-supported', message: '本内核没有排队消息' } });
      },
    };
  }

  /// 一个会话的 binding 缓存：**身份必须稳定**（实现见文件后部的 ensureBinding：
  /// 全文件只保留一份，兼容 (state, sessionId) 与 (state, ctx, sessionId) 两种调用）。

  /// binding.ctx：原版是会话作用域的 cordis ctx（binding.ctx.effect/bail/get）。
  /// 宿主没有 fiber 拓扑，给一个只做三件事的最小作用域 ctx：
  ///   effect(fn) —— 立即执行并返回 disposer（ui-commands 注册 popup 清理用）；
  ///   get(name)  —— 落到插件 ctx 的服务表（binding.ctx.get('conversation')）；
  ///   bail(...)  —— 原版「向输入机声明令牌已被消费」的副作用，宿主没有输入机，返回 false。
  function makeBindingCtx(pluginId) {
    var state = global.__dshCtxData && global.__dshCtxData.contexts;
    var owner = state !== undefined && state !== null ? state[pluginId] : undefined;
    return {
      effect: function (fn) {
        var disposer = typeof fn === 'function' ? fn() : undefined;
        return function () { if (typeof disposer === 'function') disposer(); };
      },
      /// on(name, handler) -> disposer：会话作用域事件。
      ///
      /// 原版 ui-conversation 的输入 shell 在 binding.ctx.effect 里登记四条
      /// slash/input-* 事件（SessionInputShell 的构造路径：shellFor(binding) 拿
      /// binding.ctx 做 actx）。以前这里没有 on，整个 conversation.composer.bar
      /// 的 inject 就在 `actx.on is not a function` 处抛错，包装组件只能回空树。
      ///
      /// 本宿主没有输入机，事件永远不会投递；登记本身是幂等的空操作，返回的
      /// disposer 也只摘自己的登记项 —— 语义是「登记成功但不会发生」，不是假装。
      on: function (name, handler) {
        var hasOwner = owner !== undefined && owner !== null;
        var hostDispose = null;
        if (hasOwner && typeof owner.on === 'function') {
          try { hostDispose = owner.on(name, handler); } catch (error) { hostDispose = null; }
        }
        var record = { name: name, handler: handler };
        if (hasOwner) {
          if (!Array.isArray(owner.__dshScopedEvents)) owner.__dshScopedEvents = [];
          owner.__dshScopedEvents.push(record);
        }
        return function () {
          if (hasOwner && Array.isArray(owner.__dshScopedEvents)) {
            var at = owner.__dshScopedEvents.indexOf(record);
            if (at >= 0) owner.__dshScopedEvents.splice(at, 1);
          }
          if (typeof hostDispose === 'function') {
            try { hostDispose(); } catch (error) { /* 摘除失败不影响退订语义 */ }
          }
        };
      },
      get: function (name) {
        if (owner !== undefined && owner !== null && typeof owner.get === 'function') return owner.get(name);
        return undefined;
      },
      set: function (name, value) {
        if (owner !== undefined && owner !== null && typeof owner.set === 'function') return owner.set(name, value);
        return value;
      },
      bail: function () { return false; },
    };
  }

  function makeBinding(state, sessionId) {
    return {
      sessionId: sessionId,
      session: makeSessionFace(state, sessionId),
      // 事件窗口：原版给连续的会话事件；这里给一个空窗口（Conversation 不在
      // 本宿主里跑），保留成员名让解构不炸。
      eventSource: {
        getSnapshot: function () { return { events: [], cursor: 0 }; },
        subscribe: function () { return function () {}; },
      },
      // 原版 binding.ctx 是会话作用域的 cordis ctx：ui-commands 的 popupFor 会拿它
      // 调 binding.ctx.bail / binding.ctx.effect。给 null 就是
      // "Cannot read properties of null (reading 'bail')"。
      ctx: makeBindingCtx(state.pluginId),
    };
  }

  function makeSessions(pluginId) {
    var state = ensureState(pluginId);
    var listObservable = makeObservable(
      function () { return listSnapshotFresh(state); },
      function () { return state.listListeners; },
      function (v) { return v.ids.join(','); });

    var api = {
      // 原版契约是 list（ISessions.list，contract/sessions.ts:96）。
      list: listObservable,
      // 便利别名：getSnapshot/subscribe 直接可用（等价于 list 的成员）。
      getSnapshot: listObservable.getSnapshot,
      subscribe: listObservable.subscribe,
      binding: function (sessionId) {
        if (typeof sessionId !== 'string' || sessionId.length === 0) return undefined;
        return ensureBinding(state, sessionId);
      },
      using: function (sessionId, options, operation) {
        var binding = api.binding(sessionId);
        if (binding === undefined) {
          return Promise.reject(new Error('using: session "' + String(sessionId) + '" is unavailable'));
        }
        if (typeof operation !== 'function') return Promise.resolve(undefined);
        var reference = {
          sessionId: sessionId,
          binding: binding,
          ready: Promise.resolve(binding),
          release: function () {},
        };
        var out;
        try {
          out = operation(reference);
        } catch (error) {
          return Promise.reject(error);
        }
        return Promise.resolve(out);
      },
      retainInfo: function () {
        return {
          getSnapshot: function () { return { referenceCount: 1, retainedBy: {} }; },
          subscribe: function () { return function () {}; },
        };
      },
      /// sessionOf(scope)：把 scope 还原成 Session（原版契约）。
      ///
      /// ui-commands 的 popupFor 里 `sessions.sessionOf(actx)` 之后立刻做
      /// `binding.session !== session` 的身份比较，所以必须返回**同一个**会话面对象。
      sessionOf: function (scope) {
        if (scope === null || scope === undefined) return undefined;
        var id = typeof scope === 'string' ? scope : scope.sessionId;
        if (typeof id !== 'string' || id.length === 0) return undefined;
        return ensureBinding(state, id).session;
      },
      /// scope(sessionId)：原版给「会话作用域的 cordis ctx」。
      ///
      /// 宿主没有 fiber 拓扑，但**必须有 get/set/bail/effect**：原版插件的
      /// 会话作用域消费者拿到它第一件事就是 actx.get('conversation')
      /// （ui-conversation 的 QueueDock inject 就是这么写的），只回
      /// {sessionId} 会在 inject 里抛 TypeError，包装组件于是回空 #fragment，
      /// 真机表现为一条「__dshSlots.queue 返回了空树」的红色错误条。
      ///
      /// 句柄按 sessionId 缓存：sessions.sessionOf(actx) 与插件的身份比较
      /// 都要求同一个会话每次返回同一个对象。
      scope: function (sessionId) {
        if (typeof sessionId !== 'string' || sessionId.length === 0) return undefined;
        if (state.scopes[sessionId] === undefined) {
          var handle = makeBindingCtx(pluginId);
          handle.sessionId = sessionId;
          state.scopes[sessionId] = handle;
        }
        return state.scopes[sessionId];
      },
      scopeOf: function (sessionId) { return api.scope(sessionId); },
      refresh: function () { refreshSessions(state); return Promise.resolve(); },
      refreshProjections: function (sessionId) { refreshGoal(state, sessionId); return Promise.resolve(); },
      create: function (opts) {
        var args = {};
        if (opts && typeof opts.cwd === 'string') args.cwd = opts.cwd;
        if (opts && typeof opts.workspaceId === 'string') args.workspaceId = opts.workspaceId;
        var result = invoke('session/create', { request: args });
        if (!result.ok) return Promise.reject(new Error('session create failed: ' + JSON.stringify(result.error)));
        return Promise.resolve(result.value && result.value.sessionId);
      },
      search: function (query) {
        return Promise.resolve(asResult(invoke('session/search', { query: query })));
      },
      fork: function (opts) {
        return Promise.resolve(asResult(invoke('session/fork', { request: { sessionId: opts && opts.sessionId, atSeq: opts && opts.atSeq } })));
      },
      provide: function () { return {}; },
    };
    return api;
  }

  // --------------------------------------------------------------- remote 门面

  /// goals 服务：内核里是 goals/{get,create,edit,pause,resume,clear}。
  ///
  /// 参数形状差异是这里唯一的翻译工作（见 docs/WIRE-CONTRACT.md 第 2 节）：
  ///   get                 扁平 {sessionId}
  ///   create/edit/...     {request:{sessionId, ...}}
  /// 原版调用约定（ui-goal/src/client/index.ts:96-111）：
  ///   remote.goals.get(sessionId)
  ///   remote.goals.edit(sessionId, ref, { objective })
  function makeGoals(state) {

    /// get 的返回值要解一层：内核回 {goal: GoalView|null}，原版要 GoalView|undefined。
    function get(sessionId) {
      var result = invoke('goals/get', { sessionId: sessionId });
      if (!result.ok) return Promise.resolve(asResult(result));
      var view = result.value && result.value.goal ? result.value.goal : undefined;
      return Promise.resolve({ ok: true, value: view === null ? undefined : view });
    }

    /// 写操作成功后立刻让这个会话的目标缓存失效。
    ///
    /// 为什么必须做：快照是靠 K_REFRESH_MS 惰性刷新的，写完马上重绘会读到旧值
    /// （实测：goals/pause 成功、界面仍显示"进行中的目标"）。写操作是最强的
    /// 「数据变了」信号，不该等 TTL。
    function invalidate(sessionId) {
      var record = ensureSession(state, sessionId);
      record.goalFetchedAt = 0;
      record.snapshot = null;
      record.fetchedAt = 0;
      state.sessionsFetchedAt = 0;
    }

    function mutation(method, sessionId, rest) {
      var request = { sessionId: sessionId };
      if (rest !== undefined && rest !== null && typeof rest === 'object') {
        for (var key in rest) {
          if (Object.prototype.hasOwnProperty.call(rest, key)) request[key] = rest[key];
        }
      }
      var result = invoke('goals/' + method, { request: request });
      if (result !== undefined && result !== null && result.ok === true) invalidate(sessionId);
      return Promise.resolve(asResult(result));
    }

    return {
      get: get,
      create: function (sessionId, request) {
        var created = invoke('goals/create', { request: Object.assign({ sessionId: sessionId }, request || {}) });
        if (created !== undefined && created !== null && created.ok === true) invalidate(sessionId);
        return Promise.resolve(asResult(created));
      },
      edit: function (sessionId, ref, request) { return mutation('edit', sessionId, request); },
      pause: function (sessionId, ref) { return mutation('pause', sessionId, null); },
      resume: function (sessionId, ref) { return mutation('resume', sessionId, null); },
      clear: function (sessionId, ref) { return mutation('clear', sessionId, null); },
      // 内核没有 complete/block（agent_ops.cc 里只有六个端点），明确报不支持。
      complete: function () {
        return Promise.resolve({ ok: false, error: { code: 'not-supported', message: '本内核没有 goals/complete 端点' } });
      },
      block: function () {
        return Promise.resolve({ ok: false, error: { code: 'not-supported', message: '本内核没有 goals/block 端点' } });
      },
    };
  }

  /// 通用服务：remote.<service>.<method>(...args) -> Promise<RemoteResult>。
  ///
  /// 先按扁平参数调用（args[0] 若是对象就用它）；内核报 missing request 时
  /// 自动重试 {request:...}。这条自适应路径让接一个新端点不必同时改 C++ 和 JS，
  /// 代价是多一次往返（只在形状猜错时发生）。
  function makeGenericService(service) {
    return new Proxy({}, {
      get: function (_target, method) {
        if (typeof method !== 'string') return undefined;
        return function () {
          var argv = Array.prototype.slice.call(arguments);
          var path = service + '/' + method;
          var first = argv.length > 0 ? argv[0] : undefined;
          var flat = first !== null && typeof first === 'object' && !Array.isArray(first) ? first : {};
          var result = invoke(path, flat);
          if (!result.ok && result.error && typeof result.error.message === 'string' &&
              result.error.message.indexOf('missing request') >= 0) {
            var request = Object.assign({}, flat);
            if (typeof first === 'string') request.sessionId = first;
            result = invoke(path, { request: request });
          } else if (first !== null && first !== undefined && typeof first !== 'object') {
            result = invoke(path, { sessionId: first });
          }
          return Promise.resolve(asResult(result));
        };
      },
    });
  }

  // ------------------------------------------------------------- jobs 观测面
  //
  // ctx.jobs（原版 @deepseek-ai/dsh-api-job-controller 的 Client 服务）是 ui-jobs
  // 注册项的整条数据来源（ui-jobs/src/client/index.ts:48-55）：
  //   inject: () => ({
  //     hooks: { jobs: ctx.jobs.state },                                  // 裸观测源 -> useJobs
  //     watchRows: sessionId => ctx.jobs.watchRows(sessionId),
  //     observe: (sessionId, id) => ctx.jobs.observe(sessionId, id),
  //     killJob: async (sessionId, jobId) => (await ctx.jobs.kill(sessionId, jobId)).ok,
  //   })
  //
  // 以前 ctx-data 不提供这个服务，ctx.jobs 落到 ctx-compat 的通用退化门面：hooks 里
  // 的 jobs 是 undefined，渲染机把 undefined 当裸观测源去读 getSnapshot，组件拿到的
  // 快照再经选择器就是 undefined —— ui-jobs 注册项报
  // "cannot read property ... of undefined" 就是这么来的。
  //
  // 快照契约（api/job-controller/src/client/model.ts:32-41）：
  //   JobsSnapshot = { rows: { [sessionId]: JobView[] }, observed: { [jobId]: ObservedJob } }
  // 一个没人 watch、或一条作业都没有的会话**没有键**：消费方读 absence 而不是哨兵值。
  //
  // 本内核只有 job/list 与 job/kill（src/core/endpoints.cc:150），没有观测流
  // （原版 job 的 rows 帧与 job.follow 帧），所以：
  //   * rows：来自 job/list（真实数据）；
  //   * observed：恒为空对象 —— 没有观测流就没有观测态，不伪造 progress；
  //   * watchRows/observe 返回「什么都不做」的 disposer：没有流可开可关，但契约要求
  //     它们是**函数且返回 disposer**，缺一个就是 TypeError。

  var K_JOB_LABEL_MAX = 80;
  var K_JOB_SHELLS = ['pwsh', 'powershell', 'bash', 'sh', 'cmd', 'zsh'];

  /// UTF-8 字节数：优先 TextEncoder（QuickJS 与 Node 都提供），退化成逐码点计数。
  function utf8ByteLength(text) {
    if (typeof TextEncoder === 'function') {
      try { return new TextEncoder().encode(text).length; } catch (error) { /* 编码器不可用时走退化计数 */ }
    }
    var bytes = 0;
    for (var i = 0; i < text.length; i++) {
      var code = text.charCodeAt(i);
      if (code >= 0xd800 && code <= 0xdbff && i + 1 < text.length) {
        var low = text.charCodeAt(i + 1);
        if (low >= 0xdc00 && low <= 0xdfff) { bytes += 4; i++; continue; }
      }
      if (code < 0x80) bytes += 1;
      else if (code < 0x800) bytes += 2;
      else bytes += 3;
    }
    return bytes;
  }

  /// 由命令文本推导作业种类。**内核未发 kind 字段**（JobViewJson 只有 command），
  /// 这里据命令首词推导；shell 命令取其后第一个非旗标词（"pwsh -Command foo" -> "foo"）。
  /// 推导不出就是空串，不编造种类。
  function jobKindOf(record) {
    var text = typeof record.command === 'string' ? record.command.trim() : '';
    if (text.length === 0) return '';
    var words = text.split(/\s+/u);
    var head = words[0];
    if (K_JOB_SHELLS.indexOf(head.toLowerCase()) >= 0) {
      for (var i = 1; i < words.length; i++) {
        if (words[i].charAt(0) === '-') continue;
        return words[i];
      }
      return head.toLowerCase();
    }
    return head;
  }

  /// 由命令文本推导标签。**内核未发 label 字段**；原版 label 只是「生产者给的一行
  /// 标签」，命令首行截断到 K_JOB_LABEL_MAX 字符是最贴切的据实推导。
  function jobLabelOf(record) {
    if (typeof record.label === 'string' && record.label.length > 0) return record.label;
    var text = typeof record.command === 'string' ? record.command.replace(/\s+/gu, ' ').trim() : '';
    if (text.length <= K_JOB_LABEL_MAX) return text;
    return text.slice(0, K_JOB_LABEL_MAX) + '…';
  }

  /// 一条内核记录 -> 上游 JobView（jobs/jobs/src/view.ts:64-101）。
  ///
  /// 逐字段说明「据实映射」「据实推导」「留空」三种边界：
  ///   * id / status / startedAt / finishedAt / exitCode：内核原样发出，直接映射。
  ///   * kind / label：内核未发，按上面的 jobKindOf / jobLabelOf 推导。
  ///   * detail：内核未发。只写**能确定的**终态原因（exitCode 非 0 时的
  ///     "exit code: N"），其它情况省略，不编造 progress。
  ///   * output：内核发的是已保留输出的**字符串**，上游要字节环坐标
  ///     {total, earliest, spillPaths?}。total 取该字符串的实际 UTF-8 字节数；
  ///     earliest 恒 0 —— 内核没有丢弃过输出头部（agent_ops.cc 只做 4096 字符截断，
  ///     那不是 retention 丢弃，所以不能报 >0）；spillPaths 省略（内核不落 spill 文件）。
  ///   * progress / outputLimitBytes / owner：内核不发，省略（不填 0、不编造）。
  function jobViewOf(record) {
    if (record === null || typeof record !== 'object') return null;
    var id = typeof record.id === 'string' ? record.id : '';
    if (id === '') return null;
    var outputText = typeof record.output === 'string' ? record.output
      : typeof record.text === 'string' ? record.text : '';
    var view = {
      id: id,
      kind: jobKindOf(record),
      label: jobLabelOf(record),
      status: typeof record.status === 'string' ? record.status : 'running',
      startedAt: typeof record.startedAt === 'number' ? record.startedAt : 0,
      output: { total: utf8ByteLength(outputText), earliest: 0 },
    };
    if (typeof record.exitCode === 'number') {
      view.exitCode = record.exitCode;
      if (record.exitCode !== 0) view.detail = 'exit code: ' + record.exitCode;
    }
    if (typeof record.finishedAt === 'number') view.finishedAt = record.finishedAt;
    return view;
  }

  /// job/list 的 value（内核回 {items:[...]}；也容忍直接给数组）-> JobView[]。
  function jobViewsOf(value) {
    var items = null;
    if (Array.isArray(value)) items = value;
    else if (value !== null && typeof value === 'object' && Array.isArray(value.items)) items = value.items;
    if (items === null) return [];
    var out = [];
    for (var i = 0; i < items.length; i++) {
      var view = jobViewOf(items[i]);
      if (view !== null) out.push(view);
    }
    return out;
  }

  /// 造一份 jobs 服务。
  ///
  /// @param state - 本插件的会话缓存：行缓存（state.jobRows）与订阅表
  ///                （state.jobListeners）都记在它上面，插件之间互不污染。
  /// @returns { state, watchRows, observe, kill, list }；state 是裸观测源。
  function makeJobs(state) {
    var EMPTY_SNAPSHOT = { rows: {}, observed: {} };
    // 每个会话一次 job/list 的记账：TTL 与其它快照一致，同一帧渲染多个注册项时
    // 不重复打 RPC。
    if (state.jobRows === undefined) state.jobRows = {};
    if (state.jobListeners === undefined) state.jobListeners = [];
    var lastSignature = null;
    var lastSnapshot = EMPTY_SNAPSHOT;

    function rowsFor(sessionId, force) {
      var key = String(sessionId);
      var record = state.jobRows[key];
      if (record !== undefined && force !== true && nowMs() - record.fetchedAt <= K_REFRESH_MS) {
        return record.jobs;
      }
      var result = invoke('job/list', { sessionId: key });
      // 拿不到就回空数组：组件画「没有后台作业」，而不是崩或画假行。
      var jobs = result !== null && result.ok === true ? jobViewsOf(result.value) : [];
      state.jobRows[key] = { jobs: jobs, fetchedAt: nowMs(), error: result !== null && result.ok !== true ? result.error : null };
      return jobs;
    }

    // 被观察的会话集合：getSnapshot 没有入参（裸观测源契约），惰性刷新就拉
    // 集合里每个会话的行。快照里同时保留每个被观察会话的行（原版也是按会话
    // 分键的 rows，一个会话一条流）。
    var watched = {};
    var lastRefreshAt = 0;
    var currentRows = {};

    /// 拉一个会话的行并更新快照；只有签名变化才换新引用。
    /// getSnapshot 必须返回**同一个引用**直到数据变化，否则 useSyncExternalStore
    /// 每次渲染都判定变更并无限重渲染。
    function compose(sessionId, force) {
      var key = String(sessionId);
      var jobs = rowsFor(key, force);
      // 一条都没有的会话**不建键**（上游对空集就是删键）。
      if (jobs.length > 0) currentRows[key] = jobs;
      else delete currentRows[key];
      var signature = Object.keys(currentRows).map(function (sessionKey) {
        return sessionKey + ':' + currentRows[sessionKey].map(function (job) {
          return job.id + '/' + job.status + '/' + job.output.total + '/' + (job.detail === undefined ? '' : job.detail);
        }).join(',');
      }).join('|');
      if (signature !== lastSignature) {
        lastSignature = signature;
        var rows = {};
        for (var rowKey in currentRows) {
          if (Object.prototype.hasOwnProperty.call(currentRows, rowKey)) rows[rowKey] = currentRows[rowKey];
        }
        // observed 恒为空：内核没有 job/follow 观测流，观测态无从谈起。
        lastSnapshot = { rows: rows, observed: {} };
      }
      return lastSnapshot;
    }

    var source = {
      getSnapshot: function () {
        // 惰性轮询（本文件所有快照的同一套语义）：超过 K_REFRESH_MS 就同步重拉
        // 一次，然后**只在新数据时换新引用** —— 引用不变时 useSyncExternalStore
        // 判定无变化，不会陷入无限重渲染。
        if (nowMs() - lastRefreshAt > K_REFRESH_MS) {
          lastRefreshAt = nowMs();
          try {
            for (var watchedId in watched) {
              if (Object.prototype.hasOwnProperty.call(watched, watchedId)) compose(watchedId, true);
            }
          } catch (error) {
            if (global.console && typeof global.console.error === 'function') {
              global.console.error('[ctx-data] jobs.getSnapshot failed:', error && error.message ? error.message : error);
            }
          }
        }
        return lastSnapshot;
      },
      subscribe: function (fn) {
        state.jobListeners.push(fn);
        return function () {
          var at = state.jobListeners.indexOf(fn);
          if (at >= 0) state.jobListeners.splice(at, 1);
        };
      },
      /// 按会话取行的全集（\`{sessionId: JobView[]}\`），供 sessions.list 快照的
      /// \`jobsBySession\` 面复用：与 getSnapshot 走同一份行缓存，不额外打 RPC。
      /// 一条作业都没有的会话不建键，与上游对空集的处置一致。
      composeAll: function () {
        // 先把会话列表里已知的会话各拉一次。JobListAction 这类组件只读
        // jobsBySession，不调 watchRows，若这里不主动铺，表永远是空的。
        // 直接调 refreshSessions（不走 listSnapshotFresh）以免绕回
        // withJobsBySession 形成环；行缓存 TTL 内不会重复打 RPC。
        if (state.listSnapshot === null ||
            nowMs() - state.sessionsFetchedAt > K_REFRESH_MS) {
          try { refreshSessions(state); } catch (error) { /* 拿不到就当空表 */ }
        }
        var list = state.listSnapshot;
        if (list !== null && Array.isArray(list.ids)) {
          for (var i = 0; i < list.ids.length; i++) {
            try { compose(list.ids[i], false); } catch (error) { /* 单会话失败不影响别的 */ }
          }
        }
        var rows = {};
        for (var rowKey in currentRows) {
          if (Object.prototype.hasOwnProperty.call(currentRows, rowKey)) rows[rowKey] = currentRows[rowKey];
        }
        return rows;
      },
      /// 显式登记一个会话，让 getSnapshot 的惰性刷新覆盖它（JobListAction 这类
      /// 只读 jobsBySession 的组件不会走到 watchRows，靠这里把会话纳入轮询）。
      watchSession: function (sessionId) {
        if (typeof sessionId === 'string' && sessionId.length > 0) watched[sessionId] = true;
      },
      /// 拉一个会话的行进 currentRows（jobsBySession 面靠它填表）。
      compose: function (sessionId, force) {
        watched[String(sessionId)] = true;
        return compose(String(sessionId), force === true);
      },
    };

    return {
      state: source,
      // 观测流不存在：watchRows 记下会话、把该会话的行立即拉一次，然后返回空 disposer。
      watchRows: function (sessionId) {
        watched[String(sessionId)] = true;
        try { compose(String(sessionId), true); lastRefreshAt = nowMs(); } catch (error) {
          if (global.console && typeof global.console.error === 'function') {
            global.console.error('[ctx-data] jobs.watchRows failed:', error && error.message ? error.message : error);
          }
        }
        return function () {};
      },
      observe: function () { return function () {}; },
      kill: function (sessionId, jobId) {
        var result = invoke('job/kill', { id: String(jobId) });
        // 成功后让该会话的行在下次读取时失效（原版靠流收敛，这里没有流）。
        if (result !== null && result.ok === true) delete state.jobRows[String(sessionId)];
        return Promise.resolve(asResult(result));
      },
      list: function (sessionId) {
        return Promise.resolve(asResult(invoke('job/list', { sessionId: String(sessionId) })));
      },
    };
  }

  function makeRemote(pluginId, hostOn) {
    var state = ensureState(pluginId);

    /// 事件到达时同步让相关缓存失效，插件在回调里立刻读就是新值。
    ///
    /// 为什么在这里做：内核推的是「状态已经变了」的通知，而快照是按
    /// K_REFRESH_MS 惰性刷新的；不做这一步，插件拿到事件后马上重绘仍会读到
    /// 最多 500 ms 前的旧目标（实测：pause 之后条带还是「进行中的目标」）。
    /// 只认有 sessionId 的载荷，其它事件名一律不动缓存。
    function invalidateForEvent(name, payload) {
      // plugin/needsRender 是「插件自己 setState 了，客户端要重画」的通知：
      // 重画会重新走 inject + useSyncExternalStore，若快照还在 TTL 里就会读到
      // 旧数据（实测症状：重绘后标签仍是「进行中的目标」）。所以它也一并失效。
      if (name !== 'goal/activation-changed' && name !== 'plugin/needsRender') return;
      var sessionId = payload !== null && typeof payload === 'object' ? payload.sessionId : undefined;
      if (typeof sessionId !== 'string' || sessionId.length === 0) return;
      var record = ensureSession(state, sessionId);
      record.goalFetchedAt = 0;
      record.snapshot = null;
      record.fetchedAt = 0;
      state.sessionsFetchedAt = 0;
    }

    /// 本插件内的一轮派发：单个 listener 抛错不影响其它 listener。
    /// 宿主推来的事件与 $emit 手动的都走这里，语义只有一份。
    function emitLocal(name, payload) {
      invalidateForEvent(name, payload);
      var list = state.eventHandlers[name] || [];
      for (var i = 0; i < list.length; i++) {
        try { list[i](payload); } catch (error) {
          if (global.console && typeof global.console.error === 'function') {
            global.console.error('[ctx-data] remote listener failed:', error);
          }
        }
      }
    }

    /// 每个事件名只向宿主登记一次（ctx.on -> PluginHost::owned_events_）。
    ///
    /// 宿主的 BroadcastPluginEvent 是**同步**调 JS 的派发线程，它按事件名遍历
    /// 订阅者；所以这里必须把监听表合到一条宿主订阅上，而不是每个 listener
    /// 各登记一条（否则 N 个订阅者就有 N 次 JS 调用）。
    /// 登记不上（原生 ctx.on 缺失/抛错）不是错误：$emit 仍然能驱动本地监听。
    var hostSubscribed = state.hostSubscribed || (state.hostSubscribed = {});
    function ensureHostSubscription(name) {
      if (typeof hostOn !== 'function' || hostSubscribed[name] === true) return;
      hostSubscribed[name] = true;
      try {
        hostOn(name, function (payload) { emitLocal(name, payload); });
      } catch (error) {
        hostSubscribed[name] = false;
        if (global.console && typeof global.console.error === 'function') {
          global.console.error('[ctx-data] remote.$on 无法向宿主登记 "' + name + '":', error);
        }
      }
    }

    var remote = {
      /// 事件订阅：登记到本插件的监听表，并（每种事件名只做一次）向宿主
      /// ctx.on 登记 —— 于是宿主侧的 BroadcastPluginEvent 能真的投递到这里。
      /// 返回 disposer（原版契约），只摘掉这一个 listener。
      $on: function (name, handler) {
        if (typeof handler !== 'function') return function () {};
        var list = state.eventHandlers[name];
        if (list === undefined) list = state.eventHandlers[name] = [];
        list.push(handler);
        ensureHostSubscription(name);
        return function () {
          var at = list.indexOf(handler);
          if (at >= 0) list.splice(at, 1);
        };
      },
      /// 手动派发（宿主/探针可以直接驱动订阅者，不必绕 RPC）。
      $emit: emitLocal,
      goals: makeGoals(state),
    };
    // 其它服务按需生成（remote.session / remote.commands / ...）。
    return new Proxy(remote, {
      get: function (target, prop) {
        if (prop in target) return target[prop];
        if (typeof prop !== 'string') return undefined;
        var created = makeGenericService(prop);
        target[prop] = created;
        return created;
      },
    });
  }

  // -------------------------------------------------------- 挂到 ctx 的工具


  // ------------------------------------------------- 真实数据的 slot 渲染适配
  //
  // 原版 slot 框架在渲染一个注册项时自己会：取 binding -> 调 spec.inject(sessionId)
  // -> 把 injected 值 + useProjection/useSession 等「站席 hook」交给组件。
  // 本宿主的渲染由 Dart 侧发起（plugin/render 只给 componentPath + props），
  // 所以这里给每个带 inject 的注册项造一个包装组件，由它补齐那些 props。
  //
  // 暴露方式：挂在插件导出对象的 __dshSlots 上，于是
  //   plugin/render { pluginId, componentPath: '__dshSlots.<key>', props: {sessionId} }
  // 就能用真实数据渲染原版组件 —— 插件代码一行不改。

  /// 每个插件/会话一份的 binding 缓存：面对象必须身份稳定，否则
  /// useSyncExternalStore 每次渲染都会重新订阅（subscribe 身份在变）。
  ///
  /// 注意：本文件里 ensureBinding 有两个调用风格 —— 数据层叫
  /// ensureBinding(state, sessionId)，包装组件叫 ensureBinding(state, ctx, sessionId)。
  /// 函数声明会被提升、后声明的覆盖先声明的，所以**只能有一份生效实现**，
  /// 且它必须容忍两种实参个数；否则 sessionId 会落进 ctx 形参，binding 拿到
  /// undefined（组件侧表现为 "session is unavailable"）。
  function ensureBinding(state, ctxOrSessionId, maybeSessionId) {
    var sessionId = typeof maybeSessionId === 'string' ? maybeSessionId : ctxOrSessionId;
    if (typeof sessionId !== 'string' || sessionId.length === 0) return undefined;
    if (state.bindings[sessionId] === undefined) {
      state.bindings[sessionId] = makeBinding(state, sessionId);
    }
    return state.bindings[sessionId];
  }

  /// 注册项的 slug。规则只有一份：ctx-compat.js 的 slotSlug（也挂在全局
  /// `__dshSlotSlug` 上）。这里保留入口是为了不让本文件的调用点分散判断，
  /// 但**不重复实现** —— 两份实现漂移就等于 plugin/slots 给的 componentPath
  /// 与真实发布的键对不上（Dart 侧会渲染成空白）。
  function slugOf(spec) {
    if (typeof global.__dshSlotSlug === 'function') return global.__dshSlotSlug(spec);
    var raw = spec.id || spec.key || spec.name || 'slot';
    return String(raw).replace(/[^A-Za-z0-9_]/g, '_');
  }

  // ------------------------------------------------- 会话节点折叠（chat.node）
  //
  // 原版 conversation.chat.node 的 owner props 是 { node, ... }，其中 node 由
  // ConversationNodeDefinition 的 match/start/buildViewNode 从事件流折出来
  // （ui-chat/src/client/conversation-nodes/*.ts，共 24 个 kind）。本宿主没有
  // 那套装配引擎，所以在 JS 侧折一份**同形状**的节点列表：
  //
  //   foldChatNodes(records, sessionId) -> { nodes: { [kind]: [node...] }, evidence: { [kind]: true } }
  //
  // 纯函数：不读全局、不碰 bridge、不做缓存。单测可以直接喂 session/messages
  // 的 records 数组（那里每条形如 {type:'event', event:{type,seq,time,data}}）。
  //
  // 覆盖范围（明确）：只折 user。其余 23 个 kind 只在事件流里存在该类证据时
  // 报 evidence（渲染成占位，见 makeSlotComponent），不假装折出来了。
  //
  // 折叠规则来源（逐条对照原版）：
  //   * 事件类型与 surface 判定：message.ts:85-91 的 match() ——
  //     type==='user/message' 且 isAppendSurfaceEvent 且不是 compact-checkpoint；
  //   * 节点字段：common.ts:52-74 的 chatNode() ——
  //     {key, kind, id, target:'chat', anchorSeq, location, visibility, data}；
  //   * data：records.ts:42-51 的 UserMessageNode ——
  //     {kind:'user', messageId, seq, time, content, source}；
  //   * key/id：runtime-client.js 的 conversationContextKey(kind,id)，
  //     kind 取 Definition 的 'input-message'，context.id 取消息 id。

  /// 事件里这些类型一旦出现，就说明对应 kind 有内容可渲染（占位而非空态）。
  var CHAT_NODE_EVIDENCE = {
    'assistant-step': 'assistant/message',
    'tool-call': 'tool/call',
    'turn-process': 'turn/start',
    'turn-tail': 'turn/end',
  };

  /// Definition 局部键：<kind 长度>:<kind><id>（与 runtime-client 的实现一致）。
  function chatContextKey(kind, id) {
    return String(kind.length) + ':' + kind + id;
  }

  /// 是不是「追加到 surface 尾部」的事件。
  ///
  /// 原版要求事件带 surfaceOp 且为 'append'（surface.ts:89-93）。本内核写事件时
  /// **不带** surfaceOp（endpoints.cc / engine.cc 的 user_event 只有 type/seq/time/data），
  /// 照原版严格判会把所有内核事件都丢掉。所以：缺失视为 append，
  /// 显式给出替换操作（对象，形如 {op:'replace'}）的才排除。
  function isAppendOrigin(event) {
    var op = event.surfaceOp;
    if (op === undefined || op === null) return true;
    return op === 'append';
  }

  /// 从一条 user/message 事件里读消息体。
  ///
  /// 两种形状都要认（真实会话日志与本内核的写入方式不同）：
  ///   * 会话日志（packages/core/session 的 UserMessage）：data = {id, role, content, source}
  ///   * 本内核（endpoints.cc:329-341 / engine.cc:1969-1986）：data = {message:{role,content}, source}
  function chatMessageOf(event) {
    var data = event.data !== null && typeof event.data === 'object' ? event.data : {};
    var message = data.message !== null && typeof data.message === 'object' ? data.message : data;
    return {
      data: data,
      id: data.id === undefined || data.id === null ? undefined : String(data.id),
      content: Array.isArray(message.content) ? message.content : [],
      source: data.source,
      role: typeof message.role === 'string' ? message.role : undefined,
    };
  }

  /// 事件流 -> Chat 节点列表 + 证据表。
  ///
  /// @param records - session/messages 的 records（[{type:'event', event:{...}}]），
  ///                  也接受裸事件数组。
  /// @param sessionId - 会话 id（本函数目前不依赖它，保留给 location 投影扩展）。
  /// @returns {{nodes: Object, evidence: Object}}，nodes 按 kind 分组。
  function foldChatNodes(records, sessionId) {
    var nodes = {};
    var evidence = {};
    if (!Array.isArray(records)) return { nodes: nodes, evidence: evidence };
    for (var i = 0; i < records.length; i++) {
      var envelope = records[i];
      var event = envelope !== null && typeof envelope === 'object' && envelope.event !== undefined
        ? envelope.event : envelope;
      if (event === null || typeof event !== 'object') continue;
      var type = event.type;
      if (typeof type !== 'string') continue;
      var seq = typeof event.seq === 'number' ? event.seq : 0;
      var time = typeof event.time === 'number' ? event.time : 0;

      // 未实现 kind 的证据：只看类型，不折内容。
      for (var kindName in CHAT_NODE_EVIDENCE) {
        if (CHAT_NODE_EVIDENCE[kindName] === type) evidence[kindName] = true;
      }
      if (type !== 'user/message') continue;
      if (!isAppendOrigin(event)) continue;

      var message = chatMessageOf(event);
      var source = message.source;
      var sourceKind = source !== null && typeof source === 'object' ? source.kind : undefined;
      if (sourceKind === 'compact-checkpoint') continue;
      if (sourceKind !== 'user') {
        // 非人类输入（运行时上下文、goal 续跑提示、skill 注入…）：原版落成
        // context / turn-trigger 节点，这里只登记证据，不折内容。
        evidence.context = true;
        continue;
      }
      // 本内核不写 data.id：没有 id 时用 seq 造稳定身份（同一会话内唯一、
      // 不随重渲染变化）。有 id 时（真实会话日志）原样用它。
      var identity = message.id !== undefined ? message.id : 'seq:' + seq;
      var list = nodes.user !== undefined ? nodes.user : (nodes.user = []);
      list.push({
        key: chatContextKey('input-message', identity),
        kind: 'user',
        id: identity,
        target: 'chat',
        anchorSeq: seq,
        // 引擎持有的 Location（turn/step 层级）本宿主还没投影：如实标 unresolved。
        location: { kind: 'unresolved' },
        visibility: 'visible',
        data: {
          kind: 'user',
          messageId: message.id !== undefined ? message.id : undefined,
          seq: seq,
          time: time,
          content: message.content,
          source: source === undefined ? null : source,
        },
      });
    }
    return { nodes: nodes, evidence: evidence };
  }

  /// 造一个「用真实数据渲染原版组件」的包装组件。
  ///
  /// 它只做原版框架在同一位置做的三件事：
  ///   1) 从 ctx.sessions.binding(sessionId) 拿 Session（ObservableSnapshot 半边）；
  ///   2) 调注册项自己的 inject(sessionId) 拿 injected 面（onEdit/onPause/.../hooks）；
  ///   3) 提供 useProjection(key) 与 use<HookName> 两个站席 hook。
  function makeSlotComponent(pluginId, state, ctx, spec) {
    var React = typeof global.__dshRequire === 'function' ? global.__dshRequire('react') : null;
    var injectedCache = {};  // sessionId -> inject() 的返回值

    /// 一次 plugin/render 内共享的会话节点折叠结果。
    ///
    /// 为什么按「一次渲染」而不是按 TTL 缓存：会话事件是持续增长的，跨请求的
    /// 缓存会让界面停在旧节点上（这正是 ctx-data 里其它快照必须失效的原因）。
    /// 这里由文件末尾追加的 __dshExpandBegin 包装在每个 plugin/render 开始时清空，
    /// 因此一次渲染最多读一次 session/messages，即使页面同时渲染多个 chat.node
    /// 注册项也不会重复读盘。
    function chatNodesForRender(sessionId) {
      var cache = global.__dshChatNodeRenderCache;
      if (cache === null || cache === undefined) cache = global.__dshChatNodeRenderCache = { bySession: {} };
      var hit = cache.bySession[sessionId];
      if (hit !== undefined) return hit;
      var result = invoke('session/messages', { request: { sessionId: sessionId, maxMessages: 200 } });
      var records = result.ok && result.value && Array.isArray(result.value.records) ? result.value.records : [];
      hit = foldChatNodes(records, sessionId);
      hit.error = result.ok ? null : result.error;
      cache.bySession[sessionId] = hit;
      return hit;
    }

    /// 本帧的 ChatSnapshot：由会话节点折叠结果现算，结构对齐 ui-chat 的契约。
    ///
    /// 字段集见 packages/client/ui-chat/src/client/contract/snapshot.ts:111-118：
    ///   order / nodes（ChatNodeStore）/ locations / navigation / timeline / legacy。
    /// 少一个成员就是一次 TypeError（ChatView 第一句读 order，ChatNodeSeat 读
    /// nodes.get，StatsLine 读 legacy.nodes），所以这里给全，而不是只给 order。
    ///
    /// 语义：所有节点都来自本帧从 session/messages 折叠出来的真实事件；没有
    /// 折叠出来的 kind 不会凭空出现（不会伪造消息）。
    function chatSnapshotForRender(sessionId) {
      var folded = chatNodesForRender(sessionId);
      var order = [];
      var nodeMap = new Map();
      for (var kind in folded.nodes) {
        if (!Object.prototype.hasOwnProperty.call(folded.nodes, kind)) continue;
        var group = folded.nodes[kind];
        for (var i = 0; i < group.length; i++) {
          order.push(group[i].key);
          nodeMap.set(group[i].key, group[i]);
        }
      }
      var noSub = function () { return function () {}; };
      var none = function () { return undefined; };
      return {
        order: order,
        nodes: {
          get: function (key) { return nodeMap.get(key); },
          source: function (key) {
            return { getSnapshot: function () { return nodeMap.get(key); }, subscribe: noSub };
          },
          bottomSource: function () {
            return { getSnapshot: function () { return false; }, subscribe: noSub };
          },
          turnDataSource: function () {
            return { getSnapshot: function () { return []; }, subscribe: noSub };
          },
          processSource: function () { return { getSnapshot: none, subscribe: noSub }; },
          values: function () { return order.map(function (key) { return nodeMap.get(key); }); },
        },
        locations: {
          getTurn: function () { return []; },
          getStep: function () { return []; },
        },
        navigation: { items: function () { return []; } },
        timeline: { turnOrder: [], turns: new Map() },
        legacy: {
          nodes: order.map(function (key) { return nodeMap.get(key); }),
          turnTimings: new Map(),
          turnEnds: new Map(),
          partial: null,
          runningCalls: [],
        },
      };
    }

    /// 未实现 kind 的占位：有证据才画，且绝不抛错。
    ///
    /// 为什么必须有占位而不是空树：客户端把「空树」判成 inject 失败并画红条
    /// （见 plugin_slot_host.dart 的空树启发式），而缺实现是**预期状态**，
    /// 必须一眼看出缺的是哪一类，同时让同级节点继续渲染。
    function chatNodePlaceholder(kind) {
      if (React === null) return null;
      return React.createElement('div', {
        'data-unimplemented-kind': kind,
        style: { opacity: '0.6', fontSize: '12px', padding: '4px 0' },
      }, 'conversation.chat.node:' + kind + '（宿主尚未折叠该节点类型）');
    }

    /// 用户内容 Factory 的替身：按文本块渲染，附件与其它块降级成占位文本。
    ///
    /// 原版的 conversation.chat.user.content 是 ui-chat 注册的 Factory；本宿主
    /// 没有 Factory 运行时，所以这里实现它的**契约子集**：吃 UserContentInput，
    /// 返回可渲染的 ReactNode。任何意外块类型都只降级，不抛。
    function renderUserContent(input) {
      if (React === null) return null;
      var content = input !== null && typeof input === 'object' && input.content !== null
        && typeof input.content === 'object' ? input.content : {};
      var text = typeof content.text === 'string' ? content.text : '';
      var attachments = Array.isArray(content.attachments) ? content.attachments : [];
      var extraBlocks = Array.isArray(content.extraBlocks) ? content.extraBlocks : [];
      var children = [];
      if (attachments.length > 0) {
        children.push(React.createElement('div', {
          'data-message-attachments': true,
          style: { fontSize: '12px', opacity: '0.7' },
        }, attachments.map(function (item) {
          var kind = item !== null && typeof item === 'object' ? item.type : undefined;
          if (kind === 'file') {
            var name = item.file !== null && typeof item.file === 'object' && typeof item.file.name === 'string'
              ? item.file.name : '?';
            return '[file] ' + name + ' ';
          }
          return '[image] ';
        }).join('')));
      }
      if (text !== '') children.push(React.createElement('span', { 'data-text': true }, text));
      if (extraBlocks.length > 0) {
        children.push(React.createElement('div', {
          'data-extra-blocks': String(extraBlocks.length),
          style: { fontSize: '12px', opacity: '0.6' },
        }, '+' + extraBlocks.length + ' block'));
      }
      return React.createElement('div', { 'data-user-content': true }, children);
    }

    /// useDisclosure() 的空实现：每次调用一个有独立展开状态的闭包。
    ///
    /// 契约（ui-chat contract/slots.ts 的 UseDisclosure）：返回
    /// { expanded, setExpanded, toggle }。状态只在本组件内有效，宿主不持有；
    /// 初值 false = 折叠（与原版「默认收起」一致）。
    function chatNodeDisclosure() {
      var ReactApi = React;
      if (ReactApi === null || ReactApi === undefined || typeof ReactApi.useState !== 'function') {
        return {
          expanded: false,
          setExpanded: function () {},
          toggle: function () {},
        };
      }
      var pair = ReactApi.useState(false);
      var expanded = pair[0];
      var setExpanded = pair[1];
      return {
        expanded: expanded,
        setExpanded: setExpanded,
        toggle: function () { setExpanded(!expanded); },
      };
    }

    /// 稳定的空 ref：useGroupAction 的返回类型（RefObject<HTMLDivElement>）。
    var CHAT_NODE_EMPTY_REF = { current: null };
    function chatNodeEmptyRef() { return CHAT_NODE_EMPTY_REF; }

    /// 图片加载器的替身：永远 resolve 成空串（本宿主没有附件授权通道）。
    ///
    /// 契约要求它不抛：组件会 await loadImage(ref)，抛错会让整行进错误边界。
    function chatNodeLoadImage() {
      return Promise.resolve('');
    }
    chatNodeLoadImage.peek = function () { return undefined; };
    chatNodeLoadImage.__dshStub = true;
    // tool.call.toolview 的 block：本宿主一次 plugin/render 只渲染一个组件，
    // 也没有「这一行的块数据」，所以给**该阶段结构等价**的空块。
    //
    // 为什么是 'start' 而不是 'result'：原版语义里 result 块的 name 可能为空
    // （call 掉出窗口），而 start 块「参数完整、尚无结果」，正是本宿主能如实
    // 声称的最强事实；因此各 Row 的 'kind' in block 判为非结果块，走 args 分支，
    // 卡片模型（read/search/web/todo/diff）按契约返回 null（工具名对不上），
    // 整行退回 ToolRow 的空摘要 —— 不是伪造内容，也不是崩溃。
    function emptyToolViewPhase() {
      // ToolArgs = PartialArguments（packages/util/values/src/partial-json.ts:76）：
      // 每个读法都是 total 的 —— 缺字段回 undefined / false，绝不抛。空视图
      // 因此逐条按契约回答，组件读哪一个都不会落到「不是函数」。
      var args = {
        isSealed: true,
        invalid: false,
        append: function () {},
        settle: function () { return args; },
        refresh: function () { return false; },
        closed: function () { return true; },
        keys: function () { return []; },
        has: function () { return false; },
        complete: function () { return false; },
        stringLength: function () { return undefined; },
        stringExceeds: function () { return false; },
        text: function () { return undefined; },
        textPrefix: function () { return undefined; },
        value: function () { return undefined; },
      };
      return {
        phase: 'start',
        block: {
          phase: 'start',
          callId: '',
          name: '',
          argsRaw: '{}',
          args: args,
          turn: 0,
          step: 0,
          time: 0,
          subCalls: [],
        },
      };
    }

    /// 图片加载器的空实现（tool.call.toolview 的 owner 面 loadImage）。
    function noopLoadImage() {
      return Promise.resolve('');
    }
    noopLoadImage.peek = function () { return undefined; };
    noopLoadImage.__dshStub = true;
    var t = ctx.locale !== undefined && typeof ctx.locale.bind === 'function'
      ? ctx.locale.bind(spec.locale) : function (key) { return key; };

    function injectedFor(sessionId) {
      var cached = injectedCache[sessionId];
      if (cached !== undefined) return cached;
      // inject 有两种合法形态（原版两处都支持）：
      //   * 函数 inject(sessionId)   —— 渲染期工厂（ui-goal 的 GoalDock、ui-chat 的 ChatView）；
      //   * 对象 { props?, hooks?, keyedHooks? } —— 静态声明（ui-chat 的 CHAT_NODE_INJECT /
      //     CHAT_FLOW_INJECT 就是这种：hooks 里放的是 SlotHookFactory 而非观测源）。
      // 以前只认函数，对象形态被当成「没有 inject」，于是 chat.node / chat.flow 的
      // 三个 hook（turnData / disclosure / groupAction）永远拿不到，
      // assistant-step 一渲染就 "useTurnData is not a function"。
      if (spec.inject !== null && typeof spec.inject === 'object') {
        cached = spec.inject;
        injectedCache[sessionId] = cached;
        return cached;
      }
      if (typeof spec.inject !== 'function') {
        cached = {};
      } else {
        try {
          cached = spec.inject(sessionId) || {};
        } catch (error) {
          // inject 抛错（原版语义：这个会话不可用）。记下原因并让组件不渲染。
          cached = { __error: error && error.message ? error.message : String(error) };
        }
      }
      injectedCache[sessionId] = cached;
      return cached;
    }

    function useSnapshot(source) {
      if (React === null || typeof React.useSyncExternalStore !== 'function') {
        return source.getSnapshot();
      }
      return React.useSyncExternalStore(source.subscribe, source.getSnapshot, source.getSnapshot);
    }

    /// 站席 hook：useProjection(key) —— 原版用它读会话投影（goal/title/...）。
    function useProjection(key) {
      var binding = ensureBinding(state, ctx, currentSessionId);
      return useSnapshot(binding.session.projections.faceOf(key));
    }

    /// 站席 hook：useSession(selector) —— 读本会话的 SessionSnapshot。
    ///
    /// 以前这里没有覆盖，组件拿到的是 slot-props 的兜底 useSession（选择器
    /// 收到 undefined），于是 QueueDock 第一句 useSession(s => s.pendingSubmissions)
    /// 就崩成 TypeError。原版契约（SessionStandardProps）里它就是会话快照。
    function useSession(selector) {
      var binding = ensureBinding(state, ctx, currentSessionId);
      var snapshot = binding === undefined ? undefined : useSnapshot(binding.session);
      return typeof selector === 'function' ? selector(snapshot) : snapshot;
    }

    var currentSessionId = '';

    /// 造一个 keyed 槽位的 hook 工厂用的 hookContext（原版由注册项的 hookContext
    /// 声明字段，ui-chat 的 ChatNodeHookContext 是
    /// { turnData, disclosureReset, useGroupAction }）。
    ///
    /// 本宿主没有 Turn 数据索引，也没有视口隐藏运行时，所以三项都给**同形状的
    /// 空值**：turnData 无、disclosureReset 是恒 0 的观测源、groupAction 返回稳定
    /// 空 ref。工厂因此能造出真的 hook（组件调到的是函数），只是数据为空。
    var EMPTY_HOOK_SOURCE = {
      getSnapshot: function () { return undefined; },
      subscribe: function () { return function () {}; },
    };
    var DISCLOSURE_RESET_SOURCE = {
      getSnapshot: function () { return 0; },
      subscribe: function () { return function () {}; },
    };
    var STABLE_EMPTY_REF = { current: null };
    var hookContext = {
      turnData: undefined,
      disclosureReset: DISCLOSURE_RESET_SOURCE,
      useGroupAction: function () { return STABLE_EMPTY_REF; },
      motion: { rows: [], subscribe: function () { return function () {}; } },
    };

    return function DshSlotHost(props) {
      var sessionId = props && typeof props.sessionId === 'string' ? props.sessionId : '';
      currentSessionId = sessionId;
      if (sessionId === '') {
        return React === null ? null : React.createElement('#fragment', null);
      }
      var injected = injectedFor(sessionId);
      if (injected.__error !== undefined) {
        // 明确把 inject 的失败画出来，而不是渲染一个空盒子。
        return React.createElement('#fragment', null);
      }
      // 工厂形态的 hooks 需要 standard kit 作为第一个实参（原版签名
      // (standard, hookContext) => hook）。这里先算一份：与后面铺给组件的
      // 那份是**同一次调用**的结果，避免两套不一致。
      var hookStandard = null;
      var slotPropsApi = global.__dshSlotProps;
      if (slotPropsApi !== undefined && slotPropsApi !== null && typeof slotPropsApi.standardProps === 'function') {
        hookStandard = slotPropsApi.standardProps(pluginId);
      }
      var hookValues = {};
      var hooks = injected.hooks;
      if (hooks !== null && typeof hooks === 'object') {
        for (var name in hooks) {
          if (!Object.prototype.hasOwnProperty.call(hooks, name)) continue;
          (function (hookName, source) {
            var hookKey = 'use' + hookName.charAt(0).toUpperCase() + hookName.slice(1);
            // hooks 成员有两种形态（原版两处都支持，见 ui-slots 的 SlotHookFactory）：
            //   * 裸观测源 {getSnapshot, subscribe} —— 渲染机包成选择器 hook；
            //   * 工厂 (standard, hookContext) => hook —— 渲染机在 keyed 槽位那一层
            //     用当时的 standard kit 与 hookContext 现造一个 hook。
            // 以前只认第一种，ui-chat 的 CHAT_NODE_INJECT / CHAT_FLOW_INJECT（全是
            // 工厂）就被当成观测源，组件第一句 useTurnData(...) 直接不是函数。
            if (typeof source === 'function') {
              var produced = null;
              try {
                produced = source(hookStandard, hookContext);
              } catch (error) {
                produced = null;
              }

              if (typeof produced === 'function') {
                hookValues[hookKey] = produced;
                return;
              }
              // 工厂抛错/返回非函数：退化成同签名的空 hook（绝不回 undefined）。
              hookValues[hookKey] = function () { return undefined; };
              return;
            }
            hookValues[hookKey] = function (selector) {
              var snapshot = useSnapshot(source);
              return typeof selector === 'function' ? selector(snapshot) : snapshot;
            };
          })(name, hooks[name]);
        }
      }
      // 全局标准 kit（useRemoteAccess / useResource / usePanelInfo / useShortcuts…）
      // 与会话标准 kit（useProjection / sessionId）必须排在 inject **之前**：
      // 原版顺序是 kit 先铺、inject 覆盖、owner 最后，插件可以按需覆盖某个 hook，
      // 但缺省时一定拿得到。以前这里只给 useProjection，于是 ui-sidebar 的
      // useRemoteAccess、ui-goal 的 useGoalActivation 全在渲染第一句就崩。
      var childProps = {};
      if (hookStandard !== null) {
        for (var standardName in hookStandard) {
          if (Object.prototype.hasOwnProperty.call(hookStandard, standardName)) {
            childProps[standardName] = hookStandard[standardName];
          }
        }
      }
      for (var key in injected) {
        if (!Object.prototype.hasOwnProperty.call(injected, key) || key === 'hooks') continue;
        childProps[key] = injected[key];
      }
      childProps.useProjection = useProjection;
      childProps.useSession = useSession;
      childProps.sessionId = sessionId;
      for (var hookName in hookValues) {
        if (Object.prototype.hasOwnProperty.call(hookValues, hookName)) {
          childProps[hookName] = hookValues[hookName];
        }
      }
      childProps.t = t;
      childProps.__dshSessionId = sessionId;
      // tool.call.toolview 的 owner 面：phase（'preparing'|'start'|'result'）与 block（
      // ToolCallBlock：preparing 头 / 已派发调用 / ToolResultNode）。原版由 ui-tool 的
      // ToolCallTree.toolCallPhase(block) 给出 { phase, block } 再 spread 进 owner props；
      // 本宿主一次 plugin/render 只有一个组件、没有块数据，缺了这两份就是组件在做
      // `'kind' in block` / `block.args` / `block.parentCallId` 时对 undefined 崩。
      // 给**该阶段结构等价的空块**而不是伪造内容，组件因此走自己的空态分支；
      // 有块数据（owner props）时由下面的 owner 合并在最后覆盖。
      if (spec.name === 'tool.call.toolview') {
        var emptyToolView = emptyToolViewPhase();
        childProps.phase = emptyToolView.phase;
        childProps.block = emptyToolView.block;
        // toolName 是 ToolCallCommonProps 的必填项（契约 slots.ts:61「Wire Tool name
        // and keyed dispatch value」）：原版渲染机把它铺在 owner props 上，DetailsRow
        // 的 detailIcon(toolName) 第一句就是 toolName.startsWith(...)，缺了直接 TypeError。
        // 它的真值就是**本注册项的槽位键**（keyed slot 的分发值），逐字与 name/key 一致。
        childProps.toolName = typeof spec.key === 'string' ? spec.key : '';
        childProps.openFile = function () {};
        childProps.loadImage = noopLoadImage;
        childProps.useDisclosure = chatNodeDisclosure;
      }

      // ---- 通用 Factory 座位 ----
      //
      // 工厂定义（registerFactory）的组件拿的是 Factory 版 props：除五份 shares
      // 之外还有 renderSlot / renderSlotChain / renderFactorySlot / useFactorySlot。
      // 本宿主没有原版渲染机，这些座位按「没有注册项 / 用调用方给的 fallback」
      // 退化 —— 组件因此能渲染出骨架，而不是在第一次解构 renderSlot 时崩
      // （ui-conversation 的 UserText、ui-chat 的 UserContent 都是这种）。
      childProps.renderSlot = function (name, owner, opts) {
        return opts !== undefined && opts !== null && opts.fallback !== undefined
          ? opts.fallback : null;
      };
      childProps.renderSlotChain = childProps.renderSlot;
      childProps.renderFactorySlot = function (name, owner, opts) {
        return opts !== undefined && opts !== null && opts.fallback !== undefined
          ? opts.fallback : null;
      };
      childProps.useFactorySlot = function (name, fallback) { return fallback; };

      // ---- conversation.chat.node：owner props（node）与三个依赖面的补齐 ----
      //
      // 原版这些组件收到的 props 是「五份 shares」：owner props（node 等）、
      // 会话 standard kit、inject 面、store、renderFactorySlot/renderSlotChain。
      // 这里补最后一份里 chat.node 真正会用到的那几个（ui-chat 的 UserMessageNodeView
      // 第一句就读 node.data，然后调 renderFactorySlot 与 renderSlotChain）。
      var chatKey = spec.name === 'conversation.chat.node' && typeof spec.key === 'string'
        ? spec.key : null;
      if (chatKey !== null) {
        childProps.renderFactorySlot = function (name, input) {
          // 只认 ui-chat 官方那个 Factory 名；其余名字按「没有该 Factory」返回 null，
          // 与原版「工厂未注册时 renderFactorySlot 返回 fallback」一致。
          if (name === 'conversation.chat.user.content') return renderUserContent(input);
          return null;
        };
        // 设备上装的 ui-chat 是更早的版本，owner props 里叫 renderMessageImages
        // （不是 Factory 名）。两个名字都给，同一份替身实现 —— 组件只取其一。
        childProps.renderMessageImages = function (input) {
          var images = input !== null && typeof input === 'object' && Array.isArray(input.images)
            ? input.images : [];
          if (images.length === 0) return null;
          if (React === null) return null;
          return React.createElement('div', {
            'data-message-images': String(images.length),
            style: { fontSize: '12px', opacity: '0.7' },
          }, '[' + images.length + ' image]');
        };
        childProps.renderSlotChain = function () { return null; };
        childProps.renderSlot = function () { return null; };
        childProps.renderMessageImages = function (input) {
          var images = input !== null && typeof input === 'object' && Array.isArray(input.images)
            ? input.images : [];
          if (images.length === 0) return null;
          if (React === null) return null;
          return React.createElement('div', {
            'data-message-images': String(images.length),
            style: { fontSize: '12px', opacity: '0.7' },
          }, '[' + images.length + ' image]');
        };
        childProps.loadImage = chatNodeLoadImage;
        childProps.forkAt = function () {};
        childProps.openFile = function () {};
        childProps.inspectCall = undefined;
        // node 级三个 hook 工厂（ChatNodeInjected：turnData / disclosure / groupAction）。
        //
        // 原版由 slot 渲染机在 keyed 槽位那一层按 hookContext 现造；本宿主没有
        // hookContext（也没有 Turn 数据索引），所以给**同签名、空值**的稳定实现：
        //   useTurnData(key)        -> undefined（这一轮没有该类数据）
        //   useDisclosure()         -> 各自独立的展开状态 + setter（组件自己管开合）
        //   useGroupAction(...)     -> 稳定的空 ref（不做视口隐藏）
        childProps.useTurnData = function () { return undefined; };
        childProps.useDisclosure = function () { return chatNodeDisclosure(); };
        childProps.useGroupAction = function () { return chatNodeEmptyRef(); };
        childProps.useGroupHeaderAction = function () {};
        // Turn 进程的 owner 状态（turn-process 节点第一句就检查它）：给一个
        // 折叠起来的最小 state，语义是「这一轮的过程没有可展示内容」。
        if (childProps.turnProcess === undefined) {
          childProps.turnProcess = {
            hasContent: false,
            foldable: false,
            open: false,
            spec: { turn: 0, answerStep: 0 },
            setOpen: function () {},
          };
        }
        // useChat(selector)：早期 ui-chat 的会话快照选择器。组件用它判断
        // 「这一行是不是最后一条用户消息」（决定操作条的显隐）。本宿主没有
        // 增量快照引擎，按本帧折叠结果现算一份同形状快照再套选择器；选择器
        // 只会读 order/nodes，不会写。
      }
      // useChat：会话级 Chat 快照选择器（ui-chat 的 ChatView / DetailsPanel /
      // ApprovalCommand，以及 chat.node 节点视图都读它）。
      //
      // 快照按「本帧折叠结果」现算一份**结构等价**的对象：order / nodes（真
      // Map）/ locations / navigation / timeline / legacy 全给。选 ChatSnapshot
      // 的契约（ui-chat contract/snapshot.ts:111-118）而不是只给 order，
      // 是因为组件读的字段不止一个：ChatView 读 navigation.items() 与 timeline，
      // ChatNodeSeat 读 nodes.get(key)，StatsLine 读 legacy.nodes。
      childProps.useChat = function (selector) {
        var snapshot = chatSnapshotForRender(sessionId);
        return typeof selector === 'function' ? selector(snapshot) : snapshot;
      };

      // 「本帧没有内容」与「渲染失败」必须可区分。
      //
      // 原版 slot 框架里，组件返回 null 就是这一格没有内容（TodoDock 在
      // 没有 todo 时、QueueDock 在队列为空时都返回 null），Web 端什么都不画。
      // 本宿主把 null 序列化成空 #fragment，客户端那条「空树 = inject 失败」
      // 的启发式于是把正常空态画成红色错误条。
      //
      // 处理方式：组件输出之后固定附一个空标记节点。
      //
      // 「这一格没有内容」在原版里有两种写法：组件自己返回 null（QueueDock
      // 队列为空时），或它渲染的子组件返回 null（TodoDock → TodoPanel 没有
      // todo 时）。后者在包装组件这一层看不出来，所以不能靠「判断返回值」
      // 区分；固定附一个无子节点、无样式命中的标记节点，两种空态就都不会
      // 变成空 #fragment。有内容时它排在内容之后、高度为 0，不占位。
      var marker = React.createElement('div', {
        'data-dsh-slot': String(spec.key || spec.id || spec.name || 'slot'),
      });
      // conversation.chat.node 是 keyed slot：原版一次渲染一格，由父组件
      // ChatNodeSeat 按 nodeKey 逐个 renderSlot。本宿主一次 plugin/render 只能
      // 渲染一个组件，所以这里把该 kind 的**全部**节点一起渲染出来（一次调用
      // 画出整个会话里这一类行），形状对齐原版 owner props = { node, ... }。
      if (chatKey !== null) {
        var folded = chatNodesForRender(sessionId);
        var kindNodes = folded.nodes[chatKey];
        var list;
        if (Array.isArray(kindNodes) && kindNodes.length > 0) {
          list = kindNodes.map(function (node, index) {
            var owner = {};
            var ownerName;
            for (ownerName in childProps) {
              if (Object.prototype.hasOwnProperty.call(childProps, ownerName)) owner[ownerName] = childProps[ownerName];
            }
            owner.node = node;
            return React.createElement(spec.component, owner, 'chatnode:' + String(node.key || index));
          });
        } else if (folded.evidence[chatKey] === true) {
          // 有该类证据但还没折叠：画占位，绝不空树、绝不抛错。
          list = [chatNodePlaceholder(chatKey)];
        } else {
          // 没有该类证据 = 这一格本来就没有内容（与原版「该类节点不存在」一致）。
          // 仍然带上 marker，避免客户端把正常空态判成 inject 失败。
          list = [marker];
          return list;
        }
        list.push(marker);
        return list;
      }
      // ---- chain 槽位：先跑注册项自己的 select（原版渲染机的裁决步骤） ----
      //
      // 原版语义（ui-slots src/index.ts:300-320）：chain 渲染时按 priority 依次调
      // entry.select(owner)，**第一个非 null 的返回**当选，作为该组件的 `matched`
      // prop；全部 null 则走调用方给的 fallback（通常什么都不画）。
      //
      // 本宿主的 plugin/render 没有 owner props（Dart 侧只给 sessionId），所以
      // select 拿到的是空 owner：它要么抛（把 undefined 当对象读），要么规规矩矩
      // 返回 null。两种都收敛成「这一条不认领」—— 这正是「没有待审批」时
      // ApprovalPanel 本该走的路（不画 composebar 覆盖层），而不是把 undefined
      // 塞进 matched 让它崩在 approval.callId 上。
      if (typeof spec.select === 'function') {
        var matched = null;
        try {
          matched = spec.select({});
        } catch (error) {
          matched = null;
        }
        if (matched === null || matched === undefined) {
          return [marker];
        }
        childProps.matched = matched;
      }

      // 用数组子节点而不是 React.Fragment：协调器把数组摊平成兄弟节点，
      // 效果与 Fragment 等价，且不引入 Symbol 类型判断。
      return [React.createElement(spec.component, childProps), marker];
    };
  }

  /// 解析插件导出对象。
  ///
  /// 为什么要多一步：插件目录 id 是 package 名把 '/' 换成 '_' 后的结果
  /// （fetch.cc:IdFromPackageName），而 bundle 在 __ModuleLoader__ 里登记的 id
  /// 是原始包名。这里按「精确 id -> 唯一登记项 -> 与 id 尾部匹配的登记项」
  /// 依次尝试，与 loader.js 的 __dshApplyPlugin 用同一套兜底规则。
  function resolveExports(pluginId) {
    if (typeof global.__dshLoadPlugin !== 'function') return null;
    try { return global.__dshLoadPlugin(pluginId); } catch (error) { /* 继续兜底 */ }
    var loader = global.__ModuleLoader__;
    var ids = loader !== undefined && typeof loader.ids === 'function' ? loader.ids() : [];
    if (ids.length === 1 && ids[0] !== pluginId) {
      try { return global.__dshLoadPlugin(ids[0]); } catch (error) { /* 放弃 */ }
    }
    var tail = pluginId.replace(/^@/, '').replace(/_/g, '/');
    for (var i = 0; i < ids.length; i++) {
      if (ids[i] === tail || ids[i].replace(/\//g, '_') === pluginId.replace(/^@/, '')) {
        try { return global.__dshLoadPlugin(ids[i]); } catch (error) { /* 继续 */ }
      }
    }
    return null;
  }

  /// 把包装组件挂到插件导出对象上（__dshSlots.<slug>）。
  function publishSlot(pluginId, slotKey, component) {
    var exports = resolveExports(pluginId);
    if (exports === null || typeof exports !== 'object') return false;
    var slots = exports.__dshSlots;
    if (slots === null || typeof slots !== 'object') {
      slots = {};
      exports.__dshSlots = slots;
    }
    slots[slotKey] = component;
    return true;
  }

  /// 记下每个插件的 slot 注册规格（含 inject 工厂），供宿主/探针按真数据驱动。
  /// 原版 slot 框架会在渲染时自己调 inject；本宿主的渲染由 Dart 侧驱动，
  /// 需要一条「拿到注册项 -> 调 inject(sessionId) -> 渲染组件」的路径。
  function captureSlotSpecs(pluginId, ctx, state) {
    var slots = ctx.slots;
    if (slots === undefined || slots === null || typeof slots.register !== 'function') return;
    if (slots.__dshDataWrapped === true) return;
    var all = global.__dshSlotSpecs || (global.__dshSlotSpecs = {});
    var list = all[pluginId];
    if (list === undefined) list = all[pluginId] = [];
    var original = slots.register;
    var markPublished = typeof slots.__dshMarkPublished === 'function'
      ? slots.__dshMarkPublished
      : function () {};
    // 包装 ctx.slots.register —— **所有**注册路径都必须经过这里：
    //   * 插件的直接 ctx.slots.register(...)；
    //   * ctx.slots.registerFactory(...)（ctx-compat 里它现在转发到同一个
    //     register，不再新建门面绕开本包装）。
    // 这样工厂定义也会被发布成 \`__dshSlots.<slug>\` 包装组件，
    // plugin/slots 里 hasComponent=true 的每一条都能被 plugin/render 渲染。
    slots.register = function (spec, Component, meta) {
      var out = original.apply(slots, arguments);
      // 无 inject 的注册项同样要发布包装组件。
      //
      // 原版 slot 框架对「有没有 inject」没有区别对待；本宿主以前只在有
      // inject 时发布 __dshSlots.<slug>，于是 ui-conversation 的 TodoDock
      // （register 时不带 inject，靠站席 useProjection 取投影）在 plugin/slots
      // 里明明 hasComponent=true，plugin/render 却永远「找不到组件」——
      // 真机 dock 上的红条就是这么来的。包装组件对无 inject 的注册项只做
      // 透传：不注入额外成员，只补齐站席 hook（useProjection/t/sessionId）。
      // 组件既可能是函数，也可能是 memo/forwardRef 包出来的对象
      // （ui-chat 的聊天节点视图全是 React.memo），两种都要发布。
      var renderable = typeof Component === 'function' ||
        (Component !== null && typeof Component === 'object' && Component.$$typeof !== undefined);
      if (spec && renderable) {
        var key = slugOf(spec);
        var entry = {
          name: spec.name,
          key: spec.key,
          id: spec.id,
          order: spec.order,
          locale: spec.locale,
          componentPath: '__dshSlots.' + key,
          // 这条登记项来自 registerFactory 还是 register（宿主/探针按它区分）。
          factory: meta !== undefined && meta !== null && meta.factory === true,
        };
        // 包装组件：用真实 binding + inject 的返回值渲染原版组件。
        var wrapper = makeSlotComponent(pluginId, state, ctx, {
          name: spec.name,
          key: spec.key,
          id: spec.id,
          locale: spec.locale,
          inject: spec.inject,
          // chain 槽位的裁决函数：包装组件渲染前必须先问它「这一条认不认领」。
          // 漏掉这个字段，ApprovalPanel 就会拿着 undefined 的 matched 去读
          // approval.callId（"reading 'payload' of undefined"）。
          select: spec.select,
          component: Component,
        });
        entry.published = publishSlot(pluginId, key, wrapper);
        // 回填到 ctx-compat 的登记项上：plugin/slots 读的就是那一侧。
        markPublished(spec, entry.published);
        list.push(entry);
      }
      return out;
    };
    slots.__dshDataWrapped = true;
  }

  /// 把真实数据门面装到 ctx 上（幂等；宿主没装数据桥时保持 ctx-compat 的退化门面）。
  function attach(ctx, pluginId) {
    if (ctx === null || ctx === undefined) return ctx;
    var id = typeof pluginId === 'string' && pluginId.length > 0 ? pluginId : '(anonymous)';
    if (!isUsable()) {
      ctx.__dshHostData = {
        available: false,
        reason: bridge() === null
          ? 'global.__dshHostBridge 不存在（宿主没装数据桥）'
          : '数据桥已存在但没有装配 Provider（Engine::Start 没跑 RegisterEndpoints？）',
      };
      return ctx;
    }
    ctx.sessions = makeSessions(id);
    // 原生 ctx.on：ctx-compat.js 在 apply 早期把它包成「返回 disposer」的形态，
    // 但这里拿到的是同一个 C 绑定（登记进 PluginHost::owned_events_）。保存它，
    // $on 用它把监听表挂到宿主的事件派发上。ctx-compat 可能在 apply 期间再包
    // 一层，但我们已经在 attach 里取过引用，调用语义不受影响。
    var hostOn = typeof ctx.on === 'function' ? ctx.on : null;
    ctx.remote = makeRemote(id, hostOn);
    // ctx.jobs：ui-jobs 的 inject 读 ctx.jobs.state / watchRows / observe / kill。
    // 已经有真实服务时（宿主另行装配）不覆盖。
    var dataState = ensureState(id);
    if (ctx.jobs === undefined && (typeof ctx.get !== 'function' || ctx.get('jobs') === undefined)) {
      var jobsService = makeJobs(dataState);
      ctx.jobs = jobsService;
      if (typeof ctx.provide === 'function') ctx.provide('jobs', jobsService);
    }
    // sessions.list 的 jobsBySession 面复用同一份行缓存（见 withJobsBySession）。
    // 注意路径是 ctx.jobs.state —— makeJobs 返回的门面把观测源放在 state 上
    // （watchRows/observe/kill/list 才在顶层），composeAll/watchSession 加在源上。
    if (dataState.jobsSource === undefined && ctx.jobs !== undefined &&
        ctx.jobs.state !== undefined && typeof ctx.jobs.state.composeAll === 'function') {
      dataState.jobsSource = ctx.jobs.state;
    }
    // runtime-client.js 的 SessionsService.list 也要这个面（见那边的注释）。
    // 它是宿主侧 useSessions 绑定的源，与 ctx.sessions.list 是两条链路。
    if (typeof global.__dshCtxData === 'object' && global.__dshCtxData !== null &&
        (typeof global.__dshCtxData.jobsSourceForEvaluation !== 'function' ||
         global.__dshCtxData.jobsSourcePluginId === undefined)) {
      global.__dshCtxData.jobsSourcePluginId = id;
    }
    captureSlotSpecs(id, ctx, dataState);
    ctx.__dshHostData = { available: true, bridgeVersion: K_BRIDGE_VERSION };
    // 记下每个插件的 ctx：宿主/探针要按**真实调用路径**驱动插件（例如调用
    // ctx.remote.goals.pause 而不是绕过 JS 直接打 RPC），必须能拿到它。
    // 只增不改，不影响插件行为。
    var contexts = global.__dshCtxData && global.__dshCtxData.contexts;
    if (contexts === undefined) contexts = {};
    contexts[id] = ctx;
    if (global.__dshCtxData !== undefined) global.__dshCtxData.contexts = contexts;
    return ctx;
  }

  // 包一层 __dshExtendContext：ctx-compat.js 负责形态，本文件负责数据。
  // 为什么用包装而不是改 ctx-compat.js：那个文件还会被别的改动动到，
  // 数据接线单独成文件后，两边各自演进而不冲突。
  function wrapExtend() {
    var previous = global.__dshExtendContext;
    if (typeof previous !== 'function') return false;
    if (previous.__dshDataWrapped === true) return true;
    var wrapped = function (ctx, pluginId) {
      var out = previous(ctx, pluginId);
      try {
        return attach(out === undefined ? ctx : out, pluginId);
      } catch (error) {
        if (global.console && typeof global.console.error === 'function') {
          global.console.error('[ctx-data] attach failed:', error && error.message ? error.message : error);
        }
        return out;
      }
    };
    wrapped.__dshDataWrapped = true;
    global.__dshExtendContext = wrapped;
    return true;
  }

  var ok = wrapExtend();

  /// 每次 plugin/render 开始时清空「本帧的会话节点折叠」缓存。
  ///
  /// 为什么挂在 __dshExpandBegin 上：内核的 PluginRender 一定会在渲染前调用它
  /// （render_rpc.cc 的 ExpandSession），所以它就是「一次渲染」的起点。渲染结束
  /// 不清（__dshExpandEnd 之后同一帧内可能还有序列化读取），下次 begin 时会整体
  /// 丢掉，因此不会跨请求陈旧。
  function wrapExpandBegin() {
    var previous = global.__dshExpandBegin;
    if (typeof previous !== 'function') return false;
    if (previous.__dshChatNodeWrapped === true) return true;
    var wrapped = function (rootKey, pluginId) {
      global.__dshChatNodeRenderCache = { bySession: {} };
      return previous(rootKey, pluginId);
    };
    wrapped.__dshChatNodeWrapped = true;
    global.__dshExpandBegin = wrapped;
    return true;
  }

  var expandWrapped = wrapExpandBegin();

  global.__dshCtxData = {
    /// pluginId -> ctx：给宿主/探针按真实调用路径驱动插件用。
    contexts: {},
    available: isUsable,
    invoke: invoke,
    attach: attach,
    /// 事件流 -> Chat 节点列表的折叠函数（纯函数，单测直接调）。
    foldChatNodes: foldChatNodes,
    /// 本帧折叠缓存是否已挂上 __dshExpandBegin（诊断用）。
    chatNodeCacheWrapped: expandWrapped,
    /// 取当前 pluginId 的 jobs 源（\`composeAll\` / \`watchSession\` 在里面）。
    /// runtime-client 的 SessionsService.list 靠它算出 jobsBySession 面
    /// （见那边 jobsRowsFromHost 的注释）。
    jobsSourceForEvaluation: function () {
      var pluginId = global.__dshCtxData.jobsSourcePluginId;
      if (typeof pluginId !== 'string') return null;
      var state = ensureState(pluginId);
      return state.jobsSource === undefined ? null : state.jobsSource;
    },
    /// 诊断：一次拿全「会话列表 + 每个会话的目标」，给探针/RPC 用。
    probe: function (pluginId) {
      var state = ensureState(typeof pluginId === 'string' ? pluginId : '(anonymous)');
      var list = listSnapshotFresh(state);
      var rows = [];
      for (var i = 0; i < list.ids.length; i++) {
        var id = list.ids[i];
        var summary = list.byId[id] || {};
        var goal = goalSnapshotFresh(state, id);
        rows.push({
          sessionId: id,
          title: summary.title,
          running: summary.running === true,
          updatedAt: summary.updatedAt || 0,
          goal: goal === undefined ? 'undefined' : goal,
        });
      }
      return {
        ready: ok,
        bridge: bridge() === null ? null : { version: global.__dshHostBridge.version, available: isUsable() },
        sessions: rows,
      };
    },
  };

  if (typeof global.__dshRegister === 'function') {
    global.__dshRegister('dsh/ctx-data', function (module) {
      module.exports = global.__dshCtxData;
    });
  }
  if (typeof module === 'object' && module !== null && module.exports) {
    module.exports = global.__dshCtxData;
  }
})(typeof globalThis !== 'undefined' ? globalThis : this);