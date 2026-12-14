/// 插件推荐卡片（原版 enable_official_plugin 卡片的正文）。
///
/// 原版依据（路径相对 node_modules/@deepseek-ai/）：
/// - 正文组件与状态推导：dsh-client-ui-plugin-recommendations/src/client/Card.tsx
///   （:44-60 阶段/原因表，:69-158 渲染与动作）
/// - 尺寸：同包 src/client/Card.module.css（逐条标在下方各处）
/// - 卡片外框：dsh-client-ui-action-cards/src/client/Card.module.css:1（见 ActionCardFrame）
/// - 文案：同包 src/client/locales.ts:2-28 的 zh 字典，逐字照抄
/// - 数据形状：dsh-plugin-recommendations/src/types.ts:6-29
///   （PluginDetails / PluginPhase / PluginData / RecommendationDetails）
///
/// 数据来源与宿主能力：本机内核（dsh-core-cpp）没有 actionCards 服务，
/// 也没有 pluginRecommendations.describe 远程方法（在 dsh-core-cpp/src 里
/// grep actionCards / pluginRecommendations 均 0 命中）。按 F14 口径，
/// 这里只做可注入接口：describe / act / openDetails 由调用方传，
/// 本文件不发网络请求、不编远端 URL、不读插件目录。
library;

import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../dsh/theme.dart';

// ---------------------------------------------------------------------------
// 文案（原版 locales.ts:2-28 的 zh 字典，逐字照抄）
// ---------------------------------------------------------------------------

/// 卡片中文文案，键与顺序同原版 zh 字典（locales.ts:3-27）。
const Map<String, String> kPluginRecommendationZh = <String, String>{
  'heading': '推荐插件',
  'official': '官方',
  'detailsFor': '查看详情：{title}',
  'version-error': '插件与当前 DSH 版本不兼容，请更新 DSH 后重试。',
  'management-error': '无法启用插件，请打开详情检查错误后重试。',
  'enable': '启用',
  'dismiss': '暂不需要',
  'working': '正在处理…',
  'scope': '启用后可在所有会话中使用',
  'enabled': '已启用',
  'already-enabled': '已在插件页开启，可查看详情了解运行状态',
  'dismissed': '已忽略',
  'replaced': '已替换',
  'restart-required': '已保存，重启 DSH 后生效',
  'failed': '启用失败。可重试或在插件页检查。',
  'retry': '重试启用',
  'unconfirmed': '无法确认插件是否已启用，可重试确认。',
  'lookup-failed': '无法读取插件信息，请重试。',
  'retryLookup': '重试',
  'unavailable': '这个插件当前无法启用，请在插件页检查。',
  'unknown': '找不到这条推荐，请重新打开会话。',
  'access-denied': '没有修改此配置的权限。',
  'not-live-root': '请在原会话中操作这条推荐。',
  'closing': '服务正在重载，请稍后重试。',
  'transport': '无法确认操作结果，请刷新后重试。',
};

/// 取文案。原版 zh 是键齐全的 `Record<RecommendationKey, string>`；
/// 这里缺键回落到键名，便于把「字典漏了词条」暴露出来而不是渲染空白。
String pluginRecommendationText(String key) =>
    kPluginRecommendationZh[key] ?? key;

/// detailsFor 的插值（原版 t('detailsFor', { title })，Card.tsx:132）。
String pluginDetailsForText(String title) =>
    pluginRecommendationText('detailsFor').replaceAll('{title}', title);

// ---------------------------------------------------------------------------
// 原版常量表
// ---------------------------------------------------------------------------

/// 仍提供「启用」「暂不需要」的阶段；其它已记录阶段都算已定局（Card.tsx:45）。
const List<String> kPluginOpenPhases = <String>['failed', 'unconfirmed'];

/// 自带文案的拒绝原因；其余原因一律读作 unavailable（Card.tsx:47）。
const List<String> kPluginReasonKeys = <String>[
  'unknown',
  'unavailable',
  'access-denied',
  'not-live-root',
  'closing',
];

/// 拒绝原因归一化（Card.tsx:49-51）。
String pluginReasonKeyOf(String reason) =>
    kPluginReasonKeys.contains(reason) ? reason : 'unavailable';

