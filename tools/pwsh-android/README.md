# tools/pwsh-android —— 自己构建 Android 版 PowerShell 7 并预置进 App

SPDX-License-Identifier: Apache-2.0

不用 Termux、不用 proot、不依赖外部 Linux 环境：.NET SDK 直接为 Android 的
bionic libc 交叉发布，产物跟着 APK 走，运行时由内核放进自己的进程里。

## 1. 为什么用 linux-bionic-* RID

Android 的 C 库是 bionic，不是 glibc。普通 `linux-x64` / `linux-arm64` 的产物
DT_NEEDED 里是 `libc.so.6` / `libm.so.6` / `libstdc++.so.6`，Android 上一个都
没有，加载第一秒就崩。

`linux-bionic-x64` / `linux-bionic-arm64` 是 .NET 官方为 Android 准备的 RID：
它把 CoreCLR、hostfxr、hostpolicy 与 System.*.Native 全都按 bionic 编，
DT_NEEDED 只有 `libc.so` / `libm.so` / `libdl.so` / `liblog.so` / `libz.so`
（这几个 Android 都有）。实测 `dotnet publish -r linux-bionic-x64` 出来的
`libcoreclr.so` 在模拟器上能正常加载并起 runspace。

**这不是「理论上可行」——是实测跑通的**：

```
runspace-ok
[version] 7.4.6
[sum] 5
[os] Unix 36.0.0.0
[pipe] hello-pipe
ALL-OK
```

## 2. 为什么需要那 4 个额外原生库

`dotnet publish` 出来的东西**不够**，缺一个就崩。四个库的作用：

| 库 | 缺了会怎样 | 从哪来 |
|---|---|---|
| `libssl.so` / `libcrypto.so`（必须 **OpenSSL 3**，且 `.so.3` 与无版本名副本都要有） | SIGABRT：`Cannot get required symbol a2d_ASN1_OBJECT from libssl` | Termux `openssl` 包 |
| `libpsl-native.so` | `DllNotFoundException: libpsl-native`，抛在 `PSSysLogProvider` 的静态构造里，**所有**命令都失败 | Termux `libpsl-native` 包 |
| `libc++_shared.so` | 上面那份 Termux `libpsl-native` 的 DT_NEEDED | Termux `libc++` 包 |

细节说明：

* **为什么不能用系统 OpenSSL**：Android 的 `/system/lib64/libssl.so` 是
  BoringSSL，`nm -D` 里 `a2d_ASN1_OBJECT` 计数为 0（实测）。.NET 的
  `System.Security.Cryptography.Native.OpenSsl` 在静态构造里就要解析这个符号，
  直接 SIGABRT。
* **为什么 `.so.3` 和无版本名要同时存在**：.NET 的 CryptoNative 先用裸名
  `libssl.so` 去 dlopen；同时 `libssl.so.3` 的 DT_NEEDED 写的是
  `libcrypto.so.3`。两种名字缺一个，实测就崩。
* **为什么 .NET 自带的 `libpsl-native.so` 不能直接用**：官方 bionic 产物里那个
  文件是给 **glibc** 编的（`llvm-readelf -d` 显示 NEEDED 是
  `libstdc++.so.6` / `libgcc_s.so.1` / `libc.so.6`），Android 上一个都没有。
  必须换 Termux 那份（NEEDED 只有 `libc++_shared.so` / `libdl.so` / `libc.so`）。
  这一条是本任务里最容易漏掉的（漏了以后症状是「runspace 打得开，但任何命令
  都报 TypeInitializationException」）。

`fetch-native-libs.ps1` 负责下载、解包、改名、放到 `build/pwsh-bionic-<arch>/`：

```
https://packages.termux.dev/apt/termux-main/pool/main/o/openssl/openssl_1:3.6.5_<arch>.deb
https://packages.termux.dev/apt/termux-main/pool/main/libp/libpsl-native/libpsl-native_700.0.1_<arch>.deb
https://packages.termux.dev/apt/termux-main/pool/main/libc/libc++/libc++_30_<arch>.deb
```

