import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../dsh/client.dart';
import '../../dsh/developer_tools.dart';
import '../../dsh/theme.dart';
import '../preset_guide_dialog.dart';
import 'settings_data.dart';
import 'settings_save_footer.dart';

/// 「Agent 预设」section（原版 `agent-presets`，注册 order 20）。
///
/// 原版结构（`ui-agent-preset/src/client/AgentPresetSection.tsx:101-177`）：
/// - 区块头：标题 16/24 w500 + 简介 14/22 tertiary；
/// - 分组头「内置」/「自定义」12/18 w500 tertiary，gap 10；
/// - 卡片网格 `repeat(auto-fill, minmax(268px, 1fr))`、gap 12；
/// - 卡片 `r20` + 0.5px card-stroke，卡内 15/600 名称 + 11 等宽 id +
///   13/1.55 描述（最多 4 行），脚注行 6px 内边距 + 顶部 0.5px 线；
/// - 默认卡用实心 Tag「新任务默认」，其余显示组名 Tag。
///
/// 我们的内核没有多套预设运行时，所以按原版「内置」组渲染四张卡，
/// 默认卡由 `ui-chat.transcript_view` 之外的会话默认决定——这里只读
/// `session/create` 的 preset 概念并不存在，故默认卡固定 standard，
/// 点击其它卡提示「当前内核只有一个运行模式」。
///
/// **开发者工具偏好关闭时隐藏 PTC / 极简**：判据逐条照原版
/// `AgentPresetSection.tsx:106-107`
/// `state.rows.filter(row => isBuiltInPreset(row) === builtIn
/// && (developerTools || !requiresCodingTools(row)))`——原版设置页与
/// 新任务胶囊（`AgentPresetSeat.tsx:105-108`）用的是**同一个**判据，
/// 两处必须一起生效，否则「偏好」只改了一半。
/// 判据本身（以及 `ui-settings.enabled` 的命名空间/默认值）见
/// `dsh/developer_tools.dart`。
class PresetsSection extends StatefulWidget {
  const PresetsSection({super.key, required this.pal, required this.client});

  final DshPalette pal;
  final DshClient client;

  @override
  State<PresetsSection> createState() => _PresetsSectionState();
}

class _PresetsSectionState extends State<PresetsSection> {
  late final SettingsData _data = SettingsData(widget.client);

  /// 已落盘的默认预设（服务端值）。
  String get _default => _data.stringOf('agent-preset', 'default', 'standard');

  /// 本地草稿：用户点了某张卡，但还没点页脚「保存」。
  ///
  /// 选中不再立即落盘——否则页脚的保存按钮没有意义，而且用户点错一次就
  /// 已经改掉了所有新任务的默认预设。草稿态只在内存里，切走即丢。
  String? _draft;

  /// 当前选中（草稿优先）。
  String get _selected => _draft ?? _default;

  bool _saving = false;
  bool _saveFailed = false;
  bool _saveOk = false;

  @override
  void initState() {
    super.initState();
    _data.addListener(_onData);
    unawaited(_data.load());
  }

  @override
  void dispose() {
    _data.removeListener(_onData);
    _data.dispose();
    super.dispose();
  }

  void _onData() {
    if (mounted) setState(() {});
  }

  static const _presets = <(String, String, String, String)>[
    (
      'standard',
      '标准模式',
      'standard',
      '适合写代码、处理文件和信息的日常工作。它包含搜索、编辑、终端命令等常用工具。',
    ),
    (
      'ptc',
      'PTC 模式',
      'ptc',
      '包含标准模式的全部能力，更适合批量调用工具后再筛选、整理、去重、计数或汇总的任务。',
    ),
    (
      'minimal',
      '极简模式',
      'minimal',
      '只使用终端工具。适合测试和对比基础性能。',
    ),
    (
      'cordis',
      '创造模式',
      'cordis',
      '通过对话定制 DSH。让 Agent 编写插件来增加功能或界面，也可以组合工具与提示词来创造你自己的模式。',
    ),
  ];

  /// 开发者工具偏好（`ui-settings.enabled`）。
  ///
  /// 缺值时的回落分两层，与原版一致：
  /// - 命名空间在（服务端有 schema）就用服务端值；本内核该字段已注册
  ///   （`dsh-core-cpp/src/settings/endpoints.cc:378-385`），默认 `false`；
  /// - 命名空间不在（旧内核）才回落到原版 schema 默认 `true`
  ///   （`developer-tools-settings.ts:14-16`）。
  bool get _developerTools => _data.hasNs(developerToolsNamespace)
      ? _data.boolOf(developerToolsNamespace, developerToolsEnabledKey)
      : developerToolsDefaultEnabled;

  /// 偏好过滤后的内置卡（原版 `AgentPresetSection.tsx:106-107`）。
  List<(String, String, String, String)> get _visiblePresets {
    final bool developerTools = _developerTools;
    return _presets
        .where((p) => developerTools || !requiresCodingTools(p.$1))
        .toList(growable: false);
  }

