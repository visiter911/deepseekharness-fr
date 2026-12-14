/// W4 批数据层行为测试（文案取值、版本号格式、引用识别、查看器候选、
/// 已更新判定、持久化往返、文件菜单行）。
library;

import 'package:dsh_flutter/dsh/w4_document_preview.dart';
import 'package:dsh_flutter/dsh/w4_file_reference.dart';
import 'package:dsh_flutter/dsh/w4_locale.dart';
import 'package:dsh_flutter/dsh/w4_local_store.dart';
import 'package:dsh_flutter/ui/w4_files_menu.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('文案逐字取自原版字典', () {
    test('版本号复制与本地构建标题', () {
      expect(kW4VersionCopied, '版本号复制成功');
      expect(kW4BrandLocalBuild, 'DSH 本地构建');
    });

    test('文档预览已更新条与重新载入', () {
      expect(kW4ChangedNotice, '文件已更新，当前显示为旧内容');
      expect(kW4ReloadNow, '重新载入');
      expect(kW4AutoRefresh, '自动刷新');
      expect(w4AutoRefreshToggleLabel(true), '关闭自动刷新');
      expect(w4AutoRefreshToggleLabel(false), '开启自动刷新');
    });

    test('打开方式 / 纯文本 / 不支持预览', () {
      expect(kW4OpenWith, '打开方式');
      expect(kW4ViewerText, '纯文本');
      expect(kW4UnsupportedFile, '该格式文件暂时无法预览');
    });

    test('占位符成句', () {
      expect(w4PreviewUnavailable('文件不存在'), '读取失败：文件不存在');
      expect(w4FilesUnavailable('boo'), '读取失败：boo');
      expect(w4FileOpenFailedText('a/b.txt'),
          '无法打开“a/b.txt”，请重试或关闭此提示');
    });

    test('缺值时不吞占位符', () {
      expect(w4Format('读取失败：{message}', <String, String>{}),
          '读取失败：{message}');
      expect(w4Format('{a} 和 {b}', <String, String>{'a': '1'}), '1 和 {b}');
    });
  });

  group('本地构建版本号（SidebarRoot.tsx:48-56）', () {
    test('无版本时为 null（原版退到纯鱼形）', () {
      expect(w4LocalBuildVersion(), isNull);
      expect(w4LocalBuildVersion(version: ''), isNull);
    });

    test('版本 / 版本+commit / 版本+commit+dirty', () {
      expect(w4LocalBuildVersion(version: '1.9.11'), '1.9.11');
      expect(w4LocalBuildVersion(version: '1.9.11', commit: 'abc123'),
          '1.9.11-abc123');
      expect(
          w4LocalBuildVersion(version: '1.9.11', commit: 'abc123', dirty: true),
          '1.9.11-abc123-dirty');
      expect(w4LocalBuildVersion(version: '1.9.11', dirty: true), '1.9.11-dirty');
      expect(w4LocalBuildVersion(version: '1.9.11', commit: ''), '1.9.11');
    });
  });

  group('@ 引用识别（user-text-rules.ts:16-39）', () {
    test('普通文件引用：路径与 label', () {
      final W4ReferenceMatch? m = w4FileReference('看下 @src/main.dart 吧', 0);
      expect(m, isNotNull);
      expect(m!.path, 'src/main.dart');
      expect(m.label, 'main.dart');
      expect(m.raw, '@src/main.dart');
      expect(m.start, 3);
      expect(m.end, 3 + '@src/main.dart'.length);
      expect(m.isFolder, isFalse);
    });

    test('尾部标点被剥掉', () {
      final W4ReferenceMatch? m = w4FileReference('@a/b.txt 看这里', 0);
      expect(m!.raw, '@a/b.txt');
      // 尾标点是**紧贴 token** 的，token 中间的和词尾之外的都不算。
      final W4ReferenceMatch? tail = w4FileReference('@a/b.txt，', 0);
      expect(tail!.raw, '@a/b.txt');
      expect(m.path, 'a/b.txt');
      final W4ReferenceMatch? m2 = w4FileReference('@x.md。', 0);
      expect(m2!.raw, '@x.md');
      // 行尾标点（token 后面没有空白）也算尾部标点。
      final W4ReferenceMatch? m3 = w4FileReference('见 @y.rs:', 0);
      expect(m3!.raw, '@y.rs');
    });

    test('引号包裹路径里的标点原样保留', () {
      final W4ReferenceMatch? m = w4FileReference('@"a/b,ok.md"', 0);
      expect(m!.raw, '@"a/b,ok.md"');
      expect(m.path, 'a/b,ok.md');
      expect(m.label, 'b,ok.md');
    });

    test('文件夹规则必须尾斜杠，两条规则互斥', () {
      final W4ReferenceMatch? folder = w4FolderReference('见 @lib/src/', 0);
      expect(folder, isNotNull);
      expect(folder!.isFolder, isTrue);
      expect(folder.path, 'lib/src/');
      expect(folder.label, 'src');
      expect(w4FileReference('见 @lib/src/', 0), isNull);
      expect(w4FolderReference('见 @lib/src/a.ts', 0), isNull);
    });

    test('@ 前面必须是空白或行首（邮箱不触发）', () {
      expect(w4FileReference('mail me at a@b.com', 0), isNull);
      expect(w4FileReference('@x.txt', 0), isNotNull);
    });

    test('单个 @ 不算引用', () {
      expect(w4FileReference('@ ', 0), isNull);
      expect(w4FileReference('@', 0), isNull);
    });

    test('scan 能同一段里认出文件夹与文件', () {
      final List<W4ReferenceMatch> refs = w4ScanReferences('@a/ 和 @b.txt 都在');
      expect(refs.length, 2);
      expect(refs[0].isFolder, isTrue);
      expect(refs[0].path, 'a/');
      expect(refs[1].isFolder, isFalse);
      expect(refs[1].path, 'b.txt');
    });

    test('分段：普通段与 chip 交替，拼回去等于原文', () {
      const String text = '前 @a.txt 中 @d/ 后';
      final List<W4ReferenceSegment> segs = w4SegmentReferences(text);
      expect(segs.length, 5);
      expect(segs[0].isChip, isFalse);
      expect(segs[1].isChip, isTrue);
      expect(segs[2].isChip, isFalse);
      expect(segs[3].isChip, isTrue);
      expect(segs[4].isChip, isFalse);
      expect(segs.map((W4ReferenceSegment s) => s.text).join(), text);
    });

    test('反斜杠路径的 label 取最后一段', () {
      final W4ReferenceMatch? m = w4FileReference(r'@C:\x\y.md ', 0);
      expect(m!.label, 'y.md');
    });

    test('打开路径：文件去 @，引号去首尾；文件夹不可开', () {
      expect(w4ReferenceOpenPath(w4FileReference('@a/b.txt', 0)!), 'a/b.txt');
      expect(w4ReferenceOpenPath(w4FileReference('@"a b.txt"', 0)!), 'a b.txt');
      expect(w4ReferenceOpenPath(w4FolderReference('@d/', 0)!), isNull);
    });

    test('点击成功 / 失败 / 重试（FileReference.tsx:33-58）', () {
      final W4ReferenceMatch ref = w4FileReference('@a.txt', 0)!;
      final List<String> opened = <String>[];
      final W4FileOpenAttempt ok = w4TryOpenReference(
        ref,
        open: (String path) => opened.add(path),
      );
      expect(ok.success, isTrue);
      expect(opened, <String>['a.txt']);
      expect(ok.dialog.visible, isFalse);

      final W4FileOpenAttempt bad = w4TryOpenReference(
        ref,
        open: (String path) => throw StateError('session closed'),
      );
      expect(bad.success, isFalse);
      expect(bad.dialog.visible, isTrue);
      expect(bad.dialog.title, '无法打开文件');
      expect(bad.dialog.description, '无法打开“a.txt”，请重试或关闭此提示');
      expect(bad.dialog.closeLabel, '关闭');
      expect(bad.dialog.retryLabel, '重试');

      var failures = 1;
      final W4FileOpenAttempt retry = w4RetryOpen(
        bad.dialog,
        open: (String path) {
          if (failures-- > 0) throw StateError('still gone');
        },
      );
      expect(retry.dialog.visible, isTrue);
      expect(w4RetryOpen(bad.dialog, open: (String path) {}).dialog.visible,
          isFalse);
    });
  });

  group('查看器候选（TextPreview.tsx:81-88 / registry.ts:41-54）', () {
    const W4ViewerDef md = W4ViewerDef(
      id: 'markdown',
      extensions: <String>['md', 'markdown'],
      title: 'Markdown',
    );
    const W4ViewerDef png = W4ViewerDef(
      id: 'image',
      extensions: <String>['png', 'jpg'],
      binaryExtensions: <String>['png', 'jpg'],
      title: '图片',
      loading: W4LoadMode.bytesComplete,
    );
    const W4ViewerDef compound = W4ViewerDef(
      id: 'archive',
      extensions: <String>['tar.gz', 'gz'],
      title: '压缩包',
    );

    test('后缀匹配忽略大小写、支持复合后缀', () {
      expect(w4MatchedSuffixLength('a.tar.gz', const <String>['tar.gz']), 6);
      expect(w4MatchedSuffixLength('a.txt', const <String>['.txt']), 3);
      expect(w4MatchedSuffixLength('a.txt', const <String>['md']), 0);
      expect(w4DocumentFileName(r'C:\x\A.MD'), 'a.md');
    });

    test('.md 同时命中 markdown 与纯文本，菜单出现', () {
      final W4PreviewChoice c =
          w4PreviewChoice(<W4ViewerDef>[md, kW4PlainTextViewer], 'notes.md');
      expect(c.candidates.length, 2);
      expect(c.selected!.id, 'markdown');
      expect(c.offerOpenWith, isTrue);
      expect(c.menuItems.map((W4MenuOption o) => o.label).toList(),
          <String>['Markdown', '纯文本']);
    });

    test('手选纯文本后选中项跟着变', () {
      final W4PreviewChoice c = w4PreviewChoice(
        <W4ViewerDef>[md, kW4PlainTextViewer],
        'notes.md',
        rendererId: kW4PlainBodyId,
      );
      expect(c.selected!.id, kW4PlainBodyId);
    });

    test('手选一个不存在的 id 时回落到第一个候选', () {
      final W4PreviewChoice c = w4PreviewChoice(
        <W4ViewerDef>[md, kW4PlainTextViewer],
        'notes.md',
        rendererId: 'nope',
      );
      expect(c.selected!.id, 'markdown');
    });

    test('.txt 只有一个查看器：不出现打开方式菜单', () {
      final W4PreviewChoice c =
          w4PreviewChoice(<W4ViewerDef>[kW4PlainTextViewer], 'a.txt');
      expect(c.candidates.length, 1);
      expect(c.offerOpenWith, isFalse);
      expect(c.selected!.id, kW4PlainBodyId);
    });

    test('二进制扩展命中时不给纯文本兜底', () {
      final W4PreviewChoice c =
          w4PreviewChoice(<W4ViewerDef>[png, kW4PlainTextViewer], 'shot.png');
      expect(c.candidates.length, 1);
      expect(c.selected!.id, 'image');
      expect(c.offerOpenWith, isFalse);
    });

    test('已知二进制后缀无渲染器：无候选、给不支持预览', () {
      final W4PreviewChoice c =
          w4PreviewChoice(<W4ViewerDef>[kW4PlainTextViewer], 'a.docx');
      expect(c.candidates, isEmpty);
      expect(c.selected, isNull);
      expect(w4UnsupportedLine(c), '该格式文件暂时无法预览');
      final W4PreviewChoice key =
          w4PreviewChoice(<W4ViewerDef>[kW4PlainTextViewer], 'a.key');
      expect(key.unviewable, isFalse);
      expect(key.selected!.id, kW4PlainBodyId);
      expect(w4UnsupportedLine(key), isNull);
    });

    test('排序：后缀长的在前，builtin 垫后，同长按注册顺序', () {
      final List<W4ViewerDef> defs = <W4ViewerDef>[
        const W4ViewerDef(id: 'short', extensions: <String>['gz'], title: 'sh'),
        compound,
        const W4ViewerDef(
            id: 'builtin',
            extensions: <String>['tar.gz'],
            builtin: true,
            title: 'bi'),
      ];
      final List<W4ViewerDef> matched = w4MatchingPreviews(defs, 'x.tar.gz');
      // builtin 的 band 永远垫后（registry.ts:48,52：right.rank - left.rank 先判），
      // 所以同后缀长度的 competitor 排在它前面。
      expect(matched.map((W4ViewerDef d) => d.id).toList(),
          <String>['archive', 'short', 'builtin']);
    });
  });

  group('文件已更新 / 自动刷新（TextPreview.tsx:189-201）', () {
    test('版本没变：不算已更新', () {
      const W4TextTabState s =
          W4TextTabState(version: 'v1', observedVersion: 'v1');
      expect(w4TextChanged(s, observedVersion: 'v1'), isFalse);
      expect(w4ShowChangedBanner(s, observedVersion: 'v1'), isFalse);
    });

    test('元数据版本变了：已更新条出现', () {
      const W4TextTabState s =
          W4TextTabState(version: 'v1', observedVersion: 'v1');
      expect(w4TextChanged(s, observedVersion: 'v2'), isTrue);
      expect(w4ShowChangedBanner(s, observedVersion: 'v2'), isTrue);
    });

    test('版本已被本次读观察过：不再算已更新', () {
      const W4TextTabState s =
          W4TextTabState(version: 'v1', observedVersion: 'v2');
      expect(w4TextChanged(s, observedVersion: 'v2'), isFalse);
    });

    test('从未读过（version 为空）：不算已更新', () {
      const W4TextTabState s = W4TextTabState();
      expect(w4TextChanged(s, observedVersion: 'v9'), isFalse);
    });

    test('渲染器依赖脏了也算已更新', () {
      const W4TextTabState s = W4TextTabState(version: 'v1');
      expect(w4TextChanged(s, resourcesDirty: true), isTrue);
    });

    test('自动刷新：只在 开 + 有内容 + 不在读 + live 时重载', () {
      const W4TextTabState s =
          W4TextTabState(version: 'v1', observedVersion: 'v1');
      expect(w4ShouldAutoReload(s, observedVersion: 'v2', hasContent: true),
          isTrue);
      expect(w4ShouldAutoReload(s, observedVersion: 'v2', hasContent: false),
          isFalse);
      expect(
          w4ShouldAutoReload(s,
              observedVersion: 'v2', hasContent: true, metaLive: false),
          isFalse);
      expect(
          w4ShouldAutoReload(
              const W4TextTabState(
                  autoRefresh: false, version: 'v1', observedVersion: 'v1'),
              observedVersion: 'v2',
              hasContent: true),
          isFalse);
      expect(
          w4ShouldAutoReload(
              const W4TextTabState(
                  version: 'v1', observedVersion: 'v1', loading: true),
              observedVersion: 'v2',
              hasContent: true),
          isFalse);
    });
  });

  group('上次打开的页面（BrowserPersistence.ts:18-44）', () {
    test('checkpoint 只留一条，current 取索引那条，title 取 hostname', () {
      final W4BrowserTabState s = W4BrowserTabState.checkpoint(
          W4BrowserTarget.fromUrl('https://example.com/a'));
      expect(s.entries.length, 1);
      expect(s.index, 0);
      expect(s.current!.url, 'https://example.com/a');
      expect(s.current!.title, 'example.com');
    });

    test('索引越界时没有当前地址', () {
      const W4BrowserTabState s = W4BrowserTabState(
        entries: <W4BrowserTarget>[W4BrowserTarget(url: 'u', title: 't')],
        index: -1,
      );
      expect(s.current, isNull);
    });

    test('读写往返与 about:blank 不记', () async {
      final W4MemoryKeyValueStore kv = W4MemoryKeyValueStore();
      final W4BrowserRestoreStore store =
          W4BrowserRestoreStore(kv, sessionKey: 's1');
      expect(await store.read('browser'), isNull);
      await store.recordUrl('browser', 'about:blank');
      expect(await store.read('browser'), isNull);
      await store.recordUrl('browser', 'https://a.b/c');
      final W4BrowserTabState? back = await store.read('browser');
      expect(back!.current!.url, 'https://a.b/c');
      final Map<String, Object?> all = await kv.readAll();
      expect(all.containsKey('dsh.sidebar-browser.v1'), isTrue);
      expect(await W4BrowserRestoreStore(kv, sessionKey: 's2').read('browser'),
          isNull);
    });

    test('恢复卡文案与可见性', () {
      final W4RestoreCard empty = w4RestoreCardOf(null);
      expect(empty.visible, isFalse);
      final W4RestoreCard card = w4RestoreCardOf(
        const W4BrowserTabState(
            entries: <W4BrowserTarget>[W4BrowserTarget(url: 'u', title: 'T')],
            index: 0),
      );
      expect(card.visible, isTrue);
      expect(card.label, '上次打开');
      expect(card.action, '恢复页面');
      expect(card.title, 'T');
      expect(card.url, 'u');
    });

    test('损坏的 JSON 静默回落到空表', () async {
      final W4FileKeyValueStore broken = W4FileKeyValueStore(
        read: () async => '{not json',
        write: (String text) async {},
      );
      expect(await broken.readAll(), isEmpty);
    });
  });

  group('文件 / 目录菜单行（open-in-app + file-actions）', () {
    test('普通文件：sidebar/float/reveal/open/copyPath + download', () {
      final List<W4MenuRow> rows = w4FileMenu(
        target: const W4MenuTarget(
            kind: W4MenuTargetKind.file, path: 'docs/a.txt'),
        available: true,
      );
      expect(rows.map((W4MenuRow r) => r.id).toList(), <String>[
        'sidebar', 'float', 'reveal', 'open', 'copyPath', 'download',
      ]);
      expect(rows[0].label, '在侧边栏打开');
      expect(rows[1].label, '在浮窗中打开');
      expect(rows[3].label, '使用默认应用打开');
      expect(rows[3].disabled, isTrue);
      expect(rows[4].label, '复制文件路径');
      expect(rows[5].label, '下载');
      expect(rows[2].disabled, isTrue);
      expect(rows.where((W4MenuRow r) => r.separatorBefore).isEmpty, isTrue);
    });

    test('图片文件：复制图片在下载前，带分隔线', () {
      final List<W4MenuRow> rows = w4FileMenu(
        target: const W4MenuTarget(
            kind: W4MenuTargetKind.file, path: 'a/shot.PNG'),
        available: true,
      );
      final int copy =
          rows.indexWhere((W4MenuRow r) => r.id == 'copyImage');
      final int download =
          rows.indexWhere((W4MenuRow r) => r.id == 'download');
      expect(copy, greaterThanOrEqualTo(0));
      expect(rows[copy].label, '复制图片');
      expect(rows[copy].separatorBefore, isTrue);
      expect(download, greaterThan(copy));
    });

    test('不可访问：只有依赖源文件的行被禁用', () {
      final List<W4MenuRow> rows = w4FileMenu(
        target: const W4MenuTarget(
            kind: W4MenuTargetKind.file, path: 'a.txt'),
        available: false,
      );
      expect(rows.firstWhere((W4MenuRow r) => r.id == 'sidebar').disabled, isTrue);
      expect(rows.firstWhere((W4MenuRow r) => r.id == 'download').disabled,
          isTrue);
      expect(rows.firstWhere((W4MenuRow r) => r.id == 'copyPath').disabled,
          isFalse);
    });

    test('桌面保存能力存在时给另存为而不是下载', () {
      final List<W4MenuRow> rows = w4FileMenu(
        target: const W4MenuTarget(
            kind: W4MenuTargetKind.file, path: 'a.txt'),
        available: true,
        canSaveAs: true,
      );
      expect(rows.map((W4MenuRow r) => r.id).contains('download'), isFalse);
      expect(rows.last.id, 'saveAs');
      expect(rows.last.label, '另存为…');
    });

    test('目录：reveal + 复制文件夹路径', () {
      final List<W4MenuRow> rows = w4FileMenu(
        target: const W4MenuTarget(
            kind: W4MenuTargetKind.directory, path: 'a/'),
        available: true,
      );
      expect(rows.map((W4MenuRow r) => r.id).toList(),
          <String>['reveal', 'copyPath']);
      expect(rows[1].label, '复制文件夹路径');
    });

    test('文件名取最后一段（正反斜杠都认）', () {
      expect(
          const W4MenuTarget(kind: W4MenuTargetKind.file, path: 'a/b/c.txt')
              .name,
          'c.txt');
      expect(
          const W4MenuTarget(kind: W4MenuTargetKind.file, path: r'x\y.z')
              .name,
          'y.z');
    });

    test('落盘名取基名', () {
      expect(const W4MenuTarget(kind: W4MenuTargetKind.file, path: 'a/b/c.txt').name,
          'c.txt');
    });

    test('图片后缀判定（决定复制图片 / 下载是否出现）', () {
      expect(w4IsImagePath('a.PNG'), isTrue);
      expect(w4IsImagePath('a.jpeg'), isTrue);
      expect(w4IsImagePath('a.pngx'), isFalse);
      expect(w4IsImagePath('a.txt'), isFalse);
    });

    test('保存回执文案（file-actions/context-menus.tsx:29-32）', () {
      expect(w4SaveToast(W4SaveStatus.cancelled, downloadMode: true), isNull);
      expect(w4SaveToast(W4SaveStatus.requested, downloadMode: true),
          '已开始下载');
      expect(w4SaveToast(W4SaveStatus.saved, downloadMode: true), '下载完成');
      expect(w4SaveToast(W4SaveStatus.saved, downloadMode: false), '已保存');
    });

    test('下载文件名', () {
      expect(w4ExportName('a.png', 'image/png'), 'a.png');
      expect(w4ExportName('dir/a.png', 'image/png'), 'a.png');
      expect(w4ExportName('  a.png  ', 'image/png'), 'a.png');
      expect(w4ExportName(null, 'image/png'), 'image');
      expect(w4ExportName(null, 'text/plain'), 'download');
    });

    test('下载动作：读失败给 saveFailed，读成功走写盘', () async {
      final List<String> saved = <String>[];
      expect(
          await w4RunDownload(
              read: () async {},
              save: (String name) async => saved.add(name),
              name: 'dir/a.txt'),
          isNull);
      expect(saved, <String>['a.txt']);
      expect(
          await w4RunDownload(
              read: () async => throw StateError('gone'),
              save: (String name) async {},
              name: 'a.txt'),
          '无法保存文件，请检查源文件和目标位置后重试');
    });
  });
}
