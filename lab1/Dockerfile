# Образ для этапа 3: тот же набор инструментов, что и в ВМ.
FROM ubuntu:24.04
RUN apt-get update \
 && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
      iperf3 strace procps iproute2 util-linux time perl \
 && rm -rf /var/lib/apt/lists/*
WORKDIR /tmp
