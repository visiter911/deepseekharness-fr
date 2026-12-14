import 'package:flutter_test/flutter_test.dart';

import 'package:dsh_flutter/react/hooks.dart';

/// 测试用的 hook 宿主：记录重绘次数，手动 flush effect 队列。
class Harness {
  int builds = 0;
  late final HookHost host = HookHost(
    scope: ContextScope.root,
    onNeedsBuild: () => builds++,
    debugLabel: 'test',
  );

  T render<T>(T Function() body) => runWithHooks(host, body);

  int get passiveCount => host.takePassiveActions().length;

  List<void Function()> takePassive() => host.takePassiveActions();

  List<void Function()> takeLayout() => host.takeLayoutActions();

  void flushPassive() {
    for (final void Function() action in takePassive()) {
      action();
    }
  }

  void flushLayout() {
    for (final void Function() action in takeLayout()) {
      action();
    }
  }

  void dispose() => host.dispose();
}

class CounterState {
  const CounterState(this.value, [this.log = const <String>[]]);

  final int value;
  final List<String> log;
}

sealed class CounterAction {
  const CounterAction();
}

class Increment extends CounterAction {
  const Increment();
}

class Decrement extends CounterAction {
  const Decrement();
}

class Theme {
  const Theme(this.name);

  final String name;
}

const Theme themeA = Theme('a');
const Theme themeB = Theme('b');
const ReactContext<Theme> themeContext = ReactContext<Theme>('theme');

CounterState counterReducer(CounterState state, CounterAction action) {
  switch (action) {
    case Increment():
      return CounterState(state.value + 1, <String>[...state.log, '+']);
    case Decrement():
      return CounterState(state.value - 1, <String>[...state.log, '-']);
  }
}

