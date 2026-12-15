/// 会话列表里的一行。
///
/// 对应 `session/list` 返回的 `items[]`（`api/session-controller/src/types.ts`
/// 的 SessionSummary）：只保留 UI 需要的字段。
class SessionInfo {
  const SessionInfo({
    required this.id,
    required this.updatedAt,
    required this.running,
    required this.blank,
    this.title,
    this.cwd,
    this.parentSessionId,
    this.origin,
    this.delegationDepth = 0,
  });

  final String id;
  final int updatedAt;
  final bool running;
  final bool blank;
  final String? title;
  final String? cwd;

  /// 父会话 id（原版 `SessionSummary.parentId`）。
  ///
  /// 形状逐字照原版 `api-session-controller/src/list.ts:372-382` 的 listFields：
  /// `parentSessionId <- header.parentSession`，且**有值才展开**——原版对「没有」
  /// 的表示是键不存在而不是 null（`client/sessions/service.ts:660` 的
  /// `...(entry.parentSessionId !== undefined ? {parentId: entry.parentSessionId} : {})`）。
  /// 内核侧同一口径见 `dsh-core-cpp/src/session/events.cc:319-321`。
  final String? parentSessionId;

  /// 会话的来源（原版 `SessionSummary.origin`，`SessionOrigin`）。
  ///
  /// 客户端只用到一个取值：`'subagent'`——面包屑的祖先链靠它判断
  /// 「还要不要继续往上走」（`ConversationSession.tsx:89-90`：
  /// `if (summary.origin !== 'subagent') break; cursor = summary.parentId`）。
  /// 顶层会话没有这个键（list.ts:379 的有值才展开）。
  final String? origin;

  /// 委派深度（原版 header 字段 `delegationDepth`，顶层为 0）。
  ///
  /// 内核**总是**输出它（`dsh-core-cpp/src/session/events.cc:329`），
  /// 原版它是 `SessionWireHeader` 的字段而不是 listFields 的键
  /// （`api-session-controller/src/types.ts:443`）。
  final int delegationDepth;

  /// 是否是子智能体会话（原版面包屑判据：`origin === 'subagent'`）。
  bool get isSubagent => origin == 'subagent';

  /// 面包屑上显示的名字（原版 `SessionSummary.displayTitle`）。
  ///
  /// 逐字照原版 `displayTitleOf`（`api-session-controller/src/client/sessions/service.ts:123-130`）：
  ///   1. 有 title 就用 title（**注意是「有值」而不是「非空」**——原版这里判
  ///      `title !== undefined`，与 [label] 的 trim 判空完全是另一条口径）；
  ///   2. 否则用 cwd 的末段（`workspaceTitleOf`，同一 file 名的实现是
  ///      「去掉尾部斜杠后取最后一个分隔符之后的部分」）；
  ///   3. 都没有就回退原始 id。
  ///
  /// 为什么不能直接复用 [label]：label 对 blank 行返回「新会话」并在 title 空串时
  /// 继续往下兜底，那是**侧栏行**的显示口径；面包屑要的是原版 displayTitle 口径
  /// （`ConversationSession.tsx:86` 传的正是 `summary.displayTitle`）。
  String get displayTitle {
    final t = title;
    if (t != null) return t;
    final path = cwd;
    if (path != null && path.isNotEmpty) {
      final trimmed = path.replaceAll(RegExp(r'[/\\]+$'), '');
      final sep = _lastSeparator(trimmed);
      final base = trimmed.substring(sep + 1);
      if (base.isNotEmpty) return base;
    }
    return id;
  }

  static int _lastSeparator(String path) {
    final slash = path.lastIndexOf('/');
    final backslash = path.lastIndexOf('\\');
    return slash > backslash ? slash : backslash;
  }

  /// 列表里显示的名字。
  ///
  /// 空白会话恒为「新会话」—— 原版就是这么做的：`sessionTitle()` 对 blank 行
  /// 返回空串（`dsh-client-ui-workspace/src/client/tree.ts:286-288`），行渲染再
  /// 用 `node.blank ? t('session.new') : …` 换上本地化文案
  /// （`rows/Rows.tsx:54-57`，中文 `'session.new': '新会话'`，locales.ts:13）。
  /// 空白行可能带着 cwd，但那是「准备在哪工作」而不是它的名字，所以**不**走
  /// cwd 末段兜底；否则侧栏会出现一个和文件夹同名的会话行。
  ///
  /// 非空白行保持既有口径（标题 > cwd 末段 > id 尾号），本次改动不碰。
  String get label {
    if (blank) return '新会话';
    final t = title?.trim();
    if (t != null && t.isNotEmpty) return t;
    final path = cwd;
    if (path != null && path.isNotEmpty) {
      final parts = path.split(RegExp(r'[\\/]'));
      final last = parts.where((p) => p.isNotEmpty).lastOrNull ?? path;
      return last;
    }
    return id.substring(id.length > 8 ? id.length - 8 : 0);
  }

