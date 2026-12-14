// SPDX-License-Identifier: Apache-2.0
// test/react.test.js —— createElement / hooks / memo / context / Children。
'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const { loadShims } = require('./_harness.js');

const { React, Reconciler } = loadShims();
const h = React.createElement;

/// 在同一个 root 上渲染，返回 root（便于连续 render 做更新）。
function mount(element) {
  const root = Reconciler.createRoot({ kind: 'test' });
  root.render(element);
  return root;
}

test('createElement 把 children 收进 props', () => {
  const el = h('div', { id: 'a' }, 'x', 'y');
  assert.equal(el.type, 'div');
  assert.deepEqual(el.props.children, ['x', 'y']);
  assert.equal(h('div', null, 'solo').props.children, 'solo');
  assert.equal('children' in h('div', null).props, false);
});

test('createElement 支持 config 里的 key/ref', () => {
  const ref = { current: null };
  const el = h('div', { key: 'k', ref, a: 1 });
  assert.equal(el.key, 'k');
  assert.equal(el.ref, ref);
  assert.equal('key' in el.props, false);
  assert.equal(el.props.a, 1);
});

test('createElement 应用 defaultProps', () => {
  function Comp() { return null; }
  Comp.defaultProps = { size: 4 };
  assert.equal(h(Comp, { size: undefined }).props.size, 4);
  assert.equal(h(Comp, { size: 9 }).props.size, 9);
});

test('cloneElement 复制并覆盖 props', () => {
  const base = h('div', { a: 1, b: 2 }, 'kid');
  const cloned = React.cloneElement(base, { b: 3 }, 'new-kid');
  assert.equal(base.props.b, 2);
  assert.equal(cloned.props.b, 3);
  assert.equal(cloned.props.a, 1);
  assert.equal(cloned.props.children, 'new-kid');
  assert.equal(cloned.type, 'div');
});

test('createRef 返回 {current:null}', () => {
  assert.deepEqual(React.createRef(), { current: null });
});

test('StrictMode 直接透传 children', () => {
  assert.equal(React.StrictMode({ children: 'passthrough' }), 'passthrough');
});

test('useState：初值 + 更新 + 函数式更新', () => {
  const seen = [];
  function Counter({ step }) {
    const [n, setN] = React.useState(1);
    seen.push(n);
    if (n < 3) setN(n + step);
    return h('div', null, String(n));
  }
  const root = Reconciler.createRoot({});
  root.render(h(Counter, { step: 1 }));
  Reconciler.flushSync();
  Reconciler.flushSync();
  assert.deepEqual(seen, [1, 2, 3]);

  let api = null;
  function Manual() {
    const pair = React.useState(10);
    api = pair[1];
    return h('div', null, String(pair[0]));
  }
  const root2 = Reconciler.createRoot({});
  root2.render(h(Manual));
  api(5);
  Reconciler.flushSync();
  assert.equal(root2.hostTree.children[0].props.value, '5');
  // 函数式更新基于上一次的值累积
  api((v) => v + 1);
  api((v) => v + 1);
  Reconciler.flushSync();
  assert.equal(root2.hostTree.children[0].props.value, '7');
});

test('useState：惰性初值只算一次', () => {
  let inits = 0;
  let api = null;
  function Comp() {
    const [v, setV] = React.useState(() => { inits++; return 42; });
    api = setV;
    return h('div', null, String(v));
  }
  const root = Reconciler.createRoot({});
  root.render(h(Comp));
  api(1);
  Reconciler.flushSync();
  api(2);
  Reconciler.flushSync();
  assert.equal(inits, 1, 'lazy initializer must run once');
});

test('useReducer：dispatch 走 reducer', () => {
  function reducer(state, action) {
    if (action.type === 'inc') return state + 1;
    if (action.type === 'add') return state + action.n;
    return state;
  }
  let dispatch = null;
  function Comp() {
    const pair = React.useReducer(reducer, 0);
    dispatch = pair[1];
    return h('div', null, String(pair[0]));
  }
  const root = Reconciler.createRoot({});
  root.render(h(Comp));
  dispatch({ type: 'inc' });
  dispatch({ type: 'add', n: 10 });
  Reconciler.flushSync();
  assert.equal(root.hostTree.children[0].props.value, '11');
});

