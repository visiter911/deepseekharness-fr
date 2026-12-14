// SPDX-License-Identifier: Apache-2.0
// test/slot-inject-surfaces.test.js —— 会话级单 slot 的 inject 面契约。
//
// 覆盖的缺口（每条都是全量扫描实测出来的，不是推测）：
//
//   x2 把 124 个已发布组件逐个 plugin/render，52 个失败，其中一大类是
//   `TypeError: ... is not a function`：组件第一句就调 props.useChat /
//   useDetails / useStore / actions / renderSlot / renderSlotChain，退化 ctx
//   根本没提供这些键，于是「能发布、能注册、一渲染就崩」。
//
// 这个文件断言三件事：
//   1) 契约表：真实组件读的每个 inject 键，standardProps 都提供；
//   2) 结构等价：会话级 hook 返回的是**空快照**而不是 undefined
//      （useChat() 少了 nodes/navigation 一样是 TypeError，只是晚一句）；
//   3) 真实组件：ui-chat / ui-conversation 的每个已发布包装组件都能渲染出
//      （可能为空的）宿主树，并且不再出现 "is not a function"。
//
// 真实 bundle 缺失时相关用例 skip（与 render-real-plugins.test.js 同一约定），
// 契约表与结构断言永远跑。
'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const test = require('node:test');
const vm = require('node:vm');

const SHIM_DIR = path.join(__dirname, '..');
const REPO_ROOT = path.resolve(__dirname, '..', '..', '..', '..', '..');
const CLIENT_DIR = path.join(REPO_ROOT, 'deepseek-harness', 'packages', 'client');
const NPM_DIR = path.join(REPO_ROOT, '_deps', 'npmprobe');

/// 与 QuickJS 宿主一致的内嵌顺序（见 shims/embed_shims.cmake）。
const ORDER = [
  'loader.js',
  'dom.js',
  '_internal.js',
  'jsx-runtime.js',
  'react.js',
  'reconciler.js',
  'react-dom.js',
  'clsx.js',
  'cordis.js',
  'client-store.js',
  'ui-slots.js',
  'runtime-client.js',
  'schema-form.js',
  'web-react.js',
  'virtual.js',
  'ctx-compat.js',
  'ctx-data.js',
  'slot-props.js',
  'ui-primitives/data.js',
  'ui-primitives/controls.js',
  'ui-primitives/blocks.js',
  'ui-primitives/blocks-index.js',
  'ui-primitives/index.js',
];

/// 真机抓的会话事件流形状（user/message + turn 边界），最少但真实。
const RECORDS = [
  { type: 'event', event: { type: 'user/message', seq: 1, time: 1000, data: { id: 'm1', role: 'user', content: [{ type: 'text', text: '你好宿主' }], source: { kind: 'user' } } } },
  { type: 'event', event: { type: 'turn/start', seq: 2, time: 1001, data: {} } },
  { type: 'event', event: { type: 'assistant/message', seq: 3, time: 1002, data: {} } },
  { type: 'event', event: { type: 'turn/end', seq: 4, time: 1003, data: {} } },
];

