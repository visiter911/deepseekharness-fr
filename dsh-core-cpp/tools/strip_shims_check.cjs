#!/usr/bin/env node
// SPDX-License-Identifier: Apache-2.0
// tools/strip_shims_check.cjs —— 验证"内嵌前剥掉注释"不改语义。
//
// embed_shims.cmake 会用两条正则剥掉整行 // 注释与连续空行（体积 61 KB -> 40 KB）。
// 剥注释是文本级的，只要 shim 里存在"模板字符串里一行以 // 开头"或块注释就会改坏代码。
// 本脚本用**完全相同**的两条规则处理全部 shim，在临时目录里重建一份，然后：
//   1. 把 test/cases.js 的 31 条共享用例跑一遍（语义不变）；
//   2. 跑真实 plugin bundle 的注册/render（loader + require 链路不变）。
//
// 用法：node tools/strip_shims_check.cjs
'use strict';

const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const Module = require('node:module');

const SHIM_DIR = path.join(__dirname, '..', 'src', 'pluginhost', 'shims');

/// 与 embed_shims.cmake 逐字对应的两条规则。
function stripComments(source) {
  return source
    .replace(/^([ \t]*\/\/[^\n]*\n)+/, '')
    .replace(/\n[ \t]*\/\/[^\n]*/g, '')
    .replace(/\n[ \t]*\n/g, '\n');
}

function main() {
  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'dsh-shims-'));
  const files = ['loader.js', '_internal.js', 'jsx-runtime.js', 'react.js',
                 'reconciler.js', 'react-dom.js', 'clsx.js'];
  let before = 0;
  let after = 0;
  for (const name of files) {
    const source = fs.readFileSync(path.join(SHIM_DIR, name), 'utf8');
    const stripped = stripComments(source);
    before += source.length;
    after += stripped.length;
    fs.writeFileSync(path.join(tmp, name), stripped);
  }
  // test/cases.js 也照同样规则处理（它同样会被内嵌）。
  const casesSource = fs.readFileSync(path.join(SHIM_DIR, 'test', 'cases.js'), 'utf8');
  fs.mkdirSync(path.join(tmp, 'test'), { recursive: true });
  fs.writeFileSync(path.join(tmp, 'test', 'cases.js'), stripComments(casesSource));

  console.log('strip: ' + before + ' B -> ' + after + ' B (-' +
              (before - after) + ' B, ' +
              (100 * (before - after) / before).toFixed(1) + '%)');

  // 让 require 解析到剥过注释的副本上。
  delete require.cache[require.resolve(path.join(SHIM_DIR, '_internal.js'))];
  const internal = require(path.join(tmp, '_internal.js'));
  const JSX = require(path.join(tmp, 'jsx-runtime.js'));
  const React = require(path.join(tmp, 'react.js'));
  const Reconciler = require(path.join(tmp, 'reconciler.js'));
  const ReactDOM = require(path.join(tmp, 'react-dom.js'));
  const clsx = require(path.join(tmp, 'clsx.js'));
  const { runShimCases } = require(path.join(tmp, 'test', 'cases.js'));

  const results = runShimCases({ React, JSX, Reconciler, ReactDOM, internal });
  const failed = results.filter((r) => !r.ok);
  for (const item of failed) console.log('FAIL ' + item.name + ': ' + item.detail);
  console.log('cases: ' + (results.length - failed.length) + '/' + results.length + ' ok');

  // loader 也剥过：在独立 vm 上下文里跑一遍真实 bundle 的注册链路。
  const vm = require('node:vm');
  const context = vm.createContext({});
  context.globalThis = context;
  vm.runInContext(fs.readFileSync(path.join(tmp, 'loader.js'), 'utf8'), context,
                  { filename: 'loader.js' });
  let loaderOk = false;
  context.__dshRegister('react', (mod) => { mod.exports = React; });
  context.__dshRegister('@deepseek-ai/dsh-client-ui-primitives', (mod) => {
    const h = React.createElement;
    mod.exports = { Button: (p) => h('button', { onClick: p.onClick }, p.children) };
  });
  const fixture = fs.readFileSync(path.join(SHIM_DIR, 'test', 'fixtures',
                                            'layout-bottom.client.js'), 'utf8');
  vm.runInContext(fixture, context, { filename: 'layout-bottom.client.js' });
  const plugin = context.__dshLoadPlugin('@fixture/layout-bottom');
  const registered = {};
  plugin.apply({
    effect: (fn) => fn(),
    locale: { register: () => ({}) },
    slots: {
      inject: (name, fn) => fn(),
      register: (spec, component) => { registered[spec.name] = component; return component; },
    },
  });
  const Bottom = registered['shell.bottom'];
  const root = Reconciler.createRoot({});
  root.render(React.createElement(Bottom, { t: (k) => k }));
  loaderOk = root.hostTree.type === 'section' &&
             root.hostTree.props.style.height === 240 &&
             root.hostTree.children.length === 3;
  console.log('loader + real bundle: ' + (loaderOk ? 'ok' : 'FAIL'));

  fs.rmSync(tmp, { recursive: true, force: true });
  const ok = failed.length === 0 && loaderOk;
  console.log(ok ? 'STRIP CHECK PASS' : 'STRIP CHECK FAIL');
  process.exit(ok ? 0 : 1);
}

main();