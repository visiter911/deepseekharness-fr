// SPDX-License-Identifier: Apache-2.0
// 模块构建时（CMake 把 src/tools/include 加进搜索路径）走标准写法；
// 单文件自检（只 -I 仓库根 include）时退回相对路径，保证本文件能独立编译。
#if defined(__has_include)
#if __has_include("dsh/tools/shell.h")
#include "dsh/tools/shell.h"
#else
#include "include/dsh/tools/shell.h"
#endif
#else
#include "dsh/tools/shell.h"
#endif

#include <chrono>
#include <cstddef>
#include <cstdint>
#include <string>
#include <string_view>
#include <vector>

#ifdef _WIN32
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>
#else
#include <fcntl.h>
#include <signal.h>
#include <sys/ioctl.h>
#include <sys/wait.h>
#include <unistd.h>

#include <cerrno>
#include <cstdlib>
#include <cstring>
#endif

namespace dsh {
namespace {

// 单流输出上限：与原版 maxOutputBytes(64 KiB) 不同，这里按任务约定取 1 MiB。
constexpr std::size_t kOutputCap = 1024u * 1024u;
// 与原版一致：缺省 timeoutMs = 120000，上限 maxTimeoutMs = 600000。
constexpr std::int64_t kDefaultTimeoutMs = 120000;
constexpr std::int64_t kMaxTimeoutMs = 600000;
// PTY 写入的总时限与退避间隔：写满缓冲而无人读时最多等这么久就返回 kTimeout。
constexpr std::int64_t kPtyWriteTimeoutMs = 5000;
constexpr int kPtyWriteBackoffMs = 2;

struct RunSpec {
  std::string command;
  std::string cwd;
  std::int64_t timeout_ms = kDefaultTimeoutMs;
};

bool IsBlank(std::string_view s) {
  return s.find_first_not_of(" \t\r\n") == std::string_view::npos;
}

// args = {command, cwd?, timeout_ms?}。校验全部集中在这里，
// 两个平台的实现都不用再关心形状。
Status ParseRunArgs(const Json& args, RunSpec* spec) {
  if (!args.is_object()) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "pwsh: args must be an object, got non-object");
  }
  const Json* command = args.find("command");
  if (command == nullptr || !command->is_string()) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "pwsh: missing \"command\" (expected a non-empty string)");
  }
  spec->command = command->as_string();
  if (IsBlank(spec->command)) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "pwsh: \"command\" must not be blank");
  }

  const Json* cwd = args.find("cwd");
  if (cwd != nullptr && !cwd->is_null()) {
    if (!cwd->is_string()) {
      return Status::Error(ErrorCode::kArgumentsInvalid, "pwsh: \"cwd\" must be a string");
    }
    spec->cwd = cwd->as_string();
  }

  const Json* timeout = args.find("timeout_ms");
  if (timeout != nullptr && !timeout->is_null()) {
    if (!timeout->is_number()) {
      return Status::Error(ErrorCode::kArgumentsInvalid, "pwsh: \"timeout_ms\" must be a positive number");
    }
    const double raw = timeout->as_double(0);
    if (!(raw > 0)) {  // 写成 !(raw > 0) 才拦得住 NaN
      return Status::Error(ErrorCode::kArgumentsInvalid, "pwsh: \"timeout_ms\" must be a positive number");
    }
    // 超过上限按上限截断，与原版 clampTimeout 的语义一致。
    const std::int64_t ms = raw >= static_cast<double>(kMaxTimeoutMs)
                                ? kMaxTimeoutMs
                                : static_cast<std::int64_t>(raw);
    spec->timeout_ms = ms < 1 ? 1 : ms;
  }
  return Status();
}

}  // namespace

#ifdef _WIN32
namespace {

// 钉住输出编码；PowerShell 7 本来就是 UTF-8，5.1 才需要。
constexpr std::string_view kEncodingPreamble =
    "[Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false); "
    "$OutputEncoding = [System.Text.UTF8Encoding]::new($false); ";

constexpr DWORD kPollIntervalMs = 8;
// 主进程退出后，仍有孙子进程握着管道写端时最多再等这么久，然后强制收尾；
// 否则一个漏掉的孤儿进程会让工具永久挂住。
constexpr DWORD kDrainGraceMs = 500;

std::int64_t NowMs() {
  return std::chrono::duration_cast<std::chrono::milliseconds>(
             std::chrono::steady_clock::now().time_since_epoch())
      .count();
}

// 句柄的 RAII 包装：失败分支很多，手写 CloseHandle 极易漏。
struct ScopedHandle {
  HANDLE h = nullptr;

  ScopedHandle() = default;
  explicit ScopedHandle(HANDLE value) : h(value) {}
  ~ScopedHandle() { Close(); }

  ScopedHandle(const ScopedHandle&) = delete;
  ScopedHandle& operator=(const ScopedHandle&) = delete;

  HANDLE get() const { return h; }
  bool valid() const { return h != nullptr; }

  void Close() {
    if (h != nullptr) {
      CloseHandle(h);
      h = nullptr;
    }
  }