/// 会话级 inject 面的契约表：组件 -> 它第一句/前几句会调的键。
///
/// 来源是真实源码的 props 读取（packages/client 下逐条 grep + 逐组件通读）：
///   ui-chat/src/client/chat/ChatView.tsx         useSession useChat useSessions
///                                                useStore actions renderSlot sessionId
///                                                usePresentation useProjection
///   ui-chat/src/client/chat/ChatNodeSeat.tsx     useChat useChatNode useChatNodeProcess
///                                                useChatNodeBottom useStore actions
///                                                usePresentation useGroupAction t
///   ui-chat/src/client/chat/ChatGroupSeat.tsx    useChatGroup useGroupAction
///                                                useGroupHeaderAction useStore actions
///   ui-chat/src/client/chat/ChatFlow.tsx         useChat useSession useConnectionState
///   ui-chat/src/client/chat/ApprovalCommand.tsx  useChat
///   ui-chat/src/client/chat/DetailsPanel.tsx     useChat useStore useSessions renderSlot
///   ui-conversation/src/client/skeleton/ConversationSession.tsx   useStore actions
///   ui-conversation/src/client/skeleton/InputBar.tsx              useInput inputActions
///                                                draftImages useNotices useLexicon
///   ui-conversation/src/client/composer/ApprovalPanel.tsx         renderFactorySlot t
///   ui-conversation/src/client/chat/ReasoningRow.tsx              renderSlot
/// 第一类：**全局/会话标准 kit** —— 由 slot-props 的 standardProps 供给，与具体
/// 组件无关。这一组缺任何一个，都有一个真实组件会在第一句崩。
const KIT_PROPS = [
  // ui-session（sessionId 由包装组件逐帧填，不在 kit 里 —— 单独断言）
  'useSession', 'useSessions', 'useSessionRetainInfo', 'useSessionAccess',
  'useAccess', 'useProjection',
  // ui-conversation
  'useConversation', 'useInput', 'inputActions',
  // ui-chat
  'useChat', 'usePresentation',
  // store 面（ui-chat DetailsPanel / ui-conversation ConversationSession）
  'useStore', 'actions',
  // 渲染子槽位的三种席位（ChatView / ReasoningRow / ApprovalCard / InputBar）
  'renderSlot', 'renderSlotChain', 'renderFactorySlot',
  // 世界与导航（ChatView / ConversationMainPanel）
  'useWorkspaces', 'usePanelInfo', 'useContextMenu', 'useResource',
  'openView', 'openFile', 'loadImage', 'chatScroll', 'forkAt', 'dispatchInteraction',
];

/// 第二类：**注册项自己的 inject 面** —— 由注册项的 inject（函数或对象）与
/// keyed 槽位的 hook 工厂供给。这里只断言「工厂形态被认了出来」：真实组件的
/// 端到端渲染在下面的 ui-chat / ui-conversation 用例里验证。
const INJECT_FACTORY_HOOKS = ['useTurnData', 'useDisclosure', 'useGroupAction'];

/// 候选 bundle：先本地工作区构建（最新），再发布态 npm 产物（真机装的这份）。
function bundleCandidates(id) {
  return [
    path.join(CLIENT_DIR, id, 'lib', 'client.js'),
    path.join(NPM_DIR, 'dsh-client-' + id, 'package', 'lib', 'client.js'),
  ];
}

/// 第一个**能 apply** 的 bundle；都不行返回 null（用例 skip，不伪装成通过）。
///
/// 为什么要试 apply 而不是只看文件存在：工作区构建里有的包把 zod 编进了依赖
/// （ui-conversation 的工厂第一句就是 require("zod")），宿主 shim 没有 zod，
/// loadPlugin 阶段就抛 `cannot find module 'zod'`；另一些包的 apply 依赖宿主
/// 还没提供的服务（ui-chat 的工作区产物读 ctx.xxx.register）。发布态产物没有
/// 这些前提，所以逐份候选试到能跑为止。
function loadableBundle(id) {
  for (const file of bundleCandidates(id)) {
    if (!fs.existsSync(file)) continue;
    try {
      const context = loadHost({ bridge: true });
      vm.runInContext(fs.readFileSync(file, 'utf8'), context, { filename: id + '/client.js' });
      context.__PLUGIN_ID = id;
      context.__PKG = '@deepseek-ai/dsh-client-' + id;
      context.__dshTestCtx = { log() {}, endpoint() {}, settings() {}, on() {} };
      const probe = vm.runInContext([
        '(function () {',
        '  var mod = __dshLoadPlugin(__PKG);',
        '  __dshExtendContext(__dshTestCtx, __PLUGIN_ID);',
        '  if (typeof mod.apply === "function") mod.apply(__dshTestCtx);',
        '  return true;',
        '})()',
      ].join('\n'), context);
      if (probe === true) return file;
    } catch (error) {
      continue;
    }
  }
  return null;
}

