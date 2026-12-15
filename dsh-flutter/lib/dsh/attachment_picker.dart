/// 原生附件选择器的 Dart 侧（MethodChannel `dsh/files`）。
///
/// 契约（g3 原生选择器提供）：
///   * `pickImages()` / `pickFiles()` 无必填参数、都允许多选；
///   * 返回 `List<Map>`，每项 `{uri, name, size, mimeType, path}`，
///     path 是已复制到 cacheDir/picked 的绝对路径；
///   * 取消/没选返回空列表；
///   * 失败抛 `PlatformException`，code 可能是 `picker_unavailable` /
///     `too_large` 等。
///
/// 本文件只做「调用 + 解析 + 文案」，不碰 UI；测试里替换 [channel] 即可 mock。
library;

import 'dart:io';

import 'package:flutter/services.dart' show MethodChannel, PlatformException;

/// 选择结果的一条。
class PickedAttachment {
  const PickedAttachment({
    required this.path,
    required this.name,
    required this.size,
    required this.mimeType,
    this.uri = '',
  });

  /// cacheDir/picked 下的绝对路径（上传时读它的字节）。
  final String path;

  /// 原始文件名。
  final String name;

  final int size;

  final String mimeType;

  /// 原 content:// 等 URI（只用于诊断，上传用 [path]）。
  final String uri;

  /// 从 channel 回的一行解析；path 缺失的行直接丢弃（上传必须有本地路径）。
  static PickedAttachment? fromMap(Map<dynamic, dynamic> m) {
    final String path = m['path'] as String? ?? '';
    if (path.isEmpty) return null;
    final String name = m['name'] as String? ?? '';
    final Object? size = m['size'];
    return PickedAttachment(
      path: path,
      name: name.isEmpty ? _leaf(path) : name,
      size: size is num ? size.toInt() : 0,
      mimeType: m['mimeType'] as String? ?? '',
      uri: m['uri'] as String? ?? '',
    );
  }

  static String _leaf(String path) {
    final int slash = path.lastIndexOf('/');
    return slash >= 0 && slash < path.length - 1
        ? path.substring(slash + 1)
        : path;
  }

  /// 读回本地字节（上传用）。读失败抛 [FileSystemException]，由调用方转成错误文案。
  Future<List<int>> readBytes() => File(path).readAsBytes();
}

/// 选择失败的展示文案（把 PlatformException 的 code 翻成人话）。
String pickedErrorText(Object error) {
  if (error is PlatformException) {
    switch (error.code) {
      case 'picker_unavailable':
        return '系统文件选择器不可用';
      case 'too_large':
        return '文件太大';
      default:
        return '选择失败：${error.message ?? error.code}';
    }
  }
  return '选择失败：$error';
}

/// `dsh/files` 的两个入口：`pickImages` / `pickFiles`。
///
/// 取消（空列表）与异常都按「什么也没发生」或「一句提示」处理，不抛给调用方
/// 以外的层：返回 `(items, error)`，error 非空时 UI 用 SnackBar。
class AttachmentPicker {
  const AttachmentPicker({this.channel = defaultChannel});

  static const MethodChannel defaultChannel = MethodChannel('dsh/files');

  final MethodChannel channel;

  Future<PickOutcome> pickImages() => _pick('pickImages');

  Future<PickOutcome> pickFiles() => _pick('pickFiles');

  Future<PickOutcome> _pick(String method) async {
    try {
      final List<Object?>? raw = await channel.invokeMethod<List<Object?>>(method);
      if (raw == null || raw.isEmpty) return const PickOutcome.cancelled();
      final List<PickedAttachment> items = <PickedAttachment>[];
      for (final Object? e in raw) {
        if (e is Map) {
          final PickedAttachment? item = PickedAttachment.fromMap(e);
          if (item != null) items.add(item);
        }
      }
      return PickOutcome(items: items);
    } on PlatformException catch (e) {
      return PickOutcome(error: pickedErrorText(e));
    } catch (e) {
      return PickOutcome(error: pickedErrorText(e));
    }
  }
}

/// 一次选择的结果：items 为空且 error 为 null = 用户取消。
class PickOutcome {
  const PickOutcome({this.items = const <PickedAttachment>[], this.error});
  const PickOutcome.cancelled() : items = const <PickedAttachment>[], error = null;

  final List<PickedAttachment> items;
  final String? error;

  bool get cancelled => items.isEmpty && error == null;
}