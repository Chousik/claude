#!/usr/bin/env bash
# setup_and_run.sh — ЛР5 под ключ на macOS (Apple Silicon):
#   1) brew: podman, kubectl
#   2) minc (MicroShift in Container) -> ./bin/minc
#   3) podman machine "lab5-minc" (rootful, 4 vCPU, 6 GB) — отдельный узел, без чужой нагрузки
#   4) minc create (kubeconfig -> ./.kube/minc.kubeconfig, ~/.kube/config не трогается)
#   5) python3 load_generator.py (эксперимент) -> results/
#
#   ./setup_and_run.sh                    # всё сразу
#   ./setup_and_run.sh --stress 120       # аргументы после скрипта передаются в load_generator.py
#   CPUS=4 MEM_MB=6144 ./setup_and_run.sh
#   STOP_AFTER=1 ./setup_and_run.sh       # после эксперимента: minc delete + podman machine stop
#   ./setup_and_run.sh teardown           # удалить кластер и остановить машину
set -euo pipefail
cd "$(dirname "$0")"
LAB="$(pwd)"
export PATH="/opt/homebrew/bin:/usr/local/bin:$LAB/bin:$PATH"

PM="${PM:-lab5-minc}"                 # имя podman machine
CPUS="${CPUS:-4}"
MEM_MB="${MEM_MB:-6144}"              # < 8 GB по условию лабы
DISK_GB="${DISK_GB:-40}"
STOP_AFTER="${STOP_AFTER:-0}"
export CONTAINER_CONNECTION="${PM}-root"   # podman (и minc через него) ходит в rootful-соединение нашей машины
export KUBECONFIG="$LAB/.kube/minc.kubeconfig"
SETUP_LOG="$LAB/setup.log"

log()  { printf '\n\033[1;34m[%s] %s\033[0m\n' "$(date +%H:%M:%S)" "$*" | tee -a "$SETUP_LOG"; }
warn() { printf '\033[1;33mWARN: %s\033[0m\n' "$*" | tee -a "$SETUP_LOG" >&2; }
die()  { printf '\033[1;31mERROR: %s\033[0m\n' "$*" | tee -a "$SETUP_LOG" >&2; exit 1; }

machine_state() { podman machine inspect "$PM" --format '{{.State}}' 2>/dev/null || echo absent; }

teardown() {
  log "Удаление кластера MINC и остановка podman machine $PM"
  minc delete 2>&1 | tee -a "$SETUP_LOG" || true
  podman machine stop "$PM" 2>&1 | tee -a "$SETUP_LOG" || true
  echo "Полностью удалить машину: podman machine rm -f $PM"
}

if [ "${1:-}" = "teardown" ]; then teardown; exit 0; fi
: > "$SETUP_LOG"

# ---------------------------------------------------------------- 1. зависимости
[ "$(uname -s)" = "Darwin" ] || die "скрипт для macOS"
[ "$(uname -m)" = "arm64" ] || die "minc выпускается для macOS только под arm64 (Apple Silicon)"
command -v brew >/dev/null || die "нужен Homebrew: https://brew.sh"
command -v python3 >/dev/null || die "нужен python3 (xcode-select --install или brew install python)"

log "Зависимости: podman, kubectl"
command -v podman  >/dev/null || brew install podman
command -v kubectl >/dev/null || brew install kubectl
podman --version | tee -a "$SETUP_LOG"

if ! command -v minc >/dev/null; then
  log "Скачивание minc -> $LAB/bin/minc"
  mkdir -p "$LAB/bin"
  curl -fLsS -o "$LAB/bin/minc" https://github.com/minc-org/minc/releases/latest/download/minc_darwin_arm64
  chmod +x "$LAB/bin/minc"
  xattr -d com.apple.quarantine "$LAB/bin/minc" 2>/dev/null || true
fi
minc version 2>&1 | head -3 | tee -a "$SETUP_LOG" || true

# ---------------------------------------------------------------- 2. podman machine
log "podman machine $PM (rootful, ${CPUS} vCPU, ${MEM_MB} MB)"
st=$(machine_state)
if [ "$st" = "absent" ]; then
  podman machine init --cpus "$CPUS" --memory "$MEM_MB" --disk-size "$DISK_GB" --rootful "$PM" 2>&1 | tee -a "$SETUP_LOG"
