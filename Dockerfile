FROM debian:bookworm-slim AS builder

ENV DEBIAN_FRONTEND=noninteractive
ENV GOST_VERSION=3.2.6

# 版本号不写死：上游一换版本，硬编码的 deb 链接就 404；
# 而旧的写法把整条链末尾接 `|| true`，下载失败也会以 0 退出，
# 直到 COPY --from 才报 "/stage/rootfs: not found"，真实原因（下载失败）被完全吞掉。
# 现在从官方 Packages 索引解析当前版本，并用 set -eu + test 逐步硬校验。
ARG WARP_VERSION=""
RUN set -eu; \
    apt-get update; \
    apt-get install -y --no-install-recommends curl ca-certificates; \
    ARCH=$(dpkg --print-architecture); \
    curl -fsSL "https://pkg.cloudflareclient.com/dists/bookworm/main/binary-${ARCH}/Packages" -o /tmp/Packages; \
    if [ -n "$WARP_VERSION" ]; then \
        DEB=$(awk -v v="$WARP_VERSION" '$0=="Package: cloudflare-warp"{w=1} w && $0=="Version: "v{v=1} w && v && /^Filename: /{print $2; exit}' /tmp/Packages); \
    else \
        DEB=$(awk '$0=="Package: cloudflare-warp"{w=1} w && /^Filename: /{print $2; exit}' /tmp/Packages); \
    fi; \
    test -n "${DEB:-}"; \
    echo "WARP deb: ${DEB}"; \
    curl -fsSL "https://pkg.cloudflareclient.com/${DEB}" -o /tmp/warp.deb; \
    dpkg-deb -x /tmp/warp.deb /tmp/warp; \
    test -x /tmp/warp/bin/warp-cli; \
    mkdir -p /stage/rootfs/etc/dbus-1; \
    cp /tmp/warp/bin/warp-cli /tmp/warp/bin/warp-svc /tmp/warp/bin/warp-diag /stage/; \
    cp -a /tmp/warp/etc/dbus-1/. /stage/rootfs/etc/dbus-1/ 2>/dev/null || true; \
    test -d /stage/rootfs; \
    dpkg-deb -f /tmp/warp.deb Version > /stage/warp-version; \
    cat /stage/warp-version; \
    rm -rf /tmp/warp.deb /tmp/warp /tmp/Packages

FROM debian:bookworm-slim

ARG GITHUB_PROXY=""
ENV DEBIAN_FRONTEND=noninteractive
ENV GOST_VERSION=3.2.6

RUN apt-get update && apt-get install -y --no-install-recommends \
    curl ca-certificates procps iproute2 nftables dbus tzdata \
    libcap2-bin libnss3-tools libpcap0.8 \
    libtss2-esys-3.0.2-0 libtss2-tctildr0 \
    && apt-get clean && rm -rf /var/lib/apt/lists/*

RUN ln -sf /usr/share/zoneinfo/Asia/Shanghai /etc/localtime && \
    echo "Asia/Shanghai" > /etc/timezone

COPY --from=builder /stage/warp-cli /stage/warp-svc /stage/warp-diag /usr/bin/
COPY --from=builder /stage/rootfs/ /
COPY --from=builder /stage/warp-version /usr/share/warp-client/VERSION

RUN ldconfig && \
    setcap cap_setuid,cap_setgid,cap_net_raw,cap_dac_read_search,cap_net_admin,cap_net_bind_service,cap_sys_ptrace+ei /usr/bin/warp-svc && \
    ARCH=$(dpkg --print-architecture) && \
    curl -fsSL -o /tmp/gost.tar.gz \
    "${GITHUB_PROXY}https://github.com/go-gost/gost/releases/download/v${GOST_VERSION}/gost_${GOST_VERSION}_linux_${ARCH}.tar.gz" && \
    tar xzf /tmp/gost.tar.gz -C /usr/local/bin gost && \
    chmod +x /usr/local/bin/gost && rm /tmp/gost.tar.gz && \
    mkdir -p /var/log/warp-gost

COPY entrypoint.sh vhwarp.sh gost-setup.sh log-monitor.sh health-check.sh healthcheck.sh warp-common.sh /usr/local/bin/

RUN chmod +x /usr/local/bin/entrypoint.sh \
    /usr/local/bin/vhwarp.sh \
    /usr/local/bin/gost-setup.sh \
    /usr/local/bin/log-monitor.sh \
    /usr/local/bin/health-check.sh \
    /usr/local/bin/healthcheck.sh \
    /usr/local/bin/warp-common.sh && \
    which warp-cli && which warp-svc && which warp-diag && which gost && \
    echo "=== 构建验证通过 ===" && \
    cat /usr/share/warp-client/VERSION && \
    warp-cli --version

EXPOSE 1111

ENV TZ=Asia/Shanghai

# 只判断"代理端口能不能用"，WARP 状态由内部自愈策略处理并写入 warp-status.txt
HEALTHCHECK --interval=30s --timeout=12s --start-period=300s --retries=3 \
    CMD ["/usr/local/bin/healthcheck.sh"]

CMD ["/usr/local/bin/entrypoint.sh"]
