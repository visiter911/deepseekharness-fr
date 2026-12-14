/// 插件渲染桥：Dart 侧与内核 QuickJS 之间的 React 元素树协议。
///
/// 关键设计：**hooks 状态留在 Dart 侧**。
/// 内核里的 QuickJS 是无状态的、随时可以重启；React 的状态（useState 的当前值、
/// useEffect 上次的 deps、useRef 的对象、useMemo 的缓存）全部由 Flutter 持有。
/// 所以渲染不是「拉一次快照」，而是一次**带状态的渲染请求**：
///
///   Flutter -> 内核  plugin/render
///     { pluginId, componentPath, props, hookValues: [...], hookDeps: [[..]], hookCount }
///       pluginId      插件 id，如 "ui-goal"
///       componentPath 要渲染哪个导出组件，如 "GoalBar" / "Panels.GoalBar"
///       hookValues    每个 hook 槽的当前值（本文件持有，内核只读）
///       hookDeps      每个槽上一次的 deps，内核据此算 effects[].run
///
///   内核 -> Flutter
///     { element: {type,key,props,children},              // React 元素树
///       hookCalls: [{index,kind,initial,value,deps}],    // 本次遇到的 hook
///       effects:   [{index,run,cleanup}],                // 哪些 effect 要跑/清理
///       hookCount, hookOverflow }
///
/// 本文件负责：
///   1. [PluginRenderBridge.render] 把槽位拼成请求、发 RPC、解析元素树；
///   2. 按 hookCalls 对齐 [HookSlot] 长度——变短就把尾部槽位销毁并跑 cleanup；
///   3. 把 props 里的 {"__fn": "fn:3"} 反序列化成 Dart 可调用对象，
///      调用时走 [PluginRenderBridge.invokeCallback] 回到内核执行；
///   4. effects 里 run=true 的 effect 交给调用方（reconciler）决定何时执行。
///
/// 与 ReactElement 的关系：元素树由 lib/react/element.dart 承载，
/// 本文件只做**协议层**（JSON 形状 + 槽位簿记），不参与布局与渲染。
library;

import '../dsh/client.dart';
import 'element.dart';
import 'hooks.dart';

/// 一次渲染里遇到的单次 hook 调用（内核 hookCalls[] 的一项）。
class HookCall {
  const HookCall({
    required this.index,
    required this.kind,
    this.initial,
    this.value,
    this.hasValue = false,
    this.deps,
  });

  /// 槽位序号（0 起，按调用顺序）。
  final int index;

  /// useState / useEffect / useLayoutEffect / useMemo / useRef /
  /// useCallback / useReducer / useContext。
  final String kind;

  /// JS 里声明的初值（effect 类为 null）。
  final Object? initial;

  /// 本次实际返回给 JS 的值（来自 hookValues，可能为 null）。
  final Object? value;

  /// 内核是否真的取到了值（false 表示首次渲染、走的初值）。
  final bool hasValue;

  /// deps 数组（没有 deps 的 hook 为 null）。
  final List<Object?>? deps;

  /// 对应的运行时 slot 种类；未知 kind 返回 null。
  HookKind? get hookKind => hookKindOf(kind);

  factory HookCall.fromJson(Map<String, dynamic> json) {
    final Object? rawDeps = json['deps'];
    return HookCall(
      index: json['index'] is num ? (json['index'] as num).toInt() : 0,
      kind: json['kind'] is String ? json['kind'] as String : 'useState',
      initial: json['initial'],
      value: json['value'],
      hasValue: json['hasValue'] == true,
      deps: rawDeps is List ? List<Object?>.from(rawDeps) : null,
    );
  }

  @override
  String toString() => 'HookCall(#$index $kind)';
}

/// 内核要求的一次 effect 调度（effects[] 的一项）。
class EffectRequest {
  const EffectRequest({
    required this.index,
    required this.run,
    this.cleanup = false,
  });

  /// 槽位序号（与 [HookCall.index] 对齐）。
  final int index;

  /// true 表示这次要跑 effect 回调（依赖变了，或是首次渲染）。
  final bool run;

