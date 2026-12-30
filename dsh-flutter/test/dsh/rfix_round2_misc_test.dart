import 'package:dsh_flutter/dsh/composer_attachments.dart';
import 'package:dsh_flutter/dsh/w4_local_store.dart';
import 'package:flutter_test/flutter_test.dart';

/// 1.9.41 第二轮审计 #80 / #82 / #83 的回归测试。
///
/// 每条都能在**修复前**复现（修复后全绿）：
///   * #82：1023.5KB~1024KB 区间输出「1024KB」（先判单位后四舍五入）；
///   * #83：持久文件被截断/手改时 index 越界，解析后原样返回越界值；
///   * #80：W4BrowserRestoreStore 的 readAll→改→writeAll 无串行化，
///           并发 recordUrl 交错读改写，后写的整份快照覆盖先写的。
/// 最慢的 KV 实现：每次都让出事件循环，把并发交错放大到必然发生。
class _SlowStore implements W4KeyValueStore {
  final Map<String, Object?> _value = <String, Object?>{};
  final List<Map<String, Object?>> writes = <Map<String, Object?>>[];

  @override
  Future<Map<String, Object?>> readAll() async {
    await Future<void>.delayed(Duration.zero);
    return <String, Object?>{
      for (final MapEntry<String, Object?> e in _value.entries)
        e.key: e.value,
    };
  }

  @override
  Future<void> writeAll(Map<String, Object?> value) async {
    await Future<void>.delayed(Duration.zero);
    writes.add(value);
    _value
      ..clear()
      ..addAll(value);
  }
}

