/// `/` 菜单里的**技能候选组**，逐条照抄原版 `dsh-client-ui-skill` 与
/// `dsh-client-ui-input-trigger` 的菜单契约。
///
/// 本批缺口（W7 条 1「/ 技能候选组：modelInvocable=false 的仅用户前缀、
/// rankByName 排序、选中落 /name 纯文本」）此前是「有壳无用」：
/// `ui/skill_view.dart` 里的 `SkillMenuGroup` 已写好，但全 lib 无构造点。
/// 本文件把它接成**可复用的数据 + 渲染对**：
///
///   * 数据侧 [SkillSlashSource]：一个 `'/'` 触发源，对外给出
///     `trigger / name / order / 候选列表`，与原版
///     `InputTriggerSource`（`dsh-client-ui-skill/src/client/index.ts:167-234`）
///     同形状；候选数据来自 `skills/list`（内核 `src/skills/skill_tool.cc:237`
///     的 `SkillsList`，字段序 `{path?,name,description,whenToUse?,modelInvocable}`）。
///   * 渲染侧 [SkillSlashMenu]：把命令组与技能组画成**同一个面板**里的两组，
///     组标题取 `slash.menu` 字典按源名查表（`'command'` → `'指令'`、
///     `'skill'` → `'技能'`，`dsh-client-ui-input-trigger/src/client/locales.ts:9-10`）。
///
/// 原版依据（路径均相对
/// `resources/app/dsh/node_modules/@deepseek-ai/`）：
///   * 触发源：`dsh-client-ui-skill/src/client/index.ts:167-234`
///     （`trigger:'/'`、`name:'skill'`、`order:2`、`candidates`、`onPick`）
///   * 候选映射（含仅用户前缀）：同文件 `:178-184`
///     —— `skill.modelInvocable ? skill.description : '{仅用户} · {description}'`
///   * 组标题：`dsh-client-ui-input-trigger/src/client/locales.ts:8-18`
///   * 组不画的条件：`SkillMenuGroup` 的候选为空时整组零高度
///     （`ui/skill_view.dart:735`，对应原版「静默丢弃该菜单组」，
///     `dsh-client-ui-skill/README.zh.md:32`）
///
/// 与 `ui/slash_menu.dart` 的分工：那个文件只画命令一组、组头**写死**
/// 「命令」且行样式另有一套（与 `SkillMenuGroup` 的 MenuView 尺寸不同）。
/// 本文件不改它（高冲突文件纪律），而是提供原版口径的统一面板；
/// 接线见交付报告的「接线需求」一节。
library;

import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../dsh/slash_command.dart';
import '../dsh/theme.dart';
import 'menu.dart';
import 'skill_view.dart';

// ---------------------------------------------------------------------------
// 字典：原版 `slash.menu`（ui-input-trigger）与 `skill`（ui-skill）
// ---------------------------------------------------------------------------

/// `slash.menu` 命名空间里本菜单用到的组标题。
///
/// 逐字取自 `dsh-client-ui-input-trigger/src/client/locales.ts:9-10`
/// （zh 字典是 key 集的事实源）：
///   * `'command': '指令'`
///   * `'skill': '技能'`
///
/// 原版查表链对**未知 key 原样返回 key**（同文件 :2-3 的模块注释），
/// [groupTitle] 照抄该语义：将来多一个来源名，菜单显示它自己的名字，不崩。
class SkillSlashMenuLocale {
  SkillSlashMenuLocale._();

  /// r3z：`+` 菜单里的两条附件动作（原版 `input.file` / 图片动作）。
  /// 原版键名取自 `ui-conversation/src/client/locales.ts` 的 attachment 段
  /// （`file.pending` 等同一命名空间），这里取同词的中文短语，不新造术语。
  static const String inputFile = '选择文件';
  static const String inputImage = '选择图片';

  /// r6 SAF：把选中的文件复制进工作区 `_grants/`，供 agent 读取。
  static const String inputGrant = '授权文件给 Agent';

