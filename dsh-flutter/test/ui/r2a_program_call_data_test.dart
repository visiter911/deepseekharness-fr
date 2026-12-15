/// 批次 r2a：A4（步骤组标题 thinkingNext）、A5（重试投影）、A8/A9/A10/A34（程序调用判据）。
///
/// 数据层单测；渲染层在 `r2a_program_call_row_test.dart`。
library;

import 'package:dsh_flutter/dsh/process_groups.dart';
import 'package:dsh_flutter/ui/r2a_program_call.dart';
import 'package:dsh_flutter/ui/step_process_row.dart' show StepActivity;
import 'package:dsh_flutter/ui/turn_failure.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('A4 步骤组标题 thinkingNext（rc2 chat/step-process.ts:46-60）', () {
    test('首个类别缺席或只有 context → 「正在分析请求」', () {
      const ProcessActivitySummary empty = ProcessActivitySummary();
      expect(processThinkingTitle(empty), kProcessThinking);
      const ProcessActivitySummary contextOnly = ProcessActivitySummary(
        counts: <ProcessActivityCount>[
          ProcessActivityCount(StepActivity.context, 2),
        ],
      );
      expect(processThinkingTitle(contextOnly), kProcessThinking);
    });

    test('有已完成工作时 → 「{完成摘要}，正在思考下一步」', () {
      const ProcessActivitySummary read = ProcessActivitySummary(
        counts: <ProcessActivityCount>[
          ProcessActivityCount(StepActivity.read, 2),
        ],
      );
      expect(processThinkingTitle(read), '已读取文件，正在思考下一步');
      const ProcessActivitySummary two = ProcessActivitySummary(
        counts: <ProcessActivityCount>[
          ProcessActivityCount(StepActivity.read, 3),
          ProcessActivityCount(StepActivity.search, 1),
        ],
      );
      expect(processThinkingTitle(two), '已读取文件并搜索代码，正在思考下一步');
    });

    test('processLiveLabel 在没有运行中工具时走 thinkingNext，而不是「正在分析请求」', () {
      const ProcessActivitySummary read = ProcessActivitySummary(
        counts: <ProcessActivityCount>[
          ProcessActivityCount(StepActivity.read, 1),
        ],
      );
      expect(processLiveLabel(read), '已读取文件，正在思考下一步');
      // 有运行中工具时仍是「正在…」。
      const ProcessActivitySummary running = ProcessActivitySummary(
        counts: <ProcessActivityCount>[
          ProcessActivityCount(StepActivity.read, 1),
        ],
        running: StepActivity.read,
      );
      expect(processLiveLabel(running), '正在读取文件');
    });
  });

  group('A5 重试行文案与投影（rc2 MessageItem.tsx:119-133 / retry.ts:40-107）', () {
    const RetryAttempt attempt = RetryAttempt(
      retry: 2, mode: 'normal', maxRetries: 5, delayMs: 3000,
      retryState: 'scheduled',
    );

    test('标题「{label}（{retry}/{max}）」与倒计时「{seconds}s」两段', () {
      expect(
        retryTitleLine(attempt: attempt, state: RetryTraceState.active),
        '正在重试模型请求（2/5）',
      );
      expect(retryCountdownLine(3), '3s');
      // 旧整串仍保留给读屏公告。
      expect(
        retryStatusLine(attempt: attempt, state: RetryTraceState.active, seconds: 3),
        '正在重试模型请求（2/5） · 3s',
      );
    });

    test('retrying = active || inFlight：请求在飞也读「正在重试」', () {
      const RetryAttempt started = RetryAttempt(
        retry: 1, mode: 'normal', maxRetries: 5, delayMs: 1000,
        retryState: 'started',
      );
      expect(
        retryRowStateOf(attempt: started, inFlight: true, failed: false),
        RetryTraceState.active,
      );
      expect(
        retryRowStateOf(attempt: started, inFlight: false, failed: false),
        RetryTraceState.started,
      );
    });

    test('RetryChain：inFlight 只在「已开始 + 未关闭」时成立', () {
      final RetryChain chain = RetryChain();
      chain.addEvent('llm/retry', <String, dynamic>{
        'retryId': 'r', 'retry': 1, 'mode': 'normal', 'maxRetries': 3, 'delayMs': 1000,
      }, seq: 1, time: 1);
      chain.addEvent('llm/retry-started', <String, dynamic>{'retryId': 'r', 'retry': 1});
      expect(chain.inFlight, isTrue);
      expect(chain.failed, isFalse);
      chain.closeBoundary();
      expect(chain.inFlight, isFalse, reason: 'step 已关闭就不再是在飞');
    });

    test('RetryChain：failed 只在「本轮 error 收尾 + 已开始」时成立', () {
      final RetryChain chain = RetryChain();
      chain.addEvent('llm/retry', <String, dynamic>{
        'retryId': 'r', 'retry': 1, 'mode': 'normal', 'maxRetries': 3, 'delayMs': 1000,
      }, seq: 1, time: 1);
      chain.addEvent('llm/retry-started', <String, dynamic>{'retryId': 'r', 'retry': 1});
      chain.closeBoundary();
      expect(chain.failed, isFalse, reason: '轮次没有 error 收尾');
      chain.markTurnFailed();
      expect(chain.failed, isTrue);
    });

    test('未开始的 attempt 永远不算在飞/失败', () {
      final RetryChain chain = RetryChain();
      chain.addEvent('llm/retry', <String, dynamic>{
        'retryId': 'r', 'retry': 1, 'mode': 'normal', 'maxRetries': 3, 'delayMs': 1000,
      }, seq: 1, time: 1);
      chain.markTurnFailed();
      expect(chain.inFlight, isFalse);
      expect(chain.failed, isFalse, reason: 'retryState 仍是 scheduled');
    });
  });

  group('A8/A10 程序调用活动映射（rc2 sub-call-activity.ts:16-143）', () {
    test('固定表：读/搜/编/命令/联网/子智能体/计划/提问/任务/会话', () {
      expect(toolActivity('read'), SubCallActivity.read);
      expect(toolActivity('grep'), SubCallActivity.search);
      expect(toolActivity('apply_patch'), SubCallActivity.edit);
      expect(toolActivity('pwsh'), SubCallActivity.commands);
      expect(toolActivity('run_code'), SubCallActivity.commands);
      expect(toolActivity('web_fetch'), SubCallActivity.web);
      expect(toolActivity('send_message'), SubCallActivity.agents);
      expect(toolActivity('todo_write'), SubCallActivity.plan);
      expect(toolActivity('ask_user_question'), SubCallActivity.questions);
      expect(toolActivity('job_output'), SubCallActivity.tasks);
      expect(toolActivity('session_search'), SubCallActivity.sessions);
      expect(toolActivity('skill'), SubCallActivity.skills);
      expect(toolActivity('present'), SubCallActivity.deliverables);
      expect(toolActivity('plugin_manager'), SubCallActivity.plugins);
      expect(toolActivity('workflow'), SubCallActivity.workflows);
    });

    test('前缀规则：subagent_<preset> 归子智能体；未知工具无活动', () {
      expect(toolActivity('subagent_cordis'), SubCallActivity.agents);
      expect(toolActivity('mystery_tool'), isNull);
    });

    test('sharedSubCallActivity：全同才命名，混合/含未知/空 → null', () {
      expect(sharedSubCallActivity(<String>['read', 'read_image']), SubCallActivity.read);
      expect(sharedSubCallActivity(<String>['read', 'grep']), isNull);
      expect(sharedSubCallActivity(<String>['read', 'mystery']), isNull);
      expect(sharedSubCallActivity(const <String>[]), isNull);
    });

    test('标题：有子调用按活动、无子调用按描述、没有共享活动按「工具调用」', () {
      expect(
        programHeaderTitle(subCallNames: <String>['read', 'read_image'], description: '列目录'),
        '读取文件',
      );
      expect(
        programHeaderTitle(subCallNames: const <String>[], description: '列目录'),
        '列目录',
      );
      expect(
        programHeaderTitle(subCallNames: const <String>[], description: ''),
        '工具调用',
      );
      expect(
        programHeaderTitle(subCallNames: <String>['read', 'grep'], description: '混着来'),
        '工具调用',
      );
    });

    test('×N 只在多于一个子调用时出现', () {
      expect(programSubCallCount(1), isNull);
      expect(programSubCallCount(2), '×2');
      expect(programSubCallCount(7), '×7');
    });

    test('状态尾：error / stopped 才有文字', () {
      expect(programStateDetail(state: 'error'), '失败');
      expect(programStateDetail(state: 'error', denialSummary: '被审核拒绝'), '被审核拒绝');
      expect(programStateDetail(state: 'stopped'), '已停止');
      expect(programStateDetail(state: 'running'), isNull);
      expect(programStateDetail(state: 'ok'), isNull);
    });

    test('文案逐字：tool.title.code / tool.title.generic / row.subCallsOmitted', () {
      expect(kToolTitleCode, '源代码');
      expect(kToolTitleGeneric, '工具调用');
      expect(subCallsOmittedLabel(4), '显示更多（已折叠 4 项）');
    });

    test('程序工具判据只认 run_code / cua_run_code', () {
      expect(isProgramCallTool('run_code'), isTrue);
      expect(isProgramCallTool('cua_run_code'), isTrue);
      expect(isProgramCallTool('pwsh'), isFalse);
    });

    test('subCallNamesOf：只认 args 里的 subCalls，坏 JSON/缺 name 一律空表', () {
      expect(
        subCallNamesOf('{"subCalls":[{"name":"read"},{"name":"grep"}]}'),
        <String>['read', 'grep'],
      );
      expect(subCallNamesOf('{"subCalls":[{"name":1}]}'), isEmpty);
      expect(subCallNamesOf('not json'), isEmpty);
      expect(subCallNamesOf(null), isEmpty);
      expect(subCallNamesOf('{"other":1}'), isEmpty);
    });
  });

  group('A9 子调用限流（rc2 ToolCallTree.tsx:59-93）', () {
    test('上限内全列，超过 24 只列 20', () {
      expect(subCallListedCount(total: 3, limit: kSubCallListInitial), 3);
      expect(subCallListedCount(total: 24, limit: kSubCallListInitial), 24);
      expect(subCallListedCount(total: 25, limit: kSubCallListInitial), 20);
      expect(subCallListedCount(total: 25, limit: 20), 20);
      expect(subCallListedCount(total: 25, limit: 40), 25);
    });

    test('省略数 = 总数 - 已列数；每次激活翻倍', () {
      expect(subCallOmittedCount(total: 25, limit: 20), 5);
      expect(subCallOmittedCount(total: 3, limit: 20), 0);
      expect(subCallNextLimit(20), 40);
      expect(subCallNextLimit(40), 80);
    });
  });
}
