/// 编辑工作区对话框（0.4，原版 `packages/client/ui-workspace/src/client/
/// EditProjectDialog.tsx` 的 Flutter 等价物）。
///
/// 原版行为（逐条对照）：
///   * 标题「编辑工作区」（`project.edit.title`）；
///   * 一个名称输入框（聚焦即全选、Enter 保存、输入法组合态下的 Enter 不算保存，
///     原版 `saveOnEnter`）；
///   * 「目录」+ 有序文件夹列表：第一行是主目录（「主目录」），每行可
///     「设为主目录」/「移除 {name}」；只剩一个时移除键禁用（`sole`）；
///   * 「添加文件夹」；`foldersHint` 说明句；
///   * `checkResources` 报的不可用目录标「不可用」，且不能当主目录；
///   * 保存只写「变了的」：名称变了才 `workspace/edit`，列表变了才
///     `workspace/updateEnvironment`；都没变直接关闭；
///   * `blocked = saving || trim == ''` 时保存键禁用。
///
/// 安卓差异：原版「添加文件夹」打开站点内目录流选择器（slot
/// `workspace.dialogs.directoryFlow`）。本仓没有那个 slot，沿用「新建工作区」
/// 的绝对路径输入（SAF 返回 content:// URI，内核要文件系统路径）。原版按窗口
/// focus 重查可用性；这里在打开时与列表变化时各查一次。
library;

import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../dsh/client.dart';
import '../dsh/icons.dart';
import '../dsh/theme.dart';
import '../dsh/workspace_info.dart';

/// 对话框文案（原版 `ui-workspace/src/client/locales.ts` 同键中文）。
class EditWorkspaceLabels {
  const EditWorkspaceLabels._();

  static const String title = '编辑工作区';
  static const String fieldName = '工作区名称';
  static const String fieldFolders = '目录';
  static const String foldersHint =
      '目录的修改对这个工作区的全部会话生效，已有会话从下一轮开始使用新的目录';
  static const String folderMain = '主目录';
  static const String folderMakeMain = '设为主目录';
  static String folderRemove(String name) => '移除 $name';
  static const String folderAdd = '添加文件夹';
  static const String folderUnavailable = '不可用';
  static const String folderUnavailableReason = '这个文件夹不存在，或者不是文件夹';
  static const String errorFoldersUnavailable =
      '标为「不可用」的文件夹不存在或不是文件夹，请移除后重试。';
  static const String errorFoldersInvalid = '有文件夹不存在或不是文件夹，请移除后重试。';
  static const String errorGone = '这个工作区已不存在。';
  static const String errorSaveFailed = '保存失败，请重试。';
  static const String cancel = '取消';
  static const String save = '保存';
}

/// 删除工作区的文案（原版 `ui-workspace/locales.ts` 的 delete.* 同键中文）。
class DeleteWorkspaceLabels {
  const DeleteWorkspaceLabels._();

  /// `delete.workspace` =「删除工作区」（对话框标题，也是菜单项文案）。
  static const String title = '删除工作区';

  /// `delete.desc`：`将把“{name}”从工作区列表中移除。文件夹与会话记录会保留，
  /// 其会话将显示在“未分组”下。`
  static String desc(String name) => '将把“$name”从工作区列表中移除。'
      '文件夹与会话记录会保留，其会话将显示在“未分组”下。';

  /// `delete.pending` =「正在删除工作区…」。
  static const String pending = '正在删除工作区…';

  /// 确认按钮：原版 `t('delete')`（通用「删除」）。
  static const String confirm = '删除';
}

/// 对话框错误行的种类（原版 `ShownError`）。
enum EditWorkspaceErrorKind { foldersInvalid, gone, saveFailed, pick }

