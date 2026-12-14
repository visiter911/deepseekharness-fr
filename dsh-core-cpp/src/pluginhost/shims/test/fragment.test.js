// SPDX-License-Identifier: Apache-2.0
// test/fragment.test.js —— Fragment 一族在**两条渲染路径**上的语义。
//
// 为什么单独一个文件：甲类缺陷（真机 15 个失败槽位里的 3 个）是
//
//     Error: 不支持的元素类型：Symbol(react.fragment)
//
// 协调器有两条入口，过去只有一条认 Fragment：
//   A) createRoot(...).render(...)                 —— 协调器内部识别，一直是绿的
//      （reconciler.test.js 已有回归）；
//   B) 内核驱动的就地展开 __dshExpandComponent(type, props, path, parent)
//      —— serialize.cc 判定「type 不是字符串」就交给它，而它过去只认函数/对象，
//      遇到 Symbol 直接 throw（就是上面的报错）。
//
// 原版 slot 组件（conversation.session.header / ui-layout root / ui-settings
// sidebar.settings）走的是 B。下面两组断言：
//   1) 入口 A 的语义（宿主树形状）—— Fragment 不产生节点、children 摊平、
//      0/1/多 个子元素各自正确、嵌套 Fragment 不留内层标记、条件 null 丢弃；
//   2) 入口 B 的最小回归 —— 同样的输入不再抛「不支持的元素类型」，且
//      返回的元素树里没有残留的 Symbol 类型。
'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');

const { loadShims } = require('./_harness.js');

const { React, JSX, Reconciler, internal } = loadShims();
const h = React.createElement;

const FRAGMENT = Symbol.for('react.fragment');
const FORWARD_REF = Symbol.for('react.forward_ref');

/// 入口 A：createRoot + render，返回宿主树。
function renderHost(element) {
  const root = Reconciler.createRoot({ kind: 'fragment-test' });
  root.render(element);
  return root.hostTree;
}

/// 入口 B：内核展开会话，返回组件返回值（serializer 看到的元素/数组）。
/// 顺序与 render_rpc.cc 一致：__dshExpandBegin -> __dshExpandComponent -> __dshExpandEnd。
function expand(type, props) {
  assert.equal(typeof globalThis.__dshExpandComponent, 'function',
    '协调器没有暴露 __dshExpandComponent');
  globalThis.__dshExpandBegin('fragment-test|cp', 'fragment-test');
  try {
    const first = globalThis.__dshExpandComponent(type, props, 'r.0', '');
    const second = globalThis.__dshExpandComponent(type, props, 'r.1', '');
    assert.equal(JSON.stringify(first), JSON.stringify(second),
      '同一组件的两次展开必须一致（fiber 按路径复用，不能累积状态）');
    return first;
  } finally {
    globalThis.__dshExpandEnd();
  }
}

/// 元素树里真的会变成宿主节点的类型序列（null/数组透明，Symbol 视为未摊平）。
function typesOf(node) {
  if (node === null || node === undefined || node === false) return [];
  if (Array.isArray(node)) return node.reduce((acc, item) => acc.concat(typesOf(item)), []);
  if (typeof node === 'string' || typeof node === 'number') return ['#text'];
  if (typeof node === 'object') {
    assert.equal(typeof node.type === 'symbol', false,
      'Fragment 没被摊平：元素树里残留 Symbol 类型 ' + String(node.type));
    return [node.type];
  }
  return [];
}

// ---------------------------------------------------------------- 类型同一性

test('Fragment 与 <> 简写是同一个 Symbol，jsx-runtime 与 react 共用', () => {
  assert.equal(React.Fragment, FRAGMENT);
  assert.equal(JSX.Fragment, FRAGMENT);
  assert.equal(internal.REACT_FRAGMENT, FRAGMENT);
  assert.equal(JSX.jsx(JSX.Fragment, { children: [h('a'), h('b')] }).type, FRAGMENT);
  assert.equal(JSX.jsxs(JSX.Fragment, { children: [h('a')] }).type, FRAGMENT);
});

// ------------------ 入口 A：宿主树语义（Fragment 不产生节点、children 摊平）-----

test('直接 Fragment：不产生宿主节点，children 摊平到父层', () => {
  const host = renderHost(h('div', null, h(FRAGMENT, null, h('a'), h('b'))));
  assert.deepEqual(host.children.map((c) => c.type), ['a', 'b'],
    'Fragment 自身不能变成一个宿主节点');
  assert.equal(host.children.some((c) => c.type === '#fragment'), false,
    'Fragment 标记不应出现在宿主树里');
});

