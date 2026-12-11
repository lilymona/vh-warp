#!/bin/bash

# 健康监测脚本（长跑模式，由 healthcheck.sh 负责周期性调用）

source /usr/local/bin/warp-common.sh 2>/dev/null || {
    echo "无法加载 warp-common.sh" >&2
    exit 1
}

LOG_FILE="${LOG_FILE:-/var/log/warp-gost/warp-health.log}"
VERBOSE="${VERBOSE:-0}"
MONITOR_INTERVAL="${MONITOR_INTERVAL:-60}"
MONITOR_CHECK_TIMEOUT="${MONITOR_CHECK_TIMEOUT:-90}"
PROXY_TEST_URL="${PROXY_TEST_URL:-http://cp.cloudflare.com/generate_204}"
STATE_DIR="${STATE_DIR:-/var/log/warp-gost}"
STATE_FILE="$STATE_DIR/health-state"
FAIL_COUNT_FILE="$STATE_DIR/fail-count"
CHECK_IN_PROGRESS_FILE="$STATE_DIR/check-in-progress"

mkdir -p "$STATE_DIR" 2>/dev/null || true

log() {
    local msg="$(date '+%Y-%m-%d %H:%M:%S') [$1] $2"
    echo "$msg" | tee -a "$LOG_FILE" 2>/dev/null >&2
}

debug() {
    [ "$VERBOSE" = "1" ] && log "DEBUG" "$1"
}

check_warp() {
    timeout 10 warp-cli --accept-tos status 2>/dev/null | grep -q "Connected"
}

check_proxy() {
    local result
    result=$(timeout 10 curl -s -o /dev/null -w "%{http_code}" \
        --proxy "http://127.0.0.1:${PROXY_PORT}" \
        --max-time 10 "$PROXY_TEST_URL" 2>/dev/null)
    [ "$result" = "204" ] || [ "$result" = "200" ]
}

