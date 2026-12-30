// SPDX-License-Identifier: Apache-2.0
// test/react-shim-lifecycle.test.js —— 审计 round2 #50-#58 的回归用例。
//
// 每一条都对应一个**已实测复现**过的缺陷：
//   #50 父组件重渲染后子组件 setState 失效（dispatch 绑在旧 fiber）
//   #51 componentDidUpdate 收到的是新 props/state
//   #52 shouldComponentUpdate 从不被调用
//   #53 lazy 解析后父重渲染把子组件卸载重挂（状态丢失）
//   #54 useReducer 永远用第一次渲染的 reducer 闭包
//   #55 getDerivedStateFromProps 只在挂载时调用
//   #56 类组件 render 抛错不被错误边界接住
//   #57 内核展开路径（__dshExpandComponent）里 componentDidUpdate 从不执行
//   #58 useSyncExternalStore 收内联箭头函数就每帧重订阅
'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const { loadShims } = require('./_harness.js');

const { React, Reconciler } = loadShims();
const h = React.createElement;

/// 每个用例都在同步 flush 模式下跑：断言点不用等微任务。
function withSync(fn) {
  const previous = Reconciler.setSyncUpdates(true);
  try { return fn(); } finally { Reconciler.setSyncUpdates(previous); }
}

/// 把宿主树压成便于断言的纯数据（去掉不可枚举的 DOM 形状方法）。
function textOf(node) {
  if (node === null || node === undefined) return '';
  if (node.type === '#text') return String(node.props.value);
  return (node.children || []).map(textOf).join('');
}

test('#50 父组件重渲染后，子组件 setState 仍然改到宿主树', () => {
  withSync(() => {
    let setN = null;
    let setT = null;
    function Child() {
      const [n, update] = React.useState(5);
      setN = update;
      return h('span', null, 'n=' + n);
    }
    function App() {
      const [t, update] = React.useState(0);
      setT = update;
      return h('div', null, h(Child), h('em', null, 't=' + t));
    }
    const root = Reconciler.createRoot({});
    root.render(h(App));
    // 父组件重渲染一次：子组件 fiber 被原地复用（同一对象），dispatch 必须仍然有效。
    setT(1);
    assert.equal(textOf(root.hostTree).includes('t=1'), true);
    setN(9);
    assert.equal(textOf(root.hostTree).includes('n=9'), true, '子组件 setState 之后宿主树要立刻带上 9');
    // 再叠一次：父重渲染 -> 子 setState -> 宿主树同步更新。
    setT(2);
    setN(11);
    assert.equal(textOf(root.hostTree).includes('n=11'), true);
    assert.equal(textOf(root.hostTree).includes('t=2'), true);
  });
});

test('#50 子组件 fiber 在父更新间保持同一个对象（不再新建 candidate）', () => {
  withSync(() => {
    const ids = [];
    function Child() {
      const ref = React.useRef(null);
      ids.push(ref);
      return h('i');
    }
    function App() { return h('div', null, h(Child)); }
    const root = Reconciler.createRoot({});
    root.render(h(App));
    const before = root.fiber.children[0].children[0];
    root.render(h(App));
    const after = root.fiber.children[0].children[0];
    assert.equal(before, after, '复用必须是同一个 fiber 对象');
    assert.equal(ids.length >= 2, true);
    assert.equal(ids[0], ids[1], 'hooks 槽（useRef 对象）跨渲染稳定');
  });
});

test('#51 componentDidUpdate 收到上一轮的 props 与 state', () => {
  withSync(() => {
    const calls = [];
    class Probe extends React.Component {
      constructor(props) { super(props); this.state = { c: 0 }; }
      componentDidUpdate(prevProps, prevState) {
        calls.push({ prevV: prevProps.v, prevC: prevState.c, nowV: this.props.v, nowC: this.state.c });
      }
      render() { return h('div', null, String(this.props.v)); }
    }
    const root = Reconciler.createRoot({});
    root.render(h(Probe, { v: 1 }));
    root.render(h(Probe, { v: 2 }));
    assert.equal(calls.length, 1);
    assert.deepEqual(calls[0], { prevV: 1, prevC: 0, nowV: 2, nowC: 0 });
    // 自身 setState 的路径同样要给出上一轮值。
    root.fiber.children[0].instance.setState({ c: 7 });
    assert.equal(calls.length, 2);
    assert.equal(calls[1].prevV, 2);
    assert.equal(calls[1].prevC, 0);
    assert.equal(calls[1].nowC, 7);
  });
});

