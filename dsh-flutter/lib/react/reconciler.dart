/// Dart 版 React reconciler：组件实例树 + 同级 diff + 批量重绘调度。
///
/// 支持：
/// - 组件实例树与元素树一一对应；每个组件引用（type == 'comp:xxx'）有自己的
///   [HookHost]（hook 状态挂在它上面，跨渲染保持）
/// - 同级 diff：有 key 的按 key 匹配，没有 key 的按 index + type 匹配；
///   类型或 key 对不上的节点卸载后重建
/// - setState / dispatch 只把该组件实例标脏，[ReactRuntime.rebuild] 只重绘
///   脏组件及其子树（不会从根重算）
/// - 批量更新：同一帧内多次 setState 只会让 [ReactRuntime.scheduleRender] 触发一次
///   （由外层决定什么时候真正调用 [ReactRuntime.rebuild]）
/// - Fragment（'#fragment'）与 Provider（'#provider'）在输出树里被摊平
/// - 生命周期：mount（首次渲染 + 跑 effect）/ update（deps 变化重跑）/
///   unmount（跑完所有 effect 的 cleanup）
/// - 布局前 effect（useLayoutEffect）在提交阶段同步执行，passive effect 交给
///   构造时传入的 [EffectRunner]
///
/// 不支持：
/// - 并发特性（ConcurrentMode / Suspense / transition）：没有优先级、没有可中断渲染
/// - React.memo / shouldComponentUpdate / PureComponent 的跳过优化：父组件重渲染时
///   子组件一律重渲染
/// - portal / error boundary / legacy context / hydrate
/// - 元素级 ref（ref 只能通过 useRef）
/// - 双缓冲 fiber / 时间切片（这里是一次同步递归渲染）
library;

import 'element.dart';
import 'hooks.dart';

/// 组件引用的解析器：把 'comp:123' 变成组件函数返回的元素树。
typedef ComponentResolver = ReactElement? Function(ComponentHandle handle);

/// 批次 effect 执行器：把 passive effect（useEffect）的 action 列表交给外层，
/// 由外层决定在帧后执行（例如 Flutter 的 addPostFrameCallback）。
typedef EffectRunner = void Function(List<void Function()> effects);

/// 传给 [ComponentResolver] 的上下文包。
class ComponentHandle {
  ComponentHandle({
    required this.ref,
    required this.element,
    required this.hooks,
  });

  /// 组件引用，例如 'comp:123'。
  final String ref;

  /// 触发本次渲染的元素（props / children / key 都从这里读）。
  final ReactElement element;

  /// 该组件实例的 hook 宿主（已进入渲染状态，可直接调用 useState 等）。
  final HookHost hooks;

  /// 组件 props。
  Map<String, dynamic> get props => element.props;

  /// 组件 children。
  List<ReactElement> get children => element.children;

  /// 组件 key。
  String? get key => element.key;
}

/// 组件实例（内部实现）。
class ReactInstance {
  ReactInstance({
    required this.element,
    required this.parent,
    required this.scope,
  }) : source = element;

  /// 当前输入元素（父级 diff 会更新它）。
  ReactElement element;

  /// 创建时使用的元素（调试用）。
  final ReactElement source;

  /// 父实例。
  final ReactInstance? parent;

  /// 该实例所在的 Context 作用域。
  ContextScope scope;

  /// 组件实例的 hook 宿主（非组件为 null）。
  HookHost? hooks;

  /// 组件解析器返回的元素（非组件为 null）。
  ReactElement? rendered;

  /// 子实例（组件对应 rendered.children，其它对应 element.children）。
  List<ReactInstance> children = const <ReactInstance>[];

  /// 是否需要在下一帧重绘。
  bool dirty = false;

  /// 是否仍挂载。
  bool mounted = true;

  /// 是否是组件。
  bool get isComponent => element.isComponentRef;

  /// 是否是 Provider。
  bool get isProvider => element.isProvider;

  /// 是否是 Fragment。
  bool get isFragment => element.isFragment;

  /// 输出用的元素（组件用 rendered，其它用自身）。
  ReactElement get outputElement => rendered ?? element;
}

/// Dart 版 React 运行时。
///
/// 典型用法（伪代码）：
///     final runtime = ReactRuntime(
///       componentResolver: (h) => components[h.ref]!(h),
///       effectRunner: (effects) { for (final e in effects) { e(); } },
///       onSchedule: () { scheduler.requestFrame(runtime.rebuild); },
///     );
///     final tree = runtime.mount(root);
///     // setState 之后：
///     runtime.scheduleRender();       // 一帧内多次只触发一次 onSchedule
///     final next = runtime.rebuild(); // 真正重算，返回新的元素树
class ReactRuntime {
  ReactRuntime({
    required this.componentResolver,
    required this.effectRunner,
    this.onSchedule,
    this.debugName,
  });

  /// 组件引用解析器。
  final ComponentResolver componentResolver;

