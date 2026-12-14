import 'package:material_ui/material_ui.dart';

import '../../dsh/theme.dart';
import '../dsh_switch.dart';

/// 「子智能体」设置页。
///
/// ## 原版依据（路径相对 node_modules/@deepseek-ai/）
///
/// 页面注册与两份表单的组装：
/// - dsh-client-ui-settings-subagent/src/client/index.ts:85-92 —— 页面挂到插件页的
///   `plugins.item` slot，id 'subagent'、**order 10**、label = t('subagentTitle')，
///   且只在 Host 服务 `subagent` 或 `subagent-model-selection-settings` 时注册
///   （:85 用 configForms.whileServed 包住 slots.register）。
/// - 同 slot 兄弟页的 order：agent-loop 30 / shell 40（各自 client/index.ts）；
///   本仓扁平导航里的落位见报告「接线需求」。
/// - 两个 namespace 名：index.ts:50 SUBAGENT_NS = 'subagent'；
///   subagent-model-selection-card-controller.ts:9
///   SUBAGENT_MODEL_SELECTION_NS = 'subagent-model-selection-settings'。
/// - 卡片结构：SubagentCard.tsx:22-52 —— view === 'summary' 时整卡只回一行
///   t('subagentDescription')（:27）；页面态是 SettingsForm 里两个 section，
///   各自 {limits.available ? <section> : null}（:32-49），section 内先 h3 标题
///   再字段（:34-37 / :43-46）。
/// - 表单外壳与「没有数据」分支：SubagentCard.tsx:30 的 SettingsForm
///   （labels=formLabels(t)、state=subagentCardShell(...)）；其 available=false 分支
///   只画一行 label-tertiary 文案、不画字段也不画 footer（宿主镜像实现
///   dsh-core-cpp/src/pluginhost/shims/ui-primitives/blocks.js:2246-2248，
///   与 SettingsForm.module.css 的 .unavailable 同源）。
/// - 字段规格：subagent-limits-card-controller.ts:10-13（字段名 maxDepth /
///   maxActiveSubagents）、:28-39（limitField 判据 Number.isSafeInteger +
///   >= minimum + !Object.is(value,-0)）、:48（maxDepth 下限 0、
///   maxActiveSubagents 下限 **1**）。
/// - 宿主默认值与上下限（本机没有 namespace，只能拿宿主默认值做只读展示）：
///   dsh-subagent/src/index.ts:186-191（Config 两个字段）、:195-198
///   （schemastery 默认 maxDepth=1 / maxActiveSubagents=8，min 0 / min 1）。
/// - 模型授权默认关闭：dsh-tool-subagent/src/model-selection-settings.ts:45-48
///   （enabled 默认 false、allowedModels 默认空数组）。
/// - 只读 / 不可用 / 保存文案：locales.ts:105-109 的 formLabels 五键。
///
/// 尺寸与配色（px 即逻辑像素，逐条照抄原版 CSS）：
/// - SubagentCard.module.css:1-12 —— .section { min-width:0; padding:16px 0 }、
///   .heading { margin:0; font-size:13px; font-weight:600; line-height:1.5;
///   color:--dsw-alias-label-primary }。
/// - SubagentLimitsFields.module.css:1-5 —— .limits 是
///   grid-template-columns: repeat(auto-fit, minmax(min(220px,100%),1fr))、gap:16px。
/// - SubagentLimitsFields.module.css:16-41 —— 深度示例表：width:100%、margin:8px 0、
///   上下 0.5px border-l2、text-align:left；th/td padding:6px 0、vertical-align:top；
///   th width:24px、padding-right:8px、font-weight:500、tabular-nums；
///   tr + tr 上边 0.5px border-l2。
/// - 值控件 fields CSS（宿主镜像 dsh-core-cpp/.../ui-primitives/data.js 的
///   cssSheets.fields，与原版 fields.module.css 同源）：.field 纵向 gap 6、
///   padding:12px 0、相邻字段上边 0.5px border-l2；.label 13px w500 line-height 1.5，
///   label-primary；.helpButton 24×24、圆角 8、label-tertiary；.help label-secondary、
///   padding:10px 0 0、12px/1.6、段间 8px；.input 高 **34**、圆角 12、0.5px border-l4、
///   底色 bg-layer-3、padding:0 12px、13px/1.5；禁用态文字 label-tertiary。
/// - SettingsForm CSS（同上 data.js 的 cssSheets.SettingsForm）：.footer
///   align-items:center、gap:8px、padding-top:16px；.save 圆角 12、底色
///   --dsw-alias-label-primary、文字 --dsw-alias-bg-layer-3、padding:5px 14px、
///   13px/1.5、禁用 opacity:.4；.unavailable label-tertiary、margin:0 0 12px、12px/1.5。
/// - SubagentModelSelectionFields.module.css:1-44 —— .permission 纵向 gap 6、
///   padding:12px 0；.toggleRow flex、align-items:flex-start、
///   justify-content:space-between、gap:16px、13px/1.5 label-primary；
///   .hint 12px/1.5 label-tertiary。
/// - Switch 规格沿用本仓 DshSwitch（逐行对齐 ui-primitives/Switch.module.css）。
///
/// ## 与原版的差异（每条都有原因，报告里也列了）
///
/// 1. **本机内核没有子智能体能力，也没有这两个设置命名空间**，所以整页只做只读
///    形状展示，绝不写回、绝不新造 namespace：
///    - dsh-core-cpp/src 全树 grep：subagents / startActivation / SubagentRuntime
///      0 命中；插件宿主 shim 里 subagent 一律为 null
///      （src/pluginhost/shims/ctx-data.js:452、slot-props.js:228）。
///    - 设置层已注册的 namespace 只有 llm / general / workspace / permission /
///      language / ui-theme / ui-chat / ui-conversation / ui-settings / models /
///      goal / agent-preset / compaction / bridge / image / pwsh / web /
///      web-deepseek-api / web-search-deepseek / tool-web
///      （src/settings/endpoints.cc:261-749），没有 subagent。
/// 2. 原版在 namespace 不被服务时整页不注册
///    （`ui-settings-subagent/src/client/index.ts:85-92` 的
///    `ctx.configForms.whileServed`），available=false 时
///    SettingsForm 只画一行 unavailable。本 section 仍把「设置项的形状」画出来
///    （两个字段、开关、保存按钮），但全部禁用；并在最上方用原版 unavailable 文案
///    + 一行本机事实说明。原版没有这条常驻说明行（见差异 4）。
/// 3. 字段值 1 / 8 来自宿主的合成默认值（dsh-subagent/src/index.ts:197）。
///    原版这两个值来自 namespace 的 value；本机没有 namespace，只能显示默认值并
///    标注来源（见 subagentKernelMissingNote）。
/// 4. 底部「保存」按钮保留但永远禁用：原版 SettingsForm 在 available=false 时
///    早退、不画 footer（blocks.js:2246-2248）。保留它是为了完整呈现形状。
/// 5. 模型列表（fieldset + 按提供方分组 + 逐路由勾选）不画：原版只在
///    state.enabled 为真时才画（SubagentModelSelectionFields.tsx:77-122），而
///    enabled 的默认值是 false（model-selection-settings.ts:46），本机又改不了它。
///    这里照原版「关」分支：开关 + subagentModelSelectionOff 说明。
/// 6. --dsw-alias-bg-layer-4（帮助按钮展开态底色、模型行 hover）在
///    dsh-client-ui-theme/src/styles 里根本没定义（grep 0 命中），原版 CSS 那条
///    声明本来就是无效的；照这个事实用透明，不自己编颜色。
/// 7. --dsw-alias-label-error（SettingsForm .failed 的文字色）同样未定义
///   （grep 0 命中）。本页永不写回，failed 分支不可达，因此不画。
/// 8. 除 bg-layer-3 与 error 外取色都走 DshPalette；bg-layer-3 见
///   subagentLayerThree，error 见 subagentErrorLight / subagentErrorDark。

