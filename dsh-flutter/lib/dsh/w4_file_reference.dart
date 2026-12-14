/// 已发文本里的 `@文件` / `@文件夹` 引用：识别、chip 展示数据、点击打开、
/// 失败弹窗的状态机。
///
/// 原版依据（全部逐行对照）：
///   * 识别语法：`dsh-client-ui-reference/src/client/user-text-rules.ts:16-39`
///     （`nextPath` + `fileReferenceRule` / `folderReferenceRule`，order 30/−）；
///   * 插入文本的语法：`dsh-file-reference/src/grammar.ts:45-55`（`formatFileMention`）；
///   * chip 的 label/title：`user-text-rules.ts:25`（label = 路径末段）与
///     `FileReference.tsx:42-49`（title = 原文 raw）；
///   * 文件夹 chip 不可点：`FileReference.tsx:69-71`（`FolderReference` 不传 onActivate）；
///   * 点击打开：`index.ts:165-171`（`openReference`，只认 `appearance === 'file'`，
///     引号包裹的 `@"…"` 去掉首尾两个字符再 open）；
///   * 失败弹窗：`FileReference.tsx:28-61`（open 抛异常 → 本地 retry/close 弹窗）。
library;

import 'w4_locale.dart';

/// 一条识别出来的引用。
class W4ReferenceMatch {
  const W4ReferenceMatch({
    required this.start,
    required this.end,
    required this.path,
    required this.label,
    required this.raw,
    required this.isFolder,
  });

  /// 在原文里的起始下标（含 `@`）。
  final int start;

  /// 结束下标（不含）。
  final int end;

  /// 去掉 `@` 与引号后的路径本身（文件夹以 `/` 结尾）。
  final String path;

  /// chip 上显示的标签：路径最后一段（文件夹没有末段时退成路径本身）。
  final String label;

  /// 原文里这段字符（去掉尾部标点后）。chip 的 title 用它。
  final String raw;

  /// 是否文件夹（路径以 `/` 结尾）。
  final bool isFolder;

  /// chip 的 appearance：`folder` / `file`（`FileReference.tsx:44,70`）。
  String get appearance => isFolder ? 'folder' : 'file';

  @override
  String toString() =>
      'W4ReferenceMatch([$start,$end) path=$path label=$label folder=$isFolder)';
}

/// 原版 `nextPath()` 的正则（`user-text-rules.ts:17`）。
///
/// `(?<!\S)` 是「前面必须是空白或行首」，下一个分支是 `@"…"`（不带换行），
/// 再下一个是裸 `@…`（无空白）。原版用了字符类 + `gu` 标志；Dart 的
/// `RegExp` 同样支持 lookbehind，这里逐字保留。
final RegExp _kToken = RegExp(r'(?<!\S)(@"[^"\n]+"|@[^\s]+)');

/// 原版 `raw = token.startsWith('@"') ? token : token.replace(/[.,;:!?，。；：！？]+$/u, '')`
/// （`user-text-rules.ts:21`）。
/// 行尾锚点用 `r'\u0024'` 拼出来：源码里不写字面的终止符，
/// 免得它与同文件的文档注释混淆（语义仍是正则的行尾锚点）。
final String _kAnchor = String.fromCharCode(36);

final RegExp _kTrailingPunctuation =
    RegExp('[.,;:!?，。；：！？]+$_kAnchor', unicode: true);

