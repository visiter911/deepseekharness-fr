// SPDX-License-Identifier: Apache-2.0
// test/reconciler.test.js —— 协调器：挂载 / 局部重绘 / key 移位 / 卸载 / 宿主树。
'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const { loadShims } = require('./_harness.js');

const { React, Reconciler, ReactDOM } = loadShims();
const h = React.createElement;

test('首次挂载产出宿主元素树（不是 DOM）', () => {
  const root = Reconciler.createRoot({ kind: 'c' });
  root.render(h('div', { className: 'box', 'data-x': '1' },
    h('span', null, 'hi'),
    h('br')));
  assert.deepEqual(root.hostTree, {
    type: 'div',
    props: { className: 'box', 'data-x': '1' },
    children: [
      { type: 'span', props: {}, children: [{ type: '#text', props: { value: 'hi' }, children: [] }] },
      { type: 'br', props: {}, children: [] },
    ],
  });
});

test('宿主树不含 children/key/ref 之外的东西，props 里剔除 children', () => {
  const root = Reconciler.createRoot({});
  root.render(h('div', { key: 'k', a: 1, children: [h('i')] }));
  assert.equal('children' in root.hostTree.props, false);
  assert.equal('key' in root.hostTree.props, false);
  assert.deepEqual(root.hostTree.props, { a: 1 });
});

test('文本与数字子节点变成 #text', () => {
  const root = Reconciler.createRoot({});
  root.render(h('p', null, 'a', 1, null, false, undefined, 'b'));
  assert.deepEqual(root.hostTree.children.map((c) => c.props.value), ['a', '1', 'b']);
});

test('数组子节点被摊平', () => {
  const root = Reconciler.createRoot({});
  root.render(h('ul', null, [h('li', { key: 'a' }, 'A'), [h('li', { key: 'b' }, 'B')]]));
  assert.deepEqual(root.hostTree.children.map((c) => c.type), ['li', 'li']);
  assert.deepEqual(root.hostTree.children.map((c) => c.children[0].props.value), ['A', 'B']);
});

test('Fragment 不产生宿主节点', () => {
  const root = Reconciler.createRoot({});
  root.render(h(React.Fragment, null, h('a'), h('b')));
  assert.equal(root.hostTree.type, '#fragment');
  assert.deepEqual(root.hostTree.children.map((c) => c.type), ['a', 'b']);
});

test('setState 只重渲染该组件，宿主树被更新', () => {
  let setN = null;
  let siblingRenders = 0;
  function Sibling() { siblingRenders++; return h('em', null, 's'); }
  function Counter() {
    const [n, update] = React.useState(0);
    setN = update;
    return h('div', { n }, h(Sibling));
  }
  const root = Reconciler.createRoot({});
  root.render(h(Counter));
  assert.equal(siblingRenders, 1);
  setN(7);
  Reconciler.flushSync();
  assert.equal(root.hostTree.props.n, 7);
  // 局部重绘：兄弟组件属于 Counter 的子树，会随 Counter 重渲染，
  // 但不会重建 fiber（id 不变）。
  assert.equal(siblingRenders, 2);
});

test('setState 后组件保持同一 fiber（hooks 槽不被重置）', () => {
  let setN = null;
  const ids = [];
  function Counter() {
    const [n, update] = React.useState(0);
    const ref = React.useRef('stable');
    setN = update;
    ids.push(ref.current);
    return h('div', null, String(n));
  }
  const root = Reconciler.createRoot({});
  root.render(h(Counter));
  const fiberBefore = root.fiber.children[0];
  setN(1);
  Reconciler.flushSync();
  const fiberAfter = root.fiber.children[0];
  assert.equal(fiberBefore.id, fiberAfter.id);
  assert.equal(ids.length, 2);
});