class SubagentSection extends StatelessWidget {
  const SubagentSection({
    super.key,
    required this.pal,
    this.hostDefaultsAbsent = true,
  });

  final DshPalette pal;

  /// 本机是否没有 subagent 设置命名空间（默认 true，事实如此）。
  ///
  /// 保留这个开关而不是把话说死：一旦内核补上 namespace，调用方置 false、
  /// 把真实值从 [subagentLimitsFields] 的入参喂进来即可，界面形状不用改。
  /// 原版对应的判据是 snapshot.status === 'ready'
  /// （subagent-limits-card-controller.ts:49-53 的 available）。
  final bool hostDefaultsAbsent;

  @override
  Widget build(BuildContext context) {
    return ListView(
      padding: EdgeInsets.zero,
      children: <Widget>[
        _header(),
        const SizedBox(height: 16),
        if (hostDefaultsAbsent) ...<Widget>[
          _notice(subagentUnavailableText),
          const SizedBox(height: 8),
          _notice(subagentKernelMissingNote),
        ],
        _section(
          subagentLimitsTitleText,
          children: <Widget>[subagentLimitsFields(pal, null)],
        ),
        _section(
          subagentModelSelectionTitleText,
          children: <Widget>[subagentModelSelectionFields(pal, null)],
        ),
        _footer(),
      ],
    );
  }

