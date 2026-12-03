#!/usr/bin/env bash
# lib.sh — общие настройки и функции для всех скриптов ЛР1.
# Вариант 3: Network-bound (iperf3), лимиты 1 vCPU / 4 GB RAM.
# Совместимо с bash 3.2 (системный bash в macOS).

# Homebrew (Apple Silicon и Intel) — на случай запуска не из login-shell (ssh, cron)
export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"

LAB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RESULTS="$LAB_DIR/results"

# --- Лимиты варианта (нечётный ISU) ---
LIMIT_CPUS=1
LIMIT_MEM_GB=4

# --- ВМ (multipass) ---
VM_NAME="${VM_NAME:-lab1-vm}"
VM_IMAGE="${VM_IMAGE:-24.04}"
VM_DISK="${VM_DISK:-10G}"

# --- Контейнер ---
IMAGE="${IMAGE:-lab1-net:latest}"

# --- Параметры эксперимента ---
RUNS="${RUNS:-3}"                 # число повторов для замера времени
BOOT_RUNS="${BOOT_RUNS:-3}"       # число замеров cold boot ВМ
CT_START_RUNS="${CT_START_RUNS:-5}" # число замеров старта контейнера

# Объёмы трафика для замеров времени (см. benchmark.sh)
export BIG_SIZE="${BIG_SIZE:-20G}"
export SMALL_SIZE="${SMALL_SIZE:-2G}"
# Уменьшенные объёмы для прогонов под strace/dtruss (трассировка замедляет
# каждый syscall в десятки раз, нужен только профиль вызовов, а не время)
STRACE_BIG="${STRACE_BIG:-2G}"
STRACE_SMALL="${STRACE_SMALL:-200M}"

TIMEFMT='TIME real=%R user=%U sys=%S'

now()     { perl -MTime::HiRes=time -e 'printf "%.3f\n", time'; }
elapsed() { awk -v a="$1" -v b="$2" 'BEGIN { printf "%.3f", b - a }'; }
log()     { printf '\n\033[1;34m[%s] %s\033[0m\n' "$(date +%H:%M:%S)" "$*"; }
warn()    { printf '\033[1;33mWARN: %s\033[0m\n' "$*" >&2; }
die()     { printf '\033[1;31mERROR: %s\033[0m\n' "$*" >&2; exit 1; }

# Увеличенный объём для прогонов с мониторингом (снимки ps/top/docker top
# должны попасть В МОМЕНТ работы нагрузки; в Linux 20G передаётся за ~3 с)
MON_BIG="${MON_BIG:-150G}"
MON_SMALL="${MON_SMALL:-5G}"

# wait_for CMD... — ждать (до 60 с), пока команда не вернёт 0, затем ещё 2 с
wait_for() {
  n=0
  until "$@" >/dev/null 2>&1; do
    n=$((n + 1)); [ "$n" -ge 120 ] && { warn "не дождался: $*"; return 0; }
    sleep 0.5
  done
  sleep 2
}
