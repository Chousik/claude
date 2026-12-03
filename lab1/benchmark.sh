#!/usr/bin/env bash
# benchmark.sh — Network-bound workload (вариант 3).
# Генерирует локальный TCP-трафик между двумя процессами (iperf3 server <-> client)
# через loopback. Объём трафика фиксирован, поэтому метрика — время передачи.
#
#   Phase 1: bulk TCP   — BIG_SIZE  байт крупными буферами (пропускная способность)
#   Phase 2: small msgs — SMALL_SIZE байт сообщениями по SMALL_LEN (нагрузка на syscalls)
#
# Работает одинаково на macOS (bash 3.2) и Linux.
set -u

BIG_SIZE="${BIG_SIZE:-20G}"
SMALL_SIZE="${SMALL_SIZE:-2G}"
SMALL_LEN="${SMALL_LEN:-1K}"
PORT="${PORT:-5201}"

ts() {
  case "$(date +%N 2>/dev/null)" in
    ''|*[!0-9]*) perl -MTime::HiRes=time -e 'printf "%.6f\n", time' ;;  # macOS
    *) date +%s.%N ;;                                                   # Linux
  esac
}

command -v iperf3 >/dev/null 2>&1 || { echo "iperf3 not found" >&2; exit 1; }

echo "=== Start Workload ==="
echo "host=$(hostname) kernel=$(uname -sr) cpus=$(getconf _NPROCESSORS_ONLN 2>/dev/null)"

iperf3 -s -p "$PORT" >/dev/null 2>&1 &
SRV=$!
trap 'kill "$SRV" 2>/dev/null; wait "$SRV" 2>/dev/null' EXIT
sleep 1   # даём серверу подняться (вне замера)

run_phase() { # $1=name, остальное — аргументы iperf3
  name="$1"; shift
  out="$(iperf3 -c 127.0.0.1 -p "$PORT" -f g "$@" 2>&1)" || {
    echo "iperf3 failed in $name:"; echo "$out"; exit 1; }
  echo "$out" | grep -E 'sender|receiver' | sed "s/^/[$name] /"
}

T0=$(ts)
echo "--- Phase 1: bulk TCP, ${BIG_SIZE} ---"
run_phase bulk -n "$BIG_SIZE"
T1=$(ts)
echo "--- Phase 2: small messages, ${SMALL_SIZE} by ${SMALL_LEN} ---"
run_phase small -n "$SMALL_SIZE" -l "$SMALL_LEN"
T2=$(ts)

awk -v a="$T0" -v b="$T1" -v c="$T2" 'BEGIN {
  printf "PHASE1_SECONDS=%.3f\nPHASE2_SECONDS=%.3f\nWORKLOAD_SECONDS=%.3f\n", b-a, c-b, c-a }'
echo "=== End Workload ==="
