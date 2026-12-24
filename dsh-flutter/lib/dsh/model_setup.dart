/// 判定「远程内核是否已配好模型」（纯函数，便于单测）。
///
/// 为什么不能只认旧的 `llm` / `models`：当前 host（0.4）的模型配置改成
///   * `llm-pi-ai`（provider 列表 / 模型目录）
///   * `llm-deepseek`（DeepSeek provider）
///   * `agent-default-model`（会话默认模型）
/// 旧版的 `llm.base_url`、`models.providers` 已不存在。只认旧命名空间会把
/// 「其实已配好」的环境当成「没配」，弹出引导页，而引导页的 settings/update
/// 又会因为命名空间不存在被 host 拒绝。
///
/// 这里只做**兼容性检测**：任意命名空间里看到有效配置就算已配好，不重做设置模型。
library;

/// 判定结果。
class ModelSetupStatus {
  const ModelSetupStatus({required this.configured, this.source});

  /// true = 已配好，不需要引导。
  final bool configured;

  /// 命中的命名空间 id（排障用）；未命中为 null。
  final String? source;

  @override
  String toString() => 'ModelSetupStatus(configured: $configured, source: $source)';
}

bool _filled(Object? x) =>
    (x is String && x.trim().isNotEmpty) ||
    (x is List && x.isNotEmpty) ||
    (x is Map && x.isNotEmpty);

/// 从 `settings/describe` 的返回体判断是否已配好模型。
ModelSetupStatus checkModelSetup(Map<String, dynamic> describe) {
  final List<Object?> nsList =
      (describe['namespaces'] as List<Object?>?) ?? const <Object?>[];
  for (final Object? item in nsList) {
    if (item is! Map) continue;
    final Map<String, dynamic> ns = item.cast<String, dynamic>();
    final String id = (ns['ns'] as String?) ?? '';
    final Object? raw = ns['value'];
    final Map<String, dynamic> v =
        raw is Map ? raw.cast<String, dynamic>() : <String, dynamic>{};

    switch (id) {
      case 'llm':
        if (_filled(v['base_url'])) return ModelSetupStatus(configured: true, source: id);
      case 'models':
        if (_filled(v['providers'])) return ModelSetupStatus(configured: true, source: id);
      case 'llm-pi-ai':
      case 'llm-deepseek':
        for (final String k in <String>['providers', 'models', 'profiles']) {
          if (_filled(v[k])) return ModelSetupStatus(configured: true, source: id);
        }
        // 真实 0.4 host 的 llm-deepseek 用的是 **camelCase `baseURL`**（实测），
        // 不是 base_url；两个都留，兼容两种写法。
        for (final String k in <String>['baseURL', 'base_url', 'model', 'endpoint']) {
          if (_filled(v[k])) return ModelSetupStatus(configured: true, source: id);
        }
      case 'agent-default-model':
        for (final String k in <String>['model', 'default', 'value']) {
          if (_filled(v[k])) return ModelSetupStatus(configured: true, source: id);
        }
    }
  }
  return const ModelSetupStatus(configured: false);
}

/// 便捷包装（旧调用点语义：true = 需要引导）。
bool needsModelSetup(Map<String, dynamic> describe) =>
    !checkModelSetup(describe).configured;