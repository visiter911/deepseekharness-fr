add_executable(dsh_tests
  main.cc
  tls_runtime_compat_tests.cc
  # 原生 generate_image 的 GIF 与图生图（img-gif / img-edits）：被测是
  # dsh::tools::PrepareImageGenRequest（纯函数：校验 + 请求构造）。链接沿用下面的
  # dsh_tools（ImageGenTool 就在那个库里）。
  image_gen_tests.cc
  # img-http：ImageGenTool::Run 的**真实 HTTP 往返**（进程内 loopback 服务，
  # 用 dsh::net::Listen("127.0.0.1", 0, ...) 起，不外连、不起外部进程）。
  image_gen_http_tests.cc
  # 推理等级多选（reasoning_levels）+ 生效 provider 解析：被测是 core/engine.h 的
  # ReasoningRank/ResolveReasoningEffort、llm/openai.h 的 IsValidReasoningEffort、
  # tests/llm_settings_priority.h 的 ResolveActiveProvider。全是纯函数/内联头，
  # 不需要链接 core engine（core engine 在 MSVC 下编不出来）。
  reasoning_levels_tests.cc
  tool_result_prune_seq_zero_test.cc
  prune_rebuild_history_tests.cc
  tool_result_prune_measurement_tests.cc
  tool_result_prune_tests.cc
  tool_result_prune_apply_tests.cc
  pwsh_ready_cancel_tests.cc
  foundation_tests.cc
  # rc2 会话头 origin 三值校验（subagent|side|rewind）：读的是 dsh_session 的
  # SessionHeaderFromJson，所以要链上该模块。
  session_header_tests.cc
  # rc2 B2-4：origin 的**列表**语义（subagent/side 不进列表，rewind 照常）。
  # 需要 Json/SessionHeaderFromJson，链接与上面同一组库。
  session_origin_list_tests.cc
  # rc2 S1-a：subagent 工具声明面（纯数据，只 include subagent_ops.h + Json）。
  subagent_tool_tests.cc
  # 1.9.21 审查低 #15：\s / \S 类内外一致（走真实 FsTools::Grep）。
  regex_space_tests.cc
  # 审查 #11：OpenAI 流式 tool call 的累积/交付（StreamToolAccumulator 是纯数据，
  # 只 include openai.h + Json；名字拼接与 flush 幂等在此逐条断言）。
  openai_stream_tool_call_tests.cc
  # 1.9.27 pwsh 自测：cwd 三级回落 / 结果文本分段与退出码标记 / provider 优先。
  # 纯函数（pwsh_result_text.h + tests/llm_settings_priority.h），不依赖 Engine 与常驻宿主。
  pwsh_result_tests.cc
  # 1.9.31：宿主死后是否重跑同一条脚本（纯策略，pwsh_retry_policy.h）。
  pwsh_retry_policy_tests.cc
  # 1.9.40 rc2：pwsh 输出上限对齐 shell（64,000 B 尾部 + 64 MiB spill + 短输出不建文件）。
  # 纯逻辑（pwsh_output_spill.h），MSVC 上可跑。
  pwsh_output_spill_tests.cc
  # 1.9.32：前台命令取消（shell Run 的取消探针；POSIX 分支）。
  cancel_probe_tests.cc
  # 1.9.32：强杀后缺失 tool 结果的补齐（会话必须还能打开/继续）。
  tool_result_repair_tests.cc
  # 1.9.33：bridge/ticket 的 force 语义（电脑端重启后强制换票）。
  bridge_ticket_policy_tests.cc
  # rc3 自动压缩 pre-step 判定（DecidePressure / ShouldCompact）：纯数据，只 include
  # compaction.h，链接沿用下面的 dsh_session。
  compaction_pressure_tests.cc
  # 0.4.0-alpha.1：配置层验收（ResolveCompactPolicy / ResolveCompactSpec）。
  compaction_config_040_tests.cc
  # 0.4.0-alpha.1：检查点引用块 + 摘要收缩（recent-messages / output-cap）。
  compaction_recent_040_tests.cc
  # 0.4.0-alpha.1：输出上限拟合（FitOutputCap / 1024 下限 / 输入估算）。
  compaction_outputcap_040_tests.cc
  # 0.4.0-alpha.1：选段（全部已应答历史 / 未应答留后 / keepUnread / retainTokens）。
  compaction_range_040_tests.cc
  # 0.4.0-alpha.1：request-finish 截断重发（finish reason 的 maxTokens 契约）。
  compaction_pause_resend_040_tests.cc
  # 0.4.0-alpha.1 集成（w3 新增，不改 audit-code 既有条目）：失败暂停策略的真实实现
  # （CompactionPauseGate，engine 三个钩子直接委托它）。
  compaction_pause_gate_040_tests.cc
  # 0.4.0-alpha.1 集成：真实 AgentLoop 驱动 request-finish 截断重发的 continue 路径。
  loop_request_finish_040_tests.cc
  # 0.4.0-alpha.1：工作区存储域 v3（environments / 多目录 / v1→v3 迁移 / 占用拒绝）。
  workspace_040_tests.cc
  # 0.4.0-alpha.1：会话标题规范化/fallback（dsh-session-title/src/normalize.ts）。
  session_title_040_tests.cc
  # 0.4.0-alpha.1：辅助模型与会话标题 LLM 的纯逻辑（路线解析/推理/提示词/输出）。
  auxiliary_title_040_tests.cc
  # 0.4.0-alpha.1：attempt 级重放（start/chunk/end 帧、结算顺序、delivered_chunk 解除）。
  loop_attempt_replay_040_tests.cc
  # 0.4.0-alpha.1：会话标题 LLM 的触发点（cb.after_user_message 必须在 user/message 落盘之后）。
  loop_user_message_hook_040_tests.cc
  # 0.4.0-alpha.1：搜图（text_to_image / image_to_image）的参数校验与工具声明。
  image_search_040_tests.cc
  # 0.4.0-rc.1：P3 fork 继承切点、P5 摘要沿用 reasoningEffort（纯函数）。
  fork_summary_rc1_tests.cc
  # 0.4.0-rc.1：turnOutline 投影折叠（预览预算 / draft 提交 / 顺序守卫）。
  turn_outline_rc1_tests.cc
  # 0.4.0-alpha.1：settings/update 对 null 的真实语义（Flutter saveMany 的 unset 依赖它）。
  settings_update_null_040_tests.cc
  # 0.4.0-alpha.1（w6）：schedule 存储域 v3（create.workspaceId / destination /
  # version 1-3 兼容 / 旧 cwd 目标迁移）。被测是 ScheduleStore 真实实现，
  # 与 dsh_core_engine 无关，链接 dsh_schedule 即可（不重复编 store.cc）。
  schedule_040_tests.cc
  # 由 src/schedule/schedule_target_test.cc 迁入的 12 条既有 target 用例。
  # 原独立目标在本机无法运行（见 src/schedule/CMakeLists.txt 的说明），
  # 迁到这里后与全量用例同跑、同结论。
  schedule_target_tests.cc
  # w6：0.4 rc.1 注册表级置顶 / 归档集合（workspace_pin_040_tests 直接驱动
  # WorkspaceStore 的 PinSession/UnpinSession/ArchiveSession/UnarchiveSession）。
  workspace_pin_040_tests.cc
  # 0.4.0-rc.1 P1：会话全文搜索纯函数层（事件 → 字段文本、匹配、片段 + UTF-16 高亮、
  # 字段优先级 / 命中数 / updatedAt 排序、archived 三态 / seen / origin / cwd 过滤）。
  # 被测 dsh/session/session_search_index.h，链接沿用下面的 dsh_session。
  session_search_tests.cc
  # 0.4.0-rc.1 P5：inbox 纯函数层（agent/inbox/spliced 折叠、claim 账本、wire 视图、
  # splice 归一化 / outcome:'canceled'）。被测 dsh/session/inbox.h，链接沿用 dsh_session。
  inbox_tests.cc
  # w6：wire Router 的 args 契约（10 条）—— 真实 Router::Dispatch + 同形状探针 handler。
  # 只 include dsh/wire/router.h（dsh_wire 的 PUBLIC 头目录）与 foundation 的 json/status，
  # 链接沿用下面的 dsh_wire（router.cc 的真实实现），无需额外目标。
  router_args_contract_tests.cc
  # v2：actionCards 投影（17 条）—— 只 include dsh/actioncards/projection.h 与 foundation 的 json.h，
  # 走 dsh_actioncards 的真实实现（projection.cc / kind.cc 等），故下面补一条 dsh_actioncards 链接；
  # 该库的 include 目录是 PUBLIC，链接后头文件自然可见。
  actioncards_projection_tests.cc
  # 1.9.46（cancel-cmd）：审批/提问挂起等待被 session/cancel 唤醒
  # （WaterfallBroker::CancelPendingForAgent：审批 kCancelled fail-closed、提问 kForbidden、
  # 只取消目标 agent、结算即摘除、迟到回执 kNotFound）。被测是 dsh_questions 的真实实现。
  waterfall_cancel_tests.cc
  # 1.9.47（cancel-priority）：LLM 流式等待对 session/cancel 的响应
  # （StreamIdleTimeout 取消探针 -> kLlmAborted；OpenAI/Anthropic Stream 用只 accept
  # 不回字节的 loopback 服务验证 200ms 内返回；无探针时 idle timeout 仍是 kLlmTimeout）。
  llm_cancel_probe_tests.cc
)
# dsh_llm 只为 include 其公开头（openai.h 的 EndpointPathFor 是 inline，不需要链接实现）。
# dsh_wire 只依赖 dsh_foundation（1.9.21 审查 #8 的 WS 帧长/分片上限测试在这里跑）。
# dsh_tools：审查 #15 的 regex_space_tests 走真实 FsTools::Grep。
# dsh_actioncards：v2 的 actioncards_projection_tests 走真实投影实现（只依赖 foundation，MSVC 可编）。
target_link_libraries(dsh_tests PRIVATE dsh_foundation dsh_session dsh_llm dsh_wire dsh_tools dsh_actioncards)
# w6：schedule 存储域 v3 的用例要 include dsh/schedule/store.h，且 store.cc 已上面
# 直接编进 dsh_tests（schedule 模块只依赖 foundation）。
target_include_directories(dsh_tests PRIVATE ${CMAKE_CURRENT_SOURCE_DIR}/../src/schedule/include)
# w6：schedule 用例需要 store.cc 的实现 —— 链接 dsh_schedule 库（不重复编译）。
target_link_libraries(dsh_tests PRIVATE dsh_schedule)
# w6：旧 cwd 迁移用例要真实驱动 WorkspaceStore（CountStartingIn / ResolveByPath / CreateOrGet）。
target_link_libraries(dsh_tests PRIVATE dsh_workspace)
target_include_directories(dsh_tests PRIVATE ${CMAKE_CURRENT_SOURCE_DIR}/../src/workspace/include)