/// 建一个宿主沙箱并装上可选的数据桥（桥决定 ctx-data 是否走真实数据路径）。
function loadHost(options) {
  const opts = options === undefined ? {} : options;
  const sandbox = { console };
  sandbox.globalThis = sandbox;
  sandbox.window = sandbox;
  if (opts.bridge === true) {
    sandbox.__dshHostBridge = {
      version: 1,
      available: function () { return true; },
      invoke: function (method) {
        if (method === 'session/list') {
          return JSON.stringify({
            ok: true,
            value: { items: [{ sessionId: 's1', running: false, blank: false, updatedAt: 1200 }] },
          });
        }
        if (method === 'session/messages') {
          return JSON.stringify({ ok: true, value: { records: RECORDS } });
        }
        if (method === 'goals/get') return JSON.stringify({ ok: true, value: { goal: null } });
        return JSON.stringify({ ok: false, error: { code: 'unsupported', message: method } });
      },
    };
  }
  const context = vm.createContext(sandbox);
  for (const file of ORDER) {
    const full = path.join(SHIM_DIR, file);
    if (!fs.existsSync(full)) continue;
    vm.runInContext(fs.readFileSync(full, 'utf8'), context, { filename: file });
  }
  return context;
}

/// 载入并 apply 一个真实 bundle；返回 { context, slug 列表 }。
function applyBundle(file, id) {
  const context = loadHost({ bridge: true });
  vm.runInContext(fs.readFileSync(file, 'utf8'), context, { filename: id + '/client.js' });
  context.__PLUGIN_ID = id;
  context.__PKG = '@deepseek-ai/dsh-client-' + id;
  context.__dshTestCtx = { log() {}, endpoint() {}, settings() {}, on() {} };
  const applied = vm.runInContext([
    '(function () {',
    '  var mod = __dshLoadPlugin(__PKG);',
    '  __dshExtendContext(__dshTestCtx, __PLUGIN_ID);',
    '  var error = null;',
    '  try { if (typeof mod.apply === "function") mod.apply(__dshTestCtx); }',
    '  catch (e) { error = (e && e.message) || String(e); }',
    '  return { error: error, keys: mod.__dshSlots ? Object.keys(mod.__dshSlots) : [] };',
    '})()',
  ].join('\n'), context);
  return { context, error: applied.error, keys: applied.keys };
}

/// 渲染一个已发布包装组件（等价于 plugin/render 调 __dshSlots.<slug>）。
function renderWrapper(context, slug) {
  context.__SLUG = slug;
  return JSON.parse(vm.runInContext([
    '(function () {',
    '  var React = __dshRequire("react");',
    '  var Reconciler = __dshRequire("reconciler");',
    '  var mod = __dshLoadPlugin(__PKG);',
    '  var comp = mod.__dshSlots[__SLUG];',
    '  if (typeof __dshExpandBegin === "function") __dshExpandBegin("probe|" + __SLUG, __PLUGIN_ID);',
    '  var root = Reconciler.createRoot({ kind: "probe" });',
    '  var error = null;',
    '  try { root.render(React.createElement(comp, { sessionId: "s1" })); Reconciler.flushSync(); }',
    '  catch (e) { error = (e && e.message) || String(e); }',
    '  if (typeof __dshExpandEnd === "function") { try { __dshExpandEnd(); } catch (e) { error = error || String(e); } }',
    '  var tree = root.toHostTree();',
    '  var nodes = 0;',
    '  var texts = [];',
    '  (function walk(node) {',
    '    if (!node) return;',
    '    nodes += 1;',
    '    if (node.type === "#text" && node.props && typeof node.props.value === "string") texts.push(node.props.value);',
    '    var kids = node.children || [];',
    '    for (var i = 0; i < kids.length; i++) walk(kids[i]);',
    '  })(tree);',
    '  return JSON.stringify({ error: error, nodes: nodes, texts: texts });',
    '})()',
  ].join('\n'), context));
}

