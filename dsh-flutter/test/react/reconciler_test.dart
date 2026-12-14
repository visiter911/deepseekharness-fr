import 'package:flutter_test/flutter_test.dart';

import 'package:dsh_flutter/react/element.dart';
import 'package:dsh_flutter/react/hooks.dart';
import 'package:dsh_flutter/react/reconciler.dart';

/// 列表测试用：从 list 组件里拿到的 setter（每次渲染刷新）。
late SetState<List<String>> setItems;

/// 列表测试用：当前所有 item 实例的 setState。
final List<SetState<int>> itemSetters = <SetState<int>>[];

class Theme {
  const Theme(this.name);

  final String name;
}

const Theme themeA = Theme('a');
const Theme themeB = Theme('b');
const ReactContext<Theme> themeContext = ReactContext<Theme>('theme');

/// 收集输出树里所有文本。
List<String> collectText(ReactElement element) {
  final List<String> out = <String>[];
  void walk(ReactElement node) {
    if (node.isText) {
      out.add(node.text);
      return;
    }
    for (final ReactElement child in node.children) {
      walk(child);
    }
  }

  walk(element);
  return out;
}

void immediateRunner(List<void Function()> effects) {
  for (final void Function() effect in effects) {
    effect();
  }
}

/// 可配置的测试组件库 + 观测点。
class Fixture {
  Fixture();

  final Map<String, int> renders = <String, int>{};
  final List<String> effects = <String>[];
  final List<String> cleanups = <String>[];
  final List<String> scheduled = <String>[];
  final Map<String, ReactElement Function(ComponentHandle)> builders =
      <String, ReactElement Function(ComponentHandle)>{};

  late ReactRuntime runtime;

  ReactElement build(ComponentHandle handle) {
    renders[handle.ref] = (renders[handle.ref] ?? 0) + 1;
    final ReactElement Function(ComponentHandle)? builder = builders[handle.ref];
    if (builder == null) {
      throw StateError('未注册组件 ${handle.ref}');
    }
    return builder(handle);
  }

  ReactRuntime create({EffectRunner? effectRunner}) {
    runtime = ReactRuntime(
      componentResolver: build,
      effectRunner: effectRunner ?? immediateRunner,
      onSchedule: () => scheduled.add('schedule'),
    );
    return runtime;
  }

  int renderCount(String ref) => renders[ref] ?? 0;
}

