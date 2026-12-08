#!/usr/bin/env bash
# pack.sh — собирает 4 обязательных артефакта в submission/ и архив lab5_submission.zip
set -euo pipefail
cd "$(dirname "$0")"
R="${1:-results}"
mkdir -p submission
cp qos_manifests.yaml submission/
cp "$R/execution_metrics.log" "$R/qos_performance_report.json" submission/
[ -f engineering_report.md ] && cp engineering_report.md submission/ || echo "WARN: engineering_report.md ещё не написан"
ls -la submission
rm -f lab5_submission.zip
(cd submission && zip -q ../lab5_submission.zip qos_manifests.yaml execution_metrics.log qos_performance_report.json engineering_report.md 2>/dev/null || true)
echo "Архив: $(pwd)/lab5_submission.zip"
