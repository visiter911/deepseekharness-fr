import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../dsh/client.dart';
import '../dsh/theme.dart';
import 'motion.dart';
import 'plugins_install_page.dart';

/// 插件（能力）清单页，对应原版 ui-plugin-manager 的「分组卡片」结构。
///
/// 原版：`packages/client/ui-plugin-manager/src/client/PluginManagerPage.tsx`
///   页头     L1737-1748（pageHead / pageTitle / pageIntro）
///   三组渲染 L1698-1717（renderGroup）
///   卡片头   L463-486（CardHead：图标 48 + 主列 + 尾部）
///   状态标签 L438-460（StatusTag）
/// 样式：PluginManagerPage.module.css
///   页头     L162-203（padding-top 28 / 20px 500 / 13px intro）
///   组       L285-303（组标题 14/22 500）
///   卡片     L386-450（card-head-inset 8 / icon 48 / gap 14 / title 14/20 500）
///
/// 数据来自一元 RPC plugin-inventory/list（args 是扁平空对象），返回
/// {managementAvailable, entries}；每行的开关走 plugin-manager/setEnabled
/// （args 是扁平的 {entryId, enabled}）。禁用后该插件名下所有 RPC 端点返回
/// gateway/unsupported，状态由内核持久化到 plugins.json。
class PluginsPage extends StatefulWidget {
  const PluginsPage({super.key, required this.client});

  final DshClient client;

  @override
  State<PluginsPage> createState() => _PluginsPageState();
}

/// 清单里的一行。
class _PluginEntry {
  const _PluginEntry({
    required this.entryId,
    required this.moduleName,
    required this.title,
    required this.description,
    required this.enabled,
    required this.fiberPhase,
    required this.diagnostic,
  });

  final String entryId;
  final String moduleName;
  final String title;
  final String description;
  final bool enabled;
  final String fiberPhase;
  final String diagnostic;

  _PluginEntry copyWith({bool? enabled}) => _PluginEntry(
    entryId: entryId,
    moduleName: moduleName,
    title: title,
    description: description,
    enabled: enabled ?? this.enabled,
    fiberPhase: fiberPhase,
    diagnostic: diagnostic,
  );

  factory _PluginEntry.fromJson(Map<String, dynamic> m) {
    final meta = m['meta'] is Map ? m['meta'] as Map : const {};
    final title = _localized(meta['title']);
    final description = _localized(meta['description']);
    final entryId = m['entryId'] as String? ?? '';
    return _PluginEntry(
      entryId: entryId,
      moduleName: m['moduleName'] as String? ?? '',
      // 没有标题就退回 entryId，避免行首空白（原版同样回退到技术名）。
      title: title.isNotEmpty ? title : entryId,
      description: description,
      enabled: m['enabled'] == true,
      fiberPhase: m['fiberPhase'] as String? ?? '',
      diagnostic: m['diagnostic'] as String? ?? '',
    );
  }
}

/// LocalizedText 可能是纯字符串，也可能是 {en, ...} 语言映射。
///
/// 原版按客户端 locale 决议；这里只有中文界面，取 zh -> zh-* -> en。
String _localized(Object? value) {
  if (value is String) return value;
  if (value is Map) {
    final zh = value['zh'] ?? value['zh-cn'] ?? value['zh-CN'];
    if (zh is String && zh.isNotEmpty) return zh;
    final en = value['en'];
    if (en is String) return en;
  }
  return '';
}

class _PluginsPageState extends State<PluginsPage> {
  bool _loading = true;
  String? _error;
  final List<_PluginEntry> _entries = [];

  /// 正在等待 setEnabled 回包的 entryId；这些行的开关临时禁用。
  final Set<String> _pending = <String>{};

