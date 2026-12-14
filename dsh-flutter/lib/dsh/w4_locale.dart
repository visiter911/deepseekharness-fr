/// W4 批（文件/侧栏）文案、版本号格式化与状态判定。
///
/// 全部逐字照抄原版字典，不造词、不换标点：
///   * 侧栏：`dsh-client-ui-sidebar/src/client/locales.ts:14`（version.copied）、
///     `dsh-client-locale/src/locales/zh.ts:34`（brand.localBuild）；
///   * 文档预览：`dsh-client-ui-sidebar-documentpreview/src/client/locales.ts:10-33`；
///   * 侧栏文件树：`dsh-client-ui-sidebar-files/src/client/locales.ts:22-76`；
///   * 文件动作：`dsh-client-ui-file-actions/src/client/locales.ts:4-17`；
///   * 在应用中打开：`dsh-client-ui-open-in-app/src/client/locales.ts:41-73`；
///   * 引用：`dsh-client-ui-reference/src/client/locales.ts:15-31`；
///   * 浏览器：`dsh-client-ui-sidebar-browser/src/client/locales.ts:2-29`。
///
/// 带占位符的文案（`{name}` / `{count}` / `{message}` / `{path}` / `{app}`）在
/// [w4Format] 里替换——原版 locale 的占位语法就是单层大括号，不做转义。
library;

// ---------------------------------------------------------------- 侧栏 / 品牌行

/// 复制版本号成功后的 toast 文案（`ui-sidebar/locales.ts:14`）。
const String kW4VersionCopied = '版本号复制成功';

/// 品牌行本地构建标题（`dsh-client-locale/src/locales/zh.ts:34`）。
const String kW4BrandLocalBuild = 'DSH 本地构建';

// ---------------------------------------------------------------- 文档预览

/// 文件已更新、当前显示为旧内容（`documentpreview/locales.ts:13`）。
///
/// 注意原文案里的逗号是**半角**，照抄不改。
const String kW4ChangedNotice = '文件已更新，当前显示为旧内容';

/// 「重新载入」按钮（`documentpreview/locales.ts:14`）。
const String kW4ReloadNow = '重新载入';

/// 「重新读取文件」（`documentpreview/locales.ts:15`，工具条上用）。
const String kW4Reload = '重新读取文件';

/// 「自动刷新」（`documentpreview/locales.ts:16`）。
const String kW4AutoRefresh = '自动刷新';

/// 开启 / 关闭自动刷新（`documentpreview/locales.ts:17-18`）。
const String kW4AutoRefreshEnable = '开启自动刷新';
const String kW4AutoRefreshDisable = '关闭自动刷新';

/// 「打开方式」菜单的无障碍名（`documentpreview/locales.ts:22`）。
const String kW4OpenWith = '打开方式';

/// 纯文本查看器名（`text/index.ts:22` 绑定的 `viewer.text`，`locales.ts:23`）。
const String kW4ViewerText = '纯文本';

/// 该格式暂时无法预览（`documentpreview/locales.ts:26`）。
const String kW4UnsupportedFile = '该格式文件暂时无法预览';

/// 读取失败（`documentpreview/locales.ts:31`，`{message}` 由 [w4Format] 填）。
const String kW4ErrorUnavailable = '读取失败：{message}';

// ---------------------------------------------------------------- 文件树

/// 自动刷新开关的 aria-label（`sidebar-files/locales.ts:33`）。
const String kW4FilesAutoRefresh = '自动刷新';

/// 开启 / 关闭自动刷新（`sidebar-files/locales.ts:34-35`）。
const String kW4FilesAutoRefreshEnable = '开启自动刷新';
const String kW4FilesAutoRefreshDisable = '关闭自动刷新';

/// 「重新读取」（`sidebar-files/locales.ts:32`）。
const String kW4FilesReload = '重新读取';

/// 空目录 / 隐藏项未显示（`sidebar-files/locales.ts:28-29`）。
const String kW4FilesEmpty = '空目录';
const String kW4FilesEmptyHidden = '隐藏项未显示';

/// 「显示隐藏项」（`sidebar-files/locales.ts:48`）。
const String kW4ShowHidden = '显示隐藏项';