/// 保存失败的内核错误码归到三类之一（原版 `failureOf`）。
///
/// 原版读 `WorkspaceCommandError.rpcError.code`；本仓是 [DshRpcError.code]，
/// 与内核码逐字一致（`dsh-core-cpp/src/foundation/status.cc:14-20`）。
EditWorkspaceErrorKind workspaceEditFailureCode(String? code) {
  switch (code) {
    case 'workspace/environment-resources-invalid':
      return EditWorkspaceErrorKind.foldersInvalid;
    case 'workspace/not-found':
    case 'workspace/environment-not-found':
      return EditWorkspaceErrorKind.gone;
    default:
      return EditWorkspaceErrorKind.saveFailed;
  }
}

/// 错误行文案（原版 `errorText`）：被拒的列表在有不可用项时指向那些行。
String workspaceEditErrorText(
  EditWorkspaceErrorKind kind, {
  required bool anyUnavailable,
  String? pickMessage,
}) {
  switch (kind) {
    case EditWorkspaceErrorKind.pick:
      return pickMessage ?? EditWorkspaceLabels.errorSaveFailed;
    case EditWorkspaceErrorKind.foldersInvalid:
      return anyUnavailable
          ? EditWorkspaceLabels.errorFoldersUnavailable
          : EditWorkspaceLabels.errorFoldersInvalid;
    case EditWorkspaceErrorKind.gone:
      return EditWorkspaceLabels.errorGone;
    case EditWorkspaceErrorKind.saveFailed:
      return EditWorkspaceLabels.errorSaveFailed;
  }
}

/// 「设为主目录」的新顺序（原版 `makeMain`）：命中那条挪到最前，其余顺序不变。
List<EnvironmentResource> makeMainResources(
  List<EnvironmentResource> folders,
  String path,
) {
  return <EnvironmentResource>[
    for (final f in folders)
      if (f.path == path) f,
    for (final f in folders)
      if (f.path != path) f,
  ];
}

/// 添加文件夹（原版 `addPicked`）：列过的不重复，kind 固定 dir。
List<EnvironmentResource> addFolderResource(
  List<EnvironmentResource> folders,
  String path,
) {
  if (folders.any((f) => f.path == path)) return folders;
  return <EnvironmentResource>[
    ...folders,
    EnvironmentResource(kind: 'dir', path: path),
  ];
}

/// 移除文件夹（原版 `removeFolder`）。
List<EnvironmentResource> removeFolderResource(
  List<EnvironmentResource> folders,
  String path,
) {
  return <EnvironmentResource>[
    for (final f in folders)
      if (f.path != path) f,
  ];
}

/// 名称是否真的变了（原版 `titleChanged`：未命名时的显示名也算同一个标题）。
bool workspaceTitleChanged(String draft, WorkspaceInfo workspace) {
  final trimmed = draft.trim();
  return trimmed != workspace.title && trimmed != workspace.label;
}

/// 保存计划：只写「变了的」（原版 `save()` 的两个分支）。
class EditWorkspacePlan {
  const EditWorkspacePlan({
    required this.titleChanged,
    required this.foldersChanged,
  });

  final bool titleChanged;
  final bool foldersChanged;

  bool get writesNothing => !titleChanged && !foldersChanged;
}

/// 折出一次保存要写什么。
EditWorkspacePlan planEditWorkspace({
  required String draftTitle,
  required WorkspaceInfo workspace,
  required List<EnvironmentResource> folders,
  required List<EnvironmentResource> listedFolders,
}) {
  return EditWorkspacePlan(
    titleChanged: workspaceTitleChanged(draftTitle, workspace),
    foldersChanged: !sameResources(folders, listedFolders),
  );
}

/// 打开编辑工作区对话框。null = 用户取消或什么都没改。
Future<EditWorkspaceResult?> showEditWorkspaceDialog(
  BuildContext context, {
  required DshClient client,
  required WorkspaceInfo workspace,
}) {
  return showDialog<EditWorkspaceResult>(
    context: context,
    builder: (BuildContext ctx) => _EditWorkspaceDialog(
      client: client,
      pal: DshPalette.of(ctx),
      workspace: workspace,
      environment: client.environmentOf(workspace.id),
    ),
  );
}

