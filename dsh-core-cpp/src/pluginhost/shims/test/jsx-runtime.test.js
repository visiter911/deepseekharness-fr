// SPDX-License-Identifier: Apache-2.0
// test/jsx-runtime.test.js —— jsx/jsxs/Fragment 的元素构造语义。
'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const { loadShims } = require('./_harness.js');

const { JSX, React, internal } = loadShims();

test('jsx 产出 React 元素结构', () => {
  const el = JSX.jsx('div', { className: 'x' });
  assert.equal(el.$$typeof, Symbol.for('react.element'));
  assert.equal(el.type, 'div');
  assert.equal(el.key, null);
  assert.equal(el.ref, null);
  assert.equal(el.props.className, 'x');
  assert.equal('children' in el.props, false);
});

test('jsx 用 props 里已有的 children', () => {
  const el = JSX.jsx('div', { children: 'hi' });
  assert.equal(el.props.children, 'hi');
});

test('jsx 第三个参数是 key，且从 props 里剔除', () => {
  const el = JSX.jsx('li', { key: 'ignored-in-props', id: 1 }, 'k1');
  assert.equal(el.key, 'k1');
  assert.equal('key' in el.props, false);
  assert.equal(el.props.id, 1);
});

test('jsx 的 props.key 在没有第三参数时充当 key', () => {
  const el = JSX.jsx('li', { key: 7 }, null);
  assert.equal(el.key, '7');
  assert.equal('key' in el.props, false);
});

test('jsx key 一律转成字符串', () => {
  assert.equal(JSX.jsx('li', {}, 3).key, '3');
  assert.equal(JSX.jsx('li', {}, true).key, 'true');
});

test('jsxs 与 jsx 产生同一种元素，children 保持数组', () => {
  const kids = ['a', 'b'];
  const el = JSX.jsxs('ul', { children: kids }, 'u');
  assert.equal(el.$$typeof, Symbol.for('react.element'));
  assert.equal(el.type, 'ul');
  assert.deepEqual(el.props.children, ['a', 'b']);
  assert.equal(el.key, 'u');
});

test('jsx 保留 ref：既在元素上也在 props 里', () => {
  const ref = { current: null };
  const el = JSX.jsx('div', { ref }, null);
  assert.equal(el.ref, ref);
  assert.equal(el.props.ref, ref);
});

test('jsx 剥掉 __self / __source', () => {
  const el = JSX.jsx('div', { __self: {}, __source: {}, a: 1 }, null);
  assert.equal('__self' in el.props, false);
  assert.equal('__source' in el.props, false);
  assert.equal(el.props.a, 1);
});

test('Fragment 是 Symbol.for(react.fragment)', () => {
  assert.equal(JSX.Fragment, Symbol.for('react.fragment'));
  assert.equal(JSX.Fragment, React.Fragment);
  const el = JSX.jsx(JSX.Fragment, { children: ['a', 'b'] }, null);
  assert.equal(el.type, Symbol.for('react.fragment'));
});

test('jsx 不做任何渲染：函数组件不会被执行', () => {
  let called = 0;
  function Comp() { called++; return null; }
  const el = JSX.jsx(Comp, { x: 1 }, 'c');
  assert.equal(called, 0);
  assert.equal(el.type, Comp);
});

test('jsxDEV 与 jsx 等价', () => {
  const a = JSX.jsxDEV('span', { children: 'x' }, 'k');
  assert.equal(a.key, 'k');
  assert.equal(a.props.children, 'x');
});

test('isValidElement 认 jsx 产物，不认普通对象', () => {
  assert.equal(React.isValidElement(JSX.jsx('div', null)), true);
  assert.equal(React.isValidElement({ type: 'div' }), false);
  assert.equal(React.isValidElement(null), false);
  assert.equal(React.isValidElement('div'), false);
});
