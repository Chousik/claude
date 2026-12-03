#!/usr/bin/env bash
set -u
export DURATION=5 TIMEFORMAT='TIME real=%R user=%U sys=%S'
CG=/sys/fs/cgroup/lab1
echo "## cgroup fs:"; stat -fc %T /sys/fs/cgroup
rmdir $CG 2>/dev/null || true
grep -qw cpu /sys/fs/cgroup/cgroup.subtree_control    || echo +cpu    > /sys/fs/cgroup/cgroup.subtree_control
grep -qw memory /sys/fs/cgroup/cgroup.subtree_control || echo +memory > /sys/fs/cgroup/cgroup.subtree_control
mkdir $CG
echo "20000 100000" > $CG/cpu.max
echo 4294967296 > $CG/memory.max
echo "## cpu.max: $(cat $CG/cpu.max)   memory.max: $(cat $CG/memory.max)"

echo; echo "## 1) Без лимита (эталон)"
time bash /home/ubuntu/benchmark.sh | grep -E 'receiver|MBPS|WORKLOAD'

echo; echo "## cpu.stat ДО"; cat $CG/cpu.stat
echo; echo "## 2) В cgroup lab1 (процесс помещён через cgroup.procs)"
bash -c "echo \$\$ > $CG/cgroup.procs; cat /proc/self/cgroup; time bash /home/ubuntu/benchmark.sh | grep -E 'receiver|MBPS|WORKLOAD'"
echo; echo "## cpu.stat ПОСЛЕ (nr_throttled / throttled_usec)"; cat $CG/cpu.stat
echo "## memory.peak: $(cat $CG/memory.peak 2>/dev/null || echo n/a)"

if command -v bpftrace >/dev/null; then
  echo; echo "## 3) eBPF: счётчик syscalls процессов iperf3 (bpftrace)"
  timeout -s INT 25 bpftrace -q -e 'tracepoint:syscalls:sys_enter_* /comm == "iperf3"/ { @[probe] = count(); }' > /tmp/bpf.txt 2>&1 &
  sleep 6   # bpftrace подключается к ~350 tracepoint'ам
  bash /home/ubuntu/benchmark.sh >/dev/null 2>&1
  wait
  sort -t: -k4 -n /tmp/bpf.txt | tail -n 15
fi
sleep 1; rmdir $CG 2>/dev/null || true