  // ------------------------------------------------------------------ 页头

  /// 页头：标题取 subagentTitle（index.ts:89 的 nav label），
  /// 简介取 subagentDescription（SubagentCard.tsx:27 的 summary 文案）。
  ///
  /// 字号沿用本仓其它 section 的页头档（16/24 w500 + 14/22 label-tertiary，
  /// 见 web_search_section.dart:569-588 的 _header）；原版 nav label 本身没有
  /// 字号声明，那一档由 SettingsRoot 的导航样式给。
  Widget _header() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Text(
          subagentTitleText,
          style: TextStyle(
            fontSize: 16,
            height: 24 / 16,
            fontWeight: FontWeight.w500,
            color: pal.labelPrimary,
          ),
        ),
        const SizedBox(height: 4),
        Text(
          subagentDescriptionText,
          style: TextStyle(
            fontSize: 14,
            height: 22 / 14,
            color: pal.labelTertiary,
          ),
        ),
      ],
    );
  }

  /// 一行提示。排版同 SettingsForm 的 .readOnly / .unavailable：
  /// 12px/1.5、label-tertiary（cssSheets.SettingsForm，与
  /// SettingsForm.module.css 同源）。
  Widget _notice(String text) {
    return Text(
      text,
      style: TextStyle(fontSize: 12, height: 1.5, color: pal.labelTertiary),
    );
  }

  /// 一个 section：.section { min-width:0; padding:16px 0 } + h3 .heading
  /// （SubagentCard.tsx:34-36、SubagentCard.module.css:1-12）。
  Widget _section(String title, {required List<Widget> children}) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Text(
            title,
            style: TextStyle(
              fontSize: 13,
              height: 1.5,
              fontWeight: FontWeight.w600,
              color: pal.labelPrimary,
            ),
          ),
          ...children,
        ],
      ),
    );
  }

  // ------------------------------------------------------------------ footer

  /// SettingsForm footer：align-items:center、gap:8px、padding-top:16px，
  /// 内含一颗 .save 按钮（本页只有它一个子项，所以靠左）。
  ///
  /// 永远禁用：原版 blocked 判据是 !dirty || invalid || saving
  /// （blocks.js:2249）；本机没有可写字段，dirty 恒假。
  Widget _footer() {
    return Padding(
      padding: const EdgeInsets.only(top: 16),
      child: Row(
        children: <Widget>[
          // .save:disabled { opacity: .4 }。
          Opacity(
            opacity: 0.4,
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 5),
              decoration: BoxDecoration(
                // background: --dsw-alias-label-primary。
                color: pal.labelPrimary,
                borderRadius: BorderRadius.circular(DshRadius.md),
              ),
              child: Text(
                subagentSaveText,
                style: TextStyle(
                  fontSize: 13,
                  height: 1.5,
                  // color: --dsw-alias-bg-layer-3。
                  color: subagentLayerThree(pal),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

// ------------------------------------------------- 运行限制字段（可独立渲染）

/// 两个限制字段，照 .limits 的
/// repeat(auto-fit, minmax(min(220px,100%),1fr)) + gap:16px
/// （SubagentLimitsFields.module.css:1-5）。
///
/// 手机竖屏内容区通常窄于 236，按 CSS 的算法就是 1 列；这里不写死单列，
/// 而是用 [subagentLimitsColumns] 按同一个公式算，宽屏（平板/横屏）才对得上。
///
/// @param maximumDepth 非 null 表示「有真实 namespace 值」（供将来接线使用）；
///        本机传 null，回落到宿主默认值。
Widget subagentLimitsFields(DshPalette pal, int? maximumDepth) {
  final int depth = maximumDepth ?? subagentHostDefaultMaxDepth;
  return LayoutBuilder(
    builder: (BuildContext context, BoxConstraints constraints) {
      final double available = constraints.maxWidth;
      final int columns = subagentLimitsColumns(available);
      final List<Widget> fields = <Widget>[
        _limitField(
          pal,
          id: subagentDepthFieldId,
          label: subagentMaxDepthText,
          value: '$depth',
          helpLabel: subagentDepthHelpLabelText,
          help: <Widget>[
            SubagentHelpParagraph(
              pal: pal,
              text: subagentDepthHelpText,
              topGap: 0,
            ),
            SubagentDepthTable(pal: pal),
            SubagentHelpParagraph(
              pal: pal,
              text: subagentDepthOverrideText,
              topGap: 0,
            ),
          ],
        ),
        _limitField(
          pal,
          id: subagentCapacityFieldId,
          label: subagentMaxActiveText,
          value: '$subagentHostDefaultMaxActiveSubagents',
          helpLabel: subagentCapacityHelpLabelText,
          help: <Widget>[
            SubagentHelpParagraph(
              pal: pal,
              text: subagentCapacityHelpText,
              topGap: 0,
            ),
          ],
        ),
      ];
      if (columns <= 1) {
        // 单列时 CSS 的 grid gap 仍生效：两行之间 16。
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            fields[0],
            const SizedBox(height: 16),
            fields[1],
          ],
        );
      }
      final double slot = (available - 16.0 * (columns - 1)) / columns;
      return Wrap(
        spacing: 16,
        runSpacing: 16,
        children: <Widget>[
          for (final Widget f in fields) SizedBox(width: slot, child: f),
        ],
      );
    },
  );
}

/// 一个限制字段的薄封装：给 SubagentValueField 一个稳定的 key。
///
/// key 用原版字段 id（SubagentLimitsFields.tsx:24/48），将来接线时按 id
/// 定位草稿字段不用再改界面。
Widget _limitField(
  DshPalette pal, {
  required String id,
  required String label,
  required String value,
  required String helpLabel,
  required List<Widget> help,
}) {
  return SubagentValueField(
    key: ValueKey<String>('subagent-field-$id'),
    pal: pal,
    label: label,
    value: value,
    helpLabel: helpLabel,
    help: help,
  );
}

// ------------------------------------------------------------ 模型选择字段

/// 权限开关 + 说明。原版 .permission { gap:6px; padding:12px 0 }、
/// .toggleRow（13/1.5 label-primary，左右两端）、.hint（12/1.5 label-tertiary），
/// 见 SubagentModelSelectionFields.module.css:1-44 与
/// SubagentModelSelectionFields.tsx:63-76。
///
/// 开关值固定 false：宿主默认关闭（model-selection-settings.ts:46）。
/// 原版开关 disabled 判据是 !state.writable || state.saving（tsx:69）。
///
/// @param enabled 非 null 表示「有真实 namespace 值」（供将来接线使用）；
///        本机传 null，走宿主默认值 false。
Widget subagentModelSelectionFields(DshPalette pal, bool? enabled) {
  final bool on = enabled ?? false;
  return Padding(
    padding: const EdgeInsets.symmetric(vertical: 12),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Expanded(
              child: Text(
                subagentModelSelectionToggleText,
                style: TextStyle(
                  fontSize: 13,
                  height: 1.5,
                  color: pal.labelPrimary,
                ),
              ),
            ),
            const SizedBox(width: 16),
            // onChanged == null 即禁用：DshSwitch 按原版 :disabled 整体 0.5
            // 透明（Switch CSS .Switch_switch:disabled{opacity:.5}）。
            DshSwitch(value: on, onChanged: null),
          ],
        ),
        const SizedBox(height: 6),
        Text(
          // 原版 t(state.enabled ? 'subagentModelSelectionChoose'
          // : 'subagentModelSelectionOff')（tsx:73-75）；本机恒走「关」。
          on
              ? subagentModelSelectionChooseText
              : subagentModelSelectionOffText,
          style: TextStyle(fontSize: 12, height: 1.5, color: pal.labelTertiary),
        ),
      ],
    ),
  );
}

