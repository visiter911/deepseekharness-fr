/// 账号通知（原版 dsh-client-ui-account-notifications）的行为证据。
///
/// 原版依据：src/client/AccountNotifications.tsx:27-175、
/// src/client/notification-controller.ts:92-248、src/client/locales.ts:2-4。
/// 钉住这些事：
///   1) 空 / 全部过期时整块不画（tsx:29 的 active 门控 + :90 的 liveNotices）；
///   2) 有通知时画标题、正文、动作，关闭按钮文案来自 locale；
///   3) 未读计数就是「还画得出来的条数」（原版没有独立角标）；
///   4) 控制器：只有前台能上报、dismiss 去掉头张并补位、过期的不进栈。
library;

import 'package:dsh_flutter/ui/account_notifications.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// 固定「现在」，避免测试随真实时间漂移。
const int _now = 1767225600000; // 2026-01-01T00:00:00Z

/// 造一条通知；displayUntil 传 null 表示永不过期。
AccountNotice _notice(
  String id, {
  String title = '标题',
  String body = '正文',
  String? displayUntil,
  List<AccountNotificationAction> actions = const <AccountNotificationAction>[],
}) => AccountNotice(
  id: id,
  createdAt: '2025-12-31T00:00:00Z',
  displayUntil: displayUntil,
  title: title,
  body: body,
  actions: actions,
);

AccountNotificationAction _action(
  String label,
  AccountNotificationTarget target, {
  AccountNotificationActionStyle style =
      AccountNotificationActionStyle.secondary,
}) => AccountNotificationAction(label: label, style: style, target: target);

Widget _host(Widget child) => MaterialApp(
  home: Scaffold(
    body: Align(
      alignment: Alignment.bottomLeft,
      child: SizedBox(width: 320, child: child),
    ),
  ),
);

