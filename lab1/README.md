# ЛР1: Виртуализация vs Контейнеризация — инструкция по выполнению

**Вариант 3 — Network-bound** (локальный TCP-трафик между двумя процессами через `iperf3`),
**лимиты: 1 vCPU, 4 GB RAM** (нечётный ISU). Платформа: **macOS**, ВМ — **multipass**, контейнер — **Docker**.

## Файлы

| Файл | Назначение |
|---|---|
| `benchmark.sh` | Нагрузка: iperf3 server + client на `127.0.0.1`. Phase 1 — крупные буферы (пропускная способность), Phase 2 — сообщения по 1 KB (много syscalls). Каждая фаза идёт фиксированное время (`iperf3 -t 10`), метрика — скорость (`PHASE1_MBPS`, `PHASE2_MBPS`). Режим фиксированного объёма (`-n`) не используется: iperf3 ловит конец передачи только на границе целой секунды, и время округляется вверх |
| `lib.sh` | Общие параметры (лимиты, число повторов, длительности фаз) |
| `Dockerfile` | Образ `lab1-net` (ubuntu 24.04 + iperf3, strace, procps, time) |
| `00_prereq.sh` | Проверка и установка iperf3, multipass, Docker |
| `01_host.sh` | Этап 1 — Baseline на хосте |
| `02_vm.sh` | Этап 2 — ВМ multipass |
| `03_container.sh` | Этап 3 — контейнер Docker |
| `04_hardtrack.sh` | Hard track: cgroups v2 вручную + throttling + eBPF, nsenter |
| `05_summary.sh` | Сводная таблица → `results/summary.md` |
| `run_all.sh` | Всё подряд + архив `results.tar.gz` |
| `99_cleanup.sh` | Удалить ВМ и образ |

## Подготовка (один раз)