// -------------------------------------------------------------------- 纯函数

/// 按 .limits 的 repeat(auto-fit, minmax(min(220px,100%),1fr)) 算列数。
///
/// CSS auto-fit 的语义：每列最小 min(220px, 当前可用宽)，列间 gap 16；
/// 能塞几列就塞几列，至少 1 列。available <= 0 时也回 1（不该拿到 0）。
///
/// 纯函数，测试直接打表：288 -> 1，480 -> 2，700 -> 3。
int subagentLimitsColumns(double available) {
  if (available <= 0) return 1;
  final double minimum = available < 220 ? available : 220;
  if (minimum <= 0) return 1;
  // n 列需要 n*minimum + (n-1)*16 <= available。
  final int columns = ((available + 16.0) / (minimum + 16.0)).floor();
  return columns < 1 ? 1 : columns;
}

/// 限制值是否被接受（原版 subagent-limits-card-controller.ts:28-39）：
/// 安全整数 + 不小于该字段下限 + 不是 -0。
///
/// 本页输入框只读，这个函数留给将来接线与测试：判据与原版逐条相同。
bool subagentLimitAccepts(int? value, int minimum) {
  if (value == null) return false;
  if (value < minimum) return false;
  // Number.isSafeInteger 的边界；Dart VM 的 int 是 64 位，取同一边界。
  const int maxSafeInteger = 9007199254740991;
  if (value > maxSafeInteger || value < -maxSafeInteger) return false;
  // Object.is(value, -0)：Dart 的 int 没有 -0，恒不触发。
  return true;
}