  /// 接管一个新句柄（放弃旧的），替代被删除的拷贝赋值。
  void Reset(HANDLE value) {
    Close();
    h = value;
  }
};

std::wstring Utf8ToWide(std::string_view text) {
  if (text.empty()) return std::wstring();
  const int needed = MultiByteToWideChar(CP_UTF8, 0, text.data(),
                                         static_cast<int>(text.size()), nullptr, 0);
  if (needed <= 0) return std::wstring();
  std::wstring out(static_cast<std::size_t>(needed), L'\0');
  MultiByteToWideChar(CP_UTF8, 0, text.data(), static_cast<int>(text.size()), out.data(), needed);
  return out;
}

std::wstring EnvValue(const wchar_t* name, const std::wstring& fallback) {
  const DWORD needed = GetEnvironmentVariableW(name, nullptr, 0);
  if (needed == 0) return fallback;
  std::wstring value(static_cast<std::size_t>(needed), L'\0');
  const DWORD got = GetEnvironmentVariableW(name, value.data(), needed);
  if (got == 0 || got >= needed) return fallback;
  value.resize(static_cast<std::size_t>(got));
  return value;
}

bool IsExistingFile(const std::wstring& path) {
  const DWORD attrs = GetFileAttributesW(path.c_str());
  return attrs != INVALID_FILE_ATTRIBUTES && (attrs & FILE_ATTRIBUTE_DIRECTORY) == 0;
}

// 探测顺序照原版：PowerShell 7 安装目录 -> PATH 各目录 -> Windows PowerShell 5.1，
// 都没有时退回裸 pwsh.exe 交给 PATH 解析。
std::wstring ResolvePwshPath() {
  static const std::wstring kCache = [] {
    const std::wstring program_files = EnvValue(L"ProgramFiles", L"C:\\Program Files");
    const std::wstring system_root = EnvValue(L"SystemRoot", L"C:\\Windows");

    const std::wstring installed = program_files + L"\\PowerShell\\7\\pwsh.exe";
    if (IsExistingFile(installed)) return installed;

    const std::wstring path = EnvValue(L"PATH", L"");
    std::size_t start = 0;
    while (start <= path.size()) {
      std::size_t end = path.find(L';', start);
      if (end == std::wstring::npos) end = path.size();
      std::wstring entry = path.substr(start, end - start);
      // setx 出来的 PATH 项常带引号，先剥掉。
      while (!entry.empty() && (entry.front() == L'"' || entry.front() == L' ')) entry.erase(0, 1);
      while (!entry.empty() && (entry.back() == L'"' || entry.back() == L' ')) entry.pop_back();
      if (!entry.empty()) {
        const std::wstring candidate = entry + L"\\pwsh.exe";
        if (IsExistingFile(candidate)) return candidate;
      }
      start = end + 1;
    }

    const std::wstring legacy = system_root + L"\\System32\\WindowsPowerShell\\v1.0\\powershell.exe";
    if (IsExistingFile(legacy)) return legacy;
    return std::wstring(L"pwsh.exe");
  }();
  return kCache;
}

// Windows 命令行参数转义（CRT 规则）：反斜杠只在双引号前倍增，
// 双引号本身加反斜杠。pwsh 用同一套规则解析自己的 -Command 实参。
std::wstring QuoteWindowsArg(const std::wstring& arg) {
  const bool need_quote = arg.empty() || arg.find_first_of(L" \t\n\v\"") != std::wstring::npos;
  if (!need_quote) return arg;

  std::wstring out;
  out.push_back(L'"');
  std::size_t backslashes = 0;
  for (const wchar_t c : arg) {
    if (c == L'\\') {
      ++backslashes;
      continue;
    }
    if (c == L'"') {
      out.append(backslashes * 2 + 1, L'\\');
      out.push_back(L'"');
      backslashes = 0;
      continue;
    }
    out.append(backslashes, L'\\');
    backslashes = 0;
    out.push_back(c);
  }
  out.append(backslashes * 2, L'\\');
  out.push_back(L'"');
  return out;
}

// 单根管道的接收端。超过上限时丢最旧的一段、只保留末尾 1 MiB，
// 与原版「截断保留 tail」一致，并把丢弃量在正文前注明。
struct PipeSink {
  std::string bytes;
  std::size_t dropped = 0;

  void Append(const char* data, std::size_t len) {
    if (len >= kOutputCap) {
      dropped += bytes.size() + (len - kOutputCap);
      bytes.assign(data + (len - kOutputCap), kOutputCap);
      return;
    }
    bytes.append(data, len);
    if (bytes.size() > kOutputCap) {
      const std::size_t excess = bytes.size() - kOutputCap;
      dropped += excess;
      bytes.erase(0, excess);
    }
  }

  // 截断说明也算进 1 MiB 上限，保证调用方拿到的字符串长度不超过 kOutputCap；
  // 说明里的字节数必须和真正保留的长度一致，所以两轮定稿：
  // 第一轮按最坏位数算预留，第二轮用真实保留字节数重写说明。
  std::string Finish() const {
    if (dropped == 0) return bytes;
    std::string note = BuildNote(dropped, bytes.size());
    std::size_t keep = bytes.size();
    if (note.size() + keep > kOutputCap) {
      keep = kOutputCap > note.size() ? kOutputCap - note.size() : 0;
      note = BuildNote(dropped, keep);
      if (note.size() + keep > kOutputCap) {
        keep = kOutputCap > note.size() ? kOutputCap - note.size() : 0;
      }
    }
    return note + bytes.substr(bytes.size() - keep);
  }

  static std::string BuildNote(std::size_t dropped_bytes, std::size_t kept_bytes) {
    return "[shell: output truncated, dropped first " + std::to_string(dropped_bytes) +
           " bytes; showing the last " + std::to_string(kept_bytes) + " bytes]\n";
  }
};

// 非阻塞地取走一根管道里当前可读的全部字节。
// 这里是本工具最容易死锁的地方：管道缓冲只有几十 KiB，如果直接对
// stdout 做阻塞 ReadFile，子进程一旦往 stderr 写满缓冲区就会卡死，
// 而父进程永远等不到 stdout 的 EOF。所以两根管道都用 PeekNamedPipe
// 轮询 + 只读「当前可读字节数」，任何时刻都不阻塞。
// @returns false 表示管道已关闭/出错（到达 EOF）。
bool DrainPipe(HANDLE pipe, PipeSink* sink) {
  for (;;) {
    DWORD available = 0;
    if (PeekNamedPipe(pipe, nullptr, 0, nullptr, &available, nullptr) == FALSE) return false;
    if (available == 0) return true;

    char buffer[8192];
    const DWORD want = available < static_cast<DWORD>(sizeof(buffer))
                           ? available
                           : static_cast<DWORD>(sizeof(buffer));
    DWORD read = 0;
    if (ReadFile(pipe, buffer, want, &read, nullptr) == FALSE) return false;
    if (read == 0) return true;
    sink->Append(buffer, static_cast<std::size_t>(read));
  }
}

std::string LastErrorText(DWORD code) {
  return " (Windows error " + std::to_string(code) + ")";
}

}  // namespace

