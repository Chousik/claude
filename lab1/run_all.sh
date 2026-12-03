#!/usr/bin/env bash
# run_all.sh — полный прогон лабораторной. HARD=1 ./run_all.sh — вместе с hard track.
set -euo pipefail
cd "$(dirname "$0")"
./00_prereq.sh
./01_host.sh
./02_vm.sh
./03_container.sh
[ "${HARD:-0}" = "1" ] && ./04_hardtrack.sh
./05_summary.sh
tar -czf results2.tar.gz results2
echo "Архив с результатами: $(pwd)/results2.tar.gz"