  @override
  Widget build(BuildContext context) {
    final pal = widget.pal;
    return ListView(
      padding: EdgeInsets.zero,
      children: [
        _header(pal),
        const SizedBox(height: 20),
        _groupHead(pal, '内置'),
        const SizedBox(height: 10),
        for (final p in _visiblePresets) ...[
          _card(pal, p),
          const SizedBox(height: 12),
        ],
        const SizedBox(height: 8),
        _groupHead(pal, '自定义'),
        const SizedBox(height: 10),
        _creatorButton(pal),
        // 草稿的落盘点：与其它配置页同一套页脚（失败行 + 保存按钮）。
        SettingsSaveFooter(
          pal: pal,
          dirty: _draft != null,
          saving: _saving,
          failed: _saveFailed,
          failureText: '本部署没有接受这档预设，已保留供你修改。',
          statusText: _saveOk ? '已保存' : null,
          onSave: _saveDefault,
        ),
      ],
    );
  }

  /// 选中一张卡：**只改本地草稿**，点页脚「保存」才落盘。
  void _selectPreset(String id) {
    if (id == _selected && _draft == null) return;
    setState(() {
      _draft = id == _default ? null : id;
      _saveFailed = false;
      _saveOk = false;
    });
  }

  /// 页脚「保存」：把草稿写进 `agent-preset.default`，新会话即用新预设。
  Future<void> _saveDefault() async {
    final String? id = _draft;
    if (id == null || _saving) return;
    setState(() {
      _saving = true;
      _saveFailed = false;
      _saveOk = false;
    });
    final err = await _data.save('agent-preset', 'default', id);
    if (!mounted) return;
    if (err != null) {
      setState(() {
        _saving = false;
        _saveFailed = true;
      });
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        SnackBar(content: Text('切换失败：$err', maxLines: 3)),
      );
      return;
    }
    setState(() {
      _saving = false;
      _saveOk = true;
      _draft = null;
    });
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
      SnackBar(content: Text('新任务将使用「$id」')),
    );
  }

  Widget _header(DshPalette pal) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          'Agent 预设',
          style: TextStyle(
            fontSize: 16,
            height: 24 / 16,
            fontWeight: FontWeight.w500,
            color: pal.labelPrimary,
          ),
        ),
        const SizedBox(height: 4),
        Text(
          '选择 Agent 的工具和工作方式。日常任务用「标准模式」，扩展 DSH 的能力用「创造模式」。',
          style: TextStyle(
            fontSize: 14,
            height: 22 / 14,
            color: pal.labelTertiary,
          ),
        ),
      ],
    );
  }

  Widget _groupHead(DshPalette pal, String text) {
    return Text(
      text,
      style: TextStyle(
        fontSize: 12,
        height: 18 / 12,
        fontWeight: FontWeight.w500,
        color: pal.labelTertiary,
      ),
    );
  }

  Widget _card(DshPalette pal, (String, String, String, String) p) {
    final id = p.$1;
    final active = id == _selected;
    return GestureDetector(
      // 点卡只改草稿；落盘在页脚「保存」。
      onTap: () => _selectPreset(id),
      behavior: HitTestBehavior.opaque,
      child: Container(
        decoration: BoxDecoration(
          color: active ? pal.modulePlatform : pal.bgBase,
          borderRadius: BorderRadius.circular(DshRadius.xl),
          border: Border.all(
            color: active ? pal.borderSelected : pal.borderL4,
            width: 0.5,
          ),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 14, 16, 12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Text(
                        p.$2,
                        style: TextStyle(
                          fontSize: 15,
                          height: 21 / 15,
                          fontWeight: FontWeight.w600,
                          color: pal.labelPrimary,
                        ),
                      ),
                      const SizedBox(width: 8),
                      _tag(pal, active ? '新任务默认' : '内置', active),
                      const Spacer(),
                      Text(
                        p.$3,
                        style: TextStyle(
                          fontFamily: DshFonts.code,
                          fontSize: 11,
                          height: 16 / 11,
                          color: pal.labelTertiary,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  Text(
                    p.$4,
                    style: TextStyle(
                      fontSize: 13,
                      height: 20 / 13,
                      color: pal.labelSecondary,
                    ),
                  ),
                ],
              ),
            ),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
              decoration: BoxDecoration(
                border: Border(
                  top: BorderSide(color: pal.borderL2, width: 0.5),
                ),
              ),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  // 原版 AgentPresetSection.tsx:142-147：已知内置预设才给这两枚
                  // ghost 按钮，aria-label 分别是「模式说明: {名称}」「如何使用: {名称}」，
                  // 打开同一个指南、只是初始页签不同；:162 挂载 PresetGuideDialog。
                  if (presetGuideOf(p.$1) != null) ...[
                    _footButton(
                      pal,
                      PresetGuideCopy.modeExplanation,
                      p.$2,
                      PresetGuidePage.explanation,
                    ),
                    _footButton(
                      pal,
                      PresetGuideCopy.howToUse,
                      p.$2,
                      PresetGuidePage.usage,
                    ),
                  ],
                  const SizedBox(width: 2),
                  // 原版脚注最右是「查看配置」图标按钮（IconBrowseOutlineRegular）。
                  GestureDetector(
                    onTap: () => _showConfig(pal, p),
                    behavior: HitTestBehavior.opaque,
                    child: Padding(
                      padding: const EdgeInsets.all(6),
                      child: Icon(
                        Icons.article_outlined,
                        size: 16,
                        color: pal.labelTertiary,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _tag(DshPalette pal, String text, bool solid) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 1),
      decoration: BoxDecoration(
        color: solid ? pal.labelPrimary : pal.modulePlatform,
        borderRadius: BorderRadius.circular(DshRadius.pill),
      ),
      child: Text(
        text,
        style: TextStyle(
          fontSize: 11,
          height: 17 / 11,
          fontWeight: FontWeight.w500,
          // 实心 Tag 是「label-primary 底 + 面板底色字」：
          // 浅色下深底白字、深色下浅底深字，两边都够对比。
          // 用 labelOnColor（恒为白）会在深色下变成白底白字（踩过）。
          color: solid ? pal.bgLayer2 : pal.labelSecondary,
        ),
      ),
    );
  }

  /// 查看预设配置：原版弹一个只读 YAML 阅读器。这里展示等效的说明文本。
  void _showConfig(DshPalette pal, (String, String, String, String) p) {
    showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        backgroundColor: pal.bgLayer2,
        title: Text(
          '查看配置 · ${p.$2}',
          style: TextStyle(fontSize: 16, color: pal.labelPrimary),
        ),
        content: SingleChildScrollView(
          child: SelectableText(
            '# ${p.$1}\nname: ${p.$2}\nid: ${p.$3}\n\n${p.$4}',
            style: TextStyle(
              fontFamily: DshFonts.code,
              fontSize: 12,
              height: 18 / 12,
              color: pal.labelSecondary,
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('关闭'),
          ),
        ],
      ),
    );
  }

  /// 打开某档预设的只读指南（原版 AgentPresetSection.tsx:143-146 的 setGuide）。
  ///
  /// 只给 trust === 'system' 的内置预设（原版 presetGuide，PresetGuideDialog.tsx:19-34）；
  /// 本端四张卡都是内置，所以 [presetGuideOf] 恒能取到。
  void _openGuide(
    DshPalette pal,
    String presetName,
    PresetGuidePage page,
  ) {
    final PresetGuide? guide =
        presetGuideOf(_presetIdOfName(presetName));
    if (guide == null) return;
    showDialog<void>(
      context: context,
      builder: (_) => PresetGuideDialog(
        pal: pal,
        guide: guide,
        initialPage: page,
      ),
    );
  }

  /// 卡片名 -> 预设 id（四张内置卡的名称与 guide-locales 里的 name 一一对应）。
  String _presetIdOfName(String name) {
    for (final MapEntry<String, PresetGuide> entry in kPresetGuides.entries) {
      if (entry.value.name == name) return entry.key;
    }
    return '';
  }

  /// 脚注按钮：ghost 样式、12/18 tertiary（原版 cardHelp 的 helpButton，
  /// AgentPresetSection.module.css 的 cardFoot / cardHelp）。
  Widget _footButton(
    DshPalette pal,
    String text,
    String presetName,
    PresetGuidePage page,
  ) {
    return Semantics(
      button: true,
      label: '$text: $presetName',
      child: GestureDetector(
        onTap: () => _openGuide(pal, presetName, page),
        behavior: HitTestBehavior.opaque,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 5),
          child: Text(
            text,
            style: TextStyle(
              fontSize: 12,
              height: 18 / 12,
              color: pal.labelTertiary,
            ),
          ),
        ),
      ),
    );
  }

  Widget _creatorButton(DshPalette pal) {
    return GestureDetector(
      onTap: () {
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(
          const SnackBar(content: Text('当前内核不支持自定义预设')),
        );
      },
      behavior: HitTestBehavior.opaque,
      child: Container(
        height: 44,
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(DshRadius.lg),
          border: Border.all(color: pal.borderL3, width: 0.5),
        ),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(Icons.add, size: 14, color: pal.labelPrimary),
            const SizedBox(width: 6),
            Text(
              '让 Agent 帮我创建预设模式',
              style: TextStyle(
                fontSize: 14,
                height: 22 / 14,
                color: pal.labelPrimary,
              ),
            ),
          ],
        ),
      ),
    );
  }
}