// SPDX-License-Identifier: Apache-2.0
// tools/python-android/launcher/python3.c —— CLI 入口（官方 Android 包只有 libpython，没有可执行文件）。
//
// 为什么要有它：python.org 的 Android 包只提供 libpython3.14.so + 标准库（给 App 内嵌用），
// 没有 python3 可执行；而我们要的是「pwsh / shell 里能像普通命令一样跑 python3」。
// 所以编译一个极小的 launcher：链接官方 libpython3.14.so，把参数原样传给 Py_Main。
//
// 运行期依赖由 wrapper 脚本负责：LD_LIBRARY_PATH=<prefix>/lib，Python 自己会按 argv[0]
// 推算出 sys.prefix（可执行文件在 <prefix>/bin 下时前缀就是 <prefix>）。
#include <Python.h>

int main(int argc, char** argv) {
  // Py_BytesMain 是 Py_Main 的宽字符无关版本，语义与 `python3` 命令行一致（argv 原样透传）。
  return Py_BytesMain(argc, argv);
}
