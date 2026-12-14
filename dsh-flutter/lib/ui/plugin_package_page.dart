/// 推荐卡「查看详情」落地的那一页：某插件在已装清单里的详情。
///
/// 原版依据（路径相对 node_modules/@deepseek-ai/）：
///   * 入口：推荐卡正文整块是「查看详情」按钮 ——
///     dsh-client-ui-plugin-recommendations/src/client/Card.tsx:131-137
///     （`aria-label={t('detailsFor', { title })}`、`onClick={() => openDetails(name)}`）；
///     openDetails 的实现是 `ctx.pluginNavigation.openBundle(packageName)` ——
///     dsh-client-ui-plugin-recommendations/src/client/mount.ts:41。
///   * 落地：插件页切到「已安装」页签并进 package 视图 ——
///     dsh-client-ui-plugin-manager/src/client/index.ts:159-163。
///   * package 视图的头：字号与「返回列表」面包屑来自
///     PluginManagerPage（`setView({kind:'list'})` 是唯一的返回动作，index.ts:154-158）。
///
/// 手机上把内核 `plugin/list` 的一行原样摊开：标题 + 版本/来源/入口 + 归属 + 目录 +
/// 运行状态 + 端点 + 加载失败原文 + 详细介绍。数据全部来自已移植的
/// [PluginsInstallPage] 同款端点（plugin/list、plugin/slots、plugin/endpoints、
/// fs/readFile），**不编任何新字段**。
library;

import 'package:material_ui/material_ui.dart';

import '../dsh/client.dart';
import '../dsh/theme.dart';
import 'plugin_detail_document.dart';
import 'plugin_detail_section.dart';
import 'plugin_market_page.dart' show DshButton, DshButtonSize, DshButtonVariant, DshTag, DshTagTone;

/// 某插件在 `plugin/list` 里的那一行（内核 install_rpc.cc 的 PluginList 回包）。
class PluginRecord {
  const PluginRecord({
    required this.id,
    required this.name,
    required this.version,
    required this.entry,
    required this.source,
    required this.dir,
    required this.platform,
    required this.inject,
    required this.installedAt,
  });

  final String id;
  final String name;
  final String version;
  final String entry;
  final String source;
  final String dir;
  final String platform;
  final List<String> inject;
  final int installedAt;

  static const PluginRecord unknown = PluginRecord(
    id: '',
    name: '',
    version: '',
    entry: '',
    source: '',
    dir: '',
    platform: '',
    inject: <String>[],
    installedAt: 0,
  );

  /// 原版 platform 的浏览器插件档（'web'）。
  bool get isStock => platform.toLowerCase() == 'web';

  factory PluginRecord.fromJson(Map<String, dynamic> m) {
    final raw = m['inject'];
    final inject = raw is List
        ? raw.map((Object? e) => e.toString()).where((String s) => s.isNotEmpty).toList(growable: false)
        : const <String>[];
    return PluginRecord(
      id: m['id'] as String? ?? '',
      name: m['name'] as String? ?? '',
      version: m['version'] as String? ?? '',
      entry: m['entry'] as String? ?? '',
      source: m['source'] as String? ?? '',
      dir: m['dir'] as String? ?? '',
      platform: m['platform'] as String? ?? '',
      inject: inject,
      installedAt: (m['installedAt'] as num?)?.toInt() ?? 0,
    );
  }
}

/// 插件 package 页（推荐卡 openBundle 的落地页）。
///
/// 传 [packageName] 即按包名查；查不到时落回插件列表（原版
/// pluginNavigation.openBundle 的「An absent bundle displays the plugin list after loading」，
/// index.ts:53-55）。[onOpenList] 是「看别的插件」：回到列表入口。
class PluginPackagePage extends StatefulWidget {
  const PluginPackagePage({
    super.key,
    required this.client,
    required this.packageName,
    this.onOpenList,
  });

  final DshClient client;

  /// npm 包名（推荐卡的 details.name / markets entry.name）。
  final String packageName;

  final VoidCallback? onOpenList;

  @override
  State<PluginPackagePage> createState() => _PluginPackagePageState();
}

class _PluginPackagePageState extends State<PluginPackagePage> {
  bool _loading = true;
  String? _error;
  PluginRecord? _record;

  /// 运行期状态：出现在 plugin/slots 里 = 已载入。
  bool _loaded = false;
  List<String> _endpoints = const <String>[];

  /// plugin/load 或安装时留下的失败原文。
  String? _loadError;

  @override
  void initState() {
    super.initState();
    _reload();
  }

