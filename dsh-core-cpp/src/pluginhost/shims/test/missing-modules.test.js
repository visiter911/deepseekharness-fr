// SPDX-License-Identifier: Apache-2.0
// test/missing-modules.test.js —— 补上的四个运行期依赖 + loader 兜底收紧。
//
// 覆盖点：
//   * loader.require.strict：缺模块直接抛错；关掉后恢复兜底；
//   * __dshShimReport().stubbed：只收「真的被 require 过」的名字，并带命中次数；
//   * schema-form：7 个原版导出全部存在，路径/编辑/校验语义对齐原版；
//   * runtime-client：原版 35 个导出名逐个存在（防止 import 拿到 undefined）；
//   * web-react：7 个原版导出；bindSnapshotSelector/useInvoke/createSlotRenderer 可用；
//   * virtual：useVirtualizer 返回全量条目与 getTotalSize；
//   * ui-slots：SlotCore 的 register/spec/entries/version/声明校验。
'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const path = require('node:path');
const fs = require('node:fs');
const vm = require('node:vm');

const SHIM_DIR = path.join(__dirname, '..');

/// 原版导出名清单（从下载的 npm 包构建产物里逐个 grep exports.X = 得到）。
const ORIGINAL_EXPORTS = {
  'dsh-client-runtime/client': [
    'ConversationEventRegistry', 'ConversationLocationIndex', 'ConversationNodeAssembler',
    'ConversationViewRegistry', 'DirectoryBrowseError', 'EMPTY_CHAT_SNAPSHOT', 'PendingWait',
    'SessionCreateError', 'SessionHistoryService', 'SessionProvideChannel', 'SessionsService',
    'SettingsScopeController', 'SlotsService', 'WorkspaceCreateError', 'WorkspacesService',
    'apply', 'bindSettingsScope', 'contextForm', 'contextProvenance', 'conversationContextKey',
    'createScope', 'createSnapshotStore', 'defineStore', 'displayFailureMessage',
    'emptyAssistantBlock', 'indexSubagentDescendants', 'inject', 'isAppendSurfaceEvent',
    'isReplacementSurfaceEvent', 'isTokenDelta', 'resolveWorkspacePath', 'scopeOf',
    'shallowEqual', 'toAssistantBlock', 'toAssistantBlocks', 'workspaceTitleOf',
  ],
  'dsh-client-schema-form': [
    'deletePath', 'getPath', 'hasPath', 'nodeAtPath', 'rehydrateSchema', 'setPath',
    'validateDraft',
  ],
  'dsh-client-web-react': [
    'SessionProvider', 'SlotAssemblyError', 'SlotOwnershipError', 'StaleAuthorizationError',
    'bindSnapshotSelector', 'createSlotRenderer', 'useInvoke',
  ],
  'ui-slots': ['SlotCore', 'SlotOwnershipError', 'StaleAuthorizationError', 'resolveSlotLabel'],
  'react-virtual': [
    'Virtualizer', 'defaultKeyExtractor', 'defaultRangeExtractor', 'observeElementRect',
    'observeWindowRect', 'observeElementOffset', 'observeWindowOffset', 'measureElement',
    'windowScroll', 'elementScroll', 'approxEqual', 'debounce', 'memo', 'notUndefined',
    '_resetIOSDetectionForTests', 'useVirtualizer', 'useWindowVirtualizer',
  ],
};