/// 已记录阶段对应的状态文案；restart-required 细化了 enabled（Card.tsx:53-60）。
String? pluginStatusKeyOf(String phase, PluginCardDecision? data) {
  switch (phase) {
    case 'dismissed':
      return 'dismissed';
    case 'replaced':
      return 'replaced';
    case 'already-enabled':
      return 'already-enabled';
    case 'failed':
      return 'failed';
    case 'unconfirmed':
      return 'unconfirmed';
    case 'enabled':
      return data?.application == 'restart-required'
          ? 'restart-required'
          : 'enabled';
    default:
      return null;
  }
}

// ---------------------------------------------------------------------------
// 数据形状（原版 plugin-recommendations/src/types.ts 与 Card.tsx 的 zod schema）
// ---------------------------------------------------------------------------

/// 卡片提议：标题、call id、模型写下的 details 原文。
@immutable
class PluginCardProposal {
  const PluginCardProposal({
    required this.title,
    required this.callId,
    this.details,
  });

  /// 原版 proposal.title（宿主写下的标题；目录文案到时会被替换）。
  final String title;

  /// 原版 proposal.callId（propose_action 调用 id）。
  final String callId;

  /// 原版 proposal.details，按 detailsSchema（Card.tsx:39）解析出包名。
  final Object? details;
}

/// detailsSchema = z.object({ name: z.string() }) 的解析结果（Card.tsx:39）。
///
/// 解析失败（不是对象、或 name 不是字符串）时返回 null —— 原版此时只渲染
/// 摘要行（Card.tsx:99），不渲染任何卡片正文。
String? pluginPackageNameOf(Object? details) {
  if (details is! Map) return null;
  final Object? name = details['name'];
  return name is String ? name : null;
}

/// 卡片已记录的决定（原版 actionCards 的 decision；取 Card.tsx 读到的字段）。
@immutable
class PluginCardDecision {
  const PluginCardDecision({
    required this.phase,
    this.application,
    this.errorCode,
  });

  /// 阶段：原版 PluginPhase + 共享的 dismissed/replaced（types.ts:16）。
  final String phase;

  /// restart-required：保存的选择要等 DSH 重启后生效（types.ts:21）。
  final String? application;

  /// 插件管理器错误码；incompatible-version 有独立文案（Card.tsx:113）。
  final String? errorCode;

  /// dataSchema（Card.tsx:41）：只接受 application: restart-required 与字符串
  /// errorCode，其它一律丢弃。
  static PluginCardDecision? fromWire(Object? raw) {
    if (raw is! Map) return null;
    final Object? phase = raw['phase'];
    if (phase is! String || phase.isEmpty) return null;
    final Object? data = raw['data'];
    Object? application;
    Object? errorCode;
    if (data is Map) {
      application = data['application'];
      errorCode = data['errorCode'];
    }
    return PluginCardDecision(
      phase: phase,
      application: application == 'restart-required'
          ? 'restart-required'
          : null,
      errorCode: errorCode is String ? errorCode : null,
    );
  }
}

/// 目录文案的两种状态（types.ts:27-29 的 RecommendationDetails）。
enum PluginCatalogStatus {
  /// status: available
  available,

  /// status: refused
  refused,
}

/// 宿主给回的目录文案（title/description/enabled 或拒绝原因）。
@immutable
class PluginCatalogDetails {
  const PluginCatalogDetails.available({
    required this.title,
    required this.description,
    required this.enabled,
  }) : status = PluginCatalogStatus.available,
       reason = '';

  const PluginCatalogDetails.refused(this.reason)
    : status = PluginCatalogStatus.refused,
      title = '',
      description = '',
      enabled = false;

  final PluginCatalogStatus status;

  /// 目录里的插件标题（原版 LocalizedText；本地化在调用方完成，
  /// 见报告「接线需求」）。
  final String title;

  /// 目录里的插件描述。
  final String description;

  /// 该插件此刻是否已被选中（决定 already-enabled 与是否还能点启用）。
  final bool enabled;

  /// 拒绝原因（unknown / unavailable / not-live-root / closing）。
  final String reason;

  /// 从宿主 describe 的返回值解析；形状不符返回 null（当作缺字段）。
  static PluginCatalogDetails? fromWire(Object? raw) {
    if (raw is! Map) return null;
    final Object? status = raw['status'];
    if (status == 'available') {
      final Object? title = raw['title'];
      final Object? description = raw['description'];
      return PluginCatalogDetails.available(
        title: title is String ? title : '',
        description: description is String ? description : '',
        enabled: raw['enabled'] == true,
      );
    }
    if (status == 'refused') {
      final Object? reason = raw['reason'];
      return PluginCatalogDetails.refused(
        reason is String ? reason : 'unavailable',
      );
    }
    return null;
  }
}