  /// 分组顺序与原版一致：active -> pending -> failed（TSX L1698-1717）。
  static const _groupOrder = <String>['active', 'pending', 'failed'];
  static const _groupTitles = <String, String>{
    'active': '运行中',
    'pending': '待加载',
    'failed': '加载失败',
  };

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      // 先让内核重读 plugins.json：用户可能在外部改过开关/文案，
      // 或者由另一个客户端改过。这是「热更新」的拉取端。
      // 失败不阻塞列表（旧内核没这个端点）。
      try {
        await widget.client.rpc('plugin-manager/reload', <String, dynamic>{});
      } catch (_) {
        // 端点缺失时忽略。
      }
      // args 是扁平空对象，不再套一层 request。
      final v = await widget.client.rpc(
        'plugin-inventory/list',
        <String, dynamic>{},
      );
      final list = v['entries'] as List? ?? const [];
      final parsed = <_PluginEntry>[];
      for (final e in list) {
        if (e is! Map) continue;
        parsed.add(_PluginEntry.fromJson(Map<String, dynamic>.from(e)));
      }
      if (!mounted) return;
      setState(() {
        _entries
          ..clear()
          ..addAll(parsed);
        // 清单已重读，旧的在途请求不再对应任何行。
        _pending.clear();
        _loading = false;
        _error = null;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = e.toString();
      });
    }
  }

  /// 打开「安装插件」页；回来后重拉清单（装/删都可能发生）。
  Future<void> _openInstall() async {
    await Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        builder: (_) => PluginsInstallPage(client: widget.client),
      ),
    );
    if (!mounted) return;
    await _load();
  }

  /// 开关某一项能力：先乐观改本地状态，再发 RPC；失败回滚并提示。
  ///
  /// 在途期间该行进 _pending，开关的 onChanged 置 null（禁用），
  /// 避免用户在同一个往返里连点导致状态机错乱。
  Future<void> _toggle(_PluginEntry entry, bool next) async {
    final id = entry.entryId;
    if (id.isEmpty || _pending.contains(id)) return;
    final idx = _indexOf(id);
    if (idx < 0) return;
    final before = _entries[idx];

    // 乐观更新：不等往返，立刻反映到 UI。
    setState(() {
      _pending.add(id);
      _entries[idx] = before.copyWith(enabled: next);
    });

    try {
      final v = await widget.client.rpc('plugin-manager/setEnabled', {
        'entryId': id,
        'enabled': next,
      });
      if (!mounted) return;
      // 以服务端回包为准（它可能归一化成另一种布尔表达）。
      final confirmed = v['enabled'];
      setState(() {
        _pending.remove(id);
        final i = _indexOf(id);
        if (i >= 0) {
          _entries[i] = _entries[i].copyWith(
            enabled: confirmed is bool ? confirmed : next,
          );
        }
      });
    } catch (e) {
      if (!mounted) return;
      // 回滚到切换前的值。
      setState(() {
        _pending.remove(id);
        final i = _indexOf(id);
        if (i >= 0) _entries[i] = _entries[i].copyWith(enabled: before.enabled);
      });
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            '切换「${before.title}」失败: $e',
            maxLines: 3,
            overflow: TextOverflow.ellipsis,
          ),
        ),
      );
    }
  }

  int _indexOf(String entryId) =>
      _entries.indexWhere((e) => e.entryId == entryId);

  @override
  Widget build(BuildContext context) {
    final pal = DshPalette.of(context);
    return Scaffold(
      backgroundColor: pal.bgBase,
      body: SafeArea(
        child: RefreshIndicator(
          color: pal.businessPrimary,
          backgroundColor: pal.bgBase,
          onRefresh: _load,
          child: ListView(
            // 内容不足一屏时也要能下拉刷新。
            physics: const AlwaysScrollableScrollPhysics(),
            // 原版 .page padding: 0 20px 48px（CSS L28-36），顶部 28px 归页头。
            padding: const EdgeInsets.fromLTRB(20, 0, 20, 48),
            children: [
              _pageHead(pal),
              if (_loading)
                const _SkeletonList()
              else if (_error != null)
                _errorBlock(pal)
              else if (_entries.isEmpty)
                _emptyBlock(pal)
              else
                ..._groups(pal),
            ],
          ),
        ),
      ),
    );
  }

  // ---------------------------------------------------------------- 页头

  /// 页头：返回 28x28 + 标题 20/28 500 + 简介 13/20 + 刷新 28x28。
  ///
  /// 原版 .pageHead（CSS L162-172，padding-top: 28px）与 .pageTitle /
  /// .pageIntro（CSS L188-203）；刷新按钮在 .toolbar 里（TSX L1751-1757）。
  Widget _pageHead(DshPalette pal) {
    return Padding(
      // 原版 --plugin-page-top-inset: 28px，只有页头承担这个上内边距。
      padding: const EdgeInsets.only(top: 28, bottom: 8),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _iconButton(
            icon: Icons.arrow_back,
            color: pal.labelSecondary,
            tooltip: '返回',
            onTap: () => Navigator.of(context).maybePop(),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '插件',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  // 原版 .pageTitle：20/28 w500（CSS L188-193）。
                  style: TextStyle(
                    fontSize: 20,
                    height: 28 / 20,
                    fontWeight: FontWeight.w500,
                    color: pal.labelPrimary,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  '管理内核已装配的能力。',
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  // 原版 .pageIntro：13/20，label-secondary（CSS L195-203）。
                  style: TextStyle(
                    fontSize: 13,
                    height: 20 / 13,
                    color: pal.labelSecondary,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          _iconButton(
            icon: Icons.add,
            color: pal.labelSecondary,
            tooltip: '安装插件',
            onTap: () => unawaited(_openInstall()),
          ),
          const SizedBox(width: 4),
          _iconButton(
            icon: Icons.refresh,
            color: pal.labelSecondary,
            tooltip: '刷新',
            onTap: _loading ? null : () => unawaited(_load()),
          ),
        ],
      ),
    );
  }

  /// 28x28 的裸图标按钮（原版 .moreBack：width 28px，label-secondary）。
  Widget _iconButton({
    required IconData icon,
    required Color color,
    required String tooltip,
    required VoidCallback? onTap,
  }) {
    return Tooltip(
      message: tooltip,
      child: Pressable(
        enableHaptic: false,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: onTap,
          child: SizedBox(
            width: 28,
            height: 28,
            child: Center(child: Icon(icon, size: 18, color: color)),
          ),
        ),
      ),
    );
  }

  // ---------------------------------------------------------------- 分组

  /// 三组卡片；空组不渲染（原版 renderGroup 的 if (cards.length === 0) return null，TSX L1701-1717）。
  List<Widget> _groups(DshPalette pal) {
    // 按 fiberPhase 分组；未知 phase 归到 active 组，避免整条被吞掉。
    final groups = <String, List<_PluginEntry>>{};
    for (final e in _entries) {
      final key = _groupOrder.contains(e.fiberPhase) ? e.fiberPhase : 'active';
      groups.putIfAbsent(key, () => []).add(e);
    }
    final out = <Widget>[];
    for (final g in _groupOrder) {
      final rows = groups[g];
      if (rows == null || rows.isEmpty) continue;
      out.add(_groupHeader(pal, _groupTitles[g] ?? g));
      for (final e in rows) {
        out.add(_card(pal, e));
      }
    }
    return out;
  }

  /// 组标题：14/22 w500 label-primary，margin 24px 0 8px（CSS L285-303）。
  Widget _groupHeader(DshPalette pal, String title) {
    return Padding(
      padding: const EdgeInsets.only(top: 24, bottom: 8),
      child: Text(
        title,
        style: TextStyle(
          fontSize: 14,
          height: 22 / 14,
          fontWeight: FontWeight.w500,
          color: pal.labelPrimary,
        ),
      ),
    );
  }

  // ---------------------------------------------------------------- 卡片

  /// 卡片：48x48 图标框 + 14 gap + 主列 + 8 gap + 开关。
  ///
  /// 原版 .cardHead：padding 8px、gap 14px；.cardIcon 48x48 圆角 16、
  /// 0.5px border-l3；.card 自身圆角 --dsw-radius-xl(20)（CSS L386-450）。
  /// 无实画边框，用 spreadRadius 的 BoxShadow 画 1px 的 hairline。
  Widget _card(DshPalette pal, _PluginEntry e) {
    final pending = _pending.contains(e.entryId);
    final failed = e.fiberPhase == 'failed';
    // failed 的行没有端点可开关（原版按 not-running / problem 禁用）。
    final canToggle = e.entryId.isNotEmpty && !failed;
    return Padding(
      padding: const EdgeInsets.only(bottom: 2),
      child: Container(
        padding: const EdgeInsets.all(8),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(DshRadius.xl),
          boxShadow: [
            BoxShadow(color: pal.borderL3, spreadRadius: 0.5),
          ],
        ),
        child: Row(
          children: [
            _iconTile(pal, e.entryId),
            const SizedBox(width: 14),
            Expanded(child: _cardMain(pal, e)),
            const SizedBox(width: 8),
            // TODO(原版对齐): 项目里还没有 lib/ui/dsh_switch.dart，先用 Material
            // Switch 占位；色值仍取 pal.businessPrimary（原版 Switch 的品牌蓝）。
            Switch(
              value: e.enabled,
              activeThumbColor: pal.businessPrimary,
              materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
              onChanged: (pending || !canToggle)
                  ? null
                  : (value) => unawaited(_toggle(e, value)),
            ),
          ],
        ),
      ),
    );
  }

  /// 48x48 图标框：圆角 16、0.5 border-l3、20px 图标。
  ///
  /// 原版 .cardIcon（CSS L405-416）。图标按 entryId 映射，
  /// 对应原版各条目自己的 artwork。
  Widget _iconTile(DshPalette pal, String entryId) {
    return Container(
      width: 48,
      height: 48,
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(DshRadius.lg),
        border: Border.all(color: pal.borderL3, width: 0.5),
      ),
      child: Center(
        child: Icon(_iconFor(entryId), size: 20, color: pal.labelSecondary),
      ),
    );
  }

  /// 主列：标题行（标题 + 状态标签）+ 描述 + 包名。
  ///
  /// 原版 .cardMain gap 4px / .titleRow gap 8px / .cardDesc 13-18（CSS L427-450、L504-512）。
  Widget _cardMain(DshPalette pal, _PluginEntry e) {
    final tag = _statusTag(pal, e.fiberPhase);
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Flexible(
              child: Text(
                e.title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                // 原版 .cardTitle：14/20 w500（CSS L443-450）。
                style: TextStyle(
                  fontSize: 14,
                  height: 20 / 14,
                  fontWeight: FontWeight.w500,
                  color: pal.labelPrimary,
                ),
              ),
            ),
            if (tag != null) ...[const SizedBox(width: 8), tag],
          ],
        ),
        if (e.description.isNotEmpty) ...[
          const SizedBox(height: 2),
          Text(
            e.description,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            // 原版 .cardDesc：13/18 label-tertiary（CSS L504-512）。
            style: TextStyle(
              fontSize: 13,
              height: 18 / 13,
              color: pal.labelTertiary,
            ),
          ),
        ],
        const SizedBox(height: 2),
        Text(
          e.moduleName,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          // 包名：11/16 等宽，原版技术名那一档（标题回退时同源）。
          style: TextStyle(
            fontFamily: DshFonts.code,
            fontSize: 11,
            height: 16 / 11,
            color: pal.labelCaption,
          ),
        ),
      ],
    );
  }

  /// 状态标签：只有 pending / failed 显示（原版 STATUS_TAG_KEYS，TSX L438-460）。
  ///
  /// 11/17 w500、padding 1 8、圆角 999。
  Widget? _statusTag(DshPalette pal, String phase) {
    final String text;
    final Color tone;
    switch (phase) {
      case 'pending':
        text = '待加载';
        tone = DshColors.warn;
      case 'failed':
        text = '失败';
        tone = DshColors.error;
      default:
        // active 不显示标签（原版 running / disabled 都没有 tag）。
        return null;
    }
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 1),
      decoration: BoxDecoration(
        color: tone.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(DshRadius.pill),
      ),
      child: Text(
        text,
        style: TextStyle(
          fontSize: 11,
          height: 17 / 11,
          fontWeight: FontWeight.w500,
          color: tone,
        ),
      ),
    );
  }

  /// entryId -> 图标。前缀命中即返回，其余回落 extension。
  IconData _iconFor(String entryId) {
    final id = entryId.toLowerCase();
    if (id.contains('remote-events') || id.contains('remote_events')) {
      return Icons.bolt;
    }
    if (id.contains('session')) return Icons.chat_bubble_outline;
    if (id.contains('workspace')) return Icons.folder;
    if (id.contains('settings')) return Icons.settings;
    if (id.contains('schedule')) return Icons.schedule;
    if (id.contains('directory')) return Icons.folder_open;
    if (id.contains('plugin')) return Icons.extension;
    return Icons.extension;
  }

  // ---------------------------------------------------------------- 空 / 错

  /// 空态：13/20 label-tertiary（原版空列表提示同为居中一行）。
  Widget _emptyBlock(DshPalette pal) {
    return Padding(
      padding: const EdgeInsets.only(top: 40),
      child: Center(
        child: Text(
          '还没有可用能力',
          style: TextStyle(
            fontSize: 13,
            height: 20 / 13,
            color: pal.labelTertiary,
          ),
        ),
      ),
    );
  }

  /// 错误态：居中错误文本（DshColors.error）+ 重试 outline 按钮。
  Widget _errorBlock(DshPalette pal) {
    return Padding(
      padding: const EdgeInsets.only(top: 40),
      child: Column(
        children: [
          Text(
            '读取插件清单失败',
            textAlign: TextAlign.center,
            style: TextStyle(
              fontSize: 13,
              height: 20 / 13,
              fontWeight: FontWeight.w500,
              color: DshColors.error,
            ),
          ),
          const SizedBox(height: 6),
          Text(
            _error ?? '',
            textAlign: TextAlign.center,
            maxLines: 4,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 11,
              height: 16 / 11,
              color: DshColors.error,
            ),
          ),
          const SizedBox(height: 12),
          OutlinedButton(
            onPressed: _load,
            style: OutlinedButton.styleFrom(
              foregroundColor: pal.labelPrimary,
              side: BorderSide(color: pal.borderL3, width: 0.5),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(DshRadius.pill),
              ),
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
              minimumSize: Size.zero,
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            ),
            child: const Text('重试', style: TextStyle(fontSize: 13)),
          ),
        ],
      ),
    );
  }
}