void main() {
  group('#82 文件尺寸文案（1023.5KB~1024KB 不许出现「1024KB」）', () {
    test('1048575 字节：1023.999KB 进位成 1MB', () {
      expect(fileSizeText(1048575), '1MB');
    });

    test('1023.5KB 起全部进位，不再出现 1024KB', () {
      // 1023.5KB = 1023.5 * 1024 = 1048064 字节（一位小数的进位点）。
      for (int bytes = 1048064; bytes < 1048576; bytes += 109) {
        final String text = fileSizeText(bytes);
        expect(text.contains('1024KB'), isFalse, reason: '$bytes -> $text');
        expect(text, '1MB', reason: '$bytes -> $text');
      }
    });

    test('未到进位线的值保持不变（不误伤既有口径）', () {
      // 1023.06KB（>=100 档只留整数，显示 1023）。
      expect(fileSizeText(1048063), '1023KB');
      expect(fileSizeText(1024), '1KB');
      expect(fileSizeText(1536), '1.5KB');
      expect(fileSizeText(2047), '2KB');
    });

    test('整百档与 GB 档同样按格式化值进位', () {
      // 1023.6MB 会显示成 1024MB：必须进到 1GB。
      expect(fileSizeText(1023.6 * 1024 * 1024 ~/ 1 == 0 ? 0 : 1073360896), '1GB');
      expect(fileSizeText(200 * 1024 * 1024), '200MB');
      expect(fileSizeText(100 * 1024 * 1024), '100MB');
    });
  });

  group('#83 W4BrowserTabState.fromJson 夹取超界 index', () {
    test('index 大于末下标：夹到末项', () {
      final W4BrowserTabState state = W4BrowserTabState.fromJson(<String, dynamic>{
        'entries': <Object?>[
          <String, dynamic>{'url': 'https://a.example/1', 'title': 'a1'},
          <String, dynamic>{'url': 'https://a.example/2', 'title': 'a2'},
        ],
        'index': 99,
      })!;
      expect(state.index, 1);
      // 夹取后上游直接取 entries[index] 不会 RangeError。
      expect(state.entries[state.index].url, 'https://a.example/2');
      expect(state.current?.url, 'https://a.example/2');
    });

    test('负 index：夹到 0', () {
      final W4BrowserTabState state = W4BrowserTabState.fromJson(<String, dynamic>{
        'entries': <Object?>[
          <String, dynamic>{'url': 'https://a.example/1', 'title': 'a1'},
        ],
        'index': -7,
      })!;
      expect(state.index, 0);
      expect(state.current?.url, 'https://a.example/1');
    });

    test('空表安全：index 归 0，current 为 null，不抛', () {
      final W4BrowserTabState state = W4BrowserTabState.fromJson(<String, dynamic>{
        'entries': <Object?>[],
        'index': 5,
      })!;
      expect(state.index, 0);
      expect(state.current, isNull);
    });

    test('index 不是整数：仍按 0 起算并夹取', () {
      final W4BrowserTabState state = W4BrowserTabState.fromJson(<String, dynamic>{
        'entries': <Object?>[
          <String, dynamic>{'url': 'https://a.example/1', 'title': 'a1'},
        ],
        'index': 'x',
      })!;
      expect(state.index, 0);
    });
  });

  group('#80 W4BrowserRestoreStore 写入串行化', () {
    test('并发写不同 tab：每一份都保住（互不覆盖）', () async {
      final _SlowStore kv = _SlowStore();
      final W4BrowserRestoreStore store = W4BrowserRestoreStore(kv);
      await Future.wait<void>(<Future<void>>[
        store.recordUrl('t1', 'https://one.example/a'),
        store.recordUrl('t2', 'https://two.example/b'),
        store.recordUrl('t3', 'https://three.example/c'),
      ]);
      for (final String tab in <String>['t1', 't2', 't3']) {
        expect(await store.read(tab), isNotNull, reason: 'tab $tab 的记录被覆盖了');
      }
      expect((await store.read('t1'))!.current!.url, 'https://one.example/a');
      expect((await store.read('t2'))!.current!.url, 'https://two.example/b');
      expect((await store.read('t3'))!.current!.url, 'https://three.example/c');
    });

    test('并发写同一个 tab：最后落地的那份仍可读回（不产生半截快照）', () async {
      final _SlowStore kv = _SlowStore();
      final W4BrowserRestoreStore store = W4BrowserRestoreStore(kv);
      await Future.wait<void>(<Future<void>>[
        store.recordUrl('b', 'https://x.example/1'),
        store.recordUrl('b', 'https://x.example/2'),
        store.recordUrl('b', 'https://x.example/3'),
      ]);
      final W4BrowserTabState? state = await store.read('b');
      expect(state, isNotNull);
      expect(state!.current!.url, startsWith('https://x.example/'));
      // 每次 writeAll 写进去的都必须是能被解析的完整快照（没有半截）。
      for (final Map<String, Object?> snap in kv.writes) {
        final Object? ns = snap[kW4BrowserPersistKey];
        expect(ns, isA<Map<Object?, Object?>>());
      }
    });

    test('跨会话并发写：两片都在（不被对方整段覆盖）', () async {
      final _SlowStore kv = _SlowStore();
      // 两个 store 共享**同一条**写入队列：队列是进程级的，
      // 否则两个 store 实例各排各的，整段快照仍会互相覆盖。
      final W4BrowserRestoreStore a = W4BrowserRestoreStore(kv, sessionKey: 'a');
      final W4BrowserRestoreStore b = W4BrowserRestoreStore(kv, sessionKey: 'b');
      await Future.wait<void>(<Future<void>>[
        a.recordUrl('browser', 'https://a.example/p'),
        b.recordUrl('browser', 'https://b.example/q'),
      ]);
      expect((await a.read('browser'))!.current!.url, 'https://a.example/p');
      expect((await b.read('browser'))!.current!.url, 'https://b.example/q');
    });

    test('一次调用失败不断链：后续写入照常落地', () async {
      int calls = 0;
      final W4KeyValueStore kv = W4FileKeyValueStore(
        read: () async => '{}',
        write: (String text) async {
          calls++;
          if (calls == 1) throw StateError('磁盘忙');
        },
      );
      final W4BrowserRestoreStore store = W4BrowserRestoreStore(kv);
      await expectLater(
        store.write('b', W4BrowserTabState.checkpoint(W4BrowserTarget.fromUrl('https://a.example/1'))),
        throwsA(isA<StateError>()),
      );
      // 队列没被第一笔失败卡死：第二笔照常执行。
      await store.write('b', W4BrowserTabState.checkpoint(W4BrowserTarget.fromUrl('https://b.example/2')));
      expect(calls, 2);
    });

    test('recordUrl 仍跳过 about:（既有语义不变）', () async {
      final _SlowStore kv = _SlowStore();
      final W4BrowserRestoreStore store = W4BrowserRestoreStore(kv);
      await store.recordUrl('b', 'about:blank');
      expect(kv.writes, isEmpty);
    });
  });
}