test('#52 shouldComponentUpdate 返回 false 时跳过 render', () => {
  withSync(() => {
    let renders = 0;
    let sCUCalls = 0;
    class Guarded extends React.Component {
      shouldComponentUpdate(nextProps) {
        sCUCalls++;
        return nextProps.v !== this.props.v;
      }
      render() { renders++; return h('div', null, String(this.props.v)); }
    }
    const root = Reconciler.createRoot({});
    root.render(h(Guarded, { v: 1 }));
    root.render(h(Guarded, { v: 1 }));  // props 相同 -> sCU 返回 false
    root.render(h(Guarded, { v: 1 }));
    assert.equal(renders, 1, 'sCU 拒绝更新时 render 不应重跑');
    assert.equal(sCUCalls, 2, 'sCU 每次父更新都要被调用');
    root.render(h(Guarded, { v: 2 }));
    assert.equal(renders, 2);
    assert.equal(textOf(root.hostTree), '2');
  });
});

test('#53 lazy 解析后父组件重渲染不会重挂（状态保留、fiber 不变）', () => {
  withSync(() => {
    let setN = null;
    function Inner() {
      const [n, update] = React.useState('keep');
      setN = update;
      return h('i', null, n);
    }
    const LazyInner = React.lazy(() => ({ default: Inner }));
    function App() { return h('div', null, h(LazyInner)); }
    const root = Reconciler.createRoot({});
    root.render(h(App));
    assert.equal(textOf(root.hostTree), 'keep', 'lazy 组件这次真的渲染了（不是占位空树）');
    const fiberBefore = root.fiber.children[0].children[0];
    setN('changed');
    assert.equal(textOf(root.hostTree), 'changed');
    root.render(h(App));  // 父组件重渲染：lazy 身份键必须和已解析类型一致
    const fiberAfter = root.fiber.children[0].children[0];
    assert.equal(fiberBefore, fiberAfter, 'lazy 子组件 fiber 不应被重建');
    assert.equal(textOf(root.hostTree), 'changed', '状态不能在父更新时被清空');
  });
});

test('#53 memo / forwardRef / Provider / Consumer 元素能被识别（$$typeof 不是 $typeof）', () => {
  withSync(() => {
    let memoRenders = 0;
    const Inner = function Inner() { memoRenders++; return h('b', null, 'm'); };
    const MemoInner = React.memo(Inner);
    const Fwd = React.forwardRef(function Fwd(props, ref) {
      return h('u', { ref }, 'f');
    });
    const Ctx = React.createContext('default');
    function ProviderProbe() {
      const value = React.useContext(Ctx);
      return h('p', null, value);
    }
    const root = Reconciler.createRoot({});
    root.render(h('div', null,
      h(MemoInner),
      h(Fwd),
      h(Ctx.Provider, { value: 'given' },
        h(Ctx.Consumer, null, (v) => h('span', null, v)),
        h(ProviderProbe))));
    const text = textOf(root.hostTree);
    assert.equal(text.includes('m'), true, 'memo 组件应正常渲染');
    assert.equal(text.includes('f'), true, 'forwardRef 组件应正常渲染');
    assert.equal(text.includes('given'), true, 'Provider/Consumer 应拿到注入值');
    assert.equal(memoRenders, 1);
    // memo 命中浅比较：props 不变不重跑
    root.render(h('div', null, h(MemoInner), h(Fwd), h(Ctx.Provider, { value: 'given' },
      h(Ctx.Consumer, null, (v) => h('span', null, v)), h(ProviderProbe))));
    assert.equal(memoRenders, 1, 'props 没变的 memo 组件不应重跑');
  });
});

test('#54 useReducer 每次渲染都用最新的 reducer', () => {
  withSync(() => {
    let mult = 1;
    let dispatch = null;
    function Counter() {
      const [n, d] = React.useReducer((state, action) => state + action * mult, 0);
      dispatch = d;
      return h('div', null, String(n));
    }
    const root = Reconciler.createRoot({});
    root.render(h(Counter));
    mult = 10;  // reducer 闭包捕获的外部变量变了
    dispatch(1);
    assert.equal(textOf(root.hostTree), '10', 'dispatch 要按最新 reducer 计算');
    mult = 100;
    dispatch(1);
    assert.equal(textOf(root.hostTree), '110');
  });
});

test('#55 getDerivedStateFromProps 在更新时也会被调用', () => {
  withSync(() => {
    const seen = [];
    class Doubler extends React.Component {
      static getDerivedStateFromProps(props) { return { doubled: props.v * 2 }; }
      render() {
        seen.push(this.state.doubled);
        return h('div', null, String(this.state.doubled));
      }
    }
    const root = Reconciler.createRoot({});
    root.render(h(Doubler, { v: 1 }));
    assert.equal(textOf(root.hostTree), '2');
    root.render(h(Doubler, { v: 5 }));
    assert.equal(textOf(root.hostTree), '10', '更新时必须重新派生 state');
    assert.deepEqual(seen, [2, 10]);
  });
});