  /// true 表示要先跑上一次的 cleanup。
  final bool cleanup;

  factory EffectRequest.fromJson(Map<String, dynamic> json) {
    return EffectRequest(
      index: json['index'] is num ? (json['index'] as num).toInt() : 0,
      run: json['run'] != false,
      cleanup: json['cleanup'] == true,
    );
  }

  @override
  String toString() => 'EffectRequest(#$index run=$run cleanup=$cleanup)';
}

/// 一次渲染的完整结果。
class RenderResponse {
  const RenderResponse({
    required this.element,
    required this.hookCalls,
    required this.effects,
    this.pluginId = '',
    this.componentPath = '',
    this.hookCount = 0,
    this.hookOverflow = false,
  });

  /// 内核产出的 React 元素树。
  final ReactElement element;

  /// 本次渲染遇到的 hook 调用（顺序即槽位）。
  final List<HookCall> hookCalls;

  /// 哪些 effect 需要跑 / 清理。
  final List<EffectRequest> effects;

  final String pluginId;
  final String componentPath;

  /// 本次渲染的 hook 总数（内核侧的 next_index）。
  final int hookCount;

  /// true 表示 JS 用掉的 hook 比 Dart 给的槽位多（首次渲染的正常情况）。
  final bool hookOverflow;

  factory RenderResponse.fromJson(
    Map<String, dynamic> json, {
    String pluginId = '',
    String componentPath = '',
  }) {
    final List<HookCall> calls = <HookCall>[];
    final Object? rawCalls = json['hookCalls'];
    if (rawCalls is List) {
      for (final Object? item in rawCalls) {
        if (item is Map) {
          calls.add(HookCall.fromJson(Map<String, dynamic>.from(item)));
        }
      }
    }
    final List<EffectRequest> effects = <EffectRequest>[];
    final Object? rawEffects = json['effects'];
    if (rawEffects is List) {
      for (final Object? item in rawEffects) {
        if (item is Map) {
          effects.add(EffectRequest.fromJson(Map<String, dynamic>.from(item)));
        }
      }
    }
    return RenderResponse(
      element: ReactElement.fromJson(
        json['element'] ?? const <String, dynamic>{},
      ),
      hookCalls: calls,
      effects: effects,
      pluginId: pluginId.isEmpty ? '${json['pluginId'] ?? ''}' : pluginId,
      componentPath: componentPath.isEmpty
          ? '${json['componentPath'] ?? ''}'
          : componentPath,
      hookCount: json['hookCount'] is num
          ? (json['hookCount'] as num).toInt()
          : calls.length,
      hookOverflow: json['hookOverflow'] == true,
    );
  }

  /// 需要本次执行（run=true）的 effect 槽位号。
  List<int> get effectsToRun => <int>[
        for (final EffectRequest e in effects)
          if (e.run) e.index,
      ];

  @override
  String toString() =>
      'RenderResponse($componentPath, ${hookCalls.length} hookCalls, '
      '${effects.length} effects)';
}
/// 空元素兜底：内核没回 element 时给一个空 Fragment，避免整帧崩掉。
Object? _elementOrEmpty(Object? raw) =>
    raw ?? const <String, dynamic>{'type': '#fragment', 'props': {}, 'children': []};

/// 插件渲染桥：一个插件实例一份，持有该实例的全部 hook 槽。
///
/// 槽位用 lib/react/hooks.dart 的 [HookSlot]（同一语义），但这里的槽位是
/// 「从 JS 侧看到的镜像」：值由内核在渲染时通过 hookValues 取走，Dart 只负责
/// 保存与推进。真正跑 effect / 处理 setState 的仍是 HookHost。
class PluginRenderBridge {
  PluginRenderBridge({required this.client, required this.pluginId});

  /// 内核 RPC 客户端（DshClient.rpc）。
  final DshClient client;

  /// 插件 id（plugin/render 的 pluginId）。
  final String pluginId;

  /// hook 槽镜像：长度始终等于上一次渲染的 hookCalls 数量。
  final List<HookSlot> slots = <HookSlot>[];

