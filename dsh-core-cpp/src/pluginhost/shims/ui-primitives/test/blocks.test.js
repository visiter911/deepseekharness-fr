// SPDX-License-Identifier: Apache-2.0
// test/blocks.test.js —— ui-primitives blocks/icons/settings-form 宿主树测试。
//
// 每个 Block 至少两条断言（DOM 结构与行数截断）；每个图标断言 viewBox 与 path
// 非空；再断言全部导出名都存在。
'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const path = require('node:path');

const SHIM_DIR = path.join(__dirname, '..', '..');
require(path.join(SHIM_DIR, '_internal.js'));
require(path.join(SHIM_DIR, 'jsx-runtime.js'));
const React = require(path.join(SHIM_DIR, 'react.js'));
const Reconciler = require(path.join(SHIM_DIR, 'reconciler.js'));
const blocks = require(path.join(__dirname, '..', 'blocks.js'));

/// 渲染一个组件，返回宿主树。
function render(Component, props) {
  const root = Reconciler.createRoot({});
  root.render(React.createElement(Component, props));
  return root.hostTree;
}

/// 深度遍历宿主树。
function walk(node, visit) {
  if (node === null || node === undefined) return;
  if (Array.isArray(node)) { for (const item of node) walk(item, visit); return; }
  visit(node);
  for (const child of node.children || []) walk(child, visit);
}

/// 收集所有节点的 type。
function types(tree) {
  const out = [];
  walk(tree, node => out.push(node.type));
  return out;
}

/// 收集所有可见文本。
function texts(tree) {
  const out = [];
  walk(tree, node => { if (node.type === '#text') out.push(node.props.value); });
  return out;
}

/// 收集所有 className（拆成词）。
function classes(tree) {
  const out = [];
  walk(tree, node => {
    const value = node.props && node.props.className;
    if (typeof value === 'string') out.push(...value.split(/\s+/).filter(Boolean));
  });
  return out;
}

/// 取第一个 className 含 name 的节点。
function findByClass(tree, name) {
  let hit = null;
  walk(tree, node => {
    if (hit !== null) return;
    const value = node.props && node.props.className;
    if (typeof value === 'string' && value.split(/\s+/).includes(name)) hit = node;
  });
  return hit;
}

/// 取所有 className 含 name 的节点。
function findAllByClass(tree, name) {
  const out = [];
  walk(tree, node => {
    const value = node.props && node.props.className;
    if (typeof value === 'string' && value.split(/\s+/).includes(name)) out.push(node);
  });
  return out;
}

const TERMINAL_LABELS = {
  commandLine: line => 'command line ' + line,
  signal: signal => 'signal ' + signal,
  exitCode: code => 'exit ' + code,
  noExitCode: 'no exit code',
  running: 'Running',
  failed: 'Failed',
  done: 'Done',
  copy: 'Copy',
  copied: 'Copied',
  noOutput: 'No output',
  collapseAria: 'Collapse output',
  collapse: 'Collapse',
  expandAria: hidden => 'Expand ' + hidden + ' lines',
  expand: hidden => hidden + ' more lines',
};

const FOLD_LABELS = {
  copy: 'Copy',
  copied: 'Copied',
  noResults: 'Nothing found',
  collapseAria: 'Collapse',
  collapse: 'Collapse',
  expandAria: hidden => 'Expand ' + hidden,
  expand: hidden => hidden + ' more',
  codeLabel: 'Code',
  wrapLabel: 'Wrap',
  unwrapLabel: 'Unwrap',
};

// ==========================================================================
// TerminalBlock
// ==========================================================================

test('TerminalBlock 的 DOM 结构与原版一致', () => {
  const tree = render(blocks.TerminalBlock, {
    command: 'echo hi', cwd: '/home/me/work', home: '/home/me', output: 'hi\n', exitCode: 0, labels: TERMINAL_LABELS,
  });
  assert.equal(tree.type, 'div');
  assert.ok(classes(tree).includes('TerminalBlock_block'));
  assert.ok(tree.props['data-terminal'] === '');
  assert.ok(classes(tree).includes('TerminalBlock_header'));
  const prompt = findByClass(tree, 'TerminalBlock_promptLine');
  assert.ok(prompt !== null, '有提示符行');
  const cwd = findByClass(tree, 'TerminalBlock_cwd');
  assert.equal(texts(cwd)[0], 'work', 'cwd 折叠成最后一段');
  assert.ok(findByClass(tree, 'CommandText_text') !== null, '命令文本节点存在');
  const lines = findAllByClass(tree, 'TerminalBlock_line');
  assert.equal(lines.length, 1, '一行输出');
  assert.ok(texts(tree).includes('hi'));
});

