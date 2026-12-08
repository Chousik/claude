#!/usr/bin/env bash
# 05_summary.sh — собирает цифры из $RESULTS (по умолчанию results2/) в сводную таблицу summary.md
set -uo pipefail
source "$(dirname "$0")/lib.sh"
S="$RESULTS/summary.md"
H="$RESULTS/host"; V="$RESULTS/vm"; C="$RESULTS/container"

median() { sort -n | awk '{a[NR]=$1} END { if (NR==0) {print "n/a"; exit}
  if (NR%2) printf "%.4f", a[(NR+1)/2]; else printf "%.4f", (a[NR/2]+a[NR/2+1])/2 }'; }
vals() { key="$1"; shift; cat "$@" 2>/dev/null | sed -n "s/^${key}=//p"; }
med()  { k="$1"; shift; vals "$k" "$@" | median; }
list() { k="$1"; shift; vals "$k" "$@" | tr '\n' ' '; }
pct()  { awk -v e="$1" -v h="$2" 'BEGIN { if (e=="n/a"||h=="n/a"||h==0) print "n/a"; else printf "%+.1f%%", (e-h)/h*100 }'; }
f2()   { awk -v x="$1" 'BEGIN { if (x=="n/a") print "n/a"; else printf "%.2f", x }'; }
g()    { awk -v m="$1" 'BEGIN { if (m=="n/a") print "n/a"; else printf "%.2f", m/1000 }'; }

# CPU-секунд на 1 Gbit переданных данных для каждого прогона.
#  host:        user+sys процессов нагрузки (из time)
#  vm/container: CPU-время процесса гипервизора на хосте минус его фон в простое
cpg_host() {
  for f in "$H"/run_*.txt; do
    awk '/^PHASE1_MBPS=/{split($0,a,"=");m1=a[2]} /^PHASE2_MBPS=/{split($0,a,"=");m2=a[2]}
         /^DURATION_SECONDS=/{split($0,a,"=");d=a[2]}
         /^TIME /{for(i=1;i<=NF;i++){split($i,a,"="); if(a[1]=="user")u=a[2]; if(a[1]=="sys")s=a[2]}}
         END { gb=(m1+m2)*d/1000; if (gb>0) printf "%.5f\n", (u+s)/gb }' "$f"
  done | median
}
cpg_hv() { # $1 = каталог среды
  idle=$(vals HV_IDLE_CPU_RATE "$1/hv_idle.txt"); idle=${idle:-0}
  for f in "$1"/run_*.txt; do
    awk -v idle="$idle" '/^PHASE1_MBPS=/{split($0,a,"=");m1=a[2]} /^PHASE2_MBPS=/{split($0,a,"=");m2=a[2]}
         /^DURATION_SECONDS=/{split($0,a,"=");d=a[2]} /^HV_CPU_SECONDS=/{split($0,a,"=");c=a[2]}
         /^HOST_WALL_SECONDS=/{split($0,a,"=");w=a[2]}
         END { gb=(m1+m2)*d/1000; if (gb>0 && c!="") printf "%.5f\n", (c-idle*w)/gb }' "$f"
  done | median
}

# Эквивалентное время передачи 20 GiB bulk + 2 GiB сообщениями по 1 KB (c)
teq() { awk -v b="$1" -v s="$2" 'BEGIN { if (b=="n/a"||s=="n/a"||b==0||s==0) { print "n/a"; exit }
  printf "%.2f", 20*2^30*8/(b*1e6) + 2*2^30*8/(s*1e6) }'; }

# Память: пиковый RSS нагрузки и память, которую занимает среда (MB)
rss_mac()   { awk '/maximum resident set size/ {printf "%.1f", $1/1048576}' "$1" 2>/dev/null; }
rss_linux() { sed -n 's/.*Maximum resident set size (kbytes): //p' "$1" 2>/dev/null | awk '{printf "%.1f", $1/1024}'; }
vm_used()   { awk '/MemTotal/{t=$2} /MemAvailable/{a=$2} END { if (t) printf "%.1f", (t-a)/1024 }' "$1" 2>/dev/null; }
ct_used()   { awk 'NR==2 { v=$4; n=v+0; u=v; gsub(/[0-9.]/,"",u)
                m=(u=="KiB"||u=="kB")?1/1024:(u=="GiB"||u=="GB")?1024:(u=="B")?1/1048576:1; printf "%.1f", n*m }' "$1" 2>/dev/null; }
ram_ovh()   { awk -v used="$1" -v rss="$2" -v lim="$((LIMIT_MEM_GB*1024))" 'BEGIN {
                if (used=="" || rss=="") { print "n/a"; exit }
                printf "+%.1f%% (%.0f MB)", (used-rss)/lim*100, used-rss }'; }

# Syscalls: топ-3 по числу вызовов + темп (вызовов в секунду трассировки)
top3_strace() { [ -s "$1" ] || { echo "n/a"; return; }
  awk '/^-+ /{n++; next} n==1 && NF>=5 { print $4, $NF }' "$1" | sort -rn | head -3 |
    awk -v d="$((STRACE_DURATION*2))" '{printf "%s%s (%d/с)", (NR>1?", ":""), $2, $1/d}'; }
