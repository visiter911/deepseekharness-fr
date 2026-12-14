/// 账号通知：原版 @deepseek-ai/dsh-client-ui-account-notifications（client 侧 7 文件 543 行）。
///
/// 原版形状（逐条照抄，标注出处）：
///   * src/client/index.ts:64-67 —— 整块只挂在 settings.launcher.notifications
///     这一个 slot 上，父级是账号菜单（AccountMenu.tsx:60-62），父级给 active
///     （= 已登录 && 不在 onboarding）与 openAccount。
///   * src/client/AccountNotifications.tsx:29-30 —— active 才画栈，否则整块不画。
///   * src/client/AccountNotifications.tsx:78-96 —— 栈：先按 displayUntil 过滤，
///     再按服务端顺序逐张画，depth 就是数组下标。
///   * src/client/AccountNotifications.tsx:99-175 —— 一张卡：只有 depth 0 是前台，
///     独占交互与上报；更深的卡绝对定位、裁切、不接收指针事件。
///   * src/client/AccountNotifications.module.css:1-14 —— 尺寸/间距/圆角/字号/投影全部字面 px。
///   * src/client/notification-controller.ts:1-248 —— 轮询、上报、过期、语言切换生命周期。
///   * src/client/notice-transition.ts:9-34 —— 关闭后存活卡片从旧矩形补间（250ms）。
///
/// 数据形状照宿主 @deepseek-ai/dsh-deepseek-account/src/types.ts:73-99 与
/// src/notifications.ts:6-31 的 zod 校验；字段名是服务端下发的
/// created_at / display_until / next_poll_after，本客户端照抄这三个线上名。
///
/// 原版没有「未读角标」，也没有「标记已读」按钮：消费由服务端拥有，客户端只上报
/// displayed / cta_clicked / dismissed 三种事件（types.ts:74-75）。
/// 因此本文件只提供「还能显示几条」这个派生量（accountNoticeUnreadCount），
/// 不新增任何角标 UI —— 见报告「阻塞 / 未做」。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../dsh/icons.dart';
import '../dsh/theme.dart';
import 'motion.dart';

// ---------------------------------------------------------------- 线上协议常量

/// 轮询初始间隔，原版 config.ts:11 的 schema 默认值（毫秒）。
///
/// 之后每次读成功都会换成服务端给的 next_poll_after（秒）。
const int kAccountNotificationPollIntervalMs = 600000;

/// next_poll_after 的上界：原版 notifications.ts:21 的
/// max(2_147_483_647 / 1_000) 秒，换成毫秒正好是浏览器定时器上限。
const double kAccountNotificationMaxPollSeconds = 2147483.647;

/// 通知内容里可选业务数据（原版 types.ts:92 的 data?: JsonValue）。
typedef AccountNotificationData = Object?;

/// 交互事件，取值即线上字符串（原版 types.ts:74-75）。
///
/// 原版是字符串联合 displayed | cta_clicked | dismissed，上报时原样进请求体
/// （protocol.ts:160 的 type: event）。
enum AccountNotificationEvent {
  /// 前台卡片已经真的画出来过一帧。
  displayed('displayed'),

  /// 用户点了卡上任意一个非 dismiss 动作。
  ctaClicked('cta_clicked'),

  /// 用户显式关闭了卡片。
  dismissed('dismissed');

  const AccountNotificationEvent(this.wire);

  /// 线上字符串。
  final String wire;
}

/// 动作视觉档位（原版 types.ts:79 的 style: primary | secondary）。
enum AccountNotificationActionStyle {
  /// 实心按钮。
  primary('primary'),

  /// 描边按钮。
  secondary('secondary');

  const AccountNotificationActionStyle(this.wire);

  /// 线上字符串。
  final String wire;
}

/// 动作去向（原版 types.ts:80 的闭集联合）。
sealed class AccountNotificationTarget {
  const AccountNotificationTarget();

  /// 从线上 JSON 解；未知 type 返回 null（原版 zod discriminatedUnion 判失败）。
  static AccountNotificationTarget? tryParse(Object? raw) {
    if (raw is! Map) return null;
    switch (raw['type']) {
      case 'app_route':
        // 原版 name 被 literal 锁成 'account'，别值一律解析失败。
        return raw['name'] == 'account' ? const AccountRouteTarget() : null;
      case 'dismiss':
        return const AccountDismissTarget();
    }
    return null;
  }

  /// 线上用的 JSON。
  Map<String, Object?> toJson();
}

/// type: app_route / name: account：打开账号设置路由，通知保留。
///
/// 原版 AccountNotifications.tsx:165 的 case 'app_route': onOpenAccount()。
final class AccountRouteTarget extends AccountNotificationTarget {
  const AccountRouteTarget();

  @override
  Map<String, Object?> toJson() => const <String, Object?>{
    'type': 'app_route',
    'name': 'account',
  };

  @override
  bool operator ==(Object other) => other is AccountRouteTarget;

  @override
  int get hashCode => 0x726f7574; // 'rout'
}

/// type: dismiss：关闭卡片。
///
/// 原版 AccountNotifications.tsx:166 的 case 'dismiss': dismissNotice(...)。
final class AccountDismissTarget extends AccountNotificationTarget {
  const AccountDismissTarget();

  @override
  Map<String, Object?> toJson() => const <String, Object?>{'type': 'dismiss'};

  @override
  bool operator ==(Object other) => other is AccountDismissTarget;

  @override
  int get hashCode => 0x6469736d; // 'dism'
}

/// 卡片上的一个动作（原版 types.ts:77-81 的 AccountNotificationAction）。
@immutable
class AccountNotificationAction {
  const AccountNotificationAction({
    required this.label,
    required this.style,
    required this.target,
  });

  /// 按钮文案，服务端已按语言本地化好
  /// （原版 locales.ts:1 的注释：notification content is server-localized）。
  final String label;

  /// primary 画成实心按钮，secondary 画成描边按钮
  /// （原版 AccountNotifications.tsx:161 的 variant 二选一）。
  final AccountNotificationActionStyle style;

  /// 点击去向。
  final AccountNotificationTarget target;

