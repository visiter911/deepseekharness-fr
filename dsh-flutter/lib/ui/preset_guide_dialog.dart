/// Agent 预设卡片脚注的两枚按钮落地的那一页：只读指南（「模式说明」/「如何使用」两页签）。
///
/// 原版依据（路径相对 node_modules/@deepseek-ai/）：
///   * 入口：卡片脚注两枚 ghost 按钮，aria-label 是「模式说明: {名称}」「如何使用: {名称}」，
///     打开同一个指南、只是初始页签不同 ——
///     dsh-client-ui-agent-preset/src/client/AgentPresetSection.tsx:141-147
///     （setGuide({content: help, page: 'explanation'}) / page: 'usage'）；挂载 :162（PresetGuideDialog）。
///   * 只帮「已知的内置预设」：presetGuide(id, trust) 只在 trust === 'system' 时返回指南 ——
///     PresetGuideDialog.tsx:19-34。
///   * 指南页结构：headless Modal（宽 min(640,100%)、高 min(600,100%)、
///     guideHeader padding 24 24 20 28、标题 20/28 600、intro 14/22 secondary、
///     关闭键 32×32 r-md）→ 段页签（margin 0 28 22）→ 面板（padding 0 24 24 28、
///     正文 16px、h3 16/24 600 margin 28 0 10、段落 16/1.625）——
///     PresetGuideDialog.tsx:111-159 与 PresetGuideDialog.module.css:1-146。
///   * 「如何使用」页把 Markdown 按 '### ' 切成「示例任务」段，每段标题旁一枚
///     neutral Tag（图标 + 「示例任务」）—— PresetGuideDialog.tsx:55-80；
///     data-guide-page='usage' 时段落降到 14/22 secondary、段间距 28 —— CSS:107-146。
///   * 文案键 modeExplanation / howToUse / guideSections / guideExampleTask / guideCopy /
///     guideCopied / guideFootnotes —— locales.ts:82-88；四档说明与示例 —— guide-locales.ts:81-154（guideZh）。
///   * 快捷键：Esc 只关这一层 —— PresetGuideDialog.tsx:103-109。
///
/// 这里照抄结构与文案；「打开」由调用方接线（见报告「接线需求」）。
library;

import 'package:material_ui/material_ui.dart';

import '../dsh/icons.dart';
import '../dsh/theme.dart';
import 'motion.dart';

// ---------------------------------------------------------------------------
// 文案（guide-locales.ts:81-154 的 guideZh，逐字照抄）
// ---------------------------------------------------------------------------

/// 指南的固定文案（locales.ts:82-88）。
class PresetGuideCopy {
  PresetGuideCopy._();

  static const String modeExplanation = '模式说明';
  static const String howToUse = '如何使用';
  static const String guideSections = '帮助内容';
  static const String guideExampleTask = '示例任务';
  static const String close = '关闭';
}

/// 一档预设的指南文本（explanation / usage 都是 Markdown）。
@immutable
class PresetGuide {
  const PresetGuide({
    required this.id,
    required this.name,
    required this.intro,
    required this.explanation,
    required this.usage,
  });

  final String id;
  final String name;
  final String intro;
  final String explanation;
  final String usage;
}

/// 以 '### ' 开头的段落。
@immutable
class GuideSection {
  const GuideSection({required this.title, required this.body});

  final String title;
  final String body;
}