/// --dsw-alias-bg-layer-3：DshPalette 没有这个 token，按 design-platform.css
/// 的两处取值换算 —— 亮色 = neutral-bluish-00（纯白，:183）；暗色 =
/// neutral-bluish-800（rgb(53,54,56)，:335，与 DshPalette.modulePlatform 同值）。
Color subagentLayerThree(DshPalette pal) =>
    pal.dark ? pal.modulePlatform : DshColors.nb00;

/// --dsw-alias-state-error-primary 的两种取值：亮色 red-600 rgb(236,19,19)，
/// 暗色 red-400 rgb(242,90,90)（design-platform.css:288 / :440）。
/// 本页目前没有可达的错误分支（永不写回），保留给接线后的失败提示。
const Color subagentErrorLight = Color(0xFFEC1313);
const Color subagentErrorDark = Color(0xFFF25A5A);

// ---------------------------------------------------------------- 共享小组件

/// 只读的值控件：.input 的禁用态 —— 高 34、圆角 12、0.5px border-l4、
/// 底色 bg-layer-3、左右 padding 12、13px/1.5、文字 label-tertiary。
class SubagentReadOnlyInput extends StatelessWidget {
  const SubagentReadOnlyInput({
    super.key,
    required this.pal,
    required this.value,
  });

  final DshPalette pal;
  final String value;

  @override
  Widget build(BuildContext context) {
    return Container(
      height: 34,
      padding: const EdgeInsets.symmetric(horizontal: 12),
      alignment: Alignment.centerLeft,
      decoration: BoxDecoration(
        color: subagentLayerThree(pal),
        borderRadius: BorderRadius.circular(DshRadius.md),
        border: Border.all(color: pal.borderL4, width: 0.5),
      ),
      child: Text(
        value,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(
          fontSize: 13,
          height: 1.5,
          color: pal.labelTertiary,
          // .limit input { font-variant-numeric: tabular-nums }。
          fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
        ),
      ),
    );
  }
}