/// 用户动作的结论（原版 ActionCardResult 里卡片读到的三种 status）。
enum PluginActStatus {
  /// 已落库（含 enabled / dismissed / failed 等具体阶段）。
  settled,

  /// 宿主拒绝执行。
  refused,

  /// 结果无法确认。
  unconfirmed,
}

/// 一次动作的结论。
@immutable
class PluginActResult {
  const PluginActResult(this.status, {this.reason = ''});

  final PluginActStatus status;

  /// 拒绝/待确认的原因（refused 时是原因码，unconfirmed 时通常是 closing）。
  final String reason;
}

/// 卡片自己的目录查询状态（原版 lookup: RecommendationDetails | null | undefined）。
enum PluginLookupPhase {
  /// 查询在途（原版 lookup === undefined）。
  loading,

  /// 回包丢失（原版 lookup === null）。
  lost,

  /// 拿到结果（available 或 refused）。
  known,
}

@immutable
class PluginLookupState {
  const PluginLookupState.loading()
    : phase = PluginLookupPhase.loading,
      details = null;

  const PluginLookupState.lost()
    : phase = PluginLookupPhase.lost,
      details = null;

  const PluginLookupState.known(PluginCatalogDetails this.details)
    : phase = PluginLookupPhase.known;

  final PluginLookupPhase phase;

  /// known 时的结果，其余为 null。
  final PluginCatalogDetails? details;
}

/// 插件级目录文案缓存（原版 `catalog: SnapshotStore<Record<string, CatalogDetails>>`，
/// mount.ts:36）。按插件名缓存整个插件生命期内的文案，让同一插件的后续卡片
/// 立刻有文案（Card.tsx:100-101）。
class PluginCatalogCache extends ChangeNotifier {
  final Map<String, PluginCatalogDetails> _entries =
      <String, PluginCatalogDetails>{};

  /// 读某个插件已缓存的文案；没有则 null。
  PluginCatalogDetails? operator [](String name) => _entries[name];

  /// 记下宿主给回的目录文案。
  void put(String name, PluginCatalogDetails details) {
    _entries[name] = details;
    notifyListeners();
  }
}

/// 卡片用到的宿主能力（原版 PluginCardServices，Card.tsx:18-32）。
///
/// 全部由调用方注入：本机内核没有 actionCards / pluginRecommendations 服务，
/// 这里不发网络请求、不编远端 URL。
abstract interface class PluginCardServices {
  /// 读某个卡片的插件目录文案；返回 null 表示回包丢失（原版 undefined）。
  Future<PluginCatalogDetails?> describe(String sessionId, String callId);

  /// 发送一次用户动作。verb 为 enable 或 dismiss（Card.tsx:37）。
  Future<PluginActResult?> act(String verb);

  /// 打开插件详情页（原版 openDetails -> pluginNavigation.openBundle）。
  void openDetails(String packageName);
}

// ---------------------------------------------------------------------------
// 状态推导（纯函数，便于逐阶段测试）
// ---------------------------------------------------------------------------

/// 一张卡片此刻该画什么（原版 Card.tsx:100-117 逐行推导的结果）。
@immutable
class PluginCardView {
  const PluginCardView({
    required this.title,
    required this.loading,
    required this.offered,
    required this.enable,
    required this.settled,
    this.available,
    this.statusKey,
    this.failureKey,
    this.lookupProblemKey,
  });

  /// 详情里显示的标题：拿到目录文案就用目录标题，否则用提议标题。
  final String title;

  /// 目录文案仍在路上：显示骨架占位，动作禁用。
  final bool loading;

  /// 还提供「启用 / 暂不需要」。
  final bool offered;

  /// 还提供「启用」按钮（已可用或仍在加载）。
  final bool enable;

  /// 已有定局阶段（不再提供动作）。
  final bool settled;

  /// 可用的目录文案；null 表示还没有或已拒绝。
  final PluginCatalogDetails? available;

  /// 状态行文案键（enabled / restart-required / dismissed ...）。
  final String? statusKey;

  /// 失败行文案键（version-error / management-error）。
  final String? failureKey;

  /// 目录读取问题文案键（lookup-failed 或某个拒绝原因）。
  final String? lookupProblemKey;
}