test('TerminalBlock 折叠超长输出并给出展开控件', () => {
  const output = Array.from({ length: 40 }, (_, i) => 'line ' + i).join('\n') + '\n';
  const tree = render(blocks.TerminalBlock, { command: 'seq 40', output, labels: TERMINAL_LABELS });
  const shown = findAllByClass(tree, 'TerminalBlock_line');
  assert.equal(shown.length, blocks.DEFAULT_TERMINAL_MAX_LINES, '可见行数等于上限');
  assert.ok(findByClass(tree, 'TerminalBlock_expand') !== null, '折叠控件存在');
});

test('TerminalBlock 非零退出码画状态徽标，signal 优先', () => {
  const failed = render(blocks.TerminalBlock, { command: 'false', output: 'oops\n', exitCode: 2, labels: TERMINAL_LABELS });
  assert.ok(texts(failed).includes('exit 2'));
  const signalled = render(blocks.TerminalBlock, { command: 'kill', exitCode: 2, signal: 'SIGTERM', labels: TERMINAL_LABELS });
  assert.ok(texts(signalled).includes('signal SIGTERM'));
  assert.ok(!texts(signalled).includes('exit 2'), 'signal 覆盖退出码');
});

test('TerminalBlock 无输出时给占位文案而不是空 body', () => {
  const tree = render(blocks.TerminalBlock, { command: 'true', output: '', exitCode: 0, labels: TERMINAL_LABELS });
  assert.ok(texts(tree).includes(TERMINAL_LABELS.noOutput));
  assert.equal(findAllByClass(tree, 'TerminalBlock_line').length, 0);
});

test('TerminalBlock 解析 ANSI SGR 成带样式的 span', () => {
  const tree = render(blocks.TerminalBlock, {
    command: 'ls', output: '\u001b[31mred\u001b[0m plain\n', exitCode: 0, labels: TERMINAL_LABELS,
  });
  const colored = [];
  walk(tree, node => { if (node.type === 'span' && node.props.style && node.props.style.color) colored.push(node); });
  assert.equal(colored.length, 1);
  assert.equal(colored[0].props.style.color, '#e05561');
  assert.ok(texts(tree).includes('red'));
});

test('TerminalBlock 多行命令每行一个提示符行', () => {
  const tree = render(blocks.TerminalBlock, { command: 'a\nb\nc', labels: TERMINAL_LABELS });
  assert.equal(findAllByClass(tree, 'TerminalBlock_promptLine').length, 3);
});

// ==========================================================================
// ReadBlock
// ==========================================================================

test('ReadBlock 渲染行号与内容', () => {
  const tree = render(blocks.ReadBlock, {
    label: 'src/main.ts',
    lines: [{ number: 1, text: 'const a = 1' }, { number: 2, text: 'const b = 2' }],
    totalLines: 2,
    labels: FOLD_LABELS,
  });
  assert.ok(tree.props['data-read'] === '');
  const gutters = findAllByClass(tree, 'ReadBlock_gutter');
  assert.equal(gutters.length, 2);
  assert.equal(texts(gutters[0])[0], '1');
  assert.ok(texts(tree).includes('const a = 1'));
  assert.ok(findByClass(tree, 'CodeCard_header') !== null, '工具栏存在');
});

test('ReadBlock 超过上限时折叠并给出窗口注记', () => {
  const lines = Array.from({ length: 50 }, (_, i) => ({ number: i + 1, text: 'line ' + (i + 1) }));
  const tree = render(blocks.ReadBlock, { label: 'big.txt', lines, totalLines: 200, labels: FOLD_LABELS });
  assert.equal(findAllByClass(tree, 'ReadBlock_line').length, blocks.DEFAULT_READ_MAX_LINES);
  assert.ok(findByClass(tree, 'ReadBlock_expand') !== null);
  assert.ok(texts(tree).some(text => String(text).includes('50')), '窗口注记里有实际行数');
});

// ==========================================================================
// DiffBlock / diffTotals
// ==========================================================================

test('DiffBlock 渲染 path / del / add / context 行', () => {
  const tree = render(blocks.DiffBlock, {
    diffs: [{ path: 'a.txt', oldText: 'one\ntwo\nthree\n', newText: 'one\nTWO\nthree\n' }],
    labels: FOLD_LABELS,
  });
  assert.ok(tree.props['data-diff'] === '');
  const dels = findAllByClass(tree, 'DiffBlock_del');
  const adds = findAllByClass(tree, 'DiffBlock_add');
  assert.equal(dels.length, 1, '一行删除');
  assert.equal(adds.length, 1, '一行新增');
  assert.equal(texts(dels[0])[0], 'two');
  assert.equal(texts(adds[0])[0], 'TWO');
  assert.ok(findByClass(tree, 'DiffBlock_path') !== null, '文件头存在');
  assert.equal(findAllByClass(tree, 'DiffBlock_context').length, 2, '两行上下文');
});

