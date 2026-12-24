/// 启动模式决策（iOS 强制远程）与远程端点校验。
library;

import 'package:dsh_flutter/dsh/boot_mode.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('resolveBootMode', () {
    test('iOS 默认强制远程（即使没给 DSH_REMOTE）', () {
      final BootMode m = resolveBootMode(flag: '', isIOS: true);
      expect(m.useRemoteKernel, isTrue);
      expect(m.reason, contains('iOS'));
    });

    test('iOS 上 DSH_REMOTE=0 也降级为远程（没有内置内核资产）', () {
      final BootMode m = resolveBootMode(flag: '0', isIOS: true);
      expect(m.useRemoteKernel, isTrue);
      expect(m.reason, contains('降级'));
    });

    test('Android 默认内置内核', () {
      final BootMode m = resolveBootMode(flag: '', isIOS: false);
      expect(m.useRemoteKernel, isFalse);
    });

    test('显式 DSH_REMOTE=1 在 Android 上切远程', () {
      expect(resolveBootMode(flag: '1', isIOS: false).useRemoteKernel, isTrue);
      expect(resolveBootMode(flag: 'true', isIOS: false).useRemoteKernel, isTrue);
    });

    test('Android 上显式 DSH_REMOTE=0 仍是内置', () {
      expect(resolveBootMode(flag: '0', isIOS: false).useRemoteKernel, isFalse);
    });
  });

  group('validateRemoteEndpoint', () {
    test('空 baseUrl 叫用户去配地址', () {
      final String? e = validateRemoteEndpoint(baseUrl: '', token: 'abc');
      expect(e, isNotNull);
      expect(e!, contains('DSH_BASE_URL'));
    });

    test('非 http(s) 地址被拒', () {
      expect(
        validateRemoteEndpoint(baseUrl: 'ftp://x', token: 't'),
        isNotNull,
      );
    });

    test('缺主机名被拒', () {
      expect(
        validateRemoteEndpoint(baseUrl: 'http://', token: 't'),
        isNotNull,
      );
    });

    test('缺 token 叫用户去配令牌', () {
      final String? e =
          validateRemoteEndpoint(baseUrl: 'http://10.0.0.2:1234', token: ' ');
      expect(e, isNotNull);
      expect(e!, contains('DSH_TOKEN'));
    });

    test('合法地址与令牌通过', () {
      expect(
        validateRemoteEndpoint(baseUrl: 'http://10.0.0.2:1234', token: 'abc'),
        isNull,
      );
      expect(
        validateRemoteEndpoint(baseUrl: 'https://pc.example:443', token: 'a'),
        isNull,
      );
    });
  });
}