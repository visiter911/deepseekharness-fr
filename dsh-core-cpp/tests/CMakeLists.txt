add_executable(dsh_tests
  main.cc
  tls_runtime_compat_tests.cc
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
)
# dsh_llm 只为 include 其公开头（openai.h 的 EndpointPathFor 是 inline，不需要链接实现）。
# dsh_wire 只依赖 dsh_foundation（1.9.21 审查 #8 的 WS 帧长/分片上限测试在这里跑）。
# dsh_tools：审查 #15 的 regex_space_tests 走真实 FsTools::Grep。
target_link_libraries(dsh_tests PRIVATE dsh_foundation dsh_session dsh_llm dsh_wire dsh_tools)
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
add_executable(dsh_shell_group_tests shell_group_tests.cc main.cc)
target_compile_features(dsh_shell_group_tests PRIVATE cxx_std_20)
target_include_directories(dsh_shell_group_tests PRIVATE
  ${CMAKE_CURRENT_SOURCE_DIR}/../include
  ${CMAKE_CURRENT_SOURCE_DIR}/../src/tools/include
)
target_link_libraries(dsh_shell_group_tests PRIVATE dsh_tools)
add_test(NAME dsh_shell_group_tests COMMAND dsh_shell_group_tests)