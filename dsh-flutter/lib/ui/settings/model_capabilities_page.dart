import 'package:material_ui/material_ui.dart';

import '../../dsh/theme.dart';
import '../motion.dart';
import 'model_capacity.dart';
import 'model_protocols.dart';

/// 模型能力编辑页：显示名称、上下文窗口、最大输出、输入类型、推理等级。
///
/// # 原版依据（逐条 file:line）
///
/// 这些字段在原版是 provider 编辑器里每条模型的展开区
/// （`dsh-client-ui-settings-models/src/client/ModelRow.tsx:153-186`）：
/// - 上下文窗口 / 最大输出：`ModelRow.tsx:156-171`；容量写法（`256K` / `1M`）
///   与解析在 `DeepSeekModelsEditor.tsx:22-61`（`CAPACITY_PATTERN` 在 :23，
///   `CAPACITY_SCALE` 在 :26，`parseCapacity` 在 :35-47，`formatCapacity` 在 :56-61）。
/// - 输入类型：`ModelInputTypes.tsx:32-60`，只有 **Text / Image** 两个复选
///   （:39 的 `['text', 'image'] as const`；数据侧模态集合也是这两个，
///   `dsh-llm-pi-ai/src/catalog.ts:48-54` 的 `MODALITY_GATE`），
///   且不能两个都取消（:44 的 disabled 条件）。
/// - 推理等级：`ModelReasoningEfforts.tsx:129-271`，一条条「档位 + API 参数值」
///   （:206-253），开关关掉 = 该模型不推理（:193-198），值默认等于档位名（:18-20）。
/// - 显示名称：`ModelRow.tsx:61-81`，留空时用模型 ID（locale/zh.json:279）。
///
/// # 本内核的差异（如实说明，不硬塞）
///
/// 1. 内核对推理只存**一个能力上限** `reasoning`（union none/low/medium/high，
///    `dsh-core-cpp/src/settings/endpoints.cc:431-432`），不是原版那种
///    「档位 → API 参数值」字典。所以这里给四档单选，而不是原版的多行「档位/参数值」。
///    该上限与用户当前选择 `ui-chat.reasoning_effort` 的取小逻辑在
///    `src/core/engine.cc:1374-1403`（语义说明在
///    `src/core/include/dsh/core/engine.h:115-120`）。
/// 2. 原版「关掉推理」的内核等价物是 `reasoning='none'`（engine.cc:1352-1354
///    把非 low/medium/high 的值都当 none），所以「无」就是四档里的第一档。
/// 3. 原版还有 `compat`（协议兼容开关，`dsh-llm-pi-ai/src/config.ts:287-314`）
///    与 `modelOverrides`（`config.ts:132`），本内核 schema 没有，故不提供，
///    已在报告的「请求的内核 schema 变更」里单列。
class ModelCapabilitiesPage extends StatefulWidget {
  const ModelCapabilitiesPage({
    super.key,
    required this.pal,
    required this.models,
    this.protocol = 'openai-chat',
  });

  final DshPalette pal;

  /// 传入能力对象列表；返回同一结构（可能被修改）。
  final List<Map<String, dynamic>> models;

  /// 该 provider 的 wire 协议，决定推理等级允许的档位
  /// （原版 protocol-rules.ts:41-44 的收窄）。
  final String protocol;

  @override
  State<ModelCapabilitiesPage> createState() => _ModelCapabilitiesPageState();
}

class _ModelCapabilitiesPageState extends State<ModelCapabilitiesPage> {
  late final List<Map<String, dynamic>> _models = widget.models
      .map((Map<String, dynamic> e) => Map<String, dynamic>.from(e))
      .toList();

  /// 内核 schema 允许的档位（settings/endpoints.cc:431-432 的 union 值），
  /// 顺序即强弱升序（engine.h:121-127 的 ReasoningRank）。
  static const List<String> _allLevels = <String>[
    'none',
    'low',
    'medium',
    'high',
  ];