1. Скопируйте папку `lab1` на Mac и откройте Terminal в ней.
2. Нужен [Homebrew](https://brew.sh) и Docker (Docker Desktop **или** Colima).
3. **Docker Desktop → Settings → Resources:** дайте Docker VM ≥ 6 GB RAM, иначе лимит `--memory=4g` будет фиктивным
   (Colima: `colima start --cpu 2 --memory 6`).
4. Закройте тяжёлые приложения, подключите зарядку. Во время замеров не пользуйтесь Mac — это влияет на результат.

```bash
cd lab1
chmod +x *.sh
./00_prereq.sh
```

## Запуск

Целиком (~30–40 минут; первый `multipass launch` скачивает образ Ubuntu):

```bash
HARD=1 ./run_all.sh        # без hard track: ./run_all.sh
```

Или по этапам: `./01_host.sh`, `./02_vm.sh`, `./03_container.sh`, `./04_hardtrack.sh`, `./05_summary.sh`.

Параметры можно переопределить через переменные окружения:
`RUNS=5` (повторы), `DURATION=5` (секунд на фазу, если прогон слишком долгий), `FRESH=1 ./02_vm.sh` (пересоздать ВМ),
`DTRUSS=1 ./01_host.sh` (попытка снять syscalls на macOS, нужен sudo).
`MON_ONLY=1 ./02_vm.sh` (или `03_container.sh`) — переснять только снимки процессов, без замеров времени.

Снимки процессов (`ps`, `top`, `docker top`, `docker stats`) делаются на длинной нагрузке (`MON_DURATION=30` с на фазу):
скрипт ждёт появления клиента iperf3, делает снимки и прерывает нагрузку.

**Для отчёта сделайте скриншоты** терминала после этапов 1–3 (вывод `TIME real=…` и `strace`) и после `05_summary.sh`.

## Что делает каждый этап (команды, которые выполняют скрипты)

### Этап 1 — Host (`01_host.sh`)
```bash
time ./benchmark.sh                                   # ×3, results/host/run_N.txt
/usr/bin/time -l ./benchmark.sh &                     # пиковый RSS
top -l 2 -s 1 -o cpu -n 15                            # аналог `top -b -n 1` в macOS
ps -M -p $(pgrep -d, iperf3)                          # аналог `ps -efL` (потоки)
sudo dtruss -c -f iperf3 -c 127.0.0.1 ...             # аналог strace (только при DTRUSS=1)
```
> В macOS **нет `strace`**, а `dtruss` блокируется System Integrity Protection. Это ограничение
> хоста, и его нужно указать в отчёте. Syscalls Linux снимаются в ВМ и в контейнере.

### Этап 2 — ВМ (`02_vm.sh`)
```bash
multipass launch 24.04 --name lab1-vm --cpus 1 --memory 4G --disk 10G   # время launch
multipass stop lab1-vm; multipass start lab1-vm                          # cold boot ×3
multipass transfer benchmark.sh lab1-vm:/home/ubuntu/
multipass exec lab1-vm -- bash -c 'time bash ~/benchmark.sh'             # ×3
multipass exec lab1-vm -- ps -efL > process_dump_vm_inside.txt          # во время нагрузки
ps -axo pid,%cpu,rss,comm | grep qemu                                    # с хоста видна только ВМ
multipass exec lab1-vm -- strace -f -c -o strace_vm.txt bash ~/benchmark.sh
```

### Этап 3 — Контейнер (`03_container.sh`)
```bash
docker build -t lab1-net - < Dockerfile
docker run --rm --cpus=1.0 --memory=4g lab1-net true                     # время старта ×5
docker run --rm --cpus=1.0 --memory=4g -v $(pwd):/app:ro lab1-net bash -c 'time bash /app/benchmark.sh'
docker top lab1-bench; docker stats --no-stream lab1-bench               # во время нагрузки
docker run --rm --pid=host lab1-net ps -efL | grep -E 'benchmark|iperf3' # > process_dump_container_from_host.txt
ps auxww | grep iperf3                                                    # macOS: процесса НЕТ
docker run --rm --privileged --cpus=1.0 --memory=4g -v $(pwd):/app:ro lab1-net strace -f -c bash /app/benchmark.sh
```
> **Важная особенность macOS:** ядро macOS не умеет запускать Linux-контейнеры, поэтому Docker Desktop
> или Colima держит их внутри скрытой Linux-VM. Поэтому `ps aux | grep benchmark` в macOS процесс **не
> найдёт**. Настоящий «хост» контейнера — ядро этой VM. Его PID-namespace мы смотрим через
> `docker run --pid=host`, и там процессы контейнера видны как обычные процессы. Это и есть суть
> эксперимента 3.1.

### Hard track (`04_hardtrack.sh`)
- **cgroups v2 без Docker** (внутри ВМ): создаётся `/sys/fs/cgroup/lab1`, задаётся `cpu.max = 20000 100000` (20% CPU)
  и `memory.max = 4G`, нагрузка помещается в группу через `cgroup.procs`. До и после снимается `cpu.stat`
  (`nr_throttled`, `throttled_usec`).
- **eBPF:** `bpftrace` считает syscalls процессов `iperf3` через tracepoints.
- **nsenter:** запускается контейнер `iperf3 -s`, по его PID из `docker inspect` выполняется
  `nsenter -t PID -p -n -m -u` (из привилегированного контейнера с `--pid=host`), затем `hostname`, `ps -ef`, `ip addr`, `ss -ltnp`.
  Так мы попадаем в namespaces контейнера без `docker exec`.

## Результаты

```
results/
├── host/       run_*.txt, monitored_run.txt, top_host.txt, process_dump_host.txt, dtruss_host.txt
├── vm/         launch_time.txt, boot_times.txt, run_*.txt, process_dump_vm_inside.txt,
│               host_view_of_vm.txt, strace_vm.txt, sysinfo.txt
├── container/  start_times.txt, run_*.txt, docker_top*.txt, docker_stats.txt,
│               process_dump_container_from_host.txt, macos_view_of_container.txt, strace_container.txt
├── hard/       cgroup_v2_throttling.txt, nsenter.txt
└── summary.md  черновик сравнительной таблицы
```

Когда всё отработает, положите `results/` (или `results.tar.gz`) в `lab1/` рядом со скриптами.
Отчёт (`REPORT.md`) с таблицей, mermaid-диаграммами, разбором «ловушки» (Этап 4) и сценариями (Этап 5) будет написан по этим данным.

## Методологические замечания (учитываются в отчёте)
- Хост macOS нельзя ограничить до 1 CPU, поэтому baseline работает на всех ядрах. Клиент и сервер iperf3
  там идут на разных ядрах, а в ВМ и контейнере делят один vCPU. Часть «overhead» — это эффект лимита,
  а не виртуализации.
- Хост — macOS/XNU, а ВМ и контейнер — Linux. Сетевые стеки разные.
- Docker на macOS = контейнер **внутри VM**. Его overhead — «VM + контейнер», а не «чистый» контейнер.
- Под `strace` используются короткие фазы (`STRACE_DURATION=3` с): трассировка замедляет каждый syscall,
  поэтому эти прогоны нужны только для профиля вызовов, не для времени.
- Каждый замер повторяется 3 раза, в таблицу идёт медиана.
