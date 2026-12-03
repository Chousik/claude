#!/usr/bin/env bash
# 05_summary.sh — собирает цифры из results/ в черновик сравнительной таблицы results/summary.md
set -uo pipefail
source "$(dirname "$0")/lib.sh"
S="$RESULTS/summary.md"

median() { sort -n | awk '{a[NR]=$1} END { if (NR==0) {print "n/a"; exit}
  if (NR%2) printf "%.3f", a[(NR+1)/2]; else printf "%.3f", (a[NR/2]+a[NR/2+1])/2 }'; }
vals() { # $1=key  $2..=files  → значения KEY=val по строкам
  key="$1"; shift; cat "$@" 2>/dev/null | sed -n "s/^${key}=//p"; }
med()  { k="$1"; shift; vals "$k" "$@" | median; }
list() { k="$1"; shift; vals "$k" "$@" | tr '\n' ' '; }
pct()  { awk -v e="$1" -v h="$2" 'BEGIN { if (e=="n/a"||h=="n/a"||h==0) print "n/a"; else printf "%+.1f%%", (e-h)/h*100 }'; }
gbps() { # Gbit/s = объём (K/M/G по 1024, как в iperf3) / медианное время фазы
  awk -v s="$1" -v t="$2" 'BEGIN { if (t=="n/a"||t==0) { print "n/a"; exit }
    u=toupper(substr(s,length(s))); n=substr(s,1,length(s)-1)+0
    m=(u=="K")?1024:(u=="M")?1048576:(u=="G")?1073741824:(u=="T")?1099511627776:1; if (m==1) n=s+0
    printf "%.2f", n*m*8/1e9/t }'; }
top3() { # топ-3 syscalls из strace -c (по % времени)
  [ -s "$1" ] || { echo "n/a"; return; }
  awk '/^-+ /{n++; next} n==1 && NF>=5 && $NF!="wait4" {printf "%s%s", (c++?", ":""), $NF; if (c==3) exit}' "$1"; }
top3_calls() { # топ-3 по числу вызовов
  [ -s "$1" ] || { echo "n/a"; return; }
  awk '/^-+ /{n++; next} n==1 && NF>=5 { print $4, $NF }' "$1" | sort -rn | head -3 | awk '{printf "%s%s(%s)", (NR>1?", ":""), $2, $1}'; }
rss_linux() { r=$(sed -n 's/.*Maximum resident set size (kbytes): //p' "$1" 2>/dev/null | awk '{printf "%.0f MB", $1/1024}';); echo "${r:-n/a}"; }
rss_mac()   { r=$(awk '/maximum resident set size/ {printf "%.0f MB", $1/1024/1024}' "$1" 2>/dev/null;); echo "${r:-n/a}"; }

H="$RESULTS/host"; V="$RESULTS/vm"; C="$RESULTS/container"
hB=$(med PHASE1_MBPS "$H"/run_*.txt); vB1=$(med PHASE1_MBPS "$V"/run_*.txt); cB=$(med PHASE1_MBPS "$C"/run_*.txt)
hS=$(med PHASE2_MBPS "$H"/run_*.txt); vS=$(med PHASE2_MBPS "$V"/run_*.txt); cS2=$(med PHASE2_MBPS "$C"/run_*.txt)
# Эквивалентное время передачи фиксированного объёма: 20 GiB bulk + 2 GiB small (c)
teq() { awk -v b="$1" -v s="$2" 'BEGIN { if (b=="n/a"||s=="n/a"||b==0||s==0) { print "n/a"; exit }
  printf "%.2f", 20*2^30*8/(b*1e6) + 2*2^30*8/(s*1e6) }'; }