  List<String> get _levels =>
      protocolReasoningLevels(widget.protocol, _allLevels).levels;

  /// 输入类型：原版只有 text / image（ModelInputTypes.tsx:39），
  /// 文案取 locale/zh.json:286-287（`modelInputText` / `modelInputImage`）。
  static const List<(String, String)> _inputOptions = <(String, String)>[
    ('text', '文本'),
    ('image', '图片'),
  ];

  // ------------------------------------------------------------- 渲染

  @override
  Widget build(BuildContext context) {
    final pal = widget.pal;
    return Scaffold(
      backgroundColor: pal.bgBase,
      appBar: PreferredSize(
        preferredSize: Size.fromHeight(
          48 + MediaQuery.viewPaddingOf(context).top,
        ),
        child: Container(
          height: 48 + MediaQuery.viewPaddingOf(context).top,
          padding: EdgeInsets.fromLTRB(
            8,
            MediaQuery.viewPaddingOf(context).top,
            8,
            0,
          ),
          decoration: BoxDecoration(
            border: Border(
              bottom: BorderSide(color: pal.borderL3, width: 0.5),
            ),
          ),
          child: Row(
            children: <Widget>[
              GestureDetector(
                onTap: () => Navigator.of(context).pop(_models),
                behavior: HitTestBehavior.opaque,
                child: const SizedBox(
                  width: 40,
                  height: 40,
                  child: Icon(Icons.arrow_back, size: 20),
                ),
              ),
              const SizedBox(width: 4),
              Expanded(
                child: Text(
                  '模型选项',
                  style: TextStyle(
                    fontSize: 15,
                    height: 22 / 15,
                    fontWeight: FontWeight.w500,
                    color: pal.labelPrimary,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
      body: SafeArea(
        top: false,
        child: _models.isEmpty
            ? Center(
                child: Text(
                  '还没有模型。先在上一步填写模型 ID。',
                  style: TextStyle(
                    fontSize: 13,
                    height: 20 / 13,
                    color: pal.labelTertiary,
                  ),
                ),
              )
            : ListView.separated(
                padding: const EdgeInsets.symmetric(vertical: 8),
                itemCount: _models.length,
                separatorBuilder: (_, _) => Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 16),
                  child: Container(height: 0.5, color: pal.borderL2),
                ),
                itemBuilder: (BuildContext context, int i) => _row(pal, i),
              ),
      ),
    );
  }

  Widget _row(DshPalette pal, int i) {
    final m = _models[i];
    final id = m['id'] as String? ?? '';
    final reasoning = m['reasoning'] as String? ?? 'none';
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 2),
          child: Text(
            id.isEmpty ? '(未命名模型 ${i + 1})' : id,
            style: TextStyle(
              fontFamily: DshFonts.code,
              fontSize: 13,
              height: 20 / 13,
              color: pal.labelPrimary,
            ),
          ),
        ),
        // 显示名称（ModelRow.tsx:61-81）：留空回落模型 ID。
        _field(
          pal,
          '显示名称',
          _TextField(
            value: m['display_name'] as String? ?? '',
            hint: '留空时使用模型 ID',
            onSubmitted: (String v) => setState(() => m['display_name'] = v),
          ),
        ),
        // 上下文窗口（ModelRow.tsx:156-171 + DeepSeekModelsEditor.tsx:35-61）。
        _field(
          pal,
          '上下文窗口',
          _CapacityField(
            value: (m['context_window'] as num?)?.toInt(),
            fallback: 128000,
            onParsed: (int? parsed) => setState(() {
              if (parsed == null) {
                m.remove('context_window');
              } else if (parsed > 0) {
                m['context_window'] = parsed;
              }
            }),
          ),
        ),
        // 最大输出 token 数（内核字段 max_output，settings/endpoints.cc:419）。
        _field(
          pal,
          '最大输出 token 数',
          _CapacityField(
            value: (m['max_output'] as num?)?.toInt(),
            fallback: 8192,
            onParsed: (int? parsed) => setState(() {
              if (parsed == null) {
                m.remove('max_output');
              } else if (parsed > 0) {
                m['max_output'] = parsed;
              }
            }),
          ),
        ),
        // 输入类型（ModelInputTypes.tsx:32-60）：text / image，至少留一个。
        _field(
          pal,
          '输入类型',
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: <Widget>[
              for (final (String value, String label) in _inputOptions)
                _chip(
                  pal,
                  label,
                  _inputTypesOf(m).contains(value),
                  () => _toggleInput(m, value),
                ),
            ],
          ),
        ),
        // 推理等级 = 能力上限（engine.h:115-120；字段定义 endpoints.cc:431-432）。
        _field(
          pal,
          '推理等级',
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: <Widget>[
              for (final String level in _levels)
                _chip(
                  pal,
                  _levelLabel(level),
                  reasoning == level,
                  () => setState(() => m['reasoning'] = level),
                ),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 2, 16, 10),
          child: Text(
            '推理等级是模型的能力上限，与输入卡里选的思考等级取小后生效。',
            style: TextStyle(
              fontSize: 11,
              height: 17 / 11,
              color: pal.labelTertiary,
            ),
          ),
        ),
      ],
    );
  }

