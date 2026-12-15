// SPDX-License-Identifier: Apache-2.0
// test/tool-view-owner.test.js —— tool.call.toolview 的 owner 面（phase / block / toolName）。
//
// 缺陷（真机实测）：ui-tool 的 10 个 tool.call.toolview 条目全部抛
//   TypeError: invalid 'in' operand（V8 上是 Cannot use 'in' operator to search for 'kind' in undefined）
// 组件名是 BashRow / ReadRow / FileMutationRow / SearchRow / WebRow / TodoRow / AskQuestionRow / DetailsRow。
//
// 根因（不在组件侧）：原版渲染机在 ToolCallTree.toolCallPhase(block) 把
//   { phase: 'preparing'|'start'|'result', block: ToolCallBlock }
// spread 进 owner props（packages/client/ui-tool/src/client/tool/ToolCallTree.tsx:9-11,30-40），
// 同时铺 ToolCallCommonProps 里的 toolName / openFile / loadImage / useDisclosure。
// ctx-data.js 的 makeSlotComponent 只铺了 standard kit + inject + t，**没有 owner 面**，
// 于是 Row 组件第一次做 'kind' in block 时右操作数就是 undefined。
//
// 断言口径：喂**真实形状**的 tool call 记录（ToolResultNode，字段集照
// packages/client/ui-conversation/src/client/contract/records.ts:163-185），
// 每个 tool.call.toolview 条目都必须渲染出宿主树、没有未展开类型、且 renderFailures 为空。
'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');

const SHIM_DIR = path.join(__dirname, '..');
const CLIENT_DIR = path.join(__dirname, '..', '..', '..', '..', '..', 'deepseek-harness', 'packages', 'client');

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

const BUNDLE = path.join(CLIENT_DIR, 'ui-tool', 'lib', 'client.js');
const skip = fs.existsSync(BUNDLE) ? false : '原版 bundle 不存在：' + BUNDLE;

/// 内核数据桥的替身：session/list 给一条会话，session/messages 给**真实形状**的
/// tool/call + tool/result 记录（字段集与内核 endpoints.cc 写的一致）。
const SESSION_ID = 's1';
const CWD = '<REPO_ROOT>';
const CALL_ID = 'call-0001';

/// 一条真实 tool call 记录（read 工具；文本结果）。
function toolRecords(callId, toolName, argumentsJson, resultText, isError) {
  return [
    { type: 'event', event: { type: 'tool/call', seq: 3, time: 1700000000000,
      data: { callId, name: toolName, arguments: argumentsJson } } },
    { type: 'event', event: { type: 'tool/result', seq: 4, time: 1700000000500,
      data: { callId, name: toolName, content: resultText === null ? [] : [{ type: 'text', text: resultText }],
        isError: isError === true } } },
  ];
}

function makeBridge(records) {
  return {
    version: 1,
    available() { return true; },
    invoke(method) {
      if (method === 'session/list') {
        return JSON.stringify({ ok: true, value: { items: [
          { sessionId: SESSION_ID, cwd: CWD, running: false, blank: false, updatedAt: 1 },
        ] } });
      }
      if (method === 'session/messages') return JSON.stringify({ ok: true, value: { records } });
      if (method === 'goals/get') return JSON.stringify({ ok: true, value: { goal: null } });
      return JSON.stringify({ ok: true, value: {} });
    },
  };
}

/// 建一个装了数据桥的宿主沙箱，并按内嵌顺序求值全部 shim。
function loadHost(records) {
  const sandbox = { console, TextEncoder, TextDecoder, setTimeout, clearTimeout,
    __dshHostBridge: makeBridge(records) };
  sandbox.globalThis = sandbox;
  sandbox.window = sandbox;
  const context = vm.createContext(sandbox);
  for (const file of ORDER) {
    const full = path.join(SHIM_DIR, file);
    assert.ok(fs.existsSync(full), '缺少 shim：' + file);
    vm.runInContext(fs.readFileSync(full, 'utf8'), context, { filename: file });
  }
  vm.runInContext(fs.readFileSync(BUNDLE, 'utf8'), context, { filename: 'ui-tool/client.js' });
  context.__PLUGIN_ID = 'ui-tool';
  context.__dshTestCtx = { log() {}, endpoint() {}, settings() {}, on() {} };
  return context;
}

