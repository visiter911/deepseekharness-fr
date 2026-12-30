/// round3 审计 #86（草稿文件名大小写）、#87（quote 排序后再查重叠）、
/// #92（buildProcessGroups 返回 roots + groups，唯一实现）的回归。
library;

import 'dart:io';

import 'package:dsh_flutter/dsh/chat_process_seat.dart';
import 'package:dsh_flutter/dsh/composer_draft.dart';
import 'package:dsh_flutter/dsh/models.dart';
import 'package:dsh_flutter/dsh/process_groups.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('#86 草稿文件名保持大小写', () {
    test('只差大小写的两个会话 id 得到不同文件名', () {
      expect(ComposerDraftStore.fileNameFor('Session-ABC'),
          isNot(ComposerDraftStore.fileNameFor('session-abc')));
      // 关键判据：两个 id 不撞名（不是「某个文件名不含小写」）。
      expect(ComposerDraftStore.fileNameFor('Session-ABC'), 'Session-ABC.json');
      expect(ComposerDraftStore.fileNameFor('session-abc'), 'session-abc.json');
    });

    test('同一 id 稳定、且带 .json 后缀', () {
      expect(ComposerDraftStore.fileNameFor('abc-123'), 'abc-123.json');
      expect(ComposerDraftStore.fileNameFor('abc-123'),
          ComposerDraftStore.fileNameFor('abc-123'));
    });

    test('路径危险字符被编码（斜杠不会变成子目录）', () {
      final String name = ComposerDraftStore.fileNameFor('a/b');
      expect(name.contains('/'), isFalse, reason: '斜杠必须被编码');
      expect(name, 'a%2Fb.json', reason: '斜杠编码、其余字母保持原样（b 本来就是小写）');
      expect(ComposerDraftStore.fileNameFor('a/B'), 'a%2FB.json');
      expect(name, isNot(ComposerDraftStore.fileNameFor('a/B')));
    });

    test('两个会话的草稿互不覆盖（真实读写）', () async {
      final Directory dir = Directory.systemTemp.createTempSync('draft_case');
      // Windows 上大小写不敏感是常态：这个用例只在大小写敏感的文件系统上有意义。
      bool caseSensitive = true;
      try {
        final File probe = File('${dir.path}/CaseProbe')..writeAsStringSync('x');
        caseSensitive = !File('${dir.path}/caseprobe').existsSync();
        probe.deleteSync();
      } on FileSystemException {
        // Windows 上大小写不敏感：写 caseprobe 会命中同一个文件并拒绝覆盖。
        caseSensitive = false;
      }
      addTearDown(() => dir.deleteSync(recursive: true));
      if (!caseSensitive) {
        // ignore: avoid_print
        print('SKIP: 当前文件系统大小写不敏感，无法验证两文件并存');
        return;
      }
      final ComposerDraftStore store =
          ComposerDraftStore(dir: Future<String>.value(dir.path));
      await store.write('Session-ABC', const ComposerDraft(text: '大写'));
      await store.write('session-abc', const ComposerDraft(text: '小写'));
      // 实际落盘在 `<dir>/conversation/<name>.json`：先确认两个文件都真的存在，
      // 再分别读回各自的正文（大小写不同的 id 不再共用一份草稿）。
      final Directory conv = Directory('${dir.path}/conversation');
      // ignore: avoid_print

      final Set<String> names = conv
          .listSync()
          .whereType<File>()
          .map((File f) => f.path.split(RegExp(r'[/\\]')).last)
          .toSet();
      expect(names, containsAll(<String>['Session-ABC.json', 'session-abc.json']));
      expect((await store.read('Session-ABC')).text, '大写');
      expect((await store.read('session-abc')).text, '小写');
    });
  });

  group('#87 quote 乱序但互不重叠：不该整份作废', () {
    test('乱序 quotes 按 offset 排序后通过校验，正文保留', () {
      // 草稿里的 quote 片段是**已投影**的引用文本（`> ` 前缀），且两段互不重叠、
      // 但数组按倒序给（写入端按编辑顺序插入的典型形态）。
      // 单行引用投影是 `> 甲`（3 字符）；两段之间留一个空行。
      final String text = '> 甲\n\n> 乙';
      final ComposerDraft d = decodeStoredDraft(<String, dynamic>{
        'text': text,
        'quotes': <Map<String, dynamic>>[
          <String, dynamic>{'offset': 5, 'length': 3, 'text': '乙'},
          <String, dynamic>{'offset': 0, 'length': 3, 'text': '甲'},
        ],
      });
      expect(d.text, text, reason: '乱序但合法：正文不能被丢');
      expect(d.quotes.length, 2);
    });

    test('真正重叠的 quotes 仍整份作废（契约不变）', () {
      final ComposerDraft d = decodeStoredDraft(<String, dynamic>{
        'text': 'abcdef',
        'quotes': <Map<String, dynamic>>[
          <String, dynamic>{'offset': 0, 'length': 3, 'text': 'abc'},
          <String, dynamic>{'offset': 2, 'length': 3, 'text': 'cde'},
        ],
      });
      expect(d.text, '', reason: '重叠仍按原契约整份作废');
    });

    test('乱序 + 重叠（排序后才能发现的）也作废', () {
      final ComposerDraft d = decodeStoredDraft(<String, dynamic>{
        'text': 'abcdef',
        'quotes': <Map<String, dynamic>>[
          <String, dynamic>{'offset': 2, 'length': 3, 'text': 'cde'},
          <String, dynamic>{'offset': 0, 'length': 3, 'text': 'abc'},
        ],
      });
      expect(d.text, '');
    });
  });

  group('#92 buildProcessGroups 返回两路结果，且只剩一处实现', () {
    final ChatRow tool = ChatRow(
      id: 'tool:c1',
      kind: ChatRowKind.toolCall,
      toolName: 'pwsh',
      running: true,
      turnId: 't1',
      timeMs: 1,
    );

    test('roots 与 groups 同时可得（组摘要不用再猜）', () {
      final ProcessGroupsScan scan =
          buildProcessGroups(<ChatRow>[tool], turnClosed: (String t) => false);
      expect(scan.roots, hasLength(1));
      expect(scan.roots.single, isA<ProcessGroupRoot>());
      expect(scan.groups, hasLength(1));
      final ProcessGroup g = scan.groups.values.single;
      expect(g.members, <String>['tool:c1']);
      expect(g.summary.running, isNotNull);
      expect(g.closed, isFalse);
    });

    test('scanProcessGroups 只是别名：结果与 buildProcessGroups 完全一致', () {
      final ProcessGroupsScan a =
          buildProcessGroups(<ChatRow>[tool], turnClosed: (String t) => true);
      final ProcessGroupsScan b =
          scanProcessGroups(<ChatRow>[tool], turnClosed: (String t) => true);
      expect(a.roots.length, b.roots.length);
      expect(a.groups.length, b.groups.length);
      expect(a.groups.values.single.closed, b.groups.values.single.closed);
      expect(a.groups.values.single.summary.running,
          b.groups.values.single.summary.running);
    });
  });
}