/// 把 shims 目录装进一份全局（等价于 QuickJS 里的求值顺序）。
///
/// 与 _harness.js 的差别：这里要装的是「运行期依赖层」（client-store / ui-slots /
/// schema-form / runtime-client / web-react / virtual），它们之间通过
/// global.__dshRequire 互相取，所以先建一个最小的注册表 require。
function loadRuntimeShims() {
  const registry = new Map();
  const globalObject = globalThis;
  const previousRegister = globalObject.__dshRegister;
  const previousRequire = globalObject.__dshRequire;
  globalObject.__dshRegister = function register(name, factory) {
    registry.set(name, factory);
  };
  globalObject.__dshRequire = function requireShim(name) {
    const factory = registry.get(name);
    if (factory === undefined) throw new Error("cannot find module '" + name + "'");
    const module = { exports: {} };
    factory(module, module.exports, globalObject.__dshRequire);
    return module.exports;
  };

  function load(file) {
    const full = path.join(SHIM_DIR, file);
    delete require.cache[require.resolve(full)];
    return require(full);
  }

  const internal = load('_internal.js');
  const jsx = load('jsx-runtime.js');
  const react = load('react.js');
  const reconciler = load('reconciler.js');
  const reactDom = load('react-dom.js');
  const clsx = load('clsx.js');
  const clientStore = load('client-store.js');
  const uiSlots = load('ui-slots.js');
  const schemaForm = load('schema-form.js');
  const runtimeClient = load('runtime-client.js');
  const webReact = load('web-react.js');
  const virtual = load('virtual.js');

  return {
    internal, jsx, react, reconciler, reactDom, clsx,
    clientStore, uiSlots, schemaForm, runtimeClient, webReact, virtual,
    registry,
    restore() {
      globalObject.__dshRegister = previousRegister;
      globalObject.__dshRequire = previousRequire;
    },
  };
}

/// 在新 vm 上下文里只装 loader（不装任何 shim），用于测兜底与 strict。
function freshLoader() {
  const context = vm.createContext({});
  context.globalThis = context;
  const source = fs.readFileSync(path.join(SHIM_DIR, 'loader.js'), 'utf8');
  vm.runInContext(source, context, { filename: 'loader.js' });
  return context;
}

// ------------------------------------------------------------------ loader

test('loader：缺 @deepseek-ai/* 时兜底为空对象并记进 stubbed', () => {
  const context = freshLoader();
  const stub = context.__dshRequire('@deepseek-ai/dsh-client-whatever/client');
  assert.equal(typeof stub, 'object');
  assert.deepEqual(Array.from(context.__dshShimReport().stubbed),
    ['@deepseek-ai/dsh-client-whatever/client']);
  // 只收「真的被 require 过」的名字：注册表里的其它名字不进 stubbed。
  assert.equal(context.__dshShimReport().strict, false);
});

test('loader：stubbedDetail 记录命中次数，重复 require 不重复登记', () => {
  const context = freshLoader();
  context.__dshRequire('@deepseek-ai/dsh-client-a');
  context.__dshRequire('@deepseek-ai/dsh-client-a');
  const report = context.__dshShimReport();
  assert.deepEqual(Array.from(report.stubbed), ['@deepseek-ai/dsh-client-a']);
  assert.equal(report.stubbedDetail.length, 1);
  assert.equal(report.stubbedDetail[0].hits, 2);
  assert.equal(typeof report.stubbedDetail[0].firstAt, 'string');
});

test('loader：require.strict = true 后缺模块直接抛错，并报出命中次数与首帧', () => {
  const context = freshLoader();
  context.__dshRequire('@deepseek-ai/dsh-client-b');
  context.__dshRequire.strict = true;
  assert.equal(context.__dshShimReport().strict, true);
  // 之前兜底过的名字被摘出注册表，重新 require 必须抛。
  assert.throws(() => context.__dshRequire('@deepseek-ai/dsh-client-b'),
    /require\.strict is ON/);
  // 关闭后恢复兜底（同一次 require 重新登记）。
  context.__dshRequire.strict = false;
  assert.equal(typeof context.__dshRequire('@deepseek-ai/dsh-client-b'), 'object');
});

test('loader：非 @deepseek-ai/* 的缺失名字始终抛错（不兜底）', () => {
  const context = freshLoader();
  assert.throws(() => context.__dshRequire('zod'), /cannot find module 'zod'/);
  assert.throws(() => context.__dshRequire('@tanstack/unknown'), /cannot find module/);
  context.__dshRequire.strict = true;
  assert.throws(() => context.__dshRequire('@tanstack/unknown'), /cannot find module/);
});

test('loader：clearStubs 复位诊断，但不影响已兜底的对象', () => {
  const context = freshLoader();
  const stub = context.__dshRequire('@deepseek-ai/dsh-client-c');
  context.__dshRequire.clearStubs();
  assert.deepEqual(Array.from(context.__dshShimReport().stubbed), []);
  assert.equal(context.__dshRequire('@deepseek-ai/dsh-client-c'), stub);
});