ShellResult ShellTool::Run(const Json& args) {
  ShellResult result;
  RunSpec spec;
  result.status = ParseRunArgs(args, &spec);
  if (!result.status.ok()) return result;

  // ---- 创建管道：stdout / stderr 各一根，绝不混流 ----
  SECURITY_ATTRIBUTES sa{};
  sa.nLength = sizeof(sa);
  sa.bInheritHandle = TRUE;
  sa.lpSecurityDescriptor = nullptr;

  ScopedHandle out_read;
  ScopedHandle out_write;
  ScopedHandle err_read;
  ScopedHandle err_write;

  HANDLE out_r = nullptr;
  HANDLE out_w = nullptr;
  HANDLE err_r = nullptr;
  HANDLE err_w = nullptr;
  if (CreatePipe(&out_r, &out_w, &sa, 0) == FALSE) {
    result.status = Status::Error(ErrorCode::kIo, "pwsh: CreatePipe(stdout) failed" + LastErrorText(GetLastError()));
    return result;
  }
  out_read.Reset(out_r);
  out_write.Reset(out_w);
  if (CreatePipe(&err_r, &err_w, &sa, 0) == FALSE) {
    result.status = Status::Error(ErrorCode::kIo, "pwsh: CreatePipe(stderr) failed" + LastErrorText(GetLastError()));
    return result;
  }
  err_read.Reset(err_r);
  err_write.Reset(err_w);

  // 父进程持有的读端不能被子进程继承，否则子进程自己握着读端，EOF 永远不来。
  SetHandleInformation(out_read.get(), HANDLE_FLAG_INHERIT, 0);
  SetHandleInformation(err_read.get(), HANDLE_FLAG_INHERIT, 0);

  // stdin 接 NUL：命令若读取标准输入会立刻得到 EOF，不会把工具挂住。
  ScopedHandle nul_input(CreateFileW(L"NUL", GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_WRITE,
                                     &sa, OPEN_EXISTING, 0, nullptr));
  if (!nul_input.valid()) {
    result.status = Status::Error(ErrorCode::kIo, "pwsh: open NUL for stdin failed" + LastErrorText(GetLastError()));
    return result;
  }

  // ---- Job Object：超时时整棵进程树一起杀 ----
  // 故意不设 JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE：正常结束只有主进程该结束，
  // 命令自己拉起的后台进程（Start-Process 之类）不该被工具顺手杀掉。
  // 只有超时才显式 TerminateJobObject 整树清理。
  ScopedHandle job(CreateJobObjectW(nullptr, nullptr));
  bool has_job = job.valid();

  // ---- 命令行：pwsh -NoLogo -NoProfile -NonInteractive -Command <command> ----
  const std::wstring pwsh = ResolvePwshPath();
  // 与原版一致：先在同一行的 preamble 里把控制台/管道输出钉到 UTF-8。
  // 末位兜底的 Windows PowerShell 5.1 默认写 OEM 代码页（本机是 936），
  // 不钉的话中文输出到这里就是乱码；用 \"; \" 同行拼接，PowerShell 报错的
  // 行号才不会整体偏移。
  const std::wstring command =
      Utf8ToWide(std::string(kEncodingPreamble) + spec.command);
  std::wstring cmdline = QuoteWindowsArg(pwsh) +
                         L" -NoLogo -NoProfile -NonInteractive -Command " +
                         QuoteWindowsArg(command);

  std::vector<wchar_t> cmdline_buf(cmdline.begin(), cmdline.end());
  cmdline_buf.push_back(L'\0');

  std::wstring wide_cwd = Utf8ToWide(spec.cwd);
  const wchar_t* cwd_ptr = wide_cwd.empty() ? nullptr : wide_cwd.c_str();

  STARTUPINFOEXW startup{};
  startup.StartupInfo.dwFlags = STARTF_USESTDHANDLES;
  startup.StartupInfo.hStdOutput = out_write.get();
  startup.StartupInfo.hStdError = err_write.get();
  startup.StartupInfo.hStdInput = nul_input.get();

  // 只把这三根管道句柄交给子进程（PROC_THREAD_ATTRIBUTE_HANDLE_LIST），
  // 免得把本进程其它可继承句柄泄漏出去。属性列表建不起来时退回
  // bInheritHandles=TRUE 的普通路径，功能不受影响。
  std::vector<std::uint8_t> attr_storage;
  bool attr_ready = false;
  SIZE_T attr_size = 0;
  InitializeProcThreadAttributeList(nullptr, 1, 0, &attr_size);  // 预期失败，只为拿所需大小
  if (attr_size > 0) {
    attr_storage.resize(attr_size);
    auto* attr_list = reinterpret_cast<LPPROC_THREAD_ATTRIBUTE_LIST>(attr_storage.data());
    if (InitializeProcThreadAttributeList(attr_list, 1, 0, &attr_size) != FALSE) {
      HANDLE inherit_handles[3] = {out_write.get(), err_write.get(), nul_input.get()};
      attr_ready = UpdateProcThreadAttribute(attr_list, 0, PROC_THREAD_ATTRIBUTE_HANDLE_LIST,
                                             inherit_handles, sizeof(inherit_handles),
                                             nullptr, nullptr) != FALSE;
      if (!attr_ready) {
        DeleteProcThreadAttributeList(attr_list);
      } else {
        startup.lpAttributeList = attr_list;
      }
    }
  }

  if (attr_ready) {
    startup.StartupInfo.cb = static_cast<DWORD>(sizeof(STARTUPINFOEXW));
  } else {
    startup.StartupInfo.cb = static_cast<DWORD>(sizeof(STARTUPINFO));
  }

  PROCESS_INFORMATION pi{};
  const wchar_t* app_name = pwsh.find(L'\\') == std::wstring::npos ? nullptr : pwsh.c_str();
  // CREATE_SUSPENDED：先塞进 Job 再放行，避免子进程在 AssignProcessToJobObject
  // 之前就派出孙子进程而逃出 Job。
  DWORD flags = CREATE_SUSPENDED | (attr_ready ? EXTENDED_STARTUPINFO_PRESENT : 0);
  const BOOL created = CreateProcessW(app_name, cmdline_buf.data(), nullptr, nullptr, TRUE, flags,
                                      nullptr, cwd_ptr, &startup.StartupInfo, &pi);
  const DWORD create_error = GetLastError();
  if (attr_ready) {
    DeleteProcThreadAttributeList(reinterpret_cast<LPPROC_THREAD_ATTRIBUTE_LIST>(attr_storage.data()));
  }
  if (created == FALSE) {
    result.status = Status::Error(ErrorCode::kIo, "pwsh: CreateProcessW failed" + LastErrorText(create_error));
    return result;
  }

  ScopedHandle process;
  process.Reset(pi.hProcess);
  ScopedHandle thread;
  thread.Reset(pi.hThread);

  // 子进程已经拿到写端，父进程必须立刻关掉自己那份，否则永不 EOF。
  out_write.Close();
  err_write.Close();
  nul_input.Close();

  if (has_job) {
    if (AssignProcessToJobObject(job.get(), process.get()) == FALSE) {
      // 已被别的 Job 以不允许嵌套的方式接管时只能退化成单进程杀，
      // 但命令仍然可以跑完，所以不当作致命错误。
      has_job = false;
    }
  }
  if (ResumeThread(thread.get()) == static_cast<DWORD>(-1)) {
    result.status = Status::Error(ErrorCode::kIo, "pwsh: ResumeThread failed" + LastErrorText(GetLastError()));
    if (has_job) {
      TerminateJobObject(job.get(), 1);
    } else {
      TerminateProcess(process.get(), 1);
    }
    return result;
  }
  thread.Close();

  // ---- 边等边抽管道 ----
  const std::int64_t deadline = NowMs() + spec.timeout_ms;
  PipeSink out_sink;
  PipeSink err_sink;
  bool out_open = true;
  bool err_open = true;
  bool exited = false;
  std::int64_t exited_at = 0;
  DWORD exit_code = 0;
  bool timed_out = false;

  for (;;) {
    if (out_open) out_open = DrainPipe(out_read.get(), &out_sink);
    if (err_open) err_open = DrainPipe(err_read.get(), &err_sink);

    if (!exited && WaitForSingleObject(process.get(), 0) == WAIT_OBJECT_0) {
      exited = true;
      exited_at = NowMs();
      GetExitCodeProcess(process.get(), &exit_code);
    }
    if (exited && !out_open && !err_open) break;
    // 主进程退了但没放管道（典型是孙子进程还在跑）：宽限后收尾，
    // 不能无限等，否则工具永远返回不了。
    if (exited && NowMs() - exited_at >= static_cast<std::int64_t>(kDrainGraceMs)) break;
    if (!exited && NowMs() >= deadline) {
      timed_out = true;
      break;
    }
    Sleep(kPollIntervalMs);
  }

  if (timed_out) {
    if (has_job) {
      TerminateJobObject(job.get(), 1);
    } else {
      TerminateProcess(process.get(), 1);
    }
    WaitForSingleObject(process.get(), 2000);
    GetExitCodeProcess(process.get(), &exit_code);
  }

  // 关掉 Job 句柄即可（无 KILL_ON_JOB_CLOSE，不会连带杀进程）。
  if (has_job) job.Close();

  // 收尾扫尾：把打完的字节读干净（最多再等一个宽限期）。
  const std::int64_t final_deadline = NowMs() + static_cast<std::int64_t>(kDrainGraceMs);
  while ((out_open || err_open) && NowMs() < final_deadline) {
    if (out_open) out_open = DrainPipe(out_read.get(), &out_sink);
    if (err_open) err_open = DrainPipe(err_read.get(), &err_sink);
    if (!out_open && !err_open) break;
    Sleep(kPollIntervalMs);
  }

  result.exit_code = timed_out ? -1 : static_cast<int>(exit_code);
  result.timed_out = timed_out;
  result.stdout_text = out_sink.Finish();
  result.stderr_text = err_sink.Finish();
  if (timed_out) {
    // 超时说明追加在 stderr 尾部，但仍受 1 MiB 上限约束：不够位置就从头部让。
    std::string note = "\n[shell: timed out after " + std::to_string(spec.timeout_ms) +
                       " ms; process tree terminated]";
    if (note.size() > kOutputCap) note.resize(kOutputCap);
    const std::size_t room = result.stderr_text.size() + note.size() > kOutputCap
                                 ? kOutputCap - note.size()
                                 : result.stderr_text.size();
    result.stderr_text =
        result.stderr_text.substr(result.stderr_text.size() - room) + note;
  }
  return result;
}