  /// 每个槽上一次的 deps，下次请求带回内核算 effect 是否要跑。
  final List<List<Object?>?> _deps = <List<Object?>?>[];

  /// 已分配的回调 id -> 闭包（便于测试/调试时反查）。
  final Map<String, PluginCallback> _callbacks = <String, PluginCallback>{};

  /// 函数 prop 的 id -> 事件名（内核序列化时带下来的 __ev，如 onClick）。
  ///
  /// ReactElement 的 props 是不可变 Map，把回调镜像换成「能自己说明事件名」
  /// 的对象会污染数据层；这张表是渲染桥的协议簿记，命中层按它分派。
  final Map<String, String> fnEvents = <String, String>{};

  bool _disposed = false;

  /// 当前槽位数量。
  int get hookCount => slots.length;

  /// 渲染一个组件。
  ///
  /// [componentPath] 是要渲染的导出组件（如 GoalBar 或 Panels.GoalBar）。
  /// [props] 是父层传下来的 props。
  Future<RenderResponse> render({
    required String componentPath,
    Map<String, dynamic> props = const <String, dynamic>{},
  }) async {
    if (_disposed) {
      throw StateError('PluginRenderBridge 已释放（pluginId=$pluginId）');
    }
    final Map<String, dynamic> args = <String, dynamic>{
      'pluginId': pluginId,
      'componentPath': componentPath,
      'props': jsonSafe(props),
      'hookValues': <Object?>[
        for (final HookSlot slot in slots) jsonSafe(slot.value),
      ],
      'hookDeps': <Object?>[
        for (final List<Object?>? deps in _deps) jsonSafe(deps),
      ],
      // 每个槽是否已经有值：内核据此决定「用 hookValues[i]」还是「走初值/现算」。
      // 不能靠「值是不是 null」判断——useState 完全可以合法地存 null。
      'hookReady': <bool>[
        for (final HookSlot slot in slots) slot.initialized,
      ],
      'hookCount': slots.length,
    };
    final Map<String, dynamic> result = await client.rpc('plugin/render', args);
    // 元素树里的 {"__fn": "fn:3"} 先整体换成可调用对象，再交给
    // ReactElement.fromJson，这样 element.handler('onClick') 拿到的是真函数。
    final Object? rawElement = _reviveCallbacks(result['element']);
    final RenderResponse response = RenderResponse(
      element: ReactElement.fromJson(_elementOrEmpty(rawElement)),
      hookCalls: _parseCalls(result['hookCalls']),
      effects: _parseEffects(result['effects']),
      pluginId: pluginId,
      componentPath: componentPath,
      hookCount: result['hookCount'] is num
          ? (result['hookCount'] as num).toInt()
          : 0,
      hookOverflow: result['hookOverflow'] == true,
    );
    _reconcile(response);
    return response;
  }

  /// 触发 JS 里的函数 prop（回调）。
  ///
  /// [fnId] 是元素 props 里 __fn 的值（如 fn:3）。返回值已 JSON 化，
  /// 不能 JSON 化的（函数/循环引用）在内核侧已折叠成标记对象。
  Future<dynamic> invokeCallback(String fnId, List<Object?> args) async {
    if (_disposed) {
      throw StateError('PluginRenderBridge 已释放（pluginId=$pluginId）');
    }
    final Map<String, dynamic> result =
        await client.rpc('plugin/invoke', <String, dynamic>{
      'pluginId': pluginId,
      'fnId': fnId,
      'args': jsonSafe(args),
    });
    return result['value'];
  }

  /// 把 props 里所有 {"__fn": id, "__ev": 事件名} 递归替换成可调用对象。
  ///
  /// 元素树直接喂给 [ReactElement.fromJson] 之后仍然只有一份不可变 props，
  /// 所以事件名与回调 id 之间的对应关系另存一张表（[fnEvents]），由命中层
  /// 按事件名取回调；值本身换成「零参数、参数由调用方另行给出」的镜像。
  Object? _reviveCallbacks(Object? raw) {
    if (raw is Map) {
      final Object? fn = raw['__fn'];
      if (fn is String) {
        final Object? event = raw['__ev'];
        if (event is String) {
          fnEvents[fn] = event;
        }
        return callbackFor(fn);
      }
      final Map<String, dynamic> out = <String, dynamic>{};
      raw.forEach((Object? key, Object? value) {
        out['$key'] = _reviveCallbacks(value);
      });
      return out;
    }
    if (raw is List) {
      return <Object?>[for (final Object? item in raw) _reviveCallbacks(item)];
    }
    return raw;
  }