/// 读取失败：{message}（`sidebar-files/locales.ts:44`）。
const String kW4FilesErrorUnavailable = '读取失败：{message}';

// ---------------------------------------------------------------- 文件动作

const String kW4MenuDownload = '下载';
const String kW4MenuCopyImage = '复制图片';
const String kW4MenuSaveAs = '另存为…';
const String kW4MenuSaved = '已保存';
const String kW4MenuReveal = '在文件夹显示';
const String kW4PathRevealError = '无法显示文件位置，请重试';
const String kW4MenuSaveFailed = '无法保存文件，请检查源文件和目标位置后重试';
const String kW4MenuDownloadStarted = '已开始下载';
const String kW4MenuDownloaded = '下载完成';

// ---------------------------------------------------------------- 在应用中打开 / 路径菜单

const String kW4MenuOpenInSidebar = '在侧边栏打开';
const String kW4MenuOpenInFloat = '在浮窗中打开';
const String kW4MenuDefaultApp = '使用默认应用打开';
const String kW4MenuCopyPath = '复制文件路径';
const String kW4MenuCopyDirectoryPath = '复制文件夹路径';
const String kW4MenuCopied = '已复制';
const String kW4MenuCopyFailed = '无法复制，请检查内容是否可用后重试';

// ---------------------------------------------------------------- 引用

const String kW4FileOpenTitle = '无法打开文件';
const String kW4FileOpenFailed = '无法打开“{path}”，请重试或关闭此提示';
const String kW4FileOpenClose = '关闭';
const String kW4FileOpenRetry = '重试';

// ---------------------------------------------------------------- 浏览器

const String kW4RestorePrevious = '上次打开';
const String kW4RestoreAction = '恢复页面';
const String kW4BrowserStart = '输入 HTTP(S) 地址开始浏览';
const String kW4BrowserReload = '刷新';

// ---------------------------------------------------------------- 工具函数

/// 按原版 locale 语法把 `{key}` 换成值。
///
/// 原版 translate 只做单次字符串替换（`dsh-client-locale` 的 `{name}`
/// 形态），不处理嵌套或转义；这里保持同一语义：只替换**传入的键**，
/// 其余大括号原样保留，这样缺值时会露出占位符而不是静默吞掉。
String w4Format(String template, Map<String, String> values) {
  var out = template;
  for (final MapEntry<String, String> e in values.entries) {
    out = out.replaceAll('{${e.key}}', e.value);
  }
  return out;
}

/// 文档预览的「读取失败：{message}」成句。
String w4PreviewUnavailable(String message) =>
    w4Format(kW4ErrorUnavailable, <String, String>{'message': message});

/// 文件树的「读取失败：{message}」成句。
String w4FilesUnavailable(String message) =>
    w4Format(kW4FilesErrorUnavailable, <String, String>{'message': message});

/// 引用导航失败的「无法打开“{path}”，请重试或关闭此提示」成句。
String w4FileOpenFailedText(String path) =>
    w4Format(kW4FileOpenFailed, <String, String>{'path': path});

/// 本地构建版本号，逐字段照抄原版 `localBuildVersion()`
/// （`ui-sidebar/src/client/SidebarRoot.tsx:48-56`）：
///
///   version + (commit === undefined ? '' : `-${commit}`) + (dirty === 'true' ? '-dirty' : '')
///
/// 原版读 `process.env.DSH_CLIENT_VERSION` / `DSH_CLIENT_COMMIT_HASH` /
/// `DSH_CLIENT_GIT_DIRTY`；Flutter 侧同样的值由 `--dart-define` 注入，
/// 没有注入就返回 null——原版这时退到纯鱼形 mark +「DSH 本地构建」，
/// **不**显示版本号（`SidebarRoot.tsx:342-356`）。
String? w4LocalBuildVersion({
  String? version,
  String? commit,
  bool dirty = false,
}) {
  if (version == null || version.isEmpty) return null;
  return version +
      (commit == null || commit.isEmpty ? '' : '-$commit') +
      (dirty ? '-dirty' : '');
}
