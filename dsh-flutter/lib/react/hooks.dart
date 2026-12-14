/// Dart 版 React hooks 运行时（纯 Dart，不依赖 Flutter Widget，可单测）。
///
/// 支持：
/// - [useState]、[useReducer]、[useEffect]、[useLayoutEffect]、[useMemo]、
///   [useCallback]、[useRef]、[useContext]
/// - 依赖比较（浅比较）：基本类型用 ==，List / Map 逐项（递归）比较
/// - hook 按调用顺序挂在组件实例的 [HookSlot] 列表上，每次渲染前重置索引；
///   调用数量 / 顺序变化会抛 [StateError]（React 的「hook 不能放条件/循环里」规则）
/// - cleanup 语义：依赖变化时先跑上一次 effect 返回的 cleanup，再跑新 effect；
///   组件卸载时 HookHost.dispose 会跑所有挂起的 cleanup
/// - useEffect 与 useLayoutEffect 分开入队：layout 在提交阶段同步跑，
///   passive 由外层（reconciler 的 effectRunner）决定何时跑
///
/// 不支持：
/// - useImperativeHandle、useDebugValue、useId、useSyncExternalStore、
///   useTransition、useDeferredValue（并发特性整体不实现）
/// - Suspense、ErrorBoundary
/// - Context.Consumer 的函数子节点形式（只支持 useContext）
/// - 自定义 hook 的专门机制（自定义 hook 就是普通函数，规则由调用方保证）
/// - effect 的自动调度：本文件只把待执行 action 交给 HookHost，
///   何时执行由 reconciler / 调用方决定
library;

/// 一个 Context 的定义。
///
/// [id] 是查找键（Provider 与 useContext 通过它匹配）；[defaultValue] 是
/// 没有 Provider 时的回退值。
class ReactContext<T> {
  const ReactContext(this.id, {this.defaultValue});

  final String id;
  final T? defaultValue;

  @override
  String toString() => 'ReactContext<${T}>(${id})';
}

/// 不存在的 context 值哨兵（区分「显式传了 null」和「没有 Provider」）。
class _Absent {
  const _Absent();
}

const Object _absent = _Absent();

/// 不可变的 Context 作用域链。
///
/// Provider 每层生成一个子作用域，[lookup] 从最近的一层向外找。
class ContextScope {
  ContextScope._({this.parent, this.contextId, this.value});

  /// 根作用域（没有任何 Provider）。
  static final ContextScope root = ContextScope._();

  /// 在一个父作用域上叠加一层 context 值。
  factory ContextScope.child({
    required ContextScope parent,
    required String contextId,
    required Object? value,
  }) {
    return ContextScope._(parent: parent, contextId: contextId, value: value);
  }

  final ContextScope? parent;
  final String? contextId;
  final Object? value;

  /// 找到最近的 [id] 的值；找不到返回内部哨兵（不是 null）。
  Object? lookup(String id) {
    ContextScope? scope = this;
    while (scope != null) {
      if (scope.contextId == id) {
        return scope.value;
      }
      scope = scope.parent;
    }
    return _absent;
  }

  /// 作用域链上是否有 [id]。
  bool contains(String id) => !identical(lookup(id), _absent);
}

/// ref 对象：跨渲染保持同一个实例，[current] 可写。
class Ref<T> {
  Ref(this.current);

  T current;

  @override
  String toString() => 'Ref(${current})';
}

/// useState 返回的 setter。
///
/// [call] 接受两种参数：
/// - 新的值（T）
/// - 函数式更新（T Function(T)），收到当前值并返回新值
class SetState<T> {
  SetState(this._apply);

  final void Function(Object? actionOrUpdater) _apply;

  void call(Object? actionOrUpdater) => _apply(actionOrUpdater);

  /// 明确的函数式更新写法，便于类型推断。
  void update(T Function(T updater) updater) => _apply(updater);

  @override
  String toString() => 'SetState<$T>';
}

/// useReducer 的 dispatch。
typedef Dispatch<A> = void Function(A action);