check_gost() {
    local pidfile="/var/run/gost/gost.pid"
    if [ -f "$pidfile" ]; then
        local pid
        pid=$(cat "$pidfile" 2>/dev/null)
        [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null && return 0
    fi
    pgrep -f "gost -L" > /dev/null 2>&1
}

is_port_listening() {
    (exec 3<>/dev/tcp/127.0.0.1/${PROXY_PORT}) 2>/dev/null
}

# FAIL_CLOSED 下的唯一出口：WARP 不可用时端口必须真的关掉。
# 旧实现在多处只写日志说"端口保持关闭"，但 gost 从来没被停过，
# 客户端会继续被接受到一个走宿主机直连的代理上（静默 fail-open）。
close_proxy_if_fail_closed() {
    if fail_closed_enabled; then
        /usr/local/bin/gost-setup.sh stop > /dev/null 2>&1 || true
        if is_port_listening; then
            log "⚠️ FAIL_CLOSED 下端口 ${PROXY_PORT} 仍在监听（可能是 docker-proxy）"
        fi
        echo "CLOSED" > "$STATE_FILE"
        return 0
    fi
    return 1
}

restart_gost() {
    log "INFO" "重启 GOST 代理..."
    /usr/local/bin/gost-setup.sh stop > /dev/null 2>&1 || true
    sleep 2
    /usr/local/bin/gost-setup.sh start
}

# 把"WARP 没连上"与"出口实际是中国家宽"区分开：
# 前者是隧道断了，后者是流量根本没进隧道（最坏情况）。
check_egress() {
    local out ip warp_flag colo
    out=$(timeout 8 curl -s --max-time 8 \
        --proxy "http://127.0.0.1:${PROXY_PORT}" \
        "https://www.cloudflare.com/cdn-cgi/trace" 2>/dev/null) || return 1
    ip=$(echo "$out" | sed -n 's/^ip=//p' | head -1)
    warp_flag=$(echo "$out" | sed -n 's/^warp=//p' | head -1)
    colo=$(echo "$out" | sed -n 's/^colo=//p' | head -1)
    echo "ip=$ip warp=$warp_flag colo=$colo"
    [ "$warp_flag" = "on" ]
}

is_transient_failure() {
    local info
    info=$(timeout 15 warp-cli --accept-tos registration show 2>/dev/null)
    local account_id device_id
    account_id=$(echo "$info" | sed -n 's/^Account ID: *//p')
    device_id=$(echo "$info" | sed -n 's/^Device ID: *//p')
    [ -n "$device_id" ] && {
        local status
        status=$(timeout 10 warp-cli --accept-tos status 2>/dev/null)
        echo "$status" | grep -qE "Connecting|Reconnecting|Disconnected"
    }
}

handle_transient_failure() {
    log "WARN" "检测到临时性断连，跳过恢复操作（避免频繁重注册）"
    echo "TRANSIENT" > "$STATE_FILE"
    return 0
}

# 旧实现把 Free 的自动回退挂在"WARP 连不上"上，Teams 设备一旦遇到网络抖动
# 就会被 delete + registration new 踢成 Free，组织策略和端点全部丢失。
# 自动回退仅对 Free 有效，并受 AUTO_FALLBACK 开关控制。
auto_fallback_enabled() {
    [ "${AUTO_FALLBACK:-1}" = "1" ] || return 1
    [ "$(get_account_type)" = "Free" ]
}

fallback_to_free() {
    if ! auto_fallback_enabled; then
        log "WARN" "自动回退已跳过（账户类型=$(get_account_type)，AUTO_FALLBACK=${AUTO_FALLBACK:-1}）"
        return 1
    fi
    log "WARN" "尝试回退为免费版注册..."
    if acquire_warp_lock 60; then
        trap 'release_warp_lock' RETURN 2>/dev/null || true
        warp-cli --accept-tos registration delete > /dev/null 2>&1
        wait_for_registration_deleted 30
        warp-cli --accept-tos registration new > /dev/null 2>&1
        wait_for_registration 60
        local rc=$?
        release_warp_lock
        return $rc
    fi
    return 1
}

restart_warp() {
    log "INFO" "重启 WARP 客户端..."
    warp-cli --accept-tos disconnect > /dev/null 2>&1 || true
    sleep 3
    warp-cli --accept-tos connect > /dev/null 2>&1 || true
    wait_for_connected 120
}

recycle_warp_svc() {
    log "WARN" "重启 warp-svc 进程..."
    pkill -9 -x warp-svc 2>/dev/null || true
    sleep 3
    wait_for_warp_cli 60 || log "WARN" "warp-svc 重启后 warp-cli 仍未就绪"
}

recover_proxy_if_possible() {
    log "INFO" "尝试恢复 WARP 连接..."

    if ! has_registration; then
        log "WARN" "无有效注册，尝试重新注册（Free）..."
        if auto_fallback_enabled; then
            warp-cli --accept-tos registration new > /dev/null 2>&1
            if wait_for_registration 60; then
                log "INFO" "重新注册成功"
            else
                log "ERROR" "重新注册失败"
                explain_registration_failure
                force_clear_registration_org || true
                return 1
            fi
        else
            log "ERROR" "无有效注册且不允许自动回退，需人工介入"
            return 1
        fi
    fi

    if ! is_warp_connected; then
        log "INFO" "WARP 未连接，尝试重连..."
        warp-cli --accept-tos connect > /dev/null 2>&1 || true
        if ! wait_for_connected 120; then
            log "WARN" "重连失败，重启 warp-svc..."
            recycle_warp_svc
            warp-cli --accept-tos connect > /dev/null 2>&1 || true
            if ! wait_for_connected 120; then
                log "ERROR" "重启后仍无法连接"
                return 1
            fi
        fi
    fi

    if ! check_gost; then
        restart_gost || { log "ERROR" "GOST 重启失败"; return 1; }
        sleep 3
    fi

    if check_proxy && check_egress; then
        log "INFO" "✅ 代理已恢复"
        echo "OK" > "$STATE_FILE"
        return 0
    fi

    log "ERROR" "恢复后代理仍不可用"
    return 1
}

# 免费版端点常被针对，一旦可用就恢复；只在真的不可用时才等。
retry_free_until_healthy() {
    local delays=(60 120 300 600 900)
    local attempt=0 delay
    while true; do
        if recover_proxy_if_possible; then
            return 0
        fi
        # 走到这里说明隧道确实不可用：FAIL_CLOSED 下先把端口关掉再等。
        # 旧实现只打日志说"端口保持关闭"，实际 gost 还开着，出口是宿主直连
        # （实测出现过 ip=家宽IP warp=off），这是静默 fail-open。
        close_proxy_if_fail_closed
        if ! fail_closed_enabled && ! check_gost; then
            restart_gost || log "WARN" "Free 恢复等待期间 GOST 重启失败"
        fi
        delay=${delays[$attempt]:-900}
        log "INFO" "${delay} 秒后重试（第 $((attempt + 1)) 次）"
        sleep "$delay"
        attempt=$((attempt + 1))
    done
}

check_direct_network() {
    timeout 5 curl -s -o /dev/null --max-time 5 "http://cp.cloudflare.com/generate_204" 2>/dev/null
}

monitor_loop() {
    log "INFO" "健康监测启动（间隔 ${MONITOR_INTERVAL}s）"
    echo "STARTING" > "$STATE_FILE"

    while true; do
        sleep "$MONITOR_INTERVAL"

        # PID1 定时清理：防止上一轮 check 被 kill 后留下永久"进行中"标记
        if [ -f "$CHECK_IN_PROGRESS_FILE" ]; then
            local started age now
            started=$(cat "$CHECK_IN_PROGRESS_FILE" 2>/dev/null)
            now=$(date +%s)
            if [ -n "$started" ] && [ $((now - started)) -gt 300 ]; then
                log "WARN" "清理残留的 check-in-progress 标记（已 $((now - started))s）"
                rm -f "$CHECK_IN_PROGRESS_FILE"
            fi
        fi

        if check_warp && check_proxy; then
            echo "OK" > "$STATE_FILE"
            echo "0" > "$FAIL_COUNT_FILE"
            debug "WARP 与代理均正常"
            continue
        fi

        # A missing registration after startup is recoverable without deleting anything.
        if ! has_registration && check_direct_network; then
            # 没有注册就没有 WARP，端口不能继续保持监听（否则就是在走宿主直连）
            close_proxy_if_fail_closed
            echo "FREE_PENDING" > "$STATE_FILE"
            retry_free_until_healthy || true
            continue
        fi

        local fails=0
        [ -f "$FAIL_COUNT_FILE" ] && fails=$(cat "$FAIL_COUNT_FILE" 2>/dev/null || echo 0)
        fails=$((fails + 1))
        echo "$fails" > "$FAIL_COUNT_FILE"

        if is_transient_failure; then
            handle_transient_failure
            continue
        fi

        log "WARN" "检测到异常（连续第 $fails 次）"

        if recover_proxy_if_possible; then
            echo "0" > "$FAIL_COUNT_FILE"
            continue
        fi

        if [ "$fails" -ge 3 ]; then
            log "ERROR" "连续 ${fails} 次恢复失败，停止自动恢复（避免无限重试与频繁重注册）"
            echo "FAILED" > "$STATE_FILE"
            close_proxy_if_fail_closed
            if [ "${AUTO_RESTART:-0}" = "1" ]; then
                log "WARN" "AUTO_RESTART=1，退出进程交由 Docker 重启"
                exit 1
            fi
            while true; do
                sleep 300
                if recover_proxy_if_possible; then
                    echo "0" > "$FAIL_COUNT_FILE"
                    break
                fi
            done
        fi
    done
}

check_once() {
    if [ -f "$CHECK_IN_PROGRESS_FILE" ]; then
        local started now
        started=$(cat "$CHECK_IN_PROGRESS_FILE" 2>/dev/null)
        now=$(date +%s)
        if [ -n "$started" ] && [ $((now - started)) -lt "$MONITOR_CHECK_TIMEOUT" ]; then
            echo "BUSY"
            return 0
        fi
    fi
    echo "$(date +%s)" > "$CHECK_IN_PROGRESS_FILE"

    local ok=1
    if check_warp && check_proxy; then
        ok=0
    elif [ -f "$STATE_FILE" ] && [ "$(cat "$STATE_FILE" 2>/dev/null)" = "FREE_PENDING" ]; then
        ok=2
    fi

    rm -f "$CHECK_IN_PROGRESS_FILE"
    if [ "$ok" = "0" ]; then
        echo "OK"
        return 0
    elif [ "$ok" = "2" ]; then
        echo "FREE_PENDING"
        return 1
    fi
    echo "UNHEALTHY"
    return 1
}

show_status() {
    echo "=== WARP 状态 ==="
    timeout 10 warp-cli --accept-tos status 2>/dev/null || echo "无法获取状态"
    echo ""
    echo "=== 注册信息 ==="
    timeout 15 warp-cli --accept-tos registration show 2>/dev/null || echo "无注册信息"
    echo ""
    echo "=== 健康状态 ==="
    [ -f "$STATE_FILE" ] && cat "$STATE_FILE" || echo "未知"
    echo ""
    echo "=== 连续失败次数 ==="
    [ -f "$FAIL_COUNT_FILE" ] && cat "$FAIL_COUNT_FILE" || echo "0"
}

case "${1:-monitor}" in
    monitor)
        monitor_loop
        ;;
    once)
        check_once
        ;;
    status)
        show_status
        ;;
    recover)
        recover_proxy_if_possible
        ;;
    *)
        echo "用法: $0 {monitor|once|status|recover}"
        exit 1
        ;;
esac