test('loader：ui-primitives 的 npm 子路径别名到内部分片注册名', () => {
  const context = freshLoader();
  const data = { exportNames: ['Button'] };
  context.__dshRegister('ui-primitives/data', (module) => { module.exports = data; });
  // 插件 require 的是 npm 子路径，宿主注册的是内部分片名。
  assert.equal(context.__dshRequire('@deepseek-ai/dsh-client-ui-primitives/data'), data);
  assert.deepEqual(Array.from(context.__dshShimReport().stubbed), []);
  // 没有别名的子路径仍然走兜底（并进 stubbed，便于排查）。
  const unknown = context.__dshRequire('@deepseek-ai/dsh-client-ui-primitives/unknown');
  assert.equal(typeof unknown, 'object');
  assert.deepEqual(Array.from(context.__dshShimReport().stubbed),
    ['@deepseek-ai/dsh-client-ui-primitives/unknown']);
});

// ------------------------------------------------------------ 导出完整性

test('每个新 shim 都覆盖原版的全部运行期导出', () => {
  const shims = loadRuntimeShims();
  try {
    const actual = {
      'dsh-client-runtime/client': shims.runtimeClient,
      'dsh-client-schema-form': shims.schemaForm,
      'dsh-client-web-react': shims.webReact,
      'ui-slots': shims.uiSlots,
      'react-virtual': shims.virtual,
    };
    for (const name of Object.keys(ORIGINAL_EXPORTS)) {
      const moduleExports = actual[name];
      assert.ok(moduleExports, 'missing module ' + name);
      for (const exportName of ORIGINAL_EXPORTS[name]) {
        assert.notEqual(moduleExports[exportName], undefined,
          name + ' is missing export ' + exportName);
      }
    }
  } finally {
    shims.restore();
  }
});

test('模块按包名注册（含 /client 子路径）', () => {
  const shims = loadRuntimeShims();
  try {
    for (const name of [
      '@deepseek-ai/dsh-client-runtime',
      '@deepseek-ai/dsh-client-runtime/client',
      '@deepseek-ai/dsh-client-schema-form',
      '@deepseek-ai/dsh-client-schema-form/client',
      '@deepseek-ai/dsh-client-web-react',
      '@deepseek-ai/dsh-client-web-react/client',
      '@deepseek-ai/dsh-client-ui-slots',
      '@tanstack/react-virtual',
      '@tanstack/virtual-core',
    ]) {
      assert.ok(shims.registry.has(name), 'not registered: ' + name);
    }
  } finally {
    shims.restore();
  }
});

// --------------------------------------------------------------- ui-slots

test('ui-slots：SlotCore 的声明/注册/注销与版本语义', () => {
  const shims = loadRuntimeShims();
  try {
    const { SlotCore } = shims.uiSlots;
    const core = new SlotCore();
    // 'root' 是内建的 single/root 声明。
    assert.deepEqual(Object.assign({}, core.spec('root')), { kind: 'single', scope: 'root' });

    const disposer = core.register({
      name: 'root',
      children: { 'shell.bottom': { kind: 'single', scope: 'root' } },
    }, function Bottom() {});
    assert.equal(core.spec('shell.bottom').kind, 'single');
    const versionAfterRegister = core.getVersion('shell.bottom');

    const entry = core.entries('root')[0];
    assert.equal(typeof entry.component, 'function');
    assert.equal(core.isLive(entry), true);

    const entryDisposer = core.register({ name: 'shell.bottom' }, function Slot() {});
    assert.equal(core.entries('shell.bottom').length, 1);
    // single 槽位重复注册必须抛错（原版加载期校验）。
    assert.throws(() => core.register({ name: 'shell.bottom' }, function Again() {}),
      /already has a registration/);
    entryDisposer();
    assert.equal(core.entries('shell.bottom').length, 0);
    assert.ok(core.getVersion('shell.bottom') > versionAfterRegister);

    disposer();
    assert.equal(core.entries('root').length, 0);
    assert.equal(core.spec('shell.bottom'), undefined);
  } finally {
    shims.restore();
  }
});