test('嵌套 Fragment：逐层摊平，不留内层 #fragment 标记', () => {
  const host = renderHost(h('div', null,
    h(FRAGMENT, null, h('a'), h(FRAGMENT, null, h('b'), h('c'))),
    h('d')));
  assert.deepEqual(host.children.map((c) => c.type), ['a', 'b', 'c', 'd']);
  // 三层嵌套、每层只有一个子元素：结果就是那个元素本身。
  const deep = renderHost(h('div', null,
    h(FRAGMENT, null, h(FRAGMENT, null, h(FRAGMENT, null, h('leaf'))))));
  assert.deepEqual(deep.children.map((c) => c.type), ['leaf']);
});

test('Fragment 里的条件 null：假值一律丢弃，不产生节点', () => {
  const host = renderHost(h('div', null,
    h(FRAGMENT, null, null, h('x'), false, undefined, h('y'))));
  assert.deepEqual(host.children.map((c) => c.type), ['x', 'y']);
  const allFalsy = renderHost(h('div', null, h(FRAGMENT, null, null, false, undefined)));
  assert.deepEqual(allFalsy.children, []);
});

test('Fragment 作为唯一 children：0 个空壳、1 个不包壳', () => {
  // 只有一个子元素：直接就是它，不再包一层 #fragment。
  const one = renderHost(h('div', null, h(FRAGMENT, null, h('only'))));
  assert.equal(one.children.length, 1);
  assert.equal(one.children[0].type, 'only');
  // 一个子元素都没有：父节点里是空 children，不生成空壳节点。
  const none = renderHost(h('div', null, h(FRAGMENT, { children: [] })));
  assert.deepEqual(none.children, []);
  // 文本子元素同理。
  const text = renderHost(h('div', null, h(FRAGMENT, null, 'hi')));
  assert.deepEqual(text.children.map((c) => c.props.value), ['hi']);
});

test('顶层 Fragment：只有一个子元素时返回该节点，多个才折成 #fragment', () => {
  const many = renderHost(h(FRAGMENT, null, h('a'), h('b')));
  assert.equal(many.type, '#fragment');
  assert.deepEqual(many.children.map((c) => c.type), ['a', 'b']);
  const one = renderHost(h(FRAGMENT, null, h('solo')));
  assert.equal(one.type, 'solo', '只有一个子元素时不许包 #fragment 外壳');
  const none = renderHost(h(FRAGMENT, { children: [] }));
  assert.equal(none.type, '#fragment');
  assert.deepEqual(none.children, []);
});

// ------------------------------------------- 入口 B：内核展开的最小回归（甲类）

test('入口 B：Fragment 不再抛「不支持的元素类型」，子元素逐个摊平', () => {
  const many = expand(FRAGMENT, { children: [h('a'), h('b')] });
  assert.deepEqual(typesOf(many), ['a', 'b']);
  const one = expand(FRAGMENT, { children: h('only') });
  assert.deepEqual(typesOf(one), ['only']);
  const none = expand(FRAGMENT, { children: null });
  assert.deepEqual(typesOf(none), []);
  const cond = expand(FRAGMENT, { children: [null, h('x'), false] });
  assert.deepEqual(typesOf(cond), ['x']);
});

test('入口 B：<> 简写与嵌套 Fragment 走同一条路径', () => {
  assert.deepEqual(typesOf(expand(JSX.Fragment, { children: h('x') })), ['x']);
  // 嵌套场景在内核里是一条递归：父 Fragment 展开后，它的 children 里还会
  // 出现内层 Fragment 元素，由 serializer 递归再调一次 __dshExpandComponent。
  // 这里按 serializer 的方式手工递归一次，验证「内层也摊平、不残留 Symbol」。
  const inner = expand(FRAGMENT, { children: [h('a'), h('b')] });
  const nested = expand(FRAGMENT, { children: [inner, h('c')] });
  const flat = typesOf(nested);
  assert.deepEqual(flat, ['a', 'b', 'c']);
  // 内层还能继续递归展开（就是 serializer 拿到元素后再 Write 那一步）。
  assert.deepEqual(typesOf(expand(FRAGMENT, { children: inner })), ['a', 'b']);
});

test('入口 B：forwardRef 早已支持，回归不许退化', () => {
  assert.equal(FORWARD_REF, Symbol.for('react.forward_ref'));
  const Comp = React.forwardRef(function (props, ref) { return h('i', { ref }, props.children); });
  assert.deepEqual(typesOf(expand(Comp, { children: 'r' })), ['i']);
});

test('入口 B：认不出的 Symbol 仍然抛错（不许糊成空片段）', () => {
  const weird = Symbol('react.not_a_real_type');
  assert.throws(() => expand(weird, { children: h('z') }), /不支持的元素类型/,
    '认不出的 Symbol 必须继续抛错，由内核变成 #error 节点');
});