#else  // !_WIN32 (POSIX: Android / Linux / macOS)

namespace {

/// 追加读到的字节，超过上限就截断并记账（与 Windows 版同一口径）。
void AppendCapped(std::string* out, const char* data, std::size_t n) {
  if (out->size() >= kOutputCap) return;
  const std::size_t room = kOutputCap - out->size();
  out->append(data, n < room ? n : room);
}

/// 1 MiB 截断的尾部提示（POSIX 侧）。
///
/// 这里不含数字以外的变量，长度固定；调用方按它的长度**预留**空间，
/// 保证「正文 + 提示」总长不超过 kOutputCap（1.9.21 审查中 #10 的第三项：
/// 旧代码先截到 kOutputCap 再追加提示，结果比上限多出提示本身）。
constexpr std::string_view kTruncationNote = "\n[output truncated at 1 MiB]";

/// 按上限收口（POSIX 侧）：**只有触顶才截断并追加提示**，短输出原样返回。
///
/// 判据是 `size() >= kOutputCap`：AppendCapped 恰好把正文截在 kOutputCap，
/// 所以不满 1 MiB 的输出一个字节都不改。43c791f 引入的旧写法无条件
/// `resize(kOutputCap - note_len)`，把一次 echo 的几行输出 resize 成 1 MiB
/// （多出来的部分是 NUL），stdout+stderr 合计 2 MiB，下一轮请求直接
/// CONTEXT_WINDOW_EXCEEDED（1.9.24 回归）。
/// @param text 已受 AppendCapped 约束的输出；触顶时被就地收口，否则原样不动。
void ApplyTruncationNote(std::string* text) {
  // 判据只看「长度 ≥ 一 MiB」：AppendCapped 恰好把正文截在下限，不满下限的短输出
  // 一个字节都不改（不补零、不加提示）；旧写法无条件 resize，把几行输出撑成 1 MiB。
  if (text->size() < kOutputCap) return;
  const std::size_t note_len = kTruncationNote.size();
  const std::size_t keep = kOutputCap > note_len ? kOutputCap - note_len : 0;
  if (text->size() > keep) text->resize(keep);  // 把尾部让给提示，不补任何字节
  text->append(kTruncationNote);
  if (text->size() > kOutputCap) text->resize(kOutputCap);  // 防御：极端 note 长度
}

/// 把子进程拖进它自己的进程组（父、子两边都要调一次，谁先谁赢）。
///
/// 为什么要独立进程组（1.9.21 审查中 #10 的第一项）：超时杀进程时若只发
/// kill(pid)，子进程派生的孙子（sh -c 的 "cmd &"、管道右侧）仍持有输出管道
/// 的写端，父进程读不到 EOF，收尾循环会一直等到超时。setpgid 之后可以用
/// kill(-pid) 一次杀整组。
/// @param pid 子进程 id。
void JoinProcessGroup(pid_t pid) {
  // 父进程与子进程都调：子进程可能先 exec（此时再 setpgid 会 EACCES），
  // 父进程这一路保证它一定被放进新组；重复调用成功或返回 EACCES 都正常。
  if (pid > 0) (void)setpgid(pid, pid);
}

/// 整组终止子进程并回收。
/// @param pid 子进程 id；它已被放进自己的进程组（组号 = pid）。
/// @param status 写出 waitpid 的 status。
void KillProcessGroup(pid_t pid, int* status) {
  // 先杀整组：sh -c 下派生的子进程都在同一组里，单独杀 pid 会留下孤儿。
  // 组杀成功后 pid 本身也死了；随后 waitpid 回收，避免僵尸。
  if (pid > 0) (void)kill(-pid, SIGKILL);
  // 兜底：若进程组还没建成（setpgid 在子进程里尚未生效），补一次单杀。
  if (pid > 0) (void)kill(pid, SIGKILL);
  if (status != nullptr) (void)waitpid(pid, status, 0);
}

}  // namespace

