#!/usr/bin/env bash
# 01_host.sh — ЭТАП 1: Baseline на хосте (macOS).
#   DTRUSS=1 ./01_host.sh  — дополнительно попытаться снять syscalls через dtruss (sudo).
set -euo pipefail
source "$(dirname "$0")/lib.sh"
OUT="$RESULTS/host"; mkdir -p "$OUT"
command -v iperf3 >/dev/null || die "iperf3 не найден (./00_prereq.sh)"

log "Сведения о хосте → $OUT/sysinfo.txt"
{
  sw_vers; uname -a
  echo "CPU: $(sysctl -n machdep.cpu.brand_string 2>/dev/null)"
  echo "ncpu: $(sysctl -n hw.ncpu)  memsize: $(sysctl -n hw.memsize)"
  iperf3 --version | head -1
  echo "BIG_SIZE=$BIG_SIZE SMALL_SIZE=$SMALL_SIZE RUNS=$RUNS"
} > "$OUT/sysinfo.txt" 2>&1
cat "$OUT/sysinfo.txt"

# 1) Замер времени: time ./benchmark.sh × RUNS
for i in $(seq 1 "$RUNS"); do
  log "Host: прогон $i/$RUNS (time ./benchmark.sh)"
  ( TIMEFORMAT="$TIMEFMT"; time bash "$LAB_DIR/benchmark.sh" ) > "$OUT/run_$i.txt" 2>&1
  grep -E 'receiver|WORKLOAD|TIME' "$OUT/run_$i.txt"
done

# 2) Прогон под наблюдением: пиковый RSS + снимки top/ps во время работы
log "Host: прогон с мониторингом (top, ps -M, /usr/bin/time -l)"
BIG_SIZE="$MON_BIG" SMALL_SIZE="$MON_SMALL" \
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
grep -E 'real|maximum resident' "$OUT/monitored_run.txt" || true

# 3) Syscalls: strace в macOS нет; аналог — dtruss (нужны sudo и, как правило, отключённый SIP)
if [ "${DTRUSS:-0}" = "1" ]; then
  log "Host: dtruss -c (sudo). Трассируем клиент iperf3 (bash защищён SIP)"
  iperf3 -s -p 5299 >/dev/null 2>&1 & SRV=$!
  sleep 1
  if sudo dtruss -c -f "$(command -v iperf3)" -c 127.0.0.1 -p 5299 -n "$STRACE_SMALL" -l 1K \
       > /dev/null 2> "$OUT/dtruss_host.txt"; then
    tail -n 15 "$OUT/dtruss_host.txt"
  else
    warn "dtruss не сработал (вероятно, SIP). См. $OUT/dtruss_host.txt"
  fi
  kill "$SRV" 2>/dev/null || true
else
  echo "strace недоступен в macOS; dtruss пропущен (запустите DTRUSS=1 ./01_host.sh, если SIP отключён)." \
    > "$OUT/dtruss_host.txt"
fi

log "Этап 1 завершён. Результаты: $OUT"