void main() {
  group('mount / 输出树', () {
    test('挂载内置标签树并拍平 Fragment / Provider', () {
      final Fixture f = Fixture();
      f.builders['comp:root'] = (ComponentHandle h) => ReactElement(
            type: 'div',
            props: <String, dynamic>{'className': 'app shell'},
            children: <ReactElement>[
              ReactElement.fragment(children: <ReactElement>[
                ReactElement.text('hello'),
                ReactElement(type: 'span', props: <String, dynamic>{'id': 's'}),
              ]),
            ],
          );
      final ReactRuntime rt = f.create();
      final ReactElement tree = rt.mount(ReactElement(type: 'comp:root'));

      expect(tree.type, 'div');
      expect(tree.classNames, <String>['app', 'shell']);
      expect(collectText(tree), <String>['hello']);
      expect(tree.children.length, 2);
      expect(tree.children[1].type, 'span');
    });

    test('组件树与元素树对应，每个组件实例一个 HookHost', () {
      final Fixture f = Fixture();
      f.builders['comp:root'] = (ComponentHandle h) => ReactElement(
            type: 'div',
            children: <ReactElement>[ReactElement(type: 'comp:child')],
          );
      f.builders['comp:child'] = (ComponentHandle h) => ReactElement(type: 'span');
      final ReactRuntime rt = f.create();
      rt.mount(ReactElement(type: 'comp:root'));

      final ReactInstance root = rt.rootInstance!;
      expect(root.isComponent, isTrue);
      expect(root.hooks, isNotNull);
      expect(root.children.length, 1);
      expect(root.children.single.element.type, 'comp:child');
      expect(root.children.single.hooks, isNotNull);
      expect(identical(root.children.single.parent, root), isTrue);
    });

    test('重复 mount 抛 StateError', () {
      final Fixture f = Fixture();
      final ReactRuntime rt = f.create();
      rt.mount(ReactElement(type: 'div'));
      expect(() => rt.mount(ReactElement(type: 'div')), throwsStateError);
    });
  });

  group('生命周期', () {
    test('挂载后执行 useEffect 一次', () {
      final Fixture f = Fixture();
      int runs = 0;
      f.builders['comp:a'] = (ComponentHandle h) {
        useEffect(() {
          runs++;
          f.effects.add('mount');
        }, const <Object?>[]);
        return ReactElement(type: 'span');
      };
      final ReactRuntime rt = f.create();
      rt.mount(ReactElement(type: 'comp:a'));
      expect(runs, 1);
      expect(f.effects, <String>['mount']);
    });

    test('卸载整棵树时执行所有 cleanup', () {
      final Fixture f = Fixture();
      f.builders['comp:root'] = (ComponentHandle h) => ReactElement(
            type: 'div',
            children: <ReactElement>[
              ReactElement(type: 'comp:a'),
              ReactElement(type: 'comp:b'),
            ],
          );
      f.builders['comp:a'] = (ComponentHandle h) {
        useEffect(() => () => f.cleanups.add('a'), const <Object?>[]);
        return ReactElement(type: 'span');
      };
      f.builders['comp:b'] = (ComponentHandle h) {
        useEffect(() => () => f.cleanups.add('b'), const <Object?>[]);
        return ReactElement(type: 'i');
      };
      final ReactRuntime rt = f.create();
      rt.mount(ReactElement(type: 'comp:root'));
      expect(f.cleanups, isEmpty);

      rt.unmount();
      expect(f.cleanups.length, 2);
      expect(f.cleanups.toSet(), <String>{'a', 'b'});
      expect(rt.isMounted, isFalse);
    });

    test('被移除的子树执行 unmount cleanup', () {
      final Fixture f = Fixture();
      late SetState<bool> hide;
      f.builders['comp:root'] = (ComponentHandle h) {
        final (bool, SetState<bool>) state = useState<bool>(false);
        hide = state.$2;
        return ReactElement(
          type: 'div',
          children: <ReactElement>[
            if (!state.$1) ReactElement(type: 'comp:child'),
          ],
        );
      };
      f.builders['comp:child'] = (ComponentHandle h) {
        useEffect(() => () => f.cleanups.add('child'), const <Object?>[]);
        return ReactElement.text('child');
      };
      final ReactRuntime rt = f.create();
      rt.mount(ReactElement(type: 'comp:root'));
      expect(f.cleanups, isEmpty);

      hide(true);
      final ReactElement tree = rt.rebuild();
      expect(f.cleanups, <String>['child']);
      expect(tree.children, isEmpty);
    });
  });

  group('setState 与子树重绘', () {
    test('setState 只重绘该组件，父组件不动', () {
      final Fixture f = Fixture();
      late SetState<int> bumpChild;
      f.builders['comp:parent'] = (ComponentHandle h) => ReactElement(
            type: 'div',
            children: <ReactElement>[ReactElement(type: 'comp:child')],
          );
      f.builders['comp:child'] = (ComponentHandle h) {
        final (int, SetState<int>) state = useState<int>(0);
        bumpChild = state.$2;
        final int value = state.$1;
        return ReactElement.text('${value}');
      };

      final ReactRuntime rt = f.create();
      rt.mount(ReactElement(type: 'comp:parent'));
      expect(f.renderCount('comp:parent'), 1);
      expect(f.renderCount('comp:child'), 1);

      bumpChild(5);
      final ReactElement tree = rt.rebuild();

      expect(collectText(tree), <String>['5']);
      expect(f.renderCount('comp:parent'), 1, reason: '父组件不应重绘');
      expect(f.renderCount('comp:child'), 2);
    });

    test('父组件重渲染会带上子树', () {
      final Fixture f = Fixture();
      late SetState<int> bumpParent;
      f.builders['comp:parent'] = (ComponentHandle h) {
        final (int, SetState<int>) state = useState<int>(0);
        bumpParent = state.$2;
        return ReactElement(
          type: 'div',
          children: <ReactElement>[
            ReactElement(
              type: 'comp:child',
              props: <String, dynamic>{'n': state.$1},
            ),
          ],
        );
      };
      f.builders['comp:child'] = (ComponentHandle h) {
        final String n = '${h.props['n']}';
        return ReactElement.text(n);
      };
      final ReactRuntime rt = f.create();
      rt.mount(ReactElement(type: 'comp:parent'));
      expect(f.renderCount('comp:child'), 1);

      bumpParent(1);
      final ReactElement tree = rt.rebuild();
      expect(collectText(tree), <String>['1']);
      expect(f.renderCount('comp:child'), 2);
    });

    test('rebuild 返回新树，旧树不被就地修改', () {
      final Fixture f = Fixture();
      late SetState<int> bump;
      f.builders['comp:c'] = (ComponentHandle h) {
        final (int, SetState<int>) state = useState<int>(0);
        bump = state.$2;
        final int value = state.$1;
        return ReactElement.text('${value}');
      };
      final ReactRuntime rt = f.create();
      final ReactElement first = rt.mount(ReactElement(type: 'comp:c'));
      expect(collectText(first), <String>['0']);

      bump(1);
      final ReactElement second = rt.rebuild();
      expect(collectText(second), <String>['1']);
      expect(collectText(rt.build()), <String>['1']);
      expect(collectText(first), <String>['0']);
      expect(identical(first, second), isFalse);
    });
  });

  group('批量更新', () {
    test('一次 batch 内多次 setState 只调度一次', () {
      final Fixture f = Fixture();
      late SetState<int> a;
      late SetState<int> b;
      f.builders['comp:c'] = (ComponentHandle h) {
        final (int, SetState<int>) s1 = useState<int>(0);
        final (int, SetState<int>) s2 = useState<int>(0);
        a = s1.$2;
        b = s2.$2;
        final int v1 = s1.$1;
        final int v2 = s2.$1;
        return ReactElement.text('${v1}-${v2}');
      };
      final ReactRuntime rt = f.create();
      rt.mount(ReactElement(type: 'comp:c'));
      expect(f.scheduled.length, 0);

      rt.batch(() {
        a(1);
        b(2);
        a(3);
      });
      expect(f.scheduled.length, 1, reason: 'batch 内多次 setState 只通知一次');

      expect(collectText(rt.rebuild()), <String>['3-2']);
    });

    test('未 batch 时同一帧内也只调度一次（直到 rebuild）', () {
      final Fixture f = Fixture();
      late SetState<int> a;
      f.builders['comp:c'] = (ComponentHandle h) {
        final (int, SetState<int>) s = useState<int>(0);
        a = s.$2;
        final int value = s.$1;
        return ReactElement.text('${value}');
      };
      final ReactRuntime rt = f.create();
      rt.mount(ReactElement(type: 'comp:c'));

      a(1);
      a(2);
      a(3);
      expect(f.scheduled.length, 1);
      expect(collectText(rt.rebuild()), <String>['3']);

      a(4);
      expect(f.scheduled.length, 2, reason: 'rebuild 之后重新可以调度');
    });

    test('scheduleRender 可显式调用，重复调用被合并', () {
      final Fixture f = Fixture();
      final ReactRuntime rt = f.create();
      rt.mount(ReactElement(type: 'div'));
      rt.scheduleRender();
      rt.scheduleRender();
      expect(f.scheduled.length, 1);
      expect(rt.hasPendingWork, isTrue);
      rt.rebuild();
      expect(rt.hasPendingWork, isFalse);
    });
  });

  group('同级 diff', () {
    test('有 key：state 跟着 key 走', () {
      final Fixture f = Fixture();
      f.builders['comp:list'] = (ComponentHandle h) {
        final (List<String>, SetState<List<String>>) state =
            useState<List<String>>(<String>['a', 'b']);
        setItems = state.$2;
        itemSetters.clear();
        return ReactElement(
          type: 'div',
          children: <ReactElement>[
            for (final String item in state.$1)
              ReactElement(
                type: 'comp:item',
                key: item,
                props: <String, dynamic>{'label': item},
              ),
          ],
        );
      };
      f.builders['comp:item'] = (ComponentHandle h) {
        final (int, SetState<int>) state = useState<int>(0);
        itemSetters.add(state.$2);
        final String label = h.props['label'] as String;
        final int value = state.$1;
        return ReactElement.text('${label}:${value}');
      };
      final ReactRuntime rt = f.create();
      rt.mount(ReactElement(type: 'comp:list'));
      expect(collectText(rt.build()), <String>['a:0', 'b:0']);

      itemSetters[1](1);
      rt.rebuild();
      expect(collectText(rt.build()), <String>['a:0', 'b:1']);
      // 挂载 2 次（a、b）+ 只有 b 的 setState 触发 1 次 = 3。
      // 原断言写 4，是按「父组件更新时子组件也重绘」估的；
      // 精确 reconciler 在 setState 只重绘该实例，所以是 3。
      expect(f.renderCount('comp:item'), 3);

      setItems(<String>['b', 'a']);
      final ReactElement tree = rt.rebuild();
      expect(collectText(tree), <String>['b:1', 'a:0'],
          reason: '有 key 时 b 的 state 跟着 key 移动到新位置');
      expect(f.renderCount('comp:item'), 5,
          reason: '两个 item 各再渲染一次（3 + 2），没有重建');
    });

    test('无 key：按 index + type 匹配', () {
      final Fixture f = Fixture();
      f.builders['comp:list'] = (ComponentHandle h) {
        final (List<String>, SetState<List<String>>) state =
            useState<List<String>>(<String>['a', 'b']);
        setItems = state.$2;
        itemSetters.clear();
        return ReactElement(
          type: 'div',
          children: <ReactElement>[
            for (final String item in state.$1)
              ReactElement(
                type: 'comp:item',
                props: <String, dynamic>{'label': item},
              ),
          ],
        );
      };
      f.builders['comp:item'] = (ComponentHandle h) {
        final (int, SetState<int>) state = useState<int>(0);
        itemSetters.add(state.$2);
        final String label = h.props['label'] as String;
        final int value = state.$1;
        return ReactElement.text('${label}:${value}');
      };
      final ReactRuntime rt = f.create();
      rt.mount(ReactElement(type: 'comp:list'));
      expect(collectText(rt.build()), <String>['a:0', 'b:0']);

      itemSetters[1](1);
      rt.rebuild();

      setItems(<String>['b', 'a']);
      final ReactElement tree = rt.rebuild();
      expect(collectText(tree), <String>['b:0', 'a:1'],
          reason: '无 key 时 state 留在索引位置，不跟着内容走');
    });

    test('key 相同但 type 变了：旧实例卸载、新实例重建', () {
      final Fixture f = Fixture();
      late SetState<bool> toggle;
      f.builders['comp:root'] = (ComponentHandle h) {
        final (bool, SetState<bool>) state = useState<bool>(false);
        toggle = state.$2;
        return ReactElement(
          type: 'div',
          children: <ReactElement>[
            if (state.$1)
              ReactElement(type: 'comp:b', key: 'x')
            else
              ReactElement(type: 'comp:a', key: 'x'),
          ],
        );
      };
      f.builders['comp:a'] = (ComponentHandle h) {
        useEffect(() => () => f.cleanups.add('a'), const <Object?>[]);
        return ReactElement.text('a');
      };
      f.builders['comp:b'] = (ComponentHandle h) {
        useEffect(() => () => f.cleanups.add('b'), const <Object?>[]);
        return ReactElement.text('b');
      };
      final ReactRuntime rt = f.create();
      rt.mount(ReactElement(type: 'comp:root'));
      expect(collectText(rt.build()), <String>['a']);

      toggle(true);
      final ReactElement tree = rt.rebuild();
      expect(collectText(tree), <String>['b']);
      expect(f.cleanups, <String>['a']);
    });

    test('列表缩短时卸载多余实例并跑 cleanup', () {
      final Fixture f = Fixture();
      late SetState<List<String>> localSetItems;
      f.builders['comp:list'] = (ComponentHandle h) {
        final (List<String>, SetState<List<String>>) state =
            useState<List<String>>(<String>['a', 'b', 'c']);
        localSetItems = state.$2;
        return ReactElement(
          type: 'div',
          children: <ReactElement>[
            for (final String item in state.$1)
              ReactElement(
                type: 'comp:item',
                key: item,
                props: <String, dynamic>{'label': item},
              ),
          ],
        );
      };
      f.builders['comp:item'] = (ComponentHandle h) {
        final String label = h.props['label'] as String;
        useEffect(() => () => f.cleanups.add(label), const <Object?>[]);
        return ReactElement.text(label);
      };
      final ReactRuntime rt = f.create();
      rt.mount(ReactElement(type: 'comp:list'));
      expect(collectText(rt.build()), <String>['a', 'b', 'c']);

      localSetItems(<String>['a']);
      final ReactElement tree = rt.rebuild();
      expect(collectText(tree), <String>['a']);
      expect(f.cleanups.toSet(), <String>{'b', 'c'});
    });
  });

  group('Context', () {
    test('Provider 向下传递，内层覆盖外层', () {
      final Fixture f = Fixture();
      f.builders['comp:root'] = (ComponentHandle h) => ReactElement(
            type: 'div',
            children: <ReactElement>[
              ReactElement.provider(
                context: themeContext,
                value: themeA,
                children: <ReactElement>[
                  ReactElement(
                    type: 'comp:reader',
                    props: <String, dynamic>{'tag': 'outer'},
                  ),
                  ReactElement.provider(
                    context: themeContext,
                    value: themeB,
                    children: <ReactElement>[
                      ReactElement(
                        type: 'comp:reader',
                        props: <String, dynamic>{'tag': 'inner'},
                      ),
                    ],
                  ),
                ],
              ),
            ],
          );
      f.builders['comp:reader'] = (ComponentHandle h) {
        final Theme? theme = useContext<Theme>(themeContext);
        final String tag = h.props['tag'] as String;
        final String name = theme?.name ?? 'none';
        return ReactElement.text('${tag}=${name}');
      };
      final ReactRuntime rt = f.create();
      final ReactElement tree = rt.mount(ReactElement(type: 'comp:root'));
      expect(collectText(tree), <String>['outer=a', 'inner=b']);
    });

    test('没有 Provider 时拿 default 值', () {
      final Fixture f = Fixture();
      const ReactContext<Theme> withDefault =
          ReactContext<Theme>('with-default', defaultValue: Theme('dflt'));
      f.builders['comp:reader'] = (ComponentHandle h) {
        final Theme? theme = useContext<Theme>(withDefault);
        return ReactElement.text(theme?.name ?? 'none');
      };
      final ReactRuntime rt = f.create();
      final ReactElement tree = rt.mount(ReactElement(type: 'comp:reader'));
      expect(collectText(tree), <String>['dflt']);
    });
  });

  group('effectRunner 调度', () {
    test('layout effect 同步执行，passive effect 交给 effectRunner', () {
      final Fixture f = Fixture();
      final List<List<void Function()>> batches = <List<void Function()>>[];
      f.builders['comp:a'] = (ComponentHandle h) {
        useEffect(() {
          f.effects.add('passive');
        }, const <Object?>[]);
        useLayoutEffect(() {
          f.effects.add('layout');
        }, const <Object?>[]);
        return ReactElement(type: 'span');
      };
      final ReactRuntime rt =
          f.create(effectRunner: (List<void Function()> effects) {
        batches.add(effects);
      });
      rt.mount(ReactElement(type: 'comp:a'));

      expect(f.effects, <String>['layout'], reason: 'layout effect 同步执行');
      expect(batches.length, 1);
      expect(batches.single.length, 1);
      batches.single.single();
      expect(f.effects, <String>['layout', 'passive']);
    });
  });
}