ShellResult ShellTool::Run(const Json& args) {
  ShellResult result;
  RunSpec spec;
  result.status = ParseRunArgs(args, &spec);
  if (!result.status.ok()) return result;

  // 用 /bin/sh -c 执行：Android 的 bionic 一定有 sh，不必假设 bash。
  int out_pipe[2] = {-1, -1};
  int err_pipe[2] = {-1, -1};
  if (pipe(out_pipe) != 0) {
    result.status = Status::Error(ErrorCode::kGatewayInternal, "pwsh: pipe() failed");
    return result;
  }
  if (pipe(err_pipe) != 0) {
    ::close(out_pipe[0]);
    ::close(out_pipe[1]);
    result.status = Status::Error(ErrorCode::kGatewayInternal, "pwsh: pipe() failed");
    return result;
  }

  const pid_t pid = fork();
  if (pid < 0) {
    ::close(out_pipe[0]);
    ::close(out_pipe[1]);
    ::close(err_pipe[0]);
    ::close(err_pipe[1]);
    result.status = Status::Error(ErrorCode::kGatewayInternal, "pwsh: fork() failed");
    return result;
  }
  if (pid == 0) {
    // 子进程：接管管道，切工作目录，exec。
    dup2(out_pipe[1], STDOUT_FILENO);
    dup2(err_pipe[1], STDERR_FILENO);
    ::close(out_pipe[0]);
    ::close(out_pipe[1]);
    ::close(err_pipe[0]);
    ::close(err_pipe[1]);
    if (!spec.cwd.empty()) {
      if (chdir(spec.cwd.c_str()) != 0) {
        const char* msg = "pwsh: cannot chdir to requested cwd\n";
        (void)!write(STDERR_FILENO, msg, std::strlen(msg));
        _exit(127);
      }
    }
    // 子进程先把自己放进新进程组（组号 = 自己的 pid），超时才能整组杀。
    (void)setpgid(0, 0);
    execl("/bin/sh", "sh", "-c", spec.command.c_str(), (char*)nullptr);
    const char* msg = "pwsh: cannot exec /bin/sh\n";
    (void)!write(STDERR_FILENO, msg, std::strlen(msg));
    _exit(127);
  }

  // 父进程：非阻塞读两条管道，直到子进程退出且管道读空。
  // 子进程可能比分这行更早 exec，那时它的 setpgid 已 EACCES；父进程这一路
  // 兜底把组建好（孩子尚未 exec 时会成功）。
  JoinProcessGroup(pid);
  ::close(out_pipe[1]);
  ::close(err_pipe[1]);
  fcntl(out_pipe[0], F_SETFL, O_NONBLOCK);
  fcntl(err_pipe[0], F_SETFL, O_NONBLOCK);

  const auto started = std::chrono::steady_clock::now();
  bool out_open = true;
  bool err_open = true;
  bool exited = false;
  int status = 0;
  char buf[8192];
  while (out_open || err_open || !exited) {
    if (out_open) {
      const ssize_t n = read(out_pipe[0], buf, sizeof(buf));
      if (n > 0) {
        AppendCapped(&result.stdout_text, buf, static_cast<std::size_t>(n));
      } else if (n == 0) {
        out_open = false;
      }
    }
    if (err_open) {
      const ssize_t n = read(err_pipe[0], buf, sizeof(buf));
      if (n > 0) {
        AppendCapped(&result.stderr_text, buf, static_cast<std::size_t>(n));
      } else if (n == 0) {
        err_open = false;
      }
    }
    if (!exited) {
      const pid_t waited = waitpid(pid, &status, WNOHANG);
      if (waited == pid) exited = true;
    }
    const auto elapsed = std::chrono::duration_cast<std::chrono::milliseconds>(
                              std::chrono::steady_clock::now() - started)
                              .count();
    if (!exited && elapsed > spec.timeout_ms) {
      // 超时：整棵进程组一起杀（子进程可能又派生了孙子，单独杀 pid 会让
      // 孙子继续持有管道写端，收尾读不到 EOF）。
      KillProcessGroup(pid, &status);
      exited = true;
      result.timed_out = true;
      break;
    }
    if (!out_open && !err_open && exited) break;
    usleep(5 * 1000);
  }

  // 收尾：把管道剩余内容读干净。
  for (int pass = 0; pass < 2; ++pass) {
    const int fd = pass == 0 ? out_pipe[0] : err_pipe[0];
    std::string* dst = pass == 0 ? &result.stdout_text : &result.stderr_text;
    while (true) {
      const ssize_t n = read(fd, buf, sizeof(buf));
      if (n <= 0) break;
      AppendCapped(dst, buf, static_cast<std::size_t>(n));
    }
  }
  ::close(out_pipe[0]);
  ::close(err_pipe[0]);

  if (result.timed_out) {
    result.exit_code = -1;
  } else if (WIFEXITED(status)) {
    result.exit_code = WEXITSTATUS(status);
  } else {
    result.exit_code = -1;
  }
  // 截断提示按剩余空间扣减，最终长度不超过 kOutputCap（见 ApplyTruncationNote）。
  ApplyTruncationNote(&result.stdout_text);
  ApplyTruncationNote(&result.stderr_text);
  return result;
}