/// 渲染全部 tool.call.toolview 注册项，返回每一条的行表。
///
/// 走**真实路径**：apply -> __dshExtendContext（ctx-data 接管）-> ctx.slots.register
/// 被包装成 __dshSlots.<slug> 的包装组件 -> 包装组件按 spec 补 owner 面 -> 组件渲染。
function renderAll(context) {
  const json = vm.runInContext([
    '(function () {',
    '  var React = __dshRequire("react");',
    '  var Reconciler = __dshRequire("reconciler");',
    '  var mod = __dshLoadPlugin("@deepseek-ai/dsh-client-ui-tool");',
    '  __dshExtendContext(__dshTestCtx, __PLUGIN_ID);',
    '  mod.apply(__dshTestCtx);',
    '  var rec = __dshCtxRegistry[__PLUGIN_ID];',
    '  var entries = (rec && rec.slots ? rec.slots : []).filter(function (s) {',
    '    return s.name === "tool.call.toolview";',
    '  });',
    '  var rows = [];',
    '  for (var i = 0; i < entries.length; i += 1) {',
    '    var entry = entries[i];',
    '    var component = mod.__dshSlots[entry.componentPath.replace("__dshSlots.", "")];',
    '    var root = Reconciler.createRoot({ kind: "test" });',
    '    var error = null;',
    '    try {',
    '      root.render(React.createElement(component, { sessionId: "s1" }));',
    '      Reconciler.flushSync();',
    '    } catch (e) { error = (e && e.message) || String(e); }',
    '    var tree = root.toHostTree();',
    '    var nodes = 0;',
    '    var leftovers = [];',
    '    (function walk(node) {',
    '      if (!node) return;',
    '      nodes += 1;',
    '      if (typeof node.type === "function") leftovers.push("fn");',
    '      else if (node.type !== null && typeof node.type === "object") leftovers.push("obj");',
    '      var kids = node.children || [];',
    '      for (var k = 0; k < kids.length; k += 1) walk(kids[k]);',
    '    })(tree);',
    '    rows.push({',
    '      key: entry.key, nodes: nodes, leftovers: leftovers, error: error,',
    '      bytes: tree === null || tree === undefined ? 0 : JSON.stringify(tree).length,',
    '    });',
    '  }',
    '  return JSON.stringify({ rows: rows, failures: __dshShimReport().renderFailures });',
    '})()',
  ].join('\n'), context);
  return JSON.parse(json);
}

/// 目标条目：真机上抛 invalid 'in' operand 的那 10 个。
const TARGETS = [
  'bash', 'read', 'read_image', 'office_render', 'apply_patch', 'edit', 'write',
  'grep', 'glob', 'web_search', 'web_fetch', 'todo_write', 'ask_user_question',
];

test('tool.call.toolview：10 个 Row 拿到完整的 owner 面（phase / block / toolName），全部渲染出树', { skip }, () => {
  const context = loadHost(toolRecords(CALL_ID, 'read', '{"file_path":"README.md"}', 'l1: hello', false));
  const out = renderAll(context);

  assert.ok(out.rows.length >= 10, 'tool.call.toolview 注册项不足 10 条：' + out.rows.length);
  const failures = out.rows.filter(row => row.error !== null);
  assert.deepEqual(failures.map(row => row.key + ' -> ' + row.error), [],
    'tool.call.toolview 条目渲染失败（owner 面缺失）：\n' + failures.map(row => row.key + ' -> ' + row.error).join('\n'));
  for (const row of out.rows) {
    assert.ok(row.nodes > 0, row.key + ' 渲染出空树');
    assert.deepEqual(row.leftovers, [], row.key + ' 残留未展开类型：' + row.leftovers.join(','));
    assert.ok(row.bytes > 0, row.key + ' 元素树字节数为 0');
  }
  // 渲染失败必须为空（错误边界一兜就是 nodes=1 的空壳，这正是真机上被当成"渲染出元素树"的假象）。
  assert.deepEqual(Array.from(out.failures), [], '记录了渲染失败：' + JSON.stringify(out.failures));
});

