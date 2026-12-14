// SPDX-License-Identifier: Apache-2.0
// test/exports.test.js —— 导出完整性与 CSS module 一致性。
//
// 原版 index.ts 有 143 行导出，但真正的**运行时**命名空间是 327 个名字
// （export type 不进运行时；export * from './icons' 展开成 208 个图标组件）。
// 这份清单由 generate.mjs 从原版构建产物的 module manifest 提取，是插件真正
// 会 import 到的名字集合 —— 少一个就是运行期 "undefined is not a function"。
'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const { loadShims, PRIMITIVES_DIR } = require('./_harness.js');

const { api } = loadShims();
const DATA = require(path.join(PRIMITIVES_DIR, 'data.js'));

test('原版运行时导出名清单非空且包含图标', () => {
  assert.ok(DATA.exportNames.length >= 300, '清单条数应覆盖 export * 展开的图标');
  const icons = DATA.exportNames.filter((name) => name.startsWith('Icon'));
  assert.equal(icons.length, 208, '208 个图标组件');
});

test('清单里的每个导出在 shim 里都存在（非 undefined）', () => {
  const missing = DATA.exportNames.filter((name) => api[name] === undefined);
  assert.deepEqual(missing, [], '缺失的导出：' + missing.join(', '));
});

test('导出完整性兜底：占位数为 0（即全部都有真实实现）', () => {
  assert.equal(api.__placeholderCount, 0, '存在 NotImplemented 占位的导出');
});

test('图标组件是可调用函数，产出 svg[data-icon] > use[href]', () => {
  const { React, Reconciler } = loadShims();
  const root = Reconciler.createRoot({ kind: 'test' });
  root.render(React.createElement(api.IconSearchOutlineRegular, { size: 16 }));
  Reconciler.flushSync();
  const tree = root.toHostTree();
  assert.equal(tree.type, 'svg');
  assert.equal(tree.props['data-icon'], 'dsw-icon-search-outline-regular');
  assert.equal(tree.props.width, 16);
  assert.equal(tree.children[0].type, 'use');
  assert.equal(tree.children[0].props.href, '#dsw-icon-search-outline-regular');
});

test('IconAppsAddOutlineRegular 支持 compact 变体', () => {
  const { React, Reconciler } = loadShims();
  const root = Reconciler.createRoot({ kind: 'test' });
  root.render(React.createElement(api.IconAppsAddOutlineRegular, { compact: true }));
  Reconciler.flushSync();
  assert.equal(root.toHostTree().props['data-icon'], 'dsw-icon-apps-add-compact-outline-regular');
});

test('非方形图标按 aspect 算宽度（tree-corner 8:10）', () => {
  const { React, Reconciler } = loadShims();
  const root = Reconciler.createRoot({ kind: 'test' });
  root.render(React.createElement(api.IconTreeCornerRegular, { size: 20 }));
  Reconciler.flushSync();
  const tree = root.toHostTree();
  assert.equal(tree.props.height, 20);
  assert.equal(tree.props.width, 16);
});

test('ICON_SYMBOLS 覆盖全部 glyph × 两种字重', () => {
  const ids = Object.keys(api.ICON_SYMBOLS);
  assert.equal(ids.length, 210, '105 glyph × 2 字重');
  assert.ok(ids.includes('dsw-icon-search-outline-regular'));
  assert.ok(ids.includes('dsw-icon-search-outline-medium'));
  const svg = api.ICON_SYMBOLS['dsw-icon-search-outline-regular'];
  assert.match(svg, /^<svg /);
  assert.match(svg, /stroke-width="1"/);
  assert.match(api.ICON_SYMBOLS['dsw-icon-search-outline-medium'], /stroke-width="1\.3"/);
});

test('ICON_REGULAR_STROKE / ICON_MEDIUM_STROKE 与原版一致', () => {
  assert.equal(api.ICON_REGULAR_STROKE, 1);
  assert.equal(api.ICON_MEDIUM_STROKE, 1.3);
});

// ---------------------------------------------------------------- CSS modules

