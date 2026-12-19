/// 1.9.38：logcat 不能打出带 token 的 URL（用户实测泄漏）。
///
/// `client.dart` 的 `_exchangeCookie` 会把 `/?token=…` 原样 debugPrint，
/// catch 里又打一次。这里钉住 [redactToken] 的口径：只留 `token=***`。
library;

import 'package:dsh_flutter/dsh/client.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('token 值被打码，键名与会保留', () {
    expect(redactToken('/?token=abc123'), '/?token=***');
    expect(redactToken('http://1.2.3.4:5/?token=abc123'), 'http://1.2.3.4:5/?token=***');
    expect(
      redactToken('/connect?token=abc&interactions=answer'),
      '/connect?token=***&interactions=answer',
    );
  });

  test('不含 token 的文本原样返回', () {
    expect(redactToken('/?cookie=x'), '/?cookie=x');
    expect(redactToken(''), '');
    expect(redactToken('timeout'), 'timeout');
  });

  test('多个 token 与异常文本也打码', () {
    expect(redactToken('a?token=x1&b?token=y2'), 'a?token=***&b?token=***');
    expect(
      redactToken("SocketException: GET /?token=zzz failed"),
      'SocketException: GET /?token=*** failed',
    );
  });
}
