/// 技能引用与展示，逐项对齐原版 `deepseek-ai/dsh-client-ui-skill`。
///
/// 原版这个包做四件事（`src/client/index.ts:1-34` 的模块注释）：
///   1. 注册 `/` 触发器下的 `skill` 候选源（`trigger: '/', name: 'skill', order: 2`，
///      见 index.ts:167-170），候选来自 `skills/list` Remote；
///   2. 已发出的用户文本里，只把**已确认**的 `/<名字>` 画成引用 chip
///      （`user-text-rules.ts:17-36` + `SkillReference.tsx:21-27`）；
///   3. `skill` 工具调用的专属工具行（`SkillRow.tsx` + `SkillRow.module.css`）；
///   4. `skill` 命名字典（`locales.ts:7-16`）。
///
/// 本机内核的现状决定哪些分支真的会走到（详见交付报告「阻塞」一节）：
///   * 内核 `src/core/endpoints.cc` 的端点表里没有 `skills/*`；
///   * `src/pluginhost/shims/ctx-compat.js:1692-1699` 把 `ctx.skills` 退化成
///     「只登记」的空门面（`makeRegistry`，`__dshCompatStub: true`，没有
///     `list` / `get` / `snapshot`）；
///   * `src/core/engine.cc` 的工具声明表里没有 `skill` 工具（`dsh-tool-skill`
///     未装载），所以 `skill` 工具行不会被真实事件触达。
/// 因此这里照原版「没有数据时」的分支渲染：
///   * 候选源拿不到目录 → 候选为空 → 菜单里**整组不画**
///     （`MenuView.tsx:137-139`：`ready && items.length === 0 ? null`）；
///   * `skillNames` 为空 → 文本规则直接放弃匹配
///     （`user-text-rules.ts:26-28`）→ 草稿里的 `/名字` 保持纯文本，不画 chip。
/// 工具行与 chip、菜单行本身不依赖任何宿主能力（只吃已经在手的 durable
/// 调用/结果切片与已确认名单），所以照原版完整实现并逐项测试。
library;

import 'dart:async';
import 'dart:convert';

import 'package:material_ui/material_ui.dart';

import '../dsh/icons.dart';
import '../dsh/theme.dart';
import 'chat_metrics.dart';
import 'motion.dart';

// ---------------------------------------------------------------------------
// 字典：原版 `src/client/locales.ts`（NS = 'skill'）
// ---------------------------------------------------------------------------

/// `skill` 命名空间的文案。
///
/// 原版 `ctx.locale.bind(NS)` 的查表链对**未知 key 原样返回 key**
/// （`MenuView.tsx:141-146` 的注释记着同一行为），[SkillLocale.t] 照抄该语义。
///
/// 只移植 zh 字典：原版另有 en/ja/es/fr/de/ru/pt 七份（locales.ts:22-103），
/// 本客户端是简体中文单语界面，与仓库其余文案同口径。
class SkillLocale {
  SkillLocale._();

  /// 命名空间（`locales.ts:4`）。
  static const String ns = 'skill';

  /// 简体中文字典，逐条照抄 `locales.ts:7-16`（key 集是原版的事实源）。
  static const Map<String, String> zh = <String, String>{
    'row.title': '加载技能',
    'row.running': '正在加载 skill',
    'row.preparing': '准备加载技能',
    'row.failed': 'skill 加载失败',
    'row.stopped': 'skill 加载已中止',
    'row.instructions': '说明',
    'row.inspect': '查看',
    'menu.userOnly': '仅用户',
  };

  /// 查一条文案；未知 key 原样返回（与原版查表链一致）。
  static String t(String key) => zh[key] ?? key;
}

// ---------------------------------------------------------------------------
// 语义色：原版 CSS 变量在本仓库的落点
// ---------------------------------------------------------------------------

/// `SkillRow.module.css` 用到、但 [DshPalette] 没有一一暴露的语义色。
///
/// 全部照抄 `packages/client/ui-theme/src/styles/design-platform.css` 的绑定，
/// 不做「看着差不多」的替代 —— 尤其是错误/警告/闪光三档，仓库里既有的
/// `DshColors.error`（#D93036）与 `DshColors.warn`（#C77700）都**不是**
/// 原版这一组别名指向的值。
class SkillTokens {
  SkillTokens._();

  /// `--dsw-alias-markdown-code-block`：亮 nb50 / 暗 nb900
  /// （design-platform.css:267 / :419）——说明卡片底色。
  static Color codeBlock(DshPalette pal) =>
      pal.dark ? DshColors.nb900 : DshColors.nb50;

  /// `--dsw-alias-markdown-code-block-banner`：亮 nb50 / 暗 nb850
  /// （design-platform.css:266 / :418）——卡片标题条底色。
  static Color codeBlockBanner(DshPalette pal) =>
      pal.dark ? DshColors.nb850 : DshColors.nb50;

  /// `--dsw-alias-state-error-primary`：亮 red-600 rgb(236,19,19) /
  /// 暗 red-400 rgb(242,90,90)（design-platform.css:288 / :440，
  /// 静态值见 :83 与 :165 附近）。
  static Color stateErrorPrimary(DshPalette pal) =>
      pal.dark ? const Color(0xFFF25A5A) : const Color(0xFFEC1313);

  /// `--dsw-alias-state-warn-label`：amber-600 rgb(221,134,41)，亮暗同值
  /// （design-platform.css:294 / :446，静态值见 :8 与 :94）。
  static const Color stateWarnLabel = Color(0xFFDD8629);

  /// `--dsw-alias-label-shimmer`：亮 `neutral-1000 30%` /
  /// 暗 `neutral-00 45%`（design-platform.css:261 / :413；
  /// neutral-1000 = rgb(0,0,0)、neutral-00 = rgb(255,255,255)，见 :40-41）。
  static Color labelShimmer(DshPalette pal) =>
      pal.dark ? const Color(0x73FFFFFF) : const Color(0x4D000000);
}

// ---------------------------------------------------------------------------
// 目录数据：原版 `skills/list` 的结果形状
// ---------------------------------------------------------------------------

/// 一条技能目录项。
///
/// 字段逐条对照 `skills/list` 的结果 schema（`dsh-api-remotes/lib/client.js`
/// 里那个 `skills_list_result` schema）：path? / name / description /
/// whenToUse? / modelInvocable。
@immutable
class SkillEntry {
  const SkillEntry({
    required this.name,
    required this.description,
    this.path,
    this.whenToUse,
    this.modelInvocable = true,
  });

  /// 绝对 SKILL.md 路径；虚拟技能没有（原版 path?）。
  final String? path;

  /// kebab-case 标识，/name 引用的就是它。
  final String name;

  /// 一行路由说明（菜单右侧）。
  final String description;

  /// 额外路由指引（原版 whenToUse?）；本实现不渲染它。
  final String? whenToUse;

  /// 是否同时广告给模型。false 时菜单描述带「仅用户」前缀（index.ts:181-184）。
  final bool modelInvocable;

  factory SkillEntry.fromJson(Map<String, dynamic> json) => SkillEntry(
        path: json['path'] is String ? json['path'] as String : null,
        name: json['name'] as String? ?? '',
        description: json['description'] as String? ?? '',
        whenToUse:
            json['whenToUse'] is String ? json['whenToUse'] as String : null,
        modelInvocable: json['modelInvocable'] != false,
      );
}