  /// 只替换标题 / blank 位的拷贝。
  ///
  /// 两个就地更新的场景：
  ///   * `session/title` 事件只带标题，`session/list` 要到下次刷新才更新，
  ///     所以收到事件时用它就地更新列表项，避免抽屉与顶栏标题滞后；
  ///   * 当前会话一开跑就不再是空白会话（原版 blank = 「没有用户消息」），
  ///     客户端在 `turn/start` 时就清位，否则切走后该会话会被显隐规则藏掉
  ///     （见 DshClient._markSessionStarted 的注释）。
  SessionInfo copyWith({String? title, bool? blank}) {
    return SessionInfo(
      id: id,
      updatedAt: updatedAt,
      running: running,
      blank: blank ?? this.blank,
      title: title ?? this.title,
      cwd: cwd,
      parentSessionId: parentSessionId,
      origin: origin,
      delegationDepth: delegationDepth,
    );
  }

  /// 从 `session/list` 的一项解析。
  factory SessionInfo.fromJson(Map<String, dynamic> json) {
    final projections = json['projections'];
    String? title;
    if (projections is Map) {
      final values = projections['values'];
      if (values is Map) {
        final t = values['title'];
        if (t is String) title = t;
      }
    }
    return SessionInfo(
      id: json['sessionId'] as String? ?? '',
      updatedAt: (json['updatedAt'] as num?)?.toInt() ?? 0,
      running: json['running'] == true,
      blank: json['blank'] == true,
      title: title,
      cwd: json['cwd'] as String?,
      // 血缘三键：内核 SessionList 逐条输出（dsh-core-cpp/src/session/events.cc:319-330）。
      // 原版对 parentSessionId / origin 的口径是「有值才展开」，所以缺失即 null；
      // delegationDepth 则总是存在（顶层为 0）。
      parentSessionId: json['parentSessionId'] as String?,
      origin: json['origin'] as String?,
      delegationDepth: (json['delegationDepth'] as num?)?.toInt() ?? 0,
    );
  }
}

/// 面包屑上的一段（原版 `Breadcrumb`，`ConversationSession.tsx:69-73`）。
class SessionCrumb {
  const SessionCrumb({
    required this.id,
    required this.displayTitle,
    required this.subagent,
  });

  final String id;
  final String displayTitle;

  /// 原版字段名 `subagent`（`summary.origin === 'subagent'`）。
  final bool subagent;

  @override
  bool operator ==(Object other) =>
      other is SessionCrumb &&
      other.id == id &&
      other.displayTitle == displayTitle;

  @override
  int get hashCode => Object.hash(id, displayTitle);
}

/// 由会话列表推出当前会话的祖先链（原版 `deriveAncestry`，
/// `ConversationSession.tsx:75-93`，逐行照抄）。
///
/// 原版逻辑：
/// ```ts
/// let cursor = id
/// while (cursor !== undefined) {
///   if (seen.has(cursor)) break        // 防御环
///   seen.add(cursor)
///   const summary = list.byId[cursor]
///   if (summary === undefined) break   // 列表里没有这一行 -> 停止
///   chain.unshift({ id, displayTitle: summary.displayTitle, subagent: summary.origin === 'subagent' })
///   if (summary.origin !== 'subagent') break   // 非子会话不再往上
///   cursor = summary.parentId
/// }
/// ```
///
/// 三个要点都在这里保留：
///   * 只有 `origin === 'subagent'` 的会话才继续往父级走 —— 顶层会话/普通分支
///     即使 header 里带了 parentSessionId 也停在它自己（原版 :89）；
///   * 从当前往根**倒序**压入（`unshift`），所以返回的是 根 → … → 当前；
///   * 列表里查不到某一行就立刻停止，不用猜。
List<SessionCrumb> deriveSessionAncestry(
  Iterable<SessionInfo> list,
  String id,
) {
  final byId = <String, SessionInfo>{
    for (final s in list) s.id: s,
  };
  final chain = <SessionCrumb>[];
  final seen = <String>{};
  String? cursor = id;
  while (cursor != null) {
    if (!seen.add(cursor)) break;
    final summary = byId[cursor];
    if (summary == null) break;
    chain.insert(
      0,
      SessionCrumb(
        id: summary.id,
        displayTitle: summary.displayTitle,
        subagent: summary.isSubagent,
      ),
    );
    if (!summary.isSubagent) break;
    cursor = summary.parentSessionId;
  }
  return chain;
}

extension _LastOrNull<T> on Iterable<T> {
  T? get lastOrNull => isEmpty ? null : last;
}