test('ui-slots：keyed/list 的身份校验与链式排序', () => {
  const shims = loadRuntimeShims();
  try {
    const { SlotCore } = shims.uiSlots;
    const core = new SlotCore();
    core.register({
      name: 'root',
      children: {
        'chat.node': { kind: 'keyed', scope: 'session' },
        'composer.dock': { kind: 'list', scope: 'session' },
        'turn.tail': { kind: 'chain', scope: 'session' },
      },
    }, function Root() {});

    assert.throws(() => core.register({ name: 'chat.node' }, function A() {}), /requires options.key/);
    core.register({ name: 'chat.node', key: 'user' }, function A() {});
    assert.throws(() => core.register({ name: 'chat.node', key: 'user' }, function B() {}),
      /already has an entry for key/);

    core.register({ name: 'composer.dock', id: 'b', order: 20 }, function B() {});
    core.register({ name: 'composer.dock', id: 'a', order: 10 }, function A() {});
    assert.deepEqual(core.entries('composer.dock').map((e) => e.options.id), ['a', 'b']);

    core.register({ name: 'turn.tail', select: () => null, priority: 5 }, function T1() {});
    assert.throws(() => core.register({ name: 'turn.tail' }, function T2() {}), /requires options.select/);
  } finally {
    shims.restore();
  }
});

// ------------------------------------------------------------- schema-form

test('schema-form：路径读写不可变、deletePath 不存在的分支原样返回', () => {
  const { schemaForm } = loadRuntimeShims();
  const draft = { providers: { a: { api: 'openai' } } };
  const next = schemaForm.setPath(draft, ['providers', 'a', 'baseURL'], 'https://x');
  assert.equal(schemaForm.getPath(next, ['providers', 'a', 'baseURL']), 'https://x');
  assert.equal(draft.providers.a.baseURL, undefined, 'setPath 不能改原对象');
  assert.equal(schemaForm.hasPath(next, ['providers', 'a', 'baseURL']), true);
  assert.equal(schemaForm.hasPath(next, ['providers', 'b']), false);

  const removed = schemaForm.deletePath(next, ['providers', 'a', 'baseURL']);
  assert.equal(schemaForm.hasPath(removed, ['providers', 'a', 'baseURL']), false);
  assert.equal(schemaForm.deletePath(removed, ['providers', 'zzz']), removed);

  // 数组下标：路径里用字符串也能读。
  assert.equal(schemaForm.getPath({ list: [{ id: 1 }, { id: 2 }] }, ['list', '1', 'id']), 2);
});

test('schema-form：rehydrateSchema 还原 schemastery 信封并支持 nodeAtPath/validateDraft', () => {
  const { schemaForm } = loadRuntimeShims();
  // 原版 Schema.toJSON() 的形态：{ uid, refs: { uid -> 节点 } }。
  const envelope = {
    uid: 1,
    refs: {
      1: {
        type: 'object',
        meta: { default: {} },
        dict: {
          providers: 2,
        },
      },
      2: {
        type: 'dict',
        meta: { default: {} },
        inner: 3,
      },
      3: {
        type: 'object',
        meta: { default: {} },
        dict: {
          api: 4,
        },
      },
      4: {
        type: 'union',
        list: [
          { type: 'const', value: 'openai' },
          { type: 'const', value: 'anthropic' },
        ],
      },
    },
  };
  const root = schemaForm.rehydrateSchema(envelope);
  const node = schemaForm.nodeAtPath(root, ['providers', 'x', 'api']);
  assert.equal(node.type, 'union');
  assert.deepEqual(node.list.map((entry) => entry.value), ['openai', 'anthropic']);

  // 校验：合法值通过，非法值给出带路径的消息。
  assert.equal(schemaForm.validateDraft(node, 'openai'), undefined);
  assert.match(schemaForm.validateDraft(node, 'nope'), /^expected union but got "nope"/);
  // required 缺失要报错；未 required 的缺失放行。
  const required = schemaForm.rehydrateSchema({ type: 'string', meta: { required: true } });
  assert.match(schemaForm.validateDraft(required, undefined), /missing required value/);
  const optional = schemaForm.rehydrateSchema({ type: 'string' });
  assert.equal(schemaForm.validateDraft(optional, undefined), undefined);
  assert.equal(schemaForm.validateDraft(optional, 42), 'expected string but got 42');
});

