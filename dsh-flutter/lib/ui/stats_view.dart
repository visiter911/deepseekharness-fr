/// 会话视图「统计」：逐轮 / 逐步表格。
///
/// 原版：`client-ui-stats/src/client/StatsView.tsx` + `StatsTable.tsx`
/// （会话视图 slot 注册在 `index.ts` 的 `conversation.views`，标签 `view.stats`=「统计」）。
/// 列定义（`locales.ts` 的 zh 键）：轮次 / 步骤、触发、执行内容、上下文、输出、
/// 缓存命中、首 token、模型用时、输出速度、工具用时、总用时。
///
/// 交互（`StatsTable.tsx`）：点轮次行展开 / 折叠它的每一步；「展开全部」/
/// 「折叠全部」一次作用于全表；轮次行显示该轮合计，逐步行缩进显示。
/// 数据来自 [StatsFolder] 对会话事件的现折，没有服务端投影。
library;

import 'package:material_ui/material_ui.dart';

import '../dsh/stats_aggregate.dart';
import '../dsh/stats_fold.dart';
import '../dsh/stats_format.dart';
import '../dsh/stats_locale.dart';
import '../dsh/theme.dart';

/// 一列的宽度权重与对齐。
class _Col {
  const _Col(this.key, this.flex, {this.numeric = false, this.width});
  final String key;
  final int flex;
  final bool numeric;
  final double? width;
}

/// 表格列（顺序同原版：scope / prompt / did / context / output / cache / ttft / model / tps / tool / time）。
const List<_Col> _cols = <_Col>[
  _Col('column.scope', 3, width: 112),
  _Col('column.prompt', 4),
  _Col('column.did', 4),
  _Col('column.context', 2, numeric: true, width: 72),
  _Col('column.output', 2, numeric: true, width: 64),
  _Col('column.cache', 2, numeric: true, width: 64),
  _Col('column.ttft', 2, numeric: true, width: 76),
  _Col('column.model', 2, numeric: true, width: 76),
  _Col('column.tps', 2, numeric: true, width: 84),
  _Col('column.tool', 2, numeric: true, width: 76),
  _Col('column.time', 2, numeric: true, width: 96),
];

/// 「统计」会话视图。
class StatsView extends StatefulWidget {
  const StatsView({
    super.key,
    required this.turns,
    required this.pal,
    this.showTotals = true,
  });

  /// 已折叠的轮（[StatsFolder.turns] 的结果）。
  final List<StatsTurn> turns;

  final DshPalette pal;

  /// 是否画合计行（原版 `table.showTotals` 开关，默认开）。
  final bool showTotals;

  @override
  State<StatsView> createState() => _StatsViewState();
}

class _StatsViewState extends State<StatsView> {
  /// 展开的轮号集合（原版按轮号记住展开态）。
  final Set<int> _expanded = <int>{};

