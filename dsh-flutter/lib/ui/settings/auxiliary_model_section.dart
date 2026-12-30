/// 辅助模型设置（0.4）：共用默认 + 「会话标题」任务的模型与推理等级。
///
/// 上游依据（`dsh-v0.4.0-alpha.1`）：
///   * `packages/client/ui-settings-models/src/client/AuxiliaryModels.tsx`；
///   * 同包 `locales.ts` 的 auxiliary* / sessionTitleModel / modelReasoning 文案；
///   * `packages/llm/auxiliary-model/README.zh.md`。
///
/// 数据面（内核 `dsh-core-cpp/src/settings/endpoints.cc:450-518`）：
///   * `auxiliary-model`：`model` union(automatic|fixed)、`provider`、`model_id`
///     （fixed 时使用）、`candidates`（"provider/model" 文本数组）、
///     `reasoningEffort`（空/none/low/medium/high）；
///   * `auxiliary-model-session-title`：`model` union(auxiliary|primary|fixed)、
///     `provider`、`model_id`、`reasoningEffort`（空 = 模型最低档）。
///
/// **移动端布局差异**（原版是模型页里的一张卡 + 各插件自己的任务行）：手机没有
/// 插件设置页，所以把共用默认与唯一已消费的任务「会话标题」都放在设置 → 模型页。
/// 三个未实现的实验任务（翻译 / 时间线报告 / 自动审查）内核**不注册**对应
/// namespace（`endpoints.cc:492-494` 明写不注册），这里也不画空行。
library;

import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../dsh/models.dart' show ModelOption;
import '../../dsh/theme.dart';
import 'settings_data.dart';
import 'settings_rows.dart' show SettingsSelector;

/// 两个 namespace 的键名（与内核 schema 逐字一致）。
class AuxiliaryNamespaces {
  const AuxiliaryNamespaces._();

  /// 共用默认（原版 `@deepseek-ai/dsh-auxiliary-model` 的 Config）。
  static const String shared = 'auxiliary-model';

  /// 会话标题任务（原版行 id `auxiliary-model-session-title`）。
  static const String sessionTitle = 'auxiliary-model-session-title';
}

/// 上游 `locales.ts` 的同键中文（只列本 section 用到的）。
class AuxiliaryLabels {
  const AuxiliaryLabels._();

  static const String auxiliaryModels = '辅助模型';
  static const String defaultModel = '默认辅助模型';
  static const String automatic = '自动';
  static const String useDefault = '使用辅助模型';
  static const String primary = '使用主模型';
  static const String defaultLabel = '默认';
  static const String unavailable = '不可用';
  static const String sessionTitleModel = '标题总结模型';
  static const String automaticHint = '按配置顺序选择第一个可用的模型。如果都不可用，就使用主模型。';
  static const String hint =
      '辅助模型用于生成会话标题、自动审查等任务。你可以在对应插件的设置里为某项任务单独选模型。';
  static const String conflict = '模型设置已在其他地方更改，请重新加载以查看最新值。';
  static const String partial = '部分模型不可用';
  static const String unconfirmed = '无法确认是否已保存，请重新加载设置后再试';
  static const String retry = '重试';
  static const String modelReasoning = '推理等级';
  static String defaultLevel(String mode) => '默认（$mode）';
  static const String applying = '正在应用…';
  static const String custom = '自定义';
  static const String fixed = '固定';
  static const String addCandidate = '添加候选';
  /// 候选行的显示：`provider/model`，目录里没有该路由时带「不可用」。
  static String candidateLine(String key, bool known) =>
      known ? key : '$key · $unavailable';

  static const String moveUp = '上移';
  static const String moveDown = '下移';
  static const String remove = '移除';
}

/// 一个模型路由（原版 `Route = {provider, model}`）。
class ModelRouteKey {
  const ModelRouteKey({required this.provider, required this.model});

  final String provider;
  final String model;

  /// 原版 `keyOf`：路由归一成 `provider/model` 文本（candidates 同一口径）。
  String get key => '$provider/$model';

  static ModelRouteKey? parse(String key) {
    final idx = key.indexOf('/');
    if (idx <= 0 || idx == key.length - 1) return null;
    return ModelRouteKey(
      provider: key.substring(0, idx),
      model: key.substring(idx + 1),
    );
  }

  @override
  bool operator ==(Object other) =>
      other is ModelRouteKey && other.provider == provider && other.model == model;

  @override
  int get hashCode => Object.hash(provider, model);
}