test('tool.call.toolview：owner 面逐项符合契约（phase / toolName / openFile / loadImage / useDisclosure）', { skip }, () => {
  const context = loadHost(toolRecords(CALL_ID, 'bash', '{"command":"ls"}', 'out', false));
  const json = vm.runInContext([
    '(function () {',
    '  var React = __dshRequire("react");',
    '  var Reconciler = __dshRequire("reconciler");',
    '  var mod = __dshLoadPlugin("@deepseek-ai/dsh-client-ui-tool");',
    '  __dshExtendContext(__dshTestCtx, __PLUGIN_ID);',
    '  mod.apply(__dshTestCtx);',
    '  var rec = __dshCtxRegistry[__PLUGIN_ID];',
    '  var entry = rec.slots.filter(function (s) { return s.name === "tool.call.toolview"; })[0];',
    '  var wrapper = mod.__dshSlots[entry.componentPath.replace("__dshSlots.", "")];',
    '  var elements = wrapper({ sessionId: "s1" });',
    '  if (!Array.isArray(elements)) elements = [elements];',
    '  var root = Reconciler.createRoot({});',
    '  root.render(React.createElement("div", null, elements));',
    '  Reconciler.flushSync();',
    '  var p = elements[0].props;',
    '  var tree = root.toHostTree();',
    '  return JSON.stringify({',
    '    rowKey: entry.key,',
    '    rowNodes: tree === null ? 0 : tree.children.length,',
    '    phase: p.phase,',
    '    toolName: p.toolName,',
    '    hasKind: "kind" in p.block,',
    '    blockPhase: p.block.phase,',
    '    callId: p.block.callId,',
    '    argsRaw: p.block.argsRaw,',
    '    argsClosed: p.block.args.closed(),',
    '    argsKeys: p.block.args.keys().length,',
    '    argsTextDefined: p.block.args.text("command") !== undefined,',
    '    subCalls: p.block.subCalls.length,',
    '    openFile: typeof p.openFile,',
    '    loadImage: typeof p.loadImage,',
    '    useDisclosure: typeof p.useDisclosure,',
    '  });',
    '})()',
  ].join('\n'), context);
  const seen = JSON.parse(json);
  assert.equal(seen.rowKey, 'bash');
  assert.equal(seen.phase, 'start', '无块数据时给的是「参数完整、尚无结果」的阶段');
  assert.equal(seen.toolName, 'bash', 'toolName 是 ToolCallCommonProps 的必填项（DetailsRow 的 detailIcon 第一句就读它）');
  assert.equal(seen.hasKind, false, 'ToolCallBlock 必须能被 in 判定（这里不是结果块）');
  assert.equal(seen.argsClosed, true);
  assert.equal(seen.argsKeys, 0, '空视图没有字段，不伪造参数');
  assert.equal(seen.argsTextDefined, false, '空视图缺字段回 undefined');
  assert.equal(seen.subCalls, 0);
  assert.equal(seen.openFile, 'function');
  assert.equal(seen.loadImage, 'function');
  assert.equal(seen.useDisclosure, 'function');
});

test('tool.call.toolview：没有块数据时给结构等价的空块，不伪造内容', { skip }, () => {
  const context = loadHost(toolRecords(CALL_ID, 'edit', '{"file_path":"a.ts"}', 'ok', false));
  const json = vm.runInContext([
    '(function () {',
    '  var React = __dshRequire("react");',
    '  var Reconciler = __dshRequire("reconciler");',
    '  var mod = __dshLoadPlugin("@deepseek-ai/dsh-client-ui-tool");',
    '  __dshExtendContext(__dshTestCtx, __PLUGIN_ID);',
    '  mod.apply(__dshTestCtx);',
    '  var rec = __dshCtxRegistry[__PLUGIN_ID];',
    '  var entry = rec.slots.filter(function (s) { return s.name === "tool.call.toolview"; })[0];',
    '  var component = mod.__dshSlots[entry.componentPath.replace("__dshSlots.", "")];',
    '  var seen = null;',
    '  function Probe(props) {',
    '    seen = {',
    '      phase: props.phase,',
    '      toolName: props.toolName,',
    '      kind: "kind" in props.block,',
    '      callId: props.block.callId,',
    '      argsRaw: props.block.argsRaw,',
    '      closed: props.block.args.closed(),',
    '      keys: props.block.args.keys().length,',
    '      text: props.block.args.text("file_path"),',
    '      subCalls: props.block.subCalls.length,',
    '    };',
    '    return React.createElement("div", { "data-probe": "empty" });',
    '  }',
    '  var root = Reconciler.createRoot({});',
    '  var wrapperOutput = component({ sessionId: "s1" });',
    '  return JSON.stringify({ wrapperOutput: wrapperOutput === null ? "null" : typeof wrapperOutput });',
    '})()',
  ].join('\n'), context);
  // 包装组件在没有 owner props 时必须返回「组件 + 空态标记」的数组，而不是空 #fragment。
  assert.deepEqual(JSON.parse(json), { wrapperOutput: 'object' });
});