test('DiffBlock 超过上限时折叠', () => {
  const oldText = Array.from({ length: 60 }, (_, i) => 'old ' + i).join('\n') + '\n';
  const newText = Array.from({ length: 60 }, (_, i) => 'new ' + i).join('\n') + '\n';
  const tree = render(blocks.DiffBlock, { diffs: [{ path: 'x', oldText, newText }], labels: FOLD_LABELS });
  assert.equal(findAllByClass(tree, 'DiffBlock_line').length, blocks.DEFAULT_DIFF_MAX_LINES);
  assert.ok(findByClass(tree, 'DiffBlock_expand') !== null);
});

test('diffTotals 统计增删行数', () => {
  const totals = blocks.diffTotals([{ path: 'a', oldText: 'a\nb\nc\n', newText: 'a\nB\nc\nd\n' }]);
  assert.deepEqual(totals, { added: 2, removed: 1 });
  assert.deepEqual(blocks.diffTotals([]), { added: 0, removed: 0 }, '空输入');
});

test('diffHunks 返回带上下文的 hunk 行', () => {
  const hunks = blocks.diffHunks({ path: 'a', oldText: 'x\ny\n', newText: 'x\nz\n' });
  assert.equal(hunks.length, 1);
  assert.deepEqual(hunks[0].lines, [' x', '-y', '+z']);
});

// ==========================================================================
// SearchBlock
// ==========================================================================

test('SearchMatchesBlock 按文件分组渲染命中行', () => {
  const tree = render(blocks.SearchMatchesBlock, {
    files: [{ path: 'a.js', matches: [{ lineNumber: 3, line: 'foo()' }] }],
    total: 1, truncated: false, labels: FOLD_LABELS,
  });
  assert.equal(tree.props['data-search'], 'matches');
  const header = findByClass(tree, 'SearchBlock_fileHeader');
  assert.ok(header !== null, '文件头是按钮');
  assert.ok(texts(header).includes('a.js'));
  assert.ok(texts(tree).some(text => String(text).includes('3: ')), '行号前缀');
  assert.ok(texts(tree).includes('foo()'));
});

test('SearchPathsBlock 平铺路径并折叠超长结果', () => {
  const paths = Array.from({ length: 30 }, (_, i) => 'src/file' + i + '.ts');
  const tree = render(blocks.SearchPathsBlock, { paths, total: 30, truncated: false, labels: FOLD_LABELS });
  assert.equal(tree.props['data-search'], 'paths');
  assert.equal(findAllByClass(tree, 'SearchBlock_line').length, blocks.DEFAULT_SEARCH_MAX_LINES);
  assert.ok(findByClass(tree, 'SearchBlock_expand') !== null);
});

test('SearchBlock 空结果显示 noResults', () => {
  const tree = render(blocks.SearchPathsBlock, { paths: [], total: 0, truncated: false, labels: FOLD_LABELS });
  assert.ok(texts(tree).includes('Nothing found'));
});

// ==========================================================================
// WebBlock
// ==========================================================================

test('WebSearchBlock 渲染链接、片段与序号', () => {
  const tree = render(blocks.WebSearchBlock, {
    kind: 'search',
    answer: 'the answer',
    sources: [{ url: 'https://example.com/a', title: 'Example', snippet: 'snippet text', publishedAt: '2026-01-01' }],
    truncated: true,
    labels: { noResults: 'none', sourcesTruncated: 'capped', http: 'HTTP', contentTruncated: 'cut', markdown: {} },
  });
  assert.equal(tree.props['data-web'], 'search');
  const anchor = findByClass(tree, 'WebBlock_sourceLink');
  assert.equal(anchor.type, 'a');
  assert.equal(anchor.props.href, 'https://example.com/a');
  assert.ok(texts(tree).includes('Example'));
  assert.ok(texts(tree).includes('snippet text'));
  assert.ok(texts(tree).includes('capped'));
  const item = findByClass(tree, 'WebBlock_source');
  assert.equal(item.props.value, 1, 'li 序号钉住 1 基');
});

test('WebSearchBlock 拒绝非 http(s) 链接', () => {
  const tree = render(blocks.WebSearchBlock, {
    kind: 'search', sources: [{ url: 'javascript:alert(1)' }], truncated: false,
    labels: { noResults: 'none', sourcesTruncated: 'capped', http: 'HTTP', contentTruncated: 'cut', markdown: {} },
  });
  assert.equal(findByClass(tree, 'WebBlock_sourceLink').type, 'span', '不安全 URL 退化成 span');
  assert.ok(texts(tree).includes('javascript:alert(1)'), 'label 回退成原 URL');
});

test('WebFetchBlock 渲染 URL 与 HTTP 状态', () => {
  const tree = render(blocks.WebFetchBlock, {
    kind: 'fetch', url: 'https://example.com', statusCode: 200, truncated: false,
    labels: { noResults: 'none', sourcesTruncated: 'capped', http: 'HTTP', contentTruncated: 'cut', markdown: {} },
  });
  assert.equal(tree.props['data-web'], 'fetch');
  assert.ok(texts(tree).includes('HTTP 200'));
  assert.equal(findByClass(tree, 'WebBlock_fetchUrl').props.href, 'https://example.com');
});