  /// 附件动作组的标题（原版没有单独的组名；这里沿用「附件」这个既有术语）。
  static const String attachmentSourceName = 'attachment';
  static const Map<String, String> _attachmentTitle = <String, String>{
    'attachment': '附件',
  };

  /// slash.menu 的 zh 字典（只收本菜单要用的键）。
  static const Map<String, String> zh = <String, String>{
    'command': '指令',
    'skill': '技能',
  };

  /// 按来源名取组标题；未知来源名原样返回（与 `slash.menu` 的查表链一致）。
  static String groupTitle(String sourceName) =>
      zh[sourceName] ??
      _attachmentTitle[sourceName] ??
      sourceName;

  /// `skill` 命名空间里候选行要用的那条（`locales.ts:15`，仅用户标记）。
  static String get userOnly => SkillLocale.t('menu.userOnly');

  /// 触发源名字（与 slash.menu 的组标题键、原版 `name: 'skill'` 同一个字符串）。
  static const String skillSourceName = 'skill';
}

// ---------------------------------------------------------------------------
// 数据：一个 `/` 触发源（原版 InputTriggerSource 的 Dart 子集）
// ---------------------------------------------------------------------------

/// 一条菜单候选：名字 + 次要说明（原版 `InputTriggerCandidate`，
/// `dsh-client-ui-skill/src/client/index.ts:178-184` 只给这两个字段）。
@immutable
class SkillSlashCandidate {
  const SkillSlashCandidate({required this.name, required this.description});

  /// 名字（不带斜杠）。选中时落进草稿的就是 `'/' + name + ' '`。
  final String name;

  /// 次级文字；`modelInvocable == false` 时带「仅用户 · 」前缀。
  final String description;

  @override
  bool operator ==(Object other) =>
      other is SkillSlashCandidate &&
      other.name == name &&
      other.description == description;

  @override
  int get hashCode => Object.hash(name, description);

  @override
  String toString() => 'SkillSlashCandidate($name)';
}

/// 一个 `/` 触发源（原版 `InputTriggerSource` 的客户端子集：
/// `trigger / name / order / candidates / onPick`，见
/// `dsh-client-ui-skill/src/client/index.ts:167-234`）。
///
/// [order] 决定同一分组里的先后：命令组 1、技能组 2
/// （原版技能源 `order: 2` 见 index.ts:170）。
@immutable
class SkillSlashSource {
  const SkillSlashSource({
    required this.name,
    required this.order,
    required this.candidates,
  });

  /// 源名；同时是 slash.menu 的组标题键（'skill' → '技能'）。
  final String name;

  final int order;

  /// 当前查询下这一组要显示的候选；空表 = 整组不画。
  final List<SkillSlashCandidate> candidates;

  /// 触发符：本菜单里所有源都是 '/'（原版 trigger 字段，index.ts:168）。
  static const String trigger = '/';
}

/// 由技能目录算出 `/` 菜单里的技能候选组（原版 `candidates()` 的纯部分）。
///
/// 逐条对照 `dsh-client-ui-skill/src/client/index.ts:171-185`：
///   1. **子智能体会话不提供**（:172 `subagentAddress !== undefined → []`）。
///      本内核的会话模型里没有「子智能体会话」这个概念，调用方一律传 false。
///   2. 候选来自 `skills/list`（:173）。
///   3. 轮询已被更新的按键取消 → 返回空（:174-175）。这里由 [isAborted] 表达。
///   4. 排序走 `rankByName`（:176-178）：大小写不敏感的**有序子序列**，
///      前缀命中优先 —— 由 `rankSkillByName` 提供（`ui/skill_view.dart:370`）。
///   5. 仅用户技能的标记挂在 description 上（:181-184）。
///
/// [isAborted] 为 null 视为从未取消。
List<SkillSlashCandidate> skillSlashCandidates({
  required List<SkillEntry> catalog,
  required String query,
  bool isSubagentSession = false,
  bool Function()? isAborted,
}) {
  // 原版 :172：被寻址的子智能体会话没有技能菜单。
  if (isSubagentSession) return const <SkillSlashCandidate>[];
  // 原版 :174-175：这一击键已被后来的输入取代，本次调用让位（不取消共享拉取）。
  if (isAborted != null && isAborted()) return const <SkillSlashCandidate>[];
  // 原版 :178-184：rankByName + 仅用户前缀。
  // 复用 `ui/skill_view.dart:483` 的 skillMenuCandidates（同一条 rankByName +
  // 同一条仅用户前缀），只转成菜单行的类型 —— 不在这里重算排序或前缀。
  return <SkillSlashCandidate>[
    for (final SkillMenuCandidate candidate
        in skillMenuCandidates(catalog, query))
      SkillSlashCandidate(
        name: candidate.name,
        description: candidate.description,
      ),
  ];
}