else
  cur=$(podman machine inspect "$PM" --format '{{.Resources.CPUs}} {{.Resources.Memory}} {{.Rootful}}' 2>/dev/null || true)
  echo "машина уже есть: state=$st cpus/mem/rootful=$cur" | tee -a "$SETUP_LOG"
  if [ "$cur" != "$CPUS $MEM_MB true" ]; then
    [ "$st" = "running" ] && podman machine stop "$PM" 2>&1 | tee -a "$SETUP_LOG"
    podman machine set --cpus "$CPUS" --memory "$MEM_MB" --rootful "$PM" 2>&1 | tee -a "$SETUP_LOG"
  fi
fi
if [ "$(machine_state)" != "running" ]; then
  podman machine start "$PM" 2>&1 | tee -a "$SETUP_LOG"
fi
podman system connection list 2>&1 | tee -a "$SETUP_LOG"
info=$(podman info --format '{{.Host.CgroupsVersion}} rootless={{.Host.Security.Rootless}} cpus={{.Host.CPUs}} mem={{.Host.MemTotal}}')
echo "podman: $info" | tee -a "$SETUP_LOG"
case "$info" in
  v2\ rootless=false*) ;;
  *) die "нужен rootful podman с cgroup v2, получено: $info" ;;
esac

# ---------------------------------------------------------------- 3. MicroShift (minc)
mkdir -p "$LAB/.kube"
status_json() { minc status 2>/dev/null | tr -d ' \n' || true; }
s=$(status_json)
echo "minc status: ${s:-нет кластера}" | tee -a "$SETUP_LOG"
if ! echo "$s" | grep -q '"apiserver":"running"'; then
  if echo "$s" | grep -q '"container"'; then
    log "Кластер есть, но не в порядке — пересоздаю"
    minc delete 2>&1 | tee -a "$SETUP_LOG" || true
  fi
  if lsof -nP -iTCP:6443 -sTCP:LISTEN >/dev/null 2>&1; then
    lsof -nP -iTCP:6443 -sTCP:LISTEN | tee -a "$SETUP_LOG"
    die "порт 6443 уже занят (Kubernetes в Docker Desktop?). MINC публикует API на 127.0.0.1:6443 — освободите порт"
  fi
  log "minc create (первый раз скачивается образ MicroShift ~1-2 GB, 5-15 минут)"
  minc create 2>&1 | tee -a "$SETUP_LOG"
fi
[ -s "$KUBECONFIG" ] || minc generate-kubeconfig 2>&1 | tee -a "$SETUP_LOG"
[ -s "$KUBECONFIG" ] || die "kubeconfig не создан ($KUBECONFIG)"

log "Ожидание Ready узла MicroShift"
ok=0
for i in $(seq 1 60); do
  if kubectl get nodes >/dev/null 2>&1 && \
     kubectl wait node --all --for=condition=Ready --timeout=10s >/dev/null 2>&1; then ok=1; break; fi
  sleep 10
done
[ "$ok" = 1 ] || die "узел не Ready за 10 минут (см. $SETUP_LOG, minc status)"
kubectl get nodes -o wide | tee -a "$SETUP_LOG"
kubectl get pods -A 2>&1 | tee -a "$SETUP_LOG"

# ---------------------------------------------------------------- 4. эксперимент
log "Эксперимент: python3 load_generator.py $*"
CLI_ARG=""
command -v oc >/dev/null && CLI_ARG="--cli oc"
# Фоновые ВМ (Docker Desktop, k3d) отнимают у macOS производительные ядра: vCPU узла уезжают на E-cores
if pgrep -f 'com.docker.krun|com.docker.virtualization|com.docker.hyperkit' >/dev/null 2>&1; then
  warn "запущен Docker Desktop: для чистого замера лучше закрыть его (и k3d) на время эксперимента"
fi
pmset -g batt 2>/dev/null | grep -q "AC Power" || warn "ноутбук не на зарядке: macOS чаще переводит vCPU на E-cores"
rc=0
# caffeinate: не даём macOS усыплять/замораживать процессы ВМ во время замера
caffeinate -i -s python3 "$LAB/load_generator.py" $CLI_ARG "$@" || rc=$?
cp "$SETUP_LOG" "$LAB/results/setup.log" 2>/dev/null || true
tar -czf "$LAB/results.tar.gz" -C "$LAB" results 2>/dev/null || true

if [ "$STOP_AFTER" = "1" ]; then teardown; fi

if [ "$rc" = 0 ]; then
  log "Готово. Результаты: $LAB/results (архив $LAB/results.tar.gz)"
  echo "Кластер оставлен запущенным. Остановить: ./setup_and_run.sh teardown"
else
  die "load_generator.py завершился с кодом $rc — пришлите results/ и setup.log"
fi