/// 从一个位置起找下一条引用。
///
/// 逐行照抄 `nextPath(text, from, folder)`：
/// 1. 从 `from` 起找下一个 `@` token；
/// 2. 裸 token 去掉尾部标点，引号 token 原样（引号里的标点属于路径）；
/// 3. 去掉 `@` 与首尾引号得到 path；
/// 4. `path.endsWith('/') !== folder` 的跳过——所以同一个 `@…` 在一次扫描里
///    只会命中 file 或 folder 其中一类，不会两边都出 chip；
/// 5. label = path 按 `/` 或 `\` 切开后的最后一段，空则退成 `raw.slice(1)`。
W4ReferenceMatch? w4NextReference(String text, int from, {required bool folder}) {
  final RegExpMatch? m = _kToken.firstMatch(text.substring(from));
  if (m == null) return null;
  var off = from;
  RegExpMatch? match = m;
  while (match != null) {
    final String token = match.group(0)!;
    final String raw = token.startsWith('@"')
        ? token
        : token.replaceFirst(_kTrailingPunctuation, '');
    if (raw.length <= 1) {
      off = off + match.end;
      match = off >= text.length ? null : _kToken.firstMatch(text.substring(off));
      continue;
    }
    // `raw.slice(1).replace(/^"|"$/gu, '')`：去 @ 再去首尾引号。
    final String path = raw
        .substring(1)
        .replaceFirst(RegExp(r'^"'), '')
        .replaceFirst(RegExp(r'"$'), '');
    if (path.endsWith('/') != folder) {
      off = off + match.end;
      match = off >= text.length ? null : _kToken.firstMatch(text.substring(off));
      continue;
    }
    final List<String> parts = path
        .split(RegExp(r'[\\/]'))
        .where((String p) => p.isNotEmpty)
        .toList();
    final String label =
        parts.isNotEmpty ? parts.last : (raw.length > 1 ? raw.substring(1) : raw);
    final int start = off + match.start;
    return W4ReferenceMatch(
      start: start,
      end: start + raw.length,
      path: path,
      label: label,
      raw: raw,
      isFolder: folder,
    );
  }
  return null;
}

/// 文件规则：从 `from` 起找最近的一条完整文件引用（`fileReferenceRule`）。
W4ReferenceMatch? w4FileReference(String text, int from) =>
    w4NextReference(text, from, folder: false);

/// 文件夹规则：同一语法、要求尾斜杠（`folderReferenceRule`）。
W4ReferenceMatch? w4FolderReference(String text, int from) =>
    w4NextReference(text, from, folder: true);

/// 按 `order: 30` 并列时的先后（原版两条规则同 order，registration 顺序决定
/// 谁先匹配；file 先注册，见 `index.ts:59-60`）。这里把整段文本切成
/// 交替的 token 流，交给渲染层逐段替换。
List<W4ReferenceMatch> w4ScanReferences(String text) {
  final List<W4ReferenceMatch> out = <W4ReferenceMatch>[];
  int from = 0;
  while (from < text.length) {
    final W4ReferenceMatch? f = w4FileReference(text, from);
    final W4ReferenceMatch? d = w4FolderReference(text, from);
    W4ReferenceMatch? next = f;
    if (next == null || (d != null && d.start < next.start)) next = d;
    if (next == null) break;
    out.add(next);
    from = next.end > from ? next.end : from + 1;
  }
  return out;
}

/// 把已发文本切成「普通段 / 引用」的序列，供逐段渲染。
///
/// 渲染契约：`even` 是纯文本，`odd` 是 chip；两段都不含原文之外的内容。
class W4ReferenceSegment {
  const W4ReferenceSegment(this.text, this.ref);
  final String text;

  /// null 表示纯文本段。
  final W4ReferenceMatch? ref;
  bool get isChip => ref != null;
}

List<W4ReferenceSegment> w4SegmentReferences(String text) {
  final List<W4ReferenceSegment> out = <W4ReferenceSegment>[];
  int at = 0;
  for (final W4ReferenceMatch r in w4ScanReferences(text)) {
    if (r.start > at) out.add(W4ReferenceSegment(text.substring(at, r.start), null));
    out.add(W4ReferenceSegment(r.raw, r));
    at = r.end;
  }
  if (at < text.length) out.add(W4ReferenceSegment(text.substring(at), null));
  return out;
}

