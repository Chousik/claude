#!/usr/bin/env python3
"""
ЛР5, вариант А: CPU Starvation & CFS Throttling Analysis (MicroShift / MINC).

Сценарий эксперимента (все шаги логируются в execution_metrics.log):
  1. Разворачивает qos_manifests.yaml (Guaranteed / Burstable / BestEffort).
     В каждом поде одинаковая CPU-нагрузка: рекурсивный fib(20) в бесконечном цикле.
     Под раз в секунду печатает счётчик операций и cpu.stat своего cgroup.
  2. Фаза baseline: узел свободен, поды работают сами по себе.
  3. Фаза stress: на узле запускается stress-ng --cpu (2 x число ядер узла),
     под с requests = всё свободное CPU узла и без limits. Это «шумный сосед»,
     который отнимает у подов всё процессорное время сверх их гарантий.
  4. Фаза recovery: стресс снят, поды восстанавливаются.
  5. По логам подов считает для каждой фазы: скорость (оп/с), CPU (ядер),
     nr_throttled / nr_periods, время троттлинга, максимальную паузу (голодание).
  6. Сохраняет oc describe pod, events, итоговые состояния (Running / Evicted / OOMKilled)
     и пишет qos_performance_report.json.

Только стандартная библиотека Python 3.8+. Нужен oc или kubectl с доступом к кластеру.

  python3 load_generator.py                # полный прогон (~5 минут + скачивание образов)
  python3 load_generator.py --check        # только проверка кластера
  python3 load_generator.py --cleanup      # удалить всё, что создаёт скрипт
"""
import argparse
import datetime
import json
import logging
import os
import shutil
import statistics
import subprocess
import sys
import time

LAB = os.path.dirname(os.path.abspath(__file__))
NS = "lab5-qos"
NS_STRESS = "lab5-stress"
PODS = [
    ("qos-guaranteed-pod", "Guaranteed"),
    ("qos-burstable-pod", "Burstable"),
    ("qos-besteffort-pod", "BestEffort"),
]
SHORT = {"qos-guaranteed-pod": "G", "qos-burstable-pod": "B", "qos-besteffort-pod": "BE"}
FIB_N = 20
TASK_OPS = 1000         # 1 «задача» = 1000 вызовов fib(20) (~0.5 c на целом ядре); avg_task_duration_sec = TASK_OPS / (оп/с)
SAMPLE_SEC = 10         # период снимков во время фаз
RAMP_SEC = 5            # разгон stress-ng перед началом окна замера
SEC_CTX = {
    # явный непривилегированный UID: проходит и SCC OpenShift/MicroShift, и Pod Security "restricted"
    "runAsNonRoot": True,
    "runAsUser": 1001,
    "allowPrivilegeEscalation": False,
    "capabilities": {"drop": ["ALL"]},
    "seccompProfile": {"type": "RuntimeDefault"},
}

CLI = "kubectl"
CTX = []                # ["--context", имя], если задан --context
log = logging.getLogger("lab5")


# ---------------------------------------------------------------- утилиты
def setup_logging(out_dir):
    log.setLevel(logging.INFO)
    fmt = logging.Formatter("%(asctime)s [%(levelname)s] %(message)s")
    fh = logging.FileHandler(os.path.join(out_dir, "execution_metrics.log"), mode="w", encoding="utf-8")
    fh.setFormatter(fmt)
    sh = logging.StreamHandler(sys.stdout)
    sh.setFormatter(logging.Formatter("%(asctime)s %(message)s", "%H:%M:%S"))
    log.addHandler(fh)
    log.addHandler(sh)


def k(args, check=True, timeout=180, stdin=None):
    """Вызов oc/kubectl, возвращает stdout."""
    try:
        p = subprocess.run([CLI] + CTX + args, input=stdin, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                           universal_newlines=True, timeout=timeout)
    except subprocess.TimeoutExpired:
        if check:
            raise RuntimeError("timeout: %s %s" % (CLI, " ".join(args)))
        return ""
    if check and p.returncode != 0:
        raise RuntimeError("%s %s\n%s" % (CLI, " ".join(args), p.stderr.strip()))
    return p.stdout