/// 依据原版 Card.tsx:100-117 推导卡片显示状态。
PluginCardView resolvePluginCardView({
  required PluginCardProposal proposal,
  required PluginCardDecision? decision,
  required PluginLookupState lookup,
  required PluginCatalogDetails? cached,
}) {
  // 原版：current = lookup === null || current?.status === 'refused'
  //   ? lookup : cached ?? lookup（Card.tsx:101）。
  // 即回包丢失或拒绝时以本次回包为准；拿到可用文案时优先用缓存。
  final bool loading = lookup.phase == PluginLookupPhase.loading;
  final bool lost = lookup.phase == PluginLookupPhase.lost;
  PluginCatalogDetails? current;
  if (lookup.phase == PluginLookupPhase.known) {
    final PluginCatalogDetails own = lookup.details!;
    current = own.status == PluginCatalogStatus.refused ? own : (cached ?? own);
  }
  final PluginCatalogDetails? available =
      current != null && current.status == PluginCatalogStatus.available
      ? current
      : null;
  final String? phase = decision?.phase;
  final bool settled = phase != null && !kPluginOpenPhases.contains(phase);
  final String? statusKey;
  if (phase == null) {
    statusKey = available != null && available.enabled
        ? 'already-enabled'
        : null;
  } else {
    statusKey = pluginStatusKeyOf(phase, decision);
  }
  // 已定局的卡片保留它记录的结果；之后目录变化不再重新开放或改标签
  // （Card.tsx:108）。
  final bool offered = !settled && available?.enabled != true;
  final bool enable = offered && (available != null || loading);
  final String? lookupProblemKey;
  if (settled || loading || available != null) {
    lookupProblemKey = null;
  } else if (lost) {
    lookupProblemKey = 'lookup-failed';
  } else {
    lookupProblemKey = pluginReasonKeyOf(current?.reason ?? 'unavailable');
  }
  // 失败原因：只有 failed 阶段且记录了错误码才显示（Card.tsx:113）。
  final String? failureKey;
  if (phase == 'failed' && decision?.errorCode != null) {
    failureKey = decision!.errorCode == 'incompatible-version'
        ? 'version-error'
        : 'management-error';
  } else {
    failureKey = null;
  }
  return PluginCardView(
    title: available == null ? proposal.title : available.title,
    loading: loading,
    offered: offered,
    enable: enable,
    settled: settled,
    available: available,
    statusKey: statusKey,
    failureKey: failureKey,
    lookupProblemKey: lookupProblemKey,
  );
}

// ---------------------------------------------------------------------------
// 卡片本体
// ---------------------------------------------------------------------------

/// DshPalette 未收录、但卡片用得到的少数 dsw token。
/// 值抄自 packages/client/ui-theme/src/styles/design-platform.css。
class DshCardTokens {
  DshCardTokens._();

  /// --dsw-alias-bg-layer-1：亮 nb00（:181），暗 nb875（:333）。
  static Color layer1(DshPalette pal) =>
      pal.dark ? DshColors.nb875 : DshColors.nb00;

  /// --dsw-alias-bg-skeleton：亮 rgba(0,0,0,0.04)（:192），
  /// 暗 rgba(255,255,255,0.08)（:344）。
  static Color skeleton(DshPalette pal) =>
      pal.dark ? const Color(0x14FFFFFF) : const Color(0x0A000000);

  /// --dsw-alias-label-primary-foreground：亮 nb00（:257），暗 nb1000（:409）。
  static Color primaryForeground(DshPalette pal) =>
      pal.dark ? DshColors.nb1000 : DshColors.nb00;

  /// --dsw-alias-interactive-bg-active：亮 rgba(38,49,72,0.1)（:238），
  /// 暗 rgba(255,255,255,0.14)（:390）。
  static Color interactiveActive(DshPalette pal) =>
      pal.dark ? const Color(0x24FFFFFF) : const Color(0x1A263148);

  /// --dsw-alias-button-primary-hover：亮 nb750（:216），暗 nb100（:368）。
  static Color primaryHover(DshPalette pal) =>
      pal.dark ? DshColors.nb100 : const Color(0xFF43454A);
}

/// 按钮视觉族（原版 ButtonVariant，ui-primitives/Button.tsx:9）。
enum RecButtonVariant { ghost, primary, outline }

/// 原版 Button 的 size=sm 档：28 高、圆角 8、12/18、左右 10
/// （ui-primitives/Button.module.css:28-34）；md 档 36 高、圆角 12、14/22、
/// 左右 14（:23-25 与 :2-16）。卡片里原版只用到 sm。
class RecButton extends StatefulWidget {
  const RecButton({
    super.key,
    required this.pal,
    required this.label,
    this.onPressed,
    this.variant = RecButtonVariant.ghost,
    this.trailing,
    this.gap = 4,
    this.padding = const EdgeInsets.symmetric(horizontal: 10),
    this.interactive = true,
  });