`<arch>` 是 Termux 的写法：`x86_64` / `aarch64`（不是 .NET 的 x64 / arm64）。

## 3. 解包踩坑（Windows）

deb 是 ar 归档，里面是 `data.tar.xz`。本机 Windows 自带 `tar.exe` 认 ar，
也能读 xz，所以不需要 7-Zip 或 ar 工具：

```
tar -xf openssl_..._x86_64.deb            # -> data.tar.xz
tar -xJf data.tar.xz <单个成员路径>        # 只取需要的那个
```

**必须挑成员，不要整包解**：整包解会解出 `libssl.so` 这种无扩展名的文件，
Windows 上直接报 `Can't create ... Invalid argument`（实测）。

## 4. 产物裁剪：105.95 MB -> 58.24 MB -> zip 27.56 MB

publish 原始产物里有一大坨运行不需要的东西：

| 删掉 | 为什么 |
|---|---|
| `*.a` | mono 组件的静态归档，`libmonosgen-2.0.a` 一个就 41 MB；运行时只 dlopen `.so` |
| `*.pdb` | 托管调试符号 |
| `*.xml` | IntelliSense 文档 |
| `*.json.map` | 源映射 |
| `ref/` | 编译期引用程序集（元数据占位，运行时不能加载） |
| `runtimes/` 的 win 半边 | 与 Android 无关 |

**但是 `runtimes/unix/lib/net8.0/Modules/` 必须先搬走再删 `runtimes/`**：
publish 把 PowerShell 自带模块的**清单**（`.psd1`）放在那里，而模块程序集
（`Microsoft.PowerShell.Commands.*.dll`）在根目录。清单必须落在
`<dir>/Modules/<模块名>/<模块名>.psd1`（`$PSHOME/Modules` 是默认搜索根）
才会被自动加载。

> 这个坑实测过一次：把 `runtimes/` 整个删掉后，runspace 能开、`2+3` 能算，
> 但 `Get-ChildItem` / `Set-Location` / `Write-Error` 全部
> "not recognized as a name of a cmdlet" —— 一条内置命令都没有。
> 现在 `build.ps1` 的 2c 段会把 4 个 `.psd1` 搬到 `Modules/` 并断言数量 >= 4。

实测数字（本机 .NET SDK 10.0.401）：

| 阶段 | x64 | arm64 |
|---|---|---|
| publish 原始 | 432 文件 / 111.66 MB | 432 文件 / 113.82 MB |
| 裁剪 + Modules 恢复 | 246 文件 / 58.30 MB | 246 文件 / 58.36 MB |
| 合并 4 类原生库 | 251 文件 / 71.91 MB | 251 文件 / 71.16 MB |
| **zip（deflate）** | **27.56 MB** | **28.27 MB** |

两个 zip 都进 APK 时按 ABI 只打一个：APK 增量约 **28 MB**
（48.16 MB -> 约 76 MB，仍在用户硬线 100 MB 内）。

## 5. 数据通路：文件邮箱（为什么不走 fd / 管道）

托管宿主跑在 `hostfxr` 里，`Console.Out` 拿到的未必是我们在 fork 前设好的那根
管道：缓冲时机不可控（子进程 `_exit` 可能丢尾部输出），而且 .NET 自己的
诊断信息会和脚本输出混流。所以数据通路一律是**文件**式的。

### 5.1 单发模式（人肉调试 / 老工具链）

    _pwsh_host --script-file <x.ps1> --out-file <x.json> [--cwd <dir>]
      -> x.json: {"exitCode":N,"timedOut":false,"stdout":"...","stderr":"...","error":""}
    _pwsh_host --command '<脚本正文>'      # 只打 stdout/stderr

脚本也走文件（不走 argv）：PowerShell 正文里有引号、换行、反斜杠、非 ASCII，
走 argv 要过两层转义，走文件只有一次 UTF-8 编码，也不受 ARG_MAX 限制。

### 5.2 常驻服务模式（内核实际走的那条）

    _pwsh_host --serve --run-dir <目录>