  /// 取（或创建）某个 fnId 对应的 Dart 闭包。
  ///
  /// 同一个 fnId 稳定返回同一个闭包实例，便于用 identical 判断 props 是否变化。
  PluginCallback callbackFor(String fnId) {
    return _callbacks.putIfAbsent(fnId, () => PluginCallback(this, fnId));
  }

  /// 按本次 hookCalls 对齐槽位：
  ///   * 新出现的槽位补一个（kind 取自 hookCalls）；
  ///   * 变短的槽位从尾部销毁，并跑它挂着的 cleanup（React 的卸载语义）；
  ///   * kind 变了直接抛——hook 顺序不稳定是插件的 bug，不能静默吞掉。
  void _reconcile(RenderResponse response) {
    final List<HookCall> calls = response.hookCalls;
    if (calls.length < slots.length) {
      for (var i = slots.length - 1; i >= calls.length; i--) {
        final HookSlot slot = slots.removeAt(i);
        if (_deps.length > i) {
          _deps.removeAt(i);
        }
        final void Function()? cleanup = slot.cleanup;
        slot.cleanup = null;
        slot.initialized = false;
        cleanup?.call();
      }
    }
    for (var i = 0; i < calls.length; i++) {
      final HookCall call = calls[i];
      final HookKind? kind = call.hookKind;
      if (kind == null) {
        continue;
      }
      if (i >= slots.length) {
        slots.add(HookSlot(kind));
      } else if (slots[i].kind != kind) {
        throw StateError(
          '插件 $pluginId 的 hook 顺序不稳定：第 $i 个槽上次是 '
          '${slots[i].kind}，本次是 $kind（${response.componentPath}）。'
          'hook 不能放在条件分支或循环里。',
        );
      }
      final HookSlot slot = slots[i];
      // 内核返回的 value 是「这次实际交给 JS 的值」，也就是槽位应该持有的值：
      //   * hasValue=false 表示内核没用历史（首渲染、或 useMemo/useRef 现算），
      //     这时必须把 call.value 写回，否则下次又会重算；
      //   * hasValue=true 表示内核用的就是宿主给的值，写不写都一样。
      if (!slot.initialized || !call.hasValue) {
        slot.value = call.value;
        slot.initialized = true;
      }
      while (_deps.length <= i) {
        _deps.add(null);
      }
      _deps[i] = call.deps;
    }
    // 尾部补齐 deps 长度，保证下一次请求的 hookDeps 与 hookValues 等长。
    while (_deps.length < slots.length) {
      _deps.add(null);
    }
    if (_deps.length > slots.length) {
      _deps.removeRange(slots.length, _deps.length);
    }
  }

  /// 销毁全部槽位并跑挂起的 cleanup（组件卸载时调用）。
  void dispose() {
    if (_disposed) {
      return;
    }
    _disposed = true;
    for (final HookSlot slot in slots) {
      final void Function()? cleanup = slot.cleanup;
      slot.cleanup = null;
      cleanup?.call();
    }
    slots.clear();
    _deps.clear();
    _callbacks.clear();
  }

  static List<HookCall> _parseCalls(Object? raw) {
    final List<HookCall> out = <HookCall>[];
    if (raw is List) {
      for (final Object? item in raw) {
        if (item is Map) {
          out.add(HookCall.fromJson(Map<String, dynamic>.from(item)));
        }
      }
    }
    return out;
  }

  static List<EffectRequest> _parseEffects(Object? raw) {
    final List<EffectRequest> out = <EffectRequest>[];
    if (raw is List) {
      for (final Object? item in raw) {
        if (item is Map) {
          out.add(EffectRequest.fromJson(Map<String, dynamic>.from(item)));
        }
      }
    }
    return out;
  }
}