  final DshPalette pal;
  final String label;

  /// 为空即禁用（原版 :disabled，Button.module.css:18-21 整体 0.4 透明）。
  final VoidCallback? onPressed;
  final RecButtonVariant variant;

  /// 标签后的附加内容（地点选择器的 chevron）。
  final Widget? trailing;

  /// label 与 trailing 的间距（原版 .button{gap:4px}，地点选择器覆盖成 8）。
  final double gap;
  final EdgeInsets padding;

  /// 是否自己处理点击。
  ///
  /// 菜单触发器这类由外层 GestureDetector 掌握命中的位置，按钮只当纯外观用
  /// （`interactive: false`）：否则内层按钮的 opaque GestureDetector 会先赢得
  /// 手势竞争，外层再也收不到这一下。
  final bool interactive;

  @override
  State<RecButton> createState() => _RecButtonState();
}

class _RecButtonState extends State<RecButton> {
  bool _pressed = false;

  Color? _background() {
    final DshPalette pal = widget.pal;
    switch (widget.variant) {
      case RecButtonVariant.primary:
        return _pressed ? DshCardTokens.primaryHover(pal) : pal.labelPrimary;
      case RecButtonVariant.ghost:
      case RecButtonVariant.outline:
        // .ghost:active -> interactive-bg-active（Button.module.css:51-53）。
        return _pressed ? DshCardTokens.interactiveActive(pal) : null;
    }
  }

  Color _foreground() {
    final DshPalette pal = widget.pal;
    return widget.variant == RecButtonVariant.primary
        ? DshCardTokens.primaryForeground(pal)
        : pal.labelPrimary;
  }

  @override
  Widget build(BuildContext context) {
    final DshPalette pal = widget.pal;
    final bool enabled = widget.onPressed != null;
    final Widget visual = Container(
      height: 28,
      padding: widget.padding,
      decoration: BoxDecoration(
        color: _background(),
        borderRadius: BorderRadius.circular(DshRadius.sm),
        // .outline{border:.5px solid transparent;
        //  box-shadow: inset 0 0 0 .5px border-l3}（Button.module.css:56-60）。
        border: widget.variant == RecButtonVariant.outline
            ? Border.all(color: pal.borderL3, width: 0.5)
            : null,
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        mainAxisAlignment: MainAxisAlignment.center,
        children: <Widget>[
          Text(
            widget.label,
            maxLines: 1,
            softWrap: false,
            style: TextStyle(
              fontSize: 12,
              height: 18 / 12,
              color: _foreground(),
            ),
          ),
          if (widget.trailing != null) ...<Widget>[
            SizedBox(width: widget.gap),
            widget.trailing!,
          ],
        ],
      ),
    );
    final Widget body = Opacity(opacity: enabled ? 1 : 0.4, child: visual);
    if (!widget.interactive) return body;
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTapDown: enabled ? (_) => setState(() => _pressed = true) : null,
      onTapUp: enabled ? (_) => setState(() => _pressed = false) : null,
      onTapCancel: enabled ? () => setState(() => _pressed = false) : null,
      onTap: widget.onPressed,
      child: body,
    );
  }
}

/// 卡片外框：ui-action-cards/Card.module.css:1 的 .card。
///
/// .card{margin:16px 0;border:.5px solid border-l2;border-radius:lg;
///  overflow:hidden;background:bg-layer-1}。
/// 若通用卡片外框（F10 的 action_cards.dart）先落地，此处可换成共用外框，
/// 正文与状态推导不变（见报告「接线需求」）。
class ActionCardFrame extends StatelessWidget {
  const ActionCardFrame({super.key, required this.pal, required this.children});

  final DshPalette pal;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    return Container(
      margin: const EdgeInsets.symmetric(vertical: 16),
      decoration: BoxDecoration(
        color: DshCardTokens.layer1(pal),
        borderRadius: BorderRadius.circular(DshRadius.lg),
        border: Border.all(color: pal.borderL2, width: 0.5),
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: children,
      ),
    );
  }
}

/// 插件推荐卡片：外框 + 头部 + 正文。
///
/// 头部尺寸 .header（plugin-recommendations/Card.module.css:1）：
/// `display:flex; justify-content:space-between; gap:12px; padding:10px 20px;
///  background:bg-module-platform; font-size:12px; line-height:1.5;
///  color:label-secondary`。
class PluginRecommendationCard extends StatefulWidget {
  const PluginRecommendationCard({
    super.key,
    required this.pal,
    required this.sessionId,
    required this.proposal,
    required this.services,
    required this.cache,
    required this.summary,
    this.decision,
    this.text = pluginRecommendationText,
  });