/// 把一段指南 Markdown 按 '### ' 切段（PresetGuideDialog.tsx:64 的 split(/(?=^### )/m)）。
///
/// 原版随后 slice(4, headingEnd) 取标题、slice(headingEnd+1) 取正文；
/// 没有 '### ' 的文本整段当一个无标题段落，后续无标题碎片并入前一段。
List<GuideSection> splitGuideSections(String text) {
  final List<GuideSection> out = <GuideSection>[];
  final List<String> chunks = text.split(RegExp(r'(?=^### )', multiLine: true));
  for (final String chunk in chunks) {
    if (chunk.isEmpty) continue;
    if (!chunk.startsWith('### ')) {
      if (out.isEmpty) {
        out.add(GuideSection(title: '', body: chunk));
      } else {
        final GuideSection last = out.removeLast();
        out.add(GuideSection(title: last.title, body: '${last.body}\n\n$chunk'));
      }
      continue;
    }
    final int headingEnd = chunk.indexOf('\n');
    if (headingEnd < 0) {
      out.add(GuideSection(title: chunk.substring(4), body: ''));
      continue;
    }
    out.add(GuideSection(
      title: chunk.substring(4, headingEnd),
      body: chunk.substring(headingEnd + 1),
    ));
  }
  return out;
}

/// 四档内置预设的指南（guide-locales.ts:81-154）。
///
/// 只收录原版 guides 表里那四档（PresetGuideDialog.tsx:19-24）：
/// standard / ptc / minimal / cordis。文本逐字取自 guideZh。
const Map<String, PresetGuide> kPresetGuides = <String, PresetGuide>{
  'standard': PresetGuide(
    id: 'standard',
    name: '标准模式',
    intro: '新建任务时选择「标准模式」，说明要完成什么、相关文件在哪里，以及怎样判断任务完成。',
    explanation: '### 工作方式\n'
        'Agent 直接调用工具来读写文件、检索资料和执行终端命令。包含 Skills、计划、目标、子 Agent、工作流、插件管理和上下文压缩等能力。\n\n'
        '对于 DSH 相关问题以及你要求的插件或预设工作，dsh-doc skill 引导 Agent 查阅已安装的文档和源码。其指令仅在被要求加载或与当前任务相关时加载；加载该 skill 不会改变文件、工具或 profile。\n\n'
        '### 什么时候选\n'
        '日常编程、文件处理和资料整理可以从这里开始。标准模式也能编写脚本、批量处理文件；PTC 改变的是工具调用方式，批量任务并不必须使用 PTC。',
    usage: '### 修复一个问题\n'
        '> 搜索表单连续提交两次后，结果会消失。请定位原因、修复问题并运行相关测试，最后说明原因和修改内容。\n\n'
        '预期产出：代码修改、相关测试结果，以及问题原因说明。\n\n'
        '### 整理项目资料\n'
        '> 阅读项目中的 Markdown 记录，整理已经达成的结论和仍待确认的问题，并附上对应文件链接。\n\n'
        '预期产出：一份带来源引用的总结，方便回到原文核对。',
  ),
  'ptc': PresetGuide(
    id: 'ptc',
    name: 'PTC 模式',
    intro: '新建任务时选择「PTC 模式」，说明输入文件、处理规则和输出格式。代码由 Agent 编写。',
    explanation: '### 怎样调用工具\n'
        'PTC 是 Programmatic Tool Calling，即通过程序调用工具。当前内置预设让 Agent 通过 run_code 编写 TypeScript 程序，使用生成的工具 SDK 发起调用。程序可以组织循环、条件判断、错误处理，以及适合并发执行的调用。\n\n'
        '### 哪些结果交给模型\n'
        '工具返回的数据先交给程序，经过筛选、计算或合并，再通过输出或返回值交给模型；图片结果会另行附加。程序中的工具调用仍会被记录，也仍受工具权限约束。\n\n'
        '### 与标准模式的区别\n'
        '两种模式都能编程、批量处理文件。标准模式直接向模型提供各个工具；PTC 让模型用代码组织工具调用。当前 PTC 预设未启用 workflow 和插件管理工具。速度和 token 用量取决于具体任务与结果处理方式。',
    usage: '### 批量检查配置文件\n'
        '> 检查 configs/ 下所有 JSON 文件，按照 schema.json 找出缺失字段和不合法的值。每个问题写成 CSV 中的一行；读取失败的文件也记入报告，继续检查其余文件。保留原文件。\n\n'
        '预期产出：问题汇总和一份 CSV 报告。程序可以对多份文件执行相同检查，处理单个文件的失败，再汇总结果。\n\n'
        '### 汇总错误日志\n'
        '> 分析 logs/ 下的日志，按服务和错误类型统计次数，列出出现最多的十类错误，每类保留一条示例。完整统计另存为 CSV。\n\n'
        '预期产出：高频错误摘要和完整统计表。中间数据可以先在程序中聚合，再把汇总交给模型。',
  ),
  'minimal': PresetGuide(
    id: 'minimal',
    name: '极简模式',
    intro: '新建任务时选择「极简模式」。做对照测试时，保持模型、权限、任务输入和工作区起始状态一致。',
    explanation: '### 保留哪些能力\n'
        '提供持久 Shell 和 read_image 工具，并使用固定系统提示词。读取图片需要支持图片输入的模型。上下文压力达到阈值时自动压缩较早历史；Agent 空闲时可输入 /compact 手动压缩。内置预设不加载 Skills、计划，也不注入标准运行时上下文。\n\n'
        '### 什么时候选\n'
        '适合作为实验和对照测试的基线。Agent 仍能通过终端命令读写文件、运行脚本，但缺少管理长任务的内置辅助能力。工具少，不代表对新手更容易。',
    usage: '### 对比基础修复表现\n'
        '> 运行这个项目的测试，找出失败原因，做最小修复，再运行相关测试并报告结果。\n\n'
        '分别用标准模式和极简模式，从相同的工作区状态执行这条任务，对比完成情况、工具调用和最终修改。极简模式会通过终端命令完成这些操作。',
  ),
  'cordis': PresetGuide(
    id: 'cordis',
    name: '创造模式',
    intro: '新建任务时选择「创造模式」，说明希望增加什么能力、从哪里使用，以及怎样验证效果。',
    explanation: '### 可以创造什么\n'
        '创造模式包含标准任务工具，并增加了运行时检查。标准模式和创造模式共用 dsh-doc 指引，用于插件和预设开发。Agent 可以创建插件来添加能力或界面，也可以创建预设，为特定工作组合工具和提示词。\n\n'
        '### 插件与模式的关系\n'
        '插件为 DSH 增加能力，例如工具、服务连接或界面入口。模式是一份 Agent 预设，用来选择任务可用的工具，并约定 Agent 的工作方式。自定义模式中也可以使用自己开发的插件。\n\n'
        '### 怎样让成果生效\n'
        '可以要求 Agent 完成安装并验证实际效果。插件可能即时加载，也可能需要重启，取决于修改内容；新建的模式在创建新任务时选择。',
    usage: '### 添加一个界面\n'
        '> 帮我写一个 DSH 插件，在侧栏增加「项目笔记」入口，列出当前工作区的 Markdown 文件，点击后能预览内容。完成安装并验证页面能打开。\n\n'
        '预期产出：带侧栏入口和预览页的插件，以及仍需完成的生效步骤。\n\n'
        '### 添加一个工具\n'
        '> 写一个插件，提供读取项目测试报告、汇总失败用例的工具。注册工具，并用一份示例报告验证调用结果。\n\n'
        '预期产出：可调用的新工具，以及一次示例调用的验证结果。\n\n'
        '### 创建自己的模式\n'
        '> 基于标准模式创建「代码审查」模式，优先检查潜在错误和测试缺口，指出文件与行号，修改文件前先询问我。保存成可选择的预设。\n\n'
        '预期产出：可在新任务中选择的自定义模式。审查要求用于指导 Agent，实际可执行的操作仍由权限设置决定。',
  ),
};

