import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../dsh/models.dart'
    show kAllReasoningLevels, reasoningRankOf, reasoningLevelsFromJson, reasoningLabelOf;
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
    this.onSave,
  });

  final DshPalette pal;

  /// 传入能力对象列表；返回同一结构（可能被修改）。
  final List<Map<String, dynamic>> models;

  /// 该 provider 的 wire 协议，决定推理等级允许的档位
  /// （原版 protocol-rules.ts:41-44 的收窄）。
  final String protocol;

  /// AppBar「保存」按钮的落盘回调，由外层 provider 卡片注入。
  ///
  /// 原版**没有**这个独立页：这些字段是 ModelRow 的展开区
  /// （ModelRow.tsx:153-186），编辑完随整张 provider 表单一起提交。
  /// 本页是手机窄屏的拆分（见类注释），所以「点保存」在语义上等价于
  /// 「在 ModelRow 展开区改完并提交整表单」：
  /// 先回传草稿（等价于返回箭头的 pop(_models)），再立刻要求外层落盘。
  ///
  /// 回传草稿**必须**先于落盘发生 —— 外层要保存的就是回传后的这份列表，
  /// 所以这里把「交出去的列表」当参数传给外层，外层用它写回草稿再落盘
  /// （见 [_ModelCapabilitiesPageState._save]）。
  ///
  /// 为什么不改成「外层自己改草稿」：草稿的所有权在外层 _draft，但编辑中的
  /// 值只在本页；让本页把结果交回去，外层就只做「写回 + 落盘」两件事，
  /// 两个页面之间不会出现「谁的值」的歧义。
  ///
  /// null = 调用方不给落盘入口，此时不画「保存」按钮（只留返回箭头）。
  /// 不允许把「保存」做成只回传不落盘：那与返回箭头没有区别，
  /// 正是本按钮要消除的「改了没存」问题。
  final Future<void> Function(List<Map<String, dynamic>> models)? onSave;

  @override
  State<ModelCapabilitiesPage> createState() => _ModelCapabilitiesPageState();
}

class _ModelCapabilitiesPageState extends State<ModelCapabilitiesPage> {
  late final List<Map<String, dynamic>> _models = widget.models
      .map((Map<String, dynamic> e) => Map<String, dynamic>.from(e))
      .toList();

  /// 内核 schema 允许的档位（settings/endpoints.cc:431-432 的 union 值），
  /// 顺序即强弱升序（engine.h:121-127 的 ReasoningRank）。
  static const List<String> _allLevels = kAllReasoningLevels;

  List<String> get _levels =>
      protocolReasoningLevels(widget.protocol, _allLevels).levels;

  /// 输入类型：原版只有 text / image（ModelInputTypes.tsx:39），
  /// 文案取 locale/zh.json:286-287（`modelInputText` / `modelInputImage`）。
  static const List<(String, String)> _inputOptions = <(String, String)>[
    ('text', '文本'),
    ('image', '图片'),
  ];

  /// 正在落盘：按钮变「保存中…」并禁用（外层保存标志的同义物，
  /// 只是这一份活在能力页上，避免连点发起第二次保存）。
  bool _saving = false;

  /// 上一次落盘的失败文案；null = 没有失败。
  String? _failed;

  /// 这一页是被「保存」关掉的：此时不再回传（见 [_save] 与 build 里的 pop 监听）。
  bool _closedBySave = false;

  /// 与外层 `_commit` 同一条前缀（models_section.dart:251 的 '保存失败：$err'）。
  static const String saveErrorPrefix = '保存失败：';

  // ------------------------------------------------------------- 保存

  /// 「保存」按钮：先把当前草稿回传给外层，再让外层立刻落盘。
  ///
  /// 链路（原版语义 = ModelRow 展开区改完后提交整张表单）：
  ///   1. 本页把编辑中的模型列表交出去：onSave 的宿主闭包先写回 provider
  ///      草稿，再调外层的落盘入口；
  ///   2. 外层落盘 = 一次 `models` namespace 写回；
  ///   3. 成功后外层拆掉整张 provider 卡片，本页随之被外层 pop 掉；
  ///   4. 失败：外层弹「保存失败：xxx」，本页留在原地、按钮复位、草稿仍在，
  ///      不静默吞掉，也不把这一次当已保存。
  Future<void> _save() async {
    final Future<void> Function(List<Map<String, dynamic>>)? onSave = widget.onSave;
    if (onSave == null || _saving) return;
    setState(() {
      _saving = true;
      _failed = null;
    });
    try {
      // 先把当前草稿交出去（等价于返回箭头的 pop(_models)），
      // 再由外层把它写回 provider 草稿并立刻落盘。
      await onSave(
        _models.map((Map<String, dynamic> e) => Map<String, dynamic>.from(e)).toList(),
      );
      // 走到这里 = 落盘已结束。外层 _commit 成功会 _closeEditor() 拆卡片、
      // 本页随之被 pop；这里补一次 pop 只是兜底（外层若换了去处也不至于
      // 停在能力页），真正生效的那一次在 build 的 pop 监听里挡住回传。
      _closedBySave = true;
      if (mounted) Navigator.of(context).pop(_models);
    } catch (error) {
      // 外层落盘把失败写进「保存失败：xxx」的 SnackBar（models_section.dart
      // `_commit`）；但宿主自己失败时这里也不能把异常吞掉——原样贴一行在
      // AppBar 下方，文案与外层同一条前缀，用户一眼能认出是同一件事。
      if (!mounted) return;
      setState(() => _failed = '$saveErrorPrefix$error');
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  /// 失败提示行：外层 `_commit` 用的是同一句「保存失败：」（models_section.dart:251）。
  Widget _failureLine(DshPalette pal) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.fromLTRB(16, 6, 16, 6),
      color: pal.bgLayer2,
      child: Text(
        _failed!,
        maxLines: 3,
        style: TextStyle(
          fontSize: 12,
          height: 18 / 12,
          color: pal.labelSecondary,
        ),
      ),
    );
  }