  final DshPalette pal;

  /// 当前展示的会话（原版 sessionId，Card.tsx:70）。
  final String sessionId;
  final PluginCardProposal proposal;
  final PluginCardServices services;
  final PluginCatalogCache cache;

  /// 外框给的摘要（标题 + 折叠后的 brief，见 ui-action-cards Card.tsx:105-108）。
  final Widget summary;
  final PluginCardDecision? decision;

  /// 取词函数（原版 t 座位）；测试可换成记录器。
  final String Function(String) text;

  @override
  State<PluginRecommendationCard> createState() =>
      _PluginRecommendationCardState();
}

/// 卡片状态机：目录查询、动作在途、错误提示（原版 Card.tsx:80-127）。
class _PluginRecommendationCardState extends State<PluginRecommendationCard> {
  PluginLookupState _lookup = const PluginLookupState.loading();

  /// 在途动作（enable / dismiss）；null 表示空闲。
  String? _pending;

  /// 动作失败或结果不确定时的文案键。
  String? _error;

  /// 目录查询的代号：只有最后一次查询的回包算数。
  int _attempt = 0;

  String? get _name => pluginPackageNameOf(widget.proposal.details);

  @override
  void initState() {
    super.initState();
    widget.cache.addListener(_onCatalog);
    unawaited(_describe());
  }