test('useReducer：init 惰性初始化', () => {
  let inits = 0;
  function Comp() {
    const [v] = React.useReducer((s) => s, 5, (arg) => { inits++; return arg * 2; });
    return h('div', null, String(v));
  }
  mount(h(Comp));
  assert.equal(inits, 1);
});

test('useEffect：deps 变化才重跑，且 cleanup 先于下一次 create', () => {
  const log = [];
  function Comp({ value }) {
    React.useEffect(() => {
      log.push('create:' + value);
      return () => log.push('cleanup:' + value);
    }, [value]);
    return h('div', null, String(value));
  }
  const foo = () => h(Comp, { value: 1 });
  const root = Reconciler.createRoot({});
  root.render(foo());
  assert.deepEqual(log, ['create:1']);
  // 同 deps：不跑
  root.render(foo());
  assert.deepEqual(log, ['create:1'], 'same deps must not re-run');
  // deps 变：cleanup 旧的，再 create 新的
  root.render(h(Comp, { value: 2 }));
  assert.deepEqual(log, ['create:1', 'cleanup:1', 'create:2']);
});

test('useEffect：没有 deps 每次渲染都跑', () => {
  let runs = 0;
  function Comp({ n }) {
    React.useEffect(() => { runs++; });
    return h('div', null, String(n));
  }
  const root = Reconciler.createRoot({});
  root.render(h(Comp, { n: 1 }));
  root.render(h(Comp, { n: 2 }));
  assert.equal(runs, 2);
});

test('useLayoutEffect 在宿主提交后同步执行', () => {
  const order = [];
  function Comp() {
    React.useLayoutEffect(() => { order.push('layout'); }, []);
    return h('div', null, 'x');
  }
  mount(h(Comp));
  assert.deepEqual(order, ['layout']);
});

test('卸载时跑 cleanup', () => {
  const log = [];
  function Child() {
    React.useEffect(() => {
      log.push('mount');
      return () => log.push('unmount');
    }, []);
    return h('span', null, 'c');
  }
  function Parent({ show }) {
    return h('div', null, show ? h(Child, { key: 'c' }) : null);
  }
  const root = Reconciler.createRoot({});
  root.render(h(Parent, { show: true }));
  assert.deepEqual(log, ['mount']);
  root.render(h(Parent, { show: false }));
  assert.deepEqual(log, ['mount', 'unmount']);
});

test('useMemo 缓存与失效', () => {
  let computes = 0;
  function Comp({ a, b }) {
    const v = React.useMemo(() => { computes++; return a * 10; }, [a]);
    return h('div', null, String(v + b));
  }
  const root = Reconciler.createRoot({});
  root.render(h(Comp, { a: 1, b: 0 }));
  root.render(h(Comp, { a: 1, b: 1 }));
  assert.equal(computes, 1);
  root.render(h(Comp, { a: 2, b: 1 }));
  assert.equal(computes, 2);
});

test('useCallback 依赖不变时返回同一函数', () => {
  const fns = [];
  function Comp({ a }) {
    fns.push(React.useCallback(() => a, [a]));
    return null;
  }
  const root = Reconciler.createRoot({});
  root.render(h(Comp, { a: 1 }));
  root.render(h(Comp, { a: 1 }));
  root.render(h(Comp, { a: 2 }));
  assert.equal(fns[0], fns[1]);
  assert.notEqual(fns[1], fns[2]);
});

test('useRef 跨渲染保持同一对象', () => {
  const refs = [];
  let bump = null;
  function Comp() {
    const ref = React.useRef(0);
    refs.push(ref);
    const [, setN] = React.useState(0);
    bump = () => setN((n) => n + 1);
    return null;
  }
  const root = Reconciler.createRoot({});
  root.render(h(Comp));
  bump();
  Reconciler.flushSync();
  assert.equal(refs.length, 2);
  assert.equal(refs[0], refs[1]);
  assert.equal(refs[0].current, 0);
});

test('useId 稳定且不同组件不同', () => {
  const ids = [];
  function Comp() {
    ids.push(React.useId());
    return null;
  }
  const root = Reconciler.createRoot({});
  root.render(h('div', null, h(Comp), h(Comp)));
  const [a, b] = ids;
  assert.equal(typeof a, 'string');
  assert.notEqual(a, b);
});