// ---------------------------------------------------------------- 后台作业
//
// 设计取舍：后台作业不复制一份进程管理逻辑，而是复用 Run() 的 fork/管道写法，
// 区别只在于**不 waitpid**：父进程留住 pid 与读端 fd，由 PollBackground 增量读。
// 这样对话不再被长命令阻塞，job/kill 也能真的发信号。

struct ShellTool::BackgroundJob {
  pid_t pid = -1;
  int out_fd = -1;
  int err_fd = -1;
  bool running = true;
  int exit_code = -1;
  std::string stdout_text;
  std::string stderr_text;
};

Status ShellTool::StartBackground(const Json& args, std::string* out_id) {
  if (out_id == nullptr) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "out_id is null");
  }
  RunSpec spec;
  Status st = ParseRunArgs(args, &spec);
  if (!st.ok()) return st;

  int out_pipe[2] = {-1, -1};
  int err_pipe[2] = {-1, -1};
  if (pipe(out_pipe) != 0 || pipe(err_pipe) != 0) {
    if (out_pipe[0] >= 0) { ::close(out_pipe[0]); ::close(out_pipe[1]); }
    return Status::Error(ErrorCode::kGatewayInternal, "pwsh: pipe() failed");
  }
  const pid_t pid = fork();
  if (pid < 0) {
    ::close(out_pipe[0]); ::close(out_pipe[1]);
    ::close(err_pipe[0]); ::close(err_pipe[1]);
    return Status::Error(ErrorCode::kGatewayInternal, "pwsh: fork() failed");
  }
  if (pid == 0) {
    dup2(out_pipe[1], STDOUT_FILENO);
    dup2(err_pipe[1], STDERR_FILENO);
    ::close(out_pipe[0]); ::close(out_pipe[1]);
    ::close(err_pipe[0]); ::close(err_pipe[1]);
    (void)setpgid(0, 0);  // 后台作业同样独立成组，KillBackground 才能整组杀
    if (!spec.cwd.empty()) (void)chdir(spec.cwd.c_str());
    execl("/bin/sh", "sh", "-c", spec.command.c_str(), (char*)nullptr);
    _exit(127);
  }
  JoinProcessGroup(pid);  // 与 Run() 同一做法：父进程兜底建组
  ::close(out_pipe[1]);
  ::close(err_pipe[1]);
  fcntl(out_pipe[0], F_SETFL, O_NONBLOCK);
  fcntl(err_pipe[0], F_SETFL, O_NONBLOCK);

  auto job = std::make_shared<BackgroundJob>();
  job->pid = pid;
  job->out_fd = out_pipe[0];
  job->err_fd = err_pipe[0];
  const std::string id = "bg-" + std::to_string(static_cast<long long>(pid));
  {
    const std::lock_guard<std::mutex> lock(bg_mu_);
    bg_jobs_[id] = job;
  }
  *out_id = id;
  return Status();
}