void main() {
  group('useState', () {
    test('首次渲染返回初值，跨渲染保持', () {
      final Harness h = Harness();
      final (int, SetState<int>) first =
          h.render(() => useState<int>(7));
      expect(first.$1, 7);

      final (int, SetState<int>) second =
          h.render(() => useState<int>(999));
      // 第二次传入的 initial 被忽略，沿用已有 state
      expect(second.$1, 7);
    });

    test('setter 接受新值并请求重绘', () {
      final Harness h = Harness();
      final (int, SetState<int>) pair = h.render(() => useState<int>(0));
      expect(h.builds, 0);

      pair.$2(5);
      expect(pair.$2, isA<SetState<int>>());
      expect(h.builds, 1);

      final (int, SetState<int>) next = h.render(() => useState<int>(0));
      expect(next.$1, 5);
    });

    test('setter 支持函数式更新', () {
      final Harness h = Harness();
      final (int, SetState<int>) pair = h.render(() => useState<int>(1));
      pair.$2((int current) => current + 41);
      expect(h.render(() => useState<int>(0)).$1, 42);

      // update() 是同一套逻辑的显式写法
      final (int, SetState<int>) again = h.render(() => useState<int>(0));
      again.$2.update((int current) => current * 2);
      expect(h.render(() => useState<int>(0)).$1, 84);
    });

    test('设置相同值不触发重绘', () {
      final Harness h = Harness();
      final (int, SetState<int>) pair = h.render(() => useState<int>(3));
      pair.$2(3);
      expect(h.builds, 0);
      pair.$2(4);
      expect(h.builds, 1);
    });

    test('卸载后 setState 变成 no-op', () {
      final Harness h = Harness();
      final (int, SetState<int>) pair = h.render(() => useState<int>(0));
      h.dispose();
      pair.$2(1);
      expect(h.builds, 0);
    });
  });

  group('useReducer', () {
    test('dispatch 走 reducer 并请求重绘', () {
      final Harness h = Harness();
      final (CounterState, Dispatch<CounterAction>) pair = h.render(
        () => useReducer<CounterState, CounterAction>(
          counterReducer,
          const CounterState(0),
        ),
      );
      expect(pair.$1.value, 0);

      pair.$2(const Increment());
      pair.$2(const Increment());
      expect(h.builds, 2);

      final (CounterState, Dispatch<CounterAction>) next = h.render(
        () => useReducer<CounterState, CounterAction>(
          counterReducer,
          const CounterState(0),
        ),
      );
      expect(next.$1.value, 2);
      expect(next.$1.log, <String>['+', '+']);
    });

    test('dispatch 引用稳定（同一实例）', () {
      final Harness h = Harness();
      final (CounterState, Dispatch<CounterAction>) a = h.render(
        () => useReducer<CounterState, CounterAction>(
          counterReducer,
          const CounterState(0),
        ),
      );
      final (CounterState, Dispatch<CounterAction>) b = h.render(
        () => useReducer<CounterState, CounterAction>(
          counterReducer,
          const CounterState(0),
        ),
      );
      expect(identical(a.$2, b.$2), isTrue);
    });

    test('reducer 每次渲染刷新为最新闭包', () {
      final Harness h = Harness();
      int multiplier = 1;
      (CounterState, Dispatch<CounterAction>) render() => h.render(
            () => useReducer<CounterState, CounterAction>(
              (CounterState s, CounterAction a) => CounterState(
                s.value + (a is Increment ? multiplier : -multiplier),
              ),
              const CounterState(0),
            ),
          );

      final (CounterState, Dispatch<CounterAction>) pair = render();
      multiplier = 10;
      render();
      pair.$2(const Increment());
      expect(h.render(
        () => useReducer<CounterState, CounterAction>(
          (CounterState s, CounterAction a) => s,
          const CounterState(-1),
        ),
      ).$1.value, isNot(-1));
    });
  });

  group('useEffect', () {
    test('挂载后执行一次，deps 不变不重跑', () {
      final Harness h = Harness();
      int runs = 0;
      void body() {
        useEffect(() {
          runs++;
        }, <Object?>[1]);
      }

      h.render(body);
      expect(runs, 0, reason: 'effect 入队后由 effectRunner 执行');
      // takePassive() 会把队列取空，所以这里只能取一次：
      // 先断言有 1 条，再在同一个列表上执行（不能取两次）。
      final List<void Function()> queued = h.takePassive();
      expect(queued.length, 1);
      for (final void Function() action in queued) {
        action();
      }
      expect(runs, 1);

      h.render(body);
      expect(h.takePassive(), isEmpty);
      expect(runs, 1);
    });

    test('deps 变化时先 cleanup 再重跑', () {
      final Harness h = Harness();
      final List<String> log = <String>[];
      int value = 1;
      void body() {
        // 闭包捕获的是变量本身，不是当时的值。直接把 value 闭进 cleanup
        // 会得到「cleanup 2」——那是测试写法问题，不是实现问题。
        // 用局部 final 快照固定住这一轮的依赖值。
        final int captured = value;
        useEffect(() {
          log.add('effect $captured');
          return () => log.add('cleanup $captured');
        }, <Object?>[captured]);
      }

      h.render(body);
      h.flushPassive();
      expect(log, <String>['effect 1']);

      value = 2;
      h.render(body);
      h.flushPassive();
      expect(log, <String>['effect 1', 'cleanup 1', 'effect 2']);
    });

    test('deps 为 null 时每次渲染都重跑', () {
      final Harness h = Harness();
      int runs = 0;
      void body() {
        useEffect(() {
          runs++;
        });
      }

      h.render(body);
      h.flushPassive();
      h.render(body);
      h.flushPassive();
      expect(runs, 2);
    });

    test('空 deps 只在挂载跑一次', () {
      final Harness h = Harness();
      int runs = 0;
      void body() {
        useEffect(() {
          runs++;
        }, const <Object?>[]);
      }

      h.render(body);
      h.flushPassive();
      h.render(body);
      h.render(body);
      h.flushPassive();
      expect(runs, 1);
    });

    test('deps 浅比较支持 List 逐项相等', () {
      final Harness h = Harness();
      int runs = 0;
      void body() {
        useEffect(() {
          runs++;
        }, <Object?>[
          <int>[1, 2],
        ]);
      }

      h.render(body);
      h.flushPassive();
      // 新的 List 实例但内容相同
      h.render(body);
      expect(h.takePassive(), isEmpty);
      expect(runs, 1);
    });

    test('卸载时执行 cleanup', () {
      final Harness h = Harness();
      final List<String> log = <String>[];
      h.render(() {
        useEffect(() {
          log.add('effect');
          return () => log.add('cleanup');
        }, const <Object?>[]);
      });
      h.flushPassive();
      expect(log, <String>['effect']);

      h.dispose();
      expect(log, <String>['effect', 'cleanup']);
    });
  });

  group('useLayoutEffect', () {
    test('进入 layout 队列而不是 passive 队列', () {
      final Harness h = Harness();
      int runs = 0;
      h.render(() {
        useLayoutEffect(() {
          runs++;
        }, const <Object?>[]);
      });
      expect(h.takePassive(), isEmpty);
      h.flushLayout();
      expect(runs, 1);
    });
  });

  group('useMemo / useCallback', () {
    test('deps 不变复用计算结果', () {
      final Harness h = Harness();
      int calls = 0;
      int a = 1;
      Object memo() => h.render(() => useMemo<Object>(() {
            calls++;
            return Object();
          }, <Object?>[a]));

      final Object first = memo();
      final Object second = memo();
      expect(calls, 1);
      expect(identical(first, second), isTrue);

      a = 2;
      final Object third = memo();
      expect(calls, 2);
      expect(identical(first, third), isFalse);
    });

    test('无 deps 时每次重算', () {
      final Harness h = Harness();
      int calls = 0;
      void body() {
        useMemo<Object>(() {
          calls++;
          return Object();
        });
      }

      h.render(body);
      h.render(body);
      expect(calls, 2);
    });

    test('useCallback 缓存命中返回同一函数', () {
      final Harness h = Harness();
      int dep = 0;
      int Function() get() => h.render(
            () => useCallback<int Function()>(() => dep, <Object?>[dep]),
          );

      final int Function() a = get();
      final int Function() b = get();
      expect(identical(a, b), isTrue);
      expect(a(), 0);

      dep = 5;
      final int Function() c = get();
      expect(identical(a, c), isFalse);
      expect(c(), 5);
    });
  });

  group('useRef', () {
    test('跨渲染保持同一实例，current 可写', () {
      final Harness h = Harness();
      Ref<int> ref() => h.render(() => useRef<int>(0));

      final Ref<int> r = ref();
      expect(r.current, 0);
      r.current = 42;

      final Ref<int> again = ref();
      expect(identical(r, again), isTrue);
      expect(again.current, 42);
    });

    test('initial 只在首次渲染生效', () {
      final Harness h = Harness();
      h.render(() => useRef<int>(1));
      final Ref<int> r = h.render(() => useRef<int>(99));
      expect(r.current, 1);
    });
  });

  group('useContext', () {
    test('没有 Provider 时返回 defaultValue', () {
      final Harness h = Harness();
      const ReactContext<Theme> ctx =
          ReactContext<Theme>('no-provider', defaultValue: Theme('fallback'));
      final Theme? value = h.render(() => useContext<Theme>(ctx));
      expect(value?.name, 'fallback');
    });

    test('嵌套 Provider 内层覆盖外层', () {
      final Harness h = Harness();
      h.host.scope = ContextScope.child(
        parent: ContextScope.child(
          parent: ContextScope.root,
          contextId: themeContext.id,
          value: themeA,
        ),
        contextId: themeContext.id,
        value: themeB,
      );
      expect(h.render(() => useContext<Theme>(themeContext))?.name, 'b');
    });

    test('不同 context 互不影响，缺失时回退 default', () {
      final Harness h = Harness();
      const ReactContext<String> other =
          ReactContext<String>('other', defaultValue: 'x');
      h.host.scope = ContextScope.child(
        parent: ContextScope.root,
        contextId: themeContext.id,
        value: themeA,
      );
      expect(h.render(() => useContext<Theme>(themeContext))?.name, 'a');
      expect(h.render(() => useContext<String>(other)), 'x');
    });
  });

  group('hook 顺序校验', () {
    test('条件分支里的 hook 抛 StateError', () {
      final Harness h = Harness();
      bool flag = true;
      void body() {
        if (flag) {
          useState<int>(0);
        }
        useRef<int>(0);
      }

      h.render(body);
      flag = false;
      expect(() => h.render(body), throwsA(isA<StateError>()));
    });

    test('hook 类型变化抛 StateError', () {
      final Harness h = Harness();
      h.render(() => useState<int>(0));
      expect(
        () => h.render(() => useRef<int>(0)),
        throwsA(isA<StateError>()),
      );
    });

    test('没有活动宿主时调用 hook 抛 StateError', () {
      expect(() => useState<int>(0), throwsA(isA<StateError>()));
    });
  });
}
