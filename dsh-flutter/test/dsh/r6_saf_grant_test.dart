/// r6 SAF：`+` 菜单第三项「授权文件给 Agent」——通道契约 + 回执解析。
///
/// 原生侧（MainActivity `grantFiles`）契约：
///   * 入参 `{workspaceRoot: <绝对路径>}`，返回 `List<Map>`，每项
///     `{uri, name, size, mimeType, path, status}`；
///   * 成功 `status='ok'`、`path` 是 `<workspace>/_grants-*/<name>` 的绝对路径；
///   * 单个文件失败 `status='error:<code>'`、`path` 为空；
///   * 用户取消 → 空列表；没有工作区 → PlatformException(`no_workspace`)。
///
/// 这里只测 Dart 侧（解析 + 文案 + 菜单项），原生行为由 Kotlin 编译与真机验收覆盖。
library;

import 'package:dsh_flutter/dsh/attachment_picker.dart';
import 'package:dsh_flutter/ui/skill_slash_menu.dart';
import 'package:flutter/services.dart'
    show MethodCall, MethodChannel, PlatformException;
import 'package:flutter_test/flutter_test.dart';

const MethodChannel _channel = MethodChannel('dsh/files');

/// 装一个只回答 `grantFiles` 的替身；[reply] 拿到调用参数、返回要回给 Dart 的值。
void _mockGrantFiles(Future<Object?> Function(Map<Object?, Object?>? args) reply,
    {List<MethodCall>? log}) {
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .setMockMethodCallHandler(_channel, (MethodCall call) async {
    log?.add(call);
    if (call.method != 'grantFiles') return null;
    return reply(call.arguments as Map<Object?, Object?>?);
  });
}

Map<String, Object?> _row({
  String name = 'report.pdf',
  String path = '/ws/_grants/report.pdf',
  int size = 42,
  String status = 'ok',
}) =>
    <String, Object?>{
      'uri': 'content://doc/1',
      'name': name,
      'size': size,
      'mimeType': 'application/pdf',
      'path': path,
      'status': status,
    };

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_channel, null);
  });

  group('grantFiles 通道', () {
    test('把 workspaceRoot 传给原生，并解析成功条目', () async {
      final List<MethodCall> log = <MethodCall>[];
      _mockGrantFiles((Map<Object?, Object?>? args) async {
        expect(args?['workspaceRoot'], '/ws');
        return <Object?>[_row()];
      }, log: log);

      final GrantOutcome out = await const AttachmentPicker().grantFiles('/ws');
      expect(log.single.method, 'grantFiles');
      expect(out.error, isNull);
      expect(out.items.single.ok, isTrue);
      expect(out.items.single.name, 'report.pdf');
      expect(out.items.single.path, '/ws/_grants/report.pdf');
      expect(out.okCount, 1);
    });

    test('副本路径可换算成给 agent 的相对路径（_grants/xxx）', () async {
      _mockGrantFiles((_) async => <Object?>[
        _row(name: 'a.txt', path: '/ws/_grants/a.txt'),
        _row(name: 'b.txt', path: '/ws/_grants-2/b.txt'),
      ]);
      final GrantOutcome out = await const AttachmentPicker().grantFiles('/ws');
      expect(out.items[0].relativeTo('/ws'), '_grants/a.txt');
      expect(out.items[1].relativeTo('/ws'), '_grants-2/b.txt');
      // 工作区根带尾斜杠也要等价。
      expect(out.items[0].relativeTo('/ws/'), '_grants/a.txt');
    });

    test('用户取消（空列表）不当失败', () async {
      _mockGrantFiles((_) async => const <Object?>[]);
      final GrantOutcome out = await const AttachmentPicker().grantFiles('/ws');
      expect(out.cancelled, isTrue);
      expect(out.error, isNull);
    });

    test('单个文件失败：status=error:code，path 为空，ok 为假', () async {
      _mockGrantFiles((_) async => <Object?>[
        _row(),
        _row(name: 'bad.pdf', path: '', status: 'error:open_failed'),
      ]);
      final GrantOutcome out = await const AttachmentPicker().grantFiles('/ws');
      expect(out.items.length, 2);
      expect(out.okCount, 1);
      expect(out.items[1].ok, isFalse);
      expect(out.items[1].error, 'open_failed');
    });

    test('无工作区：PlatformException(no_workspace) 转成人话', () async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(_channel, (MethodCall call) async {
        throw PlatformException(code: 'no_workspace');
      });
      final GrantOutcome out = await const AttachmentPicker().grantFiles('/ws');
      expect(out.items, isEmpty);
      expect(out.error, isNotNull);
      expect(out.error, contains('no_workspace'));
    });

    test('失败码文案', () {
      expect(grantedErrorText('open_failed'), contains('无法打开'));
      expect(grantedErrorText('SecurityException'), contains('系统拒绝'));
      expect(grantedErrorText(null), contains('未知原因'));
    });
  });

  group('菜单项', () {
    test('第三项是「授权文件给 Agent」，前两项不变', () {
      expect(SkillSlashAttachment.image.label, '选择图片');
      expect(SkillSlashAttachment.file.label, '选择文件');
      expect(SkillSlashAttachment.grant.label, '授权文件给 Agent');
    });
  });
}