Status ShellTool::PollBackground(const std::string& id, ShellResult* out,
                                 bool* running_out) {
  if (out == nullptr) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "out is null");
  }
  std::shared_ptr<BackgroundJob> job;
  {
    const std::lock_guard<std::mutex> lock(bg_mu_);
    const auto it = bg_jobs_.find(id);
    if (it == bg_jobs_.end()) {
      return Status::Error(ErrorCode::kNotFound, "no such background job: " + id);
    }
    job = it->second;
  }

  char buf[4096];
  bool drained = false;
  while (!drained) {
    drained = true;
    if (job->out_fd >= 0) {
      const ssize_t n = read(job->out_fd, buf, sizeof(buf));
      if (n > 0) {
        AppendCapped(&job->stdout_text, buf, static_cast<std::size_t>(n));
        drained = false;
      }
    }
    if (job->err_fd >= 0) {
      const ssize_t n = read(job->err_fd, buf, sizeof(buf));
      if (n > 0) {
        AppendCapped(&job->stderr_text, buf, static_cast<std::size_t>(n));
        drained = false;
      }
    }
  }

  if (job->running) {
    int status = 0;
    const pid_t waited = waitpid(job->pid, &status, WNOHANG);
    if (waited == job->pid) {
      job->running = false;
      job->exit_code = WIFEXITED(status) ? WEXITSTATUS(status) : -1;
      if (job->out_fd >= 0) { ::close(job->out_fd); job->out_fd = -1; }
      if (job->err_fd >= 0) { ::close(job->err_fd); job->err_fd = -1; }
    }
  }

  out->exit_code = job->exit_code;
  out->stdout_text = job->stdout_text;
  out->stderr_text = job->stderr_text;
  out->timed_out = false;
  if (running_out != nullptr) *running_out = job->running;
  return Status();
}

Status ShellTool::KillBackground(const std::string& id) {
  std::shared_ptr<BackgroundJob> job;
  {
    const std::lock_guard<std::mutex> lock(bg_mu_);
    const auto it = bg_jobs_.find(id);
    if (it == bg_jobs_.end()) {
      return Status::Error(ErrorCode::kNotFound, "no such background job: " + id);
    }
    job = it->second;
  }
  if (job->running && job->pid > 0) {
    // 整组终止：后台命令常以 "long-task" 形式派生孙子，单杀 pid 会留下孤儿
    // 继续占管道。KillProcessGroup 已包含 waitpid 回收。
    int status = 0;
    KillProcessGroup(job->pid, &status);
    job->running = false;
    job->exit_code = -1;
  }
  return Status();
}

std::size_t ShellTool::BackgroundCount() const {
  const std::lock_guard<std::mutex> lock(bg_mu_);
  std::size_t n = 0;
  for (const auto& kv : bg_jobs_) {
    if (kv.second->running) ++n;
  }
  return n;
}

// ---------------------------------------------------------------- 交互式 PTY
//
// 与后台作业的差别：这里起的是一个**持久的** /bin/sh，命令之间共享 cwd、
// 环境变量与 shell 状态；子进程看到的是 tty，所以 vim/top 这类全屏程序能跑。
//
// 实现要点：
//   * posix_openpt + grantpt + unlockpt + ptsname 拿到从设备；
//   * 父进程持有主设备 fd，读写都走它；
//   * TIOCSWINSZ 调整尺寸并发 SIGWINCH，否则全屏程序按 80x24 排版；
//   * 读是非阻塞的：同一次 poll 里把可读的全读出来，上层按帧轮询。

struct ShellTool::PtySession {
  int master_fd = -1;
  pid_t pid = -1;
  bool exited = false;
  int exit_code = -1;
  std::string pending;  ///< 已读但还没被上层取走的字节
};

Status ShellTool::OpenPty(const Json& args, std::string* out_id) {
  if (out_id == nullptr) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "out_id is null");
  }
  const std::string cwd = args.get_string("cwd");

  const int master = posix_openpt(O_RDWR | O_NOCTTY);
  if (master < 0) {
    return Status::Error(ErrorCode::kGatewayInternal, "pty: posix_openpt failed");
  }
  if (grantpt(master) != 0 || unlockpt(master) != 0) {
    ::close(master);
    return Status::Error(ErrorCode::kGatewayInternal, "pty: grantpt/unlockpt failed");
  }
  const char* slave_name = ptsname(master);
  if (slave_name == nullptr) {
    ::close(master);
    return Status::Error(ErrorCode::kGatewayInternal, "pty: ptsname failed");
  }

  const pid_t pid = fork();
  if (pid < 0) {
    ::close(master);
    return Status::Error(ErrorCode::kGatewayInternal, "pty: fork failed");
  }
  if (pid == 0) {
    // 子进程：变成会话首进程，把从设备设成控制终端。
    setsid();
    const int slave = ::open(slave_name, O_RDWR);
    if (slave < 0) _exit(127);
    ioctl(slave, TIOCSCTTY, 0);
    dup2(slave, STDIN_FILENO);
    dup2(slave, STDOUT_FILENO);
    dup2(slave, STDERR_FILENO);
    if (slave > STDERR_FILENO) ::close(slave);
    if (!cwd.empty()) (void)chdir(cwd.c_str());
    setenv("TERM", "xterm-256color", 1);
    execl("/bin/sh", "sh", "-i", (char*)nullptr);
    _exit(127);
  }

  fcntl(master, F_SETFL, O_NONBLOCK);

  auto session = std::make_shared<PtySession>();
  session->master_fd = master;
  session->pid = pid;
  std::string id;
  {
    const std::lock_guard<std::mutex> lock(pty_mu_);
    id = "pty-" + std::to_string(++pty_seq_);
    pty_sessions_[id] = session;
  }
  *out_id = id;
  return Status();
}

Status ShellTool::WritePty(const std::string& id, const std::string& data) {
  std::shared_ptr<PtySession> session;
  {
    const std::lock_guard<std::mutex> lock(pty_mu_);
    const auto it = pty_sessions_.find(id);
    if (it == pty_sessions_.end()) {
      return Status::Error(ErrorCode::kNotFound, "no such pty: " + id);
    }
    session = it->second;
  }
  if (session->master_fd < 0) {
    return Status::Error(ErrorCode::kNotFound, "pty already closed");
  }
  // 写满缓冲且没人读时，主设备会一直 EAGAIN。旧实现无上限地 usleep 自旋，
  // 调用线程（持有会话引用）会永久卡住（1.9.21 审查中 #10 的第二项）。
  // 现在给一个总时限：到时返回 kTimeout，并让调用方知道已经写出多少字节。
  const auto deadline = std::chrono::steady_clock::now() +
                        std::chrono::milliseconds(kPtyWriteTimeoutMs);
  std::size_t written = 0;
  while (written < data.size()) {
    const ssize_t n = write(session->master_fd, data.data() + written,
                            data.size() - written);
    if (n > 0) {
      written += static_cast<std::size_t>(n);
      continue;
    }
    if (n < 0 && errno == EINTR) continue;
    if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
      if (std::chrono::steady_clock::now() >= deadline) {
        return Status::Error(ErrorCode::kIo,
                             "pty: write timed out after " +
                                 std::to_string(written) + " of " +
                                 std::to_string(data.size()) + " bytes written");
      }
      usleep(kPtyWriteBackoffMs * 1000);
      continue;
    }
    // 主设备被关掉（会话退出）时 write 报 EIO：按非致命失败返回。
    return Status::Error(ErrorCode::kIo, "pty: write failed");
  }
  return Status();
}