/// 按预设 id 取指南；未知 id 返回 null（PresetGuideDialog.tsx:32-34）。
///
/// [trust] 是预设来源：只有 'system' 的内置预设才有指南。
PresetGuide? presetGuideOf(String id, {String trust = 'system'}) {
  if (trust != 'system') return null;
  return kPresetGuides[id];
}

/// 指南的两个页签。
enum PresetGuidePage { explanation, usage }

/// 指南对话框（PresetGuideDialog.tsx:87-159 的替身）。
///
/// 用法：showDialog(builder: (_) => PresetGuideDialog(pal: pal, guide: guide, initialPage: ...))。
class PresetGuideDialog extends StatefulWidget {
  const PresetGuideDialog({
    super.key,
    required this.pal,
    required this.guide,
    this.initialPage = PresetGuidePage.explanation,
    this.onClose,
  });

  final DshPalette pal;
  final PresetGuide guide;
  final PresetGuidePage initialPage;

  /// 关闭回调；缺省直接 pop 当前路由。
  final VoidCallback? onClose;

  @override
  State<PresetGuideDialog> createState() => _PresetGuideDialogState();
}

class _PresetGuideDialogState extends State<PresetGuideDialog> {
  late PresetGuidePage _page = widget.initialPage;

  void _close() {
    final VoidCallback? onClose = widget.onClose;
    if (onClose != null) {
      onClose();
      return;
    }
    Navigator.of(context).maybePop();
  }

