# ЛР5, вариант А: CPU Starvation & CFS Throttling (MicroShift / MINC)

## Файлы

| Файл | Что это |
|---|---|
| qos_manifests.yaml | namespace lab5-qos, ConfigMap с CPU-нагрузкой (fib(20) в цикле), поды Guaranteed 400m/400m, Burstable 150m/600m, BestEffort |
| load_generator.py | весь эксперимент: apply, baseline, stress-ng на узле, recovery, сбор метрик, JSON |
| pack.sh | собирает 4 артефакта в submission/ и lab5_submission.zip |
| template/ | исходные шаблоны отчётов из задания |

## Под ключ (macOS, Apple Silicon)

```sh
cd lab5
./setup_and_run.sh
```

Скрипт сам ставит podman и kubectl (brew), скачивает minc в bin/, создаёт podman machine lab5-minc
(rootful, 4 vCPU, 6 GB), поднимает MicroShift (minc create), ждёт Ready узла и запускает эксперимент.
kubeconfig пишется в lab5/.kube/minc.kubeconfig, ~/.kube/config и Docker Desktop не трогаются.
Первый запуск 15-25 минут (образы), повторный около 6 минут. Лог установки: setup.log.

После прогона: ./setup_and_run.sh teardown (minc delete + остановка машины).

Ниже то же самое вручную.

## 0. Окружение вручную

Нужно меньше 8 ГБ RAM, поэтому Docker Desktop на время лабы лучше закрыть.

```sh
brew install podman kubectl
podman machine init --cpus 4 --memory 6144 --rootful   # 4 vCPU: baseline без конкуренции
podman machine start

curl -LsSf -o minc https://github.com/minc-org/minc/releases/latest/download/minc_darwin_arm64
chmod +x minc && sudo mv minc /usr/local/bin/
minc create
minc status            # ждём {"container": "running", "apiserver": "running"}
minc generate-kubeconfig
kubectl get nodes      # узел Ready
```

Если kubectl get nodes не видит кластер, посмотрите вывод minc generate-kubeconfig: там путь к kubeconfig,
его нужно передать через export KUBECONFIG=путь.

Linux (x86_64): вместо podman machine нужен установленный podman, бинарник minc_linux_amd64, команды minc те же (с sudo, rootful).

Если oc установлен (brew install openshift-cli), скрипт использует его, иначе kubectl.

## 1. Проверка

```sh
cd lab5
python3 load_generator.py --check
```

Должен показать узел Ready и cpu_capacity_m (лучше 4000, то есть 4 ядра).

Скрипт работает только с локальным API server (127.0.0.1 / localhost / 0.0.0.0), чтобы случайно не попасть
в рабочий кластер. Другой контекст: --context ИМЯ.

Если connection refused на 0.0.0.0:ПОРТ, значит кластер не запущен:

```sh
podman machine list            # машина должна быть Running, иначе podman machine start
minc status                    # container и apiserver running, иначе minc create
minc generate-kubeconfig       # после перезапуска порт API другой
oc get nodes
```

## 2. Эксперимент (~5 минут, первый раз плюс скачивание образов)

```sh
python3 load_generator.py
```

Что происходит:

1. oc apply -f qos_manifests.yaml, ожидание Running, проверка qosClass, oc describe pod.
2. Прогрев 20 с, фаза baseline 60 с: узел свободен.
3. Фаза stress 90 с: под stress-ng --cpu (2 x ядер узла), requests = всё свободное CPU узла, limits нет.
   Образ ghcr.io/colinianking/stress-ng скачивается заранее, вне замеров.
4. Фаза recovery 40 с.
5. Сбор: логи подов, cpu.stat (nr_periods, nr_throttled, throttled_usec), снимки CPU узла и подов из kubelet Summary API
   каждые 10 с, events, oc describe pod после нагрузки, итоговые состояния (Running / Evicted / OOMKilled).

Результаты в results/:

- execution_metrics.log: лог с метками START / STOP / SAMPLE / PEAK / THROTTLING / EVENT / RESULT;
- qos_performance_report.json: метрики по подам и фазам, итоговые состояния, проверка иерархии QoS;
- summary.md: сводная таблица;
- raw/: oc describe до и после, логи подов, stress_ng.log, events, узел.

Полезные опции:

```sh
python3 load_generator.py --stress 120 --baseline 90     # длиннее фазы
python3 load_generator.py --python-stress                # если образ stress-ng не скачивается
python3 load_generator.py --keep                         # не удалять поды (для ручного oc describe)
python3 load_generator.py --cleanup                      # удалить всё созданное
```

Если запуск упал, пришлите results/execution_metrics.log и results/raw/.

## 3. После прогона

Скопируйте каталог results/ ко мне, по нему пишется engineering_report.md.
Потом ./pack.sh соберёт submission/ ровно из 4 файлов:
qos_manifests.yaml, execution_metrics.log, qos_performance_report.json, engineering_report.md.

Удалить кластер: minc delete; podman machine stop.
