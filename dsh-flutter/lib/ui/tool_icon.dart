import 'package:material_ui/material_ui.dart';

/// 工具名 → 图标 / 本地化动词的映射。
///
/// 原版每个工具视图注册自己的 leading 图标与标题
/// （`packages/client/ui-tool/src/client/tool/components/ToolRow.tsx:462-476`
/// 把 `icon` / `title` 交给共享的 `DisclosureRow` 渲染）。
/// 移植版没有插件注册表，这里用一张 switch 表近似：图标统一走 Material，
/// 因为 16px 图标位里放 14px 线性图标时，二者视觉分量已经足够接近。

/// 返回工具行左侧的图标。
///
/// 参数 [name] 是内核下发的工具名（`pwsh`、`read_file` 等）。
IconData toolIconFor(String name) {
  switch (name) {
    case 'read':
    case 'read_file':
      return Icons.description_outlined;
    case 'write':
    case 'write_file':
      return Icons.edit_outlined;
    case 'glob':
      return Icons.folder_open_outlined;
    case 'grep':
      return Icons.search;
    case 'shell':
    case 'pwsh':
      return Icons.terminal;
    case 'todo_write':
      return Icons.checklist;
    case 'web_search':
      return Icons.travel_explore;
    case 'web_fetch':
      return Icons.download_outlined;
    case 'image_search':
      return Icons.image_search;
    default:
      return Icons.extension_outlined;
  }
}

/// 返回工具行的标题（本地化动词）。
///
/// 原版标题来自 locale 字典（`ui-conversation/src/client/locales.ts` 的
/// `tool.*` 条目）；移植版只覆盖内置工具，未知工具名原样显示。
String toolTitleFor(String name) {
  switch (name) {
    case 'read':
    case 'read_file':
      return '读取';
    case 'write':
    case 'write_file':
      return '写入';
    case 'glob':
      return '查找文件';
    case 'grep':
      return '搜索内容';
    case 'shell':
    case 'pwsh':
      return '执行命令';
    case 'todo_write':
      return '更新待办';
    case 'web_search':
      return '搜索网页';
    case 'web_fetch':
      return '抓取网页';
    case 'image_search':
      return '图片搜索';
    default:
      return name;
  }
}