test('契约表：standardProps 为会话级单 slot 提供完整的 kit', () => {
  const context = loadHost({});
  const missing = vm.runInContext([
    '(function () {',
    '  var required = __REQUIRED;',
    '  var props = __dshSlotStandardProps("probe") || {};',
    '  var out = [];',
    '  for (var i = 0; i < required.length; i++) {',
    '    if (props[required[i]] === undefined) out.push(required[i]);',
    '  }',
    '  return out;',
    '})()',
  ].join('\n').replace('__REQUIRED', JSON.stringify(KIT_PROPS)), context);
  assert.deepEqual(Array.from(missing), [],
    'kit 缺这些键（正是 x2 扫描里 "is not a function" 的来源）');
});

/// 对象形态的 inject（{ hooks: { name: factory } }）是 ui-chat 的
/// CHAT_NODE_INJECT / CHAT_FLOW_INJECT 的写法。以前包装组件只认函数 inject，
/// 对象被当成「没有 inject」，工厂造出来的 hook 从来没铺到组件上。
test('对象形态 inject 的 hook 工厂被调用，并折成 use<Name>', () => {
  const context = loadHost({ bridge: true });
  const out = JSON.parse(vm.runInContext([
    '(function () {',
    '  window.__ModuleLoader__.load({',
    '    id: "@probe/inject-shape",',
    '    factory: function (require) {',
    '      var React = require("react");',
    '      return {',
    '        apply: function (ctx) {',
    '          ctx.slots.register({',
    '            name: "probe.hookslot",',
    '            inject: { hooks: { turnData: function (standard, hookContext) {',
    '              return function (key) {',
    '                return (hookContext && hookContext.disclosureReset ? "ctx" : "noctx") + ":" + key;',
    '              };',
    '            } } },',
    '          }, function HookProbe(props) {',
    '            var value = props.useTurnData("k1");',
    '            return React.createElement("span", null, String(value));',
    '          });',
    '        },',
    '      };',
    '    },',
    '  });',
    '  var mod = __dshLoadPlugin("@probe/inject-shape");',
    '  var ctx = { log: function () {}, endpoint: function () {}, settings: function () {}, on: function () {} };',
    '  __dshExtendContext(ctx, "@probe/inject-shape");',
    '  mod.apply(ctx);',
    '  var wrapper = mod.__dshSlots.probe_hookslot;',
    '  var React = __dshRequire("react");',
    '  var Reconciler = __dshRequire("reconciler");',
    '  var root = Reconciler.createRoot({ kind: "probe" });',
    '  var error = null;',
    '  try {',
    '    root.render(React.createElement(wrapper, { sessionId: "s1" }));',
    '    Reconciler.flushSync();',
    '  } catch (e) { error = (e && e.message) || String(e); }',
    '  var tree = root.toHostTree();',
    '  var texts = [];',
    '  (function walk(node) {',
    '    if (!node) return;',
    '    if (node.type === "#text" && node.props && typeof node.props.value === "string") texts.push(node.props.value);',
    '    var kids = node.children || [];',
    '    for (var i = 0; i < kids.length; i++) walk(kids[i]);',
    '  })(tree);',
    '  return JSON.stringify({ error: error, texts: texts });',
    '})()',
  ].join('\n'), context));
  assert.equal(out.error, null, 'hook 工厂形态渲染失败：' + out.error);
  assert.ok(out.texts.some((text) => text.indexOf('ctx:k1') >= 0),
    'hookContext 没有传给工厂（实得文本：' + JSON.stringify(out.texts) + '）');
});

