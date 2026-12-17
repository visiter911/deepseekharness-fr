# Python 3.14 基础包（Android）

## 来源与许可证

- 上游：python.org 官方 Android 包（CPython 3.14.11）
  - <https://www.python.org/ftp/python/3.14.11/python-3.14.11-aarch64-linux-android.tar.gz>（22,998,098 B）
  - <https://www.python.org/ftp/python/3.14.11/python-3.14.11-x86_64-linux-android.tar.gz>（23,199,683 B）
- 许可证：**PSF License Agreement**（PSF-2.0），全文随包附带于 `lib/python3.14/LICENSE.txt`（未删）。
  CPython 的 LICENSE 是 PSF 许可的权威副本；再分发时保留该文件即可满足归属要求。
- 二进制中包含的第三方组件（OpenSSL、SQLite、zlib、bzip2、liblzma、libffi、ncurses 等）
  的许可声明与 CPython LICENSE 中「History and License」一节一致；上游 Android 包未额外附带
  各库的 LICENSE 文本，本项目按其原有形式再分发，不做二次修改。
- 本仓库**不引入 pip、venv、任何第三方 wheel**，也不使用 Termux 运行时。

## 为什么需要 launcher

官方 Android 包面向「App 内嵌 libpython」：只有 `libpython3.14.so` + 标准库，**没有 python3 可执行**。
`tools/python-android/launcher/python3.c` 是 5 KB 的 launcher（`Py_BytesMain` 直通 argv），
编译后放进 `bin/python3`，Python 按 argv[0] 推出 `sys.prefix`（实测正确）。
运行期只需 `LD_LIBRARY_PATH=<prefix>/lib`（由 App 侧 wrapper 设置）。

## 安装（App 侧）

`lib/dsh/python_install.dart`（首启/指纹变化时解压）、`main.dart`（启动时调用，失败只记日志）、
`pwsh_hosted.cc`（把 `<home>/bin` 前置进 PATH）。`<home>/bin` 下的 `python3` / `python` 是
`#!/system/bin/sh` wrapper（`LD_LIBRARY_PATH=<home>/python/lib` + `exec` 绝对路径），
所以 zip 里的 `bin/python3` 不需要可执行位；放在稳定目录也不会被 pwsh 重装覆盖。

## 裁剪

脚本：`tools/python-android/trim_and_pack.py`（可复跑）。详情见脚本头注释。

| 项 | 处理 |
| --- | --- |
| `test/`、`tests/`、`_ctypes_test` | 删（约 32 MB，最大头） |
| `idlelib/`、`tkinter/`、`turtledemo/`、`__phello__` | 删 |
| `ensurepip/`、`venv/`、`site-packages/` | 删（不带 pip） |
| `pydoc_data/` | 删（CLI 用不到） |
| `include/`、`lib/pkgconfig`、`config-*`、OpenSSL `engines-3`/`ossl-modules` | 删 |
| `lib-dynload/*.so`、`libpython3.14.so`、`libssl/libcrypto/libsqlite3` | **保留**（ssl/sqlite3/ctypes/zlib 靠它们） |

## 产物（3.14.11）

| ABI | zip | 字节 | sha256 |
| --- | --- | --- | --- |
| x86_64 | `python-3.14.11-x64.zip` | 12,756,157 | `0f63946c3b7af3853caa1cba63096ed44b3f6abddf30e8e76f36a4fe7d7c9179` |
| arm64  | `python-3.14.11-arm64.zip` | 12,364,986 | `cd1bd3dd532741fdb1076edf9abe0cd27576f4deeba6a3338f44c84897b7787d` |

两者的未压缩体积约 37 MB / 37 MB；**APK 体积增量≈对应 ABI 的 zip 大小**（APK 内资产本身压缩，
约 12.8 MB（x64）/ 12.4 MB（arm64）），若用 ABI split，单个 APK 只带一个。
原始完整包（未裁剪）是 22.9/23.2 MB 的 tar.gz，裁剪后 zip 比它小约 10 MB。

## 复跑

```sh
# 1) 下载并解包官方包（解包后得到 prefix/）
curl -LO https://www.python.org/ftp/python/3.14.11/python-3.14.11-x86_64-linux-android.tar.gz
tar -xzf python-3.14.11-x86_64-linux-android.tar.gz
# 2) 编 launcher（NDK）
$NDK/bin/clang --target=x86_64-linux-android24 --sysroot=$NDK/sysroot -O2 -fPIE -pie \
  -I prefix/include/python3.14 launcher/python3.c -L prefix/lib -lpython3.14 \
  -Wl,--allow-shlib-undefined -o python3-x64
# 3) 裁剪并打包
python trim_and_pack.py --prefix prefix --abi x64 --launcher python3-x64 \
  --out ../../dsh-flutter/assets/python/python-3.14.11-x64.zip
# 4) 设备验收
adb shell "cd /data/local/tmp/py314; LD_LIBRARY_PATH=$PWD/lib ./bin/python3 tests/python-basic-check.py"
```

## 实测（emulator-5554，x86_64，2026-12-18）

`python3 --version` → `Python 3.14.11`；`tests/python-basic-check.py` 11 项全 PASS：
json / re / math / pathlib / ssl（OpenSSL 3.5.10）/ sqlite3 / ctypes / zlib / 写读文件（UTF-8）/ 无 pip。