test('#56 类子组件 render 抛错时由错误边界接管（不再整树失败）', () => {
  withSync(() => {
    class Exploding extends React.Component {
      render() { throw new Error('boom'); }
    }
    const caught = [];
    class Boundary extends React.Component {
      constructor(props) { super(props); this.state = { failed: false }; }
      static getDerivedStateFromError(error) { caught.push(error.message); return { failed: true }; }
      render() {
        return h('div', null, this.state.failed ? 'boundary-ok' : h(Exploding));
      }
    }
    const root = Reconciler.createRoot({});
    // 关键：抛错不能冒到宿主，root.render 必须正常返回
    assert.doesNotThrow(() => root.render(h(Boundary)));
    assert.deepEqual(caught, ['boom']);
    assert.equal(textOf(root.hostTree), 'boundary-ok');
  });
});

test('#56 没有错误边界时仍然把类组件抛错冒出去（不吞异常）', () => {
  withSync(() => {
    class Exploding extends React.Component {
      render() { throw new Error('nobody-catches-me'); }
    }
    const root = Reconciler.createRoot({});
    assert.throws(() => root.render(h(Exploding)), /nobody-catches-me/);
  });
});

test('#57 内核展开路径的类组件会跑 componentDidUpdate', () => {
  withSync(() => {
    const lifecycle = [];
    class Expandable extends React.Component {
      componentDidMount() { lifecycle.push('mount'); }
      componentDidUpdate(prevProps) {
        lifecycle.push('update:' + prevProps.v + '->' + this.props.v);
      }
      render() { return h('div', null, String(this.props.v)); }
    }
    Reconciler.expandBegin('probe|Expandable', 'probe');
    Reconciler.expandComponent(Expandable, { v: 1 }, '0', '');
    Reconciler.expandEnd();
    Reconciler.expandBegin('probe|Expandable', 'probe');
    Reconciler.expandComponent(Expandable, { v: 2 }, '0', '');
    Reconciler.expandEnd();
    assert.deepEqual(lifecycle, ['mount', 'update:1->2']);
  });
});

test('#57 展开路径的 shouldComponentUpdate 同样生效', () => {
  withSync(() => {
    let renders = 0;
    class GuardedExpand extends React.Component {
      shouldComponentUpdate() { return false; }
      render() { renders++; return h('div', null, String(this.props.v)); }
    }
    Reconciler.expandBegin('probe|GuardedExpand', 'probe');
    Reconciler.expandComponent(GuardedExpand, { v: 1 }, '0', '');
    Reconciler.expandEnd();
    Reconciler.expandBegin('probe|GuardedExpand', 'probe');
    Reconciler.expandComponent(GuardedExpand, { v: 2 }, '0', '');
    Reconciler.expandEnd();
    assert.equal(renders, 1, 'sCU=false 时展开路径也不应重跑 render');
  });
});

test('#58 useSyncExternalStore 收内联函数不会每帧重订阅', () => {
  withSync(() => {
    let value = 'v1';
    const subscribes = [];
    const unsubscribes = [];
    function Reader() {
      const snap = React.useSyncExternalStore(
        (onChange) => {
          // 每次渲染都是新的内联箭头函数（插件最常见的写法）
          subscribes.push(onChange);
          return () => unsubscribes.push(onChange);
        },
        () => value);
      return h('div', null, snap);
    }
    const root = Reconciler.createRoot({});
    root.render(h(Reader));
    assert.equal(subscribes.length, 1);
    // 父/自身连续重渲染，deps 恒为 []：订阅次数不再增长。
    root.render(h(Reader));
    root.render(h(Reader));
    assert.equal(subscribes.length, 1, '内联 subscribe 不应触发重订阅');
    assert.equal(unsubscribes.length, 0, '也不应反复 cleanup');
    // 快照真的变了才重绘
    value = 'v2';
    subscribes[0]();
    assert.equal(textOf(root.hostTree), 'v2');
  });
});

test('#58 快照不是对象恒等稳定时（返回新对象），只在值变化时重绘', () => {
  withSync(() => {
    let version = 1;
    let renders = 0;
    const listeners = [];
    // 每次 getSnapshot 都返回新对象：deps 若放 getSnapshot 会无限重订阅。
    const snapshot = () => ({ version });
    function Reader() {
      renders++;
      const snap = React.useSyncExternalStore(
        (cb) => { listeners.push(cb); return () => {}; },
        snapshot);
      return h('div', null, String(snap.version));
    }
    const root = Reconciler.createRoot({});
    root.render(h(Reader));
    assert.equal(listeners.length, 1);
    root.render(h(Reader));
    assert.equal(listeners.length, 1, '新对象快照不应导致重订阅');
    assert.equal(renders >= 2, true);
  });
});
