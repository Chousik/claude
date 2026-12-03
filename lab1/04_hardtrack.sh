#!/usr/bin/env bash
# 04_hardtrack.sh — HARD TRACK:
#   A) cgroups v2 вручную (без Docker) внутри ВМ multipass + throttling из cpu.stat + eBPF (bpftrace)
#   B) nsenter в pid/net namespace работающего контейнера (без docker exec)
#   CPU_QUOTA=20000 ./04_hardtrack.sh — квота в мкс на период 100000 мкс (20% CPU)
set -euo pipefail
source "$(dirname "$0")/lib.sh"
OUT="$RESULTS/hard"; mkdir -p "$OUT"
CPU_QUOTA="${CPU_QUOTA:-20000}"
HT_DURATION="${HT_DURATION:-5}"   # длительность фазы в опытах с cgroup

# ---------- A) cgroups v2 + eBPF в ВМ ----------
log "A) cgroups v2 в ВМ $VM_NAME (cpu.max=$CPU_QUOTA/100000)"
multipass start "$VM_NAME" 2>/dev/null || true
multipass exec "$VM_NAME" -- sudo bash -c 'command -v bpftrace >/dev/null || DEBIAN_FRONTEND=noninteractive apt-get install -y -qq bpftrace >/dev/null' < /dev/null || warn "bpftrace не установился"
multipass transfer "$LAB_DIR/benchmark.sh" "$VM_NAME:/home/ubuntu/benchmark.sh"

cat > "$OUT/cgroup_inside_vm.sh" <<EOF
#!/usr/bin/env bash
set -u
export DURATION=$HT_DURATION TIMEFORMAT='$TIMEFMT'
CG=/sys/fs/cgroup/lab1
echo "## cgroup fs:"; stat -fc %T /sys/fs/cgroup
rmdir \$CG 2>/dev/null || true
grep -qw cpu /sys/fs/cgroup/cgroup.subtree_control    || echo +cpu    > /sys/fs/cgroup/cgroup.subtree_control
grep -qw memory /sys/fs/cgroup/cgroup.subtree_control || echo +memory > /sys/fs/cgroup/cgroup.subtree_control
mkdir \$CG
echo "$CPU_QUOTA 100000" > \$CG/cpu.max
echo $(( LIMIT_MEM_GB * 1024 * 1024 * 1024 )) > \$CG/memory.max
echo "## cpu.max: \$(cat \$CG/cpu.max)   memory.max: \$(cat \$CG/memory.max)"

echo; echo "## 1) Без лимита (эталон)"
time bash /home/ubuntu/benchmark.sh | grep -E 'receiver|MBPS|WORKLOAD'

echo; echo "## cpu.stat ДО"; cat \$CG/cpu.stat
echo; echo "## 2) В cgroup lab1 (процесс помещён через cgroup.procs)"
bash -c "echo \\\$\\\$ > \$CG/cgroup.procs; cat /proc/self/cgroup; time bash /home/ubuntu/benchmark.sh | grep -E 'receiver|MBPS|WORKLOAD'"
echo; echo "## cpu.stat ПОСЛЕ (nr_throttled / throttled_usec)"; cat \$CG/cpu.stat
echo "## memory.peak: \$(cat \$CG/memory.peak 2>/dev/null || echo n/a)"

if command -v bpftrace >/dev/null; then
  echo; echo "## 3) eBPF: счётчик syscalls процессов iperf3 (bpftrace)"
  timeout -s INT 25 bpftrace -q -e 'tracepoint:syscalls:sys_enter_* /comm == "iperf3"/ { @[probe] = count(); }' > /tmp/bpf.txt 2>&1 &
  sleep 6   # bpftrace подключается к ~350 tracepoint'ам
  bash /home/ubuntu/benchmark.sh >/dev/null 2>&1
  wait
  sort -t: -k4 -n /tmp/bpf.txt | tail -n 15
fi
sleep 1; rmdir \$CG 2>/dev/null || true
EOF
multipass transfer "$OUT/cgroup_inside_vm.sh" "$VM_NAME:/home/ubuntu/cgroup_inside_vm.sh"
multipass exec "$VM_NAME" -- sudo bash /home/ubuntu/cgroup_inside_vm.sh < /dev/null 2>&1 | tee "$OUT/cgroup_v2_throttling.txt"

# ---------- B) nsenter ----------
if command -v docker >/dev/null && docker info >/dev/null 2>&1; then
  log "B) nsenter в namespaces контейнера"
  docker rm -f lab1-ns >/dev/null 2>&1 || true
  docker run -d --name lab1-ns --hostname lab1-container --cpus="$LIMIT_CPUS" --memory="${LIMIT_MEM_GB}g" \
    "$IMAGE" iperf3 -s >/dev/null
  sleep 1
  PID=$(docker inspect -f '{{.State.Pid}}' lab1-ns)
  {
    echo "# PID контейнера в ядре хоста Linux: $PID"
    echo; echo "# nsenter -t $PID -p -n -m -u -- hostname; ps -ef; ip -br addr"
    docker run --rm --privileged --pid=host "$IMAGE" \
      nsenter -t "$PID" -p -n -m -u -- sh -c 'hostname; echo; ps -ef; echo; ip -br addr; echo; ss -ltnp'
    echo; echo "# Для сравнения — сеть хоста Linux (без входа в netns)"
    docker run --rm --privileged --pid=host --net=host "$IMAGE" ip -br addr
    echo; echo "# ls -l /proc/$PID/ns (namespaces процесса)"
    docker run --rm --privileged --pid=host "$IMAGE" ls -l /proc/"$PID"/ns
  } 2>&1 | tee "$OUT/nsenter.txt"
  docker rm -f lab1-ns >/dev/null
else
  warn "Docker недоступен — часть B пропущена"
fi

log "Hard track завершён. Результаты: $OUT"