test('useContext：嵌套 Provider 覆盖外层', () => {
  const Ctx = React.createContext('default');
  const seen = [];
  function Reader() {
    seen.push(React.useContext(Ctx));
    return null;
  }
  const root = Reconciler.createRoot({});
  root.render(
    h(Ctx.Provider, { value: 'outer' },
      h(Reader),
      h(Ctx.Provider, { value: 'inner' }, h(Reader)),
      h(Reader))
  );
  assert.deepEqual(seen, ['outer', 'inner', 'outer']);
});

test('useContext：没有 Provider 时用默认值', () => {
  const Ctx = React.createContext({ tag: 'dflt' });
  let got = null;
  function Reader() { got = React.useContext(Ctx); return null; }
  mount(h(Reader));
  assert.deepEqual(got, { tag: 'dflt' });
});

test('memo：浅比较命中时跳过重渲染', () => {
  let renders = 0;
  const Inner = React.memo(function Inner(props) { renders++; return h('div', null, props.label); });
  const root = Reconciler.createRoot({});
  root.render(h(Inner, { label: 'a' }));
  assert.equal(renders, 1);
  root.render(h(Inner, { label: 'a' }));
  assert.equal(renders, 1, 'equal props must skip render');
  root.render(h(Inner, { label: 'b' }));
  assert.equal(renders, 2);
});

test('memo：自定义 compare', () => {
  let renders = 0;
  const always = React.memo(function Inner(props) { renders++; return null; }, () => true);
  const root = Reconciler.createRoot({});
  root.render(h(always, { v: 1 }));
  root.render(h(always, { v: 2 }));
  assert.equal(renders, 1);
});

test('forwardRef 把 ref 传给渲染函数', () => {
  let received = null;
  const Fancy = React.forwardRef(function Fancy(props, ref) {
    received = ref;
    return h('div', { id: props.id });
  });
  const ref = { current: null };
  const root = Reconciler.createRoot({});
  root.render(h('div', null, h(Fancy, { id: 'x', ref }, 'kid')));
  assert.equal(received, ref);
  assert.equal(ref.current.type, 'div');
  assert.equal(root.hostTree.children[0].type, 'div');
});

test('forwardRef 卸载时把 ref.current 置空', () => {
  const Fancy = React.forwardRef(function Fancy(props, ref) { return h('i'); });
  const ref = { current: null };
  const root = Reconciler.createRoot({});
  root.render(h(Fancy, { ref }));
  assert.equal(ref.current.type, 'i');
  root.render(h('div', null));
  assert.equal(ref.current, null);
});

test('Children.map / toArray / count', () => {
  const kids = ['a', null, ['b', 'c'], false];
  assert.deepEqual(React.Children.toArray(kids), ['a', 'b', 'c']);
  assert.equal(React.Children.count(kids), 3);
  const mapped = React.Children.map(kids, (child, i) => child + ':' + i);
  assert.deepEqual(mapped, ['a:0', 'b:1', 'c:2']);
  assert.deepEqual(React.Children.toArray(null), []);
  assert.equal(React.Children.count(undefined), 0);
});

test('Children.only 只有一个元素时通过，否则抛错', () => {
  assert.equal(React.Children.only('solo'), 'solo');
  assert.throws(() => React.Children.only(['a', 'b']), /single React element/);
});

test('startTransition 立即执行回调', () => {
  let ran = 0;
  React.startTransition(() => { ran++; });
  assert.equal(ran, 1);

  let probe = null;
  function Probe() {
    probe = React.useTransition();
    return null;
  }
  mount(h(Probe));
  assert.equal(probe[0], false);
  probe[1](() => { ran++; });
  assert.equal(ran, 2);
});

test('useDeferredValue 直接返回当前值', () => {
  let seen = null;
  function Probe({ v }) { seen = React.useDeferredValue(v); return null; }
  mount(h(Probe, { v: 'x' }));
  assert.equal(seen, 'x');
});

test('类组件：setState 与生命周期', () => {
  const log = [];
  class Box extends React.Component {
    constructor(props) {
      super(props);
      this.state = { n: 0 };
    }
    componentDidMount() { log.push('didMount'); }
    componentDidUpdate() { log.push('didUpdate'); }
    componentWillUnmount() { log.push('willUnmount'); }
    render() {
      return h('div', null, String(this.state.n));
    }
  }
  const root = Reconciler.createRoot({});
  root.render(h(Box));
  assert.deepEqual(log, ['didMount']);
  assert.equal(root.hostTree.children[0].props.value, '0');
  const instance = root.fiber.children[0].instance;
  instance.setState((s) => ({ n: s.n + 3 }));
  Reconciler.flushSync();
  assert.equal(root.hostTree.children[0].props.value, '3');
  assert.deepEqual(log, ['didMount', 'didUpdate']);
  root.render(null);
  assert.deepEqual(log, ['didMount', 'didUpdate', 'willUnmount']);
});