/// 技能源的 order（原版 `order: 2`，`dsh-client-ui-skill/src/client/index.ts:170`）。
const int skillSlashSourceOrder = 2;

/// 命令源的 order（原版命令源在 `/` 菜单里排第一；
/// 本仓 `ui/slash_menu.dart:58-59` 的单一命令组即这一组）。
const int commandSlashSourceOrder = 1;

/// 把技能候选包成 `/` 菜单的一个源（`name: 'skill'`、`order: 2`）。
///
/// 原版 source 对象的 `trigger`/`name`/`order` 是常量（index.ts:168-170），
/// 候选每次按键由 `candidates` 现算；本函数保留这份常量 + 一个算好的快照。
SkillSlashSource skillSlashSource({
  required List<SkillEntry> catalog,
  required String query,
  bool isSubagentSession = false,
  bool Function()? isAborted,
}) {
  return SkillSlashSource(
    name: SkillSlashMenuLocale.skillSourceName,
    order: skillSlashSourceOrder,
    candidates: skillSlashCandidates(
      catalog: catalog,
      query: query,
      isSubagentSession: isSubagentSession,
      isAborted: isAborted,
    ),
  );
}

// ---------------------------------------------------------------------------
// 数据：选中落点（原版 onPick 的返回值）
// ---------------------------------------------------------------------------

/// 选中一条技能候选后要落进草稿的文本。
///
/// 原版 `onPick` 只回 `{ text: '/${candidate.name} ' }`
/// （`dsh-client-ui-skill/src/client/index.ts:224-233`，注释写明
/// 「the pick lands plain text and the prompt ships the same literal.
/// Determinism lives host-side」）。
///
/// 本仓同款：`skillPickText` 已在 `ui/skill_view.dart:502` 实现，
/// 这里直接转发，**不再造第二条拼接规则**。
String skillSlashPickText(String name) => skillPickText(name);

// ---------------------------------------------------------------------------
// 数据：候选行与共享高亮
// ---------------------------------------------------------------------------

/// 一个面板行：属于哪个源、是否是一条技能候选。
///
/// 原版把各源的行拼成一个 listbox，共享一个高亮下标
/// （`dsh-client-ui-input-trigger` 的 MenuView）。这里保留来源信息，
/// 免得把「命令」行错当成技能名去落草稿。
@immutable
class SkillSlashRow {
  const SkillSlashRow.command(SlashCommand command)
      : _command = command,
        skillName = null,
        description = '',
        sourceName = 'command',
        _attachment = null;

  SkillSlashRow.skill(SkillSlashCandidate candidate)
      : _command = null,
        skillName = candidate.name,
        description = candidate.description,
        sourceName = SkillSlashMenuLocale.skillSourceName,
        _attachment = null;

  /// 附件动作行（r3z）：`+` 菜单里的「选择图片 / 选择文件」。
  /// 不是命令也不是技能 —— 选中后直接开原生选择器，不往草稿写任何字符
  /// （原版 apply.ts:306-315 的 `ui: {kind:'action', run}`）。
  const SkillSlashRow.attachment(SkillSlashAttachment action)
      : _command = null,
        skillName = null,
        description = '',
        sourceName = SkillSlashMenuLocale.attachmentSourceName,
        _attachment = action;

