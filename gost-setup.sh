#!/bin/bash

LOG_FILE="/var/log/warp-gost/gost.log"
PROXY_PORT="${PROXY_PORT:-1111}"
GOST_LISTEN="${GOST_LISTEN:-0.0.0.0}"
PROXY_AUTH="${PROXY_AUTH:-}"

mkdir -p /var/log/warp-gost

source /usr/local/bin/warp-common.sh

# 日志走 stderr：函数返回值可能被 $(...) 捕获（如 build_listen_spec），
# 若日志写 stdout 会被当成返回内容吞进去。
log() {
    echo "[$(date +'%Y-%m-%d %H:%M:%S')] $1" | tee -a "$LOG_FILE" >&2
}

# user:pass 只用于日志脱敏，避免密码进日志
mask_auth() {
    case "$1" in
        *:*) echo "${1%%:*}:****" ;;
        *) echo "" ;;
    esac
}

# 监听地址是 URL，凭据里的 @ : / ? # % 必须百分号编码，
# 否则密码含 @ 时 URL 会被截断、gost 根本起不来。
urlencode_userinfo() {
    local LC_ALL=C s="$1" out="" i c
    for ((i = 0; i < ${#s}; i++)); do
        c="${s:i:1}"
        case "$c" in
            [A-Za-z0-9._~-]) out="${out}${c}" ;;
            *) out="${out}$(printf '%%%02X' "'$c")" ;;
        esac
    done
    printf '%s' "$out"
}

build_listen_spec() {
    local cred="" auth="${PROXY_AUTH:-}"
    if [ -n "$auth" ]; then
        case "$auth" in
            *:*) cred="$(urlencode_userinfo "${auth%%:*}"):$(urlencode_userinfo "${auth#*:}")@" ;;
            *)
                log "❌ PROXY_AUTH 格式应为 user:pass，已忽略认证配置"
                return 1
                ;;
        esac
    fi
    echo "mixed://${cred}${GOST_LISTEN}:${PROXY_PORT}?udp=true&nodelay=true&backlog=4096&readTimeout=0&idleTimeout=600s&tcpKeepAlive=true&keepAlivePeriod=60&readBufferSize=66666&writeBufferSize=66666"
}

start_gost() {
    if pgrep -x gost > /dev/null 2>&1; then
        log "GOST 已在运行，跳过"
        return 0
    fi

    if fail_closed_enabled && ! is_warp_connected; then
        log "🔒 FAIL_CLOSED=1 且 WARP 未连接，拒绝启动代理（端口保持关闭）"
        return 1
    fi

    local spec
    spec=$(build_listen_spec) || return 1

    if [ -n "${PROXY_AUTH:-}" ]; then
        log "🚀 启动 GOST 代理 (mixed SOCKS5+HTTP 监听 ${GOST_LISTEN}:${PROXY_PORT}，认证: $(mask_auth "$PROXY_AUTH"))..."
    else
        log "🚀 启动 GOST 代理 (mixed SOCKS5+HTTP 监听 ${GOST_LISTEN}:${PROXY_PORT}，无认证)..."
    fi

    gost -L "$spec" >> "$LOG_FILE" 2>&1 &

    local i=0
    while [ $i -lt 10 ]; do
        sleep 1
        if pgrep -x "gost" > /dev/null && ss -lnt 2>/dev/null | grep -q ":${PROXY_PORT} "; then
            log "✅ GOST 启动成功，端口: ${PROXY_PORT}"
            return 0
        fi
        i=$((i + 1))
    done

    log "❌ GOST 启动失败"
    return 1
}

stop_gost() {
    log "🛑 停止 GOST..."
    pkill -x gost 2>/dev/null || true
    sleep 1
    log "✅ GOST 已停止"
}

# 直接执行时进入命令分发；被测试脚本 source 时只加载函数
if [ "${BASH_SOURCE[0]:-$0}" = "$0" ]; then
case "$1" in
    start)
        start_gost
        ;;
    stop)
        stop_gost
        ;;
    restart)
        stop_gost
        sleep 1
        start_gost
        ;;
    status)
        if pgrep -x "gost" > /dev/null; then
            echo "✅ GOST 运行中（端口 ${PROXY_PORT}）"
        else
            echo "⭕ GOST 未运行"
        fi
        ;;
    *)
        echo "用法: $0 {start|stop|restart|status}"
        exit 1
        ;;
esac
fi