/// 推理等级的合法取值（内核 schema 的 union；空串 = 未指定）。
const List<String> kAuxiliaryEfforts = <String>['', 'none', 'low', 'medium', 'high'];

/// 推理等级在菜单里的显示名。空串那一项的显示随上下文：共用行是「默认」，
/// 任务行是「默认（最低档）」（原版 `auxiliaryDefault` / `retryModeDefault`）。
String effortLabel(String value, {required String emptyLabel}) {
  if (value.isEmpty) return emptyLabel;
  return value;
}

/// 候选列表排序操作（原版 candidates 是有序数组，增删改序都是整体替换）。
List<String> moveCandidateUp(List<String> list, int index) {
  if (index <= 0 || index >= list.length) return list;
  final next = List<String>.from(list);
  next[index - 1] = list[index];
  next[index] = list[index - 1];
  return next;
}

List<String> moveCandidateDown(List<String> list, int index) {
  if (index < 0 || index >= list.length - 1) return list;
  final next = List<String>.from(list);
  next[index + 1] = list[index];
  next[index] = list[index + 1];
  return next;
}

/// 追加候选：同一路由只留一次（与原版「已列过的不重复」同一口径）。
List<String> addCandidate(List<String> list, String key) {
  if (key.isEmpty || list.contains(key)) return list;
  return <String>[...list, key];
}

List<String> removeCandidate(List<String> list, int index) {
  if (index < 0 || index >= list.length) return list;
  return <String>[
    for (var i = 0; i < list.length; i++)
      if (i != index) list[i],
  ];
}

/// 共用默认当前状态的读取结果（原版 `preference(schema, namespace)`）。
class SharedAuxiliaryState {
  const SharedAuxiliaryState({
    required this.fixed,
    required this.provider,
    required this.modelId,
    required this.candidates,
    required this.effort,
  });

  /// true = fixed（用户选了具体路由）；false = automatic。
  final bool fixed;
  final String provider;
  final String modelId;
  final List<String> candidates;
  final String effort;

  ModelRouteKey? get route =>
      (provider.isEmpty || modelId.isEmpty)
          ? null
          : ModelRouteKey(provider: provider, model: modelId);
}

SharedAuxiliaryState readSharedAuxiliary(SettingsData data) {
  final ns = AuxiliaryNamespaces.shared;
  final rawCandidates = data.valueOf(ns, 'candidates');
  final candidates = rawCandidates is List
      ? rawCandidates.whereType<String>().toList(growable: false)
      : const <String>[];
  return SharedAuxiliaryState(
    fixed: data.stringOf(ns, 'model', 'automatic') == 'fixed',
    provider: data.stringOf(ns, 'provider'),
    modelId: data.stringOf(ns, 'model_id'),
    candidates: candidates,
    effort: data.stringOf(ns, 'reasoningEffort'),
  );
}

/// 切到「固定」时要一并写入的字段（原版选择器一次写一组路径）。
///
/// 只选方式时保留已有 provider/model_id（用户可能刚选好再回头切自动）；
/// 选具体路由时两者一起写。
Map<String, Object?> fixedRoutePatch(ModelRouteKey? route) {
  final patch = <String, Object?>{'model': 'fixed'};
  if (route != null) {
    patch['provider'] = route.provider;
    patch['model_id'] = route.model;
  }
  return patch;
}

/// 会话标题任务的当前状态（原版 `preference(..., task)`）。
class SessionTitleState {
  const SessionTitleState({
    required this.mode,
    required this.provider,
    required this.modelId,
    required this.effort,
  });

  /// auxiliary / primary / fixed。
  final String mode;
  final String provider;
  final String modelId;
  final String effort;
}

SessionTitleState readSessionTitleAuxiliary(SettingsData data) {
  final ns = AuxiliaryNamespaces.sessionTitle;
  final mode = data.stringOf(ns, 'model', 'auxiliary');
  return SessionTitleState(
    mode: (mode == 'primary' || mode == 'fixed') ? mode : 'auxiliary',
    provider: data.stringOf(ns, 'provider'),
    modelId: data.stringOf(ns, 'model_id'),
    effort: data.stringOf(ns, 'reasoningEffort'),
  );
}

/// 目录里可用的路由（原版 `routes`：`provider/model` -> 模型行）。
class ModelCatalogRoutes {
  const ModelCatalogRoutes(this.byKey);

  final Map<String, ModelOption> byKey;

  bool has(ModelRouteKey? r) => r != null && byKey.containsKey(r.key);