def cluster_guard(force):
    """Не даём случайно запустить эксперимент в чужом (рабочем) кластере."""
    ctx = k(["config", "current-context"], check=False).strip() if not CTX else CTX[1]
    server = k(["config", "view", "--minify", "-o", "jsonpath={.clusters[0].cluster.server}"],
               check=False).strip()
    print("kubeconfig context: %s, API server: %s" % (ctx or "?", server or "?"))
    local = any(h in server for h in ("127.0.0.1", "localhost", "0.0.0.0", "[::1]", "api.crc.testing"))
    if not local and not force:
        sys.exit("API server %s не похож на локальный MicroShift/MINC.\n"
                 "Переключитесь на контекст MINC (oc config use-context ...) или передайте --context ИМЯ.\n"
                 "Если это точно ваш тестовый кластер: --force" % server)
    try:
        k(["get", "--raw", "/readyz"], timeout=20)
    except RuntimeError as e:
        last = str(e).strip().splitlines()[-1]
        sys.exit("Кластер недоступен (%s): %s\n"
                 "Проверьте: podman machine list (машина Running), minc status (container и apiserver running).\n"
                 "После перезапуска MINC порт API меняется: заново minc generate-kubeconfig." % (server, last))


def kj(args, **kw):
    return json.loads(k(args + ["-o", "json"], **kw))


def cpu_m(q):
    """Kubernetes CPU quantity -> милликоры."""
    if q is None or q == "":
        return 0.0
    q = str(q)
    if q.endswith("n"):
        return float(q[:-1]) / 1e6
    if q.endswith("u"):
        return float(q[:-1]) / 1e3
    if q.endswith("m"):
        return float(q[:-1])
    return float(q) * 1000


def mem_mi(q):
    if not q:
        return 0.0
    q = str(q)
    units = {"Ki": 1 / 1024, "Mi": 1, "Gi": 1024, "Ti": 1024 * 1024, "k": 1e3 / 2 ** 20, "M": 1e6 / 2 ** 20,
             "G": 1e9 / 2 ** 20}
    for u, m in units.items():
        if q.endswith(u):
            return float(q[:-len(u)]) * m
    return float(q) / 2 ** 20


def write(path, text):
    with open(path, "w", encoding="utf-8") as f:
        f.write(text)


def pod_clock_offset():
    """Смещение часов узла относительно хоста (pod_time - host_time), c."""
    best = None
    for _ in range(3):
        h0 = time.time()
        out = k(["exec", "-n", NS, "qos-guaranteed-pod", "--", "date", "+%s.%N"], check=False, timeout=30)
        h1 = time.time()
        try:
            t = float(out.strip())
        except ValueError:
            continue
        rtt = h1 - h0
        if best is None or rtt < best[1]:
            best = (t - (h0 + h1) / 2, rtt)
    return best if best else (0.0, -1)


# ---------------------------------------------------------------- кластер
def node_info():
    nodes = kj(["get", "nodes"])["items"]
    if not nodes:
        raise RuntimeError("в кластере нет узлов")
    n = nodes[0]
    ready = [c["status"] for c in n["status"]["conditions"] if c["type"] == "Ready"]
    ni = n["status"].get("nodeInfo", {})
    return {
        "name": n["metadata"]["name"],
        "ready": ready == ["True"],
        "cpu_capacity_m": cpu_m(n["status"]["capacity"]["cpu"]),
        "cpu_allocatable_m": cpu_m(n["status"]["allocatable"]["cpu"]),
        "memory_capacity_mi": round(mem_mi(n["status"]["capacity"]["memory"])),
        "memory_allocatable_mi": round(mem_mi(n["status"]["allocatable"]["memory"])),
        "kubelet": ni.get("kubeletVersion"),
        "os_image": ni.get("osImage"),
        "kernel": ni.get("kernelVersion"),
        "container_runtime": ni.get("containerRuntimeVersion"),
        "nodes_total": len(nodes),
    }


def node_conditions(node):
    n = kj(["get", "node", node])
    return {c["type"]: c["status"] for c in n["status"]["conditions"]}


def requested_cpu_on_node(node):
    pods = kj(["get", "pods", "-A", "--field-selector", "spec.nodeName=" + node], timeout=60)["items"]
    total = 0.0
    for p in pods:
        if p["status"].get("phase") in ("Succeeded", "Failed"):
            continue
        for c in p["spec"].get("containers", []):
            total += cpu_m(c.get("resources", {}).get("requests", {}).get("cpu"))
    return total


def stats_summary(node):
    """Kubelet Summary API (работает без metrics-server): CPU узла и подов в милликорах."""
    out = k(["get", "--raw", "/api/v1/nodes/%s/proxy/stats/summary" % node], check=False, timeout=30)
    try:
        d = json.loads(out)
    except ValueError:
        return None
    res = {"node_m": d.get("node", {}).get("cpu", {}).get("usageNanoCores", 0) / 1e6, "pods": {}}
    for p in d.get("pods", []):
        name = p["podRef"]["name"]
        if p["podRef"]["namespace"] in (NS, NS_STRESS):
            res["pods"][name] = (p.get("cpu") or {}).get("usageNanoCores", 0) / 1e6
    return res


