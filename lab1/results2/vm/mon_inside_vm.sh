#!/usr/bin/env bash
set -u
D=/home/ubuntu/mon; rm -rf "$D"; mkdir -p "$D"
DURATION="$1" /usr/bin/time -v bash /home/ubuntu/benchmark.sh > "$D/monitored_run.txt" 2>&1 &
BG=$!
for i in $(seq 1 120); do pgrep -f "iperf3 -[c]" >/dev/null && break; sleep 0.5; done
sleep 2
ps -efL > "$D/process_dump_vm_inside.txt"
top -b -n 1 | head -n 20 > "$D/top_vm_inside.txt"
grep -E 'MemTotal|MemAvailable' /proc/meminfo > "$D/meminfo.txt"
sleep 6                                  # окно, в котором хост снимает свою сторону
pkill -KILL -f "iperf3 -[c]"             # SIGTERM iperf3 перехватывает
wait "$BG"
echo "MON_INSIDE_DONE"
