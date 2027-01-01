import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../dsh/client.dart';
import '../../dsh/models.dart';
import '../../dsh/theme.dart';
import '../dsh_switch.dart';
import 'settings_data.dart';
import 'settings_rows.dart';

/// 「上下文压缩」section。
///
/// 内核设置层 `compaction` namespace（`src/settings/endpoints.cc` 的
/// `store->Register("compaction", ...)`）逐字段对应原版 dsh-compaction-basic 0.4 的
/// `BasicCompactionConfig`（`config.ts:44-77` 的 `POLICY_CONFIG_KEYS` /
/// `BASIC_COMPACT_CONFIG_KEYS`）。字段名照抄原版 camelCase。
///
/// 为什么页面上要再做一遍校验：内核 `settings/update` 只做浅合并落盘
/// （`src/settings/store.cc:336-353`），不按 schema 校验值；真正的校验在
/// `ResolveCompactPolicy`（`src/session/compaction.cc`），而自动压缩路径遇到解析
/// 失败是**静默跳过**（`src/core/engine.cc:5515-5516`）——坏配置不报错，只会悄悄
/// 不再压缩。所以写回前按原版 config.ts 的同一组约束先校验，不合法就弹错并**不写**。
///
/// 两个「依赖上下文」的字段（retainRatio / minSummaryTokens）在内核 defaults 里
/// 是缺席的（见 endpoints.cc 的注释）：留空 = 继承原版默认（0.16 / min(16384, maxTokens)），
/// 所以它们的输入框留空时显示 schema 的 default 作为提示；清空后写回是 unset
/// （settings/mutate），不是写空串或 0。
///
/// retainRatio 与 retainTokens 互斥（config.ts:292-294）：两个都填时保存被拒；
/// 清空其中一个再保存，会在同一次 settings/mutate 里 set 一个、unset/清空另一个。
///
/// 所有字段都是本地草稿：文本/开关改动不发 RPC，点页脚「保存」才合成一条
/// settings/mutate 落盘（见 [_CompactionSectionState._saveAll]）。
class CompactionSection extends StatefulWidget {
  const CompactionSection({super.key, required this.pal, required this.client});

  final DshPalette pal;
  final DshClient client;

  @override
  State<CompactionSection> createState() => _CompactionSectionState();
}

enum _CompactionKind { ratio, nonNegativeInt, positiveInt, text }

class _CompactionField {
  const _CompactionField(
    this.key,
    this.title,
    this.hint,
    this.kind,
    this.fallbackDescription,
  );

  /// 页面 key：`summaryToolResultLimits.*` 是嵌套对象里的子字段，其余是顶层字段名。
  final String key;
  final String title;
  final String hint;
  final _CompactionKind kind;

  /// `settings/describe` 里读不到 description 时的兜底文案（与 endpoints.cc 同文）。
  final String fallbackDescription;
}