  // ------------------------------------------------------------- 渲染

  @override
  Widget build(BuildContext context) {
    final pal = widget.pal;
    // 本页被撤下（外层拆卡片、系统返回、上一页替换）时把当前草稿回传给
    // 调用方：这条**只回传、不落盘**，与返回箭头同一语义。
    // 走保存路径先把 _closedBySave 置上，此时调用方已经拿到最新列表
    // （`onSave(models)` 按引用共享同一批 Map），不再重复回传。
    return PopScope<Object?>(
      canPop: true,
      onPopInvokedWithResult: (bool didPop, Object? result) {
        if (didPop) return;
        if (mounted) {
          Navigator.of(context).pop(_closedBySave ? null : _models);
        }
      },
      child: _page(context, pal),
    );
  }

  Widget _page(BuildContext context, DshPalette pal) {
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
              // 「保存」：先在 onSave 里回传草稿，再落盘（见 [_save]）。
              // 原版没有这一页，也就没有这颗按钮；尺寸与配色沿用本页 AppBar
              // 的可点区域（高 40）与外层编辑器主按钮的配色（pal.buttonInfoFill
              // + pal.labelOnColor，models_section.dart `_editorButton` 同源）。
              if (widget.onSave != null) _saveButton(pal),
            ],
          ),
        ),
      ),
      body: SafeArea(
        top: false,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            if (_failed != null) _failureLine(pal),
            Expanded(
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
          ],
        ),
      ),
    );
  }

  /// AppBar 右侧的「保存」按钮。
  ///
  /// 外观不新增装饰，只借本页与外层已有的东西：
  ///   * 高 32 + 上下 4 的外边距，正好嵌进 48 高的 AppBar（左侧返回按钮是
  ///     40×40 的可点区域，本页最大高度以它为准）；
  ///   * 配色 pal.buttonInfoFill / pal.labelOnColor —— 与外层 provider 编辑器
  ///     主按钮（models_section.dart `_editorButton`，:1391/:1401）同一组色；
  ///   * 圆角 DshRadius.md，同外层主按钮。
  /// 保存期间显示「保存中…」并禁用；禁用时 0.4 透明度，与原版
  /// `ModelsSection.module.css:216-224` 的 `.primaryButton:disabled` 同档。
  Widget _saveButton(DshPalette pal) {
    final bool busy = _saving;
    return Pressable(
      scale: 0.97,
      child: GestureDetector(
        onTap: busy ? null : () => unawaited(_save()),
        behavior: HitTestBehavior.opaque,
        child: Opacity(
          opacity: busy ? 0.4 : 1,
          child: Container(
            height: 32,
            padding: const EdgeInsets.symmetric(horizontal: 12),
            margin: const EdgeInsets.symmetric(vertical: 4),
            decoration: BoxDecoration(
              color: pal.buttonInfoFill,
              borderRadius: BorderRadius.circular(DshRadius.md),
            ),
            alignment: Alignment.center,
            child: Text(
              busy ? '保存中…' : '保存',
              style: TextStyle(
                fontSize: 13,
                height: 20 / 13,
                color: pal.labelOnColor,
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// 输入即回写的容量判据（与 `_CapacityField.onParsed` 同一套）：
  /// 空 -> 移除字段（继承默认）；读不懂（-1）-> 不动，屏上文本保留；>0 -> 写回。
  void _applyCapacity(Map<String, dynamic> m, String field, String text) {
    final int? parsed = parseCapacity(text);
    if (parsed == null) {
      m.remove(field);
    } else if (parsed > 0) {
      m[field] = parsed;
    }
  }
  Widget _row(DshPalette pal, int i) {
    final m = _models[i];
    final id = m['id'] as String? ?? '';
    // 旧字段 `reasoning` 仍在用（_selectedLevelsOf / _toggleLevel 会读写它），
    // 但本行不再需要单独取出——点亮集合统一走 _selectedLevelsOf(m)。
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
            // 输入即回写：用户改完直接点右上角「保存」不会触发键盘提交（onSubmitted），
            // 只靠 onSubmitted 会让保存拿到旧值。
            onChanged: (String v) => m['display_name'] = v,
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
            onChanged: (String text) => _applyCapacity(m, 'context_window', text),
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
            onChanged: (String text) => _applyCapacity(m, 'max_output', text),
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
        // 推理等级：**多选点亮**（1.9.44）。
        //
        // 用户要求「按一下点亮」并「可以手动选部分，比如高 + max」，所以从单选
        // 改成 toggle 集合：点中的档位写进 `reasoning_levels`（升序字符串数组），
        // 同时把 `reasoning` 设为选中集合里的**最高档**（空则 none）以兼容旧字段
        // —— 老内核只认 `reasoning` 时仍按「能力上限」裁剪，不至于失效。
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
                  _selectedLevelsOf(m).contains(level),
                  () => _toggleLevel(m, level),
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

  /// 当前**点亮**的等级集合（升序）。
  ///
  /// 有 `reasoning_levels`（非空）就直接用它；否则从旧字段 `reasoning` 上限
  /// **推导**：老数据只有一个「最高档」，等价于「none 到该档全亮」。
  /// 这样升级后老配置在界面上仍显示成合理的多选状态。
  static List<String> _selectedLevelsOf(Map<String, dynamic> m) {
    final raw = reasoningLevelsFromJson(m['reasoning_levels']);
    if (raw.isNotEmpty) return raw;
    final int cap = reasoningRankOf(m['reasoning'] as String? ?? 'none');
    return <String>[
      for (var i = 0; i <= cap && i < kAllReasoningLevels.length; i++)
        kAllReasoningLevels[i],
    ];
  }

  /// 点一下 toggle 一个档位，并同步旧字段 `reasoning` = 选中集合的最高档。
  ///
  /// **用户把最后一档也取消时，落盘成 `reasoning_levels = ['none']`（「只有无」），
  /// 不是 `[]`**（v1 复审 H3）。两个不能混：
  /// - `[]` 在本页 [_selectedLevelsOf] 里会被当成「没配新字段」→ 按 `reasoning`
  ///   （此时为 none）推导回 `['none']`，界面**照样显示「无」点亮**；
  /// - 而内核把 `[]` 当「**未配置**」→ 回落到旧语义（上限 none 不裁剪 → 全档可选），
  ///   与拼命点亮的界面自相矛盾。
  /// 所以全取消 = 「只保留无」= 与用户直接点「无」完全同一种状态，页面与 composer
  /// 语义一致（model_capabilities_page.dart 的 chips 与 reasoningChoices 都读同一集合）。
  void _toggleLevel(Map<String, dynamic> m, String level) {
    final List<String> current = _selectedLevelsOf(m).toList();
    final List<String> next = current.contains(level)
        ? (current.where((String e) => e != level).toList())
        : <String>[...current, level];
    setState(() {
      // 升序归一（`kAllReasoningLevels` 是唯一顺序权威）。
      final List<String> ordered = <String>[
        for (final String lv in kAllReasoningLevels)
          if (next.contains(lv)) lv,
      ];
      // 全取消 → 等价于「只点亮无」；绝不写空数组（见方法注释）。
      final List<String> stored =
          ordered.isEmpty ? const <String>['none'] : ordered;
      m['reasoning_levels'] = stored;
      // 兼容旧字段：选中集合的最高档（`['none']` 的最高档就是 none）。
      m['reasoning'] = stored.reduce(
        (String a, String b) =>
            reasoningRankOf(a) >= reasoningRankOf(b) ? a : b,
      );
    });
  }

  /// 档位显示名：**统一走 models.dart 的 [reasoningLabelOf]**，不在这里再抄一份
  /// switch。
  ///
  /// 这里原本是四档 switch（low/medium/high/default→无）；扩到七档时若照抄，
  /// `minimal/xhigh/max` 会全部落到 default 变成三个「无」，页面上根本看不出
  /// 「最低/很高/最高」。所以直接复用唯一权威实现。
  static String _levelLabel(String level) => reasoningLabelOf(level);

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
    this.onChanged,
  });

  final String value;
  final String hint;
  final ValueChanged<String> onSubmitted;

  /// 每次输入都回写（setState 只在外层需要时才调，这里直接改 map 不动 UI）。
  final ValueChanged<String>? onChanged;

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
          onChanged: widget.onChanged,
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
    this.onChanged,
  });

  final int? value;

  /// 空字段时的 placeholder（= 内核默认值，settings/endpoints.cc:418-419）。
  final int fallback;

  /// 解析结果：null = 空（继承默认），-1 = 读不懂（不改），>0 = 新 token 数。
  final ValueChanged<int?> onParsed;

  /// 每次输入都把原始文本交回去（不 setState），由调用方用 parseCapacity 判据回写。
  final ValueChanged<String>? onChanged;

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
          // 输入即回写：直接点右上角「保存」不会触发键盘提交，
          // 只靠 onSubmitted 会保存到旧值。
          onChanged: widget.onChanged,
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