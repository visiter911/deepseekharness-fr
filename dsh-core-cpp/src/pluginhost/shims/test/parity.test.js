// SPDX-License-Identifier: Apache-2.0
// test/parity.test.js —— 跑 Node 与 QuickJS 共用的用例集（test/cases.js）。
// 这份用例同时被 tools/qjs_shim_probe.cc 调用，两侧结果一致性的证明从这里开始。
'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const { loadShims } = require('./_harness.js');
const { runShimCases } = require('./cases.js');

test('共享用例集全部通过（Node 侧）', () => {
  const api = loadShims();
  const results = runShimCases(api);
  const failed = results.filter((r) => !r.ok);
  assert.deepEqual(failed, [], 'failing cases: ' + JSON.stringify(failed, null, 2));
  assert.ok(results.length >= 25, 'expected at least 25 shared cases, got ' + results.length);
});
