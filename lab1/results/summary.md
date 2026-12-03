# Сводка измерений (сгенерировано 05_summary.sh, 2026-12-03 18:12)

Вариант 3 — Network-bound (iperf3, TCP loopback), лимиты 1 vCPU / 4 GB RAM.
Нагрузка: iperf3 -t 10 c на фазу (Phase 1 — bulk, Phase 2 — сообщения по 1K). Медиана из 3 прогонов.
Время Workload = эквивалентное время передачи 20 GiB bulk + 2 GiB мелкими сообщениями при измеренной скорости.

| Метрика | Baseline (Host, macOS) | ВМ (multipass) | Контейнер (Docker) |
|---|---|---|---|
| Время старта среды (sec) | 0 | cold boot 47.143 (launch с нуля: n/a) | 0.198 |
| Время выполнения Workload (sec) | 3.48 | 4.09 | 3.41 |
| Phase 1 bulk, Gbit/s | 110.42 | 79.50 (-28.0%) | 91.38 (-17.2%) |
| Phase 2 small 1K, Gbit/s | 8.94 | 8.93 (-0.1%) | 11.24 (+25.8%) |
| Overhead по времени Workload (%) | 0% | +17.5% | -2.0% |
| Peak RSS нагрузки | 3 MB | 3 MB | 3 MB |
| Цена среды по RAM (с хоста) | — | процесс гипервизора: 148 MB | docker stats: CPU 92.84%, MEM 9.852MiB / 4GiB |
| Топ-3 syscalls по времени (без wait4 — ожидание bash) | n/a (macOS: нет strace, dtruss блокируется SIP) | pselect6, read, write | pselect6, write, read |
| Топ-3 syscalls по числу | n/a (macOS: нет strace, dtruss блокируется SIP) | write(328158), read(327531), pselect6(327370) | write(48458), read(46792), pselect6(46707) |
| PID процесса виден с Хоста? | Да | Нет (только процесс гипервизора) | Да (из ядра Linux Docker VM; из macOS — нет) |

Сырые значения:
- Host Mbit/s bulk: 101885 110660 110423 | small: 8935 7808 9572 
- VM Mbit/s bulk: 79498 78232 80076 | small: 8927 8791 9050  | boot: 47.429 47.119 47.143 
- Container Mbit/s bulk: 86306 91383 91777 | small: 11307 11131 11238  | start: 0.261 0.198 0.198 0.196 0.223 