def wait_phase(ns, pod, phases, timeout):
    t_end = time.time() + timeout
    ph = ""
    while time.time() < t_end:
        ph = k(["get", "pod", pod, "-n", ns, "-o", "jsonpath={.status.phase}"], check=False, timeout=30).strip()
        if ph in phases:
            return ph
        time.sleep(2)
    return ph


def delete_ns(ns, wait=True):
    k(["delete", "namespace", ns, "--ignore-not-found", "--wait=%s" % ("true" if wait else "false")],
      check=False, timeout=300)


# ---------------------------------------------------------------- stress-ng
def stress_pod(name, image, workers, seconds, req_m, python_fallback=False):
    if python_fallback:
        code = ("import multiprocessing as m,time\n"
                "def burn(t):\n"
                "  e=time.time()+t\n"
                "  while time.time()<e: pass\n"
                "ps=[m.Process(target=burn,args=(%d,)) for _ in range(%d)]\n"
                "[p.start() for p in ps]; [p.join() for p in ps]\n"
                "print('python cpu burner: %d workers, %d s')\n") % (seconds, workers, workers, seconds)
        container = {"name": "stress", "image": "docker.io/library/python:3.12-slim",
                     "command": ["python3", "-c", code]}
    else:
        container = {"name": "stress", "image": image,
                     "args": ["--cpu", str(workers), "--timeout", "%ds" % seconds, "--metrics-brief",
                              "--temp-path", "/tmp"],
                     "volumeMounts": [{"name": "tmp", "mountPath": "/tmp"}]}
    res = {"requests": {"memory": "64Mi"}}
    if req_m > 0:
        res["requests"]["cpu"] = "%dm" % req_m
    container["resources"] = res
    container["securityContext"] = SEC_CTX
    return {
        "apiVersion": "v1", "kind": "Pod",
        "metadata": {"name": name, "namespace": NS_STRESS, "labels": {"app": "lab5-stress"}},
        "spec": {"restartPolicy": "Never", "containers": [container],
                 "volumes": [{"name": "tmp", "emptyDir": {}}]},
    }


def apply_obj(obj):
    k(["apply", "-f", "-"], stdin=json.dumps(obj))


# ---------------------------------------------------------------- анализ логов
def parse_worker_log(text):
    rows, header = [], ""
    for line in text.splitlines():
        if line.startswith("START"):
            header = line
        if not line.startswith("METRIC"):
            continue
        d = {}
        for kv in line.split()[1:]:
            a, _, b = kv.partition("=")
            try:
                d[a] = float(b)
            except ValueError:
                pass
        if "t" in d and "ops" in d:
            rows.append(d)
    rows.sort(key=lambda r: r["t"])
    return header, rows


def window_stats(rows, t0, t1):
    """Метрики пода в окне [t0, t1] (время узла)."""
    if not rows:
        return None
    before = [r for r in rows if r["t"] <= t0]
    a = before[-1] if before else rows[0]
    upto = [r for r in rows if r["t"] <= t1]
    b = upto[-1] if upto else a
    win = t1 - t0
    inside = [r for r in rows if t0 <= r["t"] <= t1]
    # самая длинная пауза между отчётами пода (под не получал CPU)
    pts = [t0] + [r["t"] for r in inside] + [t1]
    max_gap = max(pts[i + 1] - pts[i] for i in range(len(pts) - 1))
    # посекундные ряды: скорость (оп/с) и доля ядра (по cgroup usage_usec)
    inst, cores, stall = [], [], 0.0
    for i in range(1, len(inside)):
        dt = inside[i]["t"] - inside[i - 1]["t"]
        if dt > 0:
            inst.append((inside[i]["ops"] - inside[i - 1]["ops"]) / dt)
            cores.append((inside[i].get("usage_usec", 0) - inside[i - 1].get("usage_usec", 0)) / 1e6 / dt)
        if dt > 1.5:
            stall += dt - 1.0
    ops = max(0.0, b["ops"] - a["ops"])
    rate = ops / win if win > 0 else 0.0
    periods = b.get("nr_periods", 0) - a.get("nr_periods", 0)
    thr = b.get("nr_throttled", 0) - a.get("nr_throttled", 0)
    res = {
        "window_sec": round(win, 1),
        "samples": len(inside),
        "ops": int(ops),
        "ops_per_sec": round(rate, 2),
        "avg_task_duration_sec": round(TASK_OPS / statistics.median(inst), 2) if inst and statistics.median(inst) > 0
        else (round(TASK_OPS / rate, 2) if rate > 0 else None),
        "cpu_cores": round((b.get("usage_usec", 0) - a.get("usage_usec", 0)) / 1e6 / win, 3) if win > 0 else 0,
        "nr_periods": int(periods),
        "nr_throttled": int(thr),
        "throttled_ratio_pct": round(100.0 * thr / periods, 1) if periods > 0 else 0.0,
        "throttled_sec": round((b.get("throttled_usec", 0) - a.get("throttled_usec", 0)) / 1e6, 2),
        "max_stall_sec": round(max_gap, 1),
        "stall_total_sec": round(stall, 1),
        # медианы по секундам устойчивы к паузам ВМ (macOS иногда замораживает vCPU на несколько секунд)
        "cpu_cores_median": round(statistics.median(cores), 3) if cores else 0.0,
        "ops_per_sec_median": round(statistics.median(inst), 1) if inst else 0.0,
        # оп. на 1 CPU-секунду: скорость ядра, на котором macOS исполняет vCPU (P-core ~2200, E-core ~600)
        "ops_per_cpu_sec": round(ops / ((b.get("usage_usec", 0) - a.get("usage_usec", 0)) / 1e6), 0)
        if b.get("usage_usec", 0) > a.get("usage_usec", 0) else None,
        "rate_cv_pct": round(100 * statistics.pstdev(inst) / statistics.mean(inst), 1)
        if len(inst) > 2 and statistics.mean(inst) > 0 else None,
    }
    return res