  final SlashCommand? _command;

  /// 附件动作（r3z）；其余行为 null。
  final SkillSlashAttachment? _attachment;

  final String? skillName;

  /// 技能行的次要说明；命令行为空串（命令的说明已由命令行自己画）。
  final String description;

  /// 所属源名（slash.menu 的组标题键）。
  final String sourceName;

  /// 命令行的数据；技能行为 null。
  SlashCommand? get command => _command;

  /// 附件动作行的数据；其余行为 null。
  SkillSlashAttachment? get attachment => _attachment;

  bool get isSkill => skillName != null;

  bool get isAttachment => _attachment != null;

  @override
  String toString() => 'SkillSlashRow($sourceName:$skillName)';
}

/// 把「命令组 + 技能组」拼成面板行序。
///
/// 组间顺序照 order 升序（命令 1、技能 2），组内保持各自数组顺序
/// （技能组已由 `rankByName` 排过）。候选为空的组不产生行 ——
/// 原版「空组零高度」的同一结果（`README.zh.md:32` 的「静默丢弃该菜单组」）。
List<SkillSlashRow> skillSlashRows({
  required List<SlashCommand> commands,
  required String query,
  required List<SkillSlashCandidate> skills,
  List<SkillSlashAttachment> attachments = const <SkillSlashAttachment>[],
}) {
  return <SkillSlashRow>[
    // r3z：附件动作（「选择图片 / 选择文件」）排在命令与技能之前，
    // 这样 `+` 打开的菜单第一眼就是「添加附件」这条路径；命令/技能的顺序与
    // 查询行为不变（原版 `+` 的 `input.commands` 菜单同样把文件动作列在前面）。
    for (final SkillSlashAttachment action in attachments)
      if (action.matches(query)) SkillSlashRow.attachment(action),
    for (final SlashCommand command in commands)
      if (command.matches(query)) SkillSlashRow.command(command),
    for (final SkillSlashCandidate candidate in skills)
      SkillSlashRow.skill(candidate),
  ];
}

/// `+` 菜单里的一条附件动作（r3z）：图片或文件。
///
/// 原版是命令面板的 action 项（`apply.ts:306-315` 的 `commandUi.register`：
/// `name:'file'`、`label: t('input.file')`、`ui:{kind:'action', run}`），
/// 点了就开系统对话框、**不往输入框写任何字符**。这里同样只是一个动作。
enum SkillSlashAttachment { image, file, grant }

extension SkillSlashAttachmentText on SkillSlashAttachment {
  /// 菜单行标题：`选择图片` / `选择文件` / `授权文件给 Agent`。
  ///
  /// r6 SAF：第三条是「逐次授权」——把用户选中的文档复制进工作区 `_grants/`，
  /// 让 agent 的 read/glob/grep 能读到（与「选择文件」不同：那条是随消息上传）。
  String get label {
    switch (this) {
      case SkillSlashAttachment.image:
        return SkillSlashMenuLocale.inputImage;
      case SkillSlashAttachment.file:
        return SkillSlashMenuLocale.inputFile;
      case SkillSlashAttachment.grant:
        return SkillSlashMenuLocale.inputGrant;
    }
  }

  /// 查询过滤：不下划线的模糊命中（与命令的 `SlashCommand.matches` 同口径的简化版，
  /// 只用于「输入了字就按子串筛」这一件事）。
  bool matches(String query) {
    final String q = query.trim();
    if (q.isEmpty) return true;
    return label.contains(q) || label.toLowerCase().contains(q.toLowerCase());
  }
}

// ---------------------------------------------------------------------------
// 渲染：与 SkillMenuGroup / SlashMenu 同一面板
// ---------------------------------------------------------------------------