test('schema-form：createSchemaForm/SchemaForm 产出宿主元素树', () => {
  const shims = loadRuntimeShims();
  try {
    const form = shims.schemaForm.createSchemaForm({ label: 'provider' });
    const tree = form.render({
      type: 'object',
      dict: {
        api: { type: 'string', meta: { default: 'openai' } },
        retries: { type: 'number', meta: { min: 0, max: 10 } },
      },
    }, { api: 'anthropic', retries: 3 });
    // 顶层是 fieldset，里面每个字段是一行 label。
    assert.equal(tree.type, 'fieldset');
    assert.equal(tree.props['data-path'], '');
    const rows = tree.props.children[1];
    assert.equal(rows.length, 2);
    assert.equal(rows[0].type, 'label');
    const control = rows[0].props.children[1];
    assert.equal(control.type, 'input');
    assert.equal(control.props.defaultValue, 'anthropic');
    assert.equal(control.props.type, 'text');
    const numberControl = rows[1].props.children[1];
    assert.equal(numberControl.props.type, 'number');
    assert.equal(numberControl.props.min, 0);
    // 组件形态走同一条路径。
    const element = shims.schemaForm.SchemaForm({ schema: { type: 'string' }, value: 'x' });
    assert.equal(element.type, 'label');
  } finally {
    shims.restore();
  }
});

// ---------------------------------------------------------- runtime-client

test('runtime-client：内容块分类、首 token、表面事件与原版一致', () => {
  const { runtimeClient } = loadRuntimeShims();
  assert.deepEqual(runtimeClient.toAssistantBlock({ type: 'text', text: 'hi' }),
    { kind: 'text', text: 'hi' });
  assert.deepEqual(runtimeClient.toAssistantBlock({ type: 'tool-call', id: 7, name: 'fs', arguments: '{}' }),
    { kind: 'tool-call', callId: '7', name: 'fs', argsRaw: '{}' });
  assert.deepEqual(runtimeClient.emptyAssistantBlock('reasoning'), { kind: 'reasoning', text: '' });
  assert.equal(runtimeClient.isTokenDelta({ type: 'text-delta', text: 'x' }), true);
  assert.equal(runtimeClient.isTokenDelta({ type: 'text-delta', text: '' }), false);
  assert.equal(runtimeClient.isTokenDelta({ type: 'mystery' }), false);
  assert.equal(runtimeClient.isAppendSurfaceEvent({ type: 'user/message', surfaceOp: 'append' }), true);
  assert.equal(runtimeClient.isAppendSurfaceEvent({ type: 'user/message' }), false);
  assert.equal(runtimeClient.isReplacementSurfaceEvent({
    type: 'tool/result', surfaceOp: { start: 1, end: 2 },
  }), true);
});