子进程**只开一次 runspace**（`InitialSessionState.CreateDefault2()` +
`RunspaceFactory.CreateRunspace` + `Open()`），然后轮询文件邮箱：

| 文件 | 内容 |
|---|---|
| `<run-dir>/ready` | 子进程 runspace 就绪标志（内核等它出现才发第一条请求） |
| `<run-dir>/req.json` | `{"id":"1","script":"...","cwd":"..."}` |
| `<run-dir>/resp.json` | `{"id":"1","exitCode":0,"stdout":"...","stderr":"...","timedOut":false,"error":""}` |
| `{"id":"N","script":null,"shutdown":true}` | 让子进程退出 |

约定：

* **轮询 10-20 ms**，不用 `FileSystemWatcher`：Android 上 inotify 有限额、
  跨进程的场景不稳，轮询在这个时间尺度上完全够用（热路径实测 94-720 ms，
  见第 10 节）。
* 双方写文件都是**先写 `.tmp` 再 `rename`**，读方永远看不到写了一半的文件。
* `id` 单调递增（内核跨子进程重启也不回退）：迟到的旧响应按 id 丢掉，
  不会被错当成新命令的结果。
* 内核侧每个 `PwshHosted` 实例有自己的邮箱子目录
  `<pwsh>/.run/<pid>-<序号>-<随机>`。**为什么必须分实例**：同一进程里
  可能有多个实例（Engine 一个、工具/探针各一个）而它们共用同一个 pwsh
  安装目录，共用一个 `req.json` 会让两个常驻宿主抢同一条命令
  （实测：同一条命令被执行两遍、有 30 s 才回来的那次、还有一次报
  "cannot write response"）。
* `--serve` 里**不要调 `runspace.Close()`**：实测在已经跑过命令之后
  关闭 runspace，.NET 会走到 `CryptoInitializer/SslInitializer` 的静态构造，
  然后 `SIGABRT: Cannot get required symbol a2d_ASN1_OBJECT from libssl`。
  进程本来就要 exit，不关它是安全的（退出码仍是 0）。

### 5.3 语义变化：runspace 常驻 ⇒ 状态跨命令保留

这是 v1（每条命令一个进程）**没有**的行为，写在这里是让用户/模型知道该期待什么：

* 变量：`$x = 1` 之后下一条命令里 `$x` 仍然是 1；
* 函数/别名：`function f {...}` 之后下一条命令能直接调 `f`；
* 当前位置：`Set-Location /data` 之后下一条命令仍在 `/data`
  （每次请求的 `cwd` 非空时会再 `Set-Location` 一次，空则沿用上一次）；
* 模块：`Import-Module` 只付一次加载成本。

要清掉就用 PowerShell 自己的办法：

    Remove-Variable x
    Remove-Item function:f
    # 想彻底回到干净状态：内核侧下一次 Run 会复用同一个 runspace，
    # 所以只能 Remove-*；重启 App（或空闲 10 分钟被回收）才会换新 runspace。

**为什么选保留而不是隔离**：隔离（每条命令换一个 runspace）等于把 CoreCLR
的 runspace 初始化成本重新付一遍，正是这次要消灭的开销；而 PowerShell 用户
对「同一个 `pwsh` 里连续敲命令共享状态」本来就有预期。真正需要隔离的
场景（跑不可信脚本）在手机上不存在——命令本来就是用户自己让模型跑的。

## 6. 为什么走 hostfxr 而不是 apphost

Android targetSdk 36 的 `untrusted_app` 域**禁止**对 App 私有目录里的 ELF 做
`execve`：

```
avc: denied { execute_no_trans } for pid=... path=/data/user/0/<pkg>/dsh/pwsh/_pwsh_host
```

而 APK 的 `nativeLibraryDir`（`/data/app/.../lib/x86_64/`）虽然能 exec，但那是
安装时固化的，运行时写不进新文件。试过的第三条路 `/system/bin/linker64 <abs path>`
能跑起来，但 apphost 会按 `/proc/self/exe`（= `linker64`）去找自己的 dll，报