// ==========================================================================
// CodeBlock / FenceCodeBlock / FenceMathBlock
// ==========================================================================

test('CodeBlock 渲染 pre/code 与行号开关', () => {
  const tree = render(blocks.CodeBlock, {
    code: 'a\nb\n', lang: 'ts', copyLabel: 'Copy', copiedLabel: 'Copied',
  });
  const pre = findByClass(tree, 'CodeBlock_plain');
  assert.equal(pre.type, 'pre');
  assert.ok(classes(tree).includes('md-code-block'));
  assert.equal(findByClass(tree, 'CodeBlock_infostring').children[0].props.value, 'ts');
  assert.equal(findByClass(tree, 'CodeBlock_content').props['data-code-block-content'], '');

  const numbered = render(blocks.CodeBlock, {
    code: 'a\nb\n', lineNumbers: true, copyLabel: 'Copy', copiedLabel: 'Copied',
  });
  assert.ok(classes(numbered).includes('CodeBlock_numbered'));
  assert.equal(numbered.props['data-line-numbers'], '');
  assert.equal(findAllByClass(numbered, 'line').length, 2, '逐行 span');
});

test('CodeBlock 对 diff fence 按 marker 着色', () => {
  const tree = render(blocks.CodeBlock, {
    code: '@@ -1 +1 @@\n-old\n+new\n', lang: 'diff', copyLabel: 'Copy', copiedLabel: 'Copied',
  });
  assert.ok(classes(tree).includes('CodeBlock_diffFence'));
  assert.equal(findAllByClass(tree, 'CodeBlock_diffDel').length, 1);
  assert.equal(findAllByClass(tree, 'CodeBlock_diffAdd').length, 1);
  assert.equal(findAllByClass(tree, 'CodeBlock_diffHunk').length, 1);
});

test('CodeBlock 用 toolbarLabels 时走共享卡片工具栏', () => {
  const tree = render(blocks.CodeBlock, {
    code: 'x\n', lang: 'js', copyLabel: 'Copy', copiedLabel: 'Copied',
    toolbarLabels: { codeLabel: 'Code', wrapLabel: 'Wrap', unwrapLabel: 'Unwrap' },
  });
  assert.ok(findByClass(tree, 'CodeCard_header') !== null);
  assert.ok(classes(tree).includes('CodeBlock_card'));
});

test('FenceCodeBlock 与 FenceMathBlock 的退化形态', () => {
  const fence = render(blocks.FenceCodeBlock, {
    code: 'body', lang: 'py',
    labels: { copyLabel: 'Copy', copiedLabel: 'Copied', toolbarLabels: { codeLabel: 'Code', wrapLabel: 'W', unwrapLabel: 'U' } },
  });
  assert.ok(classes(fence).includes('md-code-block'));

  const math = render(blocks.FenceMathBlock, { code: 'a^2' });
  assert.equal(math.props['data-math-fallback'], '');
  assert.ok(texts(math).some(text => String(text).includes('a^2')));
});

// ==========================================================================
// CodeToolbar / CommandText / JsonTree
// ==========================================================================

test('CodeToolbar 渲染语言、状态与两个动作', () => {
  const tree = render(blocks.CodeToolbar, {
    lang: 'ts', title: 'a.ts', status: 'shown 1 of 2', copied: false, wrapped: false,
    labels: { codeLabel: 'Code', wrapLabel: 'Wrap', unwrapLabel: 'Unwrap' },
    copyLabel: 'Copy', copiedLabel: 'Copied', onCopy: () => {}, onWrap: () => {},
  });
  assert.ok(texts(tree).includes('ts'));
  assert.ok(texts(tree).includes('a.ts'));
  assert.ok(texts(tree).includes('shown 1 of 2'));
  const buttons = [];
  walk(tree, node => { if (node.type === 'button') buttons.push(node); });
  assert.equal(buttons.length, 2, '换行 + 复制');
});

test('CommandText 渲染可选中文本节点', () => {
  const tree = render(blocks.CommandText, { text: 'git status', label: 'cmd' });
  assert.equal(tree.props['data-command-text'], '');
  assert.equal(texts(tree)[0], 'git status');
});

test('JsonTree 展开顶层并渲染 treeitem', () => {
  const tree = render(blocks.JsonTree, { data: { a: 1, b: [1, 2] }, label: 'payload' });
  assert.equal(tree.props.style['--json-tree-collapsed-lines'], 3);
  const treeRole = [];
  walk(tree, node => { if (node.props && node.props.role === 'tree') treeRole.push(node); });
  assert.equal(treeRole.length, 1);
  assert.equal(treeRole[0].props['aria-label'], 'payload');
  const items = [];
  walk(tree, node => { if (node.props && node.props.role === 'treeitem') items.push(node); });
  assert.equal(items.length, 2, '两个顶层键');
  assert.ok(texts(tree).includes('a:'), '字段名带冒号');
  assert.ok(texts(tree).includes('1'));
});

