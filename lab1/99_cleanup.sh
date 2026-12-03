#!/usr/bin/env bash
# 99_cleanup.sh — удалить ВМ и образ после сдачи (results/ не трогает).
set -uo pipefail
source "$(dirname "$0")/lib.sh"
multipass delete --purge "$VM_NAME" && echo "ВМ $VM_NAME удалена"
docker rm -f lab1-bench lab1-ns >/dev/null 2>&1
docker rmi "$IMAGE" && echo "Образ $IMAGE удалён"
