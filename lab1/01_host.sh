#!/usr/bin/env bash
# 01_host.sh — ЭТАП 1: Baseline на хосте (macOS).
#   HOST_SYSCALLS=0 ./01_host.sh — не снимать syscalls через fs_usage (иначе спросит пароль sudo).
set -euo pipefail
source "$(dirname "$0")/lib.sh"
OUT="$RESULTS/host"; mkdir -p "$OUT"
command -v iperf3 >/dev/null || die "iperf3 не найден (./00_prereq.sh)"

# Пароль sudo спрашиваем сразу, а не посреди замеров
HOST_SYSCALLS="${HOST_SYSCALLS:-1}"
if [ "$HOST_SYSCALLS" = "1" ]; then
  log "Для снятия syscalls на хосте (fs_usage) нужен sudo — введите пароль"
  sudo -v || { warn "sudo недоступен — syscalls хоста сниматься не будут"; HOST_SYSCALLS=0; }
fi

log "Сведения о хосте → $OUT/sysinfo.txt"
{
  sw_vers; uname -a
  echo "CPU: $(sysctl -n machdep.cpu.brand_string 2>/dev/null)"
  echo "ncpu: $(sysctl -n hw.ncpu)  memsize: $(sysctl -n hw.memsize)"
  iperf3 --version | head -1
  echo "DURATION=${DURATION}s per phase RUNS=$RUNS"
} > "$OUT/sysinfo.txt" 2>&1
cat "$OUT/sysinfo.txt"

# Фоновая нагрузка: ВМ Docker Desktop в простое не должна есть CPU во время baseline
DPIDS=$(docker_vm_pids)
if [ -n "$DPIDS" ]; then
  r=$(idle_rate "$DPIDS" 5)
  echo "DOCKER_VM_IDLE_CPU_RATE=$r" | tee "$OUT/background.txt"
  awk -v r="$r" 'BEGIN { exit !(r > 0.2) }' && \
    warn "ВМ Docker в простое занимает ${r} CPU — остановите лишние контейнеры (docker ps), иначе baseline будет шумным"
fi

log "Host: прогревочный прогон (${WARMUP_DURATION} c на фазу, не учитывается)"
DURATION="$WARMUP_DURATION" bash "$LAB_DIR/benchmark.sh" > "$OUT/warmup.txt" 2>&1 || true

# 1) Замер: time ./benchmark.sh × RUNS (CPU хоста = user+sys из time)
for i in $(seq 1 "$RUNS"); do
  log "Host: прогон $i/$RUNS (time ./benchmark.sh)"
  ( TIMEFORMAT="$TIMEFMT"; time bash "$LAB_DIR/benchmark.sh" ) > "$OUT/run_$i.txt" 2>&1
  grep -E 'MBPS|TIME' "$OUT/run_$i.txt"
done

# 2) Прогон под наблюдением: пиковый RSS + снимки top/ps во время работы
log "Host: прогон с мониторингом (top, ps -M, /usr/bin/time -l)"
DURATION="$MON_DURATION" \
  /usr/bin/time -l bash "$LAB_DIR/benchmark.sh" > "$OUT/monitored_run.txt" 2>&1 &
BG=$!
wait_for pgrep -f "iperf3 -[c]"
# top -l 2: первый сэмпл CPU% в macOS всегда «пустой», берём второй
top -l 2 -s 1 -o cpu -n 15 | awk '/^Processes:/{n++} n==2' > "$OUT/top_host.txt"
pids=$(pgrep -d, iperf3 || true)
{
  echo "# ps (аналог ps -efL для macOS: ps -M показывает потоки)"
  [ -n "$pids" ] && ps -M -p "$pids" || true
  echo; echo "# ps -axo ... | grep iperf3"
  ps -axo pid,ppid,%cpu,%mem,rss,comm | grep -E 'PID|iperf3|benchmark' | grep -v grep || true
} > "$OUT/process_dump_host.txt" 2>&1
pkill -KILL -f "iperf3 -[c]" || true   # снимки сделаны — прерываем (SIGTERM iperf3 перехватывает)
wait "$BG" || true
head -n 25 "$OUT/top_host.txt"
grep -E 'maximum resident' "$OUT/monitored_run.txt" || true

# 3) Syscalls: strace в macOS нет, dtruss блокирует SIP.
#    fs_usage (штатная утилита Apple, работает при включённом SIP) печатает системные
#    вызовы процессов через kdebug. Считаем их по имени для процессов iperf3.
if [ "$HOST_SYSCALLS" = "1" ]; then
  log "Host: системные вызовы iperf3 через fs_usage (sudo)"
  sudo -v || true
  sudo fs_usage -w iperf3 > "$OUT/fs_usage_raw.txt" 2>&1 &
  FSU=$!
  sleep 3   # fs_usage подключается к kdebug
  DURATION="$STRACE_DURATION" bash "$LAB_DIR/benchmark.sh" > "$OUT/fs_usage_run.txt" 2>&1 || true
  sudo pkill -INT -x fs_usage 2>/dev/null || true
  sleep 1; sudo pkill -KILL -x fs_usage 2>/dev/null || true
  wait "$FSU" 2>/dev/null || true
  # Строка fs_usage: "время  ВЫЗОВ  [детали]  длительность  [W]  процесс.поток"
  awk '$NF ~ /^iperf3/ && $2 ~ /^[A-Za-z_][A-Za-z_0-9]*$/ { c[$2]++ }
       END { for (k in c) printf "%10d %s\n", c[k], k }' "$OUT/fs_usage_raw.txt" \
    | sort -rn > "$OUT/syscalls_host.txt"
  if [ -s "$OUT/syscalls_host.txt" ]; then
    echo "Топ вызовов iperf3 на хосте (fs_usage, фазы по ${STRACE_DURATION} c):"
    head -n 8 "$OUT/syscalls_host.txt"
  else
    warn "fs_usage ничего не записал — см. $OUT/fs_usage_raw.txt"
  fi
  gzip -f "$OUT/fs_usage_raw.txt"
fi

log "Этап 1 завершён. Результаты: $OUT"