  /// 从线上 JSON 解一个动作；不合规返回 null。
  static AccountNotificationAction? tryParse(Object? raw) {
    if (raw is! Map) return null;
    final Object? label = raw['label'];
    if (label is! String) return null;
    // 原版 style 是 z.enum，别值判失败（不是退化成 secondary）。
    AccountNotificationActionStyle? style;
    for (final AccountNotificationActionStyle value
        in AccountNotificationActionStyle.values) {
      if (value.wire == raw['style']) style = value;
    }
    if (style == null) return null;
    final AccountNotificationTarget? target =
        AccountNotificationTarget.tryParse(raw['target']);
    if (target == null) return null;
    return AccountNotificationAction(
      label: label,
      style: style,
      target: target,
    );
  }

  /// 线上 JSON（与 notifications.ts:6-13 的 action schema 同形）。
  Map<String, Object?> toJson() => <String, Object?>{
    'label': label,
    'style': style.wire,
    'target': target.toJson(),
  };

  @override
  bool operator ==(Object other) =>
      other is AccountNotificationAction &&
      other.label == label &&
      other.style == style &&
      other.target == target;

  @override
  int get hashCode => Object.hash(label, style, target);
}

/// 一条通知（原版 types.ts:83-93 的 AccountNotification）。
@immutable
class AccountNotice {
  const AccountNotice({
    required this.id,
    required this.createdAt,
    required this.displayUntil,
    required this.title,
    required this.body,
    required this.actions,
    this.data,
  });

  /// 稳定身份，跨设备、跨登录、跨语言都不变（原版 types.ts:72-73）。
  final String id;

  /// 服务端创建时间（ISO 8601 带时区），本客户端只透传不展示。
  final String createdAt;

  /// 展示截止时间；null 表示永不过期（原版 types.ts:86-87）。
  final String? displayUntil;

  /// 标题。
  final String title;

  /// 正文。
  final String body;

  /// 动作（可能为空）。
  final List<AccountNotificationAction> actions;

  /// 可选业务数据，与本地化文案独立保留（原版 types.ts:91-92）。
  final AccountNotificationData data;

  /// 从线上 JSON 解一条；字段不合规返回 null。
  ///
  /// 对照原版 notifications.ts:15-19 的 zod schema：外层 safeParse 失败时原版是
  /// 「跳过这一条并打日志」（:56-65），所以这里返回 null 而不是抛。
  static AccountNotice? tryParse(Object? raw) {
    if (raw is! Map) return null;
    final Object? id = raw['id'];
    final Object? createdAt = raw['created_at'];
    final Object? title = raw['title'];
    final Object? body = raw['body'];
    if (id is! String ||
        createdAt is! String ||
        title is! String ||
        body is! String) {
      return null;
    }
    final Object? displayUntil = raw['display_until'];
    if (displayUntil != null && displayUntil is! String) return null;
    // created_at 是 z.iso.datetime({offset:true})：解析不了就是不合规。
    if (accountNoticeTimestamp(createdAt) == null) return null;
    if (displayUntil is String &&
        accountNoticeTimestamp(displayUntil) == null) {
      return null;
    }
    final Object? actions = raw['actions'];
    if (actions is! List) return null;
    final List<AccountNotificationAction> parsed =
        <AccountNotificationAction>[];
    for (final Object? item in actions) {
      final AccountNotificationAction? action =
          AccountNotificationAction.tryParse(item);
      // 单条动作不合规就让整条通知不合规（原版 actions 是 z.array(action)）。
      if (action == null) return null;
      parsed.add(action);
    }
    return AccountNotice(
      id: id,
      createdAt: createdAt,
      displayUntil: displayUntil as String?,
      title: title,
      body: body,
      actions: List<AccountNotificationAction>.unmodifiable(parsed),
      data: raw['data'],
    );
  }

  /// 只换本地化文案，保留身份与业务数据。
  ///
  /// 原版 notification-controller.ts:129 的 {...notice, title, body, actions}。
  AccountNotice withCopy({
    required String title,
    required String body,
    required List<AccountNotificationAction> actions,
  }) => AccountNotice(
    id: id,
    createdAt: createdAt,
    displayUntil: displayUntil,
    title: title,
    body: body,
    actions: actions,
    data: data,
  );

  /// 线上 JSON，字段序固定（用于 accountNoticeJsonEqual 的等价比较）。
  Map<String, Object?> toJson() => <String, Object?>{
    'id': id,
    'created_at': createdAt,
    'display_until': displayUntil,
    'title': title,
    'body': body,
    'actions': <Object?>[
      for (final AccountNotificationAction action in actions) action.toJson(),
    ],
    'data': data,
  };

  @override
  bool operator ==(Object other) =>
      other is AccountNotice &&
      other.id == id &&
      other.createdAt == createdAt &&
      other.displayUntil == displayUntil &&
      other.title == title &&
      other.body == body &&
      accountNoticeSameActions(other.actions, actions) &&
      other.data == data;

  @override
  int get hashCode => Object.hash(
    id,
    createdAt,
    displayUntil,
    title,
    body,
    actions.length,
    data,
  );
}

