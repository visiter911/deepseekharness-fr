import 'dart:async';

import 'package:flutter/services.dart' show Clipboard, ClipboardData;
import 'package:material_ui/material_ui.dart';

import '../dsh/b2_browser_restore_store.dart';
import '../dsh/client.dart';
import '../dsh/models.dart';
import '../dsh/theme.dart';
import '../dsh/w4_local_store.dart';
import '../dsh/w4_locale.dart';
import 'browser_panel.dart';
import 'file_preview_page.dart';
import 'motion.dart';
import 'pty_terminal.dart';
import 'w4_files_menu.dart';
import 'w4_widgets.dart';

/// 右侧栏覆盖层：窄屏下铺满视口（原版 `autoFullscreen`）。
///
/// 原版 `SidebarRight.tsx:401-408`：`viewportWidth < 768` 时 `autoFullscreen = true`，
/// 面板不再分栏，而是整屏覆盖；入口是对话 header 右上角的 28×28 `ExpandButton`
/// （图标 `panel-left` 镜像，`ExpandButton.tsx:35-56`）。
///
/// 本实现先放「文件」与「计划」两个 tab：文件读内核 `directoryPicker/list`，
/// 计划读当前目标（`goals/get`）。终端 / 浏览器 / 文档预览需要内核侧能力，暂缺。
class RightPanel extends StatefulWidget {
  const RightPanel({super.key, required this.pal, required this.client});

  final DshPalette pal;
  final DshClient client;

  @override
  State<RightPanel> createState() => _RightPanelState();
}

/// 原版文案（`dsh-client-ui-directory-picker-browse/src/client/index.ts:51`，逐字照抄）。
///
/// 目录选择对话框的 `browser.showHidden` 与侧栏文件树的 `search.showHidden`
/// 是同一个功能的两处文案：
///   * 对话框：**「显示隐藏文件」**（directory-picker-browse/src/client/index.ts:51）；
///   * 侧栏文件树：**「显示隐藏项」**（dsh-client-ui-sidebar-files/src/client/locales.ts:48）。
/// 本面板是「浏览工作区文件」的侧栏形态（不是选目录的对话框），
/// 按侧栏文件树那一处取文案。
const String kShowHiddenLabel = '显示隐藏项';

class _RightPanelState extends State<RightPanel> {
  int _tab = 0;
  List<DirEntry> _entries = const [];
  bool _loading = false;
  String? _error;

  /// 是否显示隐藏项（名字以 `.` 开头）。
  ///
  /// 原版两处默认值都是**隐藏**：
  ///   * 目录选择对话框 `DirectoryBrowser.tsx:292` 的 `useState(false)`；
  ///   * 侧栏文件树的 `defaultSearchPreferences()` 里 `showHidden: false`
  ///     （`dsh-client-ui-sidebar-files/src/client/search-rules.ts`）。
  bool _showHidden = false;

  /// 当前浏览的目录栈（空表示在工作区根）。
  ///
  /// 原版 ui-sidebar-files 是树；这里做成「单层列表 + 进入/返回」，
  /// 手机上比树更好点。每进一层压一个路径，返回就弹一个。
  final List<String> _stack = [];

  static const _tabs = ['文件', '终端', '计划', '浏览器'];

  @override
  void initState() {
    super.initState();
    _loadFiles();
  }

  /// 当前目录：栈顶优先，否则工作区根。
  String? get _currentDir =>
      _stack.isNotEmpty ? _stack.last : widget.client.currentWorkspacePath;