  static List<String> _inputTypesOf(Map<String, dynamic> m) {
    final raw = m['input_types'];
    if (raw is List && raw.isNotEmpty) {
      return raw.whereType<String>().toList(growable: false);
    }
    // 缺省 = 纯文本：原版 ModelInputTypes.tsx:34 的 fallback `['text']`，
    // 与内核默认值一致（settings/endpoints.cc:423-429）。
    return const <String>['text'];
  }

  /// 切换输入类型；至少保留一个（ModelInputTypes.tsx:44 的 disabled 条件）。
  void _toggleInput(Map<String, dynamic> m, String value) {
    final current = _inputTypesOf(m).toList();
    final next = current.contains(value)
        ? current.where((String e) => e != value).toList()
        : <String>[...current, value];
    if (next.isEmpty) return;
    // 顺序固定 text, image，与 ModelInputTypes.tsx:46-47 的 filter 一致。
    setState(() {
      m['input_types'] = <String>[
        for (final (String v, _) in _inputOptions)
          if (next.contains(v)) v,
      ];
    });
  }

  static String _levelLabel(String level) {
    switch (level) {
      case 'low':
        return '低';
      case 'medium':
        return '中';
      case 'high':
        return '高';
      default:
        return '无';
    }
  }

  Widget _field(DshPalette pal, String label, Widget control) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 6, 16, 6),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: <Widget>[
          SizedBox(
            width: 110,
            child: Text(
              label,
              style: TextStyle(
                fontSize: 12,
                height: 18 / 12,
                color: pal.labelSecondary,
              ),
            ),
          ),
          Expanded(
            child: Align(alignment: Alignment.centerLeft, child: control),
          ),
        ],
      ),
    );
  }

  Widget _chip(
    DshPalette pal,
    String label,
    bool active,
    VoidCallback onTap,
  ) {
    return Pressable(
      scale: 0.95,
      child: GestureDetector(
        onTap: onTap,
        behavior: HitTestBehavior.opaque,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
          decoration: BoxDecoration(
            color: active ? pal.navItemActive : Colors.transparent,
            borderRadius: BorderRadius.circular(DshRadius.pill),
            border: Border.all(color: pal.borderL3, width: 0.5),
          ),
          child: Text(
            label,
            style: TextStyle(
              fontSize: 12,
              height: 18 / 12,
              color: pal.labelPrimary,
            ),
          ),
        ),
      ),
    );
  }
}