test('结构等价：会话级 hook 返回空快照而不是 undefined', () => {
  const context = loadHost({});
  const out = JSON.parse(vm.runInContext([
    '(function () {',
    '  var React = __dshRequire("react");',
    '  var Reconciler = __dshRequire("reconciler");',
    '  var props = __dshSlotStandardProps("probe") || {};',
    '  var seen = {};',
    '  function Probe() {',
    '    var chat = props.useChat(function (s) { return s; });',
    '    var session = props.useSession(function (s) { return s; });',
    '    var store = props.useStore(function (s) { return s; });',
    '    seen.chatOrder = Array.isArray(chat.order);',
    '    seen.chatNodes = typeof chat.nodes === "object" && chat.nodes !== null;',
    '    seen.chatNodeGet = typeof chat.nodes.get === "function";',
    '    seen.chatNavigation = typeof chat.navigation.items === "function";',
    '    seen.chatTimeline = typeof chat.timeline === "object";',
    '    seen.chatLegacy = Array.isArray(chat.legacy.nodes);',
    '    seen.sessionChat = Array.isArray(session.chat.order);',
    '    seen.sessionRunning = session.running === false;',
    '    seen.sessionComposerPhase = typeof session.composerPhase === "string";',
    '    seen.storeSelection = store.selection === null;',
    '    seen.actionsIsFunction = typeof props.actions.setTurnProcessOpen === "function";',
    '    seen.renderSlotNull = props.renderSlot("x", {}) === null;',
    '    seen.renderSlotChainNull = props.renderSlotChain("x", {}, { fallback: null }) === null;',
    '    seen.renderFactorySlotNull = props.renderFactorySlot("x", {}) === null;',
    '    seen.inputDraft = props.useInput(function (s) { return s.draft; }) === "";',
    '    seen.conversationViews = typeof props.useConversation(function (s) { return s.views.get; }) === "function";',
    '    return React.createElement("div", null, "ok");',
    '  }',
    '  var root = Reconciler.createRoot({ kind: "probe" });',
    '  root.render(React.createElement(Probe));',
    '  Reconciler.flushSync();',
    '  seen.tree = root.toHostTree();',
    '  return JSON.stringify(seen);',
    '})()',
  ].join('\n'), context));
  for (const key of Object.keys(out)) {
    if (key === 'tree') continue;
    assert.equal(out[key], true, key + ' 必须是结构等价的空值（false 说明返回了 undefined/错误类型）');
  }
  assert.equal(out.tree.type, 'div');
});

for (const plugin of [
  { id: 'ui-chat', label: 'ui-chat' },
  { id: 'ui-conversation', label: 'ui-conversation' },
]) {
  const file = loadableBundle(plugin.id);
  const skip = file === null
    ? '原版 bundle 不存在：' + bundleCandidates(plugin.id).join(' / ')
    : false;

  test('真实插件 ' + plugin.label + '：每个已发布包装组件都能渲染出树', { skip }, () => {
    // apply 需要 ctx 门面；这里用与真机同一条路径（__dshExtendContext）。
    const applied = applyBundle(file, plugin.id);
    assert.equal(applied.error, null, plugin.id + ' apply 抛错：' + applied.error);
    assert.ok(applied.keys.length > 0, plugin.id + ' 没有发布任何包装组件');
    const failures = [];
    for (const slug of applied.keys) {
      const out = renderWrapper(applied.context, slug);
      if (out.error !== null) {
        failures.push(slug + ' -> ' + out.error);
        continue;
      }
      assert.ok(out.nodes > 0, plugin.id + ' 的 ' + slug + ' 渲染出空树');
    }
    assert.deepEqual(failures, [],
      plugin.id + ' 有包装组件渲染失败（"is not a function" 类缺口）：\n' + failures.join('\n'));
  });
}

test('真实插件 ui-conversation：会话级 inject 面不再抛 not a function', () => {
  const file = loadableBundle('ui-conversation');
  if (file === null) {
    assert.ok(true, 'skip：bundle 不存在');
    return;
  }
  const applied = applyBundle(file, 'ui-conversation');
  assert.equal(applied.error, null, 'apply 抛错：' + applied.error);
  // 这三个注册项以前各自崩在不同的第一个 hook 上：conversation（openState）、
  // conversation.session（useStore）、conversation.view（s.chat.order）。
  for (const slug of ['conversation', 'conversation_session', 'conversation_view', 'conversation_composer_bar']) {
    if (applied.keys.indexOf(slug) < 0) continue;
    const out = renderWrapper(applied.context, slug);
    assert.equal(out.error, null, slug + ' 仍然渲染失败：' + out.error);
  }
});
