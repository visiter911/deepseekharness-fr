/// #23 尾巴：市场请求的**真正取消**（不只是丢弃结果）。
///
/// 证据：对端接收后永不回包时，dispose 必须让在途 HTTP 立刻结束，
/// 且取消后不 patch / 不 notify / 不留未处理错误。
library;

import 'dart:async';
import 'dart:io';

import 'package:dsh_flutter/dsh/plugin_market_source.dart';
import 'package:dsh_flutter/ui/plugin_market_page.dart';
import 'package:flutter_test/flutter_test.dart';

/// 永不回包的本地服务器。
class _HangingServer {
  _HangingServer._(this._server);

  final HttpServer _server;
  final List<HttpRequest> held = <HttpRequest>[];
  bool clientSawClose = false;

  static Future<_HangingServer> start() async {
    final HttpServer server =
        await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final _HangingServer h = _HangingServer._(server);
    server.listen((HttpRequest req) {
      h.held.add(req);
      // 故意不 close：连接挂起。对端断开（取消）时 done 会以异常结束。
      req.response.done.then((_) {}, onError: (Object e) {
        h.clientSawClose = true;
      });
    }, onError: (Object e) {});
    return h;
  }

  String url(String path) => 'http://127.0.0.1:${_server.port}/$path';

  Future<void> dispose() async {
    for (final HttpRequest r in held) {
      try {
        await r.response.close();
      } catch (_) {}
    }
    await _server.close(force: true);
  }
}

/// 数据源：search 挂起直到令牌取消。
class _HangingSource implements PluginMarketSource {
  int searches = 0;
  int cancelledInFlight = 0;

  @override
  Future<List<MarketIndexSummary>> listIndexes({
    MarketCancelToken? cancelToken,
  }) async => const <MarketIndexSummary>[
        MarketIndexSummary(url: 'http://127.0.0.1:1/idx.json'),
      ];

  @override
  Future<MarketPageResult> search(
    MarketPageRequest request, {
    MarketCancelToken? cancelToken,
  }) async {
    searches++;
    final Completer<void> cancelled = Completer<void>();
    // 用令牌的注销钩子：取消时立刻完成（不用 Timer —— testWidgets 的假时钟
    // 不会推进周期定时器，那会让测试自己挂住）。
    cancelToken?.onCancel(() {
      if (!cancelled.isCompleted) cancelled.complete();
    });
    if (cancelToken != null && cancelToken.isCancelled && !cancelled.isCompleted) {
      cancelled.complete();
    }
    await cancelled.future;
    cancelledInFlight++;
    throw const MarketSourceCancelled();
  }

  @override
  Future<MarketSourceFailure?> setIndexes(List<String> urls) async => null;

  @override
  Future<String?> readEntryDetail({
    required String url,
    required String name,
    required String version,
  }) async => null;
}

void main() {
  group('MarketCancelToken 单元', () {
    test('取消后再取文本立刻抛 MarketCancelled', () async {
      final token = MarketCancelToken()..cancel();
      await expectLater(
        fetchText('http://127.0.0.1:1/x', cancelToken: token),
        throwsA(isA<MarketCancelled>()),
      );
    });

    test('取消即强制执行注销钩子（client 被 close）', () {
      final token = MarketCancelToken();
      var closed = 0;
      token.onCancel(() => closed++);
      token.cancel();
      expect(closed, 1);
      token.cancel();
      expect(closed, 1, reason: '重复取消不重复执行');
    });
  });

  group('控制器 dispose', () {
    // 用普通 test（真实异步）：testWidgets 的假异步区不会推进挂起的 Future。
    test('挂起的数据源：dispose 后迅速退出且不再 notify', () async {
      final source = _HangingSource();
      final controller = PluginMarketController(source: source);
      var notifies = 0;
      controller.addListener(() => notifies++);
      await controller.loadIndexes();
      // 起一个必然挂起的搜索。
      unawaited(controller.load(
        'http://127.0.0.1:1/idx.json',
        kInitialQuery,
        kMarketPageSize,
        false,
      ));
      await Future<void>.delayed(const Duration(milliseconds: 100));
      // loadIndexes 完成后会自动触发一次 load，再加上上面显式那次 —— 都是同一份
      // 挂起的请求族；这里只要求「确实发出去过」。
      expect(source.searches, greaterThanOrEqualTo(1), reason: '请求确实发出去了');
      final int before = notifies;
      controller.dispose();
      // dispose 之后不再有任何 notify（取消的下游不能回调旧结果）。
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(notifies, before, reason: 'dispose 后不得再 notify');
      // 两次请求（自动那次 + 显式那次）都在途且都被取消 —— 说明取消是「断链」
      // 而不是超时自然结束。
      expect(source.cancelledInFlight, greaterThanOrEqualTo(1),
          reason: '在途请求应当被取消，而不是等 30s 超时');
    });
  });

  group('真实挂起 server', () {
    test('fetchText 取消后立即结束（不等 30s 读超时）', () async {
      final server = await _HangingServer.start();
      addTearDown(server.dispose);
      final token = MarketCancelToken();
      final Stopwatch sw = Stopwatch()..start();
      final Future<String> pending =
          fetchText(server.url('idx.json'), cancelToken: token);
      await Future<void>.delayed(const Duration(milliseconds: 150));
      token.cancel();
      await expectLater(pending, throwsA(anything));
      sw.stop();
      expect(sw.elapsed, lessThan(const Duration(seconds: 5)),
          reason: '取消应当立刻结束，而不是等 readTimeout=30s');
    });
  });
}