  @override
  Widget build(BuildContext context) {
    final DshPalette pal = widget.pal;
    return Dialog(
      // CSS:1-8：宽 min(640,100%)、高 min(600,100%)、padding 0、gap 0。
      backgroundColor: pal.bgLayer2,
      insetPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 24),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(DshRadius.xl),
      ),
      clipBehavior: Clip.antiAlias,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 640, maxHeight: 600),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            _header(pal),
            _tabs(pal),
            Flexible(child: _panel(pal)),
          ],
        ),
      ),
    );
  }

  /// 头：标题 20/28 600 + 关闭 32×32 + intro 14/22 secondary（CSS:17-50）。
  Widget _header(DshPalette pal) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(28, 24, 24, 20),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            children: <Widget>[
              Expanded(
                child: Text(
                  widget.guide.name,
                  style: TextStyle(
                    fontSize: 20,
                    height: 28 / 20,
                    fontWeight: FontWeight.w600,
                    color: pal.labelPrimary,
                  ),
                ),
              ),
              const SizedBox(width: 16),
              Pressable(
                enableHaptic: false,
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: _close,
                  child: Semantics(
                    button: true,
                    label: PresetGuideCopy.close,
                    child: SizedBox(
                      width: 32,
                      height: 32,
                      child: Center(
                        child: DshIcon(
                          path: DshIcons.close,
                          viewBox: DshIcons.closeVb,
                          size: 18,
                          color: pal.labelTertiary,
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Text(
            widget.guide.intro,
            style: TextStyle(
              fontSize: 14,
              height: 22 / 14,
              color: pal.labelSecondary,
            ),
          ),
        ],
      ),
    );
  }

  /// 段页签：margin 0 28 22（CSS:52-55）；两枚标签 10×4 内边距 + 选中底。
  Widget _tabs(DshPalette pal) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(28, 0, 28, 22),
      child: Semantics(
        label: PresetGuideCopy.guideSections,
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            _tab(pal, PresetGuidePage.explanation, PresetGuideCopy.modeExplanation),
            _tab(pal, PresetGuidePage.usage, PresetGuideCopy.howToUse),
          ],
        ),
      ),
    );
  }

  Widget _tab(DshPalette pal, PresetGuidePage page, String label) {
    final bool active = _page == page;
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: () => setState(() => _page = page),
      child: Container(
        margin: const EdgeInsets.only(right: 4),
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
        decoration: BoxDecoration(
          color: active ? pal.interactiveHover : Colors.transparent,
          borderRadius: BorderRadius.circular(DshRadius.sm),
        ),
        child: Text(
          label,
          style: TextStyle(
            fontSize: 13,
            height: 20 / 13,
            fontWeight: active ? FontWeight.w500 : FontWeight.w400,
            color: active ? pal.labelPrimary : pal.labelSecondary,
          ),
        ),
      ),
    );
  }

  Widget _panel(DshPalette pal) {
    final bool usage = _page == PresetGuidePage.usage;
    final List<GuideSection> sections = splitGuideSections(
      usage ? widget.guide.usage : widget.guide.explanation,
    );
    return SingleChildScrollView(
      // CSS:57-69：padding 0 24 24 28、正文 16px。
      padding: const EdgeInsets.fromLTRB(28, 0, 24, 24),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          for (var i = 0; i < sections.length; i++)
            _section(pal, sections[i], usage: usage, first: i == 0),
        ],
      ),
    );
  }

  Widget _section(DshPalette pal, GuideSection section, {required bool usage, required bool first}) {
    if (!usage) {
      // 「模式说明」：h3 16/24 600 margin 28 0 10；正文 16/1.625 primary。
      return Padding(
        padding: EdgeInsets.only(top: first ? 0 : 28),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            if (section.title.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(bottom: 10),
                child: Text(
                  section.title,
                  style: TextStyle(
                    fontSize: 16,
                    height: 24 / 16,
                    fontWeight: FontWeight.w600,
                    color: pal.labelPrimary,
                  ),
                ),
              ),
            _paragraphs(pal, section.body, usage: false),
          ],
        ),
      );
    }
    // 「如何使用」：段标题 + 「示例任务」Tag，正文 14/22 secondary（CSS:107-146）。
    return Padding(
      padding: EdgeInsets.only(top: first ? 0 : 28),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          if (section.title.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: Wrap(
                spacing: 10,
                runSpacing: 8,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: <Widget>[
                  Text(
                    section.title,
                    style: TextStyle(
                      fontSize: 16,
                      height: 24 / 16,
                      fontWeight: FontWeight.w600,
                      color: pal.labelPrimary,
                    ),
                  ),
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 1),
                    decoration: BoxDecoration(
                      color: pal.modulePlatform,
                      borderRadius: BorderRadius.circular(DshRadius.pill),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: <Widget>[
                        DshIcon(
                          path: DshIcons.think,
                          viewBox: DshIcons.thinkVb,
                          size: 12,
                          color: pal.labelSecondary,
                        ),
                        const SizedBox(width: 4),
                        Text(
                          PresetGuideCopy.guideExampleTask,
                          style: TextStyle(
                            fontSize: 11,
                            height: 17 / 11,
                            fontWeight: FontWeight.w500,
                            color: pal.labelSecondary,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          _paragraphs(pal, section.body, usage: true),
        ],
      ),
    );
  }

  /// Markdown 的最小子集：'> ' 引用块 → 底色块 + primary 16/26；其它块 → 段落。
  Widget _paragraphs(DshPalette pal, String body, {required bool usage}) {
    final List<String> blocks = body
        .split(RegExp(r'\n\n'))
        .map((String s) => s.trim())
        .where((String s) => s.isNotEmpty)
        .toList(growable: false);
    final double fontSize = usage ? 14 : 16;
    final double height = usage ? 22 / 14 : 1.625;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        for (final String block in blocks)
          Padding(
            padding: const EdgeInsets.only(bottom: 12),
            child: block.startsWith('> ')
                ? Container(
                    // CSS:94-105：blockquote r-lg、bg-module-platform、padding 12 16。
                    padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
                    decoration: BoxDecoration(
                      color: pal.modulePlatform,
                      borderRadius: BorderRadius.circular(DshRadius.lg),
                    ),
                    child: Text(
                      block.substring(2).trim(),
                      style: TextStyle(
                        fontSize: 16,
                        height: 26 / 16,
                        color: pal.labelPrimary,
                      ),
                    ),
                  )
                : Text(
                    block,
                    style: TextStyle(
                      fontSize: fontSize,
                      height: height,
                      color: usage ? pal.labelSecondary : pal.labelPrimary,
                    ),
                  ),
          ),
      ],
    );
  }
}