def pod_final_state(p):
    st = p.get("status", {})
    cs = (st.get("containerStatuses") or [{}])[0]
    restarts = cs.get("restartCount", 0)
    last_reason = ((cs.get("lastState") or {}).get("terminated") or {}).get("reason")
    cur_term = ((cs.get("state") or {}).get("terminated") or {}).get("reason")
    oom = "OOMKilled" in (last_reason, cur_term)
    if st.get("reason") == "Evicted":
        state = "Evicted"
    elif cur_term:
        state = cur_term
    else:
        state = st.get("phase", "Unknown")
    return state, oom, restarts, last_reason


def resources_config(spec_res):
    req, lim = spec_res.get("requests", {}), spec_res.get("limits", {})
    return {
        "cpu_request": req.get("cpu", "None"),
        "cpu_limit": lim.get("cpu", "None"),
        "memory_request": req.get("memory", "None"),
        "memory_limit": lim.get("memory", "None"),
    }


# ---------------------------------------------------------------- основной сценарий
class Experiment:
    def __init__(self, a):
        self.a = a
        self.out = os.path.abspath(a.out)
        self.raw = os.path.join(self.out, "raw")
        self.samples = []      # снимки Summary API
        self.phases = {}       # имя -> (host_t0, host_t1)
        self.seen_events = set()
        self.stress = {}

    # -- снимки во время фазы
    def observe(self, phase, seconds):
        t_end = time.time() + seconds
        while True:
            left = t_end - time.time()
            if left <= 0:
                break
            time.sleep(min(SAMPLE_SEC, left))
            s = stats_summary(self.node["name"])
            if s:
                s.update({"phase": phase, "host_t": round(time.time(), 3)})
                self.samples.append(s)
                pods = " ".join("%s=%.0fm" % (SHORT.get(n, n), v) for n, v in sorted(s["pods"].items()))
                log.info("SAMPLE phase=%s node_cpu=%.0fm/%.0fm %s", phase, s["node_m"],
                         self.node["cpu_capacity_m"], pods)
            self.check_pods(phase)

    def check_pods(self, phase):
        try:
            items = kj(["get", "pods", "-n", NS], timeout=30)["items"]
        except Exception:
            return
        for p in items:
            state, oom, restarts, last = pod_final_state(p)
            if state == "Evicted":
                log.warning("EVICTION: pod=%s phase=%s message=%s", p["metadata"]["name"], phase,
                            p["status"].get("message"))
            if oom or restarts:
                log.warning("OOM_EVENT/RESTART: pod=%s restarts=%s last_reason=%s", p["metadata"]["name"],
                            restarts, last)
        self.log_events()

    def log_events(self):
        for ns in (NS, NS_STRESS):
            try:
                ev = kj(["get", "events", "-n", ns], timeout=30)["items"]
            except Exception:
                continue
            for e in ev:
                uid = e["metadata"].get("uid")
                if uid in self.seen_events:
                    continue
                self.seen_events.add(uid)
                lvl = logging.WARNING if e.get("type") == "Warning" else logging.INFO
                log.log(lvl, "EVENT ns=%s %s/%s reason=%s: %s", ns, e["involvedObject"].get("kind"),
                        e["involvedObject"].get("name"), e.get("reason"), (e.get("message") or "").strip())

    def describe(self, fname, title):
        txt = k(["describe", "pod", "-n", NS], check=False, timeout=60)
        write(os.path.join(self.raw, fname), txt)
        log.info("oc describe pod (%s) -> raw/%s", title, fname)
        pod, sect = None, ""
        for line in txt.splitlines():
            s = line.strip()
            if line.startswith("Name:"):
                pod = s.split()[-1]
            if s in ("Limits:", "Requests:"):
                sect = s[:-1] + " "
            elif any(s.startswith(x) for x in ("QoS Class:", "Status:", "Restart Count:", "Reason:", "State:")):
                log.info("DESCRIBE %s | %s", pod, " ".join(s.split()))
            elif s.startswith(("cpu:", "memory:")) and sect:
                log.info("DESCRIBE %s | %s%s", pod, sect, " ".join(s.split()))
            elif not s.startswith(("cpu:", "memory:")):
                sect = ""

    def run(self):
        a = self.a
        os.makedirs(self.raw, exist_ok=True)
        log.info("START: Lab 5 variant A (CPU Starvation & CFS Throttling) experiment started")
        log.info("CLI: %s", CLI)
        self.node = node_info()
        log.info("NODE: %s", json.dumps(self.node, ensure_ascii=False))
        write(os.path.join(self.raw, "node_describe.txt"),
              k(["describe", "node", self.node["name"]], check=False))
        if not self.node["ready"]:
            raise RuntimeError("узел не Ready")
        if self.node["cpu_capacity_m"] < 3000:
            log.warning("У узла %.0f CPU. Для наглядности лучше >= 3-4 vCPU (baseline тогда без конкуренции)",
                        self.node["cpu_capacity_m"] / 1000)

        # 1. Развёртывание
        log.info("Очистка предыдущего прогона (namespaces %s, %s)", NS, NS_STRESS)
        delete_ns(NS)
        delete_ns(NS_STRESS)
        log.info("START: oc apply -f qos_manifests.yaml")
        log.info("%s", k(["apply", "-f", os.path.join(LAB, "qos_manifests.yaml")]).strip().replace("\n", "; "))
        log.info("Ожидание Ready (первый раз скачивается образ python:3.12-slim)")
        out = k(["wait", "--for=condition=Ready", "pod", "-l", "app=lab5-qos", "-n", NS,
                 "--timeout=%ds" % a.ready_timeout], check=False, timeout=a.ready_timeout + 30)
        log.info("%s", out.strip().replace("\n", "; "))
        pods = {p["metadata"]["name"]: p for p in kj(["get", "pods", "-n", NS])["items"]}
        for name, expected in PODS:
            p = pods.get(name)
            if not p or p["status"].get("phase") != "Running":
                self.describe("describe_failed.txt", "ошибка")
                raise RuntimeError("под %s не Running, см. raw/describe_failed.txt" % name)
            qc = p["status"].get("qosClass")
            log.info("POD %s phase=Running qosClass=%s (ожидался %s)%s", name, qc, expected,
                     "" if qc == expected else "  <-- НЕ СОВПАДАЕТ")
        write(os.path.join(self.raw, "get_pods_wide.txt"), k(["get", "pods", "-n", NS, "-o", "wide"]))
        self.describe("describe_before.txt", "до нагрузки")

        off1 = pod_clock_offset()
        log.info("Смещение часов узла относительно хоста: %.3f c (rtt %.3f c)", off1[0], off1[1])

        alloc = self.node["cpu_allocatable_m"]
        requested = requested_cpu_on_node(self.node["name"])
        free = alloc - requested
        workers = a.stress_workers or max(2, int(round(self.node["cpu_capacity_m"] / 1000)) * 2)
        req_m = int(free - 100) if free >= 200 else 0
        log.info("CPU узла: allocatable=%.0fm, requests всех подов=%.0fm, свободно=%.0fm", alloc, requested, free)

        # 2. Подготовка stress-ng (скачивание образа заранее, вне замеров)
        k(["create", "namespace", NS_STRESS], check=False)
        fallback = a.python_stress
        if not fallback:
            log.info("Скачивание образа %s (пробный запуск stress-ng)", a.stress_image)
            apply_obj(stress_pod("stress-prepull", a.stress_image, 1, 2, 0))
            ph = wait_phase(NS_STRESS, "stress-prepull", ("Succeeded", "Failed"), a.ready_timeout)
            log.info("stress-prepull: %s; %s", ph,
                     k(["logs", "-n", NS_STRESS, "stress-prepull"], check=False, timeout=30).strip()[-300:])
            if ph != "Succeeded":
                log.warning("stress-ng образ не запустился (%s), используется Python CPU burner", ph or "timeout")
                write(os.path.join(self.raw, "stress_prepull_describe.txt"),
                      k(["describe", "pod", "-n", NS_STRESS, "stress-prepull"], check=False))
                fallback = True
            k(["delete", "pod", "-n", NS_STRESS, "stress-prepull", "--ignore-not-found", "--wait=false"], check=False)
        if fallback:
            apply_obj(stress_pod("stress-prepull-py", "", 1, 1, 0, python_fallback=True))
            wait_phase(NS_STRESS, "stress-prepull-py", ("Succeeded", "Failed"), a.ready_timeout)
            k(["delete", "pod", "-n", NS_STRESS, "stress-prepull-py", "--ignore-not-found", "--wait=false"],
              check=False)

        # 3. Фазы
        log.info("Прогрев %d c", a.warmup)
        time.sleep(a.warmup)

        log.info("START: phase=baseline (%d c, узел без внешней нагрузки)", a.baseline)
        t0 = time.time()
        self.observe("baseline", a.baseline)
        self.phases["baseline"] = (t0, time.time())
        log.info("STOP: phase=baseline")

        tool = "python cpu burner" if fallback else "stress-ng --cpu %d" % workers
        stress_secs = RAMP_SEC + a.stress + 5
        log.info("START: CPU stress test initiated: %s, timeout %d c, requests.cpu=%s, limits нет",
                 tool, stress_secs, "%dm" % req_m if req_m else "нет")
        apply_obj(stress_pod("node-cpu-stress", a.stress_image, workers, stress_secs, req_m,
                             python_fallback=fallback))
        ph = wait_phase(NS_STRESS, "node-cpu-stress", ("Running", "Succeeded", "Failed"), 120)
        if ph != "Running":
            raise RuntimeError("stress-под не запустился: %s" % ph)
        st_qos = k(["get", "pod", "-n", NS_STRESS, "node-cpu-stress", "-o", "jsonpath={.status.qosClass}"],
                   check=False).strip()
        self.stress = {"tool": tool, "workers": workers, "requests_cpu_m": req_m, "qos_class": st_qos,
                       "image": "python:3.12-slim" if fallback else a.stress_image}
        log.info("stress-под Running (qosClass=%s), разгон %d c", st_qos, RAMP_SEC)
        time.sleep(RAMP_SEC)
        log.info("START: phase=stress (%d c)", a.stress)
        t0 = time.time()
        self.observe("stress", a.stress)
        self.phases["stress"] = (t0, time.time())
        log.info("STOP: phase=stress")
        ph = wait_phase(NS_STRESS, "node-cpu-stress", ("Succeeded", "Failed"), 60)
        slog = k(["logs", "-n", NS_STRESS, "node-cpu-stress"], check=False, timeout=30)
        write(os.path.join(self.raw, "stress_ng.log"), slog)
        for line in slog.strip().splitlines()[-6:]:
            log.info("STRESS-NG | %s", line.strip())
        log.info("STOP: CPU stress test completed (pod %s)", ph)
        k(["delete", "pod", "-n", NS_STRESS, "node-cpu-stress", "--ignore-not-found", "--wait=true"],
          check=False, timeout=120)

        time.sleep(5)
        log.info("START: phase=recovery (%d c)", a.recovery)
        t0 = time.time()
        self.observe("recovery", a.recovery)
        self.phases["recovery"] = (t0, time.time())
        log.info("STOP: phase=recovery")
        time.sleep(2)

        off2 = pod_clock_offset()
        offset = (off1[0] + off2[0]) / 2
        log.info("Смещение часов в конце: %.3f c, используется %.3f c", off2[0], offset)

        # 4. Сбор результатов
        self.collect(offset)
        log.info("STOP: Lab 5 workload execution finished successfully")

    def collect(self, offset):
        self.describe("describe_after.txt", "после нагрузки")
        write(os.path.join(self.raw, "events.txt"),
              k(["get", "events", "-n", NS, "--sort-by=.lastTimestamp"], check=False) + "\n" +
              k(["get", "events", "-n", NS_STRESS, "--sort-by=.lastTimestamp"], check=False))
        self.log_events()
        with open(os.path.join(self.raw, "summary_api_samples.jsonl"), "w") as f:
            for s in self.samples:
                f.write(json.dumps(s) + "\n")
        cond = node_conditions(self.node["name"])
        log.info("NODE CONDITIONS: %s", cond)

        pods = {p["metadata"]["name"]: p for p in kj(["get", "pods", "-n", NS])["items"]}
        results = []
        table = []
        for name, expected in PODS:
            p = pods.get(name, {})
            text = k(["logs", "-n", NS, name], check=False, timeout=60)
            state, oom, restarts, last = pod_final_state(p) if p else ("Absent", False, 0, None)
            if restarts:
                text = k(["logs", "-n", NS, name, "--previous"], check=False, timeout=60) + "\n" + text
            write(os.path.join(self.raw, "%s.log" % name), text)
            header, rows = parse_worker_log(text)
            log.info("WORKER %s | %s", name, header)
            per = {}
            for ph, (h0, h1) in self.phases.items():
                per[ph] = window_stats(rows, h0 + offset, h1 + offset)
            b, s = per.get("baseline"), per.get("stress")
            degr = None
            if b and s and b["cpu_cores_median"] > 0:
                degr = round(100 * (1 - s["cpu_cores_median"] / b["cpu_cores_median"]), 1)
            thr_total = sum((per[x] or {}).get("nr_throttled", 0) for x in per)
            res_cfg = resources_config(((p.get("spec") or {}).get("containers") or [{}])[0].get("resources", {}))
            results.append({
                "pod_name": name,
                "qos_class": (p.get("status") or {}).get("qosClass", expected),
                "resources_config": res_cfg,
                "final_state": state,
                "restart_count": restarts,
                "execution_metrics": {
                    "avg_task_duration_sec": (s or {}).get("avg_task_duration_sec"),
                    "avg_task_duration_baseline_sec": (b or {}).get("avg_task_duration_sec"),
                    "performance_degradation_pct": degr,
                    "oom_killed": oom,
                    "evicted": state == "Evicted",
                    "throttling_observed": thr_total > 0,
                    "starvation_observed": bool(s and (s["max_stall_sec"] >= 3 or (degr or 0) >= 50)),
                    "phases": per,
                },
            })
            for ph in ("baseline", "stress", "recovery"):
                m = per.get(ph)
                if not m:
                    continue
                log.info("THROTTLING: pod=%s phase=%s cpu=%.3f cores (median %.3f) ops/s=%.1f (median %.1f) "
                         "nr_throttled=%d/%d (%.1f%%) throttled=%.1fs ops_per_cpu_sec=%s vm_stall=%.1fs",
                         name, ph, m["cpu_cores"], m["cpu_cores_median"], m["ops_per_sec"],
                         m["ops_per_sec_median"], m["nr_throttled"], m["nr_periods"], m["throttled_ratio_pct"],
                         m["throttled_sec"], m["ops_per_cpu_sec"], m["stall_total_sec"])
                table.append((SHORT[name], ph, m))
            log.info("RESULT: pod=%s qos=%s final_state=%s degradation=%s%% oom_killed=%s restarts=%d",
                     name, expected, state, degr, oom, restarts)

        # Выводы
        stress_samples = [x["node_m"] for x in self.samples if x["phase"] == "stress"]
        peak = max(stress_samples) if stress_samples else 0
        cap = self.node["cpu_capacity_m"]
        pressure = peak >= 0.9 * cap
        log.info("PEAK: node CPU during stress = %.0fm of %.0fm (%.0f%%)", peak, cap, 100 * peak / cap if cap else 0)
        ratio = {}
        for r in results:
            ph = r["execution_metrics"]["phases"]
            if ph.get("baseline") and ph.get("stress") and ph["baseline"]["cpu_cores_median"] > 0:
                ratio[r["qos_class"]] = ph["stress"]["cpu_cores_median"] / ph["baseline"]["cpu_cores_median"]
        g, bu, be = ratio.get("Guaranteed"), ratio.get("Burstable"), ratio.get("BestEffort")
        hierarchy = None not in (g, bu, be) and g >= 0.85 and g + 0.05 >= bu and bu + 0.05 >= be
        log.info("QOS HIERARCHY: stress/baseline CPU share (median cores) G=%s B=%s BE=%s -> respected=%s",
                 *["%.2f" % x if x is not None else "n/a" for x in (g, bu, be)], hierarchy)

        report = {
            "experiment_info": {
                "lab_name": "Lab 5: QoS Enforcement & CPU Starvation in MicroShift (MINC)",
                "variant": "A: CPU Starvation & CFS Throttling Analysis",
                "timestamp": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
                "orchestrator": {k_: self.node[k_] for k_ in
                                 ("name", "kubelet", "os_image", "kernel", "container_runtime",
                                  "cpu_capacity_m", "cpu_allocatable_m", "memory_capacity_mi")},
                "workload": "python3 recursive fib(%d) loop, 1 task = %d calls" % (FIB_N, TASK_OPS),
                "node_stress": self.stress,
                "phases_sec": {ph: round(t1 - t0, 1) for ph, (t0, t1) in self.phases.items()},
            },
            "pods_performance": results,
            "summary": {
                "node_pressure_triggered": pressure,
                "peak_node_cpu_millicores": round(peak),
                "node_cpu_capacity_millicores": round(cap),
                "node_conditions": cond,
                "cpu_share_ratio_stress_to_baseline": {q: round(v, 3) for q, v in ratio.items()},
                "qos_hierarchy_respected": hierarchy,
            },
        }
        with open(os.path.join(self.out, "qos_performance_report.json"), "w", encoding="utf-8") as f:
            json.dump(report, f, ensure_ascii=False, indent=2)
        log.info("qos_performance_report.json записан")

        lines = ["| Под | Фаза | CPU, ядер (медиана) | CPU, ядер (среднее) | оп/с (медиана) | оп на CPU-с | "
                 "throttled периодов | throttled, с | паузы ВМ, с |",
                 "|---|---|---|---|---|---|---|---|---|"]
        for short, ph, m in table:
            lines.append("| %s | %s | %.3f | %.3f | %.1f | %s | %d/%d (%.1f%%) | %.1f | %.1f |" % (
                short, ph, m["cpu_cores_median"], m["cpu_cores"], m["ops_per_sec_median"], m["ops_per_cpu_sec"],
                m["nr_throttled"], m["nr_periods"], m["throttled_ratio_pct"], m["throttled_sec"],
                m["stall_total_sec"]))
        write(os.path.join(self.out, "summary.md"), "\n".join(lines) + "\n")
        print("\n" + "\n".join(lines))