  Future<void> _loadFiles() async {
    final root = _currentDir;
    if (root == null || root.isEmpty) {
      setState(() => _error = '还没有工作区');
      return;
    }
    setState(() {
      _loading = true;
      _error = null;
    });
    final list = await widget.client.listDirectory(root);
    if (!mounted) return;
    setState(() {
      _entries = list;
      _loading = false;
      // 「空」有两种，原版分开提示（`FileTree.tsx:289-293` 的 hidden-only 与
      // empty 两条 note，文案见 sidebar-files locales.ts:27-29）：
      //   * 这一层**确实没有**条目 -> 「空目录」（`empty`）；
      //   * 有条目但全被判成隐藏、而开关是关的 -> 「隐藏项未显示」
      //     （`emptyHidden`，FileTree.tsx:291 的 `state.omitted === 'hidden'`）。
      // 判据同原版 workspace-tree.ts:115：
      //   `level.entries.length > 0 && drawnEntries(level, showHidden).length === 0`。
      if (list.isEmpty) {
        _error = '空目录';
      } else if (DirEntry.visible(list, showHidden: _showHidden).isEmpty) {
        _error = '隐藏项未显示';
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final pal = widget.pal;
    return Scaffold(
      backgroundColor: pal.bgBase,
      appBar: PreferredSize(
        preferredSize: const Size.fromHeight(48),
        child: Container(
          height: 48,
          padding: const EdgeInsets.symmetric(horizontal: 8),
          decoration: BoxDecoration(
            border: Border(
              bottom: BorderSide(color: pal.borderL3, width: 0.5),
            ),
          ),
          child: Row(
            children: [
              // 返回：原版用镜像的 panel-left 图标表示「收起右栏」。
              Pressable(
                scale: 0.9,
                child: GestureDetector(
                  onTap: () => Navigator.of(context).pop(),
                  behavior: HitTestBehavior.opaque,
                  child: SizedBox(
                    width: 28,
                    height: 28,
                    child: Transform.scale(
                      scaleX: -1,
                      child: Icon(Icons.view_sidebar_outlined, size: 16, color: pal.labelSecondary),
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 8),
              // 有上级时给一个返回箭头（进了子目录才出现）。
              if (_tab == 0 && _stack.isNotEmpty) ...[
                Pressable(
                  scale: 0.9,
                  child: GestureDetector(
                    onTap: _goUp,
                    behavior: HitTestBehavior.opaque,
                    child: SizedBox(
                      width: 24,
                      height: 24,
                      child: Icon(Icons.arrow_upward, size: 16, color: pal.labelSecondary),
                    ),
                  ),
                ),
                const SizedBox(width: 8),
              ],
              for (var i = 0; i < _tabs.length; i++) ...[
                _tabButton(pal, i),
                const SizedBox(width: 20),
              ],
              const Spacer(),
              // 显示隐藏项开关 —— 原版 `DirectoryBrowser.tsx:976-992` 的
              // `showHiddenToggle`：`aria-pressed = showHidden`、按下态换 active 配色、
              // 旁边跟一个对勾（:991 的 `{showHidden && <IconCheckOutlineRegular size={14} />}`）。
              // 侧栏文件树那处是同一语义的眼睛按钮（FileNavigator.tsx:375-380：
              // `aria-pressed` + 睁眼/闭眼图标）。本面板按「文字 + 勾」那一版做，
              // 文字用 sidebar-files locales.ts:48 的「显示隐藏项」。
              if (_tab == 0)
                Pressable(
                  scale: 0.95,
                  child: GestureDetector(
                    onTap: () => setState(() {
                      _showHidden = !_showHidden;
                      // 开关一翻就重算空态提示（判据同 _loadFiles 末尾）。
                      if (_entries.isEmpty) {
                        _error = '空目录';
                      } else if (DirEntry.visible(
                        _entries,
                        showHidden: _showHidden,
                      ).isEmpty) {
                        _error = '隐藏项未显示';
                      } else {
                        _error = null;
                      }
                    }),
                    behavior: HitTestBehavior.opaque,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 6),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: <Widget>[
                          Text(
                            kShowHiddenLabel,
                            style: TextStyle(
                              fontSize: 12,
                              height: 18 / 12,
                              color: _showHidden
                                  ? pal.businessPrimary
                                  : pal.labelTertiary,
                            ),
                          ),
                          if (_showHidden) ...<Widget>[
                            const SizedBox(width: 4),
                            Icon(
                              Icons.check,
                              size: 14,
                              color: pal.businessPrimary,
                            ),
                          ],
                        ],
                      ),
                    ),
                  ),
                ),
              if (_tab == 0) const SizedBox(width: 8),
              Pressable(
                scale: 0.9,
                child: GestureDetector(
                  onTap: _loadFiles,
                  behavior: HitTestBehavior.opaque,
                  child: SizedBox(
                    width: 28,
                    height: 28,
                    child: Icon(Icons.refresh, size: 16, color: pal.labelSecondary),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
      body: SafeArea(child: _body(pal)),
    );
  }

  Widget _tabButton(DshPalette pal, int index) {
    final active = _tab == index;
    return Pressable(
      scale: 0.95,
      child: GestureDetector(
        onTap: () => setState(() => _tab = index),
        behavior: HitTestBehavior.opaque,
        child: Container(
          height: 36,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            border: Border(
              bottom: BorderSide(
                color: active ? pal.businessPrimary : Colors.transparent,
                width: 2,
              ),
            ),
          ),
          child: Text(
            _tabs[index],
            style: TextStyle(
              fontSize: 13,
              height: 16 / 13,
              fontWeight: FontWeight.w500,
              color: active ? pal.businessPrimary : pal.labelSecondary,
            ),
          ),
        ),
      ),
    );
  }

  Widget _body(DshPalette pal) {
    if (_tab == 1) return PtyTerminal(pal: pal, client: widget.client);
    if (_tab == 2) return _planBody(pal);
    if (_tab == 3) return _browserBody(pal);
    if (_loading) {
      return Center(
        child: SizedBox(
          width: 18,
          height: 18,
          child: CircularProgressIndicator(strokeWidth: 1.6, color: pal.labelTertiary),
        ),
      );
    }
    if (_error != null) {
      return Center(
        child: Text(
          _error!,
          style: TextStyle(fontSize: 13, height: 20 / 13, color: pal.labelTertiary),
        ),
      );
    }
    // 列表按开关过滤（原版 `DirectoryBrowser.tsx:216` 的
    // `return showHidden || !entry.hidden` / `workspace-tree.ts:66-67` 的同一判据）。
    final List<DirEntry> drawn = DirEntry.visible(
      _entries,
      showHidden: _showHidden,
    );
    return ListView.builder(
      padding: const EdgeInsets.symmetric(vertical: 4),
      itemCount: drawn.length,
      itemBuilder: (context, i) {
        final e = drawn[i];
        // 行本身的手势不改：点击打开、目录压栈（原版 FileNavigator 的同一套行）。
        final Widget row = GestureDetector(
          // 目录：压栈并重列；文件：开预览。
          onTap: () => e.isDirectory ? _enterDir(e) : _openFile(e),
          behavior: HitTestBehavior.opaque,
          child: SizedBox(
          height: 32,
          child: Row(
            children: [
              const SizedBox(width: 12),
              Icon(
                e.isDirectory ? Icons.folder_outlined : Icons.insert_drive_file_outlined,
                size: 16,
                color: pal.labelSecondary,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  e.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 13,
                    height: 20 / 13,
                    color: pal.labelPrimary,
                  ),
                ),
              ),
              const SizedBox(width: 12),
            ],
          ),
        ),
        );
        // 长按 = 上下文菜单（原版触发是 onContextMenu，
        // dsh-client-ui-context-menu/src/client/trigger.ts:28-32；手机上的等价手势是长按）。
        // 菜单行由 w4FileMenu 算（顺序/禁用/分隔线与原版 context-menus 一致），
        // 动作由 _runFileMenuRow 分派。外层包在行**外面**，行自己的 onTap 原样保留。
        return W4FileMenuTrigger(
          pal: pal,
          target: W4MenuTarget(
            kind: e.isDirectory
                ? W4MenuTargetKind.directory
                : W4MenuTargetKind.file,
            path: e.path,
          ),
          // 目录不论空不空都「可用」：内核没有 stat，列得出来就是真实存在的项。
          // 文件同理——能进列表说明它能被读。
          available: true,
          onAction: (W4MenuRow entry) => unawaited(_runFileMenuRow(entry, e)),
          child: row,
        );
      },
    );
  }

  /// 进入子目录。
  void _enterDir(DirEntry e) {
    setState(() {
      _stack.add(e.path);
      _loading = true;
      _error = null;
    });
    _loadFiles();
  }

  /// 返回上一级。
  void _goUp() {
    if (_stack.isEmpty) return;
    setState(() {
      _stack.removeLast();
      _loading = true;
      _error = null;
    });
    _loadFiles();
  }

  /// 右侧栏文件行的上下文菜单动作分派（原版各动作的落点见 `w4_files_menu.dart` 文件头）。
  ///
  /// 本仓能做实的只有两条：
  ///   * `copyPath`：写剪贴板后出「已复制」（原版 `open-in-app/context-menus.tsx:130-135`、
  ///     目录那处 `:98-101`；文案 `menu.copied`）；失败给「无法复制…」（`failureLabel`）；
  ///   * `sidebar` / `float`：右侧栏**就是**侧边栏，点它们等于在本栏打开该文件；
  ///     目录项已在列表里，不重复压栈。
  ///
  /// 其余行本批不接（`reveal` 需要宿主的系统文件管理器、`open` 需要「默认应用」绑定、
  /// `download` / `saveAs` / `copyImage` 需要内核写盘或 SAF，见报告「后续接线需求」），
  /// 菜单行本身仍按原版照画，只是这些动作现在没有落点，故不弹任何假提示。
  Future<void> _runFileMenuRow(W4MenuRow entry, DirEntry e) async {
    switch (entry.id) {
      case 'copyPath':
        try {
          await Clipboard.setData(ClipboardData(text: e.path));
          if (!mounted) return;
          w4ShowToast(context, widget.pal, kW4MenuCopied);
        } catch (_) {
          if (!mounted) return;
          ScaffoldMessenger.maybeOf(context)?.showSnackBar(
            SnackBar(
              content: Text(entry.failureLabel ?? kW4MenuCopyFailed, maxLines: 2),
            ),
          );
        }
      case 'sidebar':
      case 'float':
        if (!e.isDirectory) _openFile(e);
      default:
        // 原版有、本仓暂无等价能力（见上方注释）：不动作，也不编一条假 toast。
        break;
    }
  }

  /// 打开文件预览。
  void _openFile(DirEntry e) {
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => FilePreviewPage(
          pal: widget.pal,
          client: widget.client,
          path: e.path,
          name: e.name,
        ),
      ),
    );
  }

  /// 浏览器 tab：内嵌 WebView。
  ///
  /// 原版 `ui-sidebar-browser` 是宿主侧 WebView，手机上用于预览
  /// 内核产出的 HTML（报告、图表）。这里给一个地址栏 + WebView：
  /// 打开面板时**不预加载任何页面**（原版 `BrowserController.start()` 的
  /// 「a saved checkpoint alone never starts a page」，`browser/BrowserController.ts:91-102`），
  /// 有「上次打开」记录时画恢复卡，用户点「恢复页面」才加载；否则手输地址。
  Widget _browserBody(DshPalette pal) {
    return BrowserPanel(
      pal: pal,
      // 「上次打开」的持久层：`dsh.sidebar-browser.v1`（`browser/store.ts:23`）。
      // 侧栏只有这一个浏览器 tab，用固定 id（键里仍保留「会话 + tab」两段）。
      // 后端是**真落盘**的 `W4FileKeyValueStore`，写
      // `<appSupportDir>/w4/sidebar-browser.json`；落盘实现放在
      // `lib/dsh/b2_browser_restore_store.dart`，本文件不碰 `dart:io`。
      restoreStore: _restoreStore,
      tabId: kB2BrowserTabId,
    );
  }

  /// 浏览器恢复记录（只建一次，面板重建不重读）。
  ///
  /// 存的是磁盘文件（[b2BrowserRestoreStore]），所以进程重启后仍能读到
  /// 「上次打开」；读不到就是没有记录，此时面板不画恢复卡、也不预加载任何
  /// 页面（原版 `BrowserController.ts:91-102`）。
  late final W4BrowserRestoreStore _restoreStore = b2BrowserRestoreStore();

  Widget _planBody(DshPalette pal) {
    final goal = widget.client.goal;
    if (goal == null) {
      return Center(
        child: Text(
          '当前会话还没有目标',
          style: TextStyle(fontSize: 13, height: 20 / 13, color: pal.labelTertiary),
        ),
      );
    }
    return Padding(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            goal.isPaused ? '目标（已暂停）' : '目标',
            style: TextStyle(
              fontSize: 14,
              height: 22 / 14,
              fontWeight: FontWeight.w500,
              color: pal.labelPrimary,
            ),
          ),
          const SizedBox(height: 8),
          SelectableText(
            goal.objective,
            style: TextStyle(fontSize: 14, height: 24 / 14, color: pal.labelPrimary),
          ),
          const SizedBox(height: 12),
          Text(
            '轮次 ${goal.roundsStarted} / ${goal.maxGoalRounds}',
            style: TextStyle(fontSize: 12, height: 18 / 12, color: pal.labelTertiary),
          ),
        ],
      ),
    );
  }
}