# w6：schedule 存储域 v3 的用例已并入上面的 dsh_tests（正式入口）。
# 早期为绕开本机 dsh_tests 半途退出的临时独立目标 dsh_schedule_v3_tests 已于本批 retire；
# 与之配套的独立入口 tests/schedule_040_main.cc 也已删除（原「保留备用入口」的做法
# 已无必要：dsh_tests 现在能顺序跑完全部用例，包括 schedule v3 这 12 条）。
# subagent_ops.cc 单独编进测试目标：**不能**链 dsh_core_engine —— 那会把 quickjs
# 拖进来，而 quickjs 是 C99 + GNU 扩展（见 tools/CMakeLists.txt 的说明），MSVC 编不过。
# 本文件只有纯数据（工具声明与文案），不依赖 Engine，所以单编完全够用。
add_library(dsh_subagent_ops_test STATIC ${CMAKE_CURRENT_SOURCE_DIR}/../src/core/subagent_ops.cc)
target_include_directories(dsh_subagent_ops_test PRIVATE
  ${CMAKE_CURRENT_SOURCE_DIR}/../include
  ${CMAKE_CURRENT_SOURCE_DIR}/../src/core
)
target_compile_features(dsh_subagent_ops_test PRIVATE cxx_std_20)
target_link_libraries(dsh_subagent_ops_test PUBLIC dsh_foundation)
target_link_libraries(dsh_tests PRIVATE dsh_subagent_ops_test)
# team 工具声明（1.9.21 的 schema bug：属性级 required 让上游 400）。
#
# 不能链 dsh_team：team_board.cc 用了 clock_gettime/CLOCK_REALTIME，MSVC 编不过
# （既有平台限制，非本次改动引入）。所以只单独编 team_tools.cc 并**只调用它自己的
# 纯数据函数**（CreateDeclaration 等静态成员），不碰 RunList/SaveState 那些要链
# team_board 实现的路径 —— 单编时它们只产生未解析符号，只要不被引用就不会链接失败。
# 只编**声明面**那个 TU（team_tool_schema.cc）：它不碰 team_board，
# 所以 MSVC 能编、链得上。
add_library(dsh_team_tools_test STATIC
  ${CMAKE_CURRENT_SOURCE_DIR}/../src/team/team_tool_schema.cc)