/// 对话框落地后的结果。
class EditWorkspaceResult {
  const EditWorkspaceResult({
    this.titleChanged = false,
    this.foldersChanged = false,
  });

  final bool titleChanged;
  final bool foldersChanged;
}

class _EditWorkspaceDialog extends StatefulWidget {
  const _EditWorkspaceDialog({
    required this.client,
    required this.pal,
    required this.workspace,
    required this.environment,
  });

  final DshClient client;
  final DshPalette pal;
  final WorkspaceInfo workspace;
  final EnvironmentInfo? environment;

  @override
  State<_EditWorkspaceDialog> createState() => _EditWorkspaceDialogState();
}

class _EditWorkspaceDialogState extends State<_EditWorkspaceDialog> {
  late final TextEditingController _name =
      TextEditingController(text: widget.workspace.title);

  /// 原版以「列出的文件夹」为基线（`listedFolders`）：保存只写差异。
  late final List<EnvironmentResource> _listedFolders =
      (widget.environment?.resources ?? const <EnvironmentResource>[])
          .toList(growable: false);
  late List<EnvironmentResource> _folders = _listedFolders;

  /// `checkResources` 报回来的不可用路径。
  final Set<String> _unavailable = <String>{};

  bool _saving = false;
  EditWorkspaceErrorKind? _errorKind;
  String? _errorMessage;

  /// 环境还没下发时无法编辑文件夹（原版 `environmentId` 必填）。
  String get _environmentId => widget.environment?.id ?? '';
  bool get _foldersEditable => _environmentId.isNotEmpty;

  /// 原版 `blocked = saving || trimmed == ''`。
  bool get _blocked => _saving || _name.text.trim().isEmpty;

  @override
  void initState() {
    super.initState();
    _name.addListener(_onNameChanged);
    unawaited(_checkFolders(_listedFolders));
  }

  @override
  void dispose() {
    _name.removeListener(_onNameChanged);
    _name.dispose();
    super.dispose();
  }

  void _onNameChanged() {
    setState(() {
      _errorKind = null;
      _errorMessage = null;
    });
  }

  /// 问内核哪些文件夹此刻不可用（原版 `checkFolders`）。失败就当全可用。
  Future<void> _checkFolders(List<EnvironmentResource> resources) async {
    final List<EnvironmentResource> bad =
        await widget.client.checkWorkspaceResources(resources);
    if (!mounted) return;
    setState(() {
      _unavailable
        ..clear()
        ..addAll(bad.map((r) => r.path));
    });
  }

  void _setFolders(List<EnvironmentResource> next) {
    setState(() {
      _folders = next;
      _errorKind = null;
      _errorMessage = null;
    });
    unawaited(_checkFolders(next));
  }

  /// 「添加文件夹」：沿用新建工作区的绝对路径输入（见文件头「安卓差异」）。
  Future<void> _addFolder() async {
    final pal = widget.pal;
    final controller = TextEditingController();
    final String? path = await showDialog<String>(
      context: context,
      builder: (BuildContext ctx) => _PathPromptDialog(
        pal: pal,
        title: EditWorkspaceLabels.folderAdd,
        confirm: EditWorkspaceLabels.folderAdd,
        controller: controller,
      ),
    );
    controller.dispose();
    if (!mounted || path == null || path.isEmpty) return;
    _setFolders(addFolderResource(_folders, path));
  }