Status ShellTool::ReadPty(const std::string& id, std::string* out, bool* exited,
                          int* exit_code) {
  if (out == nullptr) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "out is null");
  }
  std::shared_ptr<PtySession> session;
  {
    const std::lock_guard<std::mutex> lock(pty_mu_);
    const auto it = pty_sessions_.find(id);
    if (it == pty_sessions_.end()) {
      return Status::Error(ErrorCode::kNotFound, "no such pty: " + id);
    }
    session = it->second;
  }

  out->clear();
  if (session->master_fd >= 0) {
    char buf[8192];
    while (true) {
      const ssize_t n = read(session->master_fd, buf, sizeof(buf));
      if (n > 0) {
        out->append(buf, static_cast<std::size_t>(n));
        continue;
      }
      if (n == 0) break;
      if (errno == EAGAIN || errno == EWOULDBLOCK) break;
      if (errno == EINTR) continue;
      break;
    }
  }
  if (!session->exited) {
    int status = 0;
    const pid_t waited = waitpid(session->pid, &status, WNOHANG);
    if (waited == session->pid) {
      session->exited = true;
      session->exit_code = WIFEXITED(status) ? WEXITSTATUS(status) : -1;
      if (session->master_fd >= 0) {
        ::close(session->master_fd);
        session->master_fd = -1;
      }
    }
  }
  if (exited != nullptr) *exited = session->exited;
  if (exit_code != nullptr) *exit_code = session->exit_code;
  return Status();
}

Status ShellTool::ResizePty(const std::string& id, int cols, int rows) {
  std::shared_ptr<PtySession> session;
  {
    const std::lock_guard<std::mutex> lock(pty_mu_);
    const auto it = pty_sessions_.find(id);
    if (it == pty_sessions_.end()) {
      return Status::Error(ErrorCode::kNotFound, "no such pty: " + id);
    }
    session = it->second;
  }
  if (session->master_fd < 0) return Status();
  struct winsize ws {};
  ws.ws_col = static_cast<unsigned short>(cols > 0 ? cols : 80);
  ws.ws_row = static_cast<unsigned short>(rows > 0 ? rows : 24);
  if (ioctl(session->master_fd, TIOCSWINSZ, &ws) != 0) {
    return Status::Error(ErrorCode::kIo, "pty: TIOCSWINSZ failed");
  }
  // 通知前台进程组尺寸变了（全屏程序靠它重排）。
  kill(session->pid, SIGWINCH);
  return Status();
}

Status ShellTool::ClosePty(const std::string& id) {
  std::shared_ptr<PtySession> session;
  {
    const std::lock_guard<std::mutex> lock(pty_mu_);
    const auto it = pty_sessions_.find(id);
    if (it == pty_sessions_.end()) {
      return Status::Error(ErrorCode::kNotFound, "no such pty: " + id);
    }
    session = it->second;
    pty_sessions_.erase(it);
  }
  if (session->pid > 0) {
    kill(session->pid, SIGHUP);
    kill(session->pid, SIGKILL);
    int status = 0;
    (void)waitpid(session->pid, &status, 0);
  }
  if (session->master_fd >= 0) ::close(session->master_fd);
  return Status();
}
#endif  // _WIN32

#ifdef _WIN32
// Windows 暂不支持后台作业：返回明确错误而不是静默失败。
struct ShellTool::BackgroundJob {};

Status ShellTool::StartBackground(const Json& args, std::string* out_id) {
  (void)args;
  (void)out_id;
  return Status::Error(ErrorCode::kUnsupported,
                       "pwsh: background jobs are not implemented on Windows yet");
}
Status ShellTool::PollBackground(const std::string& id, ShellResult* out,
                                 bool* running_out) {
  (void)id;
  (void)out;
  (void)running_out;
  return Status::Error(ErrorCode::kUnsupported,
                       "pwsh: background jobs are not implemented on Windows yet");
}
Status ShellTool::KillBackground(const std::string& id) {
  (void)id;
  return Status::Error(ErrorCode::kUnsupported,
                       "pwsh: background jobs are not implemented on Windows yet");
}
std::size_t ShellTool::BackgroundCount() const { return 0; }

#endif  // _WIN32

#ifdef _WIN32
struct ShellTool::PtySession {};
Status ShellTool::OpenPty(const Json&, std::string*) {
  return Status::Error(ErrorCode::kUnsupported, "pty: not implemented on Windows");
}
Status ShellTool::WritePty(const std::string&, const std::string&) {
  return Status::Error(ErrorCode::kUnsupported, "pty: not implemented on Windows");
}
Status ShellTool::ReadPty(const std::string&, std::string*, bool*, int*) {
  return Status::Error(ErrorCode::kUnsupported, "pty: not implemented on Windows");
}
Status ShellTool::ResizePty(const std::string&, int, int) {
  return Status::Error(ErrorCode::kUnsupported, "pty: not implemented on Windows");
}
Status ShellTool::ClosePty(const std::string&) {
  return Status::Error(ErrorCode::kUnsupported, "pty: not implemented on Windows");
}
#endif  // _WIN32

}  // namespace dsh