/// 两组动作是否逐项相等。
bool accountNoticeSameActions(
  List<AccountNotificationAction> a,
  List<AccountNotificationAction> b,
) {
  if (a.length != b.length) return false;
  for (int i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

/// 一次读的结果（原版 types.ts:95-99 的 AccountNotificationBatch）。
@immutable
class AccountNotificationBatch {
  const AccountNotificationBatch({
    required this.nextPollAfterSeconds,
    required this.notifications,
  });

  /// 下一次查询的延迟（秒，正数），上界见 kAccountNotificationMaxPollSeconds。
  final double nextPollAfterSeconds;

  /// 服务端顺序的未消费通知。
  final List<AccountNotice> notifications;

  /// 从线上 JSON 解一批。
  ///
  /// 外层信封不合规返回 null（原版 notifications.ts:55 的 parse 直接抛，
  /// 控制器 notification-controller.ts:168-172 捕获后保留卡片、下一轮重试）；
  /// 单条不合规只跳过那一条（:56-65）。
  static AccountNotificationBatch? tryParse(Object? raw) {
    if (raw is! Map) return null;
    final Object? next = raw['next_poll_after'];
    if (next is! num ||
        next <= 0 ||
        next > kAccountNotificationMaxPollSeconds) {
      return null;
    }
    final Object? list = raw['notifications'];
    if (list is! List) return null;
    final List<AccountNotice> notices = <AccountNotice>[];
    for (final Object? entry in list) {
      final AccountNotice? notice = AccountNotice.tryParse(entry);
      if (notice == null) continue;
      notices.add(notice);
    }
    return AccountNotificationBatch(
      nextPollAfterSeconds: next.toDouble(),
      notifications: List<AccountNotice>.unmodifiable(notices),
    );
  }
}

// ---------------------------------------------------------------- 文案

/// 本地化的控件文案：原版 locales.ts:1-16 只有 close 一条。
///
/// 通知标题/正文/按钮文案都由服务端按语言下发（locales.ts:1 的注释），
/// 所以这里只有关闭按钮的无障碍名。
@immutable
class AccountNotificationStrings {
  const AccountNotificationStrings({required this.close});

  /// 中文（原版 locales.ts:4 的 zh = { close: '关闭' }）。
  static const AccountNotificationStrings zh = AccountNotificationStrings(
    close: '关闭',
  );

  /// 英文（原版 locales.ts:2 的 en = { close: 'Close' }）。
  static const AccountNotificationStrings en = AccountNotificationStrings(
    close: 'Close',
  );

  /// 关闭按钮的 aria-label。
  final String close;
}

/// slot 标题（原版 locale/zh.json:3 的 meta.title）。
///
/// 原版这个包的中文只有两条文案：dictionary 里的 close 与 locale 清单里的
/// meta.title。标题不参与卡片渲染，仅在此登记以便接线方取用。
const String kAccountNotificationsTitleZh = '账号通知';

/// 槽位名：原版 index.ts:64-65 的 settings.launcher.notifications。
const String kAccountNotificationsSlot = 'settings.launcher.notifications';

// ---------------------------------------------------------------- 时间语义

/// 解析 ISO 时间戳，返回毫秒；解析不了返回 null。
///
/// 原版用 Date.parse（AccountNotifications.tsx:45、notification-controller.ts:94），
/// 它对不合法的串返回 NaN。Dart 侧 DateTime.tryParse 给出同样的「解析不了」语义。
int? accountNoticeTimestamp(String value) =>
    DateTime.tryParse(value)?.millisecondsSinceEpoch;

/// 是否已经不能再显示（原版 notification-controller.ts:92-97 的 expired）。
///
/// displayUntil 为 null 时永不过期；解析不了的时间戳不算过期
/// （原版注释：An unparsable timestamp is not evidence of expiry）。
bool accountNoticeExpired(String? displayUntil, int atMilliseconds) {
  if (displayUntil == null) return false;
  final int? expires = accountNoticeTimestamp(displayUntil);
  if (expires == null) return false;
  return expires <= atMilliseconds;
}

/// 是否还可以显示（原版 AccountNotifications.tsx:43-48 的 live，与上面同口径）。
bool accountNoticeLive(String? displayUntil, int nowMilliseconds) {
  if (displayUntil == null) return true;
  final int? expires = accountNoticeTimestamp(displayUntil);
  if (expires == null) return true;
  return expires > nowMilliseconds;
}

/// 还能显示的条数（原版 AccountNotifications.tsx:90 的 liveNotices）。
///
/// 原版没有任何「未读角标」：它的「还有几条没消费」就等于栈里还画得出来的
/// 卡片数，由 liveNotices 一次性算出来后直接 map 成卡片。这里把同一个过滤
/// 抽成函数，便于核对数量，不引入新 UI。
int accountNoticeUnreadCount(
  List<AccountNotice> notices, {
  int? nowMilliseconds,
}) {
  final int now = nowMilliseconds ?? DateTime.now().millisecondsSinceEpoch;
  int count = 0;
  for (final AccountNotice notice in notices) {
    if (accountNoticeLive(notice.displayUntil, now)) count++;
  }
  return count;
}

/// 两条通知是否完全相同。
///
/// 原版 notification-controller.ts:114-116 用
/// JSON.stringify(notice) === JSON.stringify(current[index]) 比较；
/// 这里用同一份线上字段序编码后再比，语义一致：标题/正文/动作/data 任意一处
/// 变了就要重新发布。
bool accountNoticeJsonEqual(AccountNotice a, AccountNotice b) =>
    jsonEncode(a.toJson()) == jsonEncode(b.toJson());

// ---------------------------------------------------------------- 生命周期控制器

/// 一次轮询周期；被替换之后旧请求不能再发布、也不能再安排下一轮
/// （原版 notification-controller.ts:81-85 的 NotificationPoll）。
class _NotificationPoll {
  _NotificationPoll(this.intervalMs);

  double intervalMs;
  Timer? timer;
}

/// 控制器协作者与时间参数（原版 notification-controller.ts:27-51）。
@immutable
class AccountNotificationControllerOptions {
  const AccountNotificationControllerOptions({
    required this.read,
    required this.readContent,
    required this.reportEvent,
    required this.publish,
    this.pollIntervalMs = kAccountNotificationPollIntervalMs,
    this.locale = 'zh',
  });

  /// 每次轮询的初始延迟（毫秒），成功读到服务端给出的新值后会被替换。
  final int pollIntervalMs;

  /// 控制器启动时生效的界面语言。
  final String locale;

  /// 读当前已登录账号的未消费通知；没有登录时返回 null。
  final Future<AccountNotificationBatch?> Function(String locale) read;

  /// 只查已有卡片的新语言文案，不改变消费。
  final Future<AccountNotice?> Function(String id, String locale) readContent;

  /// 上报一次交互；账号变了或已登出时返回 false。
  final Future<bool> Function(String id, AccountNotificationEvent event)
  reportEvent;

  /// 发布新快照；顺序是前到后，空列表表示没有卡片。
  final void Function(List<AccountNotice> notices) publish;
}

/// 账号通知的生命周期：同时只保留一个前台卡片栈、同时只允许一次读在飞、
/// display / 动作点击 / 关闭三种上报互相独立
/// （原版 notification-controller.ts:1-19 的模块说明）。
class AccountNotificationController {
  AccountNotificationController(this.options) : _locale = options.locale;

  /// 协作者与时间参数。
  final AccountNotificationControllerOptions options;

  Object? _scope;
  String _locale;
  int _contentGeneration = 0;

  /// 已发布到侧栏的通知，包含「画的那一刻才检查」的过期判定。
  List<AccountNotice> _current = <AccountNotice>[];

  _NotificationPoll? _poll;

  /// 已经在屏上的卡片报过的通知，保证同一挂载不会报两次 displayed
  /// （原版 notification-controller.ts:111-112）。
  final Set<String> _reported = <String>{};

  /// 当前已发布的快照（顺序 = 服务端顺序，第一条是前台）。
  List<AccountNotice> get notices => List<AccountNotice>.unmodifiable(_current);

  /// 是否处在已登录生命周期里。
  bool get active => _scope != null;

  /// 记录并发布；与上一次完全相同就不发布
  /// （原版 notification-controller.ts:113-121）。
  void _setCurrent(List<AccountNotice> notices) {
    if (notices.length == _current.length) {
      bool same = true;
      for (int i = 0; i < notices.length; i++) {
        if (!accountNoticeJsonEqual(notices[i], _current[i])) {
          same = false;
          break;
        }
      }
      if (same) return;
    }
    final Set<String> retained = <String>{
      for (final AccountNotice notice in notices) notice.id,
    };
    _reported.removeWhere((String id) => !retained.contains(id));
    _current = notices;
    options.publish(List<AccountNotice>.unmodifiable(notices));
  }

  List<AccountNotice> _liveNow() {
    final int at = DateTime.now().millisecondsSinceEpoch;
    return <AccountNotice>[
      for (final AccountNotice notice in _current)
        if (!accountNoticeExpired(notice.displayUntil, at)) notice,
    ];
  }

  /// 把一批读结果套到当前卡片上：前台卡片只要还没被关掉、还没过期就留着，
  /// 其余仍存活的候选按服务端顺序排在后面
  /// （原版 notification-controller.ts:126-140）。
  void _apply(AccountNotificationBatch batch, bool preserveCopy) {
    final List<AccountNotice> notifications = <AccountNotice>[];
    for (final AccountNotice notice in batch.notifications) {
      AccountNotice? previous;
      if (preserveCopy) {
        for (final AccountNotice value in _current) {
          if (value.id == notice.id) {
            previous = value;
            break;
          }
        }
      }
      notifications.add(
        previous == null
            ? notice
            : notice.withCopy(
                title: previous.title,
                body: previous.body,
                actions: previous.actions,
              ),
      );
    }
    AccountNotice? retained;
    if (_current.isNotEmpty && _reported.contains(_current.first.id)) {
      retained = _current.first;
      for (final AccountNotice notice in notifications) {
        if (notice.id == _current.first.id) {
          retained = notice;
          break;
        }
      }
    }
    final int at = DateTime.now().millisecondsSinceEpoch;
    final List<AccountNotice> candidates = <AccountNotice>[
      for (final AccountNotice notice in notifications)
        if (!accountNoticeExpired(notice.displayUntil, at)) notice,
    ];
    if (retained != null && !accountNoticeExpired(retained.displayUntil, at)) {
      _setCurrent(<AccountNotice>[
        retained,
        for (final AccountNotice notice in candidates)
          if (notice.id != retained.id) notice,
      ]);
    } else {
      _setCurrent(candidates);
    }
  }

  /// 语言切换后只刷新仍属于本账号、本语言的卡片；失败保留旧文案
  /// （原版 notification-controller.ts:143-156）。
  Future<void> _refreshContent() async {
    final Object? scopeAtCall = _scope;
    if (scopeAtCall == null || _current.isEmpty) return;
    final int generation = ++_contentGeneration;
    final String requestedLocale = _locale;
    final List<AccountNotice?> updates = <AccountNotice?>[];
    for (final AccountNotice notice in _current) {
      try {
        updates.add(await options.readContent(notice.id, requestedLocale));
      } catch (_) {
        // 单条失败就保留该条旧文案（原版 allSettled 后只合并 fulfilled 的）。
        updates.add(null);
      }
      if (_scope != scopeAtCall || generation != _contentGeneration) return;
    }
    _setCurrent(<AccountNotice>[
      for (final AccountNotice notice in _current)
        _updatedCopy(notice, updates),
    ]);
  }

  AccountNotice _updatedCopy(
    AccountNotice notice,
    List<AccountNotice?> updates,
  ) {
    for (final AccountNotice? update in updates) {
      if (update != null && update.id == notice.id) {
        return notice.withCopy(
          title: update.title,
          body: update.body,
          actions: update.actions,
        );
      }
    }
    return notice;
  }

  /// 跑一次读；失败保留卡片并在下一轮重试；被替换或登出则丢弃迟到的回包
  /// （原版 notification-controller.ts:164-181）。
  Future<void> _runRead(_NotificationPoll pollAtRead) async {
    final String requestedLocale = _locale;
    AccountNotificationBatch? batch;
    try {
      batch = await options.read(requestedLocale);
    } catch (_) {
      if (!identical(_poll, pollAtRead)) return;
      batch = null;
    }
    if (!identical(_poll, pollAtRead)) return;
    if (batch != null) {
      pollAtRead.intervalMs = batch.nextPollAfterSeconds * 1000;
      _apply(batch, requestedLocale != _locale);
      if (requestedLocale != _locale) await _refreshContent();
    }
    if (!identical(_poll, pollAtRead)) return;
    pollAtRead.timer = Timer(
      Duration(microseconds: (pollAtRead.intervalMs * 1000).round()),
      () => unawaited(_runRead(pollAtRead)),
    );
  }

  void _stopPolling() {
    _poll?.timer?.cancel();
    _poll = null;
  }

  Future<void> _restartPolling() {
    _stopPolling();
    final _NotificationPoll poll = _NotificationPoll(
      options.pollIntervalMs.toDouble(),
    );
    _poll = poll;
    return _runRead(poll);
  }

  /// 每次交互只尝试上报一次；失败不改本地状态、也不重试
  /// （原版 notification-controller.ts:194-204）。
  Future<void> _report(String id, AccountNotificationEvent event) async {
    final Object? scopeAtReport = _scope;
    if (scopeAtReport == null) return;
    if (_current.isEmpty || _current.first.id != id) return;
    if (event == AccountNotificationEvent.displayed && _reported.contains(id)) {
      return;
    }
    if (event == AccountNotificationEvent.displayed) _reported.add(id);
    try {
      await options.reportEvent(id, event);
    } catch (_) {
      // 上报失败保留本地状态（原版只打日志，不弹错、不回滚）。
    }
  }

  void _endLifecycle() {
    if (_scope == null) return;
    _stopPolling();
    _scope = null;
    _contentGeneration++;
    _reported.clear();
    _setCurrent(<AccountNotice>[]);
  }

  /// 开始已登录生命周期，并立刻读一次、重启轮询。
  ///
  /// 重复进入会保留卡片；凭据或连接变化由调用方 end()。
  void begin() {
    _scope ??= Object();
    unawaited(_restartPolling());
  }

  /// 结束生命周期：停轮询、清空卡片、忽略迟到的上报结果。
  void end() => _endLifecycle();

  /// 立刻重读一次并重启轮询，保留卡片。
  Future<void> refresh() async {
    if (_scope == null) return;
    await _restartPolling();
  }

  /// 换语言刷新现有卡片，保留顺序与消费状态；语言没变就一个请求都不发。
  Future<void> setLocale(String value) async {
    if (value == _locale) return;
    _locale = value;
    _contentGeneration++;
    await _refreshContent();
  }

  /// 前台卡片真的画出来了一帧。
  void shown(String id) {
    _setCurrent(_liveNow());
    if (_current.isEmpty || _current.first.id != id) return;
    unawaited(_report(id, AccountNotificationEvent.displayed));
  }

  /// 前台卡片的非 dismiss 动作被点了；上报但不关卡片。
  void ctaClicked(String id) {
    _setCurrent(_liveNow());
    if (_current.isEmpty || _current.first.id != id) return;
    unawaited(_report(id, AccountNotificationEvent.ctaClicked));
  }

  /// 用户显式关闭前台卡片：只报 dismissed，然后把这张从栈里去掉、下一张补位。
  void dismiss(String id) {
    _setCurrent(_liveNow());
    if (_current.isEmpty || _current.first.id != id) return;
    unawaited(_report(id, AccountNotificationEvent.dismissed));
    final int at = DateTime.now().millisecondsSinceEpoch;
    _setCurrent(<AccountNotice>[
      for (final AccountNotice notice in _current.skip(1))
        if (!accountNoticeExpired(notice.displayUntil, at)) notice,
    ]);
  }

  /// 丢掉定时器（宿主销毁时调用；end() 之外不会自动发生）。
  void dispose() => _stopPolling();
}

// ---------------------------------------------------------------- 尺寸（逐条取字面 px）

/// 栈的最大宽度：.stack { max-width: 280px }（AccountNotifications.module.css:3）。
const double kAccountNoticeStackMaxWidth = 280.0;

/// 卡片内边距：.card { padding: 20px }（css:4）。
const double kAccountNoticeCardPadding = 20.0;

/// 卡片圆角：.card { border-radius: 16px }（css:4）。
const double kAccountNoticeCardRadius = 16.0;

/// 卡片字号：.card { font-size: 14px }（css:4）。
///
/// 原版这里写的是字面 14px，不是 var(--dsh-content-font-size)，
/// 所以本客户端不接字号轴，与 CSS 保持同源。
const double kAccountNoticeFontSize = 14.0;

/// 卡片行高：.card { line-height: 22px }（css:4）。
const double kAccountNoticeLineHeight = 22.0;

/// 标题行高：.title { line-height: 20px }（css:11）。
const double kAccountNoticeTitleLineHeight = 20.0;

/// 标题与正文之间的 2px 间隙（.copy { gap: 2px }，css:7）；
/// 标题行内图标与文字之间也是 2px（css:11 的 .title gap）。
const double kAccountNoticeCopyGap = 2.0;

/// 图标 14×14（.icon，css:12）。
const double kAccountNoticeIconSize = 14.0;

/// 图标 margin-top: 1px（.icon，css:12）。
const double kAccountNoticeIconTopMargin = 1.0;

/// 动作区 margin-top: 12px（.actions，css:9）。
const double kAccountNoticeActionsTopMargin = 12.0;

/// 动作区 gap: 8px（.actions，css:9）。
const double kAccountNoticeActionsGap = 8.0;

/// 动作按钮最小高度 28（.action { min-height: 28px }，css:10），对应 Button 的 sm 档。
const double kAccountNoticeActionMinHeight = 28.0;

/// 关闭按钮内容盒 18×18（.close，css:13；CSS 默认 content-box）。
const double kAccountNoticeCloseSize = 18.0;

/// 关闭按钮 padding 4px（.close，css:13）→ 外框 26×26。
const double kAccountNoticeClosePadding = 4.0;

/// 关闭字形 10px（IconCloseOutlineRegular size={10}，tsx:173）。
const double kAccountNoticeCloseGlyphSize = 10.0;

/// 关闭按钮 top/right: 6px（.close，css:13），相对卡片边框盒（不是 padding 盒）。
const double kAccountNoticeCloseInset = 6.0;

/// 每深一层上移 4px（.card 的 translateY(calc(-4px * var(--notice-depth)))，css:4）。
const double kAccountNoticeDepthOffset = 4.0;

/// 每深一层的横向缩放比 252/260（tsx:145 与 css:1-2 的注释）。
const double kAccountNoticeDepthScaleRatio = 252.0 / 260.0;

/// 纵深变换时长 250ms ease-out（.card { transition: transform 250ms ease-out }，css:4）。
const Duration kAccountNoticeTransformDuration = Duration(milliseconds: 250);

/// 图标品牌色：.icon { color: var(--dsw-alias-brand-primary-new-colorprimary-new-color) }（css:12）。
///
/// 该 token 没进 DshPalette，按原版值写常量并注明出处：
/// 亮色 design-platform.css:202 = rgb(65,118,230)（= deepseek-500），
/// 暗色 design-platform.css:354 = deepseek-450 rgb(86,134,254)。
Color accountNoticeIconColor(DshPalette pal) =>
    pal.dark ? DshColors.ds450 : DshColors.ds500;

/// 实心按钮底色：Button.module.css:36-38 的 .primary 用
/// var(--dsw-alias-button-primary-fill) = --dsw-alias-brand-primary：
/// design-platform.css:203 亮色 = neutral-bluish-1000，:355 暗色 = neutral-bluish-50。
Color accountNoticePrimaryFill(DshPalette pal) =>
    pal.dark ? DshColors.nb50 : DshColors.nb1000;

/// 实心按钮文字色：--dsw-alias-label-primary-foreground
/// （design-platform.css:257 亮色 = nb00，:409 暗色 = nb1000）。
Color accountNoticePrimaryLabel(DshPalette pal) =>
    pal.dark ? DshColors.nb1000 : DshColors.nb00;

// ---------------------------------------------------------------- 组件：整块入口

/// 账号通知整块（原版 AccountNotifications.tsx:27-31）。
///
/// 原版从 owner 拿 active（父级 AccountMenu.tsx:61 算出来的
/// signedIn && !desktopOnboardingVisible && !onboarding）、从 hook 拿 notices、
/// 从 locale 拿 close。这里把三者摊成参数，接线方直接传。
class AccountNotifications extends StatelessWidget {
  const AccountNotifications({
    super.key,
    required this.active,
    required this.notices,
    required this.closeLabel,
    required this.onOpenAccount,
    required this.onShown,
    required this.onCtaClicked,
    required this.onDismiss,
  });

  /// 父级账号菜单是否处于「已登录且不在引导」态；false 时整块不画（tsx:29）。
  final bool active;

  /// 控制器发布的通知，顺序即服务端顺序，第一条是前台。
  final List<AccountNotice> notices;

  /// 关闭按钮的无障碍名（locale 的 close）。
  final String closeLabel;

  /// 打开账号设置路由，通知保留（tsx:81-82、:165）。
  final VoidCallback onOpenAccount;

  /// 卡片画完一帧（tsx:83-84）。
  final void Function(String id) onShown;

  /// 前台卡片上任一非 dismiss 动作被点（tsx:85-86）。
  final void Function(String id) onCtaClicked;

  /// 用户关掉前台卡片（tsx:87-88）。
  final void Function(String id) onDismiss;

  @override
  Widget build(BuildContext context) {
    // 原版 active && <AccountNoticeStack .../>：不 active 就是 null，不占位。
    if (!active) return const SizedBox.shrink();
    return AccountNoticeStack(
      notices: notices,
      closeLabel: closeLabel,
      onOpenAccount: onOpenAccount,
      onShown: onShown,
      onCtaClicked: onCtaClicked,
      onDismiss: onDismiss,
    );
  }
}

// ---------------------------------------------------------------- 组件：栈

/// 通知栈：非模态，只有前台那张能上报显示、能被关闭
/// （原版 AccountNoticeStack，tsx:78-96）。
class AccountNoticeStack extends StatelessWidget {
  const AccountNoticeStack({
    super.key,
    required this.notices,
    required this.closeLabel,
    required this.onOpenAccount,
    required this.onShown,
    required this.onCtaClicked,
    required this.onDismiss,
  });

  /// 服务端顺序的通知。
  final List<AccountNotice> notices;

  /// 关闭按钮的无障碍名。
  final String closeLabel;

  /// 打开账号设置路由。
  final VoidCallback onOpenAccount;

  /// 前台卡片画完一帧。
  final void Function(String id) onShown;

  /// 前台卡片动作被点。
  final void Function(String id) onCtaClicked;

  /// 前台卡片被关。
  final void Function(String id) onDismiss;

  @override
  Widget build(BuildContext context) {
    final DshPalette pal = DshPalette.of(context);
    final int now = DateTime.now().millisecondsSinceEpoch;
    final List<AccountNotice> live = <AccountNotice>[
      for (final AccountNotice notice in notices)
        if (accountNoticeLive(notice.displayUntil, now)) notice,
    ];
    // 原版空栈是一个 position:relative; width:100%; max-width:280px 的零高盒子
    // （css:3 的 .stack），画不出任何东西；这里用零尺寸占位，视觉等价。
    if (live.isEmpty) return const SizedBox.shrink();
    // .stack { position: relative; width: 100%; max-width: 280px }（css:3）：
    // 可用宽度大于 280 时盒子就是 280 宽并左对齐（block 盒的自然行为）。
    // Align 在外层给宽松约束，ConstrainedBox 才是那个 max-width 盒子。
    return Align(
      alignment: Alignment.topLeft,
      heightFactor: 1.0,
      child: ConstrainedBox(
        constraints: const BoxConstraints(
          maxWidth: kAccountNoticeStackMaxWidth,
        ),
        child: Stack(
          clipBehavior: Clip.none,
          children: <Widget>[
            // 更深的卡先画：原版 z-index: calc(0 - depth) 让越深的越靠后
            // （css:4），且它们都是 position:absolute; inset:0（css:5）。
            for (int depth = live.length - 1; depth >= 1; depth--)
              Positioned.fill(
                child: _NoticeCard(
                  key: ValueKey<String>(live[depth].id),
                  notice: live[depth],
                  depth: depth,
                  palette: pal,
                  closeLabel: closeLabel,
                  onOpenAccount: onOpenAccount,
                  onShown: onShown,
                  onCtaClicked: onCtaClicked,
                  onDismiss: onDismiss,
                ),
              ),
            // 前台卡参与布局：栈的高度由它决定（css:1-2 的注释）。
            _NoticeCard(
              key: ValueKey<String>(live.first.id),
              notice: live.first,
              depth: 0,
              palette: pal,
              closeLabel: closeLabel,
              onOpenAccount: onOpenAccount,
              onShown: onShown,
              onCtaClicked: onCtaClicked,
              onDismiss: onDismiss,
            ),
          ],
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------- 组件：一张卡

class _NoticeCard extends StatefulWidget {
  const _NoticeCard({
    super.key,
    required this.notice,
    required this.depth,
    required this.palette,
    required this.closeLabel,
    required this.onOpenAccount,
    required this.onShown,
    required this.onCtaClicked,
    required this.onDismiss,
  });

  final AccountNotice notice;
  final int depth;
  final DshPalette palette;
  final String closeLabel;
  final VoidCallback onOpenAccount;
  final void Function(String id) onShown;
  final void Function(String id) onCtaClicked;
  final void Function(String id) onDismiss;

  @override
  State<_NoticeCard> createState() => _NoticeCardState();
}

class _NoticeCardState extends State<_NoticeCard> {
  bool _reported = false;

  bool get _foreground => widget.depth == 0;

  @override
  void initState() {
    super.initState();
    if (_foreground) _scheduleShown();
  }

  @override
  void didUpdateWidget(_NoticeCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    // 前台资格可能后天才拿到（前面那张被关掉后本卡补位）。原版 effect 的依赖是
    // [foreground, notice.id, notice.displayUntil, onShown]（tsx:143），
    // 条件变化后重新挂观察者，这里在同样条件下重排一次。
    if (_foreground &&
        (oldWidget.depth != widget.depth ||
            oldWidget.notice.id != widget.notice.id ||
            oldWidget.notice.displayUntil != widget.notice.displayUntil)) {
      _reported = false;
      _scheduleShown();
    }
  }

  /// 等这一帧真的画出来再上报 displayed。
  ///
  /// 原版判据是「卡片有位置、文档可见、且画过一帧」
  /// （tsx:119 的 visible() 加 :54-73 的 afterPaint）。安卓端只可能在前台应用里
  /// 画、也不会被父级 hidden/inert 包住，所以挂载即等于可见；
  /// post-frame 回调对齐「画过一帧」这一半。
  void _scheduleShown() {
    WidgetsBinding.instance.addPostFrameCallback((Duration _) {
      if (!mounted || _reported) return;
      if (!accountNoticeLive(
        widget.notice.displayUntil,
        DateTime.now().millisecondsSinceEpoch,
      )) {
        return;
      }
      _reported = true;
      widget.onShown(widget.notice.id);
    });
  }

  @override
  Widget build(BuildContext context) {
    final DshPalette pal = widget.palette;
    final bool reduce = reduceMotionOf(context);
    final Widget card = _cardTransform(pal, reduce);
    if (_foreground) {
      return SizedBox(width: double.infinity, child: card);
    }
    // 非前台：绝对铺满、裁切、不接收指针事件
    // （.card[data-front=false]，css:5；tsx:144 的 aria-hidden={!foreground}）。
    return ExcludeSemantics(
      child: IgnorePointer(
        child: ClipRRect(
          borderRadius: BorderRadius.circular(kAccountNoticeCardRadius),
          child: card,
        ),
      ),
    );
  }

  /// .card 的 transform：translateY(calc(-4px * depth)) scaleX(252/260^depth)，
  /// transform-origin: center top（css:4）；另有
  /// transition: transform 250ms ease-out，用隐式动画等价实现。
  Widget _cardTransform(DshPalette pal, bool reduce) {
    return TweenAnimationBuilder<double>(
      tween: Tween<double>(end: widget.depth.toDouble()),
      duration: reduce ? Duration.zero : kAccountNoticeTransformDuration,
      curve: Curves.easeOut,
      builder: (BuildContext context, double depth, Widget? child) {
        final double scale = math
            .pow(kAccountNoticeDepthScaleRatio, depth)
            .toDouble();
        return Transform(
          alignment: Alignment.topCenter,
          transform: Matrix4.diagonal3Values(scale, 1.0, 1.0),
          child: Transform.translate(
            offset: Offset(0, -kAccountNoticeDepthOffset * depth),
            child: child,
          ),
        );
      },
      child: _cardSurface(pal),
    );
  }

  Widget _cardSurface(DshPalette pal) {
    return Container(
      width: double.infinity,
      decoration: BoxDecoration(
        // background: var(--dsw-specific-input-major)（css:4）。
        color: pal.inputMajor,
        borderRadius: BorderRadius.circular(kAccountNoticeCardRadius),
        // box-shadow: var(--dsw-elevation-panel)（css:4）
        // = 0.5px 发丝描边 + 两层极淡柔光（gradient-shadow-text.css:33-35；
        // 描边色默认 --dsw-elevation-stroke-color = border-l4，:17）。
        boxShadow: <BoxShadow>[
          BoxShadow(color: pal.borderL4, spreadRadius: 0.5),
          const BoxShadow(
            color: Color(0x08000000),
            blurRadius: 8,
            offset: Offset(0, 3),
          ),
          const BoxShadow(color: Color(0x05000000), blurRadius: 16),
        ],
      ),
      // 关闭按钮按卡片边框盒定位（css:13），所以内容要自带 20px 内边距、
      // 按钮不再吃内边距：两者放进同一个 Stack，各按各的坐标。
      child: Stack(
        clipBehavior: Clip.none,
        children: <Widget>[
          Padding(
            padding: const EdgeInsets.all(kAccountNoticeCardPadding),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                // .title { display:flex; align-items:flex-start; gap:2px;
                //          line-height:20px; font-weight:500 }（css:11）。
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Padding(
                      padding: const EdgeInsets.only(
                        top: kAccountNoticeIconTopMargin,
                      ),
                      child: SizedBox(
                        width: kAccountNoticeIconSize,
                        height: kAccountNoticeIconSize,
                        child: CustomPaint(
                          painter: _NoticeBellPainter(
                            color: accountNoticeIconColor(pal),
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(width: kAccountNoticeCopyGap),
                    Expanded(
                      child: Text(
                        widget.notice.title,
                        // .card 的 color: var(--dsw-alias-label-secondary)（css:4），
                        // .title 自己不覆写颜色。
                        style: TextStyle(
                          fontSize: kAccountNoticeFontSize,
                          height:
                              kAccountNoticeTitleLineHeight /
                              kAccountNoticeFontSize,
                          fontWeight: FontWeight.w500,
                          color: pal.labelSecondary,
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: kAccountNoticeCopyGap),
                // .copy p { margin:0; white-space: pre-wrap }（css:8）：
                // 正文原样保留换行。
                Text(
                  widget.notice.body,
                  style: TextStyle(
                    fontSize: kAccountNoticeFontSize,
                    height: kAccountNoticeLineHeight / kAccountNoticeFontSize,
                    color: pal.labelSecondary,
                  ),
                ),
                if (widget.notice.actions.isNotEmpty) ...<Widget>[
                  const SizedBox(height: kAccountNoticeActionsTopMargin),
                  // .actions { display:flex; flex-wrap:wrap; gap:8px }（css:9）。
                  Wrap(
                    spacing: kAccountNoticeActionsGap,
                    runSpacing: kAccountNoticeActionsGap,
                    children: <Widget>[
                      for (final AccountNotificationAction action
                          in widget.notice.actions)
                        _NoticeActionButton(
                          action: action,
                          palette: pal,
                          onTap: () => _onAction(action),
                        ),
                    ],
                  ),
                ],
              ],
            ),
          ),
          // 关闭按钮恒存在（原版无论有没有动作都画，tsx:173）。
          Positioned(
            top: kAccountNoticeCloseInset,
            right: kAccountNoticeCloseInset,
            child: _NoticeCloseButton(
              palette: pal,
              label: widget.closeLabel,
              onTap: () => widget.onDismiss(widget.notice.id),
            ),
          ),
        ],
      ),
    );
  }

  void _onAction(AccountNotificationAction action) {
    // tsx:163 的 if (action.target.type !== dismiss) onCtaClicked(notice.id)：
    // 业务动作先上报，卡片保留。
    if (action.target is! AccountDismissTarget) {
      widget.onCtaClicked(widget.notice.id);
    }
    switch (action.target) {
      case AccountRouteTarget():
        widget.onOpenAccount();
      case AccountDismissTarget():
        widget.onDismiss(widget.notice.id);
    }
  }
}

/// 动作按钮：Button 的 sm 档 + .action 的换行覆盖。
///
/// 原版 Button.module.css:2-34（sm：height 28、12/18、padding 0 10px、r8）与
/// :36-60（primary 实心 / outline 描边两档），加上
/// AccountNotifications.module.css:10 的 max-width:100%; height:auto;
/// min-height:28px; white-space:normal; overflow-wrap:anywhere。
class _NoticeActionButton extends StatelessWidget {
  const _NoticeActionButton({
    required this.action,
    required this.palette,
    required this.onTap,
  });

  final AccountNotificationAction action;
  final DshPalette palette;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final bool primary = action.style == AccountNotificationActionStyle.primary;
    return GestureDetector(
      onTap: onTap,
      behavior: HitTestBehavior.opaque,
      child: Container(
        constraints: const BoxConstraints(
          minHeight: kAccountNoticeActionMinHeight,
        ),
        // sm 档 padding 是 0 10px（Button.module.css:32），纵向为 0；
        // 高度由 .action 的 height:auto + min-height:28px 决定（css:10），
        // 再用 Center 复刻 Button 的 align-items:center。
        alignment: Alignment.center,
        padding: const EdgeInsets.symmetric(horizontal: 10),
        decoration: BoxDecoration(
          color: primary
              ? accountNoticePrimaryFill(palette)
              : Colors.transparent,
          borderRadius: BorderRadius.circular(DshRadius.sm),
          // .outline 用 0.5px inset 描边（Button.module.css:56-60），
          // 描边色 --dsh-button-outline-color 的兜底色是 border-l3。
          border: primary
              ? null
              : Border.all(color: palette.borderL3, width: 0.5),
        ),
        child: Text(
          action.label,
          textAlign: TextAlign.center,
          style: TextStyle(
            fontSize: 12,
            height: 18 / 12,
            fontWeight: FontWeight.w400,
            color: primary
                ? accountNoticePrimaryLabel(palette)
                : palette.labelPrimary,
          ),
        ),
      ),
    );
  }
}

/// 关闭按钮。
///
/// .close { position:absolute; top:6px; right:6px; 18x18; padding:4px; border:0;
///          background:transparent; color: var(--dsw-alias-label-caption) }（css:13），
/// 字形是 IconCloseOutlineRegular size={10}（tsx:173）。
///
/// .close:focus-visible 的 2px outline（css:14）是桌面键盘焦点环，
/// 触屏没有这个交互，未复刻（见报告「未做」）。
class _NoticeCloseButton extends StatelessWidget {
  const _NoticeCloseButton({
    required this.palette,
    required this.label,
    required this.onTap,
  });

  final DshPalette palette;
  final String label;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    // CSS 内容盒 18x18 加 padding 4（未设 box-sizing）→ 外框 26x26；
    // 字形 10px 居中于内容盒 18px（左右各 4），再加 padding 4 → 距外框 8px；
    // 外框按 top/right = 6 定位在卡片边框盒内（css:13），与 CSS 完全一致。
    return Semantics(
      button: true,
      label: label,
      child: GestureDetector(
        onTap: onTap,
        behavior: HitTestBehavior.opaque,
        child: SizedBox(
          width: kAccountNoticeCloseSize + kAccountNoticeClosePadding * 2,
          height: kAccountNoticeCloseSize + kAccountNoticeClosePadding * 2,
          child: Center(
            child: SizedBox(
              width: kAccountNoticeCloseGlyphSize,
              height: kAccountNoticeCloseGlyphSize,
              child: CustomPaint(
                painter: _NoticeCloseGlyphPainter(color: palette.labelCaption),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------- 两个图标

/// 铃铛图标：原版 tsx:147-151 内联的两条 SVG path（viewBox 0 0 14 14）。
///
/// 第一条是钟体：fill currentColor fillOpacity 0.2 加 stroke currentColor
/// strokeWidth 0.875（tsx:149）；第二条是底座三段线，strokeWidth 0.875（tsx:150）。
/// 两条的 currentColor 由 css:12 的 .icon 决定，即品牌色。
class _NoticeBellPainter extends CustomPainter {
  const _NoticeBellPainter({required this.color});

  final Color color;

  static final Path _body = Path()
    ..moveTo(3.6355, 6.93969)
    ..cubicTo(3.6355, 4.8398, 5.33779, 3.1375, 7.43768, 3.1375)
    ..cubicTo(9.53757, 3.1375, 11.23987, 4.8398, 11.23987, 6.93968)
    ..lineTo(11.23987, 11.363)
    ..lineTo(3.6355, 11.363)
    ..lineTo(3.6355, 6.93969)
    ..close();

  static final Path _base = Path()
    ..moveTo(1.641, 11.3645)
    ..lineTo(12.36, 11.3645)
    ..moveTo(5.053, 13.3095)
    ..lineTo(8.9479, 13.3095)
    ..moveTo(7.4375, 4.27422)
    ..lineTo(7.4375, 2.70137912);

  @override
  void paint(Canvas canvas, Size size) {
    final double s = size.width / 14.0;
    canvas.save();
    canvas.scale(s);
    final Paint stroke = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 0.875
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;
    // fillOpacity 0.2 的钟体填充，再叠 0.875 描边。
    canvas.drawPath(
      _body,
      Paint()
        ..color = color.withValues(alpha: 0.2)
        ..style = PaintingStyle.fill,
    );
    canvas.drawPath(_body, stroke);
    canvas.drawPath(_base, stroke);
    canvas.restore();
  }

  @override
  bool shouldRepaint(_NoticeBellPainter old) => old.color != color;
}

/// 关闭字形：DshIcons.close 的几何（16x16 盒、1.25 描边），
/// 与 IconCloseOutlineRegular 同源（ui-primitives 的 artwork）。
class _NoticeCloseGlyphPainter extends CustomPainter {
  const _NoticeCloseGlyphPainter({required this.color});

  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final double s = size.width / 16.0;
    canvas.save();
    canvas.scale(s);
    final Paint paint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.25
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;
    canvas.drawPath(DshIcons.close, paint);
    canvas.restore();
  }

  @override
  bool shouldRepaint(_NoticeCloseGlyphPainter old) => old.color != color;
}
