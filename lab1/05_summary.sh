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
hW=$(med WORKLOAD_SECONDS "$H"/run_*.txt); vW=$(med WORKLOAD_SECONDS "$V"/run_*.txt); cW=$(med WORKLOAD_SECONDS "$C"/run_*.txt)
h1=$(med PHASE1_SECONDS "$H"/run_*.txt);   v1=$(med PHASE1_SECONDS "$V"/run_*.txt);   c1=$(med PHASE1_SECONDS "$C"/run_*.txt)
h2=$(med PHASE2_SECONDS "$H"/run_*.txt);   v2=$(med PHASE2_SECONDS "$V"/run_*.txt);   c2=$(med PHASE2_SECONDS "$C"/run_*.txt)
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
Объём: Phase 1 = ${BIG_SIZE} bulk, Phase 2 = ${SMALL_SIZE} сообщениями по 1K. Медиана из ${RUNS} прогонов.

| Метрика | Baseline (Host, macOS) | ВМ (multipass) | Контейнер (Docker) |
|---|---|---|---|
| Время старта среды (sec) | 0 | cold boot ${vB} (launch с нуля: ${vL}) | ${cS} |
| Время выполнения Workload (sec) | ${hW} | ${vW} | ${cW} |
| Phase 1 bulk: время / Gbit/s | ${h1} / $(gbps "$BIG_SIZE" "$h1") | ${v1} / $(gbps "$BIG_SIZE" "$v1") | ${c1} / $(gbps "$BIG_SIZE" "$c1") |
| Phase 2 small: время / Gbit/s | ${h2} / $(gbps "$SMALL_SIZE" "$h2") | ${v2} / $(gbps "$SMALL_SIZE" "$v2") | ${c2} / $(gbps "$SMALL_SIZE" "$c2") |
| Overhead по времени (%) | 0% | $(pct "$vW" "$hW") | $(pct "$cW" "$hW") |
| Peak RSS нагрузки | $(rss_mac "$H/monitored_run.txt") | $(rss_linux "$V/monitored_run.txt") | $(rss_linux "$C/monitored_run.txt") |
| Цена среды по RAM (с хоста) | — | процесс гипервизора: ${qemu_rss:-n/a} | docker stats: ${dstats:-n/a} |
| Топ-3 syscalls по времени (без wait4 — ожидание bash) | ${hostdtr} | $(top3 "$V/strace_vm.txt") | $(top3 "$C/strace_container.txt") |
| Топ-3 syscalls по числу | ${hostdtr} | $(top3_calls "$V/strace_vm.txt") | $(top3_calls "$C/strace_container.txt") |
| PID процесса виден с Хоста? | Да | Нет (только процесс гипервизора) | Да (из ядра Linux Docker VM; из macOS — нет) |

Сырые значения:
- Host WORKLOAD: $(list WORKLOAD_SECONDS "$H"/run_*.txt)
- VM WORKLOAD: $(list WORKLOAD_SECONDS "$V"/run_*.txt) | boot: $(list BOOT_SECONDS "$V/boot_times.txt")
- Container WORKLOAD: $(list WORKLOAD_SECONDS "$C"/run_*.txt) | start: $(list START_SECONDS "$C/start_times.txt")
EOF
cat "$S"
echo; echo "→ $S"
