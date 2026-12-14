// SPDX-License-Identifier: Apache-2.0
// test/cases.js —— Node 与 QuickJS 共用的语义用例集。
//
// 为什么单独一个文件：报告里要证明「两侧跑同一批用例、结果一致」。所以用例
// 不能写在 node:test 的测试体里（QuickJS 没有 node:test），必须是一段纯 JS：
//   runShimCases(api) -> [{name, ok, detail}]
// api = { React, JSX, Reconciler, ReactDOM }
//
// 约束：只用 ES2020 与 shim 自己提供的能力，**不碰** Node 专有 API，
// 也不依赖 setTimeout / 文件系统 / DOM。
(function (global) {
  'use strict';

  function runShimCases(api) {
    var React = api.React;
    var JSX = api.JSX;
    var Reconciler = api.Reconciler;
    var ReactDOM = api.ReactDOM;
    var h = React.createElement;
    var results = [];

    function check(name, fn) {
      try {
        var detail = fn();
        results.push({ name: name, ok: true, detail: detail === undefined ? '' : String(detail) });
      } catch (err) {
        results.push({
          name: name,
          ok: false,
          detail: (err && err.message ? err.message : String(err)),
        });
      }
    }

    function eq(actual, expected, what) {
      var a = JSON.stringify(actual);
      var b = JSON.stringify(expected);
      if (a !== b) throw new Error((what || 'value') + ': expected ' + b + ', got ' + a);
      return a;
    }

    function truthy(value, what) {
      if (!value) throw new Error((what || 'value') + ' is not truthy');
    }

    // ---------------------------------------------------------------- jsx
    check('jsx: element shape', function () {
      var el = JSX.jsx('div', { className: 'x' });
      eq(String(el.$$typeof), String(Symbol.for('react.element')), '$$typeof');
      eq(el.type, 'div', 'type');
      if (el.key !== null) throw new Error('key should be null');
      if (el.ref !== null) throw new Error('ref should be null');
      eq(el.props.className, 'x', 'props.className');
      if ('children' in el.props) throw new Error('children should be absent');
      return 'type=' + el.type;
    });

    check('jsx: props.children is used as-is', function () {
      var el = JSX.jsx('div', { children: 'hi' });
      eq(el.props.children, 'hi', 'children');
    });

    check('jsx: key moves out of props', function () {
      var el = JSX.jsx('li', { key: 'props-key', id: 1 }, 'arg-key');
      eq(el.key, 'arg-key', 'key');
      if ('key' in el.props) throw new Error('key leaked into props');
      eq(el.props.id, 1, 'props.id');
    });

    check('jsx: props.key used when no third argument', function () {
      var el = JSX.jsx('li', { key: 7 }, null);
      eq(el.key, '7', 'key');
    });

    check('jsxs: same element, array children', function () {
      var el = JSX.jsxs('ul', { children: ['a', 'b'] }, 'u');
      eq(el.props.children, ['a', 'b'], 'children');
      eq(el.key, 'u', 'key');
    });

    check('jsx: Fragment identity', function () {
      eq(String(JSX.Fragment), String(Symbol.for('react.fragment')), 'Fragment');
      eq(String(React.Fragment), String(Symbol.for('react.fragment')), 'React.Fragment');
    });

    check('jsx: does not render (component not called)', function () {
      var called = 0;
      function Comp() { called++; return null; }
      JSX.jsx(Comp, { x: 1 }, 'c');
      eq(called, 0, 'component calls');
    });

    // ------------------------------------------------------------ createElement
    check('createElement: children collected', function () {
      var el = h('div', { id: 'a' }, 'x', 'y');
      eq(el.props.children, ['x', 'y'], 'children');
      eq(h('div', null, 'solo').props.children, 'solo', 'single child');
    });

    check('React.isValidElement', function () {
      eq(React.isValidElement(JSX.jsx('div', null)), true, 'element');
      eq(React.isValidElement({ type: 'div' }), false, 'plain object');
    });

    check('React.cloneElement 覆盖 props 与 children', function () {
      var base = h('div', { a: 1, b: 2 }, 'kid');
      var cloned = React.cloneElement(base, { b: 3 }, 'new-kid');
      eq(base.props.b, 2, 'base untouched');
      eq(cloned.props.b, 3, 'cloned b');
      eq(cloned.props.children, 'new-kid', 'cloned children');
    });

    // ---------------------------------------------------------------- hooks
    check('useState: update', function () {
      var setN = null;
      function Counter() {
        var pair = React.useState(0);
        setN = pair[1];
        return h('div', { n: pair[0] });
      }
      var root = Reconciler.createRoot({});
      root.render(h(Counter));
      eq(root.hostTree.props.n, 0, 'initial');
      setN(7);
      Reconciler.flushSync();
      eq(root.hostTree.props.n, 7, 'after setState');
      return 'n=7';
    });

    check('useState: functional update accumulates', function () {
      var setN = null;
      function Counter() {
        var pair = React.useState(10);
        setN = pair[1];
        return h('div', { n: pair[0] });
      }
      var root = Reconciler.createRoot({});
      root.render(h(Counter));
      setN(function (v) { return v + 1; });
      setN(function (v) { return v + 1; });
      Reconciler.flushSync();
      eq(root.hostTree.props.n, 12, 'value');
      return 'n=12';
    });

    check('useReducer: dispatch through reducer', function () {
      var dispatch = null;
      function reducer(state, action) {
        if (action.type === 'inc') return state + 1;
        return state;
      }
      function Comp() {
        var pair = React.useReducer(reducer, 0);
        dispatch = pair[1];
        return h('div', { n: pair[0] });
      }
      var root = Reconciler.createRoot({});
      root.render(h(Comp));
      dispatch({ type: 'inc' });
      dispatch({ type: 'inc' });
      Reconciler.flushSync();
      eq(root.hostTree.props.n, 2, 'value');
    });

    check('useEffect: deps gate + cleanup before next create', function () {
      var log = [];
      function Comp(props) {
        React.useEffect(function () {
          log.push('create:' + props.value);
          return function () { log.push('cleanup:' + props.value); };
        }, [props.value]);
        return h('div', null, String(props.value));
      }
      var root = Reconciler.createRoot({});
      root.render(h(Comp, { value: 1 }));
      root.render(h(Comp, { value: 1 }));
      root.render(h(Comp, { value: 2 }));
      eq(log, ['create:1', 'cleanup:1', 'create:2'], 'effect log');
    });

    check('useEffect: cleanup runs on unmount', function () {
      var log = [];
      function Child() {
        React.useEffect(function () {
          return function () { log.push('unmount'); };
        }, []);
        return h('i');
      }
      var root = Reconciler.createRoot({});
      root.render(h('div', null, h(Child)));
      root.render(h('div', null));
      eq(log, ['unmount'], 'cleanup log');
    });

    check('useMemo: cached until deps change', function () {
      var computes = 0;
      function Comp(props) {
        var v = React.useMemo(function () { computes++; return props.a * 10; }, [props.a]);
        return h('div', { v: v });
      }
      var root = Reconciler.createRoot({});
      root.render(h(Comp, { a: 1 }));
      root.render(h(Comp, { a: 1 }));
      eq(computes, 1, 'computes after same deps');
      root.render(h(Comp, { a: 2 }));
      eq(computes, 2, 'computes after dep change');
    });

    check('useRef: same object across renders', function () {
      var refs = [];
      var bump = null;
      function Comp() {
        var ref = React.useRef(0);
        refs.push(ref);
        var pair = React.useState(0);
        bump = function () { pair[1](function (n) { return n + 1; }); };
        return null;
      }
      var root = Reconciler.createRoot({});
      root.render(h(Comp));
      bump();
      Reconciler.flushSync();
      eq(refs.length, 2, 'renders');
      if (refs[0] !== refs[1]) throw new Error('useRef object was recreated');
      eq(refs[0].current, 0, 'current');
    });

    check('useContext: nested provider override', function () {
      var Ctx = React.createContext('default');
      var seen = [];
      function Reader() {
        seen.push(React.useContext(Ctx));
        return null;
      }
      var root = Reconciler.createRoot({});
      root.render(h(Ctx.Provider, { value: 'outer' },
        h(Reader),
        h(Ctx.Provider, { value: 'inner' }, h(Reader)),
        h(Reader)));
      eq(seen, ['outer', 'inner', 'outer'], 'context values');
    });

    check('memo: shallow compare hit skips render', function () {
      var renders = 0;
      var Inner = React.memo(function Inner(props) { renders++; return h('div', null, props.label); });
      var root = Reconciler.createRoot({});
      root.render(h(Inner, { label: 'a' }));
      root.render(h(Inner, { label: 'a' }));
      eq(renders, 1, 'renders after equal props');
      root.render(h(Inner, { label: 'b' }));
      eq(renders, 2, 'renders after change');
    });

    check('forwardRef: ref receives host node', function () {
      var seen = null;
      var Fancy = React.forwardRef(function Fancy(props, ref) { seen = ref; return h('i'); });
      var ref = { current: null };
      var root = Reconciler.createRoot({});
      root.render(h(Fancy, { ref: ref }));
      if (seen !== ref) throw new Error('render function did not receive the ref');
      eq(ref.current.type, 'i', 'ref.current.type');
    });

    check('Children: map / toArray / count', function () {
      var kids = ['a', null, ['b', 'c'], false];
      eq(React.Children.toArray(kids), ['a', 'b', 'c'], 'toArray');
      eq(React.Children.count(kids), 3, 'count');
      eq(React.Children.map(kids, function (c, i) { return c + ':' + i; }), ['a:0', 'b:1', 'c:2'], 'map');
    });

    check('startTransition: runs immediately', function () {
      var ran = 0;
      React.startTransition(function () { ran++; });
      eq(ran, 1, 'ran');
    });

    // ---------------------------------------------------------- reconciler
    check('reconciler: host tree shape', function () {
      var root = Reconciler.createRoot({ kind: 'probe' });
      root.render(h('div', { className: 'box' }, h('span', null, 'hi'), h('br')));
      eq(root.hostTree, {
        type: 'div',
        props: { className: 'box' },
        children: [
          { type: 'span', props: {}, children: [{ type: '#text', props: { value: 'hi' }, children: [] }] },
          { type: 'br', props: {}, children: [] },
        ],
      }, 'hostTree');
    });

    check('reconciler: fragment produces no host node', function () {
      var root = Reconciler.createRoot({});
      root.render(h(React.Fragment, null, h('a'), h('b')));
      eq(root.hostTree.type, '#fragment', 'wrapper type');
      eq(root.hostTree.children.map(function (c) { return c.type; }), ['a', 'b'], 'children');
    });

    check('reconciler: key shift keeps component state', function () {
      function Item(props) {
        var pair = React.useState('state-' + props.id);
        return h('li', null, props.id + ':' + pair[0]);
      }
      function List(props) {
        return h('ul', null, props.order.map(function (id) { return h(Item, { key: id, id: id }); }));
      }
      var root = Reconciler.createRoot({});
      root.render(h(List, { order: ['a', 'b'] }));
      root.render(h(List, { order: ['b', 'a'] }));
      eq(root.hostTree.children.map(function (c) { return c.children[0].props.value; }),
        ['b:state-b', 'a:state-a'], 'values');
    });

    check('reconciler: type change remounts subtree', function () {
      function A() { return h('div', null, 'A'); }
      function B() { return h('div', null, 'B'); }
      var root = Reconciler.createRoot({});
      root.render(h(A));
      eq(root.hostTree.children[0].props.value, 'A', 'first');
      root.render(h(B));
      eq(root.hostTree.children[0].props.value, 'B', 'second');
    });

    check('reconciler: batching keeps one render per flush', function () {
      var renders = 0;
      var setN = null;
      function Counter() {
        renders++;
        var pair = React.useState(0);
        setN = pair[1];
        return h('div', null, String(pair[0]));
      }
      var root = Reconciler.createRoot({});
      root.render(h(Counter));
      setN(1); setN(2); setN(3);
      eq(renders, 1, 'renders before flush');
      Reconciler.flushSync();
      eq(renders, 2, 'renders after flush');
      eq(root.hostTree.children[0].props.value, '3', 'value');
    });

    check('react-dom: createPortal carries portal marker', function () {
      var root = Reconciler.createRoot({});
      root.render([
        h('div', { key: 'in' }, h('span', null, 'x')),
        ReactDOM.createPortal(h('div', { id: 'menu' }, h('b', null, 'popped')), 'overlay'),
      ]);
      var portal = root.hostTree.children[1];
      eq(portal.type, '#portal', 'type');
      eq(portal.props.portal, true, 'marker');
      eq(portal.props.container, 'overlay', 'container');
      return 'container=overlay';
    });

    check('react-dom: flushSync runs pending work', function () {
      var setN = null;
      function Counter() {
        var pair = React.useState(0);
        setN = pair[1];
        return h('div', null, String(pair[0]));
      }
      var root = Reconciler.createRoot({});
      root.render(h(Counter));
      var out = ReactDOM.flushSync(function () {
        setN(9);
        return 'ok';
      });
      eq(out, 'ok', 'callback return');
      eq(root.hostTree.children[0].props.value, '9', 'value after flush');
    });

    check('reconciler: component returning null yields empty fragment', function () {
      var setShow = null;
      function Maybe() {
        var pair = React.useState(true);
        setShow = pair[1];
        return pair[0] ? h('div', null, 'x') : null;
      }
      var root = Reconciler.createRoot({});
      root.render(h(Maybe));
      eq(root.hostTree.type, 'div', 'first');
      setShow(false);
      Reconciler.flushSync();
      eq(root.hostTree.type, '#fragment', 'empty');
      eq(root.hostTree.children.length, 0, 'children');
    });

    check('class component: setState + lifecycle order', function () {
      var log = [];
      function Box(props) { React.Component.call(this, props); this.state = { n: 0 }; }
      Box.prototype = Object.create(React.Component.prototype);
      Box.prototype.constructor = Box;
      Box.prototype.componentDidMount = function () { log.push('didMount'); };
      Box.prototype.componentDidUpdate = function () { log.push('didUpdate'); };
      Box.prototype.render = function () { return h('div', null, String(this.state.n)); };
      var root = Reconciler.createRoot({});
      root.render(h(Box));
      eq(log, ['didMount'], 'after mount');
      var instance = root.fiber.children[0].instance;
      instance.setState({ n: 5 });
      Reconciler.flushSync();
      eq(root.hostTree.children[0].props.value, '5', 'value');
      eq(log, ['didMount', 'didUpdate'], 'after update');
    });

    return results;
  }

  global.runShimCases = runShimCases;
  if (typeof module === 'object' && module !== null && module.exports) {
    module.exports = { runShimCases: runShimCases };
  }
})(typeof globalThis !== 'undefined' ? globalThis : this);