  @override
  void didUpdateWidget(PluginRecommendationCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.cache != widget.cache) {
      oldWidget.cache.removeListener(_onCatalog);
      widget.cache.addListener(_onCatalog);
    }
    // 原版 effect 的依赖里含 phase：阶段一变就重读一次目录（Card.tsx:86-98）。
    final bool callChanged =
        oldWidget.proposal.callId != widget.proposal.callId;
    final bool phaseChanged =
        oldWidget.decision?.phase != widget.decision?.phase;
    if (callChanged) {
      _lookup = const PluginLookupState.loading();
      _error = null;
      _pending = null;
    }
    if (callChanged || phaseChanged) unawaited(_describe());
  }

  @override
  void dispose() {
    widget.cache.removeListener(_onCatalog);
    super.dispose();
  }

  void _onCatalog() {
    if (mounted) setState(() {});
  }

  /// 读一次目录文案（原版 describe(...).then(...)，Card.tsx:88-97）。
  Future<void> _describe() async {
    final String? name = _name;
    if (name == null) return;
    final int attempt = ++_attempt;
    try {
      final PluginCatalogDetails? value = await widget.services.describe(
        widget.sessionId,
        widget.proposal.callId,
      );
      if (!mounted || attempt != _attempt) return;
      if (value != null && value.status == PluginCatalogStatus.available) {
        widget.cache.put(name, value);
      }
      setState(() {
        _lookup = value == null
            ? const PluginLookupState.lost()
            : PluginLookupState.known(value);
      });
    } catch (_) {
      // 读失败等同于回包丢失（Card.tsx:95 的 rejection 分支）。
      if (!mounted || attempt != _attempt) return;
      setState(() => _lookup = const PluginLookupState.lost());
    }
  }

  /// 发一次动作（原版 run，Card.tsx:115-126）。
  Future<void> _run(String verb) async {
    setState(() {
      _pending = verb;
      _error = null;
    });
    try {
      final PluginActResult? result = await widget.services.act(verb);
      if (!mounted) return;
      if (result == null) {
        setState(() => _error = 'transport');
      } else if (result.status != PluginActStatus.settled) {
        setState(() => _error = pluginReasonKeyOf(result.reason));
      }
    } catch (_) {
      // 链路断开不证明操作已失败；重放靠宿主给的持久决定补齐
      // （Card.tsx:123-125）。
      if (mounted) setState(() => _error = 'transport');
    } finally {
      if (mounted) setState(() => _pending = null);
    }
  }

  void _retryLookup() {
    setState(() {
      _lookup = const PluginLookupState.loading();
      _attempt++;
    });
    unawaited(_describe());
  }

  @override
  Widget build(BuildContext context) {
    final DshPalette pal = widget.pal;
    final String? name = _name;
    if (name == null) {
      // 包名解析失败：只画摘要（Card.tsx:99 的
      // `<div className={css.body}>{summary}</div>`，.body padding 20）。
      return ActionCardFrame(
        pal: pal,
        children: <Widget>[
          Padding(padding: const EdgeInsets.all(20), child: widget.summary),
        ],
      );
    }
    final PluginCardView view = resolvePluginCardView(
      proposal: widget.proposal,
      decision: widget.decision,
      lookup: _lookup,
      cached: widget.cache[name],
    );
    final bool busy = _pending != null;
    return ActionCardFrame(
      pal: pal,
      children: <Widget>[
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 10),
          color: pal.modulePlatform,
          child: Row(
            children: <Widget>[
              Expanded(
                child: Text(
                  widget.text('heading'),
                  style: TextStyle(
                    fontSize: 12,
                    height: 18 / 12,
                    color: pal.labelSecondary,
                  ),
                ),
              ),
              const SizedBox(width: 12),
              Text(
                widget.text('official'),
                style: TextStyle(
                  fontSize: 12,
                  height: 18 / 12,
                  color: pal.labelSecondary,
                ),
              ),
            ],
          ),
        ),
        Padding(
          // .body{padding:20px}（plugin-recommendations/Card.module.css:3）。
          padding: const EdgeInsets.all(20),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              _PluginDetailsArea(
                pal: pal,
                title: view.title,
                loading: view.loading,
                description: view.available?.description,
                semanticsLabel: pluginDetailsForText(view.title),
                onTap: () => widget.services.openDetails(name),
              ),
              if (view.statusKey != null)
                _CardStatusLine(pal: pal, text: widget.text(view.statusKey!)),
              if (view.failureKey != null)
                _CardStatusLine(pal: pal, text: widget.text(view.failureKey!)),
              if (view.lookupProblemKey != null)
                _CardStatusLine(
                  pal: pal,
                  text: widget.text(view.lookupProblemKey!),
                ),
              if (view.offered && _error != null)
                _CardStatusLine(pal: pal, text: widget.text(_error!)),
              if (view.offered)
                _PluginCardFooter(
                  pal: pal,
                  scope: widget.text('scope'),
                  actions: <Widget>[
                    if (view.lookupProblemKey != null)
                      RecButton(
                        pal: pal,
                        label: widget.text('retryLookup'),
                        onPressed: busy ? null : _retryLookup,
                      ),
                    RecButton(
                      pal: pal,
                      label: widget.text(
                        _pending == 'dismiss' ? 'working' : 'dismiss',
                      ),
                      onPressed: busy || view.loading
                          ? null
                          : () => unawaited(_run('dismiss')),
                    ),
                    if (view.enable)
                      RecButton(
                        pal: pal,
                        variant: RecButtonVariant.primary,
                        label: widget.text(
                          _pending == 'enable'
                              ? 'working'
                              : widget.decision == null
                              ? 'enable'
                              : 'retry',
                        ),
                        onPressed: busy || view.loading
                            ? null
                            : () => unawaited(_run('enable')),
                      ),
                  ],
                ),
            ],
          ),
        ),
      ],
    );
  }
}

/// 详情区：整块可点，打开插件详情（Card.tsx:131-137）。
///
/// .details{display:block; width:calc(100% + 16px); margin:-8px; padding:8px;
///  border-radius:sm}（plugin-recommendations/Card.module.css:4）。
/// 负 margin 在 Flutter 里表达不了，这里改成「左右各缩 12 + 内部 padding 8」，
/// 文字仍落在正文 20 的位置，悬浮底色铺到距卡片边 12（与原版 20-8 同一处）。
class _PluginDetailsArea extends StatefulWidget {
  const _PluginDetailsArea({
    required this.pal,
    required this.title,
    required this.loading,
    required this.description,
    required this.semanticsLabel,
    required this.onTap,
  });

  final DshPalette pal;
  final String title;
  final bool loading;

  /// 目录描述；null 表示还没拿到（显示骨架占位）。
  final String? description;
  final String semanticsLabel;
  final VoidCallback onTap;

  @override
  State<_PluginDetailsArea> createState() => _PluginDetailsAreaState();
}