/// 引用 chip 的点击结果：打开的是哪个路径。
///
/// 逐行照抄 `index.ts:165-171`：
///   `const path = ref.startsWith('@"') ? ref.slice(2, -1) : ref.slice(1)`
/// 注意 folder 引用**永远返回 null**——原版 `FolderReference` 不传 onActivate，
/// 文件夹 chip 只是标签（`FileReference.tsx:69-71`）。
String? w4ReferenceOpenPath(W4ReferenceMatch ref) {
  if (ref.isFolder) return null;
  if (ref.raw.startsWith('@"')) {
    // slice(2, -1)：去掉 `@"` 与结尾一个引号。原文里最小的 `@"` 长度是 3（`@""`）。
    return ref.raw.substring(2, ref.raw.length - 1);
  }
  return ref.raw.substring(1);
}

/// 引用 chip 的 title：原文 raw（`FileReference.tsx:46,70`）。
String w4ReferenceTitle(W4ReferenceMatch ref) => ref.raw;

/// 引用导航失败弹窗的状态（`FileReference.tsx:29-60`）。
///
/// 原版只有两个字段会动：`failedPath`（null = 无弹窗）与 busy；
/// 弹窗出现条件恒为 `interactive && failedPath === path`。
class W4FileOpenDialogState {
  const W4FileOpenDialogState({
    this.failedPath,
    this.busy = false,
  });

  /// 失败的那个路径；null 表示没有弹窗。
  final String? failedPath;

  /// 重试请求在飞行中（原版 Button 没有 disabled，但 openFile 是同步的；
  /// 这里保留一个 in-flight 位给异步实现的调用方，默认 false 的语义与原版一致）。
  final bool busy;

  /// 弹窗标题 `fileOpen.title`。
  String get title => kW4FileOpenTitle;

  /// 弹窗描述 `fileOpen.failed`（`{path}` 填 failedPath）。
  String get description => w4FileOpenFailedText(failedPath ?? '');

  /// 关闭按钮文案 `fileOpen.close`。
  String get closeLabel => kW4FileOpenClose;

  /// 重试按钮文案 `fileOpen.retry`。
  String get retryLabel => kW4FileOpenRetry;

  /// 弹窗是否显示。
  bool get visible => failedPath != null;
}

/// 引用点击的一次完整结果。
class W4FileOpenAttempt {
  const W4FileOpenAttempt({this.dialog = const W4FileOpenDialogState(), this.openedPath});

  /// 点击后应显示的弹窗状态（成功时 visible == false）。
  final W4FileOpenDialogState dialog;

  /// 真正要打开的工作区路径；null 表示没有可打开的目标（文件夹 chip 或失败）。
  final String? openedPath;

  bool get success => openedPath != null && !dialog.visible;
}

/// 点击一条引用，按原版 `FileReference.open()`（`FileReference.tsx:33-41`）走状态机：
///
/// ```text
/// try { openFile(path) } catch { setFailedPath(path); return }
/// setFailedPath(null)
/// ```
///
/// [open] 抛异常 = 导航失败（原版 `sidebarRight.openResource` 在会话/工作区不可用时抛），
/// 此时弹窗给出「重试 / 关闭」；再点重试走同一个函数。
W4FileOpenAttempt w4TryOpenReference(
  W4ReferenceMatch ref, {
  required void Function(String path) open,
}) {
  final String? path = w4ReferenceOpenPath(ref);
  if (path == null) {
    // 文件夹 chip 不可点，原版根本不挂 onActivate。
    return const W4FileOpenAttempt();
  }
  try {
    open(path);
  } catch (_) {
    return W4FileOpenAttempt(
      dialog: W4FileOpenDialogState(failedPath: path),
    );
  }
  return W4FileOpenAttempt(openedPath: path);
}

/// 弹窗里的「重试」：对同一路径再跑一次 open（`FileReference.tsx:58`）。
W4FileOpenAttempt w4RetryOpen(
  W4FileOpenDialogState state, {
  required void Function(String path) open,
}) {
  final String path = state.failedPath ?? '';
  if (path.isEmpty) return W4FileOpenAttempt(dialog: state);
  try {
    open(path);
  } catch (_) {
    return W4FileOpenAttempt(
      dialog: W4FileOpenDialogState(failedPath: path, busy: false),
    );
  }
  return W4FileOpenAttempt(dialog: const W4FileOpenDialogState(), openedPath: path);
}