/// 解 `skills/list` 的返回体（{skills: [...]}）。
///
/// 形状不认识时返回空表 —— 原版 fetchCatalog 在 !result.ok 时直接抛错、
/// 由候选源静默丢弃该组（index.ts:129-133 + README「调用失败时会被记录并
/// 静默丢弃该菜单组」），空表在这里等价于同一条分支。
List<SkillEntry> decodeSkillsList(Object? result) {
  if (result is! Map) return const <SkillEntry>[];
  final raw = result['skills'];
  if (raw is! List) return const <SkillEntry>[];
  final out = <SkillEntry>[];
  for (final item in raw) {
    if (item is! Map) continue;
    final entry = SkillEntry.fromJson(Map<String, dynamic>.from(item));
    // 空名条目永远不可能被 / 引用（斜杠后无字），也没有可显示的 chip 文案。
    if (entry.name.isEmpty) continue;
    out.add(entry);
  }
  return out;
}

// ---------------------------------------------------------------------------
// 目录缓存：原版 fetches Map（index.ts:96-161）
// ---------------------------------------------------------------------------

/// 一次目录拉取的取消把手（原版 AbortController）。
class SkillCatalogAbort {
  bool _aborted = false;
  final List<void Function()> _listeners = <void Function()>[];

  /// 是否已被取消（原版 signal.aborted）。
  bool get isAborted => _aborted;

  /// 订阅取消（原版 signal.addEventListener('abort')）；已取消时立即回调。
  void onAbort(void Function() listener) {
    if (_aborted) {
      listener();
      return;
    }
    _listeners.add(listener);
  }

  /// 取消（原版 abort.abort()）：只生效一次，之后订阅者立即收到。
  void abort() {
    if (_aborted) return;
    _aborted = true;
    for (final listener in <void Function()>[..._listeners]) {
      listener();
    }
    _listeners.clear();
  }
}

/// 目录拉取函数：sessionId 定位会话，[abort] 用于轮询取消。
typedef SkillCatalogFetcher = Future<List<SkillEntry>> Function(
    String sessionId, SkillCatalogAbort abort);

class _CatalogFetch {
  _CatalogFetch(this.promise, this.abort);

  final Future<List<SkillEntry>> promise;
  final SkillCatalogAbort abort;

  /// 已落定的目录，供同步的 lexicon 读取；在飞或失败时为 null
  /// （原版 CatalogFetch.settled?，index.ts:71-77）。
  List<SkillEntry>? settled;
}

/// 按会话缓存的技能目录，单飞（single-flight）。
///
/// 逐条照抄原版 index.ts:96-161 的语义：
///   * 同一个会话并发问目录只发一次 RPC（[catalog] 返回同一个 Future）；
///   * 成功后写入 settled 并通知 lexicon 监听者（:137-142）；
///   * **失败不能污染这个 key**：删掉条目让下一个消费者重试（:143-147）；
///   * [invalidate] 删除并取消在飞请求（:151-157）；
///   * [clearAll] 清空全部（:159-161），对应原版三个失效源：
///     agent-preset/selected（:249-251）、plugin-manager/changed（:252-255）、
///     connection/reset（:256）。
///
/// 原版把「会话必须已持有、首轮历史必须已打开」的等待放在拉取体里
/// （:120-128）；那一段留给接线方（内核没有「会话已持有/历史已打开」这两个
/// 概念），[SkillCatalogFetcher] 的实现才是它的宿主。
class SkillCatalogCache {
  SkillCatalogCache({required this.fetch, this.onListenerError});

  /// 宿主提供的拉取实现（原版是插件闭包里那个 `fetchCatalog`）。
  final SkillCatalogFetcher fetch;

  /// 监听者抛错的上报口（原版 console.error('[ui-skill] lexicon listener
  /// failed:', error)，且**不打断**其它监听者，index.ts:102-113）。
  final void Function(String sessionId, Object error)? onListenerError;

  final Map<String, _CatalogFetch> _fetches = <String, _CatalogFetch>{};
  final Map<String, Set<void Function()>> _lexiconListeners =
      <String, Set<void Function()>>{};

  /// 取某会话的目录（必要时发出一次拉取）。
  Future<List<SkillEntry>> catalog(String sessionId) =>
      _fetchCatalog(sessionId).promise;

  /// 该会话已落定的目录（同步）；在飞/失败/从没拉过均为 null。
  List<SkillEntry>? settled(String sessionId) => _fetches[sessionId]?.settled;

  /// 同步的 lexicon 快照：已落定目录里的名字表；否则 null
  /// （原版 lexicon(session)，index.ts:192-194）。
  List<String>? lexicon(String sessionId) =>
      settled(sessionId)?.map((SkillEntry s) => s.name).toList();

  /// 订阅某会话的 lexicon 变化（原版 subscribeLexicon，index.ts:195-204）。
  void Function() subscribeLexicon(String sessionId, void Function() listener) {
    final listeners =
        _lexiconListeners.putIfAbsent(sessionId, () => <void Function()>{});
    listeners.add(listener);
    return () {
      listeners.remove(listener);
      if (listeners.isEmpty) _lexiconListeners.remove(sessionId);
    };
  }

  /// 丢某一个会话的缓存（预设切换 / 插件管理变更 / 连接重置）。
  void invalidate(String sessionId) {
    final entry = _fetches.remove(sessionId);
    if (entry == null) return;
    entry.abort.abort();
    _notify(sessionId);
  }

  /// 清空全部会话的缓存。
  void clearAll() {
    for (final key in _fetches.keys.toList()) {
      invalidate(key);
    }
  }

  /// 释放：清空缓存与监听者（原版注册 effect 的 teardown，index.ts:257-263）。
  ///
  /// 顺序是「先摘监听者、再清缓存」：teardown 期间清理缓存会走 [invalidate]，
  /// 而那时消费者自己的订阅已经在拆，再回调它们是往将死的订阅者发通知。
  void dispose() {
    _lexiconListeners.clear();
    clearAll();
  }

  _CatalogFetch _fetchCatalog(String sessionId) {
    final existing = _fetches[sessionId];
    if (existing != null) return existing;
    final abort = SkillCatalogAbort();
    final promise = _run(sessionId, abort);
    final entry = _CatalogFetch(promise, abort);
    _fetches[sessionId] = entry;
    // then<void>：onError 只做副作用，不能把值类型搅成 List<SkillEntry>?。
    promise.then<void>(
      (List<SkillEntry> skills) {
        entry.settled = skills;
        _notify(sessionId);
      },
      onError: (Object error, StackTrace stack) {
        // 失败的拉取不得毒化这个 key：下一个消费者重试（index.ts:143-147）。
        if (identical(_fetches[sessionId], entry)) _fetches.remove(sessionId);
      },
    );
    return entry;
  }

