#!/system/bin/sh
# 纯 connect 阶段对照：只用系统工具做 TCP 建连，不涉及 TLS/HTTP。
# 与 dsh::Connect 走同一个目标/网络路径，用来判断「连接层」本身是否偶发失败。
# 用法: connect_control.sh <host> <port> <count>
H=${1:-amr-link.open-design.ai}
P=${2:-443}
N=${3:-100}
ok=0; fail=0
i=1
while [ $i -le $N ]; do
  if timeout 20 nc -z -w 20 $H $P 2>/dev/null; then
    ok=$((ok+1))
  else
    fail=$((fail+1))
    echo "  [nc $i] FAIL exit=$?"
  fi
  i=$((i+1))
done
echo "RESULT ok=$ok fail=$fail"
