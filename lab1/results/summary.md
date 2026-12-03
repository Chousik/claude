# Сводка измерений (сгенерировано 05_summary.sh, 2026-12-03 17:56)

Вариант 3 — Network-bound (iperf3, TCP loopback), лимиты 1 vCPU / 4 GB RAM.
Объём: Phase 1 = 20G bulk, Phase 2 = 2G сообщениями по 1K. Медиана из 3 прогонов.

| Метрика | Baseline (Host, macOS) | ВМ (multipass) | Контейнер (Docker) |
|---|---|---|---|
| Время старта среды (sec) | 0 | cold boot 47.099 (launch с нуля: n/a) | 0.197 |
| Время выполнения Workload (sec) | 4.033 | 6.014 | 4.011 |
| Phase 1 bulk: время / Gbit/s | 2.018 / 85.13 | 3.008 / 57.11 | 2.006 / 85.64 |
| Phase 2 small: время / Gbit/s | 2.017 / 8.52 | 3.006 / 5.72 | 2.005 / 8.57 |
| Overhead по времени (%) | 0% | +49.1% | -0.5% |
| Peak RSS нагрузки | 3 MB | 3 MB | 3 MB |
| Цена среды по RAM (с хоста) | — | процесс гипервизора: 275 MB | docker stats: CPU 93.78%, MEM 3.582MiB / 4GiB |
| Топ-3 syscalls по времени (без wait4 — ожидание bash) | n/a (macOS: нет strace, dtruss блокируется SIP) | pselect6, read, write | pselect6, write, read |
| Топ-3 syscalls по числу | n/a (macOS: нет strace, dtruss блокируется SIP) | read(221393), pselect6(221260), write(221255) | read(223065), pselect6(223028), write(221268) |
| PID процесса виден с Хоста? | Да | Нет (только процесс гипервизора) | Да (из ядра Linux Docker VM; из macOS — нет) |

Сырые значения:
- Host WORKLOAD: 4.036 4.033 4.033 
- VM WORKLOAD: 6.014 6.017 6.012  | boot: 47.099 47.048 47.715 
- Container WORKLOAD: 4.047 4.010 4.011  | start: 0.341 0.208 0.197 0.190 0.191 