/// 面板里的一组：标题 + 若干行，行共享一个高亮下标。
///
/// 组标题尺寸照 `ui/skill_view.dart:742-751`（padding 8/6/8/6、
/// 11px / 15px 行高、labelTertiary）。
class SkillSlashGroupView extends StatelessWidget {
  const SkillSlashGroupView({
    super.key,
    required this.pal,
    required this.sourceName,
    required this.rows,
    required this.activeRow,
    required this.onPick,
  });

  final DshPalette pal;

  /// 源名（slash.menu 的键）。
  final String sourceName;

  /// 本组的行（已筛过查询）；空表时本组件零高度。
  final List<SkillSlashRow> rows;

  /// 全局高亮落在本组第几行（-1 = 不在本组）。
  final int activeRow;

  /// 选中本组第 indexInGroup 行。
  final void Function(int indexInGroup) onPick;

  @override
  Widget build(BuildContext context) {
    if (rows.isEmpty) return const SizedBox.shrink();
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Padding(
          padding: const EdgeInsets.fromLTRB(8, 6, 8, 6),
          child: Text(
            SkillSlashMenuLocale.groupTitle(sourceName),
            style: TextStyle(
              fontSize: 11,
              height: 15 / 11,
              color: pal.labelTertiary,
            ),
          ),
        ),
        for (int i = 0; i < rows.length; i++)
          _SkillSlashRowTile(
            pal: pal,
            row: rows[i],
            active: i == activeRow,
            onTap: () => onPick(i),
          ),
      ],
    );
  }
}

/// 一行：技能行照 MenuView 的尺寸（`ui/skill_view.dart:759-808`）；
/// 命令行照 `ui/slash_menu.dart:78-121` 的既有口径。
class _SkillSlashRowTile extends StatelessWidget {
  const _SkillSlashRowTile({
    required this.pal,
    required this.row,
    required this.active,
    required this.onTap,
  });

  final DshPalette pal;
  final SkillSlashRow row;
  final bool active;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      behavior: HitTestBehavior.opaque,
      child: Container(
        constraints: const BoxConstraints(minHeight: DshMenuStyle.rowMinHeight),
        padding: DshMenuStyle.rowPadding,
        decoration: BoxDecoration(
          color: active ? pal.interactiveHover : Colors.transparent,
          borderRadius: BorderRadius.circular(DshMenuStyle.rowRadius),
        ),
        child: row.isAttachment
            ? _attachmentRow()
            : (row.isSkill ? _skillRow() : _commandRow()),
      ),
    );
  }

  /// 技能行：名字（最多 40% 宽、省略号）+ 6px + 说明（靠右、12/18、tertiary）。
  ///
  /// 尺寸逐条取自 `ui/skill_view.dart:764-800`（MenuView.module.css
  /// `.item/.itemName/.itemDescription` 的同一份值）。
  Widget _skillRow() {
    final String name = row.skillName!;
    return LayoutBuilder(
      builder: (BuildContext context, BoxConstraints constraints) {
        final double nameMax = constraints.maxWidth * 0.4;
        return Row(
          children: <Widget>[
            ConstrainedBox(
              constraints: BoxConstraints(maxWidth: nameMax),
              child: Text(
                name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 13,
                  height: 20 / 13,
                  color: pal.labelPrimary,
                ),
              ),
            ),
            const SizedBox(width: 6),
            Expanded(
              child: Text(
                row.description,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                textAlign: TextAlign.right,
                style: TextStyle(
                  fontSize: 12,
                  height: 18 / 12,
                  color: pal.labelTertiary,
                ),
              ),
            ),
          ],
        );
      },
    );
  }

  /// 附件动作行（r3z）：图标 + 标题，与命令行同尺寸但**没有** `/` 前缀。
  Widget _attachmentRow() {
    final SkillSlashAttachment action = row.attachment!;
    return Row(
      children: <Widget>[
        Icon(
          action == SkillSlashAttachment.image
              ? Icons.image_outlined
              : Icons.attach_file,
          size: 16,
          color: pal.labelSecondary,
        ),
        const SizedBox(width: 8),
        Text(
          action.label,
          style: TextStyle(
            fontSize: 13,
            height: 20 / 13,
            color: pal.labelPrimary,
          ),
        ),
      ],
    );
  }

  /// 命令行：`/名字`（500）+ 8px + 标题/说明两行（`slash_menu.dart:78-121`）。
  Widget _commandRow() {
    final SlashCommand command = row.command!;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Text(
          '/${command.name}',
          style: TextStyle(
            fontSize: 13,
            height: 20 / 13,
            fontWeight: FontWeight.w500,
            color: pal.labelPrimary,
          ),
        ),
        const SizedBox(width: 8),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Text(
                command.title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 13,
                  height: 20 / 13,
                  color: pal.labelPrimary,
                ),
              ),
              if (command.description.isNotEmpty)
                Text(
                  command.description,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 11,
                    height: 16 / 11,
                    color: pal.labelCaption,
                  ),
                ),
            ],
          ),
        ),
      ],
    );
  }
}

