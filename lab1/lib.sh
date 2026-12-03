#!/usr/bin/env bash
# lib.sh — общие настройки и функции для всех скриптов ЛР1.
# Вариант 3: Network-bound (iperf3), лимиты 1 vCPU / 4 GB RAM.
# Совместимо с bash 3.2 (системный bash в macOS).

# Homebrew (Apple Silicon и Intel) — на случай запуска не из login-shell (ssh, cron)
export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"

LAB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RESULTS="${RESULTS:-$LAB_DIR/results2}"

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
RUNS="${RUNS:-5}"                 # число повторов (+1 прогревочный, не учитывается)
BOOT_RUNS="${BOOT_RUNS:-3}"       # число замеров cold boot ВМ
CT_START_RUNS="${CT_START_RUNS:-5}" # число замеров старта контейнера

# Длительность каждой фазы нагрузки, c (benchmark.sh работает в режиме iperf3 -t).
# DURATION=0 — режим фиксированного объёма BIG_SIZE/SMALL_SIZE (неточен, см. benchmark.sh)
export DURATION="${DURATION:-15}"
export BIG_SIZE="${BIG_SIZE:-20G}"
export SMALL_SIZE="${SMALL_SIZE:-2G}"
# Короткие фазы для прогонов под strace (трассировка замедляет каждый syscall,
# нужен только профиль вызовов, а не скорость)
STRACE_DURATION="${STRACE_DURATION:-3}"

TIMEFMT='TIME real=%R user=%U sys=%S'

now()     { perl -MTime::HiRes=time -e 'printf "%.3f\n", time'; }
elapsed() { awk -v a="$1" -v b="$2" 'BEGIN { printf "%.3f", b - a }'; }
log()     { printf '\n\033[1;34m[%s] %s\033[0m\n' "$(date +%H:%M:%S)" "$*"; }
warn()    { printf '\033[1;33mWARN: %s\033[0m\n' "$*" >&2; }
die()     { printf '\033[1;31mERROR: %s\033[0m\n' "$*" >&2; exit 1; }

# Длинные фазы для прогонов с мониторингом: снимки ps/top/docker top должны попасть
# В МОМЕНТ работы нагрузки (после снимков нагрузка прерывается)
MON_DURATION="${MON_DURATION:-30}"

# wait_for CMD... — ждать (до 60 с), пока команда не вернёт 0, затем ещё 2 с
wait_for() {
  n=0
  until "$@" >/dev/null 2>&1; do
    n=$((n + 1)); [ "$n" -ge 120 ] && { warn "не дождался: $*"; return 0; }
    sleep 0.5
  done
  sleep 2
}

# --- Замер CPU-времени процессов с хоста (для overhead CPU) ---
# cpu_secs "pid1,pid2" → суммарное CPU-время (user+sys) процессов в секундах.
# Формат ps -o time= в macOS: [ч:]мин:сек.доли
cpu_secs() {
  [ -n "${1:-}" ] || { echo 0; return; }
  ps -o time= -p "$1" 2>/dev/null | awk '{ n = split($1, a, ":"); s = 0
    for (i = 1; i <= n; i++) s = s * 60 + a[i]; t += s } END { printf "%.2f", t + 0 }'
}
# Процесс гипервизора нашей ВМ (qemu, запущенный multipass для lab1-vm)
vm_hv_pids()     { pgrep -d, -f "qemu-system.*instances/${VM_NAME}/" 2>/dev/null || true; }
# Процесс(ы) Linux-ВМ, внутри которой Docker Desktop / Colima запускает контейнеры
docker_vm_pids() { pgrep -d, -f 'com.docker.krun|com.docker.virtualization|com.docker.hyperkit|com.apple.Virtualization.VirtualMachine|vfkit|limactl' 2>/dev/null || true; }
# idle_rate "pids" SEC → CPU-секунд в секунду у процессов в простое (фоновая активность)
idle_rate() {
  c0=$(cpu_secs "$1"); sleep "$2"; c1=$(cpu_secs "$1")
  awk -v a="$c0" -v b="$c1" -v s="$2" 'BEGIN { printf "%.3f", (b - a) / s }'
}
# Прогревочный прогон перед замерами (кэши, частоты CPU, ARP/route и т.п.)
WARMUP_DURATION="${WARMUP_DURATION:-3}"