/// hook 种类。用于校验同一位置每次渲染调用的 hook 类型一致。
enum HookKind {
  /// useState
  state,

  /// useReducer
  reducer,

  /// useEffect
  effect,

  /// useLayoutEffect
  layoutEffect,

  /// useMemo
  memo,

  /// useCallback
  callback,

  /// useRef
  ref,

  /// useContext（不存状态，只占位保证顺序校验）
  context,
}

/// 一个 hook 槽位。按调用顺序存放在 HookHost.slots 里。
class HookSlot {
  HookSlot(this.kind);

  final HookKind kind;

  /// state / reducer state / memo 结果 / ref 对象 / callback
  Object? value;

  /// useState 的 setter 或 useReducer 的 dispatch（稳定引用）
  Object? callback;

  /// useReducer 当前使用的 reducer（每次渲染刷新，保证闭包是最新的）
  Object? reducer;

  /// 上一次依赖列表（null 表示「每次都跑」）
  List<Object?>? deps;

  /// effect 返回的 cleanup
  void Function()? cleanup;

  /// 是否已经初始化
  bool initialized = false;

  @override
  String toString() => 'HookSlot(${kind})';
}

/// 组件实例上的 hook 宿主。
///
/// reconciler 为每个组件实例创建一个 HookHost，渲染时通过 [runWithHooks]
/// 把它设为当前宿主；hook 调用按顺序落到 [slots] 上。
class HookHost {
  HookHost({
    required this.scope,
    required void Function() onNeedsBuild,
    this.debugLabel,
  }) : _onNeedsBuild = onNeedsBuild;

  /// 当前组件所在的 Context 作用域（Provider 变化时由 reconciler 更新）。
  ContextScope scope;

  final void Function() _onNeedsBuild;
  final String? debugLabel;

  /// 按调用顺序排列的 hook 槽位。
  final List<HookSlot> slots = <HookSlot>[];

  final List<void Function()> _layoutActions = <void Function()>[];
  final List<void Function()> _passiveActions = <void Function()>[];

  /// 是否仍然挂载（unmount 后 setState 变成 no-op）。
  bool mounted = true;

  int _index = 0;
  bool _rendering = false;

  /// 当前渲染进行到第几个 hook。
  int get hookIndex => _index;

  /// 是否处于渲染过程中。
  bool get isRendering => _rendering;

  /// 开始一次渲染：索引归零。
  void beginRender() {
    _index = 0;
    _rendering = true;
  }

  /// 结束渲染：检查 hook 数量是否与上次一致。
  void endRender() {
    _rendering = false;
    if (_index != slots.length) {
      throw StateError(
        'hook 数量与上次渲染不一致：本次 ${_index} 个，上次 ${slots.length} 个${debugLabel == null ? '' : '（${debugLabel}）'}。'
        'hook 不能放在条件分支或循环里。',
      );
    }
  }

  /// 渲染抛异常时收尾，不做数量校验。
  void abortRender() {
    _rendering = false;
  }

  /// 取出下一个 hook 槽位（必要时新建），并校验种类。
  HookSlot slotAt(HookKind kind) {
    if (!_rendering) {
      throw StateError('hook 只能在组件渲染过程中调用');
    }
    if (_index == slots.length) {
      slots.add(HookSlot(kind));
    }
    final HookSlot slot = slots[_index];
    if (slot.kind != kind) {
      throw StateError(
        '第 ${_index} 个 hook 的类型变了：上次是 ${slot.kind}，本次是 ${kind}。'
        'hook 的调用顺序必须稳定。',
      );
    }
    _index++;
    return slot;
  }

  /// setState / dispatch 触发的重绘请求。
  void requestBuild() {
    if (!mounted) {
      return;
    }
    _onNeedsBuild();
  }

  /// 取走本次提交要同步执行的 layout effect。
  List<void Function()> takeLayoutActions() {
    if (_layoutActions.isEmpty) {
      return const <void Function()>[];
    }
    final List<void Function()> actions =
        List<void Function()>.of(_layoutActions);
    _layoutActions.clear();
    return actions;
  }

