#!/usr/bin/env bash
# benchmark.sh — Network-bound workload (вариант 3).
# Генерирует локальный TCP-трафик между двумя процессами (iperf3 server <-> client)
# через loopback.
#
#   Phase 1: bulk TCP   — крупные буферы (пропускная способность)
#   Phase 2: small msgs — сообщения по SMALL_LEN (много syscalls)
#
# Режим по умолчанию — ФИКСИРОВАННОЕ ВРЕМЯ (iperf3 -t DURATION), метрика — Mbit/s.
# Почему не фиксированный объём (-n): iperf3 замечает окончание передачи только на
# границе целой секунды, и время фазы округляется вверх (512M за 1.02 c при реальных
# 0.44 c). При фазах по 2-3 c это ошибка до 50%. В режиме -t скорость точная.
# DURATION=0 — старый режим фиксированного объёма (BIG_SIZE / SMALL_SIZE).
#
# Работает одинаково на macOS (bash 3.2) и Linux.
set -u

DURATION="${DURATION:-10}"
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

if [ "$DURATION" != "0" ]; then
  LEN_BULK="-t $DURATION"; LEN_SMALL="-t $DURATION"; MODE="time ${DURATION}s per phase"
else
  LEN_BULK="-n $BIG_SIZE"; LEN_SMALL="-n $SMALL_SIZE"; MODE="bytes $BIG_SIZE / $SMALL_SIZE"
fi

echo "=== Start Workload ==="
echo "host=$(hostname) kernel=$(uname -sr) cpus=$(getconf _NPROCESSORS_ONLN 2>/dev/null) mode=$MODE"

iperf3 -s -p "$PORT" >/dev/null 2>&1 &
SRV=$!
trap 'kill "$SRV" 2>/dev/null; wait "$SRV" 2>/dev/null' EXIT
sleep 1   # даём серверу подняться (вне замера)

run_phase() { # $1=name, $2=KEY для Mbit/s, остальное — аргументы iperf3
  name="$1"; key="$2"; shift 2
  out="$(iperf3 -c 127.0.0.1 -p "$PORT" -f m "$@" 2>&1)" || {
    echo "iperf3 failed in $name:"; echo "$out"; exit 1; }
  echo "$out" | grep -E 'sender|receiver' | sed "s/^/[$name] /"
  echo "$out" | awk -v k="$key" '/receiver/ { for (i=1;i<=NF;i++) if ($(i+1)=="Mbits/sec") v=$i }
                                 END { if (v!="") print k "=" v }'
}

T0=$(ts)
echo "--- Phase 1: bulk TCP ($MODE) ---"
run_phase bulk PHASE1_MBPS $LEN_BULK
T1=$(ts)
echo "--- Phase 2: small messages by ${SMALL_LEN} ($MODE) ---"
run_phase small PHASE2_MBPS $LEN_SMALL -l "$SMALL_LEN"
T2=$(ts)

awk -v a="$T0" -v b="$T1" -v c="$T2" 'BEGIN {
  printf "PHASE1_SECONDS=%.3f\nPHASE2_SECONDS=%.3f\nWORKLOAD_SECONDS=%.3f\n", b-a, c-b, c-a }'
echo "DURATION_SECONDS=$DURATION"
echo "=== End Workload ==="