  /// 跑一次拉取，并把取消做成显式 race。
  ///
  /// 原版把 signal 交给 skills.list，靠 RPC 在取消时拒绝；本移植不能假设宿主
  /// 实现守这个约定（内核目前根本没有该 RPC），所以由缓存自己保证：取消一发生
  /// 就让这个 Future 立刻拒绝，不必等拉取回来。
  Future<List<SkillEntry>> _run(String sessionId, SkillCatalogAbort abort) {
    final done = Completer<List<SkillEntry>>();
    void abortWith() {
      if (!done.isCompleted) {
        done.completeError(StateError('skill catalog aborted'));
      }
    }

    // 原版每处 await 前后都重查 abort.signal（index.ts:124-131）。
    if (abort.isAborted) {
      abortWith();
      return done.future;
    }
    abort.onAbort(abortWith);
    fetch(sessionId, abort).then<void>(
      (List<SkillEntry> skills) {
        if (!done.isCompleted) done.complete(skills);
      },
      onError: (Object error, StackTrace stack) {
        if (!done.isCompleted) done.completeError(error, stack);
      },
    );
    return done.future;
  }

  void _notify(String sessionId) {
    for (final listener
        in <void Function()>[...?_lexiconListeners[sessionId]]) {
      try {
        listener();
      } catch (error) {
        // 只包容并上报，不能让一个坏监听者饿死其余监听者（index.ts:105-112）。
        onListenerError?.call(sessionId, error);
      }
    }
  }
}

// ---------------------------------------------------------------------------
// 候选排名：原版 rankByName（ui-primitives）
// ---------------------------------------------------------------------------

/// 名字排序，与原版 / 菜单共享的 rankByName 同一套规则
/// （`dsh-client-ui-skill/src/client/index.ts:176-178` 的注释：
/// 「case-insensitive ordered subsequence, prefix hits first」）。
///
/// 排序键（rankByName 实现，web bundle 的 function fB）：
/// 前缀命中优先 → 分数高优先 → 原顺序。空查询原样返回全表（不重排）。
List<SkillEntry> rankSkillByName(List<SkillEntry> entries, String query) {
  if (query.isEmpty) return entries;
  final needle = query.toLowerCase();
  final hits = <_RankHit>[];
  for (var index = 0; index < entries.length; index++) {
    final entry = entries[index];
    final haystack = entry.name.toLowerCase();
    final score = _subsequenceScore(haystack, needle);
    if (score == null) continue;
    hits.add(_RankHit(
      item: entry,
      index: index,
      prefix: haystack.startsWith(needle),
      score: score,
    ));
  }
  hits.sort((_RankHit a, _RankHit b) {
    if (a.prefix != b.prefix) return b.prefix ? 1 : -1;
    final byScore = b.score - a.score;
    if (byScore != 0) return byScore;
    return a.index - b.index;
  });
  return hits.map((_RankHit h) => h.item).toList(growable: false);
}

class _RankHit {
  const _RankHit({
    required this.item,
    required this.index,
    required this.prefix,
    required this.score,
  });

  final SkillEntry item;
  final int index;
  final bool prefix;
  final int score;
}

/// 有序子序列打分（原版 dB 的逐行移植）。
///
/// 不匹配返回 null；needle 比 haystack 长时直接不匹配。
int? _subsequenceScore(String haystack, String needle) {
  if (needle.length > haystack.length) return null;
  const int none = -1000000000;
  var row = List<int>.filled(haystack.length, none);
  for (var i = 0; i < haystack.length; i++) {
    if (haystack[i] == needle[0]) {
      row[i] = 1 + _wordStartBonus(haystack, i) - i;
    }
  }
  for (var n = 1; n < needle.length; n++) {
    final next = List<int>.filled(haystack.length, none);
    var previous = none; // 上一列的值（原版 c）
    var beforePrevious = none; // 上上列的值（原版 d）
    var bestGap = none; // 原版 f
    for (var h = 0; h < haystack.length; h++) {
      if (beforePrevious != none) {
        bestGap = _max(bestGap, beforePrevious + h - 2);
      }
      if (haystack[h] == needle[n]) {
        final bonus = 1 + _wordStartBonus(haystack, h);
        var value = none;
        if (previous != none) value = previous + bonus + 4;
        if (bestGap != none) value = _max(value, bestGap + bonus + 1 - h);
        next[h] = value;
      }
      beforePrevious = previous;
      previous = row[h];
    }
    row = next;
  }
  var best = none;
  for (final value in row) {
    best = _max(best, value);
  }
  return best == none ? null : best;
}

/// 词边界加成：位置 0、或前一字符是 - / _ 时 +8（原版 E7）。
int _wordStartBonus(String text, int index) {
  if (index == 0) return 8;
  final previous = text[index - 1];
  if (previous == '-' || previous == '_') return 8;
  return 0;
}

int _max(int a, int b) => a > b ? a : b;

// ---------------------------------------------------------------------------
// / 菜单候选：原版 source.candidates（index.ts:171-185）
// ---------------------------------------------------------------------------

/// 菜单里的一行技能候选。
///
/// 原版候选只有 name 与 description 两个字段（index.ts:179-184）；
/// 技能行**没有图标**（候选映射里从不给 icon，所以 MenuView.tsx:179-185
/// 的图标位不渲染）。
@immutable
class SkillMenuCandidate {
  const SkillMenuCandidate({required this.name, required this.description});

  final String name;

  /// 右侧说明；modelInvocable == false 时带「仅用户 · 」前缀。
  final String description;
}

/// 由目录 + 当前输入算候选（原版 candidates 的纯部分）。
///
/// 只用户可调用的技能（modelInvocable: false）在这里把「仅用户」标记挂在
/// description 上 —— 原版注释写明那是「菜单唯一的次要文字」，hint 是认领态
/// 幽灵文本而不是徽标（index.ts:181-184）。
List<SkillMenuCandidate> skillMenuCandidates(
  List<SkillEntry> catalog,
  String query,
) {
  final userOnly = SkillLocale.t('menu.userOnly');
  return rankSkillByName(catalog, query)
      .map((SkillEntry skill) => SkillMenuCandidate(
            name: skill.name,
            description: skill.modelInvocable
                ? skill.description
                : '$userOnly · ${skill.description}',
          ))
      .toList(growable: false);
}

/// 选中一行后落进草稿的文本：斜杠 + 名字 + 一个空格。
///
/// 原版 onPick 原样返回字面文本（index.ts:224-233），确定性在宿主侧的
/// pre-step 边界（dsh-tool-skill）—— 本机内核没有那个边界，见报告「阻塞」。
String skillPickText(String name) => '/$name ';

// ---------------------------------------------------------------------------
// 已发出文本的引用规则：原版 user-text-rules.ts
// ---------------------------------------------------------------------------

/// 一个已确认的 /名字 token 在原文里的区间。
@immutable
class SkillReferenceToken {
  const SkillReferenceToken({
    required this.start,
    required this.end,
    required this.name,
  });

  final int start;
  final int end;

  /// 不含斜杠的名字（原版 data: { name }，user-text-rules.ts:7-8）。
  final String name;

  /// 原文切片（chip 的 title 就是它，SkillReference.tsx:25）。
  String rawIn(String text) => text.substring(start, end);
}