  /// passive effect（useEffect）执行器。
  final EffectRunner effectRunner;

  /// 有脏组件且尚未调度时回调一次（用于驱动 Flutter 的一帧）。
  final void Function()? onSchedule;

  /// 调试名。
  final String? debugName;

  ReactInstance? _root;
  bool _mounted = false;
  bool _scheduled = false;
  bool _flushing = false;
  int _batchDepth = 0;
  bool _scheduleSuppressed = false;
  int _renderPasses = 0;

  final List<void Function()> _pendingLayout = <void Function()>[];
  final List<void Function()> _pendingPassive = <void Function()>[];

  /// 当前是否有尚未处理的脏组件。
  bool get hasPendingWork => _scheduled;

  /// 是否已挂载。
  bool get isMounted => _mounted;

  /// 一共执行了几次渲染（含首次挂载；便于测试与性能观测）。
  int get renderPasses => _renderPasses;

  /// 根实例（调试/测试用）。
  ReactInstance? get rootInstance => _root;

  /// 挂载根元素，返回可渲染的元素树。
  ReactElement mount(ReactElement root) {
    if (_mounted) {
      throw StateError('ReactRuntime 已经挂载过，重复 mount 请先 unmount');
    }
    _mounted = true;
    _renderPasses = 0;
    _scheduled = false;
    final ReactInstance instance = ReactInstance(
      element: root,
      parent: null,
      scope: ContextScope.root,
    );
    _root = instance;
    _renderInstance(instance);
    _commit();
    _runEndOfFrame();
    return _output();
  }

  /// 收到 setState 后重新计算，返回新的元素树。
  ReactElement rebuild() {
    if (!_mounted) {
      throw StateError('ReactRuntime 尚未挂载');
    }
    _scheduled = false;
    _flushDirty();
    _commit();
    _runEndOfFrame();
    return _output();
  }

  /// 调度一次重绘：同一帧内多次调用只触发一次 [onSchedule]。
  void scheduleRender() {
    if (!_mounted) {
      return;
    }
    if (_scheduled) {
      return;
    }
    _scheduled = true;
    if (_batchDepth > 0) {
      _scheduleSuppressed = true;
      return;
    }
    onSchedule?.call();
  }

  /// 把一段代码里的多次 setState 合并成一次通知（不改变 rebuild 语义）。
  void batch(void Function() body) {
    _batchDepth++;
    try {
      body();
    } finally {
      _batchDepth--;
      if (_batchDepth == 0 && _scheduleSuppressed) {
        _scheduleSuppressed = false;
        if (_scheduled) {
          onSchedule?.call();
        }
      }
    }
  }

  /// 当前元素树快照（不触发重算）。
  ReactElement build() {
    if (!_mounted) {
      throw StateError('ReactRuntime 尚未挂载');
    }
    return _output();
  }

  /// 卸载整棵树，跑完所有 effect 的 cleanup。
  void unmount() {
    final ReactInstance? root = _root;
    if (root == null) {
      return;
    }
    _unmountInstance(root);
    _root = null;
    _mounted = false;
    _scheduled = false;
    _pendingLayout.clear();
    _pendingPassive.clear();
  }

  // ---------------------------------------------------------------------
  // 渲染
  // ---------------------------------------------------------------------

  void _renderInstance(ReactInstance instance) {
    _renderPasses++;
    instance.dirty = false;
    final ReactElement element = instance.element;

    if (element.isComponentRef) {
      final HookHost host = instance.hooks ??
          HookHost(
            scope: instance.scope,
            onNeedsBuild: () => _markDirty(instance),
            debugLabel: '${'comp:' + element.type}',
          );
      instance.hooks = host;
      host.scope = instance.scope;
      final ReactElement? rendered = runWithHooks(
        host,
        () => componentResolver(
          ComponentHandle(ref: element.type, element: element, hooks: host),
        ),
      );
      instance.rendered = rendered;
      final List<ReactElement> childElements =
          rendered == null ? const <ReactElement>[] : rendered.children;
      instance.children = _reconcile(
        instance,
        childElements,
        _childScope(instance),
      );
      _collectEffectActions(host);
      return;
    }

    instance.children = _reconcile(
      instance,
      element.children,
      _childScope(instance),
    );
  }

  /// Provider 往下一层作用域；其它节点沿用当前作用域。
  ContextScope _childScope(ReactInstance instance) {
    if (!instance.isProvider) {
      return instance.scope;
    }
    final String? id = instance.element.contextId;
    if (id == null) {
      return instance.scope;
    }
    return ContextScope.child(
      parent: instance.scope,
      contextId: id,
      value: instance.element.props['value'],
    );
  }

