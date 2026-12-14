/// W3 批次：作业面板 widget 行为
/// （原版 ui-jobs/src/client/JobsSection.tsx:294-315、:430、:481-501）。
///
/// 测真实交互：空表整段不画、「已结束 N」段头与折叠、点「清空」后已结束行消失、
/// 点行展开输出面板、复制按钮把命令写进剪贴板、没输出的已结束行不可点开。
library;

import 'package:dsh_flutter/dsh/client.dart';
import 'package:dsh_flutter/dsh/jobs_view.dart';
import 'package:dsh_flutter/dsh/models.dart';
import 'package:dsh_flutter/dsh/theme.dart';
import 'package:dsh_flutter/ui/jobs_panel.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

/// 可控的假客户端：job/list 返回固定清单，job/kill 记下被杀的 id。
class _FakeClient extends DshClient {
  _FakeClient(this.jobs) : super(baseUrl: 'http://127.0.0.1:1');

  List<JobInfo> jobs;
  final List<String> killed = <String>[];

  @override
  Future<List<JobInfo>> loadJobs() async => jobs;

  @override
  Future<String?> killJob(String id) async {
    killed.add(id);
    return null;
  }
}

JobInfo _job(
  String id, {
  String status = 'completed',
  int startedAt = 0,
  int? finishedAt,
  String? output,
  String command = 'npm run build',
  String kind = 'shell',
}) =>
    JobInfo(
      id: id,
      command: command,
      status: status,
      kind: kind,
      startedAt: startedAt,
      finishedAt: finishedAt,
      output: output,
    );

Widget _host(DshClient client) => MaterialApp(
      theme: buildDshTheme(Brightness.light),
      home: Scaffold(
        body: ListView(
          children: [
            JobsPanel(pal: DshPalette.byBrightness(Brightness.light), client: client),
          ],
        ),
      ),
    );