def main():
    global CLI
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--out", default=os.path.join(LAB, "results"), help="каталог результатов")
    ap.add_argument("--cli", default=None, help="oc или kubectl (по умолчанию oc, если есть)")
    ap.add_argument("--warmup", type=int, default=20)
    ap.add_argument("--baseline", type=int, default=60)
    ap.add_argument("--stress", type=int, default=90)
    ap.add_argument("--recovery", type=int, default=40)
    ap.add_argument("--stress-workers", type=int, default=0, help="потоков stress-ng (0 = 2 x ядер узла)")
    ap.add_argument("--stress-image", default="ghcr.io/colinianking/stress-ng:latest")
    ap.add_argument("--python-stress", action="store_true", help="вместо stress-ng Python CPU burner")
    ap.add_argument("--ready-timeout", type=int, default=600)
    ap.add_argument("--keep", action="store_true", help="не удалять поды после эксперимента")
    ap.add_argument("--check", action="store_true", help="только проверить доступ к кластеру")
    ap.add_argument("--cleanup", action="store_true", help="удалить namespaces лабораторной")
    ap.add_argument("--context", default=None, help="контекст kubeconfig (по умолчанию текущий)")
    ap.add_argument("--force", action="store_true", help="разрешить нелокальный API server")
    a = ap.parse_args()

    CLI = a.cli or ("oc" if shutil.which("oc") else "kubectl")
    if not shutil.which(CLI):
        sys.exit("Не найден %s. Установите oc или kubectl (см. README.md)" % CLI)
    if a.context:
        CTX[:] = ["--context", a.context]
    cluster_guard(a.force)

    if a.cleanup:
        delete_ns(NS_STRESS)
        delete_ns(NS)
        print("удалено")
        return
    if a.check:
        print(k(["get", "nodes", "-o", "wide"]))
        print(json.dumps(node_info(), indent=2, ensure_ascii=False))
        return

    os.makedirs(a.out, exist_ok=True)
    setup_logging(a.out)
    exp = Experiment(a)
    try:
        exp.run()
    except KeyboardInterrupt:
        log.error("Прервано пользователем")
        sys.exit(130)
    except Exception as e:
        log.error("ОШИБКА: %s", e)
        sys.exit(1)
    finally:
        delete_ns(NS_STRESS, wait=False)
        if not a.keep and not a.check:
            delete_ns(NS, wait=False)
    print("\nГотово. Результаты: %s" % a.out)


if __name__ == "__main__":
    main()
