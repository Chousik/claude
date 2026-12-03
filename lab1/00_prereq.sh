#!/usr/bin/env bash
# 00_prereq.sh — проверка и установка зависимостей на macOS (Homebrew).
set -euo pipefail
source "$(dirname "$0")/lib.sh"

[ "$(uname -s)" = "Darwin" ] || warn "Скрипты рассчитаны на macOS, у вас $(uname -s)"
command -v brew >/dev/null || die "Нужен Homebrew: https://brew.sh"

log "iperf3 (нагрузка на хосте)"
command -v iperf3 >/dev/null || brew install iperf3
iperf3 --version | head -1

log "multipass (ВМ)"
command -v multipass >/dev/null || brew install --cask multipass
multipass version

log "Docker (контейнер)"
if ! command -v docker >/dev/null; then
  warn "docker не найден. Варианты:
   1) Docker Desktop: brew install --cask docker   (затем запустить Docker.app)
   2) Colima:         brew install colima docker && colima start --cpu 2 --memory 6"
elif ! docker info >/dev/null 2>&1; then
  warn "docker установлен, но демон не запущен (запустите Docker Desktop или 'colima start')"
else
  docker info --format 'Docker VM: CPUs={{.NCPU}} Mem={{.MemTotal}} OS={{.OperatingSystem}}'
  n=$(docker ps -q | wc -l | tr -d ' ')
  [ "$n" -gt 0 ] && warn "Запущено контейнеров: $n. Остановите их (docker ps; docker stop ...) — они грузят ВМ Docker и искажают замеры"
  mem=$(docker info --format '{{.MemTotal}}')
  if [ "$mem" -lt $(( (LIMIT_MEM_GB + 1) * 1024 * 1024 * 1024 )) ]; then
    warn "Docker VM имеет меньше $((LIMIT_MEM_GB+1)) GB RAM — лимит --memory=${LIMIT_MEM_GB}g
   будет фиктивным. Увеличьте память в Docker Desktop → Settings → Resources (или colima start --memory 6)."
  fi
fi

log "Хост"
sw_vers || true
echo "CPU: $(sysctl -n machdep.cpu.brand_string 2>/dev/null) / $(sysctl -n hw.ncpu) cores"
echo "RAM: $(( $(sysctl -n hw.memsize) / 1024 / 1024 / 1024 )) GB"
chmod +x "$LAB_DIR"/*.sh
log "Готово"