  /// 保存（原版 `save()`）：什么都没改就直接关，否则只写变了的。
  Future<void> _save() async {
    if (_blocked) return;
    final String trimmed = _name.text.trim();
    final EditWorkspacePlan plan = planEditWorkspace(
      draftTitle: _name.text,
      workspace: widget.workspace,
      folders: _folders,
      listedFolders: _listedFolders,
    );
    if (plan.writesNothing) {
      Navigator.of(context).pop(const EditWorkspaceResult());
      return;
    }
    setState(() {
      _saving = true;
      _errorKind = null;
      _errorMessage = null;
    });
    // 名字先写：改名失败时文件夹也不该动（两次写都失败同一个工作区就停了）。
    if (plan.titleChanged) {
      final r = await widget.client.editWorkspace(
        widget.workspace.id,
        title: trimmed,
      );
      if (!mounted) return;
      if (r.error != null) {
        setState(() {
          _saving = false;
          _errorKind = EditWorkspaceErrorKind.saveFailed;
          _errorMessage = r.error;
        });
        return;
      }
    }
    if (plan.foldersChanged) {
      final r = await widget.client.updateWorkspaceEnvironment(
        _environmentId,
        resources: _folders,
      );
      if (!mounted) return;
      if (r.error != null) {
        // 原版按内核码分类；本仓 [updateWorkspaceEnvironment] 只回可读文案，
        // 所以这里按文案里的码判定（内核 `error.message` 会带上码）。
        final EditWorkspaceErrorKind kind =
            workspaceEditFailureCode(_codeOf(r.error!));
        setState(() {
          _saving = false;
          _errorKind = kind;
          _errorMessage = r.error;
        });
        if (kind == EditWorkspaceErrorKind.foldersInvalid) {
          unawaited(_checkFolders(_folders));
        }
        return;
      }
    }
    if (!mounted) return;
    Navigator.of(context).pop(EditWorkspaceResult(
      titleChanged: plan.titleChanged,
      foldersChanged: plan.foldersChanged,
    ));
  }

  /// 从内核错误文案里抠出错误码（没有就回 null → `saveFailed`）。
  String? _codeOf(String message) {
    for (final String code in <String>[
      'workspace/environment-resources-invalid',
      'workspace/not-found',
      'workspace/environment-not-found',
    ]) {
      if (message.contains(code)) return code;
    }
    return null;
  }

