/// 统计视图的中文文案 —— 逐字取自 rc2 `client-ui-stats/src/client/locales.ts`
/// 的 `zh` 字典（:7 起）。只搬本视图真正用到的键，键名与原版一致。
library;

/// 原版键 → 中文值（`locales.ts` 的 zh 块）。
const Map<String, String> kStatsZh = <String, String>{
  'view.stats': '统计',
  'column.scope': '轮次 / 步骤',
  'column.prompt': '触发',
  'trigger.agent-message': '智能体消息',
  'trigger.team-message': '团队消息',
  'trigger.schedule': '定时触发',
  'trigger.webhook': 'Webhook',
  'trigger.tool-jobs': '后台任务',
  'trigger.cordis-host-runner': '插件触发',
  'trigger.subagent-settled': '子代理完成',
  'trigger.goal': '目标轮次',
  'trigger.context': '上下文唤醒',
  'trigger.other': '自动触发',
  'column.did': '执行内容',
  'column.context': '上下文',
  'column.output': '输出',
  'column.cache': '缓存命中',
  'column.ttft': '首 token',
  'column.model': '模型用时',
  'column.tps': '输出速度',
  'column.tool': '工具用时',
  'column.time': '总用时',
  'turn.label': '第 {turn} 轮',
  'step.label': '第 {step} 步',
  'state.running': '进行中',
  'state.aborted': '未完成',
  'unknown': '未记录',
  'empty': '当前窗口里还没有可以测量的步骤。',
  'summary': '{turns} 轮 · {steps} 步',
  'table.showTotals': '显示合计行',
  'totals.full': '全量合计',
  'expand.all': '展开全部',
  'collapse.all': '折叠全部',
  'turn.toggle.title': '展开或折叠这一轮的每一步',
  'did.answer': '回答',
  'did.working': '生成中',
  'did.aborted': '中断',
  'did.more': '其他 {count} 项',
  'did.rest': '还有 {count} 次调用',
  'did.retry': '重试 {count} 次',
  'did.output': '→ {chars} 字符',
  'tool.failed': '失败 {count}',
  'detail.show': '详情',
  'detail.hide': '收起',
  'detail.calls': '{count} 次工具调用',
};

/// 取文案（原版 `t(key)`；未收录的键回落到键名，便于暴露缺口）。
String statsText(String key) => kStatsZh[key] ?? key;

/// 带占位符的文案（原版 `t(key, {name})` 的 `{name}` 替换）。
String statsTextWith(String key, Map<String, Object?> values) {
  var text = statsText(key);
  for (final MapEntry<String, Object?> e in values.entries) {
    final String placeholder = '{${e.key}}';
    text = text.replaceAll(placeholder, e.value == null ? '' : e.value.toString());
  }
  return text;
}