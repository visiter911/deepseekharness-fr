/// W2 输入卡批次的真实行为测试。
///
/// 覆盖四块：
///   1. 草稿持久化（原版 stores.ts / draft.ts）：按会话读写、损坏存档作废、
///      旧纯字符串形态、偏移校验、覆盖写、空草稿删档；
///   2. 引用文本（原版 quote-text.ts / prompt.ts / facade.ts）：引用范围识别、
///      引用正文解码、引用 Markdown 投影、选区插入草稿的边界（空选区、跨行、光标位）；
///   3. 命令幽灵提示（原版 InputBar.tsx:409-426）：三层条件与译文优先；
///   4. 附件的文案取值与图片准入预检（原版 FileCard.tsx:33-38、InputBar.tsx:256-271）。
///
/// 不测「能构造」：每条断言都对着一处原版判定。
library;

import 'dart:convert';
import 'dart:io';

import 'package:dsh_flutter/dsh/composer_attachments.dart';
import 'package:dsh_flutter/dsh/composer_draft.dart';
import 'package:dsh_flutter/dsh/composer_hint.dart';
import 'package:dsh_flutter/dsh/composer_quote.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('草稿持久化 storeKey 与文件名', () {
    test('storeKey 逐字等于原版 stores.ts:8', () {
      expect(ComposerDraftStore.storeKey, 'dsh.conversation');
    });

    test('sessionId 走编码后才做文件名（含 / 不破路径、中文保持原样）', () {
      // 审计 round3 #86：fileNameFor **不再整体小写化**（旧行为 `a%2fb.json`
      // 会把 `Session-ABC` 与 `session-abc` 折叠成同一个草稿文件）。
      // 现在：只对必须转义的 ASCII 走 %XX（大写十六进制），字母大小写原样保留，
      // 非 ASCII（中文等）直接留在文件名里（ext4/f2fs 支持 UTF-8 文件名）。
      expect(ComposerDraftStore.fileNameFor('abc'), 'abc.json');
      expect(ComposerDraftStore.fileNameFor('a/b'), 'a%2Fb.json');
      expect(ComposerDraftStore.fileNameFor('a/B'), 'a%2FB.json',
          reason: '被编码的斜杠之外，字母 B 保持大写');
      expect(
        ComposerDraftStore.fileNameFor('会话-1'),
        '会话-1.json',
      );
      // 大小写不同的会话 id 必须是两个不同的文件（#86 的核心）。
      expect(
        ComposerDraftStore.fileNameFor('Session-ABC'),
        isNot(ComposerDraftStore.fileNameFor('session-abc')),
      );
    });
  });

  group('草稿存档解码（原版 draft.ts:39-95）', () {
    test('旧形态：值是纯字符串时直接当 text', () {
      expect(decodeStoredDraft('打了一半').text, '打了一半');
      expect(decodeStoredDraft('打了一半').quotes, isEmpty);
    });

    test('快照形态：text 原样保留，无 quotes 时为空表', () {
      final d = decodeStoredDraft(<String, Object?>{
        'text': '你好',
        'references': const <Object?>[],
      });
      expect(d.text, '你好');
      expect(d.quotes, isEmpty);
    });

    test('非映射、缺 text、text 非字符串：一律空快照（safeParse 失败语义）', () {
      expect(decodeStoredDraft(42).text, '');
      expect(decodeStoredDraft(<String, Object?>{'references': const <Object?>[]}).text, '');
      expect(decodeStoredDraft(<String, Object?>{'text': 7}).text, '');
    });

    test('quotes 的 length 必须等于投影长度（draft.ts:49 第一条）', () {
      final body = formatQuoteText('原文');
      final text = '$body\n后续';
      final ok = decodeStoredDraft(<String, Object?>{
        'text': text,
        'references': const <Object?>[],
        'quotes': <Object?>[
          <String, Object?>{'offset': 0, 'length': body.length, 'text': '原文'},
        ],
      });
      expect(ok.text, text);
      expect(ok.quotes.length, 1);
      // 少一个字符就整份作废。
      final bad = decodeStoredDraft(<String, Object?>{
        'text': text,
        'quotes': <Object?>[
          <String, Object?>{'offset': 0, 'length': body.length - 1, 'text': '原文'},
        ],
      });
      expect(bad.text, '');
      expect(bad.quotes, isEmpty);
    });

    test('quotes 文本必须与 text 的那一段逐字相同（draft.ts:50）', () {
      final body = formatQuoteText('原文');
      final text = body;
      final wrong = decodeStoredDraft(<String, Object?>{
        'text': text.replaceFirst('原文', '别的'),
        'quotes': <Object?>[
          <String, Object?>{'offset': 0, 'length': body.length, 'text': '原文'},
        ],
      });
      expect(wrong.text, '');
    });

    test('多条 quotes 必须按 offset 有序不重叠（draft.ts:52-57）', () {
      final a = formatQuoteText('甲');
      final b = formatQuoteText('乙');
      final text = '$a\n$b';
      final overlap = <Object?>[
        <String, Object?>{'offset': 0, 'length': a.length, 'text': '甲'},
        <String, Object?>{'offset': a.length + 1 - 2, 'length': b.length, 'text': '乙'},
      ];
      // 第二条起点落在第一条内部 -> 作废。这里给的起点是 a.length-1，确实重叠。
      expect(a.length + 1 - 2 >= a.length, isFalse, reason: '用例前提：起点在第一条内部');
      final r = decodeStoredDraft(<String, Object?>{'text': text, 'quotes': overlap});
      expect(r.text, '');
    });

    test('offset 为负、length 为 0、text 纯空白：都是无效存档', () {
      for (final q in <Map<String, Object?>>[
        <String, Object?>{'offset': -1, 'length': 3, 'text': 'x'},
        <String, Object?>{'offset': 0, 'length': 0, 'text': 'x'},
        <String, Object?>{'offset': 0, 'length': 2, 'text': '  '},
      ]) {
        final r = decodeStoredDraft(<String, Object?>{
          'text': '> x',
          'quotes': <Object?>[q],
        });
        expect(r.text, '', reason: 'q=$q');
      }
    });
  });

  group('草稿读写的磁盘行为', () {
    late Directory dir;
    late ComposerDraftStore store;

    setUp(() {
      dir = Directory.systemTemp.createTempSync('w2-draft-');
      store = ComposerDraftStore(dir: Future<String>.value(dir.path));
    });

    tearDown(() {
      if (dir.existsSync()) dir.deleteSync(recursive: true);
    });

    test('写进 A 会话，读到的是同一份；另一个会话仍为空', () async {
      await store.write('s1', const ComposerDraft(text: '草稿一'));
      final a = await store.read('s1');
      expect(a.text, '草稿一');
      final b = await store.read('s2');
      expect(b.text, '');
      expect(b.quotes, isEmpty);
    });

    test('落盘形态：外层 draft 键 + references 恒写（stores.ts:50 / draft.ts:105-114）', () async {
      await store.write('s1', const ComposerDraft(text: 'x'));
      final raw = await File('${dir.path}/conversation/${ComposerDraftStore.fileNameFor('s1')}')
          .readAsString();
      final json = jsonDecode(raw) as Map;
      expect(json.keys, contains('draft'));
      final draft = json['draft'] as Map;
      expect(draft['text'], 'x');
      expect(draft['references'], isEmpty);
      expect(draft.containsKey('quotes'), isFalse, reason: '空 quotes 不写（draft.ts:112）');
    });

    test('第二次写覆盖第一次（最新值即全部）', () async {
      await store.write('s1', const ComposerDraft(text: '一'));
      await store.write('s1', const ComposerDraft(text: '二'));
      expect((await store.read('s1')).text, '二');
    });

    test('空草稿删档：写空串后文件不存在，读回空快照', () async {
      await store.write('s1', const ComposerDraft(text: 'a'));
      final file = File('${dir.path}/conversation/${ComposerDraftStore.fileNameFor('s1')}');
      expect(file.existsSync(), isTrue);
      await store.write('s1', ComposerDraft.empty);
      expect(file.existsSync(), isFalse);
      expect((await store.read('s1')).text, '');
    });

    test('存档 JSON 损坏：静默降级为空草稿，不抛（stores.ts:52-55）', () async {
      final home = Directory('${dir.path}/conversation')
        ..createSync(recursive: true);
      File('${home.path}/${ComposerDraftStore.fileNameFor('s1')}')
          .writeAsStringSync('{ 不是 json');
      expect((await store.read('s1')).text, '');
    });

    test('存档根是文件而不是目录：写不抛、读返回空', () async {
      // 把一个会话目录整个换成同名文件，模拟存储不可用。
      File('${dir.path}/conversation').writeAsStringSync('x');
      await store.write('s1', const ComposerDraft(text: 'a'));
      expect((await store.read('s1')).text, '');
    });
  });

  group('引用文本（原版 quote-text.ts）', () {
    test('单行引用被认出，范围含整行且不含行尾换行', () {
      const text = '> 甲\n正文';
      final r = messageQuoteRanges(text);
      expect(r.length, 1);
      expect(r.single.start, 0);
      // '> 甲' 共 3 个字符（> 、空格、甲），行尾换行不属于这块。
      expect(r.single.end, 3);
      expect(text.substring(r.single.start, r.single.end), '> 甲');
    });

    test('连续多行引用（含 \r\n）算一块', () {
      const text = '> 甲\r\n> 乙\r\n尾';
      final r = messageQuoteRanges(text);
      expect(r.length, 1);
      // '> 甲\r\n> 乙' = 3 + 2 + 3 = 8，尾随 \r\n 不属于这块。
      expect(r.single.length, 8);
      expect(quoteTextOf(text.substring(r.single.start, r.single.end)), '甲\n乙');
      // 引用块之间隔一行普通文本就是两块。
      const two = '> 甲\n正文\n> 乙';
      final rr = messageQuoteRanges(two);
      expect(rr.length, 2);
    });

    test('空引用（只有 >）不算（quote-text.ts:26）', () {
      expect(messageQuoteRanges('> \n> \n正文'), isEmpty);
      expect(quoteTextOf('> \n>').trim(), isEmpty);
    });

    test('行内大于号、超过 3 个前导空格的不算（正则 motif 逐字）', () {
      expect(messageQuoteRanges('甲 > 乙'), isEmpty);
      expect(messageQuoteRanges('    > 缩进四格'), isEmpty);
      expect(messageQuoteRanges('   > 缩进三格').length, 1);
    });

    test('quoteTextOf 去掉每行一个标记与一个可选空格（含 tab）', () {
      // 每行只去**一个**标记 + 一个可选空格：'=> 嵌套' 去标记后留一个空格，嵌套标记还在。
      expect(quoteTextOf('> 甲\n>\t乙\n>  > 嵌套'), '甲\n乙\n > 嵌套');
      expect(quoteTextOf('>\r\n> 甲'), '\n甲');
    });

    test('formatQuoteText 逐行加 > ，空行只留 >（能被 messageQuoteRanges 原样认回）', () {
      expect(formatQuoteText('甲'), '> 甲');
      expect(formatQuoteText('甲\n\n乙'), '> 甲\n>\n> 乙');
      expect(formatQuoteText('甲\r\n乙'), '> 甲\n> 乙', reason: 'CRLF 归一（facade.ts:246）');
      final f = formatQuoteText('甲\n\n乙');
      final back = messageQuoteRanges(f);
      expect(back.length, 1);
      expect(quoteTextOf(f.substring(back.single.start, back.single.end)), '甲\n\n乙');
    });
  });

  group('引用块插入草稿（原版 facade.ts:244-250）', () {
    test('空选区 / 纯空白选区不插入（返回 null）', () {
      const d = ComposerDraft(text: 'abc');
      expect(quoteInsertText(draft: d, start: 1, end: 1), isNull);
      expect(quoteInsertText(draft: const ComposerDraft(text: 'a b'), start: 1, end: 2), isNull);
    });

    test('选中的一行变成独立引用块，光标落在块后', () {
      final d = const ComposerDraft(text: '甲\n乙\n丙');
      final r = quoteInsertText(draft: d, start: 2, end: 3)!;
      // 选区末字后面紧跟换行（`乙|\n丙`），所以只补前导没有尾随：块本身以换行收尾。
      expect(r.draft.text, '甲\n> 乙\n丙');
      expect(r.caret, '甲\n> 乙'.length);
      expect(r.draft.quotes.length, 1);
      expect(r.draft.quotes.single.text, '乙');
      expect(r.draft.quotes.single.offset, 2);
      expect(r.draft.quotes.single.length, formatQuoteText('乙').length);
    });

    test('选区起点在行首时不再补前导换行', () {
      final d = const ComposerDraft(text: '乙');
      final r = quoteInsertText(draft: d, start: 0, end: 1)!;
      expect(r.draft.text, '> 乙');
      expect(r.caret, 3);
    });

    test('选区跨界：start/end 反序、越界都被夹到合法区间', () {
      final d = const ComposerDraft(text: 'abcdef');
      // 越界两侧先夹到 [0,6]，再交换成 s=0,e=6：整段可引用，不是 null。
      final r = quoteInsertText(draft: const ComposerDraft(text: 'abcdef'), start: 99, end: -5)!;
      expect(r.draft.text, '> abcdef');
      expect(r.caret, 8);
      final r2 = quoteInsertText(draft: d, start: 3, end: 1)!;
      expect(r2.draft.quotes.single.text, 'bc');
    });

    test('插入后的草稿能被 decodeStoredDraft 原样解码（偏移自洽）', () {
      final d = const ComposerDraft(text: '甲\n乙\n丙');
      final r = quoteInsertText(draft: d, start: 0, end: 1)!;
      final back = decodeStoredDraft(r.draft.toJson());
      expect(back.text, r.draft.text);
      expect(back.quotes.length, 1);
      expect(back.quotes.single.text, '甲');
    });

    test('removeQuote 整块删除并收掉分隔空行，后面的 offset 平移', () {
      final d = const ComposerDraft(text: '甲\n乙\n丙');
      final r = quoteInsertText(draft: d, start: 0, end: 1)!;
      expect(r.draft.text, '> 甲\n乙\n丙');
      final removed = removeQuote(r.draft, 0);
      expect(removed.text, '乙\n丙');
      expect(removed.quotes, isEmpty);
      // 两条引用时，删第一条，第二条的 offset 随之减小。
      final two = quoteInsertText(
        draft: r.draft,
        start: r.draft.text.indexOf('乙'),
        end: r.draft.text.indexOf('乙') + 1,
      )!;
      expect(two.draft.quotes.length, 2);
      final kept = removeQuote(two.draft, 0);
      expect(kept.quotes.length, 1);
      expect(kept.quotes.single.text, '乙');
      expect(
        kept.text.substring(
          kept.quotes.single.offset,
          kept.quotes.single.offset + kept.quotes.single.length,
        ),
        formatQuoteText('乙'),
      );
    });

    test('removeQuote 越界索引原样返回', () {
      const d = ComposerDraft(text: 'x');
      expect(removeQuote(d, 3).text, 'x');
    });

    test('浮层可用判据：removed 或子智能体非续写时禁用（QuoteSelection.tsx:13-18）', () {
      expect(quoteActionEnabled(removed: false, subagentContinuable: false), isFalse);
      expect(quoteActionEnabled(removed: true, subagentContinuable: true), isFalse);
      expect(quoteActionEnabled(removed: false, subagentContinuable: true), isTrue);
    });
  });

  group('命令幽灵提示（原版 InputBar.tsx:409-426）', () {
    const claim = ComposerClaim(token: '/goal ', name: 'goal', hint: '机器提示');

    test('未认领 / 草稿不以 token 开头：不给提示', () {
      expect(
        ghostHintFor(
          draft: '/goal ', 
          claim: claim,
          claimActive: false,
          hasGoal: false,
        ),
        isNull,
      );
      expect(
        ghostHintFor(
          draft: '/plan ',
          claim: claim,
          claimActive: true,
          hasGoal: false,
        ),
        isNull,
      );
    });

    test('参数已开始填：不再提示（:414-415 的 trim 判空）', () {
      expect(
        ghostHintFor(draft: '/goal 写点东西', claim: claim, claimActive: true, hasGoal: false),
        isNull,
      );
    });

    test('参数为空：译文优先于机器 hint', () {
      expect(
        ghostHintFor(draft: '/goal ', claim: claim, claimActive: true, hasGoal: false),
        ComposerHints.text('hint.goal'),
      );
      expect(ComposerHints.text('hint.goal'), '输入目标，智能体将持续执行');
    });

    test('goal 且已有目标：走 hint.goal.active 这一档', () {
      expect(
        // token 是 '/goal '（带尾空格），草稿写 '/goal ' 才命中 startsWith（原版 :413）。
        ghostHintFor(draft: '/goal ', claim: claim, claimActive: true, hasGoal: true),
        '当前目标进行中。可输入 edit 修改 / pause 暂停 / resume 继续 / clear 清除',
      );
    });

    test('机器没给 hint 时，字典里有译文照样显示（:425 是「有译文就用译文」）', () {
      const goalOnly = ComposerClaim(token: '/goal ', name: 'goal');
      expect(
        ghostHintFor(draft: '/goal ', claim: goalOnly, claimActive: true, hasGoal: false),
        '输入目标，智能体将持续执行',
      );
    });

    test('plan 命令：hint.plan 取值逐字等于 PLAN_NEXT_ACTION_ZH', () {
      const plan = ComposerClaim(token: '/plan ', name: 'plan', hint: '机器给的');
      expect(
        ghostHintFor(draft: '/plan ', claim: plan, claimActive: true, hasGoal: false),
        '描述你的任务以生成计划',
      );
    });

    test('字典里没有该命令名：回落到机器自己的 hint（:425 的判据）', () {
      const exportCmd = ComposerClaim(token: '/export', name: 'export', hint: '仅导出日志');
      expect(
        ghostHintFor(draft: '/export', claim: exportCmd, claimActive: true, hasGoal: false),
        '仅导出日志',
      );
    });

    test('命令名不在字典且机器也没有 hint：不显示', () {
      const noHint = ComposerClaim(token: '/export ', name: 'export');
      expect(
        ghostHintFor(draft: '/export ', claim: noHint, claimActive: true, hasGoal: false),
        isNull,
      );
    });

    test('占位文案三档：unavailable / plan / default（InputBar.tsx:428-435）', () {
      expect(composerPlaceholder(disabled: true, planActive: true), '会话不可用');
      expect(composerPlaceholder(disabled: false, planActive: true), '描述你的任务以生成计划');
      expect(
        composerPlaceholder(disabled: false, planActive: false),
        '发消息或创建任务, / 调用指令, @ 文件或对话',
      );
    });
  });

  group('附件文案（原版 FileCard.tsx:33-38 + labels.ts）', () {
    test('扩展名取最后一段、隐藏文件与末点为空', () {
      expect(fileExtension('a.tar.gz'), 'gz');
      expect(fileExtension('/x/y/report.PDF'), 'PDF');
      expect(fileExtension('noext'), '');
      expect(fileExtension('.bashrc'), '');
      expect(fileExtension('trailing.'), '');
    });

    test('尺寸文案：B/KB/MB 四舍五入 1 位、整百以上取整、去掉 .0', () {
      expect(fileSizeText(0), '0B');
      expect(fileSizeText(1023), '1023B');
      expect(fileSizeText(1024), '1KB');
      expect(fileSizeText(1536), '1.5KB');
      expect(fileSizeText(50 * 1024 * 1024), '50MB');
      expect(fileSizeText(200 * 1024 * 1024), '200MB');
      expect(fileSizeText(-1), '');
    });

    test('文件卡三档状态行（status 分支优先于扩展名）', () {
      expect(
        fileCardMeta(status: ComposerUploadStatus.uploading, name: 'a.txt', bytes: 10),
        '上传中…',
      );
      expect(
        fileCardMeta(status: ComposerUploadStatus.error, name: 'a.txt', bytes: 10),
        '上传失败，点击重试',
      );
    });

    test('ready 态：扩展名大写截 8 字符 + 空格 + 尺寸；无扩展名只留尺寸', () {
      expect(
        fileCardMeta(status: ComposerUploadStatus.ready, name: 'a.txt', bytes: 10),
        'TXT 10B',
      );
      expect(
        fileCardMeta(status: ComposerUploadStatus.ready, name: 'x', bytes: 2048),
        '2KB',
      );
      expect(
        fileCardMeta(
          status: ComposerUploadStatus.ready,
          name: 'a.abcdefghijkl',
          bytes: 0,
        ),
        'ABCDEFGH 0B',
      );
    });

    test('文案常量逐字照 conversation 字典（locales.ts:34-69）', () {
      expect(AttachmentLabels.pending, '待发送附件');
      expect(AttachmentLabels.fileRemove('a.txt'), '移除文件 a.txt');
      expect(AttachmentLabels.fileRetry('a.txt'), '重试上传 a.txt');
      expect(AttachmentLabels.imageRemove('p.png'), '移除图片 p.png');
      expect(AttachmentLabels.imageOpenOriginal, '查看原图');
    });
  });

  group('附件轨几何', () {
    test('翻页步长 = max(视口 - 64, 200)（AttachmentRail.tsx:134）', () {
      expect(attachRailPageStep(600), 536);
      expect(attachRailPageStep(240), 200);
      expect(attachRailPageStep(200), 200);
    });

    test('箭头可见性留 1px 余量（AttachmentRail.tsx:71-74）', () {
      expect(
        attachRailEdges(scrollLeft: 0, scrollWidth: 1000, clientWidth: 300),
        (left: false, right: true),
      );
      expect(
        attachRailEdges(scrollLeft: 700, scrollWidth: 1000, clientWidth: 300),
        (left: true, right: false),
      );
      expect(
        attachRailEdges(scrollLeft: 1, scrollWidth: 300, clientWidth: 300),
        (left: false, right: false),
      );
    });

    test('上传进度：total 未知或 <=0 时无确定进度', () {
      expect(const ComposerUpload(status: ComposerUploadStatus.uploading).progress, isNull);
      expect(
        const ComposerUpload(status: ComposerUploadStatus.uploading, loaded: 5, total: 0).progress,
        isNull,
      );
      expect(
        const ComposerUpload(status: ComposerUploadStatus.uploading, loaded: 5, total: 10).progress,
        0.5,
      );
      // 超量也不超过 1（FileCard.tsx:75 的 Math.min(1, ...)）。
      expect(
        const ComposerUpload(status: ComposerUploadStatus.uploading, loaded: 30, total: 10).progress,
        1.0,
      );
    });
  });

  group('图片准入预检（原版 InputBar.tsx:250-271）', () {
    const limits = ImageLimits();
    final image = ComposerAttachment(
      id: 'i1',
      kind: ComposerAttachmentKind.image,
      name: 'p.png',
      bytes: 1024,
      mediaType: 'image/png',
    );

    test('放行：本批认得、数量与字节都在限内', () {
      expect(
        imageIntakeRejection(
          picked: const <PendingImageFile>[
            PendingImageFile(name: 'a.png', bytes: 1024, mediaType: 'image/png'),
          ],
          attached: const <ComposerAttachment>[],
          limits: limits,
        ),
        isNull,
      );
    });

    test('张数：已有 1 + 本批 20 > 20 时拒绝，文案带计数', () {
      final picked = <PendingImageFile>[
        for (var i = 0; i < 20; i++)
          PendingImageFile(name: 'a$i.png', bytes: 1, mediaType: 'image/png'),
      ];
      expect(
        imageIntakeRejection(picked: picked, attached: <ComposerAttachment>[image], limits: limits),
        '一条消息最多添加 20 张图片',
      );
    });

    test('单张超限先于总量判定（:263 在 :266 之前）', () {
      final big = PendingImageFile(
        name: 'huge.png',
        bytes: limits.maxImageBytes + 1,
        mediaType: 'image/png',
      );
      expect(
        imageIntakeRejection(picked: <PendingImageFile>[big], attached: const <ComposerAttachment>[], limits: limits),
        '单张图片不能超过 50MB',
      );
    });

    test('总量超限：已有图片 + 本批 > 200MB', () {
      final attachedImg = ComposerAttachment(
        id: 'big',
        kind: ComposerAttachmentKind.image,
        name: 'p.png',
        bytes: limits.maxMessageImageBytes,
      );
      expect(
        imageIntakeRejection(
          picked: const <PendingImageFile>[
            PendingImageFile(name: 'a.png', bytes: 1, mediaType: 'image/png'),
          ],
          attached: <ComposerAttachment>[attachedImg],
          limits: limits,
        ),
        '图片总大小超过 200MB，请移除部分图片',
      );
    });

    test('认不得的类型不参与计数与称重（:258 的 mediaTypes.includes 过滤）', () {
      final stray = PendingImageFile(
        name: 'x.bin',
        bytes: limits.maxImageBytes + 1,
        mediaType: 'application/octet-stream',
      );
      expect(
        imageIntakeRejection(picked: <PendingImageFile>[stray], attached: const <ComposerAttachment>[], limits: limits),
        isNull,
      );
    });

    test('续写子智能体混入普通文件：整批按 image.unsupportedType 拒绝（:253-255）',
        () {
      expect(
        imageIntakeRejection(
          picked: const <PendingImageFile>[
            PendingImageFile(name: 'a.png', bytes: 1, mediaType: 'image/png'),
          ],
          attached: const <ComposerAttachment>[],
          limits: limits,
          continuableSubagent: true,
          mixedGenericFile: true,
        ),
        '仅支持 PNG、JPG、WebP、GIF 格式的图片',
      );
    });

    test('文件命令项的 name/label 逐字照原版 apply.ts:306-315', () {
      expect(ComposerFileCommand.name, 'file');
      expect(ComposerFileCommand.label, '文件');
    });
  });
}
