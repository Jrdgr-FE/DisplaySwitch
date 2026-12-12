#!/usr/bin/env zsh
# On-demand, unprivileged, finite observation of the already running GUI.
set -euo pipefail
umask 077
cd "${0:A:h}/.."
interval=${1:-15}
windows=${2:-10}
if [[ "$interval" != <1-86400> || "$windows" != <1-86400> || $# -gt 2 ]]; then
    echo '用法  zsh Tests/measure-idle.zsh [每段秒数] [采样段数]' >&2
    exit 2
fi
config="$HOME/.config/display-switch"
cli="$HOME/.local/bin/display-switch"
pid=$(cat "$config/gui.lock")
[[ "$pid" == <1-> && "$(/bin/ps -p "$pid" -o uid= | tr -d ' ')" == "$(id -u)" ]] || {
    echo '没有找到当前用户的常驻实例。' >&2
    exit 1
}
mkdir -p runtime
out=$(mktemp -d "$PWD/runtime/idle-XXXXXXXX")
echo "结果目录  $out"
trap 'rm -f "$out/power-sample"' EXIT
clang -O2 -Wall -Wextra -Werror Tests/power-sample.c -o "$out/power-sample"
"$cli" power --json >"$out/start.json"
sleep 3
"$out/power-sample" "$pid" "$interval" "$windows" | tee "$out/usage.csv"
[[ "$(cat "$config/gui.lock")" == "$pid" ]] || { echo '常驻实例已更换，请丢弃本组结果。' >&2; exit 1; }
"$cli" power --json >"$out/end.json"
python3 - "$out" <<'PY'
from pathlib import Path
import csv, json, sys
folder = Path(sys.argv[1])
start, end = (json.loads((folder / name).read_text()) for name in ('start.json', 'end.json'))
with (folder / 'usage.csv').open() as f:
    rows = list(csv.DictReader(f))
def total(k):
    return sum(float(r[k]) for r in rows)
seconds = total('seconds')
print(f"实测 {seconds:.1f} 秒，进程 CPU {total('cpu_ms'):.2f} ms，中断唤醒 {total('interrupt_wakeups'):.0f} 次，"
      f"进程能耗计数 {total('energy_nj') / 1e6:.3f} mJ，逻辑写入 {total('logical_writes'):.0f} 字节")
print(f"计数快照间隔 {end['seconds'] - start['seconds']} 秒，"
      f"定时器触发 {end['timerFires'] - start['timerFires']} 次，合并 {end['combinedTicks'] - start['combinedTicks']} 次")
PY