  Future<void> _reload() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final Map<String, dynamic> v = await widget.client.rpc('plugin/list', <String, dynamic>{});
      final List<Object?> list = v['plugins'] as List<Object?>? ?? const <Object?>[];
      PluginRecord? found;
      for (final Object? raw in list) {
        if (raw is! Map) continue;
        final PluginRecord record = PluginRecord.fromJson(Map<String, dynamic>.from(raw));
        if (record.id == widget.packageName || record.name == widget.packageName) {
          found = record;
          break;
        }
      }
      // 运行期状态：只读诊断端点，失败都当作「未知」。
      var loaded = false;
      List<String> endpoints = const <String>[];
      if (found != null) {
        try {
          final Map<String, dynamic> slots = await widget.client.rpc('plugin/slots', <String, dynamic>{});
          final List<Object?> rows = slots['plugins'] as List<Object?>? ?? const <Object?>[];
          loaded = rows.any((Object? e) => e is Map && e['id'] == found!.id);
        } catch (_) {
          // 老内核没有该端点。
        }
        try {
          final Map<String, dynamic> eps = await widget.client.rpc('plugin/endpoints', <String, dynamic>{});
          final List<Object?> paths = eps['endpoints'] as List<Object?>? ?? const <Object?>[];
          endpoints = paths
              .map((Object? e) => e.toString())
              .where((String p) => p.startsWith('${found!.id}/'))
              .toList(growable: false);
          if (endpoints.isNotEmpty) loaded = true;
        } catch (_) {
          // 同上。
        }
      }
      if (!mounted) return;
      setState(() {
        _loading = false;
        _record = found;
        _loaded = loaded;
        _endpoints = endpoints;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = _describe(e);
      });
    }
  }

  static String _describe(Object error) {
    const String prefix = 'Bad state: ';
    final String text = error.toString();
    return text.startsWith(prefix) ? text.substring(prefix.length) : text;
  }

  /// 详细介绍：包目录里的 locale `meta.detail` → README（[DetailDocumentRead]）。
  ///
  /// 读文件走内核 `fs/readFile`（扁平 `{path, maxBytes}`）。每一步失败都带着
  /// 原版的五档之一抛出，UI 直接翻成那句话。
  Future<String?> _readDetail(PluginRecord record) async {
    if (record.dir.isEmpty) {
      throw const DetailReadException(DetailFailureKind.other, 'no dir');
    }
    for (final String language in detailLanguageChain('zh-CN')) {
      for (final String fileName in detailLocaleFileNames(language)) {
        final String path = detailJoinPath(record.dir, 'locale/$fileName.json');
        final Map<String, dynamic>? value = await _readFile(path, throwNotFound: false);
        if (value == null) continue;
        final DetailLocaleDeclaration declared;
        try {
          declared = DetailLocaleDeclaration.fromLocaleFile(value['content'] as String? ?? '');
        } catch (_) {
          throw const DetailReadException(DetailFailureKind.invalid, 'locale');
        }
        if (declared.invalid) {
          throw const DetailReadException(DetailFailureKind.invalid, 'meta.detail');
        }
        final String? detailPath = declared.path;
        if (detailPath != null) {
          final Map<String, dynamic>? doc =
              await _readFile(detailJoinPath(record.dir, detailPath), throwNotFound: false);
          if (doc == null) {
            throw const DetailReadException(DetailFailureKind.invalid, 'named file missing');
          }
          final DetailDocumentRead read = detailReadFromFsValue(detailPath, doc);
          if (read.failure != null) {
            throw DetailReadException(read.failure!, detailPath);
          }
          return read.markdown;
        }
        // 这个语言没有声明：原版 break 到下一个语言。
        break;
      }
    }
    for (final String name in kReadmeNames) {
      final Map<String, dynamic>? doc =
          await _readFile(detailJoinPath(record.dir, name), throwNotFound: false);
      if (doc == null) continue;
      final DetailDocumentRead read = detailReadFromFsValue(name, doc);
      if (read.failure != null) throw DetailReadException(read.failure!, name);
      return read.markdown;
    }
    return null;
  }

  /// 读一个文件；不存在返回 null（`throwNotFound: false`），其它错误带种类抛出。
  Future<Map<String, dynamic>?> _readFile(String path, {required bool throwNotFound}) async {
    try {
      return await widget.client.rpc('fs/readFile', <String, dynamic>{
        'path': path,
        // 原版详细介绍的大小上限远大于内核缺省 256KB；这里不设自己的上限，
        // 只把内核的 truncated 翻成 too-large。
        'maxBytes': 4 * 1024 * 1024,
      });
    } catch (e) {
      final String? code = e is DshRpcError ? e.code : null;
      if (code == 'gateway/not-found') {
        if (throwNotFound) {
          throw DetailReadException(DetailFailureKind.invalid, path);
        }
        return null;
      }
      throw DetailReadException(detailFailureFromCode(code), path);
    }
  }

  @override
  Widget build(BuildContext context) {
    final DshPalette pal = DshPalette.of(context);
    final PluginRecord? record = _record;
    return Scaffold(
      backgroundColor: pal.bgBase,
      body: SafeArea(
        child: RefreshIndicator(
          color: pal.businessPrimary,
          backgroundColor: pal.bgBase,
          onRefresh: _reload,
          child: ListView(
            physics: const AlwaysScrollableScrollPhysics(),
            padding: const EdgeInsets.fromLTRB(20, 28, 20, 48),
            children: <Widget>[
              DetailBackCrumb(onTap: () => Navigator.of(context).maybePop()),
              const SizedBox(height: 16),
              if (_loading)
                Text(
                  '正在读取插件…',
                  style: TextStyle(fontSize: 13, height: 20 / 13, color: pal.labelTertiary),
                )
              else if (_error != null)
                Text(
                  '暂时无法读取插件。',
                  style: TextStyle(fontSize: 13, height: 20 / 13, color: DshColors.error),
                )
              else if (record == null)
                _notListed(pal)
              else ...<Widget>[
                _head(pal, record),
                if (_loadError != null) ...<Widget>[
                  const SizedBox(height: 12),
                  Text(
                    _loadError!,
                    style: TextStyle(fontSize: 12, height: 18 / 12, color: DshColors.error),
                  ),
                ],
                const SizedBox(height: 20),
                PluginDetailSection(
                  pal: pal,
                  read: () => _readDetail(record),
                ),
                const SizedBox(height: 20),
                _facts(pal, record),
              ],
            ],
          ),
        ),
      ),
    );
  }

  /// 包不在清单里：原版回到列表（index.ts:53-55）；这里给一条回去的路。
  Widget _notListed(DshPalette pal) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Text(
          widget.packageName,
          style: TextStyle(
            fontFamily: DshFonts.code,
            fontSize: 14,
            height: 20 / 14,
            color: pal.labelPrimary,
          ),
        ),
        const SizedBox(height: 8),
        Text(
          '这个插件还没有安装。',
          style: TextStyle(fontSize: 13, height: 20 / 13, color: pal.labelTertiary),
        ),
        const SizedBox(height: 12),
        if (widget.onOpenList != null)
          DshButton(
            label: '查看已安装插件',
            size: DshButtonSize.sm,
            variant: DshButtonVariant.outline,
            onPressed: widget.onOpenList,
          ),
      ],
    );
  }

  /// 头：48 图标 + 标题（20/28 500）+ 版本/来源/入口（plugin detail head 同款）。
  Widget _head(DshPalette pal, PluginRecord record) {
    final String title = record.name.isNotEmpty ? record.name : record.id;
    final String meta = <String>[
      if (record.version.isNotEmpty) record.version,
      if (record.source.isNotEmpty) record.source,
      if (record.entry.isNotEmpty) '入口 ${record.entry}',
    ].join(' · ');
    return Row(
      crossAxisAlignment: CrossAxisAlignment.center,
      children: <Widget>[
        Container(
          width: 48,
          height: 48,
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(DshRadius.lg),
            border: Border.all(color: pal.borderL3, width: 0.5),
          ),
          child: Center(
            child: Icon(Icons.extension, size: 20, color: pal.labelSecondary),
          ),
        ),
        const SizedBox(width: 14),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Text(
                title,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 20,
                  height: 28 / 20,
                  fontWeight: FontWeight.w500,
                  color: pal.labelPrimary,
                ),
              ),
              if (meta.isNotEmpty)
                Text(
                  meta,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12,
                    height: 18 / 12,
                    color: pal.labelTertiary,
                  ),
                ),
            ],
          ),
        ),
        const SizedBox(width: 8),
        DshTag(
          label: _loaded ? '运行中' : '未载入',
          tone: _loaded ? DshTagTone.success : DshTagTone.neutral,
        ),
      ],
    );
  }

  /// 事实行：目录、归属、注入依赖、端点、安装时间。
  Widget _facts(DshPalette pal, PluginRecord record) {
    final List<(String, String)> facts = <(String, String)>[
      ('包名', record.id),
      if (record.dir.isNotEmpty) ('目录', record.dir),
      if (record.platform.isNotEmpty) ('平台', record.platform),
      ('归属', '全局'),
      if (record.inject.isNotEmpty) ('注入依赖', record.inject.join('、')),
      if (_endpoints.isNotEmpty) ('端点', _endpoints.join('、')),
      if (record.installedAt > 0)
        (
          '安装时间',
          DateTime.fromMillisecondsSinceEpoch(record.installedAt)
              .toLocal()
              .toString()
              .split('.')
              .first,
        ),
    ];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        for (final (String, String) fact in facts)
          Padding(
            padding: const EdgeInsets.only(bottom: 6),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                SizedBox(
                  width: 76,
                  child: Text(
                    fact.$1,
                    style: TextStyle(
                      fontSize: 11,
                      height: 17 / 11,
                      color: pal.labelTertiary,
                    ),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: SelectableText(
                    fact.$2,
                    style: TextStyle(
                      fontSize: 12,
                      height: 17 / 12,
                      color: pal.labelSecondary,
                    ),
                  ),
                ),
              ],
            ),
          ),
      ],
    );
  }
}