test('每个 CSS module 都有类名表，且类名以 <Module>_ 为前缀', () => {
  const modules = Object.keys(api.cssModules);
  assert.ok(modules.length >= 40, '至少覆盖原版 47 个 module（blocks 另有一张表）');
  for (const moduleName of modules) {
    const table = api.cssModules[moduleName];
    for (const [local, scoped] of Object.entries(table)) {
      assert.equal(scoped, moduleName + '_' + local, moduleName + '.' + local + ' 的类名规则不对');
    }
  }
});

test('已实现控件用到的每个 local 名都在原版 .module.css 里存在', () => {
  // 这些是 controls.js 里真有组件用的 module：类名表必须与原版 local 名一一对应。
  const expected = {
    Button: ['button', 'icon', 'md', 'sm', 'primary', 'ghost', 'outline', 'toolbar'],
    Pill: ['pill', 'interactive', 'active'],
    Tag: ['tag'],
    Switch: ['switch', 'thumb'],
    Checkbox: ['checkbox', 'control', 'mark'],
    Input: ['wrap', 'icon', 'input'],
    InlineEditor: ['editor'],
    SegmentedControl: ['control', 'indicator', 'tab'],
    SegmentedTabs: ['tabs', 'indicator', 'tab'],
    StateDot: ['dot', 'spinner', 'spinnerMotion', 'spinnerTrack', 'spinnerArc', 'step'],
    DisclosureRow: ['root', 'header', 'row', 'leading', 'iconIdle', 'chevronHover', 'title'],
    TextShimmer: ['root', 'content', 'text', 'decoration', 'sweep', 'highlight'],
    Marquee: ['text', 'travel'],
    ShortcutKeys: ['keys', 'key', 'tooltip', 'separator', 'joined'],
    Tooltip: ['bubble', 'label'],
    Modal: ['root', 'mask', 'dialog', 'content', 'header', 'title', 'warning', 'warningIcon', 'close', 'description', 'body', 'footer'],
    RiskConfirmation: ['confirmation', 'confirmationContent', 'description', 'acknowledgement', 'modalAction', 'confirmAction'],
    MenuSurface: ['surface', 'compact', 'material', 'backing'],
    MenuGroup: ['group', 'start', 'heading'],
    PathLabel: ['path', 'text', 'directory', 'name'],
    Toast: ['toast', 'icon', 'success', 'text', 'action'],
    ConnectionIndicator: ['indicator', 'leaving', 'warning', 'success', 'icon', 'label', 'dots', 'secondDot', 'thirdDot'],
    UserMessageBubble: ['bubble'],
    HoverCard: ['root', 'inline', 'card', 'compact', 'preview', 'media', 'fitContent', 'copyable', 'feedback', 'copied', 'status', 'portal', 'bridge'],
  };
  for (const [moduleName, locals] of Object.entries(expected)) {
    const table = api.cssModules[moduleName];
    assert.ok(table !== undefined, '缺少 module: ' + moduleName);
    for (const local of locals) {
      assert.ok(table[local] !== undefined, moduleName + ' 缺少 local: ' + local);
    }
  }
});

