/// 文件 / 目录的上下文菜单动作行、菜单模型、下载动作的状态机。
///
/// 原版依据：
///   * 文件菜单的项与顺序：`dsh-client-ui-open-in-app/src/client/context-menus.tsx:122-136`
///     （sidebar → float → reveal → open → copyPath）与
///     `dsh-client-ui-file-actions/src/client/context-menus.tsx:68-81`
///     （copyImage（仅 image/*，带分隔线）→ download（image 或 !canSaveAs）→ saveAs）；
///   * 目录菜单：`open-in-app/context-menus.tsx:95-102`（reveal → copyPath）；
///   * 触发：`dsh-client-ui-context-menu/src/client/trigger.ts:28-32`
///     （`onContextMenu`，无任何 coarse-pointer 抑制 → 手机长按同义）；
///   * 下载：`file-actions/src/client/files.ts:37-64`（浏览器分支：读原字节 →
///     起名 `exportName` → anchor download → 回 `{status:'requested'}`），
///     菜单回执 `context-menus.tsx:26-43`（requested → 「已开始下载」、
///     saved → 「已保存」/ downloaded → 「下载完成」）；
///   * 另存为仅在桌面：`files.ts:20-22`（`canSaveAs = desktop !== undefined`）；
///   * 复制路径：`navigator.clipboard.writeText(absolutePath ?? resolveWorkspacePath(cwd, path))`
///     后 `notify(t('menu.copied'), true)`（`open-in-app/context-menus.tsx:130-135,98-101`）。
///
/// 「在文件夹显示」依赖宿主文件管理器（`session.openWorkspacePath({action:'reveal'})`，
/// `open-in-app/context-menus.tsx:60-62,96-97`）——Android 没有等价系统 API，
/// 这里**不**造替代品，菜单模型里该行恒定 disabled（见 [w4FileMenu] 的 revealEnabled）。
library;

import '../dsh/w4_locale.dart';

/// 菜单目标：file / directory（原版 `ContextMenuTargetMap`）。
enum W4MenuTargetKind { file, directory }

/// 一次菜单请求的目标（原版 `{sessionId, path, line?}`）。
class W4MenuTarget {
  const W4MenuTarget({
    required this.kind,
    required this.path,
    this.line,
  });

  final W4MenuTargetKind kind;

  /// 工作区路径（相对或绝对，原版原样传给 stat / resolveWorkspacePath）。
  final String path;

  /// 打开后要落的行（1 起算，`context-menus.tsx:106,119`）。
  final int? line;

  /// 文件名：路径最后一个分隔符之后（`files.ts:64` 的同一算法）。
  String get name {
    final int slash = path.lastIndexOf('/');
    final int backslash = path.lastIndexOf(r'\');
    final int at = slash > backslash ? slash : backslash;
    return at < 0 ? path : path.substring(at + 1);
  }
}

/// 由文件名后缀判 MIME 主类型（`files.ts:61` 的 `mime.getType(path)`）。
///
/// 只覆盖菜单要判的那一类：`image/*` 决定「复制图片」与「下载」是否出现。
bool w4IsImagePath(String path) {
  final String lower = path.toLowerCase();
  const List<String> suffixes = <String>[
    '.png', '.jpg', '.jpeg', '.gif', '.webp', '.bmp', '.svg', '.ico',
    '.tif', '.tiff', '.avif', '.heic', '.heif',
  ];
  return suffixes.any(lower.endsWith);
}

/// 菜单行（原版 `MenuAction` 的子集：id / label / disabled / separatorBefore）。
class W4MenuRow {
  const W4MenuRow({
    required this.id,
    required this.label,
    this.disabled = false,
    this.separatorBefore = false,
    this.failureLabel,
  });

  /// 动作 id：sidebar / float / reveal / open / copyPath / copyImage /
  /// download / saveAs（原版同名）。
  final String id;

  final String label;

  /// 恒 disabled 的行（例如 Android 不支持的「在文件夹显示」）。
  final bool disabled;

  /// 菜单里在上方画一条分隔线（`file-actions/context-menus.tsx:70` 的 copyImage）。
  final bool separatorBefore;