/// 文本/数字字段，顺序沿用原版 policySchemas。
const List<_CompactionField> _textFields = <_CompactionField>[
  _CompactionField(
    'thresholdRatio',
    '请求压力阈值比例',
    '0.8',
    _CompactionKind.ratio,
    '请求压力阈值比例（窗口比例，默认 0.8）',
  ),
  _CompactionField(
    'headroomTokens',
    '压力安全余量（tokens）',
    '65536',
    _CompactionKind.nonNegativeInt,
    '压力预算的安全余量 tokens（默认 65536）',
  ),
  _CompactionField(
    'retainRatio',
    '尾部保留比例',
    '默认 0.16（留空继承）',
    _CompactionKind.ratio,
    '保留尾部的比例（默认 0.16；仅 retainTail=true 时生效，必须小于 thresholdRatio；与 retainTokens 互斥）',
  ),
  _CompactionField(
    'retainTokens',
    '尾部保留 tokens',
    '空 = 用 retainRatio',
    _CompactionKind.text,
    '保留尾部的固定 tokens（空 = 用 retainRatio；与 retainRatio 互斥；仅 retainTail=true 时生效）',
  ),
  _CompactionField(
    'quoteRatio',
    '引用窗口比例上限',
    '0.16',
    _CompactionKind.ratio,
    '检查点引用近期对话的窗口比例上限（默认 0.16）',
  ),
  _CompactionField(
    'quoteTokens',
    '引用 tokens 上限',
    '32768',
    _CompactionKind.nonNegativeInt,
    '检查点引用近期对话的固定 tokens 上限（默认 32768）',
  ),
  _CompactionField(
    'maxTokens',
    '摘要输出上限（tokens）',
    '空 = 跟随 headroomTokens（65536）',
    _CompactionKind.text,
    '摘要调用的输出上限（空 = 跟随 headroomTokens，即 65536）',
  ),
  _CompactionField(
    'minSummaryTokens',
    '摘要输出下限（tokens）',
    '默认 min(16384, maxTokens)',
    _CompactionKind.positiveInt,
    '摘要请求的输出下限（默认 min(16384, maxTokens)，即 16384；不得大于 maxTokens）',
  ),
  _CompactionField(
    'maxSummaryOmissions',
    '摘要最多省略条数',
    '3',
    _CompactionKind.nonNegativeInt,
    '摘要放不下时最多省略多少条最旧消息（默认 3；0 = 从不省略，直接失败）',
  ),
  _CompactionField(
    'summaryToolResultLimits.thresholdChars',
    '裁剪阈值（字符）',
    '2048',
    _CompactionKind.positiveInt,
    '工具结果超过多少字符才裁剪（正整数，默认 2048）',
  ),
  _CompactionField(
    'summaryToolResultLimits.headChars',
    '保留头部（字符）',
    '1536',
    _CompactionKind.nonNegativeInt,
    '保留头部字符数（非负整数，默认 1536）',
  ),
  _CompactionField(
    'summaryToolResultLimits.tailChars',
    '保留尾部（字符）',
    '448',
    _CompactionKind.nonNegativeInt,
    '保留尾部字符数（非负整数，默认 448）',
  ),
  _CompactionField(
    'maxPressureFailures',
    '连续失败暂停阈值',
    '3',
    _CompactionKind.positiveInt,
    '连续失败多少次后暂停压力摘要（默认 3）',
  ),
  _CompactionField(
    'maxOverflowRetries',
    '超窗最多恢复次数',
    '1',
    _CompactionKind.nonNegativeInt,
    '上下文超窗后最多恢复几次（0 = 关闭，默认 1）',
  ),
  _CompactionField(
    'summarizationProvider',
    '摘要 provider',
    '空 = 最新路由目标',
    _CompactionKind.text,
    '摘要调用使用的 provider（空 = 最新路由目标；与 summarizationModel 同空或同非空）',
  ),
  _CompactionField(
    'summarizationModel',
    '摘要 model',
    '空 = 最新路由目标',
    _CompactionKind.text,
    '摘要调用使用的模型（空 = 最新路由目标；与 summarizationProvider 同空或同非空）',
  ),
];

final Map<String, _CompactionField> _fieldByKey = <String, _CompactionField>{
  for (final _CompactionField f in _textFields) f.key: f,
};

/// 原版 config.ts:42 的 PRUNE_MARKER_CHARS（`'\n\n[... tool result middle pruned ...]\n\n'` 的字符数）。
const int _pruneMarkerChars = 39;

/// 原版 config.ts:32 DEFAULT_MIN_SUMMARY_TOKENS。
const int _defaultMinSummaryTokens = 16384;

/// 原版 config.ts:24 DEFAULT_RETAIN_RATIO。
const double _defaultRetainRatio = 0.16;

String _fmtNum(num v) {
  if (v is int) return v.toString();
  if (v == v.roundToDouble()) return v.toInt().toString();
  return v.toString();
}

String _format(Object? v) {
  if (v == null) return '';
  if (v is num) return _fmtNum(v);
  return v.toString();
}

String _shown(String text) => text.isEmpty ? '空' : text;

class _CompactionSectionState extends State<CompactionSection> {
  late final SettingsData _data = SettingsData(widget.client);

  /// key -> 输入框控制器；输入只改本地草稿，点页脚「保存」才一次写回。
  final Map<String, TextEditingController> _ctl = <String, TextEditingController>{};