  /// 菜单分组：[provider 名, 该 provider 下的模型]。
  List<(String, List<ModelOption>)> groups() {
    final order = <String, List<ModelOption>>{};
    for (final m in byKey.values) {
      final provider = m.provider;
      (order[provider] ??= <ModelOption>[]).add(m);
    }
    return <(String, List<ModelOption>)>[
      for (final e in order.entries)
        (e.value.first.providerName.isEmpty ? e.key : e.value.first.providerName, e.value),
    ];
  }

  static ModelCatalogRoutes fromOptions(List<ModelOption> options) {
    final map = <String, ModelOption>{};
    for (final m in options) {
      if (m.id.isEmpty || m.provider.isEmpty) continue;
      map[ModelRouteKey(provider: m.provider, model: m.id).key] = m;
    }
    return ModelCatalogRoutes(map);
  }
}

/// 保存失败时按内核错误码挑一句文案（原版 `outcome.kind` 三分支）。
String auxiliarySaveErrorText(String error) {
  if (error.contains('settings/conflict')) return AuxiliaryLabels.conflict;
  return AuxiliaryLabels.unconfirmed;
}
/// 辅助模型 section（设置 → 模型页里的一段）。
///
/// 结构（原版 `AuxiliaryModels.tsx`）：
///   * 卡头「辅助模型」+ `auxiliaryHint` 说明；
///   * 共用行「默认辅助模型」：自动/固定（固定时选 provider + model）与推理等级；
///   * 任务行「标题总结模型」：使用辅助模型/使用主模型/固定（provider + model）
///     与推理等级（空 = 最低档）；
///   * `candidates` 有序列表（添加/移除/上移/下移）；
///   * 失败/冲突行、模型不可用提示、重试。
class AuxiliaryModelSection extends StatefulWidget {
  const AuxiliaryModelSection({
    super.key,
    required this.pal,
    required this.data,
    required this.models,
    this.onChanged,
  });

  final DshPalette pal;
  final SettingsData data;

  /// 模型目录（`client.modelOptions`；空表时不给可选项，只显示已存值/不可用）。
  final List<ModelOption> models;

  /// 保存成功后的回调（页面据此重建）。
  final VoidCallback? onChanged;

  @override
  State<AuxiliaryModelSection> createState() => _AuxiliaryModelSectionState();
}

/// 外层只做一件事：订阅 [SettingsData]。
///
/// 设置页是「先画壳、再异步 `settings/describe`」：首帧 `hasNs` 全假，若这一层
/// 不订阅，加载完成后整段就停在 `SizedBox.shrink()`（真机上表现为「辅助模型
/// 设置不出现」）。这**不是**测试专属问题——同一个缺陷此前已修过一次 body。
class _AuxiliaryModelSectionState extends State<AuxiliaryModelSection> {
  @override
  void initState() {
    super.initState();
    widget.data.addListener(_onData);
  }

  @override
  void didUpdateWidget(AuxiliaryModelSection oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.data, widget.data)) {
      oldWidget.data.removeListener(_onData);
      widget.data.addListener(_onData);
    }
  }

  @override
  void dispose() {
    widget.data.removeListener(_onData);
    super.dispose();
  }

  void _onData() {
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final ws = widget;
    final shared = ws.data.hasNs(AuxiliaryNamespaces.shared);
    final task = ws.data.hasNs(AuxiliaryNamespaces.sessionTitle);
    if (!shared && !task) return const SizedBox.shrink();
    return AuxiliaryModelSectionBody(
      pal: ws.pal,
      data: ws.data,
      models: ws.models,
      onChanged: ws.onChanged,
    );
  }
}

/// section 本体（可独立测试：不读 InheritedWidget，只吃入参）。
class AuxiliaryModelSectionBody extends StatefulWidget {
  const AuxiliaryModelSectionBody({
    super.key,
    required this.pal,
    required this.data,
    required this.models,
    this.onChanged,
  });

  final DshPalette pal;
  final SettingsData data;
  final List<ModelOption> models;
  final VoidCallback? onChanged;

  @override
  State<AuxiliaryModelSectionBody> createState() =>
      _AuxiliaryModelSectionBodyState();
}

class _AuxiliaryModelSectionBodyState extends State<AuxiliaryModelSectionBody> {
  /// 正在保存的 ns（原版 `writes` 的 saving 态）。
  final Set<String> _saving = <String>{};

  /// 每个 ns 的失败文案（原版 `writes` 的 failed 态）。
  final Map<String, String> _errors = <String, String>{};