top3_host() { [ -s "$1" ] || { echo "n/a (нет sudo для fs_usage)"; return; }
  head -3 "$1" | awk '{printf "%s%s (%s)", (NR>1?", ":""), $2, $1}'; }

hB=$(med PHASE1_MBPS "$H"/run_*.txt); vB=$(med PHASE1_MBPS "$V"/run_*.txt); cB=$(med PHASE1_MBPS "$C"/run_*.txt)
hS=$(med PHASE2_MBPS "$H"/run_*.txt); vS=$(med PHASE2_MBPS "$V"/run_*.txt); cS=$(med PHASE2_MBPS "$C"/run_*.txt)
hW=$(teq "$hB" "$hS"); vW=$(teq "$vB" "$vS"); cW=$(teq "$cB" "$cS")
hC=$(cpg_host); vC=$(cpg_hv "$V"); cC=$(cpg_hv "$C")
boot=$(med BOOT_SECONDS "$V/boot_times.txt"); start=$(med START_SECONDS "$C/start_times.txt")
launch=$(vals LAUNCH_SECONDS "$V/launch_time.txt"); launch=${launch:-n/a}
hR=$(rss_mac "$H/monitored_run.txt"); vR=$(rss_linux "$V/monitored_run.txt"); cR=$(rss_linux "$C/monitored_run.txt")
vU=$(vm_used "$V/meminfo.txt"); cU=$(ct_used "$C/docker_stats.txt")

cat > "$S" <<EOF
# Сводка измерений ($(date '+%Y-%m-%d %H:%M'))

Нагрузка: iperf3 -t ${DURATION} c на фазу (bulk и сообщения по 1 KB), прогрев + медиана из ${RUNS} прогонов.
Лимиты: ВМ 1 vCPU / ${LIMIT_MEM_GB} GB; контейнер --cpus=1 --cpuset-cpus (1 ядро) --memory=${LIMIT_MEM_GB}g.

| Метрика | Baseline (Host) | ВМ (multipass) | Контейнер (Docker) |
|---|---|---|---|
| Время старта среды (sec) | 0 | $(f2 "$boot") (cold boot; создание с нуля ${launch}) | $(f2 "$start") |
| Время выполнения Workload (sec) | ${hW} | ${vW} ($(pct "$vW" "$hW")) | ${cW} ($(pct "$cW" "$hW")) |
| Скорость bulk / small (Gbit/s) | $(g "$hB") / $(g "$hS") | $(g "$vB") / $(g "$vS") | $(g "$cB") / $(g "$cS") |
| CPU на 1 Gbit, мс (справочно, с хоста) | $(awk -v x="$hC" 'BEGIN{printf "%.2f", x*1000}') | $(awk -v x="$vC" 'BEGIN{printf "%.2f", x*1000}') | $(awk -v x="$cC" 'BEGIN{printf "%.2f", x*1000}') |
| Overhead CPU / RAM (%) | 0% / 0% | $(pct "$vW" "$hW") / $(ram_ovh "$vU" "$vR") | $(pct "$cW" "$hW") / $(ram_ovh "$cU" "$cR") |
| Топ-3 системных вызова (strace) | $(top3_host "$H/syscalls_host.txt") | $(top3_strace "$V/strace_vm.txt") | $(top3_strace "$C/strace_container.txt") |
| PID процесса виден с Хоста? | Да | Нет (только PID qemu) | Да |

Пояснения к метрикам:
- Overhead CPU: замедление workload относительно baseline (на одном ядре).
- CPU на 1 Gbit (справочно): для ВМ — CPU-время qemu, для контейнера — CPU-время ВМ Docker Desktop минус фон в простое.
  Если фон ВМ Docker большой и плавает (HV_IDLE_CPU_RATE > 0.2), значение для контейнера недостоверно.
- Overhead RAM: память, занятая средой сверх самой нагрузки, в % от лимита ${LIMIT_MEM_GB} GB.
  ВМ: MemTotal−MemAvailable в госте (${vU:-n/a} MB); контейнер: docker stats (${cU:-n/a} MB); нагрузка (peak RSS): host ${hR:-n/a}, vm ${vR:-n/a}, ct ${cR:-n/a} MB.
- Syscalls хоста сняты через fs_usage (числа вызовов за прогон), ВМ/контейнера — strace -c (вызовов в секунду под strace).

Сырые значения (Mbit/s bulk | small):
- Host: $(list PHASE1_MBPS "$H"/run_*.txt)| $(list PHASE2_MBPS "$H"/run_*.txt)
- VM: $(list PHASE1_MBPS "$V"/run_*.txt)| $(list PHASE2_MBPS "$V"/run_*.txt)| boot: $(list BOOT_SECONDS "$V/boot_times.txt")
- Container: $(list PHASE1_MBPS "$C"/run_*.txt)| $(list PHASE2_MBPS "$C"/run_*.txt)| start: $(list START_SECONDS "$C/start_times.txt")
- CPU гипервизора за прогон, c: VM $(list HV_CPU_SECONDS "$V"/run_*.txt)| Docker VM $(list HV_CPU_SECONDS "$C"/run_*.txt)
EOF
cat "$S"
echo; echo "→ $S"
