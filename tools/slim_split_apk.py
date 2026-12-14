#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
# tools/slim_split_apk.py —— 从分 ABI 的 APK 里删掉不属于本 ABI 的 pwsh zip。
#
# 为什么需要这一步：pubspec 里的 `assets/pwsh/` 是目录级声明，Flutter 会把
# 目录下**所有**文件打进每一份 APK，不按 ABI 过滤。于是 arm64 包里也塞了
# x64 那份 27.56 MB，x86_64 包里也塞了 arm64 那份 28.27 MB —— 每个包白白多带
# 约 28 MB。Gradle 的 packaging.assets.excludes 是全局的（一排除就两个包都没了），
# 没法表达「只删不属于本 ABI 的那份」，所以放在打包后处理。
#
# 做法：按原 zip 的压缩方式逐条复制（stored 的 .so 保持 stored，不能被重压缩，
# 否则 extractNativeLibs=false 的设备直接加载失败），只跳过指定的条目。
# 之后由 build_apk.ps1 跑 zipalign + apksigner 重新签名。

import sys
import zipfile
from pathlib import Path


def slim(src: Path, dst: Path, drop: list[str]) -> tuple[int, int]:
    dropped = 0
    kept = 0
    with zipfile.ZipFile(src, 'r') as zin, zipfile.ZipFile(dst, 'w') as zout:
        for info in zin.infolist():
            if info.filename in drop:
                dropped += 1
                continue
            data = zin.read(info.filename)
            zout.writestr(info, data)
            kept += 1
    return kept, dropped


def main(argv: list[str]) -> int:
    if len(argv) < 4:
        print('用法: slim_split_apk.py <源.apk> <目标.apk> <要删的条目>...')
        return 2
    src = Path(argv[1])
    dst = Path(argv[2])
    drop = argv[3:]
    kept, dropped = slim(src, dst, drop)
    print(f'条目: 保留 {kept} / 删除 {dropped}')
    for name in drop:
        print(f'  删: {name}')
    return 0


if __name__ == '__main__':
    sys.exit(main(sys.argv))