/// 一个值字段（原版 SettingsValueField 的形状）：标签 + 信息按钮 + 只读值 +
/// （展开时）说明区。
///
/// 结构照宿主镜像的 SettingsValueField（blocks.js:2279-2359）：
/// `head`（labelGroup + helpButton，可选 badges）→ input → message → help。
/// 本机没有用户覆盖，所以 badges（已覆盖 / 恢复默认）整块不画。
///
/// 只读：原版 disabled 判据是 !state.writable || state.saving
/// （SubagentLimitsFields.tsx:44/51），本机 writable 恒假。
class SubagentValueField extends StatefulWidget {
  const SubagentValueField({
    super.key,
    required this.pal,
    required this.label,
    required this.value,
    required this.helpLabel,
    required this.help,
  });

  final DshPalette pal;
  final String label;
  final String value;
  final String helpLabel;
  final List<Widget> help;

  @override
  State<SubagentValueField> createState() => _SubagentValueFieldState();
}

class _SubagentValueFieldState extends State<SubagentValueField> {
  /// 说明区是否展开（原版 helpOpen，`ui-primitives/src/settings-form/fields.tsx:59-63`
  /// 与 `:72`；原引用写 `blocks.js:2279-2281`，原版没有这个文件，
  /// 检索关键词：helpOpen / helpButton / 设置项信息按钮）。
  bool _helpOpen = false;

  @override
  Widget build(BuildContext context) {
    final DshPalette pal = widget.pal;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        // .head：align-items:center、gap:8px、display:flex。
        Row(
          children: <Widget>[
            Expanded(
              child: Text(
                widget.label,
                style: TextStyle(
                  fontSize: 13,
                  height: 1.5,
                  fontWeight: FontWeight.w500,
                  color: pal.labelPrimary,
                ),
              ),
            ),
            SubagentInfoButton(
              pal: pal,
              semanticLabel: widget.helpLabel,
              open: _helpOpen,
              onTap: () => setState(() => _helpOpen = !_helpOpen),
            ),
          ],
        ),
        const SizedBox(height: 6),
        SubagentReadOnlyInput(pal: pal, value: widget.value),
        if (_helpOpen)
          // fields.help：padding:10px 0 0；12px/1.6；label-secondary。
          Padding(
            padding: const EdgeInsets.only(top: 10),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: widget.help,
            ),
          ),
      ],
    );
  }
}

/// 信息按钮（原版 fields.helpButton：24×24、圆角 8、label-tertiary；展开态
/// 底色 bg-layer-4 —— 该 token 在原版主题里未定义，见文件头差异 6，
/// 所以只用文字色变化表示展开）。
class SubagentInfoButton extends StatelessWidget {
  const SubagentInfoButton({
    super.key,
    required this.pal,
    required this.semanticLabel,
    required this.open,
    required this.onTap,
  });

  final DshPalette pal;
  final String semanticLabel;
  final bool open;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      label: semanticLabel,
      button: true,
      expanded: open,
      child: GestureDetector(
        onTap: onTap,
        behavior: HitTestBehavior.opaque,
        child: Container(
          width: 24,
          height: 24,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            // 展开态 background: --dsw-alias-bg-layer-4（未定义 token），
            // 所以没有底色可画。
            color: Colors.transparent,
            borderRadius: BorderRadius.circular(DshRadius.sm),
          ),
          child: Icon(
            Icons.info_outline,
            size: 12,
            color: open ? pal.labelSecondary : pal.labelTertiary,
          ),
        ),
      ),
    );
  }
}

/// 说明区里的一段：p { margin: 0 }、p + p { margin-top: 8px }，
/// 12px/1.6 label-secondary。
class SubagentHelpParagraph extends StatelessWidget {
  const SubagentHelpParagraph({
    super.key,
    required this.pal,
    required this.text,
    this.topGap = 8,
  });

  final DshPalette pal;
  final String text;

  /// 与上一段之间的间距；与说明区顶端相接的首段传 0。
  final double topGap;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: EdgeInsets.only(top: topGap),
      child: Text(
        text,
        style: TextStyle(fontSize: 12, height: 1.6, color: pal.labelSecondary),
      ),
    );
  }
}

/// 深度说明里的两行示例表（.depthTable，SubagentLimitsFields.module.css:16-41）。
class SubagentDepthTable extends StatelessWidget {
  const SubagentDepthTable({super.key, required this.pal});