class _PluginDetailsAreaState extends State<_PluginDetailsArea> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final DshPalette pal = widget.pal;
    // 加载中或已拿到文案都画描述槽；只有拿到 refused 时才整块省掉
    // （Card.tsx:134 的 `(loading || available !== undefined)`）。
    final bool hasDescription = widget.loading || widget.description != null;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12),
      child: MouseRegion(
        onEnter: (_) => setState(() => _hover = true),
        onExit: (_) => setState(() => _hover = false),
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: widget.onTap,
          child: Semantics(
            button: true,
            label: widget.semanticsLabel,
            child: Container(
              padding: const EdgeInsets.all(8),
              decoration: BoxDecoration(
                color: _hover ? pal.interactiveHover : null,
                borderRadius: BorderRadius.circular(DshRadius.sm),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[
                  Text(
                    widget.title,
                    style: TextStyle(
                      // .title{font-size:16px;font-weight:500;
                      //  line-height:1.5}（Card.module.css:7）。
                      fontSize: 16,
                      height: 24 / 16,
                      fontWeight: FontWeight.w500,
                      color: pal.labelPrimary,
                    ),
                  ),
                  if (hasDescription)
                    Padding(
                      padding: const EdgeInsets.only(top: 8),
                      child: widget.description == null
                          ? _CardSkeletonLine(pal: pal)
                          : Text(
                              widget.description!,
                              style: TextStyle(
                                // .description{margin:8px 0 0;font-size:13px;
                                //  line-height:1.7;color:label-secondary}（:8）。
                                fontSize: 13,
                                height: 22.1 / 13,
                                color: pal.labelSecondary,
                              ),
                            ),
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 骨架占位：width:50%、height:0.8em、border-radius:xs、background:bg-skeleton
/// （plugin-recommendations/Card.module.css:9；0.8em 相对描述行的 13px = 10.4）。
class _CardSkeletonLine extends StatelessWidget {
  const _CardSkeletonLine({required this.pal});

  final DshPalette pal;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (BuildContext context, BoxConstraints constraints) {
        return Container(
          width: constraints.maxWidth * 0.5,
          height: 10.4,
          decoration: BoxDecoration(
            color: DshCardTokens.skeleton(pal),
            borderRadius: BorderRadius.circular(DshRadius.xs),
          ),
        );
      },
    );
  }
}

/// 状态行：.status{margin:16px 0 0; padding-top:12px;
/// border-top:.5px solid border-l1; font-size:12px; line-height:1.6;
/// color:label-secondary}（plugin-recommendations/Card.module.css:13）。
class _CardStatusLine extends StatelessWidget {
  const _CardStatusLine({required this.pal, required this.text});

  final DshPalette pal;
  final String text;

  @override
  Widget build(BuildContext context) {
    return Container(
      margin: const EdgeInsets.only(top: 16),
      padding: const EdgeInsets.only(top: 12),
      decoration: BoxDecoration(
        border: Border(top: BorderSide(color: pal.borderL1, width: 0.5)),
      ),
      child: Text(
        text,
        style: TextStyle(
          fontSize: 12,
          height: 19.2 / 12,
          color: pal.labelSecondary,
        ),
      ),
    );
  }
}

/// 底部：范围说明 + 动作组。
///
/// .footer{display:flex;align-items:center;justify-content:space-between;
///  gap:12px;margin-top:16px;padding-top:16px;border-top:.5px solid border-l1;
///  flex-wrap:wrap}；.scope{font-size:12px;line-height:1.5}；
///  .actions{display:flex;gap:8px;margin-left:auto}
/// （plugin-recommendations/Card.module.css:10-12）。
class _PluginCardFooter extends StatelessWidget {
  const _PluginCardFooter({
    required this.pal,
    required this.scope,
    required this.actions,
  });

  final DshPalette pal;
  final String scope;
  final List<Widget> actions;

  @override
  Widget build(BuildContext context) {
    // 原版 flex-wrap：一行放得下就两端对齐，放不下把动作组换到下一行并靠右
    // （.actions margin-left:auto）。Scope 用 Expanded 吃掉剩余宽度，
    // 长度不够时 Wrap 自然换行，动作组落到下一行右端。
    return Container(
      margin: const EdgeInsets.only(top: 16),
      padding: const EdgeInsets.only(top: 16),
      decoration: BoxDecoration(
        border: Border(top: BorderSide(color: pal.borderL1, width: 0.5)),
      ),
      child: Wrap(
        spacing: 12,
        runSpacing: 8,
        alignment: WrapAlignment.spaceBetween,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: <Widget>[
          Text(
            scope,
            style: TextStyle(
              fontSize: 12,
              height: 18 / 12,
              color: pal.labelSecondary,
            ),
          ),
          Row(
            mainAxisSize: MainAxisSize.min,
            mainAxisAlignment: MainAxisAlignment.end,
            spacing: 8,
            children: actions,
          ),
        ],
      ),
    );
  }
}