test('JsonTree 折叠时显示预览值', () => {
  const tree = render(blocks.JsonTree, { data: { nested: { x: 1, y: 2 } }, label: 'root' });
  const node = findAllByClass(tree, 'JsonTree_row')[1];
  assert.ok(node !== undefined);
  assert.ok(findAllByClass(tree, 'JsonTree_expander').length >= 1, '可展开节点有展开器');
  assert.ok(texts(tree).some(text => String(text).includes('nested')));
});

// ==========================================================================
// DetailDocument
// ==========================================================================

test('DetailDocument 三态', () => {
  const loading = render(blocks.DetailDocument, { state: { status: 'loading' }, labels: { title: 'doc', loading: 'Loading', retry: 'Retry', markdown: {} }, onRetry: () => {} });
  assert.ok(findByClass(loading, 'DetailDocument_skeleton') !== null);
  assert.equal(findByClass(loading, 'DetailDocument_skeleton').props.role, 'status');

  const found = render(blocks.DetailDocument, { state: { status: 'found', markdown: '# hi' }, labels: { title: 'doc', loading: 'Loading', retry: 'Retry', markdown: {} }, onRetry: () => {} });
  assert.ok(findByClass(found, 'DetailDocument_document') !== null);

  const error = render(blocks.DetailDocument, { state: { status: 'error', message: 'boom' }, labels: { title: 'doc', loading: 'Loading', retry: 'Retry', markdown: {} }, onRetry: () => {} });
  assert.ok(texts(error).includes('boom'));
  assert.ok(texts(error).includes('Retry'));

  const none = render(blocks.DetailDocument, { state: { status: 'none' }, labels: { title: 'doc', loading: 'L', retry: 'R', markdown: {} }, onRetry: () => {} });
  // 组件返回 null 时协调器把根子树折成空 fragment。
  assert.equal(none.type, '#fragment');
  assert.equal((none.children || []).length, 0);
});

test('detailDocumentState 归一化 owner 的读取状态', () => {
  assert.deepEqual(blocks.detailDocumentState(undefined), { status: 'loading' });
  assert.deepEqual(blocks.detailDocumentState({ status: 'ready', markdown: undefined }), { status: 'none' });
  assert.deepEqual(blocks.detailDocumentState({ status: 'ready', markdown: '# x' }), { status: 'found', markdown: '# x' });
  assert.deepEqual(blocks.detailDocumentState({ status: 'error', message: 'e' }), { status: 'error', message: 'e' });
});

// ==========================================================================
// 设置表单
// ==========================================================================

test('SettingsForm 渲染控件与禁用态', () => {
  const tree = render(blocks.SettingsForm, {
    labels: { unavailable: 'n/a', readOnly: 'read only', saveFailed: 'failed', save: 'Save', saving: 'Saving' },
    state: { available: true, writable: false, dirty: false, invalid: false, saving: false, failed: false },
    onSave: () => {}, onDiscard: () => {},
    children: React.createElement('div', { id: 'controls' }),
  });
  assert.ok(texts(tree).includes('read only'));
  const save = findByClass(tree, 'SettingsForm_save');
  assert.equal(save.type, 'button');
  assert.equal(save.props.disabled, true, 'dirty=false 时禁用');
  assert.ok(findByClass(tree, 'controls') !== null || tree.children.some(c => c.props && c.props.id === 'controls'));
});

test('SettingsForm 在 namespace 不可用时只渲染一行提示', () => {
  const tree = render(blocks.SettingsForm, {
    labels: { unavailable: 'not served', readOnly: 'ro', saveFailed: 'f', save: 'Save', saving: 'Saving' },
    state: { available: false, writable: false, dirty: false, invalid: false, saving: false, failed: false },
    onSave: () => {}, onDiscard: () => {},
  });
  assert.equal(tree.type, 'p');
  assert.equal(tree.props.role, 'status');
  assert.ok(texts(tree).includes('not served'));
});

test('SettingsValueField 渲染标签、输入、非法提示与重置', () => {
  const tree = render(blocks.SettingsValueField, {
    id: 'f1', label: 'Timeout', hint: 'seconds', text: 'abc', overridden: true, invalid: true,
    overriddenLabel: 'overridden', resetLabel: 'Reset', invalidLabel: 'not a number',
    disabled: false, onEdit: () => {}, onReset: () => {},
  });
  const input = findByClass(tree, 'fields_input');
  assert.equal(input.type, 'input');
  assert.equal(input.props.id, 'f1');
  assert.equal(input.props['aria-invalid'], true);
  assert.equal(input.props['aria-describedby'], 'f1-message');
  assert.ok(texts(tree).includes('not a number'));
  assert.ok(texts(tree).includes('overridden'));
  assert.ok(texts(tree).includes('Reset'));
});

