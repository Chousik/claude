#!/usr/bin/env bash
# 03_container.sh — ЭТАП 3: контейнер Docker (--cpus=1 --memory=4g).
set -euo pipefail
source "$(dirname "$0")/lib.sh"
OUT="$RESULTS/container"; mkdir -p "$OUT"
command -v docker >/dev/null || die "docker не найден (./00_prereq.sh)"
docker info >/dev/null 2>&1 || die "Docker daemon не запущен"

# --cpus — квота CFS (суммарное время CPU), --cpuset-cpus — привязка к конкретным ядрам.
# Без cpuset контейнер в Docker VM с N ядрами выполняет клиент и сервер iperf3 параллельно на
# разных ядрах, а ВМ multipass — на одном vCPU. С cpuset обе среды получают ровно 1 ядро.
CPUSET="${CPUSET:-0}"
LIMITS="--cpus=${LIMIT_CPUS}.0 --cpuset-cpus=$CPUSET --memory=${LIMIT_MEM_GB}g"
MOUNT="-v $LAB_DIR:/app:ro"
ENVS="-e DURATION=$DURATION"
CNAME=lab1-bench
docker rm -f "$CNAME" >/dev/null 2>&1 || true

log "Сборка образа $IMAGE"
docker build -t "$IMAGE" - < "$LAB_DIR/Dockerfile"

{
  docker version --format 'Client {{.Client.Version}} / Server {{.Server.Version}}'
  docker info --format 'OS={{.OperatingSystem}} Kernel={{.KernelVersion}} NCPU={{.NCPU}} Mem={{.MemTotal}} Cgroup={{.CgroupVersion}}'
  echo "LIMITS=$LIMITS"
} > "$OUT/sysinfo.txt" 2>&1
cat "$OUT/sysinfo.txt"

if [ "${MON_ONLY:-0}" != "1" ]; then
# 3.0) Время старта контейнера: docker run --rm (с лимитами) ... true
: > "$OUT/start_times.txt"
for i in $(seq 1 "$CT_START_RUNS"); do
  T0=$(now)
  docker run --rm $LIMITS "$IMAGE" true
  T1=$(now)
  echo "START_SECONDS=$(elapsed "$T0" "$T1")" | tee -a "$OUT/start_times.txt"
done
fi

if [ "${MON_ONLY:-0}" != "1" ]; then
# 3.1) time ./benchmark.sh × RUNS
# CPU меряется С ХОСТА: CPU-время ВМ Docker Desktop за прогон минус её фон в простое.
DP=$(docker_vm_pids)
[ -n "$DP" ] || warn "не найден процесс ВМ Docker — overhead CPU посчитать не получится"
log "Container: фон ВМ Docker в простое (10 c)"
echo "HV_IDLE_CPU_RATE=$(idle_rate "$DP" 10)" | tee "$OUT/hv_idle.txt"
log "Container: прогревочный прогон (не учитывается)"
docker run --rm $LIMITS $MOUNT -e DURATION="$WARMUP_DURATION" "$IMAGE" bash /app/benchmark.sh > "$OUT/warmup.txt" 2>&1 || true
for i in $(seq 1 "$RUNS"); do
  log "Container: прогон $i/$RUNS"
  c0=$(cpu_secs "$DP")
  T0=$(now)
  docker run --rm $LIMITS $MOUNT $ENVS -e TIMEFORMAT="$TIMEFMT" "$IMAGE" \
    bash -c 'time bash /app/benchmark.sh' > "$OUT/run_$i.txt" 2>&1
  T1=$(now)
  c1=$(cpu_secs "$DP")
  echo "DOCKER_RUN_TOTAL_SECONDS=$(elapsed "$T0" "$T1")" >> "$OUT/run_$i.txt"
  { echo "HV_CPU_SECONDS=$(elapsed "$c0" "$c1")"; echo "HOST_WALL_SECONDS=$(elapsed "$T0" "$T1")"; } >> "$OUT/run_$i.txt"
  grep -E 'MBPS|TIME|HV_CPU' "$OUT/run_$i.txt"
done
fi

# 3.2) Ключевой эксперимент: видимость процессов контейнера
log "Container: прогон с мониторингом (docker top, ps с хоста)"
docker run -d --name "$CNAME" $LIMITS $MOUNT -e DURATION=$MON_DURATION "$IMAGE" \
  /usr/bin/time -v bash /app/benchmark.sh > /dev/null
wait_for docker exec "$CNAME" pgrep -f "iperf3 -[c]"
docker top "$CNAME" > "$OUT/docker_top.txt" 2>&1 || true
docker top "$CNAME" -eLf > "$OUT/docker_top_threads.txt" 2>&1 || true
docker stats --no-stream "$CNAME" > "$OUT/docker_stats.txt" 2>&1 || true
CPID=$(docker inspect -f '{{.State.Pid}}' "$CNAME")
{
  echo "# docker inspect .State.Pid = $CPID  (PID в ядре Linux, где реально работает контейнер)"
  echo "# ps -efL | grep benchmark|iperf3 из PID-namespace хоста Linux (docker run --pid=host)"
  docker run --rm --pid=host "$IMAGE" ps -efL | grep -E 'UID|benchmark|iperf3 -' | grep -v grep || true
} > "$OUT/process_dump_container_from_host.txt" 2>&1
{
  echo "# macOS: ps auxww | grep benchmark|iperf3"
  ps auxww | grep -E 'benchmark|iperf3' | grep -v grep || echo "(не найдено — контейнер живёт внутри Linux-VM Docker Desktop/Colima)"
  echo; echo "# macOS: процесс VM, в которой работает Docker"
  ps -axo pid,%cpu,%mem,rss,comm | grep -Ei 'PID|com.docker|virtualization|qemu|colima|limactl|vfkit' | grep -v grep || true
} > "$OUT/macos_view_of_container.txt" 2>&1
docker exec "$CNAME" pkill -KILL -f "iperf3 -[c]" || true   # снимки сделаны — прерываем (SIGTERM iperf3 перехватывает)
docker wait "$CNAME" >/dev/null
docker logs "$CNAME" > "$OUT/monitored_run.txt" 2>&1
docker rm "$CNAME" >/dev/null
cat "$OUT/docker_top.txt"
cat "$OUT/process_dump_container_from_host.txt"
cat "$OUT/docker_stats.txt"

if [ "${MON_ONLY:-0}" != "1" ]; then
# 3.3) Syscalls в контейнере (уменьшенный объём)
log "Container: strace -f -c (--privileged)"
docker run --rm --privileged $LIMITS $MOUNT -v "$OUT":/out \
  -e DURATION="$STRACE_DURATION" "$IMAGE" \
  strace -f -c -o /out/strace_container.txt bash /app/benchmark.sh > "$OUT/strace_run.txt" 2>&1 || true
head -n 10 "$OUT/strace_container.txt" || true
fi

log "Этап 3 завершён. Результаты: $OUT"
