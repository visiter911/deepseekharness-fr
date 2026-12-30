import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../dsh/client.dart';
import '../../dsh/models.dart';

/// 设置数据的读写中枢。
///
/// 原版每个字段都是一个独立的 configForms 表单，各自持有 revision 并
/// 通过 `settings/update` 做 CAS 写回。这里沿用同一套语义，只是把
/// 「读一次 describe、按 ns.key 存值、写时带 expectedRevision」集中到
/// 这个类里，各 section 只管展示。
///
/// 为什么不每个 section 自己 load：原版 4 个 section 共享同一份 setting
/// 文档，重复 load 会让 revision 交错、触发大量 `settings/conflict`。
class SettingsData extends ChangeNotifier {
  SettingsData(this.client);

  final DshClient client;

  /// ns -> describe 返回的命名空间视图。
  final Map<String, Map<String, dynamic>> _views = {};

  /// 本地乐观值：`ns.key` -> 值；写回成功后清掉。
  final Map<String, Object?> _draft = {};

  bool loading = true;
  String? error;

  /// dispose 之后在途的 `settings/describe` / `settings/update` / `settings/mutate`
  /// 仍可能返回：本类继承 ChangeNotifier，dispose 后调用 notifyListeners() 会触发
  /// 「A SettingsData was used after being disposed」（debug 断言）。所以所有通知都
  /// 走 [_notify]，异步返回后也先看 [_disposed] 再改状态（审计 #22）。
  bool _disposed = false;

  void _notify() {
    if (_disposed) return;
    notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }

  Map<String, dynamic> viewOf(String ns) =>
      _views[ns] ?? const <String, dynamic>{};

  Map<String, dynamic> dictOf(String ns) =>
      asMap(asMap(viewOf(ns)['schema'])['dict']);

  bool hasNs(String ns) => _views.containsKey(ns);

  /// 字段当前值：草案优先，其次服务端。
  Object? valueOf(String ns, String key) {
    final id = '$ns.$key';
    if (_draft.containsKey(id)) return _draft[id];
    return asMap(viewOf(ns)['value'])[key];
  }

  String stringOf(String ns, String key, [String fallback = '']) {
    final v = valueOf(ns, key);
    return v is String ? v : fallback;
  }

  int intOf(String ns, String key, int fallback) {
    final v = valueOf(ns, key);
    if (v is int) return v;
    if (v is num) return v.toInt();
    return fallback;
  }

  bool boolOf(String ns, String key, [bool fallback = false]) {
    final v = valueOf(ns, key);
    return v is bool ? v : fallback;
  }

  /// 该字段是否被用户覆盖过（原版用它显示「已覆盖 / 恢复默认」）。
  bool overridden(String ns, String key) {
    final user = viewOf(ns)['user'];
    if (user is! Map) return false;
    return user.containsKey(key);
  }

  Future<void> load() async {
    loading = true;
    error = null;
    _notify();
    try {
      final v = await client.rpc('settings/describe', const {});
      if (_disposed) return;
      _views.clear();
      for (final item in (v['namespaces'] as List? ?? const [])) {
        final m = asMap(item);
        final ns = m['ns'];
        if (ns is String && ns.isNotEmpty) _views[ns] = m;
      }
      _draft.clear();
      loading = false;
    } catch (e) {
      if (_disposed) return;
      loading = false;
      error = e.toString();
    }
    _notify();
  }