```
The application to execute does not exist: '/apex/com.android.runtime/bin/xxx.dll'
```

所以唯一可行的是：**内核 fork 一个子进程，子进程 dlopen(libhostfxr.so)，
调 hostfxr_main_startupinfo 并在参数里给显式 assembly 路径**。
这样既不 execve，也不依赖 `argv[0]` / `/proc/self/exe`。

实测的 hosting 尝试：

| 路线 | 结果 |
|---|---|
| 进程内 hosting（父进程直接 dlopen + hostfxr） | 第一次成功；**第二次**返回 `Hosting components are already initialized. Re-initialization to execute an app is not allowed.` —— 无法复用 |
| fork + 子进程 dlopen + hostfxr，**每条命令一个子进程**（v1） | 勾功能正确、可超时、可回收；**叉** 冷启动全在每条命令里重来，`2+3` 14-21 s |
| fork + 子进程 dlopen + hostfxr，**子进程常驻、一次 runspace 收请求**（v2，当前） | 勾热路径 94-720 ms（第 10 节）；勾 超时/崩溃后自动重起 |

v2 之所以可行，是因为 hostfxr 的限制是「**一个进程只能初始化一次 hosting**」，
而 v2 的 hosting 仍然只发生一次（第一次 Run 时 fork 出来的那个长期存活的子
进程里）；它内部反复执行脚本不受这条限制。

超时仍然靠 SIGKILL **整个常驻子进程**（PowerShell 的同步 `Invoke` 没法从
外面打断），下一次 Run 自动重新 fork + 重新 hosting —— 数量上每次超时各付一次。

## 7. 原生库怎么让托管层找得到（关键）

托管层是用 **DllImport 裸名** dlopen 这些库的（`libpsl-native` / `libssl.so` /
`libcrypto.so`），裸名查找走 ld.so 的搜索路径，而 App 私有目录不在那里面，
Android 也不让改 `LD_LIBRARY_PATH`（untrusted_app 的 namespace 限制）。

所以顺序必须是：**父进程先用绝对路径 + RTLD_GLOBAL 载入这 6 个名字**
（`libc++_shared.so`、`libpsl-native.so`、`libcrypto.so.3`、`libcrypto.so`、
`libssl.so.3`、`libssl.so`），fork 出来的子进程继承同一份映射表，
托管层的裸名 dlopen 就会按 SONAME 命中已载入的映射。

依赖顺序有讲究：`libpsl-native` 的 DT_NEEDED 是 `libc++_shared.so`；
`libssl` 的 DT_NEEDED 是 `libcrypto.so.3`。先载被依赖者。

> 这条也踩过：一开始只在 adb shell 里用 `LD_LIBRARY_PATH` 验证（能跑），
> 进了内核（App 域，没有 LD_LIBRARY_PATH）就变成
> `PSSysLogProvider` 的 `TypeInitializationException`。修法是内核自己预载。
> 详见 `dsh-core-cpp/src/tools/pwsh_hosted.cc` 的 `PreloadNativeLibs`。

## 7.5 常驻进程的生命周期（空闲回收 / 超时 / 崩溃）

内核侧（`dsh-core-cpp/src/tools/pwsh_hosted.cc`）对常驻子进程有三条处置规则，
都写死在常数里（不做成设置项：它们属于「实现细节」，不是用户可调的体验开关）：

| 情况 | 处置 | 代价 |
|---|---|---|
| 距上一次命令超过 **10 分钟**（`kIdleReclaimMs`） | 发 shutdown 请求，2-3 s 内不退就 SIGKILL | 下一条命令重新冷启动（14-23 s，模拟器） |
| 某条命令超过 `timeout_ms` | SIGKILL 整个子进程 | 同上；本条命令返回 `timedOut=true`、exitCode=-1 |
| 子进程自己崩了 / 被外部 kill -9 | 下一次 `Run` 用 `waitpid(WNOHANG)` 认出死亡并重新 fork | 同上 |
| `PwshHosted` 析构（Engine 停止） | 同「空闲回收」 | 无 |

两条实现细节值得记一下：