test('SettingsSecretField 是 password 且不回显', () => {
  const tree = render(blocks.SettingsSecretField, {
    id: 's1', label: 'API key', hint: 'write only', text: '', disabled: false,
    onEdit: () => {}, configured: true, stateLabel: 'configured',
  });
  const input = findByClass(tree, 'fields_input');
  assert.equal(input.props.type, 'password');
  assert.equal(input.props.autoComplete, 'new-password');
  assert.equal(input.props.value, '');
  assert.ok(texts(tree).includes('configured'));
});

test('settingsNumberField / settingsTextField 的 parse 语义', () => {
  const number = blocks.settingsNumberField('timeout');
  assert.deepEqual(number.parse('42'), { kind: 'set', value: 42 });
  assert.deepEqual(number.parse('  '), { kind: 'clear' });
  assert.equal(number.parse('abc'), undefined);
  assert.equal(number.format(7), '7');
  assert.equal(number.format(undefined), '');

  const text = blocks.settingsTextField('model');
  assert.deepEqual(text.parse(' gpt '), { kind: 'set', value: 'gpt' });
  assert.deepEqual(text.parse(''), { kind: 'clear' });
  assert.equal(text.format('x'), 'x');
});

test('SettingsFormModel 的 shell / field / actions', async () => {
  const writes = [];
  const snapshot = {
    status: 'ready', value: { timeout: 5 }, base: { timeout: 10 }, user: { timeout: 5 },
    writable: true, revision: 3,
  };
  const scope = {
    getSnapshot: () => snapshot,
    subscribe: () => () => {},
    mutate: async ops => { writes.push(...ops); snapshot.user = { timeout: 30 }; snapshot.value = { timeout: 30 }; return true; },
  };
  const model = new blocks.SettingsFormModel(scope, [blocks.settingsNumberField('timeout')], []);
  assert.deepEqual(model.shell(), { available: true, writable: true, dirty: false, invalid: false, saving: false, failed: false });
  assert.deepEqual(model.field('timeout'), { text: '5', overridden: true, invalid: false });

  const actions = model.actions();
  actions.edit('timeout', '30');
  assert.equal(model.shell().dirty, true);
  assert.deepEqual(model.field('timeout'), { text: '30', overridden: true, invalid: false });

  actions.edit('timeout', 'oops');
  assert.equal(model.shell().invalid, true, '非法草稿阻塞保存');

  actions.edit('timeout', '30');
  await model.save();
  assert.deepEqual(writes, [{ op: 'set', path: ['timeout'], value: 30 }]);
  assert.equal(model.shell().dirty, false, '保存成功后草稿清空');

  model.dispose();
});

// ==========================================================================
// 文件分类
// ==========================================================================

test('classifyFileType 按原版优先级解析', () => {
  assert.equal(blocks.classifyFileType('src/main.ts'), 'typescript');
  assert.equal(blocks.classifyFileType('package.json'), 'node');
  assert.equal(blocks.classifyFileType('Dockerfile'), 'docker');
  assert.equal(blocks.classifyFileType('README.md'), 'markdown');
  assert.equal(blocks.classifyFileType('a.bin'), 'other');
  assert.equal(blocks.classifyFileType('logo.PNG'), 'image');
  assert.equal(blocks.classifyFileType('constructor'), 'other', '原型键不能命中');
});

test('fileExtension 与 code 类型判定', () => {
  assert.equal(blocks.fileExtension('a/b/c.tar.gz'), 'gz');
  assert.equal(blocks.fileExtension('no-ext'), '');
  assert.equal(blocks.fileExtension('.env'), 'env');
  assert.equal(blocks.isCodeFileType('typescript'), true);
  assert.equal(blocks.isCodeFileType('image'), false);
  assert.equal(blocks.isLinkCodeExtension('TS'), true);
  assert.equal(blocks.isLinkCodeExtension('png'), false);
  assert.equal(blocks.classifyLinkPath('a.ts'), 'code');
  assert.equal(blocks.classifyLinkPath('a.pdf'), 'document');
  assert.equal(blocks.classifyLinkPath('a.png'), 'image');
  assert.equal(blocks.classifyLinkPath('Makefile'), 'other');
});

test('CODE_HIGHLIGHT_EXTENSIONS 与 languageForPath 对齐', () => {
  assert.ok(blocks.CODE_HIGHLIGHT_EXTENSIONS.includes('ts'));
  assert.ok(blocks.CODE_HIGHLIGHT_EXTENSIONS.includes('py'));
  assert.equal(blocks.languageForPath('a/b.tsx'), 'typescript');
  assert.equal(blocks.languageForPath('a/b.PY'), 'python');
  assert.equal(blocks.languageForPath('noext'), undefined);
  assert.equal(blocks.languageForPath('a.unknownext'), undefined);
});