  /// 用户改过、尚未成功保存的文本字段：服务端回包刷新时不覆盖草稿。
  final Set<String> _touched = <String>{};

  /// 开关的本地草稿（未成功保存的改动）；不在表里时读服务端生效值。
  final Map<String, bool> _boolDraft = <String, bool>{};

  /// 正在把服务端值灌进控制器（此时 controller 的变更通知不算用户编辑）。
  bool _syncing = false;

  /// 保存中（页脚按钮显示「保存中…」并禁用）。
  bool _saving = false;

  @override
  void initState() {
    super.initState();
    for (final _CompactionField f in _textFields) {
      final TextEditingController c =
          TextEditingController(text: _format(_valueOf(f.key)));
      c.addListener(() {
        if (!_syncing) _touched.add(f.key);
      });
      _ctl[f.key] = c;
    }
    _data.addListener(_onData);
    unawaited(_data.load());
  }

  @override
  void dispose() {
    for (final TextEditingController c in _ctl.values) {
      c.dispose();
    }
    _data.removeListener(_onData);
    _data.dispose();
    super.dispose();
  }

  void _onData() {
    if (!mounted) return;
    if (!_data.loading) _syncControllers();
    setState(() {});
  }

  void _syncControllers({bool force = false}) {
    _syncing = true;
    try {
      for (final _CompactionField f in _textFields) {
        if (!force && _touched.contains(f.key)) continue;
        final String text = _format(_valueOf(f.key));
        final TextEditingController c = _ctl[f.key]!;
        if (c.text != text) c.text = text;
      }
    } finally {
      _syncing = false;
    }
  }

  /// 开关当前显示值：本地草稿优先，否则服务端生效值。
  bool _boolOf(String key) => _boolDraft[key] ?? _data.boolOf('compaction', key);

  /// 字段当前生效值（含 defaults 合成）。`summaryToolResultLimits.*` 从嵌套对象里取。
  Object? _valueOf(String key) {
    const String prefix = 'summaryToolResultLimits.';
    if (key.startsWith(prefix)) {
      final Map<String, dynamic> limits = asMap(
        _data.valueOf('compaction', 'summaryToolResultLimits'),
      );
      return limits[key.substring(prefix.length)];
    }
    return _data.valueOf('compaction', key);
  }

  /// 字段描述：优先 schema description，读不到用本文件的兜底文案。
  String _descriptionOf(String key, String fallback) {
    final Map<String, dynamic> dict = _data.dictOf('compaction');
    const String prefix = 'summaryToolResultLimits.';
    Object? field = dict[key];
    if (key.startsWith(prefix)) {
      field = asMap(asMap(dict['summaryToolResultLimits'])['dict'])[key.substring(prefix.length)];
    }
    final Object? desc = asMap(field)['description'];
    if (desc is String && desc.trim().isNotEmpty) return desc;
    return fallback;
  }

  /// user 层里 schema 不认识的键（0.3 的 compactionRetries 就属于这一类）：
  /// 内核解析时会按 unknown key 报错，自动压缩被静默跳过。
  List<String> get _legacyKeys {
    final Map<String, dynamic> dict = _data.dictOf('compaction');
    final Map<String, dynamic> user = asMap(_data.viewOf('compaction')['user']);
    return user.keys.where((String k) => !dict.containsKey(k)).toList();
  }

