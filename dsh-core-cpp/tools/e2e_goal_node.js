'use strict';
// Node 侧快速探针：用同一批 shims 在一个「像 QuickJS」的 VM 沙箱里跑 ui-goal。
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');

// 探针在 tools/ 下：shims 在仓库根的 src/pluginhost/shims。
const SHIMS = path.join(__dirname, '..', 'src/pluginhost/shims');
const ORDER = [
  'loader.js','_internal.js','jsx-runtime.js','react.js','reconciler.js','react-dom.js','clsx.js',
  'cordis.js','client-store.js','ui-slots.js','ctx-compat.js',
  'ui-primitives/data.js','ui-primitives/controls.js','ui-primitives/blocks.js',
  'ui-primitives/blocks-index.js','ui-primitives/index.js',
];

function sandbox() {
  const s = { console };
  s.globalThis = s; s.window = s;
  const c = vm.createContext(s);
  for (const f of ORDER) vm.runInContext(fs.readFileSync(path.join(SHIMS, f), 'utf8'), c, { filename: f });
  return c;
}

const ctx = sandbox();
const bundle = fs.readFileSync('<DSH_SRC>/packages/client/ui-goal/lib/client.js', 'utf8');
vm.runInContext(bundle, ctx, { filename: 'ui-goal/client.js' });
const ids = vm.runInContext('JSON.stringify(__ModuleLoader__.ids())', ctx);
console.log('entries', ids);
const ex = vm.runInContext('__dshLoadPlugin("@deepseek-ai/dsh-client-ui-goal") ? Object.keys(__dshLoadPlugin("@deepseek-ai/dsh-client-ui-goal")) : null', ctx);
console.log('exports', JSON.stringify(ex));

// 造一个最小 ctx（与 context.cc 注入的四个方法同形），再走 ctx-compat 扩展。
vm.runInContext(`
  globalThis.__logs = [];
  var c = {
    log: function () { __logs.push(Array.prototype.slice.call(arguments).join(' ')); },
    endpoint: function (p, h) { (__eps = __eps || {})[p] = h; },
    settings: function (o) { (__settings = __settings || []).push(o); },
    on: function (n, h) { (__ons = __ons || []).push([n, h]); },
  };
  __dshExtendContext(c, 'ui-goal');
  var mod = __dshLoadPlugin('@deepseek-ai/dsh-client-ui-goal');
  __err = null;
  try { mod.apply(c); } catch (e) { __err = (e && e.stack) ? e.stack : String(e); }
`, ctx);
console.log('apply error:', vm.runInContext('__err', ctx));
console.log('report:', JSON.stringify(vm.runInContext('__dshCtxReport("ui-goal")', ctx), null, 1));
console.log('logs:', vm.runInContext('__logs', ctx).slice(0, 10));
