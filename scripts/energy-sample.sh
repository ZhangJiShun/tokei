#!/usr/bin/env bash
# 采样正在运行的 Tokei 的 CPU 和「能耗影响」（活动监视器「能耗」页的同一个数），每秒一次，结束时给平均值。
# 不需要管理员密码（用的是 top，不是 powermetrics）。
#
# 用法：
#   scripts/energy-sample.sh [秒数=60] [标签]
#   scripts/energy-sample.sh 60 "潮汐·面板打开"
# 结果同时追加到 ~/Library/Logs/tokei-energy-samples.csv（时间, 标签, 秒数, 平均CPU%, 平均能耗影响, 峰值能耗影响, 能耗影响中位数）。
set -euo pipefail

SECONDS_TO_SAMPLE="${1:-60}"
LABEL="${2:-未命名}"
PID="$(pgrep -f '/Applications/Tokei.app/Contents/MacOS/Tokei' | head -1 || true)"
if [[ -z "$PID" ]]; then
  echo "没找到正在运行的 Tokei（/Applications/Tokei.app）" >&2
  exit 1
fi

# top 的第一组读数是启动瞬间的，不准，多采一组后丢掉。
RAW="$(top -l "$((SECONDS_TO_SAMPLE + 1))" -s 1 -stats pid,cpu,power -pid "$PID" | awk -v pid="$PID" '$1 == pid { print $2, $3 }' | tail -n +2)"

read -r AVG_CPU AVG_POWER MAX_POWER N <<<"$(awk '
  { cpu += $1; pw += $2; if ($2 > max) max = $2; n++ }
  END { if (n == 0) { print "0 0 0 0" } else { printf "%.1f %.1f %.1f %d\n", cpu / n, pw / n, max, n } }
' <<<"$RAW")"

# 中位数：面板开着时每 10 秒刷新一次数据，会冲出几秒很高的峰值，平均值被它拉偏；中位数更能代表动画本身的常驻开销。
MEDIAN_POWER="$(awk '{ print $2 }' <<<"$RAW" | sort -n | awk '{ v[NR] = $1 } END { if (NR == 0) print 0; else if (NR % 2) printf "%.1f\n", v[(NR + 1) / 2]; else printf "%.1f\n", (v[NR / 2] + v[NR / 2 + 1]) / 2 }')"

echo "[$LABEL] 采样 ${N} 秒：能耗影响 中位数 ${MEDIAN_POWER}、平均 ${AVG_POWER}、峰值 ${MAX_POWER}；平均 CPU ${AVG_CPU}%"

LOG="$HOME/Library/Logs/tokei-energy-samples.csv"
mkdir -p "$(dirname "$LOG")"
[[ -f "$LOG" ]] || echo "time,label,seconds,avg_cpu,avg_power,max_power,median_power" > "$LOG"
echo "$(date '+%Y-%m-%d %H:%M:%S'),$LABEL,$N,$AVG_CPU,$AVG_POWER,$MAX_POWER,$MEDIAN_POWER" >> "$LOG"