  @override
  Widget build(BuildContext context) {
    final pal = widget.pal;
    final EditWorkspaceErrorKind? kind = _errorKind;
    final bool anyUnavailable =
        _folders.any((f) => _unavailable.contains(f.path));
    return Dialog(
      backgroundColor: pal.bgBase,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(DshRadius.lg),
      ),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Text(EditWorkspaceLabels.title,
                style: TextStyle(
                    fontSize: 15,
                    height: 22 / 15,
                    fontWeight: FontWeight.w600,
                    color: pal.labelPrimary)),
            const SizedBox(height: 12),
            Semantics(
              label: EditWorkspaceLabels.fieldName,
              child: TextField(
                controller: _name,
                autofocus: true,
                enabled: !_saving,
                // 原版 `selectName`：聚焦即全选。
                onTap: () => _name.selection = TextSelection(
                    baseOffset: 0, extentOffset: _name.text.length),
                style: TextStyle(
                    fontSize: 13,
                    height: 20 / 13,
                    color: pal.labelPrimary),
                // 原版 `startComposition` / `endComposition`：组合中的 Enter 不算保存。
                onChanged: (_) {},
                onSubmitted: (_) {
                  // 输入法组合态（原版 `composing.current`）：组合中的 Enter 不算保存。
                  if (_name.value.composing.isValid) return;
                  unawaited(_save());
                },
                decoration: _fieldDecoration(pal),
              ),
            ),
            const SizedBox(height: 14),
            Text(EditWorkspaceLabels.fieldFolders,
                style: TextStyle(
                    fontSize: 13,
                    height: 20 / 13,
                    fontWeight: FontWeight.w500,
                    color: pal.labelPrimary)),
            const SizedBox(height: 6),
            for (var i = 0; i < _folders.length; i++)
              _FolderRow(
                pal: pal,
                path: _folders[i].path,
                main: i == 0,
                sole: _folders.length == 1,
                editable: _foldersEditable && !_saving,
                unavailable: _unavailable.contains(_folders[i].path),
                onMakeMain: (String path) =>
                    _setFolders(makeMainResources(_folders, path)),
                onRemove: (String path) =>
                    _setFolders(removeFolderResource(_folders, path)),
              ),
            if (_folders.isEmpty)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 6),
                child: Text('这个工作区还没有目录',
                    style: TextStyle(
                        fontSize: 12,
                        height: 18 / 12,
                        color: pal.labelTertiary)),
              ),
            if (_foldersEditable) ...[
              const SizedBox(height: 6),
              InkWell(
                onTap: _saving ? null : _addFolder,
                child: Padding(
                  padding: const EdgeInsets.symmetric(vertical: 8),
                  child: Row(mainAxisSize: MainAxisSize.min, children: <Widget>[
                    DshIcon(
                        path: DshIcons.plus,
                        viewBox: DshIcons.plusVb,
                        size: 14,
                        color: pal.businessPrimary),
                    const SizedBox(width: 6),
                    Text(EditWorkspaceLabels.folderAdd,
                        style: TextStyle(
                            fontSize: 13,
                            height: 20 / 13,
                            color: pal.businessPrimary)),
                  ]),
                ),
              ),
              Text(EditWorkspaceLabels.foldersHint,
                  style: TextStyle(
                      fontSize: 11,
                      height: 16 / 11,
                      color: pal.labelTertiary)),
            ],
            // 错误行（原版 `role=alert` 的一条 error）。
            if (kind != null) ...[
              const SizedBox(height: 8),
              Text(
                workspaceEditErrorText(kind,
                    anyUnavailable: anyUnavailable,
                    pickMessage: _errorMessage),
                style: TextStyle(
                    fontSize: 12,
                    height: 18 / 12,
                    color: DshColors.error),
              ),
            ],
            const SizedBox(height: 8),
            Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: <Widget>[
                TextButton(
                  onPressed: _saving ? null : () => Navigator.of(context).pop(),
                  child: Text(EditWorkspaceLabels.cancel,
                      style: TextStyle(color: pal.labelSecondary)),
                ),
                TextButton(
                  onPressed: _blocked ? null : _save,
                  child: Text(EditWorkspaceLabels.save,
                      style: TextStyle(color: pal.businessPrimary)),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  InputDecoration _fieldDecoration(DshPalette pal) => InputDecoration(
    isDense: true,
    contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
    enabledBorder: OutlineInputBorder(
      borderRadius: BorderRadius.circular(DshRadius.sm),
      borderSide: BorderSide(color: pal.borderL2, width: 0.5),
    ),
    focusedBorder: OutlineInputBorder(
      borderRadius: BorderRadius.circular(DshRadius.sm),
      borderSide: BorderSide(color: pal.businessPrimary, width: 1),
    ),
  );
}

/// 一行文件夹（原版 `FolderRow`）：图标 + 名字 + 父目录（或「不可用」）+ 主目录标签
/// + 「设为主目录」/ 移除键。
class _FolderRow extends StatelessWidget {
  const _FolderRow({
    required this.pal,
    required this.path,
    required this.main,
    required this.sole,
    required this.editable,
    required this.unavailable,
    required this.onMakeMain,
    required this.onRemove,
  });

  final DshPalette pal;
  final String path;
  final bool main;
  final bool sole;
  final bool editable;
  final bool unavailable;
  final ValueChanged<String> onMakeMain;
  final ValueChanged<String> onRemove;

  /// 原版 `folderParts`：名字 = 末段，父目录 = 去掉末段（根目录保留斜杠）。
  static ({String name, String parent}) parts(String path) {
    final RegExp rootExp = RegExp(r'^(?:[/\\]|[A-Za-z]:[/\\])$');
    final int idx = path.lastIndexOf(RegExp(r'[/\\]'));
    if (idx < 0) return (name: path, parent: '');
    final String name = path.substring(idx + 1);
    String parent = path.substring(0, idx + 1);
    if (!rootExp.hasMatch(parent)) {
      parent = parent.replaceFirst(RegExp(r'[/\\]+$'), '');
    }
    return (name: name, parent: parent);
  }

  @override
  Widget build(BuildContext context) {
    final parts = _FolderRow.parts(path);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        children: <Widget>[
          Icon(
            unavailable ? Icons.warning_amber_outlined : Icons.folder_outlined,
            size: 16,
            color: unavailable ? DshColors.warn : pal.labelSecondary,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Tooltip(
              message: path,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  Text(parts.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                          fontSize: 13,
                          height: 20 / 13,
                          color: pal.labelPrimary)),
                  Text(
                    unavailable
                        ? EditWorkspaceLabels.folderUnavailable
                        : parts.parent,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                        fontSize: 11,
                        height: 16 / 11,
                        color: unavailable
                            ? DshColors.warn
                            : pal.labelTertiary),
                  ),
                ],
              ),
            ),
          ),
          if (main)
            Text(EditWorkspaceLabels.folderMain,
                style: TextStyle(
                    fontSize: 11,
                    height: 16 / 11,
                    color: pal.labelSecondary)),
          if (!main && editable)
            TextButton(
              onPressed: unavailable ? null : () => onMakeMain(path),
              child: Text(EditWorkspaceLabels.folderMakeMain,
                  style: const TextStyle(fontSize: 12)),
            ),
          if (editable)
            Semantics(
              button: true,
              label: EditWorkspaceLabels.folderRemove(parts.name),
              child: InkWell(
                onTap: sole ? null : () => onRemove(path),
                child: Padding(
                  padding: const EdgeInsets.all(6),
                  child: Icon(Icons.close,
                      size: 14,
                      color: sole ? pal.labelCaption : pal.labelSecondary),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

/// 输入一个绝对路径的小对话框（「添加文件夹」与「新建工作区」共用同一形态）。
class _PathPromptDialog extends StatelessWidget {
  const _PathPromptDialog({
    required this.pal,
    required this.title,
    required this.confirm,
    required this.controller,
  });

  final DshPalette pal;
  final String title;
  final String confirm;
  final TextEditingController controller;

  @override
  Widget build(BuildContext context) {
    return Dialog(
      backgroundColor: pal.bgBase,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(DshRadius.lg),
      ),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Text(title,
                style: TextStyle(
                    fontSize: 15,
                    height: 22 / 15,
                    fontWeight: FontWeight.w600,
                    color: pal.labelPrimary)),
            const SizedBox(height: 12),
            TextField(
              controller: controller,
              autofocus: true,
              style: TextStyle(
                  fontSize: 13,
                  height: 20 / 13,
                  color: pal.labelPrimary),
              decoration: InputDecoration(
                isDense: true,
                hintText: '/sdcard/Download',
                hintStyle:
                    TextStyle(fontSize: 13, color: pal.labelCaption),
                contentPadding:
                    const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
                enabledBorder: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(DshRadius.sm),
                  borderSide: BorderSide(color: pal.borderL2, width: 0.5),
                ),
                focusedBorder: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(DshRadius.sm),
                  borderSide:
                      BorderSide(color: pal.businessPrimary, width: 1),
                ),
              ),
              onSubmitted: (String v) => Navigator.of(context).pop(v.trim()),
            ),
            const SizedBox(height: 8),
            Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: <Widget>[
                TextButton(
                  onPressed: () => Navigator.of(context).pop(),
                  child: Text(EditWorkspaceLabels.cancel,
                      style: TextStyle(color: pal.labelSecondary)),
                ),
                TextButton(
                  onPressed: () =>
                      Navigator.of(context).pop(controller.text.trim()),
                  child: Text(confirm,
                      style: TextStyle(color: pal.businessPrimary)),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

/// 删除工作区确认对话框（原版 `rows/WorkspaceDialogs.tsx` 的 WorkspaceDialogs）。
///
/// 原版语义逐条照：
///   * `tone="warning"`、标题 `delete.workspace`、描述 `delete.desc`（带工作区名）；
///   * 底部「取消」+「删除」（删除键是 outline + danger 配色）；
///   * 删除进行中：两个键都禁用，并显示 `delete.pending`（role=status）；
///   * 失败：弹 `role=alert` 的错误行，对话框**不关**（原版 `closeDelete` 在
///     deleting 时也不关）；
///   * 成功：原版要等列表投影里真的没有这一行了才关（避免下一帧还挂着旧行），
///     本仓 `deleteWorkspace` 成功时已同步摘行，所以成功后直接关。
///
/// 返回 true 表示删除完成，false 表示取消。
Future<bool> showDeleteWorkspaceDialog(
  BuildContext context, {
  required DshClient client,
  required WorkspaceInfo workspace,
}) {
  return showDialog<bool>(
    context: context,
    builder: (BuildContext ctx) => _DeleteWorkspaceDialog(
      client: client,
      pal: DshPalette.of(ctx),
      workspace: workspace,
    ),
  ).then((bool? v) => v == true);
}

class _DeleteWorkspaceDialog extends StatefulWidget {
  const _DeleteWorkspaceDialog({
    required this.client,
    required this.pal,
    required this.workspace,
  });

  final DshClient client;
  final DshPalette pal;
  final WorkspaceInfo workspace;

  @override
  State<_DeleteWorkspaceDialog> createState() => _DeleteWorkspaceDialogState();
}

class _DeleteWorkspaceDialogState extends State<_DeleteWorkspaceDialog> {
  bool _deleting = false;
  String? _error;

  void _close() {
    if (_deleting) return;
    Navigator.of(context).pop(false);
  }

  Future<void> _confirm() async {
    if (_deleting) return;
    setState(() {
      _deleting = true;
      _error = null;
    });
    final r = await widget.client.deleteWorkspace(widget.workspace.id);
    if (!mounted) return;
    if (r.error != null) {
      setState(() {
        _deleting = false;
        _error = r.error;
      });
      return;
    }
    Navigator.of(context).pop(true);
  }

  @override
  Widget build(BuildContext context) {
    final pal = widget.pal;
    final String? error = _error;
    return Dialog(
      backgroundColor: pal.bgBase,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(DshRadius.lg),
      ),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            // 原版 `tone="warning"`：标题带警示图标与错误色。
            Row(
              children: <Widget>[
                Icon(Icons.warning_amber_outlined,
                    size: 18, color: DshColors.warn),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(DeleteWorkspaceLabels.title,
                      style: TextStyle(
                          fontSize: 15,
                          height: 22 / 15,
                          fontWeight: FontWeight.w600,
                          color: pal.labelPrimary)),
                ),
              ],
            ),
            const SizedBox(height: 10),
            Text(
              DeleteWorkspaceLabels.desc(widget.workspace.label),
              style: TextStyle(
                  fontSize: 13,
                  height: 20 / 13,
                  color: pal.labelSecondary),
            ),
            if (_deleting) ...[
              const SizedBox(height: 8),
              Text(DeleteWorkspaceLabels.pending,
                  style: TextStyle(
                      fontSize: 12,
                      height: 18 / 12,
                      color: pal.labelTertiary)),
            ],
            if (error != null) ...[
              const SizedBox(height: 8),
              Text(error,
                  style: TextStyle(
                      fontSize: 12,
                      height: 18 / 12,
                      color: DshColors.error)),
            ],
            const SizedBox(height: 8),
            Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: <Widget>[
                TextButton(
                  onPressed: _deleting ? null : _close,
                  child: Text(EditWorkspaceLabels.cancel,
                      style: TextStyle(color: pal.labelSecondary)),
                ),
                TextButton(
                  onPressed: _deleting ? null : _confirm,
                  // 原版删除键是 outline + danger 配色（`css.deleteAction`）。
                  child: Text(DeleteWorkspaceLabels.confirm,
                      style: TextStyle(color: DshColors.error)),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}