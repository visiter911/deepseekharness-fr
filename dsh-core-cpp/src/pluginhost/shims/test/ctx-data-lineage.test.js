// SPDX-License-Identifier: Apache-2.0
// test/ctx-data-lineage.test.js —— 插件侧会话血缘：内核 parentSessionId -> 插件 parentId。
//
// 背景（task-100）：内核 session/list 按原版 listFields 的形状发 **parentSessionId**
// （dsh-core-cpp/src/session/events.cc:209-213，对应原版
// dsh-api-session-controller/src/list.ts:372-382）。插件侧契约叫 **parentId**
// （原版 sessions/service.ts:34，改名发生在 service.ts:660）。ctx-data.js 以前读
// row.parentId —— 这个键内核从不发，于是插件侧血缘恒空：
//   * ui-reference 的父子分组（ui-reference/src/client/index.ts:109）
//   * runtime-client 的 indexSubagentDescendants（沿 parentId 链回溯计数）
//   两条链路都拿不到数据。
//
// 本文件钉住三件事：
//   1) 内核形状（parentSessionId/origin/delegationDepth）进来 -> 插件形状（parentId/origin）出去；
//   2) 主会话**没有** parentSessionId 键时，插件侧 parentId 是 undefined（不是 null、不是 ''）；
//   3) 出来的行真的能喂给 indexSubagentDescendants 数出后代 —— 即「拿得到」不是只拿得到字段。
'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');

const SHIM_DIR = path.join(__dirname, '..');

// 与 jobs-by-session.test.js 相同的求值顺序：ctx-data.js 依赖 runtime-client /
// slot-props / ui-primitives 已经在场。
const ORDER = [
  'loader.js', 'dom.js', '_internal.js', 'jsx-runtime.js', 'react.js',
  'reconciler.js', 'react-dom.js', 'clsx.js', 'cordis.js', 'client-store.js',
  'ui-slots.js', 'runtime-client.js', 'schema-form.js', 'web-react.js', 'virtual.js',
  'ctx-compat.js', 'ctx-data.js', 'slot-props.js',
  'ui-primitives/data.js', 'ui-primitives/controls.js', 'ui-primitives/blocks.js',
  'ui-primitives/blocks-index.js', 'ui-primitives/index.js',
];

/// 内核 session/list 的两行：一个顶层会话 + 一个 subagent 子级。
///
/// 形状逐字照 dsh-core-cpp/src/session/events.cc:185-221：
///   * 顶层：没有 parentSessionId / origin 键（原版「有值才展开」），delegationDepth 总是发；
///   * 子级：parentSessionId / origin / delegationDepth 齐全。
const ITEMS = [
  {
    sessionId: 'root', updatedAt: 2, running: false, blank: false, delegationDepth: 0,
    projections: { kind: 'sequenced', asOfSeq: 3, values: { title: 'Root' } },
  },
  {
    sessionId: 'child', updatedAt: 1, running: true, blank: false,
    parentSessionId: 'root', origin: 'subagent', delegationDepth: 1,
    projections: { kind: 'sequenced', asOfSeq: 1, values: { title: 'Child' } },
  },
];

function loadHost(items) {
  const sandbox = { console, TextEncoder, TextDecoder };
  sandbox.globalThis = sandbox;
  sandbox.window = sandbox;
  sandbox.__dshHostBridge = {
    version: 1,
    available: function () { return true; },
    invoke: function (method) {
      if (method === 'session/list') return JSON.stringify({ ok: true, value: { items: items } });
      return JSON.stringify({ ok: false, error: { code: 'unsupported', message: method } });
    },
  };
  const context = vm.createContext(sandbox);
  for (const file of ORDER) {
    const full = path.join(SHIM_DIR, file);
    if (!fs.existsSync(full)) continue;
    vm.runInContext(fs.readFileSync(full, 'utf8'), context, { filename: file });
  }
  return context;
}

function evalIn(context, source) {
  return vm.runInContext(source, context);
}

/// 按真实路径取插件看到的会话列表快照：
/// __dshExtendContext（ctx-data 接管）-> ctx.sessions.list.getSnapshot()。
function listSnapshot(context) {
  return JSON.parse(evalIn(context, [
    '(function () {',
    '  var c = {};',
    "  __dshExtendContext(c, '@deepseek-ai_dsh-client-ui-reference');",
    '  var snap = c.sessions.list.getSnapshot();',
    '  return JSON.stringify({ byId: snap.byId, ids: snap.ids });',
    '})()',
  ].join('\n')));
}

test('插件侧血缘：parentSessionId 读成 parentId，origin 透传', () => {
  const snap = listSnapshot(loadHost(ITEMS));
  const child = snap.byId.child;
  assert.equal(child.parentId, 'root', '子级必须拿到 parentId=root（数据源是 row.parentSessionId）');
  assert.equal(child.origin, 'subagent', '子级必须带 origin=subagent（原版取值域只有这一个）');
  assert.equal(child.displayTitle, 'Child');
});

test('插件侧血缘：主会话没有 parentSessionId 键时 parentId 是 undefined（不是 null）', () => {
  const snap = listSnapshot(loadHost(ITEMS));
  const root = snap.byId.root;
  assert.equal(root.parentId, undefined, '主会话的 parentId 必须是 undefined：原版客户端按 !== undefined 判根/子');
  assert.equal(root.origin, undefined, '主会话没有 origin');
});

test('插件侧契约不被内核键名污染：不出现 parentSessionId / delegationDepth', () => {
  const snap = listSnapshot(loadHost(ITEMS));
  for (const id of ['root', 'child']) {
    const row = snap.byId[id];
    assert.equal('parentSessionId' in row, false,
      'parentSessionId 是 Host 侧键名（list.ts:378），插件侧 SessionSummary 没有它');
    assert.equal('delegationDepth' in row, false,
      'delegationDepth 不是插件侧 SessionSummary 字段（service.ts:27-58），也不该被顺手塞进来');
  }
});

test('插件侧血缘可用：byId 行喂给 indexSubagentDescendants 能数出后代', () => {
  const context = loadHost(ITEMS);
  const snap = listSnapshot(context);
  // runtime-client 的 indexSubagentDescendants 读的是 { id, origin, parentId, running }
  // （dsh-client-runtime/client 的导出；本仓实现见 shims/runtime-client.js:309-334）。
  // 血缘为空时调用方拿到的永远是空 Map —— 这里必须有真实计数。
  context.__BYID = JSON.stringify(snap.byId);
  const out = JSON.parse(evalIn(context, [
    '(function () {',
    '  var rows = JSON.parse(__BYID);',
    '  var indexed = __dshRequire("@deepseek-ai/dsh-client-runtime/client")',
    '    .indexSubagentDescendants(rows);',
    '  var root = indexed.get("root");',
    '  return JSON.stringify({',
    '    root: root === undefined ? null : { count: root.count, runningCount: root.runningCount },',
    '    child: indexed.get("child") === undefined ? null : true,',
    '  });',
    '})()',
  ].join('\n')));
  assert.deepEqual(out.root, { count: 1, runningCount: 1 },
    'root 应当统计到 1 个 subagent 后代，且它正在跑');
  assert.equal(out.child, null, 'child 自身没有后代');
});