  /// 动作失败时的 toast 文案（原版 `failureLabel`）。
  final String? failureLabel;
}

/// 计算一次菜单的全部行。
///
/// 参数对应原版 resolve 里能拿到的三样：目标、整数路径是否可用
/// （`stat` 成功与否，`available`）、以及宿主是否提供桌面保存（`canSaveAs`）。
/// [revealEnabled] 是宿主原生 reveal 的能力位；Android 恒 false。
List<W4MenuRow> w4FileMenu({
  required W4MenuTarget target,
  required bool available,
  bool openInAppEnabled = false,
  bool canSaveAs = false,
  bool revealEnabled = false,
}) {
  if (target.kind == W4MenuTargetKind.directory) {
    // `open-in-app/context-menus.tsx:95-102`。
    return <W4MenuRow>[
      W4MenuRow(
        id: 'reveal',
        label: kW4MenuReveal,
        disabled: !revealEnabled,
        failureLabel: kW4PathRevealError,
      ),
      const W4MenuRow(
        id: 'copyPath',
        label: kW4MenuCopyDirectoryPath,
        failureLabel: kW4MenuCopyFailed,
      ),
    ];
  }
  final bool image = w4IsImagePath(target.path);
  final List<W4MenuRow> rows = <W4MenuRow>[
    // `open-in-app/context-menus.tsx:123-124`：两颗都在，各自按 available 置灰。
    W4MenuRow(id: 'sidebar', label: kW4MenuOpenInSidebar, disabled: !available),
    W4MenuRow(id: 'float', label: kW4MenuOpenInFloat, disabled: !available),
    // `:125-126`：reveal 只有桌面能跑。
    W4MenuRow(
      id: 'reveal',
      label: kW4MenuReveal,
      disabled: !revealEnabled,
      failureLabel: kW4PathRevealError,
    ),
    // `:127-129`：默认应用打开，名字取已绑定应用，否则无名默认行。
    W4MenuRow(
      id: 'open',
      label: kW4MenuDefaultApp,
      disabled: !openInAppEnabled,
    ),
    // `:130-135`：复制路径恒可用（absolutePath 缺省时用 resolveWorkspacePath）。
    const W4MenuRow(
      id: 'copyPath',
      label: kW4MenuCopyPath,
      failureLabel: kW4MenuCopyFailed,
    ),
  ];
  // `file-actions/context-menus.tsx:69-72`：image 才给复制图片，且带分隔线。
  if (image) {
    rows.add(const W4MenuRow(
      id: 'copyImage',
      label: kW4MenuCopyImage,
      separatorBefore: true,
      failureLabel: kW4MenuCopyFailed,
    ));
  }
  // `:73-76`：image 或没有桌面保存能力时给「下载」。
  if (image || !canSaveAs) {
    rows.add(W4MenuRow(
      id: 'download',
      label: kW4MenuDownload,
      disabled: !available,
      failureLabel: kW4MenuSaveFailed,
    ));
  }
  // `:77-80`：有桌面保存能力才给「另存为…」。
  if (canSaveAs) {
    rows.add(W4MenuRow(
      id: 'saveAs',
      label: kW4MenuSaveAs,
      disabled: !available,
      failureLabel: kW4MenuSaveFailed,
    ));
  }
  return rows;
}

/// 下载的结果（原版 `FileSaveResult`：cancelled / saved / requested）。
enum W4SaveStatus {
  /// 用户取消了系统保存选择。
  cancelled,

  /// 已经落到某个路径（桌面 saveAs）。
  saved,

  /// 浏览器下载请求（无桌面适配器的分支）。
  requested,
}

/// 菜单回执文案（`file-actions/context-menus.tsx:29-32`）：
///
/// ```text
/// result.status === 'requested' ? 'menu.downloadStarted'
///   : mode === 'download' ? 'menu.downloaded' : 'menu.saved'
/// ```
///
/// cancelled 不弹 toast（`:29` 直接 return）。返回 null 表示不出提示。
String? w4SaveToast(W4SaveStatus status, {required bool downloadMode}) {
  if (status == W4SaveStatus.cancelled) return null;
  if (status == W4SaveStatus.requested) return kW4MenuDownloadStarted;
  return downloadMode ? kW4MenuDownloaded : kW4MenuSaved;
}

/// 文件落地名字（`files.ts:53-56` 的 `exportName(suggested, mediaType)` →
/// `dsh-util-file-drag` 的 `resolveDragFileName`）。
///
/// 可测的那部分规则：没有名字时 `name ?? 'image'`；带扩展名原样保留。
/// 传进来的名字若还带目录（`dir/a.png`），取其基名——原版 `save` 收到的
/// `source.name` 已经是 `files.ts:64` 算好的基名，落盘不会写进子目录。
String w4ExportName(String? name, String mediaType) {
  if (name != null && name.trim().isNotEmpty) {
    final W4MenuTarget target =
        W4MenuTarget(kind: W4MenuTargetKind.file, path: name.trim());
    return target.name;
  }
  // 原版对 image/* 缺名给 'image'（再由 resolveDragFileName 补后缀名称）。
  if (mediaType.startsWith('image/')) return 'image';
  return 'download';
}

/// 一次下载动作。
///
/// 顺序照抄 `files.ts:37-63` 的无桌面分支：
///   1. 读原字节（失败 → saveFailed，`:54` 的 read 抛）；
///   2. `exportName` 定落盘名（`:56`）；
///   3. 交给 [save] 写盘（Android 侧接内核 `fs/writeFile` 或 SAF）；
///   4. 回 `requested`（`:63`）。
///
/// 返回 null 表示成功（成功时调用方按 [w4SaveToast] 出提示），否则返回失败文案。
Future<String?> w4RunDownload({
  required Future<void> Function() read,
  required Future<void> Function(String name) save,
  required String name,
}) async {
  try {
    await read();
    await save(w4ExportName(name, ''));
    return null;
  } catch (_) {
    return kW4MenuSaveFailed;
  }
}