test('key 移位保留组件状态', () => {
  const seen = {};
  let rotate = null;
  function Item({ id }) {
    const [tag] = React.useState('state-' + id);
    seen[id] = tag;
    return h('li', null, id + ':' + tag);
  }
  function List({ order }) {
    const [, setTick] = React.useState(0);
    rotate = () => setTick((t) => t + 1);
    return h('ul', null, order.map((id) => h(Item, { key: id, id })));
  }
  const root = Reconciler.createRoot({});
  root.render(h(List, { order: ['a', 'b'] }));
  assert.deepEqual(root.hostTree.children.map((c) => c.children[0].props.value),
    ['a:state-a', 'b:state-b']);

  // 换序：a、b 的 key 都还在，状态跟着 key 走（不是跟着位置走）。
  root.fiber.children[0].element.props.order = ['b', 'a'];
  rotate();
  Reconciler.flushSync();
  assert.deepEqual(root.hostTree.children.map((c) => c.children[0].props.value),
    ['b:state-b', 'a:state-a']);
});

test('type 变化时整棵子树重挂（状态被丢弃）', () => {
  let setN = null;
  function A() {
    const [n, update] = React.useState('A0');
    setN = update;
    return h('div', null, n);
  }
  function B() {
    const [n] = React.useState('B0');
    return h('div', null, n);
  }
  function Switch({ which }) { return which === 'a' ? h(A) : h(B); }
  const root = Reconciler.createRoot({});
  root.render(h(Switch, { which: 'a' }));
  setN('A1');
  Reconciler.flushSync();
  assert.equal(root.hostTree.children[0].props.value, 'A1');
  root.render(h(Switch, { which: 'b' }));
  assert.equal(root.hostTree.children[0].props.value, 'B0');
});

test('条件子节点消失时卸载并跑 cleanup', () => {
  const log = [];
  function Child({ id }) {
    React.useEffect(() => {
      log.push('mount-' + id);
      return () => log.push('unmount-' + id);
    }, []);
    return h('i', null, id);
  }
  function List({ items }) {
    return h('div', null, items.map((id) => h(Child, { key: id, id })));
  }
  const root = Reconciler.createRoot({});
  root.render(h(List, { items: ['a', 'b'] }));
  assert.deepEqual(log, ['mount-a', 'mount-b']);
  root.render(h(List, { items: ['b'] }));
  assert.deepEqual(log, ['mount-a', 'mount-b', 'unmount-a']);
  root.render(null);
  assert.deepEqual(log, ['mount-a', 'mount-b', 'unmount-a', 'unmount-b']);
  assert.deepEqual(root.hostTree.children, []);
});

test('卸载父组件时先清子组件再清父组件（后建先清）', () => {
  const log = [];
  function Child() {
    React.useEffect(() => () => log.push('child'), []);
    return null;
  }
  function Parent() {
    React.useEffect(() => () => log.push('parent'), []);
    return h(Child);
  }
  const root = Reconciler.createRoot({});
  root.render(h(Parent));
  root.render(null);
  assert.deepEqual(log, ['child', 'parent']);
});

test('嵌套函数组件的宿主树是全展开的', () => {
  function Inner() { return h('span', null, 'x'); }
  function Mid() { return h('div', null, h(Inner)); }
  const root = Reconciler.createRoot({});
  root.render(h(Mid));
  assert.equal(root.hostTree.type, 'div');
  assert.equal(root.hostTree.children[0].type, 'span');
  assert.equal(root.hostTree.children[0].children[0].props.value, 'x');
});

test('宿主元素嵌套宿主元素时父节点收到子节点数组', () => {
  const root = Reconciler.createRoot({});
  root.render(
    h('div', { id: 'root' },
      h('section', null, h('p', null, 'deep')),
      'tail')
  );
  assert.equal(root.hostTree.children.length, 2);
  assert.equal(root.hostTree.children[0].type, 'section');
  assert.equal(root.hostTree.children[1].type, '#text');
});

test('createPortal 降级成带 portal 标记的宿主节点', () => {
  const root = Reconciler.createRoot({});
  root.render([
    h('div', { key: 'in' }, h('span', null, 'in-tree')),
    ReactDOM.createPortal(h('div', { id: 'menu' }, h('b', null, 'popped')), 'overlay'),
  ]);
  // 顶层有两个宿主节点 -> 合成 #fragment
  assert.equal(root.hostTree.type, '#fragment');
  const portal = root.hostTree.children[1];
  assert.equal(portal.type, '#portal');
  assert.equal(portal.props.portal, true);
  assert.equal(portal.props.container, 'overlay');
  // serialize.cc 按 type 字符串判定，portal 必须自带 '#portal' 才不会退化成 #fragment。
  assert.equal(ReactDOM.createPortal('x', 'c').type, '#portal');
  assert.equal(portal.children[0].type, 'div');
  assert.equal(portal.children[0].children[0].children[0].props.value, 'popped');
});