test('PureComponent 浅比较命中跳过渲染', () => {
  let renders = 0;
  class Pure extends React.PureComponent {
    render() { renders++; return null; }
  }
  const root = Reconciler.createRoot({});
  root.render(h(Pure, { a: 1 }));
  root.render(h(Pure, { a: 1 }));
  assert.equal(renders, 1);
  root.render(h(Pure, { a: 2 }));
  assert.equal(renders, 2);
});

test('lazy 同步 factory 立即解析', () => {
  let loads = 0;
  const Lazy = React.lazy(() => {
    loads++;
    return { default: function Loaded() { return h('b', null, 'lazy'); } };
  });
  const root = Reconciler.createRoot({});
  root.render(h(React.Suspense, null, h(Lazy)));
  assert.equal(loads, 1);
  assert.equal(root.hostTree.type, 'b');
});

test('lazy 返回 Promise 时先渲染空，settle 后补上', async () => {
  let loads = 0;
  const Lazy = React.lazy(() => {
    loads++;
    return Promise.resolve({ default: function Loaded() { return h('b', null, 'lazy'); } });
  });
  const root = Reconciler.createRoot({});
  root.render(h('div', null, h(Lazy)));
  assert.equal(loads, 1);
  assert.equal(root.hostTree.children.length, 0);
  await Promise.resolve();
  await Promise.resolve();
  Reconciler.flushSync();
  assert.equal(root.hostTree.children[0].type, 'b');
});
test('memo(forwardRef(...)) 组合可用', () => {
  let renders = 0;
  const Fancy = React.memo(React.forwardRef(function Fancy(props, ref) {
    renders++;
    return h('div', { ref, id: props.id });
  }));
  const ref = { current: null };
  const root = Reconciler.createRoot({});
  root.render(h(Fancy, { id: 'a', ref }));
  assert.equal(renders, 1);
  assert.equal(ref.current.type, 'div');
  // 同 props（ref 相同、id 相同）：memo 命中，不再渲染
  root.render(h(Fancy, { id: 'a', ref }));
  assert.equal(renders, 1);
  root.render(h(Fancy, { id: 'b', ref }));
  assert.equal(renders, 2);
});

test('memo(memo(...)) 不会被内层吃掉', () => {
  let renders = 0;
  const Inner = React.memo(function Inner(props) { renders++; return h('i'); });
  const Outer = React.memo(Inner);
  const root = Reconciler.createRoot({});
  root.render(h(Outer, { a: 1 }));
  root.render(h(Outer, { a: 1 }));
  assert.equal(renders, 1);
  root.render(h(Outer, { a: 2 }));
  assert.equal(renders, 2);
});

test('memo(lazy(...)) 组合可用', () => {
  const Lazy = React.lazy(() => ({ default: function Loaded() { return h('u', null, 'l'); } }));
  const Wrapped = React.memo(Lazy);
  const root = Reconciler.createRoot({});
  root.render(h(Wrapped));
  assert.equal(root.hostTree.type, 'u');
});
test('memo 组件内部的 setState 仍然会重渲染', () => {
  let renders = 0;
  let bump = null;
  const Inner = React.memo(function Inner() {
    renders++;
    const pair = React.useState(0);
    bump = () => pair[1]((n) => n + 1);
    return h('div', null, String(pair[0]));
  });
  const root = Reconciler.createRoot({});
  root.render(h(Inner));
  assert.equal(renders, 1);
  bump();
  Reconciler.flushSync();
  assert.equal(renders, 2, 'memo must not block its own state update');
  assert.equal(root.hostTree.children[0].props.value, '1');
});

test('PureComponent 自身的 setState 不会被浅比较挡住', () => {
  let renders = 0;
  class Pure extends React.PureComponent {
    constructor(props) { super(props); this.state = { n: 0 }; }
    render() { renders++; return h('div', null, String(this.state.n)); }
  }
  const root = Reconciler.createRoot({});
  root.render(h(Pure));
  const instance = root.fiber.children[0].instance;
  instance.setState({ n: 4 });
  Reconciler.flushSync();
  assert.equal(root.hostTree.children[0].props.value, '4');
});