test('controls.js 用到的每个类名都能在对应 module 的 CSS 里找到选择器', () => {
  const used = new Set();
  const { React, Reconciler } = loadShims();
  const samples = [
    [api.Button, { children: 'x' }],
    [api.Pill, { children: 'x' }],
    [api.Tag, { children: 'x' }],
    [api.Switch, { checked: true, onChange: () => {}, label: 'x' }],
    [api.Checkbox, { checked: true, onChange: () => {}, label: 'x' }],
    [api.Input, { value: '' }],
    [api.InlineEditor, { value: '', label: 'x', onChange: () => {}, onSave: () => {}, onCancel: () => {} }],
    [api.SegmentedControl, { id: 'm', value: 'a', options: [{ value: 'a', label: 'A' }], onChange: () => {}, label: 'x' }],
    [api.SegmentedTabs, { items: [{ value: 'a', label: 'A', id: 'a', panelId: 'p' }], value: 'a', onChange: () => {}, label: 'x' }],
    [api.StateDot, { state: 'ongoing' }],
    [api.DisclosureRow, { icon: null, title: 't', open: true, expandable: false, onToggle: () => {}, children: React.createElement('div') }],
    [api.TextShimmer, { children: 'x', active: true }],
    [api.MarqueeText, { children: 'x' }],
    [api.ShortcutKeys, { keys: ['A'] }],
    [api.Modal, { open: true, onClose: () => {}, title: 't', closeLabel: 'c', description: 'd', footer: React.createElement('div') }],
    [api.Menu, { open: true, onClose: () => {}, anchor: null, items: [{ id: 'a', label: 'A' }] }],
    [api.PathLabel, { path: 'a/b.ts' }],
    [api.Toast, { text: 'x', onDone: () => {} }],
    [api.ConnectionIndicator, { state: 'recovering'.replace('recovering', 'connecting'), disconnectedLabel: 'a', connectingLabel: 'b', recoveredLabel: 'c', reconnectActionLabel: 'd', restartActionLabel: 'e', onReconnect: () => {} }],
  ];
  for (const [component, props] of samples) {
    const root = Reconciler.createRoot({ kind: 'sample' });
    root.render(React.createElement(component, props));
    Reconciler.flushSync();
    const walk = (node) => {
      if (node === null || node === undefined || typeof node !== 'object') return;
      if (Array.isArray(node)) { node.forEach(walk); return; }
      const raw = node.props !== undefined && typeof node.props.className === 'string' ? node.props.className : '';
      for (const name of raw.split(/\s+/)) if (name.indexOf('_') > 0) used.add(name);
      (node.children === undefined ? [] : node.children).forEach(walk);
    };
    walk(root.toHostTree());
  }
  assert.ok(used.size > 30, '抽样渲染应产出足够多的类名，实际 ' + used.size);
  const missing = [];
  for (const className of used) {
    const underscore = className.indexOf('_');
    const moduleName = className.slice(0, underscore);
    const sheet = api.cssSheets[moduleName];
    if (typeof sheet !== 'string') { missing.push(className + '（无 ' + moduleName + ' 样式表）'); continue; }
    if (sheet.indexOf('.' + className) < 0) missing.push(className);
  }
  assert.deepEqual(missing, [], 'CSS 里找不到的类名：' + missing.join(', '));
});

test('每个 CSS module 都有对应的样式表文本', () => {
  const modules = Object.keys(api.cssModules);
  const missing = modules.filter((moduleName) => typeof api.cssSheets[moduleName] !== 'string');
  assert.deepEqual(missing, []);
});

test('原版 CSS 文本里的哈希类名已改写成 <Module>_<local>', () => {
  const buttonSheet = api.cssSheets.Button;
  assert.ok(buttonSheet !== undefined);
  assert.match(buttonSheet, /\.Button_button\{/);
  assert.doesNotMatch(buttonSheet, /_6jpReq_button/);
});

test('MENU_TRANSITION_MS / DOCUMENT_ZOOM 常量与原版一致', () => {
  assert.deepEqual(api.MENU_TRANSITION_MS, { enter: 40, dismiss: 80, replace: 10, prepare: 20 });
  assert.deepEqual(api.DOCUMENT_ZOOM, { minimum: 0.25, maximum: 4, step: 0.25, presets: [0.25, 0.5, 1, 1.5, 2] });
});

test('聚合入口合并了 blocks 与 controls 两半', () => {
  assert.equal(api.__controlsLoaded, true);
  assert.equal(api.__blocksLoaded, true);
  assert.equal(typeof api.TerminalBlock, 'function', 'blocks 的导出在');
  assert.equal(typeof api.Button, 'function', 'controls 的导出在');
  assert.equal(api.Tooltip.__isFallback, undefined);
});

test('模块注册名覆盖主入口与 /client', () => {
  const registry = global.__dshModuleRegistry;
  if (registry === undefined) return; // Node 直测没有注册表：跳过
  assert.ok(registry['@deepseek-ai/dsh-client-ui-primitives'] !== undefined);
});