  @override
  Widget build(BuildContext context) {
    final DshPalette pal = widget.pal;
    final List<StatsTurnTotals> rows = <StatsTurnTotals>[
      for (final StatsTurn t in widget.turns) aggregateTurn(t),
    ];
    final StatsTotals totals = aggregateTotals(rows);
    return ColoredBox(
      color: pal.bgBase,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          _toolbar(pal, rows),
          Expanded(
            child: rows.isEmpty
                ? Center(
                    child: Padding(
                      padding: const EdgeInsets.all(24),
                      child: Text(
                        statsText('empty'),
                        style: TextStyle(
                          fontSize: 13,
                          height: 20 / 13,
                          color: pal.labelTertiary,
                        ),
                      ),
                    ),
                  )
                : SingleChildScrollView(
                    scrollDirection: Axis.vertical,
                    primary: false,
                    child: SingleChildScrollView(
                      scrollDirection: Axis.horizontal,
                      primary: false,
                      // 横滚容器给的是无界宽度：表格必须自带最小宽度，
                      // 否则 Row 里的 Expanded 收到 Infinity 约束而报错。
                      child: SizedBox(
                        width: _tableWidth(context),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          mainAxisSize: MainAxisSize.min,
                          children: <Widget>[
                            _headerRow(pal),
                            for (final StatsTurnTotals t in rows) ...<Widget>[
                              _turnRow(pal, t),
                              if (_expanded.contains(t.turn))
                                for (final StatsStep s in t.steps) _stepRow(pal, s),
                            ],
                            if (widget.showTotals && rows.isNotEmpty)
                              _totalsRow(pal, totals),
                          ],
                        ),
                      ),
                    ),
                  ),
          ),
        ],
      ),
    );
  }

  /// 表格最小宽度：固定列之和 + 弹性列的最小展开量，且不小于可视宽度。
  double _tableWidth(BuildContext context) {
    double fixed = 32; // 左右 16 的内边距
    int flex = 0;
    for (final _Col c in _cols) {
      final double? w = c.width;
      if (w == null) {
        flex += c.flex;
      } else {
        fixed += w;
      }
    }
    final double viewport = MediaQuery.sizeOf(context).width;
    final double fit = viewport > fixed ? viewport : fixed;
    // 弹性列至少 180px，保证「触发 / 执行内容」不挤成竖排。
    final double needed = fixed + flex * 180;
    return needed > fit ? needed : fit;
  }

  /// 工具条：轮 / 步摘要 + 展开全部 / 折叠全部。
  Widget _toolbar(DshPalette pal, List<StatsTurnTotals> rows) {
    final int steps = rows.fold<int>(0, (int a, StatsTurnTotals t) => a + t.steps.length);
    final bool allOpen = rows.isNotEmpty && _expanded.length == rows.length;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 10, 16, 8),
      child: Row(
        children: <Widget>[
          Text(
            statsTextWith('summary', <String, Object?>{
              'turns': rows.length,
              'steps': steps,
            }),
            style: TextStyle(
              fontSize: 12,
              height: 18 / 12,
              color: pal.labelSecondary,
            ),
          ),
          const Spacer(),
          if (rows.isNotEmpty)
            _textButton(
              pal,
              allOpen
                  ? statsText('collapse.all')
                  : statsText('expand.all'),
              () {
                setState(() {
                  if (allOpen) {
                    _expanded.clear();
                  } else {
                    _expanded
                      ..clear()
                      ..addAll(rows.map((StatsTurnTotals t) => t.turn));
                  }
                });
              },
            ),
        ],
      ),
    );
  }
  /// 表头：列名 + 悬浮说明（原版 th 的 title）。
  Widget _headerRow(DshPalette pal) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 6),
      child: Row(
        children: <Widget>[
          for (final _Col c in _cols)
            _cell(
              pal,
              c,
              Text(
                statsText(c.key),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                textAlign: c.numeric ? TextAlign.right : TextAlign.left,
                style: TextStyle(
                  fontSize: 11,
                  height: 16 / 11,
                  fontWeight: FontWeight.w500,
                  color: pal.labelTertiary,
                ),
              ),
            ),
        ],
      ),
    );
  }

  /// 一个固定宽度的单元格（numeric 列右对齐）。
  Widget _cell(DshPalette pal, _Col c, Widget child) {
    final Widget inner = Padding(
      padding: const EdgeInsets.symmetric(horizontal: 4),
      child: child,
    );
    final double? w = c.width;
    return w == null ? Expanded(flex: c.flex, child: inner) : SizedBox(width: w, child: inner);
  }

  /// 轮次行：可点，展开 / 折叠该轮的每一步。
  Widget _turnRow(DshPalette pal, StatsTurnTotals t) {
    final bool open = _expanded.contains(t.turn);
    final String did = _didText(t.steps);
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: () => setState(() {
        if (open) {
          _expanded.remove(t.turn);
        } else {
          _expanded.add(t.turn);
        }
      }),
      child: Tooltip(
        message: statsText('turn.toggle.title'),
        child: Container(
          decoration: BoxDecoration(
            border: Border(bottom: BorderSide(color: pal.borderL2, width: 0.5)),
          ),
          padding: const EdgeInsets.fromLTRB(16, 7, 16, 7),
          child: Row(
            children: <Widget>[
              _cell(
                pal,
                _cols[0],
                Row(
                  children: <Widget>[
                    Icon(
                      open ? Icons.expand_less : Icons.expand_more,
                      size: 14,
                      color: pal.labelTertiary,
                    ),
                    const SizedBox(width: 2),
                    Flexible(
                      child: Text(
                        statsTextWith('turn.label', <String, Object?>{'turn': t.turn}),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 12,
                          height: 18 / 12,
                          fontWeight: FontWeight.w500,
                          color: pal.labelPrimary,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              _cell(pal, _cols[1], _mil(t.prompt, t.promptSource, pal)),
              _cell(pal, _cols[2], _mil(did, null, pal)),
              _num(pal, _cols[3], statsFormatTokensShort(t.context)),
              _num(pal, _cols[4], statsFormatTokensShort(t.output)),
              _num(pal, _cols[5], statsFormatPercent(t.cacheHit)),
              _num(pal, _cols[6], statsFormatMs(t.ttftMs)),
              _num(pal, _cols[7], statsFormatMs(t.modelMs)),
              _num(pal, _cols[8], statsFormatTps(t.tps)),
              _num(pal, _cols[9], statsFormatMs(t.toolMs)),
              _num(pal, _cols[10], statsFormatMs(t.wallMs)),
            ],
          ),
        ),
      ),
    );
  }

  /// 逐步行（缩进、次要色）。
  Widget _stepRow(DshPalette pal, StatsStep s) {
    return Container(
      color: pal.bgLayer2,
      padding: const EdgeInsets.fromLTRB(16, 5, 16, 5),
      child: Row(
        children: <Widget>[
          _cell(
            pal,
            _cols[0],
            Padding(
              padding: const EdgeInsets.only(left: 16),
              child: Text(
                statsTextWith('step.label', <String, Object?>{'step': s.step + 1}),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 12,
                  height: 18 / 12,
                  color: pal.labelSecondary,
                ),
              ),
            ),
          ),
          _cell(pal, _cols[1], _mil(statsFormatStepClock(s.startTime), null, pal)),
          _cell(pal, _cols[2], _mil(_didText(<StatsStep>[s]), null, pal)),
          _num(pal, _cols[3], statsFormatTokensShort(s.context)),
          _num(pal, _cols[4], statsFormatTokensShort(s.output)),
          _num(pal, _cols[5], statsFormatPercent(s.cacheHit)),
          _num(pal, _cols[6], statsFormatMs(s.ttftMs)),
          _num(pal, _cols[7], statsFormatMs(s.modelMs)),
          _num(pal, _cols[8], statsFormatTps(s.tps)),
          _num(pal, _cols[9], statsFormatMs(s.toolMs)),
          _num(pal, _cols[10], statsFormatMs(s.wallMs)),
        ],
      ),
    );
  }

  /// 合计行（原版「合计始终为累计值」）。
  Widget _totalsRow(DshPalette pal, StatsTotals t) {
    return Container(
      decoration: BoxDecoration(
        border: Border(top: BorderSide(color: pal.borderL3, width: 0.5)),
      ),
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
      child: Row(
        children: <Widget>[
          _cell(
            pal,
            _cols[0],
            Text(
              statsText('totals.full'),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 12,
                height: 18 / 12,
                fontWeight: FontWeight.w500,
                color: pal.labelPrimary,
              ),
            ),
          ),
          _cell(pal, _cols[1], const SizedBox.shrink()),
          _cell(pal, _cols[2], _mil(statsTextWith('summary', <String, Object?>{
            'turns': t.turns,
            'steps': t.steps,
          }), null, pal)),
          _num(pal, _cols[3], statsFormatTokensShort(t.context)),
          _num(pal, _cols[4], statsFormatTokensShort(t.output)),
          _num(pal, _cols[5], statsFormatPercent(t.cacheHit)),
          _num(pal, _cols[6], statsFormatMs(t.ttftMs)),
          _num(pal, _cols[7], statsFormatMs(t.modelMs)),
          _num(pal, _cols[8], statsFormatTps(t.tps)),
          _num(pal, _cols[9], statsFormatMs(t.toolMs)),
          _num(pal, _cols[10], statsFormatMs(t.wallMs)),
        ],
      ),
    );
  }

  /// 数值格：未记录画「—」（原版 DASH 语义）。
  Widget _num(DshPalette pal, _Col c, String text) {
    final bool unrecorded = text == kStatsDash;
    return _cell(
      pal,
      c,
      Text(
        text,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        textAlign: TextAlign.right,
        style: TextStyle(
          fontSize: 12,
          height: 18 / 12,
          color: unrecorded ? pal.labelTertiary : pal.labelPrimary,
        ),
      ),
    );
  }

  /// 文本格（触发 / 执行内容），带悬浮全文。
  Widget _mil(String? text, String? source, DshPalette pal) {
    final String shown = (text == null || text.isEmpty) ? kStatsDash : text;
    final Widget label = Text(
      shown,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: TextStyle(
        fontSize: 12,
        height: 18 / 12,
        color: shown == kStatsDash ? pal.labelTertiary : pal.labelPrimary,
      ),
    );
    return Tooltip(message: shown, waitDuration: const Duration(milliseconds: 600), child: label);
  }

  /// 「执行内容」：有工具调用列工具与次数，否则显回答摘要（原版 did.answer / did.more）。
  String _didText(List<StatsStep> steps) {
    final Map<String, int> counts = <String, int>{};
    String answer = '';
    for (final StatsStep s in steps) {
      for (final ({String name, int count}) t in s.tools) {
        counts[t.name] = (counts[t.name] ?? 0) + t.count;
      }
      if (s.answer.trim().isNotEmpty) answer = s.answer;
    }
    // 原版：没有工具调用的步显示回答正文的摘要（did.answer 前缀 + 首行）。
    if (counts.isEmpty) {
      if (answer.trim().isEmpty) return kStatsDash;
      return '<answer> · <line>'
          .replaceFirst('<answer>', statsText('did.answer'))
          .replaceFirst('<line>', _firstLine(answer));
    }
    final List<MapEntry<String, int>> sorted = counts.entries.toList()
      ..sort((MapEntry<String, int> a, MapEntry<String, int> b) => b.value - a.value);
    final int shown = sorted.length > 3 ? 3 : sorted.length;
    final String head = sorted
        .take(shown)
        .map((MapEntry<String, int> e) => '<name> ×<count>'
            .replaceFirst('<name>', e.key)
            .replaceFirst('<count>', '${e.value}'))
        .join('、');
    final int rest = sorted.length - shown;
    if (rest <= 0) return head;
    final String more = statsTextWith('did.more', <String, Object?>{'count': rest});
    return '<head> · <more>'
        .replaceFirst('<head>', head)
        .replaceFirst('<more>', more);
  }

  static String _firstLine(String text) {
    final int i = text.indexOf('\n');
    return i < 0 ? text.trim() : text.substring(0, i).trim();
  }

  Widget _textButton(DshPalette pal, String label, VoidCallback onTap) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
        child: Text(
          label,
          style: TextStyle(
            fontSize: 12,
            height: 18 / 12,
            color: pal.businessPrimary,
          ),
        ),
      ),
    );
  }
}