/// 浮在输入卡上方的 `/` 菜单：**命令组 + 技能组**。
///
/// 面板外壳与 `ui/slash_menu.dart:34-64` 完全一致（padding 16/0/16/6、
/// `DshMenuPanel` min240 / max420 / 限高 280），只是组不再写死一个。
///
/// 高亮是**跨组共享**的（原版 listbox 行为）：本组件按行序算出一个总下标，
/// 再分给各组；没有行时零高度（和 `slash_menu.dart:33` 一样不占位）。
class SkillSlashMenu extends StatelessWidget {
  const SkillSlashMenu({
    super.key,
    required this.pal,
    required this.commands,
    required this.skillCandidates,
    required this.query,
    required this.onPickCommand,
    required this.onPickSkill,
    this.attachments = const <SkillSlashAttachment>[],
    this.onPickAttachment,
    this.activeIndex = 0,
  });

  final DshPalette pal;
  final List<SlashCommand> commands;

  /// 技能组候选（[skillSlashCandidates] 的结果）；空表 = 组不画。
  final List<SkillSlashCandidate> skillCandidates;
  final String query;
  final ValueChanged<SlashCommand> onPickCommand;
  final ValueChanged<String> onPickSkill;

  /// `+` 菜单里的附件动作（r3z）；空表 = 不画这一组。
  final List<SkillSlashAttachment> attachments;

  /// 选中一条附件动作（开原生选择器）。
  final ValueChanged<SkillSlashAttachment>? onPickAttachment;

  /// 跨组共享的高亮下标（0 起）；越界时夹到边界行。
  final int activeIndex;