* **判活只能靠 `waitpid(WNOHANG)`，不能靠 `kill(pid, 0)`**：pid 被回收后内核会把
  同一个号发给别的进程，`kill(pid,0)` 于是「活着」但其实是别人。
* **一次请求最多尝试两次**：`kill -9` 与「父进程判活」之间有一个极窄的窗口
  （刚确认活着、请求写进邮箱、子进程这时才死）。这不是使用者的错，所以
  自动重启后重试一次；两次都失败才报错。极端情况下命令可能被执行两遍
  （第一次跑到一半宿主崩了），对「跑 shell 命令」这个场景可以接受。

## 8. 用法

```
# 两个架构各 publish 一次 + 裁剪 + 合并原生库 + 打 zip
pwsh -File tools/pwsh-android/build.ps1

# 顺便把两个 zip 复制到 dsh-flutter/assets/pwsh/（打 APK 时用）
pwsh -File tools/pwsh-android/build.ps1 -Stage

# 只取原生库（build.ps1 会自己调它，一般不用单独跑）
pwsh -File tools/pwsh-android/fetch-native-libs.ps1
```

产物：

```
build/pwsh-bionic-x64.zip       27.56 MB   （251 文件解压后 71.91 MB）
build/pwsh-bionic-arm64.zip     28.27 MB   （251 文件解压后 71.16 MB）
build/pwsh-bionic-x64/          解压后的目录（模拟器验证直接 push 它）
build/publish-linux-bionic-x64/ 未裁剪的 publish 原始产物（诊断用）
```

## 9. 验证（本机实测记录，emulator-5554 / x86_64）

部署到模拟器并直接跑托管宿主（adb shell 域允许 exec，App 域不允许，
所以这条只是验证「产物本身没问题」）：

```
adb push build/pwsh-bionic-x64/. /data/local/tmp/pwsh_test/
adb shell "cd /data/local/tmp/pwsh_test && chmod 755 _pwsh_host && \
           HOME=/data/local/tmp/pwsh_test LD_LIBRARY_PATH=/data/local/tmp/pwsh_test \
           ./_pwsh_host --command '2+3; $PSVersionTable.PSVersion.ToString()'"
-> 5
-> 7.4.6
```

常驻模式（v2）可以这样手工验证（不需要内核）：

```
adb shell "mkdir -p /data/local/tmp/pwsh_test/.run && \
           cd /data/local/tmp/pwsh_test && chmod 755 _pwsh_host && \
           HOME=/data/local/tmp/pwsh_test LD_LIBRARY_PATH=/data/local/tmp/pwsh_test \
           ./_pwsh_host --serve --run-dir /data/local/tmp/pwsh_test/.run &"
sleep 15   # 等它写 .run/ready（冷启动 14-21 s）
adb shell "echo '{\"id\":1,\"script\":\"2+3\"}' > /data/local/tmp/pwsh_test/.run/req.json"
adb shell cat /data/local/tmp/pwsh_test/.run/resp.json
-> {"id":1,"exitCode":0,"timedOut":false,"stdout":"5\n","stderr":"","error":""}
```

三条早期探针（源码都在本目录）：

| 探针 | 验证什么 | 结果 |
|---|---|---|
| `probe-hostfxr.cc` | 父进程 dlopen hostfxr 调两次 | 勾加载、勾符号；**叉**第二次调用（Hosting 已初始化） |
| `probe-fork.cc` | fork 子进程 + hostfxr，连跑两条命令 + 超时 | 勾 两条命令都出结果；勾 无限循环 2.0 s 被杀 |
| `probe-exec-vs-fork.cc` | exec 与 fork+hostfxr 的耗时对照 | 见第 10 节 |

内核侧的端到端探针是 `dsh-core-cpp/tools/pwsh_hosted_probe.cc`（五段断言）；
构建入口是 `dsh-core-cpp/tools/build_bridge_probe.ps1` 的第七段。
v2 扩展后它覆盖：冷/热 5 次计时、内置命令、跨命令保留的函数、未知命令、
超时后恢复、kill -9 后恢复、Shutdown 后再起。**最新一次实机运行 failures: 0**。
## 10. 性能（模拟器实测，别当真机数字）