test('useCodeHighlighter 退化成返回 undefined', () => {
  const highlighter = blocks.useCodeHighlighter('ts');
  assert.equal(highlighter('const a = 1'), undefined);
});

// ==========================================================================
// 图标
// ==========================================================================

/// 断言一个图标组件产出非空 viewBox 与至少一条非空 path。
function assertIcon(Component, props, expectedViewBox) {
  const tree = render(Component, props === undefined ? {} : props);
  assert.equal(tree.type, 'svg', Component.name + ' 产出 svg');
  assert.ok(typeof tree.props.viewBox === 'string' && tree.props.viewBox.length > 0, Component.name + ' 有 viewBox');
  if (expectedViewBox !== undefined) assert.equal(tree.props.viewBox, expectedViewBox);
  // 图形可以是 path，也可以是 rect/circle（原版就有只用 rect 的图形）。
  const shapes = [];
  walk(tree, node => {
    if (node.type === 'path' || node.type === 'rect' || node.type === 'circle' || node.type === 'ellipse') shapes.push(node);
  });
  assert.ok(shapes.length > 0, Component.name + ' 至少一条几何');
  const drawn = shapes.filter(shape => typeof shape.props.d === 'string' ? shape.props.d.length > 0 : true);
  assert.equal(drawn.length, shapes.length, Component.name + ' 几何都带形状');
  const longest = Math.max(...shapes.map(shape => typeof shape.props.d === 'string' ? shape.props.d.length : 40));
  assert.ok(longest > 20, Component.name + ' 至少一条完整 path');
  assert.equal(tree.props.width, tree.props.height, Component.name + ' 是方形');
}

test('PermissionIcon* 8 个变体都有 viewBox 与 path', () => {
  const variants = [
    blocks.PermissionIconReadOnlyRegular, blocks.PermissionIconReadOnlyMedium,
    blocks.PermissionIconWorkspaceWriteRegular, blocks.PermissionIconWorkspaceWriteMedium,
    blocks.PermissionIconFullAccessRegular, blocks.PermissionIconFullAccessMedium,
    blocks.PermissionIconAutoReviewRegular, blocks.PermissionIconAutoReviewMedium,
  ];
  for (const Component of variants) assertIcon(Component, { size: 16 }, '0 0 16 16');
  // 同一图形两个权重：只有 strokeWidth 不同。
  const regular = render(blocks.PermissionIconReadOnlyRegular, {});
  const medium = render(blocks.PermissionIconReadOnlyMedium, {});
  assert.equal(regular.props.strokeWidth, 1);
  assert.equal(medium.props.strokeWidth, 1.3);
});

test('ReferenceIcon* 与 kind 分派', () => {
  for (const kind of ['session', 'file', 'folder']) {
    assertIcon(blocks.ReferenceIconRegular, { kind: kind }, '0 0 16 16');
    assertIcon(blocks.ReferenceIconMedium, { kind: kind }, '0 0 16 16');
  }
  const session = render(blocks.ReferenceIconRegular, { kind: 'session' });
  const folder = render(blocks.ReferenceIconRegular, { kind: 'folder' });
  assert.notDeepEqual(session, folder, '不同 kind 图形不同');
});

test('LinkIcon* 六类图形，含站点 mark', () => {
  for (const kind of ['url', 'folder', 'code', 'image', 'document', 'other']) {
    assertIcon(blocks.LinkIconRegular, { kind: kind }, '0 0 16 16');
  }
  const mark = render(blocks.LinkIconMedium, { kind: 'url', href: 'https://github.com/a/b' });
  assert.equal(mark.props.viewBox, '-2 -2 28 28', 'GitHub 用 simple-icons 的 24 单位框');
  const unknown = render(blocks.LinkIconMedium, { kind: 'url', href: 'https://unknown-host.invalid/x' });
  assert.equal(unknown.props.viewBox, '0 0 16 16', '未知站点回落到地球');
  const noHref = render(blocks.LinkIconMedium, { kind: 'url' });
  assert.equal(noHref.props.viewBox, '0 0 16 16');
});

test('FileTypeIcon / CodeFileIcon 的 viewBox 与 path', () => {
  assertIcon(blocks.FileTypeIcon, { path: 'a.png' }, '0 0 28 28');
  assertIcon(blocks.FileTypeIcon, { path: 'a.pdf' }, '0 0 28 28');
  assertIcon(blocks.FileTypeIcon, { kind: 'folder' }, '0 0 28 28');
  assertIcon(blocks.FileTypeIcon, { path: 'a.ts' }, '0 0 20 20');
  assertIcon(blocks.CodeFileIcon, { type: 'typescript' }, '0 0 20 20');
});