void main() {
  group('原版文案（locales.ts:2-4 逐字照抄）', () {
    test('关闭按钮只有一条文案：中文「关闭」/ 英文 Close', () {
      expect(AccountNotificationStrings.zh.close, '关闭');
      expect(AccountNotificationStrings.en.close, 'Close');
    });

    test('slot 名与 locale 清单标题', () {
      // index.ts:64-65 的槽位名、locale/zh.json:3 的 meta.title。
      expect(kAccountNotificationsSlot, 'settings.launcher.notifications');
      expect(kAccountNotificationsTitleZh, '账号通知');
    });
  });

  group('过期判定（notification-controller.ts:92-97 与 tsx:43-48）', () {
    test('null 永不过期', () {
      expect(accountNoticeExpired(null, _now), isFalse);
      expect(accountNoticeLive(null, _now), isTrue);
    });

    test('解析不了的时间戳不算过期（原版注释明说）', () {
      expect(accountNoticeExpired('not-a-date', _now), isFalse);
      expect(accountNoticeLive('not-a-date', _now), isTrue);
    });

    test('截止时刻本身算过期（expires <= at）', () {
      expect(accountNoticeExpired('2026-01-01T00:00:00Z', _now), isTrue);
      expect(accountNoticeLive('2026-01-01T00:00:00Z', _now), isFalse);
    });

    test('还没到截止时刻的仍可显示（expires > at）', () {
      expect(accountNoticeExpired('2026-01-02T00:00:00Z', _now), isFalse);
      expect(accountNoticeLive('2026-01-02T00:00:00Z', _now), isTrue);
    });
  });

  group('未读计数（原版 tsx:90 的 liveNotices 过滤口径）', () {
    test('空列表为 0', () {
      expect(
        accountNoticeUnreadCount(
          const <AccountNotice>[],
          nowMilliseconds: _now,
        ),
        0,
      );
    });

    test('永不过期与未到期的都算，已过期的不算', () {
      final List<AccountNotice> notices = <AccountNotice>[
        _notice('a'),
        _notice('b', displayUntil: '2026-01-02T00:00:00Z'),
        _notice('c', displayUntil: '2025-12-31T00:00:00Z'),
      ];
      expect(accountNoticeUnreadCount(notices, nowMilliseconds: _now), 2);
    });

    test('解析不了的时间戳仍计入（与 live() 同口径）', () {
      final List<AccountNotice> notices = <AccountNotice>[
        _notice('a', displayUntil: 'not-a-date'),
      ];
      expect(accountNoticeUnreadCount(notices, nowMilliseconds: _now), 1);
    });
  });

  group('线上 JSON 解析（deepseek-account/src/notifications.ts:15-31）', () {
    test('完整一条照线上字段名解出来', () {
      final AccountNotice? notice = AccountNotice.tryParse(<String, Object?>{
        'id': 'n1',
        'created_at': '2025-12-31T00:00:00Z',
        'display_until': null,
        'title': '标题',
        'body': '正文',
        'actions': <Object?>[
          <String, Object?>{
            'label': '查看',
            'style': 'primary',
            'target': <String, Object?>{'type': 'app_route', 'name': 'account'},
          },
        ],
      });
      expect(notice, isNotNull);
      expect(notice!.id, 'n1');
      expect(notice.displayUntil, isNull);
      expect(
        notice.actions.single.style,
        AccountNotificationActionStyle.primary,
      );
      expect(notice.actions.single.target, isA<AccountRouteTarget>());
    });

    test('缺 title 判不合规（原版 zod 会跳过这一条而不是抛）', () {
      expect(
        AccountNotice.tryParse(<String, Object?>{
          'id': 'n1',
          'created_at': '2025-12-31T00:00:00Z',
          'body': '正文',
          'actions': <Object?>[],
        }),
        isNull,
      );
    });

    test('未知动作 style / 目标 type 判不合规（原版 z.enum 与 discriminatedUnion）', () {
      expect(
        AccountNotificationAction.tryParse(<String, Object?>{
          'label': 'x',
          'style': 'tertiary',
          'target': <String, Object?>{'type': 'dismiss'},
        }),
        isNull,
      );
      expect(
        AccountNotificationAction.tryParse(<String, Object?>{
          'label': 'x',
          'style': 'primary',
          'target': <String, Object?>{'type': 'external'},
        }),
        isNull,
      );
    });

    test('app_route 的 name 必须正好是 account', () {
      expect(
        AccountNotificationTarget.tryParse(<String, Object?>{
          'type': 'app_route',
          'name': 'settings',
        }),
        isNull,
      );
    });

    test('批次：next_poll_after 必须为正且不超过定时器上限', () {
      expect(
        AccountNotificationBatch.tryParse(<String, Object?>{
          'next_poll_after': 0,
          'notifications': <Object?>[],
        }),
        isNull,
      );
      expect(
        AccountNotificationBatch.tryParse(<String, Object?>{
          'next_poll_after': 300,
          'notifications': <Object?>[],
        }),
        isNotNull,
      );
    });

    test('批次里单条不合规只跳过那一条（notifications.ts:56-65）', () {
      final AccountNotificationBatch? batch = AccountNotificationBatch.tryParse(
        <String, Object?>{
          'next_poll_after': 300,
          'notifications': <Object?>[
            <String, Object?>{'id': 'ok', 'broken': true},
            <String, Object?>{
              'id': 'good',
              'created_at': '2025-12-31T00:00:00Z',
              'display_until': null,
              'title': 't',
              'body': 'b',
              'actions': <Object?>[],
            },
          ],
        },
      );
      expect(batch, isNotNull);
      expect(batch!.notifications, hasLength(1));
      expect(batch.notifications.single.id, 'good');
      expect(batch.nextPollAfterSeconds, 300);
    });
  });

  group('渲染：空', () {
    testWidgets('active 为假时整块不画（tsx:29）', (WidgetTester tester) async {
      await tester.pumpWidget(
        _host(
          AccountNotifications(
            active: false,
            notices: <AccountNotice>[_notice('n1', title: '不该出现')],
            closeLabel: AccountNotificationStrings.zh.close,
            onOpenAccount: () {},
            onShown: (String id) {},
            onCtaClicked: (String id) {},
            onDismiss: (String id) {},
          ),
        ),
      );
      await tester.pump();
      expect(find.text('不该出现'), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('通知列表为空时不画任何卡片（tsx:90 过滤后为空）', (WidgetTester tester) async {
      await tester.pumpWidget(
        _host(
          const AccountNotifications(
            active: true,
            notices: <AccountNotice>[],
            closeLabel: '关闭',
            onOpenAccount: _noop,
            onShown: _noopId,
            onCtaClicked: _noopId,
            onDismiss: _noopId,
          ),
        ),
      );
      await tester.pump();
      expect(find.byType(Text), findsNothing);
      expect(find.bySemanticsLabel('关闭'), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('全部过期时也不画（只剩过期卡片等价于空栈）', (WidgetTester tester) async {
      await tester.pumpWidget(
        _host(
          AccountNotifications(
            active: true,
            notices: <AccountNotice>[
              _notice(
                'old',
                title: '过期了',
                displayUntil: '2020-01-01T00:00:00Z',
              ),
            ],
            closeLabel: '关闭',
            onOpenAccount: () {},
            onShown: (String id) {},
            onCtaClicked: (String id) {},
            onDismiss: (String id) {},
          ),
        ),
      );
      await tester.pump();
      expect(find.text('过期了'), findsNothing);
    });
  });

  group('渲染：有通知', () {
    testWidgets('画标题、正文与关闭按钮（locale 的 close）', (WidgetTester tester) async {
      await tester.pumpWidget(
        _host(
          AccountNotifications(
            active: true,
            notices: <AccountNotice>[
              _notice('n1', title: '账号通知标题', body: '这是正文'),
            ],
            closeLabel: AccountNotificationStrings.zh.close,
            onOpenAccount: () {},
            onShown: (String id) {},
            onCtaClicked: (String id) {},
            onDismiss: (String id) {},
          ),
        ),
      );
      await tester.pump();
      expect(find.text('账号通知标题'), findsOneWidget);
      expect(find.text('这是正文'), findsOneWidget);
      expect(find.bySemanticsLabel('关闭'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('多条动作按顺序画出来，文案就是服务端下发的那条', (WidgetTester tester) async {
      await tester.pumpWidget(
        _host(
          AccountNotifications(
            active: true,
            notices: <AccountNotice>[
              _notice(
                'n1',
                actions: <AccountNotificationAction>[
                  _action(
                    '去看看',
                    const AccountRouteTarget(),
                    style: AccountNotificationActionStyle.primary,
                  ),
                  _action('知道了', const AccountDismissTarget()),
                ],
              ),
            ],
            closeLabel: AccountNotificationStrings.zh.close,
            onOpenAccount: () {},
            onShown: (String id) {},
            onCtaClicked: (String id) {},
            onDismiss: (String id) {},
          ),
        ),
      );
      await tester.pump();
      expect(find.text('去看看'), findsOneWidget);
      expect(find.text('知道了'), findsOneWidget);
    });

    testWidgets('只有前台那张能上报 displayed（tsx:108 的 foreground 判定）', (
      WidgetTester tester,
    ) async {
      final List<String> shown = <String>[];
      await tester.pumpWidget(
        _host(
          AccountNotifications(
            active: true,
            notices: <AccountNotice>[_notice('front'), _notice('back')],
            closeLabel: '关闭',
            onOpenAccount: () {},
            onShown: (String id) => shown.add(id),
            onCtaClicked: (String id) {},
            onDismiss: (String id) {},
          ),
        ),
      );
      await tester.pump();
      expect(shown, <String>['front']);
    });

    testWidgets('点关闭按钮回调前台 id（tsx:173）', (WidgetTester tester) async {
      final List<String> dismissed = <String>[];
      await tester.pumpWidget(
        _host(
          AccountNotifications(
            active: true,
            notices: <AccountNotice>[_notice('n1')],
            closeLabel: '关闭',
            onOpenAccount: () {},
            onShown: (String id) {},
            onCtaClicked: (String id) {},
            onDismiss: (String id) => dismissed.add(id),
          ),
        ),
      );
      await tester.pump();
      await tester.tap(find.bySemanticsLabel('关闭'));
      await tester.pump();
      expect(dismissed, <String>['n1']);
    });

    testWidgets('app_route 动作：先报 ctaClicked 再打开账号页，卡片不关（tsx:163-166）', (
      WidgetTester tester,
    ) async {
      final List<String> cta = <String>[];
      int opened = 0;
      final List<String> dismissed = <String>[];
      await tester.pumpWidget(
        _host(
          AccountNotifications(
            active: true,
            notices: <AccountNotice>[
              _notice(
                'n1',
                actions: <AccountNotificationAction>[
                  _action('查看', const AccountRouteTarget()),
                ],
              ),
            ],
            closeLabel: '关闭',
            onOpenAccount: () => opened++,
            onShown: (String id) {},
            onCtaClicked: (String id) => cta.add(id),
            onDismiss: (String id) => dismissed.add(id),
          ),
        ),
      );
      await tester.pump();
      await tester.tap(find.text('查看'));
      await tester.pump();
      expect(cta, <String>['n1']);
      expect(opened, 1);
      expect(dismissed, isEmpty);
    });

    testWidgets('dismiss 动作：只关卡片，不报 ctaClicked（tsx:163 取反判断）', (
      WidgetTester tester,
    ) async {
      final List<String> cta = <String>[];
      final List<String> dismissed = <String>[];
      await tester.pumpWidget(
        _host(
          AccountNotifications(
            active: true,
            notices: <AccountNotice>[
              _notice(
                'n1',
                actions: <AccountNotificationAction>[
                  _action('知道了', const AccountDismissTarget()),
                ],
              ),
            ],
            closeLabel: '关闭',
            onOpenAccount: () {},
            onShown: (String id) {},
            onCtaClicked: (String id) => cta.add(id),
            onDismiss: (String id) => dismissed.add(id),
          ),
        ),
      );
      await tester.pump();
      await tester.tap(find.text('知道了'));
      await tester.pump();
      expect(cta, isEmpty);
      expect(dismissed, <String>['n1']);
    });

    testWidgets('宽 320 时卡片不超出栈的 280 上限（css:3）', (WidgetTester tester) async {
      await tester.pumpWidget(
        _host(
          AccountNotifications(
            active: true,
            notices: <AccountNotice>[_notice('n1')],
            closeLabel: '关闭',
            onOpenAccount: () {},
            onShown: (String id) {},
            onCtaClicked: (String id) {},
            onDismiss: (String id) {},
          ),
        ),
      );
      await tester.pump();
      // 量栈内部那个 Stack（内容盒），它才是 .stack 的盒子：
      // 外层 Align 只是让它左对齐、随父级撑满。
      final Finder inner = find
          .descendant(
            of: find.byType(AccountNoticeStack),
            matching: find.byType(Stack),
          )
          .first;
      expect(tester.getSize(inner).width, kAccountNoticeStackMaxWidth);
    });
  });

  group('控制器（notification-controller.ts:215-247）', () {
    test('begin 后读到通知即发布；前台是服务端顺序的第一条', () async {
      final List<List<AccountNotice>> published = <List<AccountNotice>>[];
      final AccountNotificationController controller =
          AccountNotificationController(
            AccountNotificationControllerOptions(
              read: (String locale) async => AccountNotificationBatch(
                nextPollAfterSeconds: 60,
                notifications: <AccountNotice>[_notice('a'), _notice('b')],
              ),
              readContent: (String id, String locale) async => null,
              reportEvent: (String id, AccountNotificationEvent event) async =>
                  true,
              publish: (List<AccountNotice> notices) => published.add(notices),
            ),
          );
      controller.begin();
      await Future<void>.delayed(Duration.zero);
      expect(published, hasLength(1));
      expect(published.single.map((AccountNotice n) => n.id), <String>[
        'a',
        'b',
      ]);
      controller.dispose();
      controller.end();
    });

    test('end 清空卡片（登出/凭据变化，controller:206-213）', () async {
      final List<List<AccountNotice>> published = <List<AccountNotice>>[];
      final AccountNotificationController controller =
          AccountNotificationController(
            AccountNotificationControllerOptions(
              read: (String locale) async => AccountNotificationBatch(
                nextPollAfterSeconds: 60,
                notifications: <AccountNotice>[_notice('a')],
              ),
              readContent: (String id, String locale) async => null,
              reportEvent: (String id, AccountNotificationEvent event) async =>
                  true,
              publish: (List<AccountNotice> notices) => published.add(notices),
            ),
          );
      controller.begin();
      await Future<void>.delayed(Duration.zero);
      expect(controller.notices, hasLength(1));
      controller.end();
      expect(controller.notices, isEmpty);
      expect(published.last, isEmpty);
    });

    test(
      '只有前台能上报；同一 id 的 displayed 只报一次（controller:194-204、:231-235）',
      () async {
        final List<(String, AccountNotificationEvent)> events =
            <(String, AccountNotificationEvent)>[];
        final AccountNotificationController controller =
            AccountNotificationController(
              AccountNotificationControllerOptions(
                read: (String locale) async => AccountNotificationBatch(
                  nextPollAfterSeconds: 60,
                  notifications: <AccountNotice>[_notice('a'), _notice('b')],
                ),
                readContent: (String id, String locale) async => null,
                reportEvent: (String id, AccountNotificationEvent event) async {
                  events.add((id, event));
                  return true;
                },
                publish: (List<AccountNotice> notices) {},
              ),
            );
        controller.begin();
        await Future<void>.delayed(Duration.zero);
        controller.shown('a');
        controller.shown('a');
        // 非前台的 id 不上报。
        controller.shown('b');
        await Future<void>.delayed(Duration.zero);
        expect(events, hasLength(1));
        expect(events.single.$1, 'a');
        expect(events.single.$2, AccountNotificationEvent.displayed);
        controller.end();
      },
    );

    test('dismiss 只报 dismissed，并把头张去掉、下一张补位（controller:241-246）', () async {
      final List<List<AccountNotice>> published = <List<AccountNotice>>[];
      final List<(String, AccountNotificationEvent)> events =
          <(String, AccountNotificationEvent)>[];
      final AccountNotificationController controller =
          AccountNotificationController(
            AccountNotificationControllerOptions(
              read: (String locale) async => AccountNotificationBatch(
                nextPollAfterSeconds: 60,
                notifications: <AccountNotice>[_notice('a'), _notice('b')],
              ),
              readContent: (String id, String locale) async => null,
              reportEvent: (String id, AccountNotificationEvent event) async {
                events.add((id, event));
                return true;
              },
              publish: (List<AccountNotice> notices) => published.add(notices),
            ),
          );
      controller.begin();
      await Future<void>.delayed(Duration.zero);
      controller.dismiss('a');
      await Future<void>.delayed(Duration.zero);
      expect(events.single.$2, AccountNotificationEvent.dismissed);
      expect(controller.notices.map((AccountNotice n) => n.id), <String>['b']);
      controller.end();
    });

    test('非前台 id 的 dismiss 被忽略', () async {
      final AccountNotificationController controller =
          AccountNotificationController(
            AccountNotificationControllerOptions(
              read: (String locale) async => AccountNotificationBatch(
                nextPollAfterSeconds: 60,
                notifications: <AccountNotice>[_notice('a'), _notice('b')],
              ),
              readContent: (String id, String locale) async => null,
              reportEvent: (String id, AccountNotificationEvent event) async =>
                  true,
              publish: (List<AccountNotice> notices) {},
            ),
          );
      controller.begin();
      await Future<void>.delayed(Duration.zero);
      controller.dismiss('b');
      await Future<void>.delayed(Duration.zero);
      expect(controller.notices.map((AccountNotice n) => n.id), <String>[
        'a',
        'b',
      ]);
      controller.end();
    });

    test('读失败时保留卡片（controller:167-172）', () async {
      int calls = 0;
      final AccountNotificationController controller =
          AccountNotificationController(
            AccountNotificationControllerOptions(
              read: (String locale) async {
                calls++;
                if (calls == 2) throw StateError('boom');
                return AccountNotificationBatch(
                  nextPollAfterSeconds: 60,
                  notifications: <AccountNotice>[_notice('a')],
                );
              },
              readContent: (String id, String locale) async => null,
              reportEvent: (String id, AccountNotificationEvent event) async =>
                  true,
              publish: (List<AccountNotice> notices) {},
            ),
          );
      controller.begin();
      await Future<void>.delayed(Duration.zero);
      expect(controller.notices, hasLength(1));
      await controller.refresh();
      expect(controller.notices, hasLength(1), reason: '失败保留上一轮卡片');
      controller.end();
    });

    test('过期通知根本不进栈（controller:135-139）', () async {
      final AccountNotificationController controller =
          AccountNotificationController(
            AccountNotificationControllerOptions(
              read: (String locale) async => AccountNotificationBatch(
                nextPollAfterSeconds: 60,
                notifications: <AccountNotice>[
                  _notice('old', displayUntil: '2020-01-01T00:00:00Z'),
                  _notice('live'),
                ],
              ),
              readContent: (String id, String locale) async => null,
              reportEvent: (String id, AccountNotificationEvent event) async =>
                  true,
              publish: (List<AccountNotice> notices) {},
            ),
          );
      controller.begin();
      await Future<void>.delayed(Duration.zero);
      expect(controller.notices.map((AccountNotice n) => n.id), <String>[
        'live',
      ]);
      controller.end();
    });

    test('setLocale 用同语言不发请求（controller:225-230）', () async {
      int contentReads = 0;
      final AccountNotificationController controller =
          AccountNotificationController(
            AccountNotificationControllerOptions(
              locale: 'zh',
              read: (String locale) async => AccountNotificationBatch(
                nextPollAfterSeconds: 60,
                notifications: <AccountNotice>[_notice('a')],
              ),
              readContent: (String id, String locale) async {
                contentReads++;
                return null;
              },
              reportEvent: (String id, AccountNotificationEvent event) async =>
                  true,
              publish: (List<AccountNotice> notices) {},
            ),
          );
      controller.begin();
      await Future<void>.delayed(Duration.zero);
      await controller.setLocale('zh');
      expect(contentReads, 0);
      await controller.setLocale('en');
      expect(contentReads, 1);
      controller.end();
    });
  });
}

void _noop() {}
void _noopId(String _) {}