### 10.1 v1（每条命令一个子进程）

| 场景 | 耗时 |
|---|---|
| exec apphost 跑 `2+3`（热） | 0.39-1.5 s |
| exec apphost 跑 `$PSVersionTable` | 0.95-2.0 s |
| fork + dlopen + hostfxr 跑 `2+3` | **14-21 s**（模拟器负载 3-6 时） |

差距的主因不是 fork，也不是 dlopen（实测 dlopen 6 个库 + hostfxr 总共
< 50 ms），而是 **CoreCLR 在 fork 出来的子进程里冷启动**。

### 10.2 v2（常驻子进程 + 文件邮箱），同一台模拟器实测 5 轮

| 场景 | 耗时 |
|---|---|
| 冷启动：第一次 Run（含 fork + CoreCLR + runspace 就绪，等 ready 文件） | 14448-23105 ms（5 轮） |
| 热路径 `2+3` 第 1 次（同一个常驻进程） | 276-884 ms |
| 热路径 `2+3` 第 2-5 次 | **94-720 ms**（多轮实测；最好一轮 max=313 / avg=177，最差一轮 max=720 / avg=391） |
| `Get-ChildItem /data/local/tmp | Measure-Object` | 与热路径同档（同一次响应里返回） |
| 超时杀进程（`timeout_ms=1500`） | 墙钟 1627 ms 返回（立即 SIGKILL，不等优雅宽限期），`timed_out=true`，pid 归 -1 |
| 超时后下一条命令（重新 fork + 等就绪） | 13139-15828 ms |
| `kill -9` 常驻进程后下一条命令（自动重启） | 13307-15764 ms |
| `Shutdown()` 之后再下一条命令 | 冷启动量级（重新 fork） |

（上面的冷启动/恢复耗时是模拟器上的数字：模拟器 4 核、负载 3-6，波动很大；
真机上 CoreCLR 冷启动会明显更快。）

结论：**热路径从 14-21 s 降到 94-720 ms**（同一台模拟器、同一份产物），
冷启动开支付在「第一次命令」或「超时/崩溃重启」上。这就是把 fork + CoreCLR
从每条命令挪到每个常驻进程的全部收益。

调试过程中的两个坑（都是 v2 引入、已修）：

1. **邮箱必须是每实例一个目录**：同一个进程里有多个 `PwshHosted`（Engine 一个、
   工具/探针各一个）时，共用 `<pwsh>/.run` 会让两个常驻进程抢同一个 `req.json`，
   实测表现为「同一条命令被执行两遍」「有一次 30 s 才回来」「另一次报
   cannot write response」。改成 `<pwsh>/.run/<pid>-<n>-<salt>` 后消失。
2. **`--serve` 里别调 `runspace.Close()`**：已经跑过命令之后关闭 runspace，
   .NET 的 `CryptoInitializer/SslInitializer` 静态构造会 `SIGABRT`（
   Cannot get required symbol a2d_ASN1_OBJECT from libssl）。进程本来就要 exit，
   不关它即可。这条只影响「优雅 shutdown」的观感，不影响功能。
## 11. 打进 APK（本任务只写代码，没有真的 build apk）

1. `build.ps1 -Stage` 把两个 zip 放到 `dsh-flutter/assets/pwsh/`；
2. `dsh-flutter/pubspec.yaml` 的 `assets:` 里已加 `- assets/pwsh/`；
3. `dsh-flutter/lib/dsh/pwsh_install.dart` 首启按 ABI 选一个 zip 解到
   `<home>/pwsh`（`<home>` = `DshPaths.appSupportDir()` = `filesDir/../dsh`），
   写 `<home>/pwsh.installed` 版本标记，避免每次启动都重解 70 MB；
4. 内核的 `PwshHosted` 固定探测 `<home>/pwsh`，两边路径靠这个约定对齐。

单测：`flutter test test/dsh/pwsh_install_test.dart`（5 个用例，全过）。