/// 加载骨架：4 张卡（48x48 方块 + 两条横条），1.5s 呼吸透明度动画。
///
/// 原版 ListSkeleton 是 4 张卡（TSX L489-519），色值取
/// --dsw-alias-bg-skeleton，亮色即 rgba(0,0,0,0.04)。
class _SkeletonList extends StatefulWidget {
  const _SkeletonList();

  @override
  State<_SkeletonList> createState() => _SkeletonListState();
}

class _SkeletonListState extends State<_SkeletonList>
    with SingleTickerProviderStateMixin {
  late final AnimationController _c = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1500),
  );

  @override
  void initState() {
    super.initState();
    _c.repeat(reverse: true);
  }

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final reduce = reduceMotionOf(context);
    final children = <Widget>[
      for (var i = 0; i < 4; i++) _skeletonCard(),
    ];
    if (reduce) {
      // 减少动效时只保留静态骨架，不停调度帧。
      return Column(children: children);
    }
    return FadeTransition(
      // 呼吸区间 0.45 -> 1.0；曲线取原版 skeleton 的 cubic-bezier 近似。
      opacity: Tween<double>(begin: 0.45, end: 1).animate(
        CurvedAnimation(parent: _c, curve: Curves.easeInOut),
      ),
      child: Column(children: children),
    );
  }

  /// 骨架卡沿用真卡片的几何，只把内容换成灰块。
  Widget _skeletonCard() {
    const fill = Color(0x0A000000);
    return Container(
      margin: const EdgeInsets.only(bottom: 2),
      padding: const EdgeInsets.all(8),
      child: Row(
        children: [
          Container(
            width: 48,
            height: 48,
            decoration: BoxDecoration(
              color: fill,
              borderRadius: BorderRadius.circular(DshRadius.lg),
            ),
          ),
          const SizedBox(width: 14),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Container(
                  height: 14,
                  width: 120,
                  decoration: BoxDecoration(
                    color: fill,
                    borderRadius: BorderRadius.circular(DshRadius.xs),
                  ),
                ),
                const SizedBox(height: 8),
                Container(
                  height: 10,
                  width: 200,
                  decoration: BoxDecoration(
                    color: fill,
                    borderRadius: BorderRadius.circular(DshRadius.xs),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