target_include_directories(dsh_team_tools_test PRIVATE
  ${CMAKE_CURRENT_SOURCE_DIR}/../include
  ${CMAKE_CURRENT_SOURCE_DIR}/../src/team/include
  ${CMAKE_CURRENT_SOURCE_DIR}/../src/tools/include
)
target_compile_features(dsh_team_tools_test PRIVATE cxx_std_20)
target_link_libraries(dsh_team_tools_test PUBLIC dsh_foundation)
target_link_libraries(dsh_tests PRIVATE dsh_team_tools_test)
target_include_directories(dsh_tests PRIVATE
  ${CMAKE_CURRENT_SOURCE_DIR}/../src/team/include
  ${CMAKE_CURRENT_SOURCE_DIR}/../src/tools/include
  # 1.9.32：tool_result_repair.h 住在 src/core/include（非公开头），测试按相对路径取；
  # 缺这一项时 MSVC 上 dsh_tests 直接编译失败（POSIX/NDK 侧靠别的目录偶然能找到）。
  ${CMAKE_CURRENT_SOURCE_DIR}/../src/core/include
)
target_compile_features(dsh_tests PRIVATE cxx_std_20)
# 0.4：request-finish 截断重发验收直接测 AssistantStream（src/loop/include），
# 输出上限拟合直接测 src/llm/include 的 llm_headers（openai.h 是 inline，无须链接实现）。
target_include_directories(dsh_tests PRIVATE
  ${CMAKE_CURRENT_SOURCE_DIR}/../src/loop/include
  ${CMAKE_CURRENT_SOURCE_DIR}/../src/llm/include
)
# AssistantStream 的实现在 dsh_loop（只依赖 dsh_foundation，无额外牵连）。
target_link_libraries(dsh_tests PRIVATE dsh_loop)
# 0.4：验证 settings/update 对 null 的真实语义（dsh_settings 只依赖 foundation）。
target_link_libraries(dsh_tests PRIVATE dsh_settings)
# 1.9.46（cancel-cmd）：waterfall_cancel_tests 走 WaterfallBroker 的真实实现
# （dsh_questions 只依赖 dsh_foundation；MSVC 下照常构建，不在跳过名单里）。
target_link_libraries(dsh_tests PRIVATE dsh_questions)
# 0.4：工作区存储域 v3 的真实实现（workspace_040_tests 直接驱动 WorkspaceStore）。
target_link_libraries(dsh_tests PRIVATE dsh_workspace)
# 辅助模型纯逻辑层（auxiliary_title_040_tests.cc）。抽成独立库正是为了这里能链接。
target_link_libraries(dsh_tests PRIVATE dsh_auxiliary)
# P3 fork 继承切点（fork_summary_rc1_tests.cc）。
target_link_libraries(dsh_tests PRIVATE dsh_subagentfork)
# subagent_ops.h 住在 src/core（不在公开 include 里），测试直接按相对路径取。
target_include_directories(dsh_tests PRIVATE ${CMAKE_CURRENT_SOURCE_DIR}/../src/core)
# pwsh_result_tests.cc 的 llm_settings_priority.h 住在 tests/ 自己目录里。
target_include_directories(dsh_tests PRIVATE ${CMAKE_CURRENT_SOURCE_DIR})
add_test(NAME dsh_tests COMMAND dsh_tests)

