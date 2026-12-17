#!/system/bin/sh
# SPDX-License-Identifier: Apache-2.0
# tools/pwsh-android/host/tests/path-shim-check.sh
#
# 复跑验证：把宿主 InstallSystemPathShims 的**规则**在设备 shell 域里重放一遍。
# 为什么用 sh 重放而不是跑宿主：宿主需要 pwsh 运行时 + App 域（/data/data 只有 App 自己能读），
# 而 shim 逻辑本身是纯文件系统操作（File.Exists -> test -e、符号链接 -> ln -s、退路 -> sh wrapper），
# 所以用 shell 域测「同一条规则能否在 Android 上真正建出可执行的 shim」。
#
# 用法：adb push 到 /data/local/tmp 后 `sh path-shim-check.sh`；退出码 0 = 通过。
set -u
TARGET_DIR=${1:-/system/bin}
HOME_DIR=${2:-/data/local/tmp/dsh_shim_check}
CMDS="sh id date sleep uname cat grep sed awk find xargs head tail wc cp mv rm mkdir chmod ln stat du df ps kill pidof getprop logcat dumpsys pm am input screencap tar gzip base64 md5sum sha256sum curl wget"

mkdir -p "$HOME_DIR/bin" || exit 2
made=0
skipped=0
for n in $CMDS; do
  [ -e "$TARGET_DIR/$n" ] || continue
  [ -e "$HOME_DIR/bin/$n" ] && { skipped=$((skipped+1)); continue; }
  if ln -s "$TARGET_DIR/$n" "$HOME_DIR/bin/$n" 2>/dev/null; then
    made=$((made+1))
  else
    printf '#!/system/bin/sh\nexec %s/%s "$@"\n' "$TARGET_DIR" "$n" > "$HOME_DIR/bin/$n" || continue
    chmod 755 "$HOME_DIR/bin/$n" || continue
    made=$((made+1))
  fi
done

echo "shims total=$((made + skipped)) (new=$made, already present=$skipped)"
# 幂等：第二次跑 made=0、skipped=38 是正常；可用 shim 总数（已存在 + 新建）必须够。
total=$((made + skipped))
[ "$total" -ge 30 ] || { echo "FAIL: too few shims ($total)"; exit 1; }

# 关键外部命令必须能被 PATH 找到并真的执行（对应 PowerShell 侧 Get-Command -CommandType Application）。
PATH="$HOME_DIR/bin:$PATH"
export PATH
[ -n "$(command -v sh || true)" ] || { echo "FAIL: sh not on PATH"; exit 1; }
OK_OUT=$(sh -c 'echo OK' 2>&1) ; [ "$OK_OUT" = OK ] || { echo "FAIL: sh -c 'echo OK' -> $OK_OUT"; exit 1; }
ID_OUT=$(id 2>&1) ; [ -n "$ID_OUT" ] || { echo "FAIL: id produced nothing"; exit 1; }
DATE_OUT=$(date 2>&1) ; [ -n "$DATE_OUT" ] || { echo "FAIL: date produced nothing"; exit 1; }

echo "sh=$OK_OUT id=$(echo "$ID_OUT" | cut -d' ' -f1) date=ok -> PASS"
exit 0