hW=$(teq "$hB" "$hS"); vW=$(teq "$vB1" "$vS"); cW=$(teq "$cB" "$cS2")
g() { awk -v m="$1" 'BEGIN { if (m=="n/a") print "n/a"; else printf "%.2f", m/1000 }'; }
vB=$(med BOOT_SECONDS "$V/boot_times.txt"); cS=$(med START_SECONDS "$C/start_times.txt")
vL=$(vals LAUNCH_SECONDS "$V/launch_time.txt"); vL=${vL:-n/a}
hostdtr="n/a (macOS: нет strace, dtruss блокируется SIP)"
if grep -qE '^ *[a-z_0-9]+ +[0-9]+ *$' "$H/dtruss_host.txt" 2>/dev/null; then
  hostdtr=$(grep -E '^ *[a-z_0-9]+ +[0-9]+ *$' "$H/dtruss_host.txt" | sort -k2 -rn | head -3 | awk '{printf "%s%s(%s)", (NR>1?", ":""), $1, $2}')
fi
qemu_rss=$(awk 'tolower($0) ~ /qemu|hyperkit/ && $5 ~ /^[0-9]+$/ {printf "%.0f MB", $5/1024; exit}' "$V/host_view_of_vm.txt" 2>/dev/null)
dstats=$(awk 'NR==2 {print "CPU " $3 ", MEM " $4 " " $5 " " $6}' "$C/docker_stats.txt" 2>/dev/null)

cat > "$S" <<EOF
# Сводка измерений (сгенерировано 05_summary.sh, $(date '+%Y-%m-%d %H:%M'))

Вариант 3 — Network-bound (iperf3, TCP loopback), лимиты 1 vCPU / ${LIMIT_MEM_GB} GB RAM.
Нагрузка: iperf3 -t ${DURATION} c на фазу (Phase 1 — bulk, Phase 2 — сообщения по 1K). Медиана из ${RUNS} прогонов.
Время Workload = эквивалентное время передачи 20 GiB bulk + 2 GiB мелкими сообщениями при измеренной скорости.

| Метрика | Baseline (Host, macOS) | ВМ (multipass) | Контейнер (Docker) |
|---|---|---|---|
| Время старта среды (sec) | 0 | cold boot ${vB} (launch с нуля: ${vL}) | ${cS} |
| Время выполнения Workload (sec) | ${hW} | ${vW} | ${cW} |
| Phase 1 bulk, Gbit/s | $(g "$hB") | $(g "$vB1") ($(pct "$vB1" "$hB")) | $(g "$cB") ($(pct "$cB" "$hB")) |
| Phase 2 small 1K, Gbit/s | $(g "$hS") | $(g "$vS") ($(pct "$vS" "$hS")) | $(g "$cS2") ($(pct "$cS2" "$hS")) |
| Overhead по времени Workload (%) | 0% | $(pct "$vW" "$hW") | $(pct "$cW" "$hW") |
| Peak RSS нагрузки | $(rss_mac "$H/monitored_run.txt") | $(rss_linux "$V/monitored_run.txt") | $(rss_linux "$C/monitored_run.txt") |
| Цена среды по RAM (с хоста) | — | процесс гипервизора: ${qemu_rss:-n/a} | docker stats: ${dstats:-n/a} |
| Топ-3 syscalls по времени (без wait4 — ожидание bash) | ${hostdtr} | $(top3 "$V/strace_vm.txt") | $(top3 "$C/strace_container.txt") |
| Топ-3 syscalls по числу | ${hostdtr} | $(top3_calls "$V/strace_vm.txt") | $(top3_calls "$C/strace_container.txt") |
| PID процесса виден с Хоста? | Да | Нет (только процесс гипервизора) | Да (из ядра Linux Docker VM; из macOS — нет) |

Сырые значения:
- Host Mbit/s bulk: $(list PHASE1_MBPS "$H"/run_*.txt)| small: $(list PHASE2_MBPS "$H"/run_*.txt)
- VM Mbit/s bulk: $(list PHASE1_MBPS "$V"/run_*.txt)| small: $(list PHASE2_MBPS "$V"/run_*.txt) | boot: $(list BOOT_SECONDS "$V/boot_times.txt")
- Container Mbit/s bulk: $(list PHASE1_MBPS "$C"/run_*.txt)| small: $(list PHASE2_MBPS "$C"/run_*.txt) | start: $(list START_SECONDS "$C/start_times.txt")
EOF
cat "$S"
echo; echo "→ $S"
