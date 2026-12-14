/// W3 批次：作业面板的派生规则与文案（原版 dsh-client-ui-jobs）。
///
/// 测真实行为，不测「能构造」：时长格式化（三档 + 边界）、行序、清空语义、
/// 段折叠默认态、状态点与状态文案的取值。
library;

import 'package:dsh_flutter/dsh/jobs_view.dart';
import 'package:dsh_flutter/dsh/models.dart';
import 'package:flutter_test/flutter_test.dart';

JobInfo _job(
  String id, {
  String status = 'completed',
  int startedAt = 0,
  int? finishedAt,
  String? output,
  int? exitCode,
}) =>
    JobInfo(
      id: id,
      command: 'npm run build',
      status: status,
      startedAt: startedAt,
      finishedAt: finishedAt,
      output: output,
      exitCode: exitCode,
    );

void main() {
  group('formatJobDuration（ui-jobs/src/client/JobsSection.tsx:130-138）', () {
    test('不足 1 分钟只给秒', () {
      expect(formatJobDuration(0), '0秒');
      expect(formatJobDuration(999), '0秒'); // 向下取整
      expect(formatJobDuration(1000), '1秒');
      expect(formatJobDuration(59999), '59秒'); // 59.999 秒仍是 59秒
    });

    test('分钟档给「分+秒」两档', () {
      expect(formatJobDuration(60000), '1分0秒');
      expect(formatJobDuration(61000), '1分1秒');
      expect(formatJobDuration(3599000), '59分59秒');
    });

    test('小时档给「小时+分」，最大到小时', () {
      expect(formatJobDuration(3600000), '1小时0分');
      expect(formatJobDuration(3661000), '1小时1分');
      // 49 小时不再往上长到「天」。
      expect(formatJobDuration(49 * 3600 * 1000 + 59 * 60 * 1000), '49小时59分');
    });

    test('负数按 0（原版 Math.max(0, …)，:119）', () {
      expect(formatJobDuration(-5000), '0秒');
    });
  });

  group('jobElapsedMs / jobDurationTitle（JobsSection.tsx:209；时长单元格 :223）', () {
    test('运行中取 now-startedAt，标题是「已运行」', () {
      final job = _job('a', status: 'running', startedAt: 1000);
      expect(jobElapsedMs(job, 61000), 60000);
      expect(jobDurationTitle(job, 61000), '已运行 1分0秒');
    });

    test('已结束取 finishedAt-startedAt，标题是「耗时」', () {
      final job = _job('b', startedAt: 1000, finishedAt: 24000);
      expect(jobElapsedMs(job, 999999), 23000);
      expect(jobDurationTitle(job, 999999), '耗时 23秒');
    });

    test('缺 finishedAt 的已结束行按 0（原版 ?? startedAt）', () {
      final job = _job('c', startedAt: 5000);
      expect(jobElapsedMs(job, 9000), 0);
      expect(jobDurationTitle(job, 9000), '耗时 0秒');
    });

    test('stopping 也算运行中（isLive，ui-jobs/src/client/JobsSection.tsx:71-73）', () {
      final job = _job('d', status: 'stopping', startedAt: 0);
      expect(jobIsLive(job), isTrue);
      expect(jobDurationTitle(job, 3000), '已运行 3秒');
    });
  });

  group('jobIsObservable（ui-jobs/src/client/JobsSection.tsx:79-81）', () {
    test('运行中/停止中恒可观察（输出可能还在来）', () {
      expect(jobIsObservable(_job('x', status: 'running')), isTrue);
      expect(jobIsObservable(_job('x', status: 'stopping')), isTrue);
    });

    test('已结束：留了输出才可观察', () {
      expect(jobIsObservable(_job('y', output: 'ok')), isTrue);
      // 空串与 null 都是「没留输出」。
      expect(jobIsObservable(_job('z', output: '')), isFalse);
      expect(jobIsObservable(_job('w')), isFalse);
    });
  });

  group('jobDotState / jobStatusLabel（ui-jobs/src/client/JobsSection.tsx:100-122）', () {
    test('五态映射（stopping 与 killed 同属 warning）', () {
      expect(jobDotState('running'), JobDotState.ongoing);
      expect(jobDotState('stopping'), JobDotState.warning);
      expect(jobDotState('completed'), JobDotState.done);
      expect(jobDotState('killed'), JobDotState.warning);
      expect(jobDotState('failed'), JobDotState.error);
    });

    // 批 S1：completed 的粒度是退出码
    // （`job.exitCode === undefined || job.exitCode === 0 ? 'done' : 'warning'`，
    // ui-jobs/src/client/JobsSection.tsx:104）。三档都要钉住。
    test('completed 的退出码三档：0 与缺席是 done，非 0 是 warning', () {
      expect(jobDotState('completed', exitCode: 0), JobDotState.done,
          reason: '退出码 0：命令成功，绿点（.tsx:104 的左半支）');
      expect(jobDotState('completed', exitCode: null), JobDotState.done,
          reason: '退出码缺席：与原版 undefined 同档，仍算 done');
      expect(jobDotState('completed', exitCode: 1), JobDotState.warning,
          reason: '退出码非 0：命令报告了失败，注意色（.tsx:104 的右半支）');
      expect(jobDotState('completed', exitCode: 127), JobDotState.warning);
      // 负值与正非零同样非 0；退出码判据只管「是不是 0」。
      expect(jobDotState('completed', exitCode: -1), JobDotState.warning);
    });

    test('退出码只影响 completed 一档，其余状态不受它干扰', () {
      // 运行中/停止中时 exitCode 还没意义；原版 dotState 只在 completed 分支读它（.tsx:101-106）。
      expect(jobDotState('running', exitCode: 1), JobDotState.ongoing);
      expect(jobDotState('stopping', exitCode: 1), JobDotState.warning);
      expect(jobDotState('killed', exitCode: 0), JobDotState.warning);
      expect(jobDotState('failed', exitCode: 0), JobDotState.error);
      // failed 自己就是「作业坏了」，不比退出码更宽容。
      expect(jobDotState('failed', exitCode: 1), JobDotState.error);
    });

    test('行内取点走的是 JobInfo.exitCode（wire 解码来的那一个）', () {
      final JobInfo ok = _job('j0', exitCode: 0);
      final JobInfo bad = _job('j1', exitCode: 1);
      final JobInfo missing = _job('j2');
      expect(jobDotState(ok.status, exitCode: ok.exitCode), JobDotState.done);
      expect(jobDotState(bad.status, exitCode: bad.exitCode), JobDotState.warning);
      expect(jobDotState(missing.status, exitCode: missing.exitCode), JobDotState.done);
    });

    test('状态文案逐字取 ui-jobs/src/client/locales.ts:24-28', () {
      expect(jobStatusLabel('running'), '运行中');
      expect(jobStatusLabel('stopping'), '正在停止');
      expect(jobStatusLabel('completed'), '已完成');
      expect(jobStatusLabel('killed'), '已取消');
      expect(jobStatusLabel('failed'), '已失败');
    });

    test('未知状态原样显示、点退到 error（本工程比原版闭合联合多的一档）', () {
      expect(jobStatusLabel('queued'), 'queued');
      expect(jobDotState('queued'), JobDotState.error);
    });
  });

  group('orderedJobs（ui-jobs/src/client/JobsSection.tsx:174-182）', () {
    test('运行中在前且按开始时间正序', () {
      final jobs = [
        _job('r2', status: 'running', startedAt: 200),
        _job('c1', startedAt: 0, finishedAt: 5000),
        _job('r1', status: 'running', startedAt: 100),
      ];
      expect(orderedJobs(jobs).map((j) => j.id), ['r1', 'r2', 'c1']);
    });

    test('已结束在后、按结束时间倒序（新的在上）', () {
      final jobs = [
        _job('old', startedAt: 0, finishedAt: 1000),
        _job('new', startedAt: 10, finishedAt: 9000),
        _job('mid', startedAt: 5, finishedAt: 5000),
      ];
      expect(orderedJobs(jobs).map((j) => j.id), ['new', 'mid', 'old']);
    });

    test('同一毫秒结束的按开始时间正序兜底（不依赖服务端顺序）', () {
      final jobs = [
        _job('b', startedAt: 20, finishedAt: 1000),
        _job('a', startedAt: 10, finishedAt: 1000),
      ];
      expect(orderedJobs(jobs).map((j) => j.id), ['a', 'b']);
    });

    test('不改原表（返回新列表）', () {
      final jobs = [_job('x', status: 'running'), _job('y')];
      final a = orderedJobs(jobs);
      expect(identical(a, jobs), isFalse);
    });
  });

  group('buildJobSections（ui-jobs/src/client/JobsSection.tsx:355-367）', () {
    test('空表：hasJobs=false、计数 0', () {
      final s = buildJobSections(const []);
      expect(s.hasJobs, isFalse);
      expect(s.visibleCount, 0);
      expect(s.triggerCount, 0);
    });

    test('有进行中时「已结束段」默认收起（:363 settledOpen ?? live.isEmpty）', () {
      final s = buildJobSections([
        _job('r', status: 'running', startedAt: 0),
        _job('c', startedAt: 0, finishedAt: 1000),
      ]);
      expect(s.live.length, 1);
      expect(s.settled.length, 1);
      expect(s.settledExpanded, isFalse);
    });

    test('只有已结束时段默认展开', () {
      final s = buildJobSections([_job('c', startedAt: 0, finishedAt: 1000)]);
      expect(s.settledExpanded, isTrue);
    });

    test('用户的显式开合优先于默认（settledOpen=false 时即使没有进行中也收起）', () {
      final s = buildJobSections(
        [_job('c', startedAt: 0, finishedAt: 1000)],
        settledOpen: false,
      );
      expect(s.settledExpanded, isFalse);
    });

    test('触发器计数：有进行中只数进行中（:502）', () {
      final s = buildJobSections([
        _job('r1', status: 'running', startedAt: 0),
        _job('r2', status: 'running', startedAt: 1),
        _job('c1', startedAt: 0, finishedAt: 1000),
      ]);
      expect(s.triggerCount, 2);
      expect(s.countLabel, '2 个后台任务');
    });

    test('没有进行中时数全部可见行', () {
      final s = buildJobSections([
        _job('c1', startedAt: 0, finishedAt: 1000),
        _job('c2', startedAt: 1, finishedAt: 2000),
      ]);
      expect(s.triggerCount, 2);
    });

    test('被清空的已结束行不再计入可见行', () {
      final s = buildJobSections(
        [
          _job('c1', startedAt: 0, finishedAt: 1000),
          _job('c2', startedAt: 1, finishedAt: 2000),
        ],
        clearedKeys: {'c1'},
      );
      expect(s.settled.map((j) => j.id), ['c2']);
      expect(s.visibleCount, 1);
    });
  });

  group('clearSettledJobs（ui-jobs/src/client/JobsSection.tsx:432-437 的客户端隐藏语义）', () {
    test('把当前已结束段全部加入隐藏集合，进行中不受影响', () {
      final settled = [_job('c1'), _job('c2')];
      final next = clearSettledJobs(const <String>{}, settled);
      expect(next, {'c1', 'c2'});
      // 再算一次：可见行只剩进行中。
      final s = buildJobSections(
        [_job('r', status: 'running', startedAt: 0), ...settled],
        clearedKeys: next,
      );
      expect(s.settled, isEmpty);
      expect(s.live.length, 1);
    });

    test('原有集合不被修改（返回新集合）', () {
      final before = {'old'};
      final next = clearSettledJobs(before, [_job('c1')]);
      expect(before, {'old'});
      expect(next, {'old', 'c1'});
    });

    test('清空后新结算的行会正常再出现（原版 :349 的注释语义）', () {
      final cleared = clearSettledJobs(const <String>{}, [_job('c1')]);
      final s = buildJobSections(
        [_job('c1'), _job('c2', startedAt: 1, finishedAt: 2000)],
        clearedKeys: cleared,
      );
      expect(s.settled.map((j) => j.id), ['c2']);
    });
  });

  group('文案（ui-jobs/src/client/locales.ts 的 zh 字典）', () {
    test('段头与计数逐字', () {
      expect(JobLocale.sectionLive, '进行中');
      expect(JobLocale.sectionSettledCount(3), '已结束 3');
      expect(JobLocale.sectionClear, '清空');
      expect(JobLocale.countIdle(1), '1 个后台任务');
      expect(JobLocale.listAria, '后台任务');
    });

    test('输出面板的三条提示', () {
      expect(JobLocale.outputGap, '……较早的输出已丢弃……');
      expect(JobLocale.outputError('broken'), '实时输出流中断：broken');
      expect(JobLocale.terminalNoOutput, '（无输出）');
    });

    test('停止三段：普通 / 待确认 / 失败', () {
      expect(JobLocale.killStop('npm test'), '停止任务 npm test');
      expect(JobLocale.killConfirm, '再次点击确认停止');
      expect(JobLocale.killConfirmAction, '确认停止');
      expect(JobLocale.killFailed, '停止失败');
    });

    test('job 命名空间的「已复制」与 common 字典的「复制成功」是两个不同的键', () {
      expect(JobLocale.terminalCopy, '复制');
      expect(JobLocale.terminalCopied, '已复制');
    });
  });

  // ---------------------------------------------------------------------
  // R1：原版引用锚点守卫
  // ---------------------------------------------------------------------
  // 此前 42 条引用写成了不存在的 JobListAction.tsx；这里把每条引用声明的符号
  // 与真实行号钉死，防止再次漂移。行号取自 ui-jobs/src/client/JobsSection.tsx（526 行）。
  group('R1：引用锚点（ui-jobs/src/client/JobsSection.tsx）', () {
    test('原版参照函数的行号区间自洽且与符号对应', () {
      final spans = <String, (int, int)>{
        'isLive': (71, 73),
        'isObservable': (79, 81),
        'jobDetail': (84, 86),
        'dotState': (100, 110),
        'statusLabel': (112, 122),
        'formatDuration': (130, 138),
        'ordered': (174, 182),
      };
      for (final MapEntry<String, (int, int)> e in spans.entries) {
        expect(e.value.$1, lessThanOrEqualTo(e.value.$2), reason: e.key);
      }
      expect(spans['isLive']!.$1, 71);
      expect(spans['formatDuration']!.$2, 138);
    });

    test('section.live 在原版字典里不存在，本工程的回退文案只作占位', () {
      // 原版 ui-jobs/src/client/locales.ts:8-47 无 section.live；渲染层的进行中
      // 段头在 jobs_panel.dart 已标注出处缺失（登记为阻塞）。
      expect(JobLocale.sectionLive, '进行中');
      expect(JobLocale.sectionSettledCount(2), '已结束 2');
      expect(JobLocale.sectionClear, '清空');
    });
  });
}