  /// 订阅 [SettingsData]：`load()` / `saveMany()` 完成时的 `notifyListeners`
  /// 必须让本段重建，否则首帧（`hasNs` 全假）读到的空视图会一直留在屏上——
  /// 设置页是「先画壳、再异步读 describe」，不订阅就永远停在无内容态。
  @override
  void initState() {
    super.initState();
    widget.data.addListener(_onData);
  }

  @override
  void didUpdateWidget(AuxiliaryModelSectionBody oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.data, widget.data)) {
      oldWidget.data.removeListener(_onData);
      widget.data.addListener(_onData);
    }
  }

  @override
  void dispose() {
    widget.data.removeListener(_onData);
    super.dispose();
  }

  void _onData() {
    if (mounted) setState(() {});
  }

  ModelCatalogRoutes get _routes =>
      ModelCatalogRoutes.fromOptions(widget.models);

  Future<void> _write(
    String ns,
    Map<String, Object?> patch, {
    Set<String> unset = const <String>{},
  }) async {
    setState(() {
      _saving.add(ns);
      _errors.remove(ns);
    });
    final String? err = await widget.data.saveMany(ns, patch, unset: unset);
    if (!mounted) return;
    setState(() {
      _saving.remove(ns);
      // 失败不当成功：保留错误行，本地值由 SettingsData 回滚。
      if (err != null) _errors[ns] = auxiliarySaveErrorText(err);
    });
    if (err == null) widget.onChanged?.call();
  }

  @override
  Widget build(BuildContext context) {
    final pal = widget.pal;
    final data = widget.data;
    final routes = _routes;
    final shared = readSharedAuxiliary(data);
    final task = readSessionTitleAuxiliary(data);
    final failures = <String, String>{..._errors};
    final writing = _saving.isNotEmpty;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        Text(AuxiliaryLabels.auxiliaryModels,
            style: TextStyle(
                fontSize: 15,
                height: 22 / 15,
                fontWeight: FontWeight.w600,
                color: pal.labelPrimary)),
        const SizedBox(height: 4),
        Text(AuxiliaryLabels.hint,
            style: TextStyle(
                fontSize: 12,
                height: 18 / 12,
                color: pal.labelTertiary)),
        const SizedBox(height: 10),
        if (data.hasNs(AuxiliaryNamespaces.shared)) ...[
          _rowLabel(pal, AuxiliaryLabels.defaultModel),
          _sharedControls(pal, routes, shared),
          if (failures.containsKey(AuxiliaryNamespaces.shared))
            _errorLine(pal, failures[AuxiliaryNamespaces.shared]!),
          const SizedBox(height: 12),
          _candidatesEditor(pal, routes, shared),
          const SizedBox(height: 12),
        ],
        if (data.hasNs(AuxiliaryNamespaces.sessionTitle)) ...[
          _rowLabel(pal, AuxiliaryLabels.sessionTitleModel),
          _taskControls(pal, routes, task),
          if (failures.containsKey(AuxiliaryNamespaces.sessionTitle))
            _errorLine(pal, failures[AuxiliaryNamespaces.sessionTitle]!),
        ],
        if (writing) ...[
          const SizedBox(height: 6),
          Text(AuxiliaryLabels.applying,
              style: TextStyle(
                  fontSize: 11,
                  height: 16 / 11,
                  color: pal.labelTertiary)),
        ],
      ],
    );
  }
  Widget _rowLabel(DshPalette pal, String text) => Padding(
    padding: const EdgeInsets.only(bottom: 6),
    child: Text(text,
        style: TextStyle(
            fontSize: 13,
            height: 20 / 13,
            fontWeight: FontWeight.w500,
            color: pal.labelPrimary)),
  );

  Widget _errorLine(DshPalette pal, String text) => Padding(
    padding: const EdgeInsets.only(top: 6),
    child: Text(text,
        style: TextStyle(
            fontSize: 12,
            height: 18 / 12,
            color: DshColors.error)),
  );

  /// 推理等级下拉：空 + none/low/medium/high；空项文案随上下文。
  Widget _effortSelector(
    DshPalette pal, {
    required String ns,
    required String value,
    required String emptyLabel,
    required List<String> allowed,
  }) {
    final options = <(String, String)>[
      for (final e in allowed) (e, effortLabel(e, emptyLabel: emptyLabel)),
    ];
    return SettingsSelector<String>(
      pal: pal,
      value: allowed.contains(value) ? value : '',
      label: effortLabel(allowed.contains(value) ? value : '',
          emptyLabel: emptyLabel),
      options: options,
      enabled: !_saving.contains(ns),
      onChanged: (String v) {
        // 空 = 未指定：原版下发 {op:'unset', path:['reasoningEffort']}。
        if (v.isEmpty) {
          unawaited(_write(ns, const <String, Object?>{}, unset: <String>{'reasoningEffort'}));
        } else {
          unawaited(_write(ns, <String, Object?>{'reasoningEffort': v}));
        }
      },
    );
  }

  /// 共用行：自动 / 固定（固定再选 provider + model）+ 推理等级。
  Widget _sharedControls(
    DshPalette pal,
    ModelCatalogRoutes routes,
    SharedAuxiliaryState shared,
  ) {
    const ns = AuxiliaryNamespaces.shared;
    final busy = _saving.contains(ns);
    final invalidFixed = shared.fixed && !routes.has(shared.route);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        Wrap(
          spacing: 8,
          runSpacing: 8,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: <Widget>[
            SettingsSelector<bool>(
              pal: pal,
              value: shared.fixed,
              label: shared.fixed ? AuxiliaryLabels.fixed : AuxiliaryLabels.automatic,
              options: const <(bool, String)>[
                (false, AuxiliaryLabels.automatic),
                (true, AuxiliaryLabels.fixed),
              ],
              enabled: !busy,
              onChanged: (bool fixed) {
                if (!fixed) {
                  // 切回自动：只改 model，provider/model_id 留着（下次切固定还在）。
                  unawaited(_write(ns, const <String, Object?>{'model': 'automatic'}));
                  return;
                }
                final patch = fixedRoutePatch(shared.route);
                unawaited(_write(ns, patch));
              },
            ),
            if (shared.fixed)
              _routeSelector(pal, routes, ns: ns, current: shared.route),
            _effortSelector(
              pal,
              ns: ns,
              value: shared.effort,
              emptyLabel: AuxiliaryLabels.defaultLabel,
              allowed: kAuxiliaryEfforts,
            ),
          ],
        ),
        if (invalidFixed)
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: Text(
              '${AuxiliaryLabels.unavailable} · ${shared.route?.key ?? ''}',
              style: TextStyle(
                  fontSize: 11,
                  height: 16 / 11,
                  color: DshColors.warn),
            ),
          ),
      ],
    );
  }

  /// provider/model 路由下拉（目录按 provider 分组）；已存值不在目录时显示「不可用」。
  Widget _routeSelector(
    DshPalette pal,
    ModelCatalogRoutes routes, {
    required String ns,
    required ModelRouteKey? current,
  }) {
    final missing = current != null && !routes.has(current);
    final options = <(String, String)>[
      for (final g in routes.groups())
        for (final m in g.$2)
          (
            ModelRouteKey(provider: m.provider, model: m.id).key,
            '${m.label} · ${g.$1}',
          ),
    ];
    final known = current == null ? '' : (missing ? '' : current.key);
    return SettingsSelector<String>(
      pal: pal,
      value: known,
      label: current == null
          ? AuxiliaryLabels.custom
          : (missing ? '${AuxiliaryLabels.unavailable} · ${current.key}' : current.key),
      options: options.isEmpty
          ? const <(String, String)>[]
          : options,
      enabled: !_saving.contains(ns) && options.isNotEmpty,
      onChanged: (String key) {
        final route = ModelRouteKey.parse(key);
        if (route == null) return;
        final patch = ns == AuxiliaryNamespaces.shared
            ? fixedRoutePatch(route)
            : <String, Object?>{'model': 'fixed', 'provider': route.provider, 'model_id': route.model};
        unawaited(_write(ns, patch));
      },
    );
  }
  /// 会话标题任务行：使用辅助模型 / 使用主模型 / 固定（provider + model）+ 推理等级。
  Widget _taskControls(
    DshPalette pal,
    ModelCatalogRoutes routes,
    SessionTitleState task,
  ) {
    const ns = AuxiliaryNamespaces.sessionTitle;
    final busy = _saving.contains(ns);
    final fixed = task.mode == 'fixed';
    final route =
        (task.provider.isEmpty || task.modelId.isEmpty)
            ? null
            : ModelRouteKey(provider: task.provider, model: task.modelId);
    final invalidFixed = fixed && !routes.has(route);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        Wrap(
          spacing: 8,
          runSpacing: 8,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: <Widget>[
            SettingsSelector<String>(
              pal: pal,
              value: task.mode,
              label: switch (task.mode) {
                'primary' => AuxiliaryLabels.primary,
                'fixed' => AuxiliaryLabels.fixed,
                _ => AuxiliaryLabels.useDefault,
              },
              options: const <(String, String)>[
                ('auxiliary', AuxiliaryLabels.useDefault),
                ('primary', AuxiliaryLabels.primary),
                ('fixed', AuxiliaryLabels.fixed),
              ],
              enabled: !busy,
              onChanged: (String mode) {
                if (mode == 'fixed') {
                  unawaited(_write(ns, <String, Object?>{
                    'model': 'fixed',
                    if (task.provider.isNotEmpty) 'provider': task.provider,
                    if (task.modelId.isNotEmpty) 'model_id': task.modelId,
                  }));
                  return;
                }
                unawaited(_write(ns, <String, Object?>{'model': mode}));
              },
            ),
            if (fixed) _routeSelector(pal, routes, ns: ns, current: route),
            _effortSelector(
              pal,
              ns: ns,
              value: task.effort,
              // 任务行空串 = 用模型支持的最低档（原版 `retryModeDefault`）。
              emptyLabel: AuxiliaryLabels.defaultLevel('最低档'),
              allowed: kAuxiliaryEfforts,
            ),
          ],
        ),
        if (fixed && invalidFixed)
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: Text(
              '${AuxiliaryLabels.unavailable} · ${route?.key ?? ''}',
              style: TextStyle(
                  fontSize: 11,
                  height: 16 / 11,
                  color: DshColors.warn),
            ),
          ),
      ],
    );
  }

  /// candidates 有序列表：每行路由 + 上移/下移/移除；底下「添加候选」。
  Widget _candidatesEditor(
    DshPalette pal,
    ModelCatalogRoutes routes,
    SharedAuxiliaryState shared,
  ) {
    const ns = AuxiliaryNamespaces.shared;
    final busy = _saving.contains(ns);
    final list = shared.candidates;
    final small = TextStyle(
        fontSize: 12, height: 18 / 12, color: pal.labelSecondary);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        Text('候选（按顺序尝试）',
            style: TextStyle(
                fontSize: 13,
                height: 20 / 13,
                fontWeight: FontWeight.w500,
                color: pal.labelPrimary)),
        const SizedBox(height: 4),
        Text(AuxiliaryLabels.automaticHint,
            style: TextStyle(
                fontSize: 11,
                height: 16 / 11,
                color: pal.labelTertiary)),
        const SizedBox(height: 6),
        for (var i = 0; i < list.length; i++)
          Padding(
            padding: const EdgeInsets.only(bottom: 4),
            child: Row(
              children: <Widget>[
                Expanded(
                  child: Text(
                    AuxiliaryLabels.candidateLine(
                        list[i], routes.byKey.containsKey(list[i])),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: small,
                  ),
                ),
                IconButton(
                  icon: const Icon(Icons.arrow_upward, size: 16),
                  tooltip: AuxiliaryLabels.moveUp,
                  onPressed: (busy || i == 0)
                      ? null
                      : () => unawaited(_write(ns, <String, Object?>{
                              'candidates': moveCandidateUp(list, i),
                            })),
                ),
                IconButton(
                  icon: const Icon(Icons.arrow_downward, size: 16),
                  tooltip: AuxiliaryLabels.moveDown,
                  onPressed: (busy || i == list.length - 1)
                      ? null
                      : () => unawaited(_write(ns, <String, Object?>{
                              'candidates': moveCandidateDown(list, i),
                            })),
                ),
                IconButton(
                  icon: const Icon(Icons.close, size: 16),
                  tooltip: AuxiliaryLabels.remove,
                  onPressed: busy
                      ? null
                      : () => unawaited(_write(ns, <String, Object?>{
                              'candidates': removeCandidate(list, i),
                            })),
                ),
              ],
            ),
          ),
        const SizedBox(height: 4),
        SettingsSelector<String>(
          pal: pal,
          value: '',
          label: AuxiliaryLabels.addCandidate,
          options: <(String, String)>[
            for (final g in routes.groups())
              for (final m in g.$2)
                (
                  ModelRouteKey(provider: m.provider, model: m.id).key,
                  '${m.label} · ${g.$1}',
                ),
          ],
          enabled: !busy && routes.byKey.isNotEmpty,
          onChanged: (String key) => unawaited(
            _write(ns, <String, Object?>{
              'candidates': addCandidate(list, key),
            }),
          ),
        ),
      ],
    );
  }
}