/// 把任意 Dart 值压成可 JSON 化的形状。
///
/// 函数（Dart 闭包）不能过 JSON：标记成 {"$dartFn": true}，让内核知道
/// 「这个 prop 是宿主侧行为」，不会被误当成数据渲染。
Object? jsonSafe(Object? value) {
  if (value == null || value is num || value is bool || value is String) {
    return value;
  }
  if (value is PluginCallback) {
    return <String, dynamic>{'__fn': value.fnId};
  }
  if (value is Function) {
    return <String, dynamic>{'\u0024dartFn': true};
  }
  if (value is Ref) {
    return <String, dynamic>{'current': jsonSafe(value.current)};
  }
  if (value is List) {
    return <Object?>[for (final Object? item in value) jsonSafe(item)];
  }
  if (value is Map) {
    final Map<String, dynamic> out = <String, dynamic>{};
    value.forEach((Object? key, Object? item) {
      out['$key'] = jsonSafe(item);
    });
    return out;
  }
  // 其他自定义对象：交给 toString，避免整帧因一个 prop 失败。
  return value.toString();
}

/// 内核里的一个函数 prop，在 Dart 侧的可调用镜像。
///
/// 直接 call(...) 会异步发 plugin/invoke 回去；返回 Future，
/// 因为跨进程调用本来就不是同步的（内核在另一个线程/进程）。
class PluginCallback {
  const PluginCallback(this.bridge, this.fnId);

  final PluginRenderBridge bridge;

  /// 内核函数表里的 id（fn:3）。
  final String fnId;

  /// 调用内核里的函数。参数与返回值都会走 JSON。
  Future<dynamic> call([List<Object?> args = const <Object?>[]]) {
    return bridge.invokeCallback(fnId, args);
  }

  /// 单参数调用的简写（React 回调大多是 (event) => ...）。
  Future<dynamic> callWith(Object? arg) {
    return bridge.invokeCallback(fnId, <Object?>[arg]);
  }

  @override
  bool operator ==(Object other) =>
      other is PluginCallback &&
      other.fnId == fnId &&
      identical(other.bridge, bridge);

  @override
  int get hashCode => Object.hash(fnId, identityHashCode(bridge));

  @override
  String toString() => 'PluginCallback($fnId)';
}

/// 带事件数据的一次性回调镜像：命中层把「这次是什么事件、带什么值」塞进来，
/// 由 [PluginSlotHost] 的派发逻辑原样调用，事件对象在 [callWith] 里合并。
///
/// 为什么不改 PluginSlotHost：它按 `payload is PluginCallback` 决定怎么派发并
/// 在回调完成后重渲染，这里只要保持那个类型，事件数据就能跟着走。
class PluginEventCallback extends PluginCallback {
  PluginEventCallback(PluginCallback inner, this.event)
      : super(inner.bridge, inner.fnId);

  /// 本次事件的事实：type / target.value / target.checked / key / shiftKey …
  final Map<String, dynamic> event;

  @override
  Future<dynamic> callWith(Object? arg) {
    final Map<String, dynamic> merged = <String, dynamic>{};
    if (arg is Map) {
      arg.forEach((Object? key, Object? value) {
        merged['$key'] = value;
      });
    }
    merged.addAll(event);
    return bridge.invokeCallback(fnId, <Object?>[merged]);
  }
}

/// 内核 hook 名字 -> 运行时 [HookKind]；未知返回 null。
HookKind? hookKindOf(String kind) {
  switch (kind) {
    case 'useState':
      return HookKind.state;
    case 'useReducer':
      return HookKind.reducer;
    case 'useEffect':
      return HookKind.effect;
    case 'useLayoutEffect':
      return HookKind.layoutEffect;
    case 'useMemo':
      return HookKind.memo;
    case 'useCallback':
      return HookKind.callback;
    case 'useRef':
      return HookKind.ref;
    case 'useContext':
      return HookKind.context;
    default:
      return null;
  }
}