#!/bin/bash
# 容器健康检查：只回答"代理端口现在能不能用"，不再把 WARP 协议状态混进来。
# 旧 HEALTHCHECK 要求 warp=on，而内部策略把"降级直连"也视为可用，
# 于是接 Swarm/autoheal/K8s 探针时会被反复重启，正好和自愈逻辑打架。
#
# 判定：
#   1. 代理端口没在监听 → unhealthy（FAIL_CLOSED 下这是预期状态，探针失败是正确的）
#   2. 通过代理拿到 trace，warp=on/plus → healthy
#   3. warp=off（降级直连）→ fail-open 模式算 healthy，fail-closed 模式算 unhealthy
#   4. 连接失败/超时 → unhealthy
PROXY_PORT="${PROXY_PORT:-1111}"
PROBE_TIMEOUT="${HEALTHCHECK_PROBE_TIMEOUT:-5}"

if ! ss -lnt 2>/dev/null | grep -q ":${PROXY_PORT} "; then
    echo "unhealthy: proxy port ${PROXY_PORT} is not listening"
    exit 1
fi

for url in "https://www.cloudflare.com/cdn-cgi/trace" "https://one.one.one.one/cdn-cgi/trace"; do
    out=$(curl -sS --max-time "$PROBE_TIMEOUT" --socks5-hostname "127.0.0.1:${PROXY_PORT}" "$url" 2>/dev/null)
    [ -n "$out" ] || continue
    warp=$(echo "$out" | grep -E '^warp=' | head -1 | tr -d '\r')
    case "$warp" in
        warp=on|warp=plus)
            echo "healthy: proxy up, egress through WARP (${warp})"
            exit 0
            ;;
        warp=off)
            if [ "${FAIL_CLOSED:-1}" != "0" ]; then
                echo "unhealthy: fail-closed but egress is direct (warp=off)"
                exit 1
            fi
            echo "healthy: proxy up, degraded to direct egress (warp=off, fail-open)"
            exit 0
            ;;
    esac
done

echo "unhealthy: proxy port is open but egress probe failed"
exit 1