test('flushSync 同步刷完并透传回调返回值', () => {
  let setN = null;
  function Counter() {
    const [n, update] = React.useState(0);
    setN = update;
    return h('div', null, String(n));
  }
  const root = Reconciler.createRoot({});
  root.render(h(Counter));
  setN(3);
  assert.equal(root.hostTree.children[0].props.value, '0', 'still pending before flush');
  const returned = ReactDOM.flushSync(() => {
    setN(4);
    return 'from-callback';
  });
  assert.equal(returned, 'from-callback');
  assert.equal(root.hostTree.children[0].props.value, '4');
});

test('多次 setState 在一次 flush 内合并', () => {
  let renders = 0;
  let setN = null;
  function Counter() {
    renders++;
    const [n, update] = React.useState(0);
    setN = update;
    return h('div', null, String(n));
  }
  const root = Reconciler.createRoot({});
  root.render(h(Counter));
  setN(1); setN(2); setN(3);
  assert.equal(renders, 1, 'scheduling is batched, nothing rendered yet');
  Reconciler.flushSync();
  assert.equal(renders, 2);
  assert.equal(root.hostTree.children[0].props.value, '3');
});

test('未 flush 的更新在微任务里自动跑完', async () => {
  let setN = null;
  function Counter() {
    const [n, update] = React.useState('a');
    setN = update;
    return h('div', null, String(n));
  }
  const root = Reconciler.createRoot({});
  root.render(h(Counter));
  setN('b');
  await Promise.resolve();
  await Promise.resolve();
  assert.equal(root.hostTree.children[0].props.value, 'b');
});

test('reconciler.render() 便捷入口返回 root', () => {
  const root = Reconciler.render(h('div', null, 'x'), {});
  assert.equal(root.hostTree.type, 'div');
});

test('useSyncExternalStore 订阅并在快照变化时重绘', () => {
  let value = 'v1';
  const listeners = new Set();
  const subscribe = (cb) => { listeners.add(cb); return () => listeners.delete(cb); };
  const getSnapshot = () => value;
  function Reader() {
    const snap = React.useSyncExternalStore(subscribe, getSnapshot);
    return h('div', null, snap);
  }
  const root = Reconciler.createRoot({});
  root.render(h(Reader));
  assert.equal(root.hostTree.children[0].props.value, 'v1');
  value = 'v2';
  for (const cb of listeners) cb();
  Reconciler.flushSync();
  assert.equal(root.hostTree.children[0].props.value, 'v2');
});

test('componentDidMount 在宿主树产出后执行', () => {
  let sawHost = null;
  class Probe extends React.Component {
    componentDidMount() { sawHost = hostRef(); }
    render() { return h('div', null, 'ready'); }
  }
  const root = Reconciler.createRoot({});
  function hostRef() { return root.hostTree; }
  root.render(h(Probe));
  assert.equal(sawHost.type, 'div');
  assert.equal(sawHost.children[0].props.value, 'ready');
});

test('root.toJSON 与 hostTree 一致（供宿主序列化）', () => {
  const root = Reconciler.createRoot({});
  root.render(h('div', { a: 1 }));
  assert.equal(JSON.stringify(root.toJSON()), JSON.stringify(root.hostTree));
});
test('setSyncUpdates(true)：没有 job 队列的宿主也能立刻拿到新树', () => {
  const previous = Reconciler.setSyncUpdates(true);
  try {
    let setN = null;
    function Counter() {
      const [n, update] = React.useState(0);
      setN = update;
      return h('div', null, String(n));
    }
    const root = Reconciler.createRoot({});
    root.render(h(Counter));
    setN(5);
    // 没有 flushSync、没有 await：同步模式下应该已经生效。
    assert.equal(root.hostTree.children[0].props.value, '5');
  } finally {
    Reconciler.setSyncUpdates(false);
    assert.equal(previous, false);
  }
});