/// 从 [from] 起找**最近一个**已确认的 /名字 token。
///
/// 逐条照抄 user-text-rules.ts:20-34：
///   * token 形状 (?<!\S)\/([\w-]+)(?!\S)：斜杠前必须是行首或空白、名字后必须
///     是空白或行尾 —— 于是 /usr/bin（第二个斜杠前不是空白）与 5/8
///     （斜杠前是数字）都不会被当成引用；
///   * 名字必须**恰好**在 [skillNames] 里（调用方已确认过的名单）；
///   * 名单为空时立刻放弃匹配（:26-28）—— 这就是本机内核「没有技能目录」时
///     走的那条分支。
SkillReferenceToken? matchSkillReference(
  String text, {
  int from = 0,
  required List<String> skillNames,
}) {
  if (skillNames.isEmpty) return null;
  var index = from < 0 ? 0 : from;
  while (index < text.length) {
    final slash = text.indexOf('/', index);
    if (slash < 0) return null;
    // (?<!\S)：斜杠在行首，或前一个字符是空白。
    if (slash > 0 && !_isWhitespaceChar(text.codeUnitAt(slash - 1))) {
      index = slash + 1;
      continue;
    }
    // ([\w-]+)：\w 是 ASCII 字母数字下划线。
    var end = slash + 1;
    while (end < text.length && _isWordOrDash(text.codeUnitAt(end))) {
      end++;
    }
    if (end == slash + 1) {
      index = slash + 1;
      continue;
    }
    // (?!\S)：名字后是行尾或空白。
    if (end < text.length && !_isWhitespaceChar(text.codeUnitAt(end))) {
      index = end;
      continue;
    }
    final name = text.substring(slash + 1, end);
    if (skillNames.contains(name)) {
      return SkillReferenceToken(start: slash, end: end, name: name);
    }
    index = end;
  }
  return null;
}

bool _isWhitespaceChar(int code) =>
    code == 0x20 ||
    code == 0x09 ||
    code == 0x0A ||
    code == 0x0B ||
    code == 0x0C ||
    code == 0x0D ||
    code == 0xA0 ||
    code == 0x2028 ||
    code == 0x2029 ||
    code == 0xFEFF;

bool _isWordOrDash(int code) =>
    (code >= 0x30 && code <= 0x39) || // 0-9
    (code >= 0x41 && code <= 0x5A) || // A-Z
    (code >= 0x61 && code <= 0x7A) || // a-z
    code == 0x5F || // _
    code == 0x2D; // -

// ---------------------------------------------------------------------------
// 引用 chip：原版 SkillReference.tsx + primitives 的 ReferenceChip
// ---------------------------------------------------------------------------

/// 已发出文本里的一个技能引用 chip。
///
/// 原版 SkillReference 把一切交给 primitives 的 ReferenceChip
/// （SkillReference.tsx:22-27）：appearance="skill"、label="/名字"、
/// title={raw}，交互态才给 onActivate。
///
/// ReferenceChip 的两种形态（web bundle 的 function TZ）：
///   * skill / command 属于「slash chip」：**不画图标**，字体换成代码族
///     （_refChip + _slashChip：display:inline; max-width:100%; margin:0 2px;
///     font-weight:500; color:--dsw-alias-state-business-primary;
///     white-space:inherit; overflow-wrap:anywhere; text-align:inherit;
///     font-family:--dsw-font-markdown-code-font-family）；
///   * 可交互时再叠 _fileMention：font-weight:500; color:--dsw-alias-link;
///     cursor:pointer; text-decoration:none，hover 时
///     underline dotted var(--dsw-alias-link)。
///
/// 字号**不设**：原版 chip 继承所在文本的字号（font: inherit）。
class SkillReference extends StatefulWidget {
  const SkillReference({
    super.key,
    required this.pal,
    required this.name,
    required this.raw,
    this.interactive = false,
    this.onActivate,
  });

  final DshPalette pal;

  /// 不含斜杠的名字。
  final String name;

  /// 原文切片，作为 title（悬停提示）。
  final String raw;

  /// 不可交互时仍是纯标签（SkillReference.tsx:17-19 的注释）。
  final bool interactive;

  /// 激活动作。原版是「在右栏打开提供方给的 SKILL.md 路径」
  /// （index.ts:205-223 的 openReference）。本机内核没有右栏资源打开能力，
  /// 具体动作由接线方决定，见报告「阻塞」。
  final void Function(String name)? onActivate;

  @override
  State<SkillReference> createState() => _SkillReferenceState();
}