  /// 取走本次提交要交给 effectRunner 执行的 passive effect。
  List<void Function()> takePassiveActions() {
    if (_passiveActions.isEmpty) {
      return const <void Function()>[];
    }
    final List<void Function()> actions =
        List<void Function()>.of(_passiveActions);
    _passiveActions.clear();
    return actions;
  }

  /// 卸载：跑所有 cleanup，之后 setState / dispatch 都变成 no-op。
  void dispose() {
    if (!mounted) {
      return;
    }
    mounted = false;
    _layoutActions.clear();
    _passiveActions.clear();
    for (final HookSlot slot in slots) {
      final void Function()? cleanup = slot.cleanup;
      slot.cleanup = null;
      if (cleanup != null) {
        cleanup();
      }
    }
  }
}

HookHost? _currentHookHost;

HookHost _requireHost() {
  final HookHost? host = _currentHookHost;
  if (host == null) {
    throw StateError('hook 只能在组件渲染过程中调用（当前没有活动的 HookHost）');
  }
  return host;
}

/// 在 [host] 上执行一次组件渲染。
///
/// 渲染期间 useState 等顶层函数会落到 [host] 的槽位上。
T runWithHooks<T>(HookHost host, T Function() body) {
  final HookHost? previous = _currentHookHost;
  _currentHookHost = host;
  host.beginRender();
  try {
    final T result = body();
    host.endRender();
    return result;
  } catch (_) {
    host.abortRender();
    rethrow;
  } finally {
    _currentHookHost = previous;
  }
}

/// useState。
///
/// 返回 (当前值, setter)；setter 既能接受新值，也能接受 T Function(T)。
(T, SetState<T>) useState<T>(T initial) {
  final HookHost host = _requireHost();
  final HookSlot slot = host.slotAt(HookKind.state);
  if (!slot.initialized) {
    slot.value = initial;
    slot.initialized = true;
  }
  slot.callback ??= SetState<T>((Object? actionOrUpdater) {
    if (!host.mounted) {
      return;
    }
    final T current = slot.value as T;
    final T next;
    if (actionOrUpdater is T Function(T)) {
      next = actionOrUpdater(current);
    } else {
      next = actionOrUpdater as T;
    }
    if (identical(current, next) || current == next) {
      return;
    }
    slot.value = next;
    host.requestBuild();
  });
  return (slot.value as T, slot.callback! as SetState<T>);
}

/// useReducer。
///
/// dispatch 引用稳定；reducer 每次渲染刷新为最新闭包。
(S, Dispatch<A>) useReducer<S, A>(
  S Function(S state, A action) reducer,
  S initial,
) {
  final HookHost host = _requireHost();
  final HookSlot slot = host.slotAt(HookKind.reducer);
  if (!slot.initialized) {
    slot.value = initial;
    slot.initialized = true;
  }
  slot.reducer = reducer;
  slot.callback ??= (A action) {
    if (!host.mounted) {
      return;
    }
    final S current = slot.value as S;
    final S Function(S, A) currentReducer = slot.reducer as S Function(S, A);
    final S next = currentReducer(current, action);
    if (identical(current, next) || current == next) {
      return;
    }
    slot.value = next;
    host.requestBuild();
  };
  return (slot.value as S, slot.callback! as Dispatch<A>);
}

/// useEffect。
///
/// [effect] 可以返回一个 cleanup 函数（返回 void 也可以）。
/// deps 为 null 表示每次渲染后都跑；空列表表示只在挂载后跑一次。
void useEffect(Function effect, [List<Object?>? deps]) {
  _useEffectImpl(HookKind.effect, effect, deps);
}

/// useLayoutEffect：与 [useEffect] 语义相同，但归入 layout 队列，
/// 在提交阶段同步执行（Flutter 侧对应「布局前」）。
void useLayoutEffect(Function effect, [List<Object?>? deps]) {
  _useEffectImpl(HookKind.layoutEffect, effect, deps);
}