test('PluginArtwork* 与 GuideArtwork* 都是 36×36', () => {
  for (const Component of [
    blocks.PluginArtworkTerminal, blocks.PluginArtworkLoop, blocks.PluginArtworkSubagent,
    blocks.PluginArtworkSearch, blocks.PluginArtworkDefault,
    blocks.GuideArtworkBrowser, blocks.GuideArtworkFiles,
  ]) {
    assertIcon(Component, {}, '0 0 36 36');
  }
});

test('siteGlyph 只对已知 http(s) 站点出图', () => {
  assert.equal(blocks.siteGlyph({ href: 'https://developer.mozilla.org/x', size: 14 }).type, 'svg');
  assert.equal(blocks.siteGlyph({ href: 'ftp://github.com/x', size: 14 }), undefined);
  assert.equal(blocks.siteGlyph({ href: 'not a url', size: 14 }), undefined);
  assert.equal(blocks.siteGlyph({ href: undefined, size: 14 }), undefined);
});

// ==========================================================================
// 导出完整性
// ==========================================================================

test('全部导出名都存在且形状正确', () => {
  const functions = [
    'TerminalBlock', 'ReadBlock', 'DiffBlock', 'diffTotals', 'diffHunks',
    'SearchBlock', 'SearchMatchesBlock', 'SearchPathsBlock',
    'WebBlock', 'WebSearchBlock', 'WebFetchBlock',
    'CodeBlock', 'FenceCodeBlock', 'FenceMathBlock', 'CodeToolbar', 'CommandText',
    'JsonTree', 'JsonBlock', 'DetailDocument', 'detailDocumentState',
    'languageForPath', 'useCodeHighlighter', 'headTailCap', 'parseAnsiLines',
    'SettingsForm', 'SettingsValueField', 'SettingsSecretField', 'SettingsFormModel',
    'settingsNumberField', 'settingsTextField', 'createSnapshotStore',
    'classifyFileType', 'classifyLinkPath', 'classifyCodeFileType', 'fileExtension',
    'isCodeFileType', 'isLinkCodeExtension', 'FileTypeIcon', 'CodeFileIcon', 'siteGlyph',
    'PermissionIconReadOnlyRegular', 'PermissionIconReadOnlyMedium',
    'PermissionIconWorkspaceWriteRegular', 'PermissionIconWorkspaceWriteMedium',
    'PermissionIconFullAccessRegular', 'PermissionIconFullAccessMedium',
    'PermissionIconAutoReviewRegular', 'PermissionIconAutoReviewMedium',
    'ReferenceIconRegular', 'ReferenceIconMedium', 'LinkIconRegular', 'LinkIconMedium',
    'PluginArtworkTerminal', 'PluginArtworkLoop', 'PluginArtworkSubagent',
    'PluginArtworkSearch', 'PluginArtworkDefault',
    'GuideArtworkBrowser', 'GuideArtworkFiles',
    'ChatLinesOutlineArtwork', 'GlobeOutlineArtwork', 'CodeBracketsArtwork',
    'BrowseOutlineArtwork', 'FolderCloseArtwork',
    'Pill', 'Tag', 'StateDot', 'Tooltip', 'MarkdownText', 'bindControls',
  ];
  for (const name of functions) {
    assert.equal(typeof blocks[name], 'function', name + ' 是函数');
  }
  const values = [
    'DEFAULT_TERMINAL_MAX_LINES', 'DEFAULT_READ_MAX_LINES', 'DEFAULT_DIFF_MAX_LINES',
    'DEFAULT_SEARCH_MAX_LINES', 'CODE_HIGHLIGHT_EXTENSIONS', 'CODE_FILE_TYPES',
    'ICON_REGULAR_STROKE', 'ICON_MEDIUM_STROKE',
  ];
  for (const name of values) {
    assert.ok(blocks[name] !== undefined, name + ' 存在');
  }
  assert.equal(blocks.DEFAULT_TERMINAL_MAX_LINES, 16);
  assert.equal(blocks.DEFAULT_READ_MAX_LINES, 16);
  assert.equal(blocks.DEFAULT_DIFF_MAX_LINES, 16);
  assert.equal(blocks.DEFAULT_SEARCH_MAX_LINES, 16);
  assert.equal(blocks.ICON_REGULAR_STROKE, 1);
  assert.equal(blocks.ICON_MEDIUM_STROKE, 1.3);
  assert.equal(blocks.CODE_FILE_TYPES.length, 48, '原版 48 个代码类型');
});

test('CSS module 类名登记与原版 local 名一致', () => {
  const table = blocks.cssModules.TerminalBlock;
  assert.equal(table.block, 'TerminalBlock_block');
  assert.equal(table.header, 'TerminalBlock_header');
  assert.equal(table.promptLine, 'TerminalBlock_promptLine');
  assert.equal(blocks.cssModules.DiffBlock.del, 'DiffBlock_del');
  assert.equal(blocks.cssModules.ReadBlock.gutter, 'ReadBlock_gutter');
  assert.equal(blocks.cssModules.SearchBlock.fileHeader, 'SearchBlock_fileHeader');
});