class _SkillReferenceState extends State<SkillReference> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final TextStyle base = DefaultTextStyle.of(context).style;
    final bool active = widget.interactive && widget.onActivate != null;
    final TextStyle style = base.copyWith(
      // 原版 chip 不设 font-size（继承），只换代码族与 500 权重。
      fontFamily: DshFonts.code,
      fontWeight: FontWeight.w500,
      color: widget.pal.businessPrimary,
      decoration:
          _hover && active ? TextDecoration.underline : TextDecoration.none,
      decorationStyle: TextDecorationStyle.dotted,
    );
    final Widget label = Text(
      '/${widget.name}',
      style: style,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
    );
    final Widget boxed = Container(
      // 原版 margin: 0 2px。
      margin: const EdgeInsets.symmetric(horizontal: 2),
      child: label,
    );
    final Widget titled = Tooltip(message: widget.raw, child: boxed);
    if (!active) return titled;
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: GestureDetector(
        onTap: () => widget.onActivate!(widget.name),
        child: titled,
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// 选择弹层里的一组技能：原版 MenuView 的分组行
// ---------------------------------------------------------------------------

/// / 弹层里的「技能」分组。
///
/// 候选为空时**整组不画**（原版 MenuView.tsx:137-139：
/// group.status === 'ready' && group.items.length === 0 → null）。
/// 所以本机内核没有目录时这个组件渲染零高度，斜杠菜单只剩命令组。
///
/// 行尺寸逐条照抄 MenuView.module.css：
///   * 组标题 .groupTitle：padding:6px 8px; font-size:11px; line-height:15px;
///     color:--dsw-alias-label-tertiary（:196-201）；标题文字取 slash.menu
///     字典里 key 等于源名的条目 —— 'skill': '技能'
///     （ui-input-trigger src/client/locales.ts:10）。
///   * 行 .item：min-height:34px; padding:6px 8px; gap:6px;
///     border-radius:--dsw-radius-md(12); font-size:13px; line-height:20px;
///     color:--dsw-alias-label-primary（:51-66）；active 底色
///     --dsw-alias-interactive-bg-hover（:70-72）。
///   * 名字 .itemName：flex:none; max-width:40%; ellipsis; nowrap（:103-109）。
///   * 说明 .itemDescription：flex:1; min-width:0; ellipsis; nowrap;
///     text-align:right; font-size:12px; line-height:18px;
///     color:--dsw-alias-label-tertiary（:126-136）。
class SkillMenuGroup extends StatelessWidget {
  const SkillMenuGroup({
    super.key,
    required this.pal,
    required this.catalog,
    required this.query,
    this.activeIndex = -1,
    required this.onPick,
  });

  final DshPalette pal;

  /// 目录快照；空表 = 无候选 = 整组不画。
  final List<SkillEntry> catalog;

  /// 斜杠之后到光标的输入。
  final String query;

  /// 当前共享高亮落在本组第几行（-1 表示不在本组）。
  final int activeIndex;

  /// 选中回调，参数是候选名字（落草稿用 [skillPickText]）。
  final void Function(String name) onPick;

  @override
  Widget build(BuildContext context) {
    final candidates = skillMenuCandidates(catalog, query);
    if (candidates.isEmpty) return const SizedBox.shrink();
    // 组标题：原版按源名查 slash.menu 字典（'skill' → '技能'）。
    const String groupTitle = '技能';
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Padding(
          padding: const EdgeInsets.fromLTRB(8, 6, 8, 6),
          child: Text(
            groupTitle,
            style: TextStyle(
              fontSize: 11,
              height: 15 / 11,
              color: pal.labelTertiary,
            ),
          ),
        ),
        for (var i = 0; i < candidates.length; i++)
          _row(candidates[i], i == activeIndex),
      ],
    );
  }

  Widget _row(SkillMenuCandidate candidate, bool active) {
    return GestureDetector(
      onTap: () => onPick(candidate.name),
      behavior: HitTestBehavior.opaque,
      child: Container(
        constraints: const BoxConstraints(minHeight: 34),
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
        decoration: BoxDecoration(
          color: active ? pal.interactiveHover : Colors.transparent,
          borderRadius: BorderRadius.circular(DshRadius.md),
        ),
        child: LayoutBuilder(
          builder: (BuildContext context, BoxConstraints constraints) {
            final double nameMax = constraints.maxWidth * 0.4;
            return Row(
              children: <Widget>[
                ConstrainedBox(
                  constraints: BoxConstraints(maxWidth: nameMax),
                  child: Text(
                    candidate.name,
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
                    candidate.description,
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
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// 工具行：原版 SkillRow.tsx
// ---------------------------------------------------------------------------

/// 技能行的生命周期，**只**从 durable 的调用/结果切片派生
/// （SkillRow.tsx:9-10），绝不读当前技能目录 —— 目录变了回放也不变。
enum SkillRowState { running, ok, error, stopped }

/// 失败身份：原版 block.error 只有 {name, code} 两个键
/// （dsh-core-cpp/src/loop/agent_loop.cc:1285-1323 的 data.error；
/// SkillRow.tsx:52 用 block.error.name 与 block.error.code 拼摘要）。
@immutable
class SkillErrorIdentity {
  const SkillErrorIdentity({required this.name, required this.code});

  final String name;
  final String code;
}

/// 首物理行：折叠态错误摘要与「参数不是合法 JSON」的兜底都用它
/// （SkillRow.tsx:22-26 的 firstLine）。
String skillFirstLine(String text) {
  final newline = text.indexOf('\n');
  return newline == -1 ? text : text.substring(0, newline);
}

/// 从调用参数里取技能名（SkillRow.tsx:28-41 的 skillName）。
///
/// 参数是 {"name": ...} 的原始 JSON 串；流式时可能只有截断前缀，解析失败
/// 时**首行仍比换成一个无关的目录查询有用**（原版注释原话）。
/// 参数为空串时退回 callId。
String skillNameFromArgs(String argsRaw, String callId) {
  try {
    final parsed = jsonDecode(argsRaw);
    if (parsed is Map) {
      final name = parsed['name'];
      if (name is String && name.isNotEmpty) return skillFirstLine(name);
    }
  } catch (_) {
    // 截断的 JSON 前缀：走下面的首行兜底。
  }
  return argsRaw.isEmpty ? callId : skillFirstLine(argsRaw);
}

/// 把 durable 结果块压成文本（SkillRow.tsx:43-55 的 resultText）。
///
/// 原版约定与 ui-tool 的 tool-call-model.ts resultText 对齐：
/// text 块直取 text，其它块 JSON.stringify(item, null, 2)；一块都没有时
/// 才用 error.name 与 error.code 拼一条；全空 → null（= 不可展开）。
String? skillResultText(List<Object?> blocks, {SkillErrorIdentity? error}) {
  final parts = <String>[];
  for (final item in blocks) {
    if (item is Map && item['type'] == 'text' && item['text'] is String) {
      parts.add(item['text'] as String);
    } else {
      parts.add(JsonEncoder.withIndent('  ').convert(item));
    }
  }
  if (parts.isEmpty && error != null) {
    parts.add('${error.name}: ${error.code}');
  }
  final joined = parts.join('\n');
  return joined.isEmpty ? null : joined;
}

/// 状态派生（SkillRow.tsx:58-65）：
/// 未落定 → running；error.code == 'interrupted' → stopped（**优先于**
/// isError）；isError → error；否则 ok。
SkillRowState skillRowState({
  required bool settled,
  bool isError = false,
  String? errorCode,
}) {
  if (!settled) return SkillRowState.running;
  if (errorCode == 'interrupted') return SkillRowState.stopped;
  return isError ? SkillRowState.error : SkillRowState.ok;
}

/// 工具行的紧凑、可回放视图模型（SkillRow.tsx:14-20 + :57-73）。
@immutable
class SkillRowModel {
  const SkillRowModel({
    required this.name,
    required this.output,
    required this.errorSummary,
    required this.state,
  });

  /// 请求加载的技能名（或参数首行 / callId 的兜底）。
  final String name;

  /// 持久化的工具输出；null = 不可展开（也 = 没有正文）。
  final String? output;

  /// 折叠态错误摘要：仅在 error 且 output 非空时取 output 首行。
  final String? errorSummary;

  final SkillRowState state;

  /// 可展开 = 有输出（SkillRow.tsx:116）。
  bool get expandable => output != null;

  /// 由 durable 切片派生。
  ///
  /// [settled] 为 false 等价于「调用已开始、结果未到」（running）；
  /// [blocks] 是结果消息的 content 块；[error] 是 data.error 的 {name, code}。
  factory SkillRowModel.of({
    required String callId,
    required String argsRaw,
    bool settled = false,
    List<Object?> blocks = const <Object?>[],
    bool isError = false,
    SkillErrorIdentity? error,
  }) {
    final state = skillRowState(
      settled: settled,
      isError: isError,
      errorCode: error?.code,
    );
    final output = settled ? skillResultText(blocks, error: error) : null;
    return SkillRowModel(
      name: skillNameFromArgs(argsRaw, callId),
      output: output,
      errorSummary: state == SkillRowState.error && output != null
          ? skillFirstLine(output)
          : null,
      state: state,
    );
  }

  /// 折叠态摘要：stopped 时是明确的「已中止」文案，否则错误首行优先于名字
  /// （SkillRow.tsx:120）。
  String summaryText() {
    if (state == SkillRowState.stopped) return SkillLocale.t('row.stopped');
    return errorSummary ?? name;
  }

  /// 有色的隐藏状态文案（只有 running / error 两档，SkillRow.tsx:88-95）。
  String? hiddenStatusText() {
    switch (state) {
      case SkillRowState.running:
        return SkillLocale.t('row.running');
      case SkillRowState.error:
        return SkillLocale.t('row.failed');
      case SkillRowState.stopped:
      case SkillRowState.ok:
        return null;
    }
  }
}

/// 技能调用的专属工具行（原版 SkillRow.tsx）。
///
/// [model] 为 null 时是 preparing 阶段（原版 props.phase === 'preparing'）：
/// 只有技能图标 + 「加载技能」标题（带 shimmer），**不显示**要加载的技能名，
/// 也不能展开，且不查任何目录（SkillRow.tsx:103-110）。
///
/// 已落定后折叠态：技能图标 + 「加载技能」 + 2×2 圆点 + 摘要；展开态多一张
/// 尺寸受限的「说明」卡片（原样呈现持久化输出）与可选的「查看」入口。
class SkillRow extends StatefulWidget {
  const SkillRow({super.key, required this.pal, this.model, this.onInspect});

  final DshPalette pal;

  /// null = preparing 阶段。
  final SkillRowModel? model;

  /// 「查看」入口；原版 inspect !== undefined 才画按钮（SkillRow.tsx:163-168）。
  final VoidCallback? onInspect;

  @override
  State<SkillRow> createState() => _SkillRowState();
}

class _SkillRowState extends State<SkillRow> {
  bool _expanded = false;
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final model = widget.model;
    if (model == null) return _preparing();
    return _started(model);
  }

  // ---------------------------------------------------------------- preparing

  Widget _preparing() {
    final ChatMetrics metrics = ChatMetricsScope.of(context);
    final double line = metrics.line(24);
    final double leading = metrics.size(16);
    final double glyph = metrics.size(14);
    final double textSize = metrics.secondarySize(13);
    return SizedBox(
      height: line,
      child: Row(
        children: <Widget>[
          SizedBox(
            width: leading,
            height: leading,
            child: Center(
              child: _SkillGlyph(size: glyph, color: widget.pal.labelTertiary),
            ),
          ),
          const SizedBox(width: 6),
          _visuallyHidden(SkillLocale.t('row.preparing')),
          Flexible(
            child: SkillTextShimmer(
              pal: widget.pal,
              active: true,
              builder: (bool shimmer) => Text(
                SkillLocale.t('row.title'),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: _titleStyle(textSize, line, shimmer: shimmer),
              ),
            ),
          ),
        ],
      ),
    );
  }

  // ---------------------------------------------------------------- started

  Widget _started(SkillRowModel model) {
    final ChatMetrics metrics = ChatMetricsScope.of(context);
    final double line = metrics.line(24);
    final double leading = metrics.size(16);
    final double textSize = metrics.secondarySize(13);
    final bool expandable = model.expandable;
    // 原版 open = expanded && expandable（输出消失时自然收起）。
    final bool open = _expanded && expandable;
    final bool running = model.state == SkillRowState.running;
    final Widget row = _rowBody(
      model,
      line,
      leading,
      textSize,
      open: open,
      running: running,
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        MouseRegion(
          cursor: expandable ? SystemMouseCursors.click : MouseCursor.defer,
          onEnter: (_) => setState(() => _hover = true),
          onExit: (_) => setState(() => _hover = false),
          child: expandable
              ? GestureDetector(
                  onTap: () => setState(() => _expanded = !_expanded),
                  behavior: HitTestBehavior.opaque,
                  child: row,
                )
              : row,
        ),
        if (open) _body(model),
      ],
    );
  }

  Widget _rowBody(
    SkillRowModel model,
    double line,
    double leading,
    double textSize, {
    required bool open,
    required bool running,
  }) {
    // 折叠行颜色：静止 tertiary，hover 提到 secondary
    // （SkillRow.module.css:8-23 的 .row / .row:hover）。
    final Color rowColor =
        _hover ? widget.pal.labelSecondary : widget.pal.labelTertiary;
    final Color summaryColor = switch (model.state) {
      SkillRowState.error => SkillTokens.stateErrorPrimary(widget.pal),
      SkillRowState.stopped => SkillTokens.stateWarnLabel,
      _ => rowColor,
    };
    final String summary = model.summaryText();
    final String? status = model.hiddenStatusText();
    return SizedBox(
      height: line,
      child: Row(
        children: <Widget>[
          SizedBox(
            width: leading,
            height: leading,
            child: Center(
              child: _disclosureLeading(open, model.expandable),
            ),
          ),
          const SizedBox(width: 6),
          if (status != null) _visuallyHidden(status),
          Flexible(
            child: SkillTextShimmer(
              pal: widget.pal,
              active: running,
              builder: (bool shimmer) => Row(
                children: <Widget>[
                  Text(
                    SkillLocale.t('row.title'),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: _titleStyle(
                      textSize,
                      line,
                      shimmer: shimmer,
                      color: rowColor,
                    ),
                  ),
                  // 2×2 圆点：四周各 8（原版 margin: 0 8）。
                  Container(
                    width: 2,
                    height: 2,
                    margin: const EdgeInsets.symmetric(horizontal: 8),
                    decoration: BoxDecoration(
                      color: shimmer
                          ? SkillTokens.labelShimmer(widget.pal)
                          : widget.pal.labelCaption,
                      borderRadius: BorderRadius.circular(1),
                    ),
                  ),
                  Expanded(
                    child: Text(
                      summary,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: textSize,
                        height: line / textSize,
                        color: shimmer
                            ? SkillTokens.labelShimmer(widget.pal)
                            : summaryColor,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// 前导披露位：展开时是 chevron；折叠时是技能图标，可展开且 hover 时换成
  /// chevron（SkillRow.tsx:75-86 + SkillRow.module.css:46-72）。
  Widget _disclosureLeading(bool open, bool expandable) {
    final ChatMetrics metrics = ChatMetricsScope.of(context);
    final double glyph = metrics.size(14);
    if (open || (expandable && _hover)) {
      return DshIcon(
        path: DshIcons.chevronDown,
        viewBox: DshIcons.chevronDownVb,
        size: glyph,
        color: widget.pal.labelSecondary,
        strokeWidth: 1,
      );
    }
    return _SkillGlyph(size: glyph, color: widget.pal.labelTertiary);
  }

  // ---------------------------------------------------------------- 展开体

  Widget _body(SkillRowModel model) {
    final ChatMetrics metrics = ChatMetricsScope.of(context);
    final bool error = model.state == SkillRowState.error;
    final Color text = error
        ? SkillTokens.stateErrorPrimary(widget.pal)
        : widget.pal.labelSecondary;
    final String output = model.output ?? '';
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Container(
          // 原版 .instructionsCard：max-height 260、margin 4 0 4 4、
          // 0.5px border-l1、radius-lg、底色 markdown-code-block（:112-121）。
          constraints: const BoxConstraints(maxHeight: 260),
          margin: const EdgeInsets.fromLTRB(4, 4, 0, 4),
          clipBehavior: Clip.hardEdge,
          decoration: BoxDecoration(
            color: SkillTokens.codeBlock(widget.pal),
            borderRadius: BorderRadius.circular(DshRadius.lg),
            border: Border.all(color: widget.pal.borderL1, width: 0.5),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              // 标题条：padding 8 12、底边 0.5 border-l2、banner 底色、
              // 11/16、500、label-caption、uppercase、letter-spacing .04em
              // （:123-134）。
              Container(
                width: double.infinity,
                padding:
                    const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                decoration: BoxDecoration(
                  color: SkillTokens.codeBlockBanner(widget.pal),
                  border: Border(
                    bottom: BorderSide(color: widget.pal.borderL2, width: 0.5),
                  ),
                ),
                child: Text(
                  // 原版声明 text-transform: uppercase（中文无字形变化，照抄该声明）。
                  SkillLocale.t('row.instructions').toUpperCase(),
                  style: TextStyle(
                    fontSize: 11,
                    height: 16 / 11,
                    fontWeight: FontWeight.w500,
                    letterSpacing: 0.44, // 0.04em @ 11px
                    color: widget.pal.labelCaption,
                  ),
                ),
              ),
              // 原版 .instructions：min-height:0; margin:0;
              // padding:10px 12px 12px; overflow:auto; white-space:pre-wrap;
              // overflow-wrap:anywhere; font:code-block-small; label-secondary。
              // 用 loose Flexible 让卡片**收缩到内容**（CSS 是 max-height 而非定高）。
              Flexible(
                child: SingleChildScrollView(
                  padding: const EdgeInsets.fromLTRB(12, 10, 12, 12),
                  child: SelectableText(
                    output,
                    style: TextStyle(
                      // font: --dsw-font-markdown-code-block-small
                      // = code-size / calc(16px + code-delta) 代码族
                      // （gradient-shadow-text.css:178-183）。
                      fontFamily: DshFonts.code,
                      fontSize: metrics.codeSize(11),
                      height: metrics.codeSize(16) / metrics.codeSize(11),
                      color: text,
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
        if (widget.onInspect != null) _inspectButton(),
      ],
    );
  }

  /// 「查看」按钮：inline-flex、gap 4、padding 2 8、margin 4 0 2 4、
  /// 0.5px border-l4、999 圆角、bg-base、11/16、label-secondary；
  /// 静止 opacity 0，hover / focus 才 1，但 @media (hover: none) 下恒为 1
  /// （SkillRow.module.css:161-193, 213-215）—— 触摸设备就是后一种。
  Widget _inspectButton() {
    return GestureDetector(
      onTap: widget.onInspect,
      child: Container(
        margin: const EdgeInsets.fromLTRB(4, 4, 0, 2),
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
        decoration: BoxDecoration(
          color: widget.pal.bgBase,
          border: Border.all(color: widget.pal.borderL4, width: 0.5),
          borderRadius: BorderRadius.circular(DshRadius.pill),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            _InspectGlyph(size: 12, color: widget.pal.labelSecondary),
            const SizedBox(width: 4),
            Text(
              SkillLocale.t('row.inspect'),
              style: TextStyle(
                fontSize: 11,
                height: 16 / 11,
                color: widget.pal.labelSecondary,
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// 标题字：font-size:var(--dsh-content-font-size-secondary, 13px)、
  /// line-height:calc(24px + content-delta)（SkillRow.module.css:74-78）。
  TextStyle _titleStyle(
    double textSize,
    double line, {
    required bool shimmer,
    Color? color,
  }) {
    return TextStyle(
      fontSize: textSize,
      height: line / textSize,
      color: shimmer
          ? SkillTokens.labelShimmer(widget.pal)
          : (color ?? widget.pal.labelTertiary),
    );
  }

  /// 视觉隐藏的状态文案。
  ///
  /// 原版是 position:absolute; width:1px; height:1px; clip:rect(0 0 0 0)
  /// （SkillRow.module.css:195-202）：不占位、肉眼不可见、读屏可读。
  /// Flutter 侧用零号 SizedBox + Semantics 等价表达（同样不占布局）。
  Widget _visuallyHidden(String text) =>
      Semantics(label: text, child: const SizedBox(width: 0, height: 0));
}

// ---------------------------------------------------------------------------
// 文字 shimmer：原版 TextShimmer（ui-primitives）
// ---------------------------------------------------------------------------

/// 原版 TextShimmer active：一道亮带扫过**整段**内容（标题 + 分隔符 + 名字
/// 一起扫，不是逐段各扫一次）。
///
/// 原版实现（web bundle 的 V2 / _sweep 类）把 children 画两遍：一遍原色
/// （_content），一遍放在 decoration 覆盖层里、被遮罩裁成一条移动的亮带并被
/// 强制成 shimmer 色（_sweep * { color: inherit !important }）。
/// 这里照同一结构：底层正常画，覆盖层用 ShaderMask 裁出移动亮带。
///
/// 时序照抄 CSS：animation-duration:1.5s; animation-delay:.3s;
/// timing-function:steps(48,end); iteration-count:infinite，
/// 关键帧 0% translate(-100%) → 66.6667% translate(100%)（之后停在外面）。
/// prefers-reduced-motion: reduce 时装饰层 display:none。
class SkillTextShimmer extends StatefulWidget {
  const SkillTextShimmer({
    super.key,
    required this.pal,
    required this.active,
    required this.builder,
  });

  /// 色板：亮带颜色取 `--dsw-alias-label-shimmer`（见 [SkillTokens.labelShimmer]）。
  final DshPalette pal;

  final bool active;

  /// [shimmer] 为 true 时返回「全部换成 shimmer 色」的同一份内容。
  final Widget Function(bool shimmer) builder;

  @override
  State<SkillTextShimmer> createState() => _SkillTextShimmerState();
}

class _SkillTextShimmerState extends State<SkillTextShimmer>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1500),
  );

  @override
  void initState() {
    super.initState();
    if (widget.active) _controller.repeat();
  }

  @override
  void didUpdateWidget(covariant SkillTextShimmer oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.active && !_controller.isAnimating) {
      _controller.repeat();
    } else if (!widget.active && _controller.isAnimating) {
      _controller.stop();
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final Widget base = widget.builder(false);
    final bool reduce = reduceMotionOf(context);
    if (!widget.active || reduce) return base;
    return Stack(
      children: <Widget>[
        base,
        Positioned.fill(
          child: IgnorePointer(
            child: AnimatedBuilder(
              animation: _controller,
              builder: (BuildContext context, Widget? child) => ShaderMask(
                blendMode: BlendMode.srcIn,
                shaderCallback: _sweepShader,
                child: child,
              ),
              child: widget.builder(true),
            ),
          ),
        ),
      ],
    );
  }

  /// 一道沿 105° 移动的亮带：
  /// linear-gradient(105deg, transparent 0%, black 40% 60%, transparent 100%)。
  ///
  /// 105° 的方向向量（CSS 角度、屏幕 y 向下）= (sin105°, -cos105°)
  /// = (0.966, 0.259)；位置按 translate(-100% → 100%) 推进，在 66.6667% 处
  /// 打完（之后停在右侧）。
  Shader _sweepShader(Rect bounds) {
    // steps(48, end)：每帧只取 48 个离散档位之一。
    final double stepped = (_controller.value * 48).floorToDouble() / 48.0;
    final double progress = (stepped / (2 / 3)).clamp(0.0, 1.0);
    final double travel = -1.0 + 2.0 * progress;
    const double vx = 0.966;
    const double vy = 0.259;
    final Color shimmer = SkillTokens.labelShimmer(widget.pal);
    return LinearGradient(
      begin: Alignment(vx * (travel - 1), vy * (travel - 1)),
      end: Alignment(vx * (travel + 1), vy * (travel + 1)),
      colors: <Color>[
        shimmer.withValues(alpha: 0),
        shimmer,
        shimmer,
        shimmer.withValues(alpha: 0),
      ],
      stops: const <double>[0.0, 0.4, 0.6, 1.0],
    ).createShader(bounds);
  }
}

// ---------------------------------------------------------------------------
// 图标几何：原版 ui-primitives 的 artwork（skill-outline / inspect-outline）
// ---------------------------------------------------------------------------

/// skill-outline（IconSkillOutlineRegular 默认 size 16）：viewBox 0 0 17 17。
///
/// 几何照抄 web bundle 的 artwork 字符串，stroke-width:1（p7.regular = 1）：
/// 两条横线 + 一个**填充**的纸张轮廓 + 一颗描边星芒。
class _SkillGlyph extends StatelessWidget {
  const _SkillGlyph({required this.size, required this.color});

  final double size;
  final Color color;

  @override
  Widget build(BuildContext context) => _OutlineGlyph(
        size: size,
        color: color,
        viewBoxWidth: 17,
        viewBoxHeight: 17,
        strokePaths: _skillStrokePaths,
        fillPaths: _skillFillPaths,
      );
}

/// inspect-outline（IconInspectOutlineRegular 默认 size 12）：viewBox 0 0 16 16，
/// 三条描边路径（一对尖括号 + 一条斜杠）。
class _InspectGlyph extends StatelessWidget {
  const _InspectGlyph({required this.size, required this.color});

  final double size;
  final Color color;

  @override
  Widget build(BuildContext context) => _OutlineGlyph(
        size: size,
        color: color,
        viewBoxWidth: 16,
        viewBoxHeight: 16,
        strokePaths: _inspectPaths,
        fillPaths: const <String>[],
      );
}

class _OutlineGlyph extends StatelessWidget {
  const _OutlineGlyph({
    required this.size,
    required this.color,
    required this.viewBoxWidth,
    required this.viewBoxHeight,
    required this.strokePaths,
    required this.fillPaths,
  });

  final double size;
  final Color color;
  final double viewBoxWidth;
  final double viewBoxHeight;
  final List<String> strokePaths;
  final List<String> fillPaths;

  @override
  Widget build(BuildContext context) => SizedBox(
        width: size,
        height: size,
        child: CustomPaint(
          painter: _OutlineGlyphPainter(
            color: color,
            viewBoxWidth: viewBoxWidth,
            viewBoxHeight: viewBoxHeight,
            strokePaths: strokePaths,
            fillPaths: fillPaths,
          ),
        ),
      );
}

/// 按 SVG 语义描边/填充：stroke-width 与坐标同在 viewBox 单位里，随缩放一起
/// 变细，不做 Flutter 侧的「反向补偿」—— 那会把 1 单位笔画画粗，与原版
/// 14px 框里约 0.82px 的实际视觉效果不符。
class _OutlineGlyphPainter extends CustomPainter {
  const _OutlineGlyphPainter({
    required this.color,
    required this.viewBoxWidth,
    required this.viewBoxHeight,
    required this.strokePaths,
    required this.fillPaths,
  });

  final Color color;
  final double viewBoxWidth;
  final double viewBoxHeight;
  final List<String> strokePaths;
  final List<String> fillPaths;

  @override
  void paint(Canvas canvas, Size size) {
    canvas.save();
    canvas.scale(size.width / viewBoxWidth, size.height / viewBoxHeight);
    final Paint fill = Paint()
      ..color = color
      ..style = PaintingStyle.fill;
    for (final d in fillPaths) {
      canvas.drawPath(_svgPath(d), fill);
    }
    final Paint stroke = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1 // 原版 regular 档
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;
    for (final d in strokePaths) {
      canvas.drawPath(_svgPath(d), stroke);
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(covariant _OutlineGlyphPainter old) =>
      old.color != color ||
      old.strokePaths != strokePaths ||
      old.fillPaths != fillPaths ||
      old.viewBoxWidth != viewBoxWidth ||
      old.viewBoxHeight != viewBoxHeight;
}

/// 极简 SVG path 解析：只支持这两条 artwork 实际用到的
/// M / L / H / V / C / Z **绝对坐标**指令（与 running_status.dart 里那条鲸鱼
/// 尾巴的解析同一思路，这里补齐 H/V，因为 skill-outline 用了它们）。
Path _svgPath(String d) {
  final path = Path();
  final commandPattern = RegExp(r'([MLHVCZ])([^MLHVCZ]*)');
  final numberPattern = RegExp(r'-?\d+\.?\d*');
  var currentX = 0.0;
  var currentY = 0.0;
  for (final match in commandPattern.allMatches(d)) {
    final String command = match.group(1)!;
    final List<double> numbers = numberPattern
        .allMatches(match.group(2) ?? '')
        .map((RegExpMatch m) => double.parse(m.group(0)!))
        .toList(growable: false);
    switch (command) {
      case 'M':
        if (numbers.length < 2) return path;
        path.moveTo(numbers[0], numbers[1]);
        currentX = numbers[0];
        currentY = numbers[1];
        break;
      case 'L':
        for (var i = 0; i + 1 < numbers.length; i += 2) {
          path.lineTo(numbers[i], numbers[i + 1]);
          currentX = numbers[i];
          currentY = numbers[i + 1];
        }
        break;
      case 'H':
        for (final x in numbers) {
          path.lineTo(x, currentY);
          currentX = x;
        }
        break;
      case 'V':
        for (final y in numbers) {
          path.lineTo(currentX, y);
          currentY = y;
        }
        break;
      case 'C':
        for (var i = 0; i + 5 < numbers.length; i += 6) {
          path.cubicTo(
            numbers[i],
            numbers[i + 1],
            numbers[i + 2],
            numbers[i + 3],
            numbers[i + 4],
            numbers[i + 5],
          );
          currentX = numbers[i + 4];
          currentY = numbers[i + 5];
        }
        break;
      case 'Z':
        path.close();
        break;
    }
  }
  return path;
}

/// skill-outline 的描边部分（两条横线与星芒）。
const List<String> _skillStrokePaths = <String>[
  'M4.57788 5.77124H10.7029',
  'M4.57788 8.89819H7.91879',
  'M12.0051 15.1056C12.0051 13.6395 10.8166 12.451 9.35059 12.451'
      'C10.8166 12.451 12.0051 11.2626 12.0051 9.79651'
      'C12.0051 11.2626 13.1936 12.451 14.6597 12.451'
      'C13.1936 12.451 12.0051 13.6395 12.0051 15.1056Z',
];

/// skill-outline 的填充部分（纸张轮廓）。
const List<String> _skillFillPaths = <String>[
  'M12.1404 1.19446C12.9442 1.19446 13.6404 1.81999 13.6404 2.64465'
      'V8.89856H12.6404V2.64465C12.6404 2.42015 12.4411 2.19446 12.1404 2.19446'
      'H3.14038C2.83968 2.19446 2.64038 2.42015 2.64038 2.64465'
      'V13.0929C2.64082 13.3172 2.84001 13.5421 3.14038 13.5421'
      'H8.88159V14.5421H3.14038C2.33675 14.5421 1.6408 13.9172 1.64038 13.0929'
      'V2.64465C1.64038 1.81999 2.33651 1.19446 3.14038 1.19446H12.1404Z',
];

/// inspect-outline 的三条描边路径。
const List<String> _inspectPaths = <String>[
  'M4.67398 4.25061L1.36094 7.86484C1.29085 7.9413 1.29085 8.05866 1.36094 8.13513'
      'L4.67398 11.7494',
  'M11.3262 4.25061L14.6392 7.86484C14.7093 7.9413 14.7093 8.05866 14.6392 8.13513'
      'L11.3262 11.7494',
  'M9.56222 3.62573L6.43774 12.3743',
];