void _useEffectImpl(HookKind kind, Function effect, List<Object?>? deps) {
  final HookHost host = _requireHost();
  final HookSlot slot = host.slotAt(kind);
  final bool first = !slot.initialized;
  final bool changed = first || deps == null || !depsEqual(slot.deps, deps);
  slot.initialized = true;
  if (!changed) {
    return;
  }
  slot.deps = deps == null ? null : List<Object?>.unmodifiable(deps);
  final void Function() action = () {
    final void Function()? cleanup = slot.cleanup;
    slot.cleanup = null;
    if (cleanup != null) {
      cleanup();
    }
    final Object? result = effect();
    if (result is Function) {
      slot.cleanup = () {
        result();
      };
    }
  };
  if (kind == HookKind.layoutEffect) {
    host._layoutActions.add(action);
  } else {
    host._passiveActions.add(action);
  }
}

/// useMemo：deps 不变就复用上一次的计算结果；deps 为 null 表示每次重算。
T useMemo<T>(T Function() factory, [List<Object?>? deps]) {
  final HookHost host = _requireHost();
  final HookSlot slot = host.slotAt(HookKind.memo);
  final bool recompute =
      !slot.initialized || deps == null || !depsEqual(slot.deps, deps);
  if (recompute) {
    slot.value = factory();
    slot.deps = deps == null ? null : List<Object?>.unmodifiable(deps);
    slot.initialized = true;
  }
  return slot.value as T;
}

/// useCallback：deps 不变就返回同一个函数引用。
T useCallback<T extends Function>(T callback, [List<Object?>? deps]) {
  final HookHost host = _requireHost();
  final HookSlot slot = host.slotAt(HookKind.callback);
  final bool recompute =
      !slot.initialized || deps == null || !depsEqual(slot.deps, deps);
  if (recompute) {
    slot.value = callback;
    slot.deps = deps == null ? null : List<Object?>.unmodifiable(deps);
    slot.initialized = true;
  }
  return slot.value as T;
}

/// useRef：首次渲染创建 Ref，之后跨渲染返回同一个实例（initial 被忽略）。
Ref<T> useRef<T>(T initial) {
  final HookHost host = _requireHost();
  final HookSlot slot = host.slotAt(HookKind.ref);
  if (!slot.initialized) {
    slot.value = Ref<T>(initial);
    slot.initialized = true;
  }
  return slot.value as Ref<T>;
}

/// useContext：在最近的 Provider 里取值，没有则用 ReactContext.defaultValue。
T? useContext<T>(ReactContext<T> context) {
  final HookHost host = _requireHost();
  // 占一个槽位，保证 hook 顺序校验也覆盖 useContext。
  host.slotAt(HookKind.context);
  final Object? value = host.scope.lookup(context.id);
  if (identical(value, _absent)) {
    return context.defaultValue;
  }
  return value as T?;
}

/// 依赖浅比较：List / Map 逐项递归比较，其它用 ==。
bool depsEqual(List<Object?>? previous, List<Object?>? next) {
  if (previous == null || next == null) {
    return false;
  }
  if (previous.length != next.length) {
    return false;
  }
  for (var i = 0; i < previous.length; i++) {
    if (!valuesEqual(previous[i], next[i])) {
      return false;
    }
  }
  return true;
}

/// 值比较：List / Map 递归，其它用 ==。
bool valuesEqual(Object? a, Object? b) {
  if (identical(a, b)) {
    return true;
  }
  if (a is List && b is List) {
    if (a.length != b.length) {
      return false;
    }
    for (var i = 0; i < a.length; i++) {
      if (!valuesEqual(a[i], b[i])) {
        return false;
      }
    }
    return true;
  }
  if (a is Map && b is Map) {
    if (a.length != b.length) {
      return false;
    }
    for (final Object? key in a.keys) {
      if (!b.containsKey(key) || !valuesEqual(a[key], b[key])) {
        return false;
      }
    }
    return true;
  }
  return a == b;
}