void main() {
  setUp(() {
    // 复制按钮走系统剪贴板：测试环境要接管同一条通道。
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, (call) async => null);
  });

  testWidgets('空表整段不画（:500）', (tester) async {
    await tester.pumpWidget(_host(_FakeClient(const <JobInfo>[])));
    await tester.pump();
    expect(find.text(JobLocale.sectionLive), findsNothing);
    expect(find.text('清空'), findsNothing);
  });

  // √ 原版 ui-jobs/src/client/JobsSection.tsx:482 `{shownLive.map(item)}`：进行中行直接
  // 平铺进 :481 的 <ul>，没有段头。此前本工程多画过一行「进行中」，已删除。
  testWidgets('只有进行中：行直接平铺，没有任何段头', (tester) async {
    final client = _FakeClient([
      _job('r1', status: 'running', startedAt: 0),
    ]);
    await tester.pumpWidget(_host(client));
    await tester.pump();
    // 段头文案「进行中」不再出现（原版 locales 也无 section.live 键）。
    expect(find.text(JobLocale.sectionLive), findsNothing);
    expect(find.text('npm run build'), findsOneWidget);
    // 时长单元格按 now-startedAt 派生（测试时钟把 startedAt 当 0，于是是「已运行 …」）。
    expect(find.byType(Tooltip), findsWidgets);
    expect(find.byIcon(Icons.stop), findsOneWidget);
  });

  // √ 原版 ui-jobs/src/client/JobsSection.tsx:217 的注释："The row shows the command alone;
  // the kind and state reach assistive technology here and sighted users in the hover card."
  // 行内**不画** kind 可见文本（:222 是 visuallyHidden，:237 才是 hover card）。
  testWidgets('行内没有可见的 kind 文本（原版 :217、:222）', (tester) async {
    final client = _FakeClient([
      _job('r1', status: 'running', startedAt: 0, kind: 'pwsh'),
      _job('c1', startedAt: 0, finishedAt: 2000, kind: 'pwsh'),
    ]);
    await tester.pumpWidget(_host(client));
    await tester.pump();
    // 内核确实下发了 pwsh，但屏幕上不该出现（此前写死的 'shell' 同样不该出现）。
    expect(find.text('pwsh'), findsNothing);
    expect(find.text('shell'), findsNothing);
    expect(find.text('npm run build'), findsWidgets);
  });

  // √ 原版 ui-jobs/src/client/JobsSection.tsx:222 把 `${job.kind} · ${state}` 放进
  // visuallyHidden 摘要，读屏可达、视觉不可见。
  testWidgets('无障碍摘要里出现内核下发的 kind（pwsh），不是写死的 shell', (tester) async {
    final client = _FakeClient([
      _job('r1', status: 'running', startedAt: 0, kind: 'pwsh'),
    ]);
    await tester.pumpWidget(_host(client));
    await tester.pump();
    // 读屏看到的整句来自行上的 Semantics label（原版 :222 的摘要内容即 `${job.kind} · ${state}`），
    // 它排在该行的语义标签最前面，后面才是命令、状态与时长等子节点文本。
    final String label = tester.getSemantics(find.text('npm run build')).label;
    expect(label.startsWith('pwsh · '), isTrue, reason: label);
    expect(label, isNot(contains('shell')));
  });

  testWidgets('只有已结束：段头「已结束 N」默认展开，行可见', (tester) async {
    final client = _FakeClient([
      _job('c1', startedAt: 0, finishedAt: 2000),
      _job('c2', startedAt: 10, finishedAt: 4000),
    ]);
    await tester.pumpWidget(_host(client));
    await tester.pump();
    expect(find.text('已结束 2'), findsOneWidget);
    expect(find.text('npm run build'), findsNWidgets(2));
    // 没有进行中就没有停止按钮。
    expect(find.byIcon(Icons.stop), findsNothing);
  });

  testWidgets('点「已结束 2」收起该段，再点展开', (tester) async {
    final client = _FakeClient([
      _job('c1', startedAt: 0, finishedAt: 2000),
      _job('c2', startedAt: 10, finishedAt: 4000),
    ]);
    await tester.pumpWidget(_host(client));
    await tester.pump();
    final header = find.text('已结束 2');
    expect(header, findsOneWidget);
    await tester.tap(header);
    await tester.pumpAndSettle();
    expect(find.text('npm run build'), findsNothing);
    await tester.tap(find.text('已结束 2'));
    await tester.pumpAndSettle();
    expect(find.text('npm run build'), findsNWidgets(2));
  });

  testWidgets('有进行中时「已结束」段默认收起（:363）', (tester) async {
    final client = _FakeClient([
      _job('r1', status: 'running', startedAt: 0),
      _job('c1', startedAt: 0, finishedAt: 2000),
    ]);
    await tester.pumpWidget(_host(client));
    await tester.pump();
    expect(find.text('已结束 1'), findsOneWidget);
    // 已结束行不在屏上（只画了进行中那一行）。
    expect(find.text('npm run build'), findsOneWidget);
  });

  testWidgets('「清空」后已结束行消失，段头也消失（:505-514）', (tester) async {
    final client = _FakeClient([
      _job('c1', startedAt: 0, finishedAt: 2000),
    ]);
    await tester.pumpWidget(_host(client));
    await tester.pump();
    expect(find.text('已结束 1'), findsOneWidget);
    await tester.tap(find.text('清空'));
    await tester.pumpAndSettle();
    expect(find.text('已结束 1'), findsNothing);
    expect(find.text('npm run build'), findsNothing);
  });

  testWidgets('点有输出的行展开输出面板，再点收起（:290-311、:552-554）', (tester) async {
    final client = _FakeClient([
      _job('c1', startedAt: 0, finishedAt: 2000, output: 'build ok\nline2'),
    ]);
    await tester.pumpWidget(_host(client));
    await tester.pump();
    // 折叠态：输出面板不在屏上。
    expect(find.text('复制'), findsNothing);
    expect(find.text('build ok\nline2'), findsNothing);
    await tester.tap(find.text('npm run build'));
    await tester.pumpAndSettle();
    expect(find.text('复制'), findsOneWidget);
    expect(find.text('build ok\nline2'), findsOneWidget);
    // 命令行在面板里再出现一次（原版 command={job.label}，:298）。
    expect(find.text('npm run build'), findsNWidgets(2));
    await tester.tap(find.text('npm run build').first);
    await tester.pumpAndSettle();
    expect(find.text('复制'), findsNothing);
  });

  testWidgets('没输出的已结束行不可展开（:263-266 的 rowStatic）', (tester) async {
    final client = _FakeClient([
      _job('c1', startedAt: 0, finishedAt: 2000),
    ]);
    await tester.pumpWidget(_host(client));
    await tester.pump();
    await tester.tap(find.text('npm run build'));
    await tester.pumpAndSettle();
    expect(find.text('复制'), findsNothing);
    // 也没输出时面板显示「（无输出）」——但它根本没打开。
    expect(find.text('（无输出）'), findsNothing);
  });

  testWidgets('复制按钮把命令写进剪贴板并切到「已复制」（:301、locales.ts:39-40）', (tester) async {
    String? clipboard;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        final args = call.arguments as Map<Object?, Object?>;
        clipboard = args['text'] as String?;
      }
      return null;
    });
    final client = _FakeClient([
      _job('c1', startedAt: 0, finishedAt: 2000, output: 'done'),
    ]);
    await tester.pumpWidget(_host(client));
    await tester.pump();
    await tester.tap(find.text('npm run build'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('复制'));
    await tester.pump();
    expect(clipboard, 'npm run build');
    expect(find.text('已复制'), findsOneWidget);
    expect(find.text('复制'), findsNothing);
    // 1.2s 后回退成「复制」。
    await tester.pump(const Duration(milliseconds: 1300));
    expect(find.text('复制'), findsOneWidget);
  });

  testWidgets('停止按钮两段式：第一下变「确认停止」，第二下才真发 job/kill（:481-498）', (tester) async {
    final client = _FakeClient([_job('r1', status: 'running', startedAt: 0)]);
    await tester.pumpWidget(_host(client));
    await tester.pump();
    expect(client.killed, isEmpty);
    await tester.tap(find.byIcon(Icons.stop));
    await tester.pump();
    expect(client.killed, isEmpty);
    expect(find.text('确认停止'), findsOneWidget);
    await tester.tap(find.text('确认停止'));
    await tester.pump();
    expect(client.killed, ['r1']);
  });

  testWidgets('armed 3 秒未确认自动解除（KILL_ARM_MS，:55、:463-470）', (tester) async {
    final client = _FakeClient([_job('r1', status: 'running', startedAt: 0)]);
    await tester.pumpWidget(_host(client));
    await tester.pump();
    await tester.tap(find.byIcon(Icons.stop));
    await tester.pump();
    expect(find.text('确认停止'), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 3100));
    expect(find.text('确认停止'), findsNothing);
    expect(client.killed, isEmpty);
  });
}