  List<ReactInstance> _reconcile(
    ReactInstance parent,
    List<ReactElement> elements,
    ContextScope scope,
  ) {
    final List<ReactInstance> oldChildren = parent.children;
    final List<bool> used = List<bool>.filled(oldChildren.length, false);
    final Map<String, int> keyed = <String, int>{};
    for (var i = 0; i < oldChildren.length; i++) {
      final String? key = oldChildren[i].element.key;
      if (key != null) {
        keyed[key] = i;
      }
    }

    final List<ReactInstance> next = <ReactInstance>[];
    for (var i = 0; i < elements.length; i++) {
      final ReactElement element = elements[i];
      ReactInstance? match;
      if (element.key != null) {
        final int? index = keyed[element.key];
        if (index != null &&
            !used[index] &&
            oldChildren[index].element.type == element.type) {
          match = oldChildren[index];
          used[index] = true;
        }
      } else if (i < oldChildren.length &&
          !used[i] &&
          oldChildren[i].element.key == null &&
          oldChildren[i].element.type == element.type) {
        match = oldChildren[i];
        used[i] = true;
      }

      if (match != null) {
        match.element = element;
        match.scope = scope;
        next.add(match);
        _renderInstance(match);
      } else {
        final ReactInstance created = ReactInstance(
          element: element,
          parent: parent,
          scope: scope,
        );
        next.add(created);
        _renderInstance(created);
      }
    }

    for (var i = 0; i < oldChildren.length; i++) {
      if (!used[i]) {
        _unmountInstance(oldChildren[i]);
      }
    }
    return next;
  }

  void _markDirty(ReactInstance instance) {
    if (!instance.mounted) {
      return;
    }
    instance.dirty = true;
    scheduleRender();
  }

  void _flushDirty() {
    if (_flushing) {
      return;
    }
    _flushing = true;
    try {
      final ReactInstance? root = _root;
      if (root != null) {
        final List<ReactInstance> pending = <ReactInstance>[];
        _collectDirty(root, pending, covered: false);
        for (final ReactInstance instance in pending) {
          if (instance.mounted) {
            _renderInstance(instance);
          }
        }
      }
    } finally {
      _flushing = false;
    }
  }

  void _collectDirty(
    ReactInstance instance,
    List<ReactInstance> out, {
    required bool covered,
  }) {
    final bool selfDirty = instance.dirty;
    if (selfDirty && !covered) {
      out.add(instance);
    }
    final bool skip = covered || selfDirty;
    for (final ReactInstance child in instance.children) {
      _collectDirty(child, out, covered: skip);
    }
  }

  // ---------------------------------------------------------------------
  // effect 与提交流程
  // ---------------------------------------------------------------------

  void _collectEffectActions(HookHost host) {
    _pendingLayout.addAll(host.takeLayoutActions());
    _pendingPassive.addAll(host.takePassiveActions());
  }

  /// 提交阶段：同步跑 layout effect（此时输出树已算好，可视为「布局前」）。
  void _commit() {
    final List<void Function()> layout =
        List<void Function()>.of(_pendingLayout);
    _pendingLayout.clear();
    for (final void Function() action in layout) {
      action();
    }
  }

  /// 帧末：把 passive effect 交给 effectRunner。
  void _runEndOfFrame() {
    final List<void Function()> passive =
        List<void Function()>.of(_pendingPassive);
    _pendingPassive.clear();
    if (passive.isNotEmpty) {
      effectRunner(passive);
    }
  }

  void _unmountInstance(ReactInstance instance) {
    if (!instance.mounted) {
      return;
    }
    instance.mounted = false;
    for (final ReactInstance child in instance.children) {
      _unmountInstance(child);
    }
    final HookHost? host = instance.hooks;
    if (host != null) {
      host.takeLayoutActions();
      host.takePassiveActions();
      host.dispose();
    }
    instance.children = const <ReactInstance>[];
  }

  // ---------------------------------------------------------------------
  // 输出
  // ---------------------------------------------------------------------

  ReactElement _output() {
    final ReactInstance? root = _root;
    if (root == null) {
      return ReactElement.fragment();
    }
    final List<ReactElement> nodes = _collectOutput(root);
    if (nodes.length == 1) {
      return nodes.single;
    }
    return ReactElement.fragment(children: nodes);
  }

  List<ReactElement> _collectOutput(ReactInstance instance) {
    if (!instance.mounted) {
      return const <ReactElement>[];
    }
    final ReactElement element = instance.outputElement;
    if (element.isFragment || element.isProvider) {
      final List<ReactElement> flat = <ReactElement>[];
      for (final ReactInstance child in instance.children) {
        flat.addAll(_collectOutput(child));
      }
      return flat;
    }
    if (element.isText) {
      return <ReactElement>[element];
    }
    final List<ReactElement> childNodes = <ReactElement>[];
    for (final ReactInstance child in instance.children) {
      childNodes.addAll(_collectOutput(child));
    }
    return <ReactElement>[
      ReactElement(
        type: element.type,
        props: element.props,
        key: element.key,
        children: childNodes,
      ),
    ];
  }
}