  /// 一次写多个键（同一条 `settings/mutate`、同一个 expectedRevision）。
  ///
  /// 为什么需要：原版辅助模型选择器一次改的是**一组**路径（例如自动切固定要
  /// 同时写 `model`/`provider`/`model_id`，清推理等级要 `unset`），
  /// `save()` 的「一次一个键」会拆成多次 revision 递增的写，中途失败就留下半套状态。
  /// 这里整组一并发，失败时**整组回滚本地草案**（不把失败当成功）。
  ///
  /// **为什么必须是 `settings/mutate` 而不是 `settings/update`**：
  /// 内核的 update 是 **merge** 语义（`SettingsStore::Update` 只把 patch 深合并进
  /// user 层），下发 `null` 只会把 `null` 原样写进用户层——既不删键、也不回落
  /// 默认值，schema 校验还会因为类型不符而拒绝。真正的「恢复默认 / 清用户值」
  /// 只有 mutate 的 `{op:'unset', path:[key]}` 能做到（内核 `UnsetAtPath` 会
  /// `EraseKey`）。所以：
  ///   * [patch] 的每一项 → `{op:'set', path:[key], value:v}`
  ///   * [unset] 的每一项 → `{op:'unset', path:[key]}`
  ///
  /// 内核两趟执行（先全量校验、再改副本），因此整组**原子**：任意一条非法都
  /// 不留半截状态。成功时返回值就是 namespace 视图本体（与 describe 同形），
  /// 直接覆盖 `_views` 并清掉对应草案即可，不必再重拉一次 describe。
  Future<String?> saveMany(
    String ns,
    Map<String, Object?> patch, {
    Set<String> unset = const <String>{},
  }) async {
    final rev = asInt(viewOf(ns)['revision']);
    final ids = <String>[
      for (final k in patch.keys) '$ns.$k',
      for (final k in unset) '$ns.$k',
    ];
    final before = <String, Object?>{};
    for (final id in ids) {
      before[id] = _draft[id];
    }
    for (final k in patch.keys) {
      _draft['$ns.$k'] = patch[k];
    }
    for (final k in unset) {
      _draft.remove('$ns.$k');
    }
    _notify();
    try {
      final ops = <Map<String, dynamic>>[
        for (final e in patch.entries)
          <String, dynamic>{
            'op': 'set',
            'path': <String>[e.key],
            'value': e.value,
          },
        for (final k in unset)
          <String, dynamic>{
            'op': 'unset',
            'path': <String>[k],
          },
      ];
      final view = await client.rpc('settings/mutate', {
        'ns': ns,
        'ops': ops,
        'expectedRevision': rev,
      });
      if (_disposed) return null;
      final name = view['ns'];
      if (name is String) _views[name] = view;
      for (final id in ids) {
        _draft.remove(id);
      }
      _notify();
      return null;
    } catch (e) {
      if (_disposed) return e.toString();
      // 整组回滚：失败不能留下一半新值。
      for (final id in ids) {
        final old = before[id];
        if (old == null) {
          _draft.remove(id);
        } else {
          _draft[id] = old;
        }
      }
      _notify();
      final msg = e.toString();
      if (msg.contains('settings/conflict')) unawaited(load());
      return msg;
    }
  }

  Future<String?> save(String ns, String key, Object? value) async {
    final id = '$ns.$key';
    final rev = asInt(viewOf(ns)['revision']);
    _draft[id] = value;
    _notify();
    try {
      final view = await client.rpc('settings/update', {
        'ns': ns,
        'patch': {key: value},
        'expectedRevision': rev,
      });
      if (_disposed) return null;
      final name = view['ns'];
      if (name is String) _views[name] = view;
      _draft.remove(id);
      _notify();
      return null;
    } catch (e) {
      if (_disposed) return e.toString();
      _draft.remove(id);
      _notify();
      final msg = e.toString();
      if (msg.contains('settings/conflict')) unawaited(load());
      return msg;
    }
  }

  /// 一次 `settings/update` 写多个键（同一条 patch、同一个 expectedRevision）。
  ///
  /// 内核 `SettingsStore::Update` 对 patch 做一次浅合并 + 一次 Commit —— 整份 patch
  /// 一次生效，不会出现「第一个键已落库、第二个键失败」的半提交（审计 #49：models
  /// 的 providers 与 default_provider 必须同进同退）。失败时整组回滚本地草案。
  Future<String?> savePatch(String ns, Map<String, Object?> patch) async {
    if (patch.isEmpty) return null;
    final ids = <String>[for (final k in patch.keys) '$ns.$k'];
    final before = <String, Object?>{};
    for (final id in ids) {
      before[id] = _draft[id];
    }
    final rev = asInt(viewOf(ns)['revision']);
    for (final k in patch.keys) {
      _draft['$ns.$k'] = patch[k];
    }
    _notify();
    try {
      final view = await client.rpc('settings/update', {
        'ns': ns,
        'patch': patch,
        'expectedRevision': rev,
      });
      if (_disposed) return null;
      final name = view['ns'];
      if (name is String) _views[name] = view;
      for (final id in ids) {
        _draft.remove(id);
      }
      _notify();
      return null;
    } catch (e) {
      if (_disposed) return e.toString();
      for (final id in ids) {
        final old = before[id];
        if (old == null) {
          _draft.remove(id);
        } else {
          _draft[id] = old;
        }
      }
      _notify();
      final msg = e.toString();
      if (msg.contains('settings/conflict')) unawaited(load());
      return msg;
    }
  }
}
