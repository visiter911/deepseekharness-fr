/// W4/#18 回归测试：Dart 侧必须释放 C 端 malloc 的错误串。
///
/// 1.9.21 审计低 #18：`errOut` 是 `char**`，C 侧（api.cc 的 SetError）往里
/// malloc 了一个错误串；旧代码只 `calloc.free(errOut)`，字符串本体泄漏。
/// 这里用注入的假释放器验证真实行为：
///   * `_takeNativeString` 先拷出 Dart 字符串、再把原指针交给释放器，且只放一次；
///   * `releaseErrOut` 先清空 `*cell` 再放剩余值，容器本体也放掉；
///   * 两条路径组合起来 = 「失败一次不漏、成功一次不放一个非指针」。
library;

import 'dart:ffi';

import 'package:dsh_flutter/dsh/native_kernel.dart';
import 'package:ffi/ffi.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('takeNativeString（先读后放）', () {
    test('拷出全部字节，再把原指针交给释放器', () {
      final Pointer<Utf8> err = 'dsh_engine_start failed: boom'.toNativeUtf8();
      final List<Pointer<Utf8>> released = <Pointer<Utf8>>[];
      final String text = takeNativeString(err, released.add);
      expect(text, 'dsh_engine_start failed: boom');
      expect(released, hasLength(1));
      expect(released.single, err, reason: '放的必须就是 C 端那个指针');
      // 释放器已经被调用；这里释放 Dart 侧这块内存，避免测试自己泄漏。
      malloc.free(err);
    });

    test('空串也要走释放器（空串同样由 C 端 malloc）', () {
      final Pointer<Utf8> err = ''.toNativeUtf8();
      var calls = 0;
      final String text = takeNativeString(err, (Pointer<Utf8> _) => calls++);
      expect(text, '');
      expect(calls, 1);
      malloc.free(err);
    });
  });

  group('releaseErrOut（容器与残留值）', () {
    test('先清空 *cell，再释放残留字符串', () {
      final Pointer<Pointer<Utf8>> cell = calloc<Pointer<Utf8>>();
      final Pointer<Utf8> leftover = 'leftover'.toNativeUtf8();
      cell.value = leftover;
      final List<Pointer<Utf8>> seen = <Pointer<Utf8>>[];
      releaseErrOut(cell, (Pointer<Utf8> s) {
        seen.add(s);
      });
      expect(seen, hasLength(1));
      expect(seen.single, leftover);
      malloc.free(leftover);
    });

    test('容器里是 nullptr 时不调释放器（成功路径）', () {
      final Pointer<Pointer<Utf8>> cell = calloc<Pointer<Utf8>>();
      var calls = 0;
      releaseErrOut(cell, (Pointer<Utf8> _) => calls++);
      expect(calls, 0);
    });

    test('失败路径：takeErrOut 之后再 releaseErrOut 不会再放第二次（#1 双重 free）', () {
      final Pointer<Pointer<Utf8>> cell = calloc<Pointer<Utf8>>();
      final Pointer<Utf8> err = 'only once'.toNativeUtf8();
      cell.value = err;
      final List<Pointer<Utf8>> seen = <Pointer<Utf8>>[];
      void free(Pointer<Utf8> s) => seen.add(s);
      // 真实调用点就是这样：take 自己把 *cell 置空，调用方不需要（也不会）手工清空。
      expect(takeErrOut(cell, free), 'only once');
      expect(cell.value, nullptr, reason: 'take 之后 *cell 必须已被清空');
      releaseErrOut(cell, free);
      expect(seen, hasLength(1), reason: '同一个指针只能放一次');
      expect(seen.single, err);
      malloc.free(err);
    });
  });

  group('takeErrOut（取走即清空，杜绝双重 free）', () {
    test('取走错误串后 *cell 立刻是 nullptr', () {
      final Pointer<Pointer<Utf8>> cell = calloc<Pointer<Utf8>>();
      final Pointer<Utf8> err = 'boom'.toNativeUtf8();
      cell.value = err;
      expect(takeErrOut(cell, (Pointer<Utf8> _) {}), 'boom');
      expect(cell.value, nullptr);
      malloc.free(err);
      calloc.free(cell);
    });

    test('C 侧没写错误（*cell 为空）时返回 null 且不调释放器', () {
      final Pointer<Pointer<Utf8>> cell = calloc<Pointer<Utf8>>();
      var calls = 0;
      expect(takeErrOut(cell, (Pointer<Utf8> _) => calls++), isNull);
      expect(calls, 0);
      calloc.free(cell);
    });

    test('容器的指针本身为 nullptr 时返回 null（防御）', () {
      var calls = 0;
      expect(takeErrOut(nullptr, (Pointer<Utf8> _) => calls++), isNull);
      expect(calls, 0);
    });

    test('释放器抛异常时 *cell 仍已清空（异常不会导致后续二次 free）', () {
      final Pointer<Pointer<Utf8>> cell = calloc<Pointer<Utf8>>();
      final Pointer<Utf8> err = 'x'.toNativeUtf8();
      cell.value = err;
      expect(
        () => takeErrOut(cell, (Pointer<Utf8> _) => throw StateError('free boom')),
        throwsStateError,
      );
      expect(cell.value, nullptr);
      releaseErrOut(cell, (Pointer<Utf8> _) {});

      malloc.free(err);
    });
  });
}