test('runtime-client：上下文投影、失败文案与路径工具', () => {
  const { runtimeClient } = loadRuntimeShims();
  assert.deepEqual(runtimeClient.contextProvenance({ kind: 'plugin', plugin: 'todo' }),
    { role: 'inject', label: 'todo' });
  assert.deepEqual(runtimeClient.contextProvenance({
    kind: 'session-reference', references: [{ label: 'a' }, { label: 'b' }],
  }), { role: 'recall', label: 'a, b' });
  assert.deepEqual(runtimeClient.contextProvenance(null), { role: 'inject', label: null });
  assert.equal(runtimeClient.contextForm({ form: 'recall' }), 'recall');
  assert.equal(runtimeClient.contextForm({ form: 'unknown' }), null);
  assert.equal(runtimeClient.displayFailureMessage({ code: 'AUTH' }), 'API key is invalid');
  assert.equal(runtimeClient.displayFailureMessage({ message: 'boom' }), 'boom');
  assert.equal(runtimeClient.workspaceTitleOf(String.raw`C:\work\repo\`), 'repo');
  assert.equal(runtimeClient.workspaceTitleOf('/home/u/repo'), 'repo');
  assert.equal(runtimeClient.resolveWorkspacePath('/w', 'a/b'), '/w/a/b');
  assert.equal(runtimeClient.resolveWorkspacePath('/w', '/abs'), '/abs');
  assert.equal(runtimeClient.resolveWorkspacePath(String.raw`C:\w`, String.raw`D:\abs`), String.raw`D:\abs`);
  assert.equal(runtimeClient.conversationContextKey('turn', '9'), '4:turn9');
});

test('runtime-client：store 契约（update/set/subscribe/persist）', () => {
  const { runtimeClient } = loadRuntimeShims();
  const store = runtimeClient.createSnapshotStore({ n: 1 });
  let notifications = 0;
  const unsubscribe = store.subscribe(() => { notifications += 1; });
  store.update((draft) => { draft.n = 2; });
  assert.equal(store.getSnapshot().n, 2);
  assert.equal(notifications, 1);
  store.set({ n: 3 });
  assert.equal(notifications, 2);
  unsubscribe();
  store.set({ n: 4 });
  assert.equal(notifications, 2);

  const handle = runtimeClient.defineStore({
    init: () => ({ count: 0 }),
    persist: 'demo',
    actions: { inc(draft) { draft.count += 1; } },
  });
  const instance = handle.create('s1');
  instance.actions.inc();
  assert.equal(instance.getSnapshot().count, 1);
  instance.clearPersisted();
});

test('runtime-client：EMPTY_CHAT_SNAPSHOT 形状与子代理计数', () => {
  const { runtimeClient } = loadRuntimeShims();
  const snapshot = runtimeClient.EMPTY_CHAT_SNAPSHOT;
  assert.deepEqual(snapshot.order, []);
  assert.equal(snapshot.nodes.get(), undefined);
  assert.deepEqual(snapshot.nodes.values(), []);
  assert.deepEqual(snapshot.locations.getTurn(), []);

  const indexed = runtimeClient.indexSubagentDescendants({
    root: { id: 'root', origin: 'user', running: false },
    a: { id: 'a', origin: 'subagent', parentId: 'root', running: true },
    b: { id: 'b', origin: 'subagent', parentId: 'a', running: false },
  });
  assert.equal(indexed.get('root').count, 2);
  assert.equal(indexed.get('root').runningCount, 1);
  assert.equal(indexed.get('a').count, 1);
});

test('runtime-client：apply 只补缺服务，不覆盖已有门面', () => {
  const { runtimeClient } = loadRuntimeShims();
  const existingSlots = { name: 'existing' };
  const ctx = { slots: existingSlots, effect() {} };
  runtimeClient.apply(ctx);
  assert.equal(ctx.slots, existingSlots);
  assert.equal(typeof ctx.sessions.binding, 'function');
  assert.equal(typeof ctx.workspaces.openPath, 'function');
  // 幂等：再 apply 一次仍是同一批实例。
  const sessions = ctx.sessions;
  runtimeClient.apply(ctx);
  assert.equal(ctx.sessions, sessions);
});

// --------------------------------------------------------------- web-react

test('web-react：bindSnapshotSelector 选择器与相等语义', () => {
  const shims = loadRuntimeShims();
  try {
    const { react: React, reconciler, webReact } = shims;
    const source = {
      state: { n: 1 },
      listeners: [],
      getSnapshot() { return this.state; },
      subscribe(fn) { this.listeners.push(fn); return () => {}; },
      push(state) { this.state = state; this.listeners.forEach((fn) => fn()); },
    };
    const useSelector = webReact.bindSnapshotSelector(source);
    let renders = 0;
    let seen = null;
    function Probe() {
      renders += 1;
      seen = useSelector((snapshot) => snapshot.n);
      return React.createElement('span', null, String(seen));
    }
    const root = reconciler.createRoot({});
    root.render(React.createElement(Probe));
    assert.equal(seen, 1);
    assert.equal(renders, 1);
    // 快照换了但选择器结果相同：渲染可以发生，但值不变、组件不应被强制重绘两次以上。
    const before = renders;
    source.push({ n: 1 });
    reconciler.flushSync();
    assert.equal(seen, 1);
    // 选择器结果真的变了才会驱动重绘。
    source.push({ n: 2 });
    reconciler.flushSync();
    assert.ok(renders > before);
    assert.equal(seen, 2);
    assert.equal(seen, 2);
  } finally {
    shims.restore();
  }
});

test('web-react：createSlotRenderer 渲染 root 注册项并传标准 kit', () => {
  const shims = loadRuntimeShims();
  try {
    const { react: React, reconciler, webReact, uiSlots } = shims;
    const core = new uiSlots.SlotCore();
    const notifications = [];
    const listeners = new Map();
    const host = {
      subscribe(key, fn) {
        if (!listeners.has(key)) listeners.set(key, []);
        listeners.get(key).push(fn);
        return () => {};
      },
      getVersion(key) { return core.getVersion(key); },
      entriesOf(key) { return core.entries(key); },
      specOf(key) { return core.spec(key); },
      isLive(entry) { return core.isLive(entry); },
      storeOf() { return undefined; },
      sessions: {
        list: { getSnapshot: () => ({ phase: 'ready', order: [], byId: {} }), subscribe: () => () => {} },
        provideInfo: {
          getSnapshot: () => ({ sessionId: undefined, hooks: {}, props: {} }),
          subscribe: () => () => {},
        },
      },
      workspaces: {
        list: { getSnapshot: () => ({ phase: 'ready', order: [], byId: {} }), subscribe: () => () => {} },
      },
    };
    const renderer = webReact.createSlotRenderer();
    core.register({
      name: 'root',
      children: { 'shell.bottom': { kind: 'single', scope: 'root' } },
    }, function RootLayout(props) {
      return React.createElement('div', null, [
        React.createElement('span', { key: 'a' }, String(typeof props.useSessions)),
        props.renderSlot('shell.bottom', { label: 'bottom' }),
      ]);
    });
    core.register({ name: 'shell.bottom' }, function Bottom(props) {
      return React.createElement('p', { 'data-label': props.label }, 'bottom');
    });
    const tree = renderer.renderRoot(host, {});
    const root = reconciler.createRoot({});
    root.render(tree);
    const hostTree = root.hostTree;
    assert.equal(hostTree.type, 'div');
    assert.equal(hostTree.children[0].children[0].props.value, 'function');
    assert.equal(hostTree.children[1].type, 'p');
    assert.equal(hostTree.children[1].props['data-label'], 'bottom');
  } finally {
    shims.restore();
  }
});

test('web-react：useInvoke 计数与 pending', async () => {
  const shims = loadRuntimeShims();
  try {
    const { react: React, reconciler, webReact } = shims;
    let release;
    const gate = new Promise((resolve) => { release = resolve; });
    let invoke;
    let pending = null;
    function Probe() {
      const pair = webReact.useInvoke(() => gate);
      invoke = pair[0];
      pending = pair[1];
      return React.createElement('span', null, String(pending));
    }
    const root = reconciler.createRoot({});
    root.render(React.createElement(Probe));
    assert.equal(pending, false);
    invoke();
    reconciler.flushSync();
    assert.equal(pending, true);
    release();
    await gate;
    await Promise.resolve();
    await Promise.resolve();
    reconciler.flushSync();
    assert.equal(pending, false);
  } finally {
    shims.restore();
  }
});

// ----------------------------------------------------------------- virtual

test('virtual：useVirtualizer 全量返回条目与总高', () => {
  const shims = loadRuntimeShims();
  try {
    const { react: React, reconciler, virtual } = shims;
    let captured = null;
    function List() {
      captured = virtual.useVirtualizer({
        count: 3,
        estimateSize: () => 40,
        getItemKey: (index) => 'k' + index,
      });
      return React.createElement('div', null, null);
    }
    const root = reconciler.createRoot({});
    root.render(React.createElement(List));
    const items = captured.getVirtualItems();
    assert.deepEqual(items.map((item) => item.index), [0, 1, 2]);
    assert.deepEqual(items.map((item) => item.key), ['k0', 'k1', 'k2']);
    assert.deepEqual(items.map((item) => item.start), [0, 40, 80]);
    assert.equal(captured.getTotalSize(), 120);
    assert.deepEqual(captured.getVirtualIndexes(), [0, 1, 2]);
    // 滚动是空操作但不抛。
    captured.scrollToIndex(2);
    captured.scrollToOffset(10);
    captured.scrollBy(5);
    captured.measureElement(null);
    captured.measure();
    assert.deepEqual(captured.range, { startIndex: 0, endIndex: 2, overscan: 0, count: 3 });
  } finally {
    shims.restore();
  }
});

test('virtual：纯工具与原版语义一致', () => {
  const { virtual } = loadRuntimeShims();
  assert.equal(virtual.defaultKeyExtractor(7), 7);
  assert.deepEqual(virtual.defaultRangeExtractor({ startIndex: 1, endIndex: 3 }), [1, 2, 3]);
  assert.equal(virtual.approxEqual(1, 1.05), true);
  assert.equal(virtual.approxEqual(1, 2), false);
  assert.equal(virtual.notUndefined(0), 0);
  assert.throws(() => virtual.notUndefined(undefined), /undefined/);
});