/// 32 高单行输入（原版 `.input`：`ModelsSection.module.css:808-820`）。
///
/// 单独成 StatefulWidget 是为了 controller 只建一次：在 build 里 new 一个
/// TextEditingController 会让每次 setState 都重置光标。
class _TextField extends StatefulWidget {
  const _TextField({
    required this.value,
    required this.hint,
    required this.onSubmitted,
  });

  final String value;
  final String hint;
  final ValueChanged<String> onSubmitted;

  @override
  State<_TextField> createState() => _TextFieldState();
}

class _TextFieldState extends State<_TextField> {
  late final TextEditingController _controller =
      TextEditingController(text: widget.value);

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final pal = DshPalette.of(context);
    return SizedBox(
      width: 200,
      child: Container(
        height: 32,
        padding: const EdgeInsets.symmetric(horizontal: 10),
        decoration: BoxDecoration(
          color: pal.bgBase,
          borderRadius: BorderRadius.circular(DshRadius.md),
          border: Border.all(color: pal.borderL4, width: 0.5),
        ),
        alignment: Alignment.centerLeft,
        child: TextField(
          controller: _controller,
          autocorrect: false,
          enableSuggestions: false,
          cursorColor: pal.businessPrimary,
          style: TextStyle(
            fontSize: 14,
            height: 22 / 14,
            color: pal.labelPrimary,
          ),
          decoration: InputDecoration.collapsed(
            hintText: widget.hint,
            hintStyle: TextStyle(
              fontSize: 14,
              height: 22 / 14,
              color: pal.labelCaption,
            ),
          ),
          onSubmitted: widget.onSubmitted,
        ),
      ),
    );
  }
}

/// 容量输入：显示 `256K` 这类短写法，提交时解析回 token 数。
class _CapacityField extends StatefulWidget {
  const _CapacityField({
    required this.value,
    required this.fallback,
    required this.onParsed,
  });

  final int? value;

  /// 空字段时的 placeholder（= 内核默认值，settings/endpoints.cc:418-419）。
  final int fallback;

  /// 解析结果：null = 空（继承默认），-1 = 读不懂（不改），>0 = 新 token 数。
  final ValueChanged<int?> onParsed;

  @override
  State<_CapacityField> createState() => _CapacityFieldState();
}

class _CapacityFieldState extends State<_CapacityField> {
  late final TextEditingController _controller = TextEditingController(
    text: widget.value == null || widget.value! <= 0
        ? ''
        : formatCapacity(widget.value!),
  );

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final pal = DshPalette.of(context);
    return SizedBox(
      width: 160,
      child: Container(
        height: 32,
        padding: const EdgeInsets.symmetric(horizontal: 10),
        decoration: BoxDecoration(
          color: pal.bgBase,
          borderRadius: BorderRadius.circular(DshRadius.md),
          border: Border.all(color: pal.borderL4, width: 0.5),
        ),
        alignment: Alignment.centerLeft,
        child: TextField(
          controller: _controller,
          autocorrect: false,
          enableSuggestions: false,
          cursorColor: pal.businessPrimary,
          style: TextStyle(
            fontSize: 14,
            height: 22 / 14,
            color: pal.labelPrimary,
            fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
          ),
          decoration: InputDecoration.collapsed(
            hintText: formatCapacity(widget.fallback),
            hintStyle: TextStyle(
              fontSize: 14,
              height: 22 / 14,
              color: pal.labelCaption,
            ),
          ),
          onSubmitted: (String text) {
            final int? parsed = parseCapacity(text);
            // 读不懂的输入留在屏上，不静默改成别的值；把解析结果交回去，
            // 负值由调用方忽略（原版 settleCapacity 也是保留屏幕文本 + 保存时报错，
            // DeepSeekModelsEditor.tsx:175-183）。
            if (parsed != null && parsed < 0) return;
            widget.onParsed(parsed);
          },
        ),
      ),
    );
  }
}