  @override
  Widget build(BuildContext context) {
    final List<SkillSlashRow> rows = skillSlashRows(
      attachments: attachments,
      commands: commands,
      query: query,
      skills: skillCandidates,
    );
    if (rows.isEmpty) return const SizedBox.shrink();
    // 行序：附件动作 → 命令 → 技能（见 skillSlashRows）。按 isAttachment /
    // isSkill 两个谓词切三段，避免依赖各段计数相加。
    final int attachmentCount =
        rows.where((SkillSlashRow r) => r.isAttachment).length;
    final int commandEnd = attachmentCount +
        rows
            .skip(attachmentCount)
            .where((SkillSlashRow r) =>
                !r.isSkill && !r.isAttachment)
            .length;
    final int skillCount = rows.length - commandEnd;
    // 越界（比如上一次列表更长）时夹到边界：高亮不能落在空处。
    final int active = activeIndex < 0
        ? 0
        : (activeIndex >= rows.length ? rows.length - 1 : activeIndex);
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 6),
      child: Align(
        alignment: Alignment.centerLeft,
        child: DshMenuPanel(
          pal: pal,
          minWidth: 240,
          maxWidth: 420,
          maxHeight: 280,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              if (attachmentCount > 0)
                SkillSlashGroupView(
                  pal: pal,
                  sourceName: SkillSlashMenuLocale.attachmentSourceName,
                  rows: rows.sublist(0, attachmentCount),
                  activeRow: active < attachmentCount ? active : -1,
                  onPick: (int i) =>
                      onPickAttachment?.call(rows[i].attachment!),
                ),
              if (commandEnd > attachmentCount)
                SkillSlashGroupView(
                  pal: pal,
                  sourceName: 'command',
                  rows: rows.sublist(attachmentCount, commandEnd),
                  activeRow: active >= attachmentCount && active < commandEnd
                      ? active - attachmentCount
                      : -1,
                  onPick: (int i) =>
                      onPickCommand(rows[attachmentCount + i].command!),
                ),
              if (skillCount > 0)
                SkillSlashGroupView(
                  pal: pal,
                  sourceName: SkillSlashMenuLocale.skillSourceName,
                  rows: rows.sublist(commandEnd),
                  activeRow: active >= commandEnd ? active - commandEnd : -1,
                  onPick: (int i) => onPickSkill(rows[commandEnd + i].skillName!),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// 宿主侧粘合：把内核 skills/list 接成原版的每会话目录缓存
// ---------------------------------------------------------------------------

/// 一次目录拉取的宿主实现（原版 `skills.list({sessionId}, signal)`，
/// `dsh-client-ui-skill/src/client/index.ts:129-133`）。
typedef SkillCatalogLoad = Future<List<SkillEntry>> Function(String sessionId);

/// 宿主侧粘合：给 `SkillCatalogCache` 接一个 `skills/list` 取数，
/// 并暴露「当前查询的候选」这一条同步读法。
///
/// 为什么要有它：原版插件闭包里维护 `fetches` Map（单飞、失败不毒化、
/// 三个失效源，index.ts:96-161），这些语义已由 `ui/skill_view.dart:235`
/// 的 `SkillCatalogCache` 实现；缺的只是「谁来提供 fetch」与
/// 「谁来读已落定目录」。两者都在本类里，**一行接线**即可。
///
/// 数据缺口（见报告「阻塞」）：本内核的 `skills/list` 只回
/// `{path?,name,description,whenToUse?,modelInvocable}`，即**没有
/// userInvocable 字段**（内核已按原版 `skill-catalog.ts:78`
/// 的 `filter(isUserInvocable)` 先筛过一遍，所以字段缺席不影响本菜单）。
class SkillSlashCatalog {
  SkillSlashCatalog({required SkillCatalogLoad load, this.onListenerError})
      : cache = SkillCatalogCache(
          fetch: (String sessionId, SkillCatalogAbort abort) =>
              load(sessionId),
          onListenerError: onListenerError,
        );

  /// 每会话单飞的目录缓存（原版 fetches Map）。
  final SkillCatalogCache cache;

  final void Function(String sessionId, Object error)? onListenerError;

  /// 预热（原版 `warm(session)`，index.ts:186-191）：作用域诞生时先发一次拉取，
  /// 失败只上报不抛出；子智能体会话不预热（本内核无此概念，恒 false 由调用方定）。
  void warm(String sessionId) {
    unawaited(cache.catalog(sessionId).catchError(
      (Object _) => const <SkillEntry>[],
    ));
  }

  /// 该会话已落定的目录（同步）；没拉过/在飞/失败都是 null
  /// （原版 `settled`，index.ts:192-194 的 lexicon 同源）。
  List<SkillEntry>? settled(String sessionId) => cache.settled(sessionId);

  /// 当前查询下这一组的候选（原版 candidates 的同步快照）。
  List<SkillSlashCandidate> candidates({
    required String sessionId,
    required String query,
    bool isSubagentSession = false,
  }) {
    final List<SkillEntry>? settled = cache.settled(sessionId);
    // 目录未落定：原版此时菜单组处于 pending，不画（README.zh.md:32）。
    if (settled == null) return const <SkillSlashCandidate>[];
    return skillSlashCandidates(
      catalog: settled,
      query: query,
      isSubagentSession: isSubagentSession,
    );
  }

  /// 释放（原版注册 effect 的 teardown，index.ts:257-263）。
  void dispose() => cache.dispose();
}
