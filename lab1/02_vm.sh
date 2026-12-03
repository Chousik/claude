#!/usr/bin/env bash
# 02_vm.sh — ЭТАП 2: виртуальная машина multipass (1 vCPU, 4 GB RAM).
#   FRESH=1 ./02_vm.sh — удалить существующую ВМ lab1-vm и создать заново.
set -euo pipefail
source "$(dirname "$0")/lib.sh"
OUT="$RESULTS/vm"; mkdir -p "$OUT"
command -v multipass >/dev/null || die "multipass не найден (./00_prereq.sh)"
VMX() { multipass exec "$VM_NAME" -- "$@" < /dev/null; }  # </dev/null: иначе multipass exec может зависнуть на чтении stdin

if multipass info "$VM_NAME" >/dev/null 2>&1; then
  if [ "${FRESH:-0}" = "1" ]; then
    log "Удаляю старую ВМ $VM_NAME"
    multipass delete --purge "$VM_NAME"
  else
    warn "ВМ $VM_NAME уже есть — переиспользую (время launch не перемеряется; FRESH=1 для пересоздания)"
  fi
fi

# 2.1a) Создание ВМ (launch = скачивание образа при 1-м запуске + boot + cloud-init)
if ! multipass info "$VM_NAME" >/dev/null 2>&1; then
  log "multipass launch $VM_IMAGE --cpus $LIMIT_CPUS --memory ${LIMIT_MEM_GB}G"
  T0=$(now)
  multipass launch "$VM_IMAGE" --name "$VM_NAME" \
    --cpus "$LIMIT_CPUS" --memory "${LIMIT_MEM_GB}G" --disk "$VM_DISK"
  T1=$(now)
  echo "LAUNCH_SECONDS=$(elapsed "$T0" "$T1")" | tee "$OUT/launch_time.txt"

  log "Установка пакетов в ВМ (iperf3, strace, time)"
  VMX sudo bash -c 'echo "iperf3 iperf3/start_daemon boolean false" | debconf-set-selections; apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq iperf3 strace time procps >/dev/null'
fi
multipass start "$VM_NAME" 2>/dev/null || true

if [ "${MON_ONLY:-0}" != "1" ]; then
# 2.1b) Cold boot: stop → start → готовность выполнить команду в ВМ
: > "$OUT/boot_times.txt"
for i in $(seq 1 "$BOOT_RUNS"); do
  log "Cold boot $i/$BOOT_RUNS"
  multipass stop "$VM_NAME"
  T0=$(now)
  multipass start "$VM_NAME"
  until VMX true >/dev/null 2>&1; do sleep 0.2; done
  T1=$(now)
  echo "BOOT_SECONDS=$(elapsed "$T0" "$T1")" | tee -a "$OUT/boot_times.txt"
done
fi

log "Сведения о ВМ → $OUT/sysinfo.txt"
{
  multipass info "$VM_NAME"
  VMX bash -c 'uname -a; echo; nproc; free -h; echo; lscpu | head -20; iperf3 --version | head -1'
} > "$OUT/sysinfo.txt" 2>&1
grep -E 'CPU|Memory|^[0-9]+$' "$OUT/sysinfo.txt" || true

multipass transfer "$LAB_DIR/benchmark.sh" "$VM_NAME:/home/ubuntu/benchmark.sh"

if [ "${MON_ONLY:-0}" != "1" ]; then
# 2.2) time ./benchmark.sh × RUNS
for i in $(seq 1 "$RUNS"); do
  log "VM: прогон $i/$RUNS"
  VMX env BIG_SIZE="$BIG_SIZE" SMALL_SIZE="$SMALL_SIZE" TIMEFORMAT="$TIMEFMT" \
    bash -c 'time bash /home/ubuntu/benchmark.sh' > "$OUT/run_$i.txt" 2>&1
  grep -E 'receiver|WORKLOAD|TIME' "$OUT/run_$i.txt"
done
fi

# 2.3) Thread dump изнутри ВМ + вид ВМ с хоста во время работы нагрузки
log "VM: прогон с мониторингом (ps -efL внутри, ps на хосте)"
VMX env BIG_SIZE="$MON_BIG" SMALL_SIZE="$MON_SMALL" \
  /usr/bin/time -v bash /home/ubuntu/benchmark.sh > "$OUT/monitored_run.txt" 2>&1 &
BG=$!
wait_for VMX pgrep -f "iperf3 -[c]"
VMX ps -efL > "$OUT/process_dump_vm_inside.txt" 2>&1 || true
VMX top -b -n 1 | head -n 20 > "$OUT/top_vm_inside.txt" 2>&1 || true
{
  echo "# Хост (macOS): процессы гипервизора multipass"
  ps -axo pid,ppid,%cpu,%mem,rss,comm | grep -Ei 'PID|qemu|hyperkit|virtualbox|multipassd' | grep -v grep || true
  echo; echo "# Хост: поиск iperf3/benchmark (процессы ВМ НЕ видны, кроме локальных на хосте)"
  ps -axo pid,comm | grep -E 'iperf3|benchmark' | grep -v grep || echo "(не найдено)"
  qpid=$(pgrep -f 'qemu-system|hyperkit' | head -1 || true)
  if [ -n "$qpid" ]; then
    echo; echo "# Потоки процесса гипервизора PID=$qpid (ps -M)"
    ps -M -p "$qpid" || true
  fi
} > "$OUT/host_view_of_vm.txt" 2>&1
VMX pkill -KILL -f "iperf3 -[c]" || true   # снимки сделаны — прерываем (SIGTERM iperf3 перехватывает)
wait "$BG" || true
grep -cE '' "$OUT/process_dump_vm_inside.txt" | xargs echo "строк в process_dump_vm_inside.txt:"
grep -E 'iperf3|benchmark' "$OUT/process_dump_vm_inside.txt" | head || true
head -n 8 "$OUT/host_view_of_vm.txt"

if [ "${MON_ONLY:-0}" != "1" ]; then
# Syscalls внутри ВМ (уменьшенный объём — strace сильно тормозит каждый вызов)
log "VM: strace -f -c"
VMX env BIG_SIZE="$STRACE_BIG" SMALL_SIZE="$STRACE_SMALL" \
  strace -f -c -o /home/ubuntu/strace_vm.txt bash /home/ubuntu/benchmark.sh > "$OUT/strace_run.txt" 2>&1 || true
VMX cat /home/ubuntu/strace_vm.txt > "$OUT/strace_vm.txt"
head -n 10 "$OUT/strace_vm.txt"
fi

log "Этап 2 завершён. ВМ оставлена запущенной (нужна для 04_hardtrack.sh). Результаты: $OUT"
