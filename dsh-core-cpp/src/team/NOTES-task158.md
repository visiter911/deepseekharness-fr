# task-158 交付记录（agent-team 任务板）

日期：2026-12-05 / 执行人：k-agent-team

## 产物

| 文件 | 行数 | 内容 |
|---|---|---|
| `src/team/include/dsh/team/team_board.h` | 222 | 持久类型 / 视图 / 命令 / 事件端口声明 |
| `src/team/team_board.cc` | 901 | 折叠 + 视图推导 + 四条命令 + 严格解码 + 依赖图校验 |
| `src/team/include/dsh/team/team_tools.h` | 97 | 四个工具的类与声明入口 |
| `src/team/team_tools.cc` | 549 | 四个工具的 schema / 参数校验 / 渲染 / 事件写入 |
| `src/team/include/dsh/team/team_engine.h` | 105 | 事件读写宏 DSH_TEAM_EVENT_IO + 分发宏 DSH_TEAM_TOOL_DISPATCH |
| `src/team/CMakeLists.txt` | 16 | dsh_team 静态库 |
| `src/team/probe/team_probe.cc` | 288 | 端到端探针（11 组，44 项检查） |
| `src/team/probe/build_probe.bat` | 31 | MSVC 探针构建（只编需要的 TU） |
| `src/team/PATCH-events-agentTeam.md` | 87 | 交 k-proj-channel 合成用的 4 行投影接线补丁（已验证可编译） |

## 对既有文件的改动（全部新增行，无删除）

| 文件 | 行号 | 改动 |
|---|---|---|
| `dsh-core-cpp/CMakeLists.txt` | 53-56 | DSH_MODULES 加 `team`（3 行注释 + 1 行条目） |
| `dsh-core-cpp/src/core/CMakeLists.txt` | 42-44 | `target_include_directories` 加 `../team/include` |
| 同上 | 68 | `target_link_libraries` 加 `dsh_team` |
| `src/core/engine.cc` | 79-81 | `#include "dsh/team/team_engine.h"`（+2 行注释） |
| 同上 | 7162-7170 | call_tool 的 team 分发（1 个 if + 1 个宏调用，+7 行注释） |
| 同上 | 7684-7685 | list_tools 里 `dsh::team::AppendTeamToolDeclarations(&tools);`（+1 行注释） |

## 编译

```
# 两个 TU（NDK 交叉编译，与 build-android-x64/k-prompt-accuracy/build.ps1 同一套参数）
clang++ --target=x86_64-linux-android24 --sysroot=<ndk>/sysroot -O2 -std=c++20 \
  -Wall -Wextra -fPIC -I<repo>/include -I<repo>/src/team/include -I<repo>/src/tools/include \
  -c src/team/team_board.cc  => EXIT=0（无 warning）
  -c src/team/team_tools.cc  => EXIT=0（无 warning）

# 归档 + engine.cc（含全部 include 与接线）
llvm-ar rcs libdsh_team.a team_board.o team_tools.o  => EXIT=0，313120 B
clang++ ... -c src/core/engine.cc -o engine.o        => EXIT=0

# 符号闭环：engine.o 的未定义符号全部由 libdsh_team.a 提供
llvm-nm -u engine.o | grep team => 6 个 U（IsTeamTool / AppendTeamToolDeclarations /
  NowMs / TeamToolErrorCode / TeamTools::Run / TeamTools 构造+析构）
llvm-nm --defined-only -C libdsh_team.a => 上列 6 个全部 T（另含 TeamProjectionOf /
  ApplyTeamEventToFold 供未来的 events.cc 投影接线用）

# 探针（MSVC，只编需要的 TU）
src\team\probe\build_probe.bat  => EXIT=0
team_probe.exe                  => EXIT=0，44/44 PASS
```

## 与原版逐项对应

见报告正文的对照表。
