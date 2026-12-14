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
    notifyListeners();
    try {
      final v = await client.rpc('settings/describe', const {});
      _views.clear();
      for (final item in (v['namespaces'] as List? ?? const [])) {
        final m = asMap(item);
        final ns = m['ns'];
        if (ns is String && ns.isNotEmpty) _views[ns] = m;
      }
      _draft.clear();
      loading = false;
    } catch (e) {
      loading = false;
      error = e.toString();
    }
    notifyListeners();
  }

  /// 写回一个字段。
  ///
  /// revision 来自当前视图；内核 CAS 拒绝时（`settings/conflict`）重拉一次，
  /// 让用户看到最新值而不是卡在旧 revision 上反复失败。
  Future<String?> save(String ns, String key, Object? value) async {
    final id = '$ns.$key';
    final rev = asInt(viewOf(ns)['revision']);
    _draft[id] = value;
    notifyListeners();
    try {
      final view = await client.rpc('settings/update', {
        'ns': ns,
        'patch': {key: value},
        'expectedRevision': rev,
      });
      final name = view['ns'];
      if (name is String) _views[name] = view;
      _draft.remove(id);
      notifyListeners();
      return null;
    } catch (e) {
      _draft.remove(id);
      notifyListeners();
      final msg = e.toString();
      if (msg.contains('settings/conflict')) unawaited(load());
      return msg;
    }
  }
}