# 1.9.21 审计高 #4：tar 解包的 size 整数溢出。用例直接包含 fetch.cc，所以这个
# 测试文件必须**单独**编成一个目标（它已包含 fetch.cc，不能再链进 dsh_tests，
# 否则会重复定义 fetch.cc 里的符号）；测试设施（Register/Expect/RunAll）仍取自 main.cc，
# 与本文件其它测试同一惯例。
add_executable(dsh_pluginhost_fetch_tests pluginhost_fetch_tests.cc main.cc)
target_compile_features(dsh_pluginhost_fetch_tests PRIVATE cxx_std_20)
# fetch.cc 依赖 foundation（Status / Json / net），与 dsh_tests 同一套链接面。
target_include_directories(dsh_pluginhost_fetch_tests PRIVATE
  ${CMAKE_CURRENT_SOURCE_DIR}/../include
  ${CMAKE_CURRENT_SOURCE_DIR}/../src/pluginhost
  ${CMAKE_CURRENT_SOURCE_DIR}/../src/pluginhost/include
)
target_link_libraries(dsh_pluginhost_fetch_tests PRIVATE dsh_foundation)
add_test(NAME dsh_pluginhost_fetch_tests COMMAND dsh_pluginhost_fetch_tests)

# 1.9.21 审查中 #10：POSIX 超时杀**整组**（tools/shell.cc 的 setpgid + kill(-pgid)）。
#
# 只编 POSIX 分支：Windows 上 ShellTool 走 Job Object，没有进程组语义可验。
# 注意这里**必须**真的带 if(UNIX) 条件：shell_group_tests.cc 直接用 <unistd.h>
# 与 setpgid/kill(-pgid)，MSVC 下没有这些头文件，不包起来会让 DSH_BUILD_TESTS=ON
# 的默认全目标构建在编译阶段就中断（C1083: unistd.h）。
if(UNIX)
  add_executable(dsh_shell_group_tests shell_group_tests.cc main.cc)
  target_compile_features(dsh_shell_group_tests PRIVATE cxx_std_20)
  target_include_directories(dsh_shell_group_tests PRIVATE
    ${CMAKE_CURRENT_SOURCE_DIR}/../include
    ${CMAKE_CURRENT_SOURCE_DIR}/../src/tools/include
  )
  # 进程组验证走 tools/shell.cc 的真实实现（dsh_tools 只依赖 foundation）。
  target_link_libraries(dsh_shell_group_tests PRIVATE dsh_tools)
  add_test(NAME dsh_shell_group_tests COMMAND dsh_shell_group_tests)
endif()