  void _notifyError(String message) {
    if (!mounted) return;
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
      SnackBar(content: Text(message, maxLines: 4)),
    );
  }

  // ------------------------------------------------------------ 校验（原版 config.ts）

  /// `assertRatio`：有限且落在 (0, 1]。
  static double? _ratio(String text) {
    final num? v = num.tryParse(text);
    if (v == null) return null;
    final double d = v.toDouble();
    if (!d.isFinite || d <= 0 || d > 1) return null;
    return d;
  }

  /// 按原版 config.ts 的 validatePolicy / resolveConfig 规则校验当前界面上的整份配置。
  ///
  /// 校验的是界面上的整份草稿（开关看本地草稿、文本看控制器）。返回 null 表示
  /// 通过，否则是原版风格的首条错误消息。
  String? _validateAll() {
    final bool retainTail = _boolOf('retainTail');

    final String thrText = _ctl['thresholdRatio']!.text.trim();
    final double? thr = _ratio(thrText);
    if (thr == null) {
      return 'BasicCompactionConfig.thresholdRatio (${_shown(thrText)}) must be a number in (0, 1]';
    }

    final String headText = _ctl['headroomTokens']!.text.trim();
    final int? head = int.tryParse(headText);
    if (head == null || head < 0) {
      return 'BasicCompactionConfig.headroomTokens (${_shown(headText)}) must be a non-negative integer';
    }

    final String ratioText = _ctl['retainRatio']!.text.trim();
    final double? ratio = ratioText.isEmpty ? null : _ratio(ratioText);
    if (ratioText.isNotEmpty && ratio == null) {
      return 'BasicCompactionConfig.retainRatio (${_shown(ratioText)}) must be a number in (0, 1]';
    }
    final String tokensText = _ctl['retainTokens']!.text.trim();
    final int? tokens = tokensText.isEmpty ? null : int.tryParse(tokensText);
    if (tokensText.isNotEmpty && (tokens == null || tokens < 0)) {
      return 'BasicCompactionConfig.retainTokens (${_shown(tokensText)}) must be a non-negative integer';
    }
    final bool ratioExplicit = ratio != null;
    final bool tokensSet = tokens != null;
    // 两个都填 = 互斥（原版 config.ts:292-294）。想换口径要先把另一个清空再保存。
    if (ratioExplicit && tokensSet) {
      return 'BasicCompactionConfig: retainRatio and retainTokens are mutually exclusive';
    }
    // 只有 retainTail=true 才校验 retainRatio < thresholdRatio（config.ts:108/124）。
    if (retainTail && !tokensSet) {
      final double effective = ratioExplicit ? ratio : _defaultRetainRatio;
      if (effective >= thr) {
        return 'BasicCompactionConfig: retainRatio (${_fmtNum(effective)}) must be less than '
            'the resolved thresholdRatio (${_fmtNum(thr)})';
      }
    }

    final String qrText = _ctl['quoteRatio']!.text.trim();
    if (_ratio(qrText) == null) {
      return 'BasicCompactionConfig.quoteRatio (${_shown(qrText)}) must be a number in (0, 1]';
    }
    final String qtText = _ctl['quoteTokens']!.text.trim();
    final int? qt = int.tryParse(qtText);
    if (qt == null || qt < 0) {
      return 'BasicCompactionConfig.quoteTokens (${_shown(qtText)}) must be a non-negative integer';
    }

    final String maxText = _ctl['maxTokens']!.text.trim();
    int? maxTokens;
    if (maxText.isNotEmpty) {
      maxTokens = int.tryParse(maxText);
      if (maxTokens == null || maxTokens <= 0) {
        return 'BasicCompactionConfig.maxTokens (${_shown(maxText)}) must be a positive integer';
      }
    }
    final int effectiveMax = maxTokens ?? head;

    final String minText = _ctl['minSummaryTokens']!.text.trim();
    int? minSummary;
    if (minText.isNotEmpty) {
      minSummary = int.tryParse(minText);
      if (minSummary == null || minSummary <= 0) {
        return 'BasicCompactionConfig.minSummaryTokens (${_shown(minText)}) must be a positive integer';
      }
    }
    // 原版 resolveMinSummaryTokens：未设置时默认 min(16384, maxTokens)。
    final int effectiveMin = minSummary ??
        (_defaultMinSummaryTokens < effectiveMax ? _defaultMinSummaryTokens : effectiveMax);
    if (effectiveMin > effectiveMax) {
      return 'BasicCompactionConfig.minSummaryTokens ($effectiveMin) must not exceed maxTokens ($effectiveMax)';
    }

    final String omText = _ctl['maxSummaryOmissions']!.text.trim();
    final int? om = int.tryParse(omText);
    if (om == null || om < 0) {
      return 'BasicCompactionConfig.maxSummaryOmissions (${_shown(omText)}) must be a non-negative integer';
    }

    final String limThrText = _ctl['summaryToolResultLimits.thresholdChars']!.text.trim();
    final int? limThr = int.tryParse(limThrText);
    if (limThr == null || limThr <= 0) {
      return 'BasicCompactionConfig.summaryToolResultLimits.thresholdChars (${_shown(limThrText)}) must be a positive integer';
    }
    final String limHeadText = _ctl['summaryToolResultLimits.headChars']!.text.trim();
    final int? limHead = int.tryParse(limHeadText);
    if (limHead == null || limHead < 0) {
      return 'BasicCompactionConfig.summaryToolResultLimits.headChars (${_shown(limHeadText)}) must be a non-negative integer';
    }
    final String limTailText = _ctl['summaryToolResultLimits.tailChars']!.text.trim();
    final int? limTail = int.tryParse(limTailText);
    if (limTail == null || limTail < 0) {
      return 'BasicCompactionConfig.summaryToolResultLimits.tailChars (${_shown(limTailText)}) must be a non-negative integer';
    }
    final int kept = limHead + _pruneMarkerChars + limTail;
    if (kept > limThr) {
      return 'BasicCompactionConfig.summaryToolResultLimits: headChars + marker + tailChars ($kept) '
          'must be at most thresholdChars ($limThr)';
    }

    final String pfText = _ctl['maxPressureFailures']!.text.trim();
    final int? pf = int.tryParse(pfText);
    if (pf == null || pf <= 0) {
      return 'BasicCompactionConfig.maxPressureFailures (${_shown(pfText)}) must be a positive integer';
    }
    final String ovText = _ctl['maxOverflowRetries']!.text.trim();
    final int? ov = int.tryParse(ovText);
    if (ov == null || ov < 0) {
      return 'BasicCompactionConfig.maxOverflowRetries (${_shown(ovText)}) must be a non-negative integer';
    }

    final String provider = _ctl['summarizationProvider']!.text.trim();
    final String model = _ctl['summarizationModel']!.text.trim();
    if (provider.isEmpty != model.isEmpty) {
      return 'BasicCompactionConfig: summarizationProvider and summarizationModel must be set '
          'together as an empty or non-empty pair';
    }
    return null;
  }

  // ------------------------------------------------------------ 写回

  Object _typedValue(String key, String text) {
    switch (_fieldByKey[key]!.kind) {
      case _CompactionKind.ratio:
        return double.parse(text);
      case _CompactionKind.nonNegativeInt:
      case _CompactionKind.positiveInt:
        return int.parse(text);
      case _CompactionKind.text:
        return text;
    }
  }

  bool _isUnchanged(String key, String text) {
    final Object? cur = _valueOf(key);
    if (_fieldByKey[key]!.kind == _CompactionKind.text) {
      final String curText = cur is String ? cur.trim() : '';
      return curText == text;
    }
    if (text.isEmpty) return cur == null;
    final Object v = _typedValue(key, text);
    return cur is num && cur == v;
  }

  /// 走 settings/mutate 写一组 ops（需要 set+unset 同时发生时用它），成功后整表重拉。
  Future<String?> _mutate(List<Map<String, dynamic>> ops) async {
    try {
      await widget.client.rpc('settings/mutate', <String, dynamic>{
        'ns': 'compaction',
        'ops': ops,
        'expectedRevision': asInt(_data.viewOf('compaction')['revision']),
      });
      await _data.load();
      return null;
    } catch (e) {
      final String msg = e.toString();
      if (msg.contains('settings/conflict')) unawaited(_data.load());
      return msg;
    }
  }

  void _snack(String message) {
    if (!mounted) return;
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
      SnackBar(content: Text(message, maxLines: 4)),
    );
  }

  /// 页脚「保存」：把界面上所有与已保存值不同的字段合成**一条** settings/mutate
  /// （set / unset 同时可能发生，同一个 expectedRevision），成功后整表重拉；
  /// 校验不过或写失败都不落盘、草稿保留。
  Future<void> _saveAll() async {
    if (_saving || !mounted) return;
    final String? invalid = _validateAll();
    if (invalid != null) {
      _notifyError(invalid);
      return;
    }
    final Map<String, dynamic> user = asMap(_data.viewOf('compaction')['user']);
    final List<Map<String, dynamic>> ops = <Map<String, dynamic>>[];
    void setOp(String key, Object? value) {
      ops.add(<String, dynamic>{'op': 'set', 'path': <String>[key], 'value': value});
    }
    void unsetOp(String key) {
      ops.add(<String, dynamic>{'op': 'unset', 'path': <String>[key]});
    }

    for (final _CompactionField f in _textFields) {
      final String key = f.key;
      if (key.startsWith('summaryToolResultLimits.')) continue; // 下面整对象写
      if (key == 'summarizationProvider' || key == 'summarizationModel') continue; // 成对写
      final String text = _ctl[key]!.text.trim();
      switch (f.kind) {
        case _CompactionKind.ratio:
        case _CompactionKind.nonNegativeInt:
        case _CompactionKind.positiveInt:
          if (text.isEmpty) {
            // 只有可选字段可能留空（retainRatio / minSummaryTokens）；
            // 非可选字段的留空已被 _validateAll 拦下。留空 = unset 回继承默认。
            if (user.containsKey(key)) unsetOp(key);
          } else if (!_isUnchanged(key, text)) {
            setOp(key, _typedValue(key, text));
          }
        case _CompactionKind.text:
          if (text.isEmpty) {
            if (user.containsKey(key)) unsetOp(key);
          } else if (!_isUnchanged(key, text)) {
            setOp(key, text);
          }
      }
    }

    // 摘要路由对（config.ts:307-327）：同空或同非空，成对写。
    final String provider = _ctl['summarizationProvider']!.text.trim();
    final String model = _ctl['summarizationModel']!.text.trim();
    if (provider != _data.stringOf('compaction', 'summarizationProvider').trim() ||
        model != _data.stringOf('compaction', 'summarizationModel').trim()) {
      setOp('summarizationProvider', provider);
      setOp('summarizationModel', model);
    }

    // 三个裁剪子字段在 schema 里是同一个对象：整对象写。
    final Map<String, dynamic> limits = <String, dynamic>{
      'thresholdChars':
          int.parse(_ctl['summaryToolResultLimits.thresholdChars']!.text.trim()),
      'headChars': int.parse(_ctl['summaryToolResultLimits.headChars']!.text.trim()),
      'tailChars': int.parse(_ctl['summaryToolResultLimits.tailChars']!.text.trim()),
    };
    final Map<String, dynamic> curLimits =
        asMap(_data.valueOf('compaction', 'summaryToolResultLimits'));
    if (curLimits['thresholdChars'] != limits['thresholdChars'] ||
        curLimits['headChars'] != limits['headChars'] ||
        curLimits['tailChars'] != limits['tailChars']) {
      setOp('summaryToolResultLimits', limits);
    }

    for (final String key in <String>[
      'auto',
      'retainTail',
      'quoteBeforeSummary',
      'includeFailedToolCalls',
    ]) {
      final bool? next = _boolDraft[key];
      if (next != null && next != _data.boolOf('compaction', key)) setOp(key, next);
    }

    if (ops.isEmpty) {
      _snack('已保存');
      return;
    }
    setState(() => _saving = true);
    final String? err = await _mutate(ops);
    if (!mounted) return;
    if (err != null) {
      setState(() => _saving = false);
      _notifyError('保存失败：$err');
      return;
    }
    setState(() {
      _saving = false;
      _touched.clear();
      _boolDraft.clear();
      _syncControllers(force: true);
    });
    _snack('已保存');
  }

  Future<void> _clearLegacy(List<String> keys) async {
    if (_saving) return;
    setState(() => _saving = true);
    try {
      final List<Map<String, dynamic>> ops = <Map<String, dynamic>>[
        for (final String k in keys)
          <String, dynamic>{'op': 'unset', 'path': <String>[k]},
      ];
      final String? err = await _mutate(ops);
      if (err != null) _notifyError('清除失败：$err');
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  // ------------------------------------------------------------ 界面

  @override
  Widget build(BuildContext context) {
    final DshPalette pal = widget.pal;
    if (_data.loading) {
      return ListView(
        padding: EdgeInsets.zero,
        children: <Widget>[
          _header(pal),
          const SizedBox(height: 12),
          _loadingLine(pal),
        ],
      );
    }
    return ListView(padding: EdgeInsets.zero, children: _rows(pal));
  }

  Widget _loadingLine(DshPalette pal) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        const SizedBox(
          width: 18,
          height: 18,
          child: CircularProgressIndicator(strokeWidth: 1.6),
        ),
        const SizedBox(width: 8),
        Text(
          '正在读取设置…',
          style: TextStyle(fontSize: 13, height: 20 / 13, color: pal.labelTertiary),
        ),
      ],
    );
  }

  Widget _header(DshPalette pal) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Text(
          '上下文压缩',
          style: TextStyle(
            fontSize: 16,
            height: 24 / 16,
            fontWeight: FontWeight.w500,
            color: pal.labelPrimary,
          ),
        ),
        const SizedBox(height: 4),
        Text(
          '原版 dsh-compaction-basic 0.4 的压缩策略（引用态 / 保留态、引用块预算、摘要与失败暂停）；'
          '改完点「保存」，下一条消息生效，不用重启内核。',
          style: TextStyle(fontSize: 14, height: 22 / 14, color: pal.labelTertiary),
        ),
        if (_data.error != null) ...<Widget>[
          const SizedBox(height: 6),
          Text(
            '读取设置失败：${_data.error}',
            style: TextStyle(fontSize: 12, height: 18 / 12, color: DshColors.error),
          ),
        ],
      ],
    );
  }

  List<Widget> _rows(DshPalette pal) {
    final List<Widget> rows = <Widget>[_header(pal)];
    final List<String> legacy = _legacyKeys;
    if (legacy.isNotEmpty) rows.add(_legacyNotice(pal, legacy));
    rows.add(const SizedBox(height: 8));
    rows.add(_switchRow(pal, 'auto', '自动压缩', '自动触发压缩（默认开启）'));
    rows.add(_textRow(pal, 'thresholdRatio'));
    rows.add(_textRow(pal, 'headroomTokens'));
    rows.add(_switchRow(
      pal,
      'retainTail',
      '保留原始尾部',
      '保留原始尾部（默认关闭 = 引用态：不保留原始尾部，改在检查点里引用近期对话）',
    ));
    rows.add(_textRow(pal, 'retainRatio'));
    rows.add(_textRow(pal, 'retainTokens'));
    rows.add(_textRow(pal, 'quoteRatio'));
    rows.add(_textRow(pal, 'quoteTokens'));
    rows.add(_switchRow(
      pal,
      'quoteBeforeSummary',
      '引用块放在摘要之前',
      '引用块放在摘要之前（默认关闭 = 放在摘要之后）',
    ));
    rows.add(_switchRow(
      pal,
      'includeFailedToolCalls',
      '引用块包含失败的工具调用',
      '引用块包含失败的工具调用（默认关闭）',
    ));
    rows.add(_textRow(pal, 'maxTokens'));
    rows.add(_textRow(pal, 'minSummaryTokens'));
    rows.add(_textRow(pal, 'maxSummaryOmissions'));
    rows.add(_textRow(pal, 'summaryToolResultLimits.thresholdChars'));
    rows.add(_textRow(pal, 'summaryToolResultLimits.headChars'));
    rows.add(_textRow(pal, 'summaryToolResultLimits.tailChars'));
    rows.add(_textRow(pal, 'maxPressureFailures'));
    rows.add(_textRow(pal, 'maxOverflowRetries'));
    rows.add(_textRow(pal, 'summarizationProvider'));
    rows.add(_textRow(pal, 'summarizationModel'));
    rows.add(_statusRow(pal));
    rows.add(_footer(pal));
    return rows;
  }

  /// 页脚：保存按钮（样式同 shell_section 的 _footer）。
  Widget _footer(DshPalette pal) {
    final Color labelOnPrimary =
        pal.dark ? const Color(0xFF353638) : const Color(0xFFFFFFFF);
    return Padding(
      padding: const EdgeInsets.only(top: 16),
      child: Row(
        children: <Widget>[
          const Spacer(),
          Opacity(
            opacity: _saving ? 0.4 : 1,
            child: GestureDetector(
              key: const ValueKey<String>('compaction-save-button'),
              onTap: _saving ? null : () => unawaited(_saveAll()),
              behavior: HitTestBehavior.opaque,
              child: Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 14, vertical: 5),
                decoration: BoxDecoration(
                  color: pal.labelPrimary,
                  borderRadius: BorderRadius.circular(DshRadius.md),
                  border: Border.all(
                    color: const Color(0x00000000),
                    width: 1,
                  ),
                ),
                child: Text(
                  _saving ? '保存中…' : '保存',
                  style: TextStyle(
                    fontSize: 13,
                    height: 1.5,
                    color: labelOnPrimary,
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _switchRow(DshPalette pal, String key, String title, String fallbackDesc) {
    final bool value = _boolOf(key);
    return SettingsRow(
      pal: pal,
      title: title,
      description: _descriptionOf(key, fallbackDesc),
      control: KeyedSubtree(
        key: ValueKey<String>('compaction-switch-$key'),
        child: DshSwitch(
          value: value,
          // 只改本地草稿；点页脚「保存」才写回（保存时统一校验）。
          onChanged: _saving
              ? null
              : (bool next) {
                  setState(() => _boolDraft[key] = next);
                },
        ),
      ),
    );
  }

  Widget _textRow(DshPalette pal, String key) {
    final _CompactionField f = _fieldByKey[key]!;
    final TextEditingController ctl = _ctl[key]!;
    return SettingsRow(
      pal: pal,
      title: f.title,
      description: _descriptionOf(key, f.fallbackDescription),
      stacked: true,
      // 输入只改本地草稿：不再失焦/回车即存，统一由页脚「保存」落盘。
      control: SettingsTextField(
        key: ValueKey<String>('compaction-field-$key'),
        pal: pal,
        controller: ctl,
        hint: f.hint,
        enabled: !_saving,
      ),
    );
  }

  Widget _legacyNotice(DshPalette pal, List<String> keys) {
    return Container(
      margin: const EdgeInsets.only(top: 12),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: pal.bgLayer2,
        borderRadius: BorderRadius.circular(DshRadius.md),
        border: Border.all(color: DshColors.error.withValues(alpha: 0.4), width: 0.5),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text(
            '配置里有 0.4 已删除或未知的字段：${keys.join('、')}。'
            '内核解析时会按 unknown key 报错，自动压缩会被静默跳过。',
            style: TextStyle(fontSize: 12, height: 18 / 12, color: pal.labelSecondary),
          ),
          const SizedBox(height: 8),
          OutlinedButton(
            key: const ValueKey<String>('compaction-clear-legacy'),
            onPressed: _saving ? null : () => unawaited(_clearLegacy(keys)),
            style: OutlinedButton.styleFrom(
              foregroundColor: pal.labelSecondary,
              side: BorderSide(color: pal.borderL4, width: 0.5),
              padding: const EdgeInsets.symmetric(horizontal: 12),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(DshRadius.md),
              ),
            ),
            child: Text(
              '清除旧字段',
              style: TextStyle(fontSize: 13, height: 20 / 13, color: pal.labelSecondary),
            ),
          ),
        ],
      ),
    );
  }

  /// 只读状态行：当前**已保存**的形态（引用态 / 保留态）。
  Widget _statusRow(DshPalette pal) {
    final bool retainTail = _data.boolOf('compaction', 'retainTail');
    final String detail;
    if (retainTail) {
      final Object? rt = _data.valueOf('compaction', 'retainTokens');
      final String tok = rt is String ? rt.trim() : '';
      if (tok.isNotEmpty) {
        detail = '保留态：按固定 retainTokens=$tok 保留原始尾部；引用块关闭（quoteTokens 归零）';
      } else {
        final Object? rr = _data.valueOf('compaction', 'retainRatio');
        detail = '保留态：按 retainRatio=${_format(rr ?? _defaultRetainRatio)} 保留原始尾部；'
            '引用块关闭（quoteTokens 归零）';
      }
    } else {
      detail = '引用态：不保留原始尾部；检查点引用近期对话，上限 min(quoteRatio×窗口, quoteTokens)';
    }
    return SettingsRow(
      pal: pal,
      title: '当前形态（已保存）',
      description: detail,
      last: true,
    );
  }
}