  final DshPalette pal;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: Container(
        decoration: BoxDecoration(
          border: Border(
            top: BorderSide(color: pal.borderL2, width: 0.5),
            bottom: BorderSide(color: pal.borderL2, width: 0.5),
          ),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            _row('0', subagentDepthZeroText, divider: false),
            _row('1', subagentDepthOneText, divider: true),
          ],
        ),
      ),
    );
  }

  Widget _row(String key, String text, {required bool divider}) {
    return Container(
      decoration: divider
          ? BoxDecoration(
              border: Border(top: BorderSide(color: pal.borderL2, width: 0.5)),
            )
          : null,
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          // th: width:24px; padding-right:8px; font-weight:500; tabular-nums。
          SizedBox(
            width: 24,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(0, 6, 8, 6),
              child: Text(
                key,
                style: TextStyle(
                  fontSize: 12,
                  height: 1.6,
                  fontWeight: FontWeight.w500,
                  color: pal.labelPrimary,
                  fontFeatures: const <FontFeature>[
                    FontFeature.tabularFigures(),
                  ],
                ),
              ),
            ),
          ),
          // td: padding: 6px 0; vertical-align: top。
          Expanded(
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 6),
              child: Text(
                text,
                style: TextStyle(
                  fontSize: 12,
                  height: 1.6,
                  color: pal.labelSecondary,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

// ------------------------------------------------------------ 文案与字段常量

// 文案逐字取自 dsh-client-ui-settings-subagent/locale/zh.json 的 meta 与
// src/client/locales.ts:64-100 的 zh 字典。

const String subagentTitleText = '子智能体';
const String subagentDescriptionText = '设置子智能体的递归层级、数量和模型。';
const String subagentLimitsTitleText = '运行限制';
const String subagentMaxDepthText = '最大递归深度';
const String subagentDepthHelpLabelText = '最大递归深度说明';
const String subagentDepthHelpText = '限制 Agent 创建子智能体的递归层级。';
const String subagentDepthZeroText = '禁用子智能体';
const String subagentDepthOneText = '仅允许主 Agent 创建子智能体';
const String subagentDepthOverrideText =
    '如果某个工具单独设置了最大递归深度，以该工具的设置为准。';
const String subagentMaxActiveText = '子智能体并行数量上限';
const String subagentCapacityHelpLabelText = '子智能体并行数量上限说明';
const String subagentCapacityHelpText =
    '同一主 Agent 下，所有递归层级同时存活的子智能体总数，主 Agent 不计入。'
    '达到上限时，新的启动请求会被拒绝。';
const String subagentModelSelectionTitleText = '模型选择';
const String subagentModelSelectionToggleText = '允许 Agent 为子智能体选择模型';
const String subagentModelSelectionChooseText =
    '开启后，Agent 可以从下方授权模型中，为每个子智能体选择提供方、模型和推理强度。'
    '仅影响新会话。';
const String subagentModelSelectionOffText =
    '关闭后，子智能体使用配置的默认模型或继承父 Agent 的模型；已选模型会保留。';
const String subagentUnavailableText = '该插件当前未加载，暂时无法配置。';
const String subagentSaveText = '保存';

/// 宿主的合成默认值（dsh-subagent/src/index.ts:196-197 的 schemastery default）。
const int subagentHostDefaultMaxDepth = 1;
const int subagentHostDefaultMaxActiveSubagents = 8;

/// 两个限制字段的下限（subagent-limits-card-controller.ts:48）。
const int subagentMaxDepthMinimum = 0;
const int subagentMaxActiveMinimum = 1;

/// 字段名：宿主 subagent 设置分节的键
/// （subagent-limits-card-controller.ts:11-12）。
const String subagentMaxDepthField = 'maxDepth';
const String subagentMaxActiveField = 'maxActiveSubagents';

/// 原版字段 id（SubagentLimitsFields.tsx:24 / :48）。
const String subagentDepthFieldId = 'plugin-config-subagent-depth';
const String subagentCapacityFieldId = 'plugin-config-subagent-capacity';

/// 本机缺能力的事实说明（原版没有这一行，原因见文件头差异 2/4）。
const String subagentKernelMissingNote =
    '本机内核既没有子智能体运行时，也没有 subagent / '
    'subagent-model-selection-settings 这两个设置命名空间，因此下面只能只读展示'
    '这些设置项的形状，无法保存，也不会替你造一份存储。';
