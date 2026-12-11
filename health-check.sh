#!/bin/bash

LOG_FILE="/var/log/warp-gost/health-check.log"
STATE_FILE="/var/log/warp-gost/health-state.txt"
FAILURE_SINCE_FILE="/var/log/warp-gost/health-failure-since.txt"
STATUS_FILE="/var/log/warp-gost/warp-status.txt"

HEALTH_CHECK_INTERVAL="${HEALTH_CHECK_INTERVAL:-60}"
HEALTH_SOFT_FAILURES="${HEALTH_SOFT_FAILURES:-3}"
HEALTH_FALLBACK_AFTER="${HEALTH_FALLBACK_AFTER:-600}"
HEALTH_PROBE_TIMEOUT="${HEALTH_PROBE_TIMEOUT:-8}"
WARP_REGISTRATION_TIMEOUT="${WARP_REGISTRATION_TIMEOUT:-60}"
WARP_CONNECT_TIMEOUT="${WARP_CONNECT_TIMEOUT:-60}"
# 内存回收阈值（KB）。warp-svc / gost 运行久了不会归还内存，
# 超过阈值即主动重启进程回收，避免最终 OOM。
WARP_SVC_RSS_MAX_KB="${WARP_SVC_RSS_MAX_KB:-196608}"
GOST_RSS_MAX_KB="${GOST_RSS_MAX_KB:-196608}"
# 回退的指数退避：注册 API 不可达时不是每轮都白跑一次 disconnect
FALLBACK_BACKOFF_FILE="/var/log/warp-gost/fallback-backoff.txt"
FALLBACK_NOT_BEFORE_FILE="/var/log/warp-gost/fallback-not-before.txt"

source /usr/local/bin/warp-common.sh
mkdir -p /var/log/warp-gost

log() {
    echo "[$(date +'%Y-%m-%d %H:%M:%S')] $1" >> "$LOG_FILE"
}

# WARP 真实状态单独落文件，供运维查看；容器 HEALTHCHECK 不再依赖它，
# 只看"代理端口能不能用、出口是不是该有的样子"。
write_status_file() {
    local egress="${1:-unknown}" tmp
    tmp="${STATUS_FILE}.tmp"
    {
        echo "time=$(date -Is)"
        echo "cli=$(is_warp_connected && echo connected || echo disconnected)"
        echo "account=$(get_account_type)"
        echo "proxy_listening=$(pgrep -x gost > /dev/null 2>&1 && echo yes || echo no)"
        echo "egress=${egress}"
        echo "fail_closed=$(fail_closed_enabled && echo 1 || echo 0)"
    } > "$tmp" 2>/dev/null && mv "$tmp" "$STATUS_FILE"
}

get_fail_count() {
    local state
    state=$(cat "$STATE_FILE" 2>/dev/null)
    case "$state" in
        FAIL_*) echo "${state#FAIL_}" ;;
        *) echo 0 ;;
    esac
}

failure_elapsed() {
    local since now
    since=$(cat "$FAILURE_SINCE_FILE" 2>/dev/null)
    [ -n "$since" ] || { echo 0; return; }
    now=$(date +%s)
    echo $((now - since))
}

increment_failures() {
    local count
    count=$(get_fail_count)
    count=$((count + 1))
    if [ "$count" -eq 1 ]; then
        date +%s > "$FAILURE_SINCE_FILE"
    fi
    echo "FAIL_${count}" > "$STATE_FILE"
    echo "$count"
}

reset_failures() {
    local previous
    previous=$(cat "$STATE_FILE" 2>/dev/null)
    echo "MONITORING" > "$STATE_FILE"
    rm -f "$FAILURE_SINCE_FILE"
    if [ -n "$previous" ] && [ "$previous" != "MONITORING" ]; then
        log "✅ 健康恢复，原状态: $previous"
    fi
}

check_gost() {
    pgrep -x gost > /dev/null 2>&1 && ss -lnt 2>/dev/null | grep -q ":${PROXY_PORT} "
}

restart_gost() {
    log "🔧 GOST 不可用，尝试重启"
    /usr/local/bin/gost-setup.sh restart >> "$LOG_FILE" 2>&1
    check_gost
}

rss_kb() {
    local pid
    pid=$(pgrep -x "$1" 2>/dev/null | head -1)
    [ -n "$pid" ] || { echo 0; return; }
    awk '/^VmRSS:/{print $2; exit}' "/proc/$pid/status" 2>/dev/null
}

recycle_warp_svc() {
    local rss="$1"
    log "🧠 warp-svc 占用 $((rss / 1024))MB，超过阈值 $((WARP_SVC_RSS_MAX_KB / 1024))MB，重启以回收内存"

    if ! acquire_warp_lock 5; then
        log "⏸️ 用户配置正在进行，跳过本次内存回收"
        return 1
    fi

    pushdeer_send "WARP 服务内存回收" "warp-svc 占用 $((rss / 1024))MB，超过阈值，已触发自动重启回收内存。"
    warp-cli --accept-tos disconnect >> "$LOG_FILE" 2>&1 || true
    pkill -x warp-svc 2>/dev/null || true
    sleep 2
    if pgrep -x warp-svc > /dev/null 2>&1; then
        pkill -9 -x warp-svc 2>/dev/null || true
        sleep 2
    fi

    # entrypoint 的监督循环会自动重新拉起 warp-svc 并等待 cli 就绪
    if ! wait_for_warp_cli 60; then
        log "⚠️ warp-svc 重启后 warp-cli 未就绪，等待下一轮检测"
        release_warp_lock
        return 1
    fi

    connect_current_registration 60 || true
    release_warp_lock
    return 0
}

probe_proxy_url() {
    local url="$1" result rc
    result=$(curl -sS --max-time "$HEALTH_PROBE_TIMEOUT" --socks5-hostname "127.0.0.1:${PROXY_PORT}" "$url" 2>&1)
    rc=$?
    if [ "$rc" -eq 0 ] && echo "$result" | grep -qE '^warp=(on|plus)$'; then
        return 0
    fi
    log "🔎 代理探针失败: url=$url curl_rc=$rc warp=$(echo "$result" | grep -E '^warp=' | head -1 | tr -d '\r')"
    return 1
}

check_proxy() {
    probe_proxy_url "https://www.cloudflare.com/cdn-cgi/trace" || \
        probe_proxy_url "https://one.one.one.one/cdn-cgi/trace"
}

check_direct_network() {
    curl -fsS --max-time "$HEALTH_PROBE_TIMEOUT" "https://www.cloudflare.com/cdn-cgi/trace" > /dev/null 2>&1 || \
        curl -fsS --max-time "$HEALTH_PROBE_TIMEOUT" "https://connectivitycheck.gstatic.com/generate_204" > /dev/null 2>&1
}

check_registration_api() {
    curl -sS --max-time "$HEALTH_PROBE_TIMEOUT" -o /dev/null "https://api.devices.cloudflare.com" 2>/dev/null
}

connect_current_registration() {
    local timeout="${1:-$WARP_CONNECT_TIMEOUT}"
    warp-cli --accept-tos mode warp+doh >> "$LOG_FILE" 2>&1 || true
    warp-cli --accept-tos connect >> "$LOG_FILE" 2>&1 || true
    wait_for_connected "$timeout"
}

do_soft_reconnect() {
    log "🔄 软重连: disconnect → connect"
    pushdeer_send "WARP 软重连" "连续 ${HEALTH_SOFT_FAILURES} 次检测异常，正在保留当前注册并执行软重连。"
    if ! acquire_warp_lock 5; then
        log "⏸️ 用户配置正在进行，跳过软重连"
        return 1
    fi
    warp-cli --accept-tos disconnect >> "$LOG_FILE" 2>&1 || true
    sleep 3
    warp-cli --accept-tos connect >> "$LOG_FILE" 2>&1 || true
    wait_for_connected 30 || true
    if check_proxy; then
        release_warp_lock
        return 0
    fi
    release_warp_lock
    if fail_closed_enabled; then
        # 保留 WARP 连接状态不动，只把代理端口关掉：客户端立刻失败，
        # 而不是在"看起来能用"的端口上悄悄走宿主直连。
        close_proxy_if_fail_closed
        return 1
    fi
    log "⚠️ 软重连后仍不可用，断开 WARP 以保持 GOST 直连"
    warp-cli --accept-tos disconnect >> "$LOG_FILE" 2>&1 || true
    return 1
}

# FAIL_CLOSED 模式下，WARP 不可用时主动关掉代理端口（fail-closed）。
close_proxy_if_fail_closed() {
    fail_closed_enabled || return 0
    if pgrep -x gost > /dev/null 2>&1; then
        log "🔒 FAIL_CLOSED=1：WARP 不可用，关闭代理端口（避免静默直连）"
        /usr/local/bin/gost-setup.sh stop >> "$LOG_FILE" 2>&1 || true
    fi
    return 0
}

# 端口处于 fail-closed 关闭状态时，判断能否重新开放。
# 判定标准是"通过本地代理拿到的 trace 必须是 warp=on"，而不是只看 warp-cli 状态：
# warp-cli 说 Connected 但隧道实际不通时，开着端口等于把直连暴露出去。
recover_proxy_if_possible() {
    if pgrep -x gost > /dev/null 2>&1; then
        check_proxy && { reset_failures; return 0; }
        return 1
    fi
    # 没连上就不要开端口；连上了才允许短暂开一次并立刻验证
    is_warp_connected || return 1
    if /usr/local/bin/gost-setup.sh start >> "$LOG_FILE" 2>&1 && check_proxy; then
        log "✅ 隧道已恢复，代理端口重新开放"
        reset_failures
        return 0
    fi
    /usr/local/bin/gost-setup.sh stop >> "$LOG_FILE" 2>&1 || true
    log "🔒 隧道探针未通过（出口不是 WARP），代理端口重新关闭"
    return 1
}

ensure_tunnel_and_open_proxy() {
    recover_proxy_if_possible && return 0
    log "🔒 代理端口关闭中（FAIL_CLOSED=1），WARP 未恢复，尝试重连"
    if acquire_warp_lock 5; then
        warp-cli --accept-tos mode warp+doh >> "$LOG_FILE" 2>&1 || true
        warp-cli --accept-tos connect >> "$LOG_FILE" 2>&1 || true
        wait_for_connected 45 || true
        release_warp_lock
    else
        log "⏸️ 用户配置正在进行，暂不重连"
        return 1
    fi
    if recover_proxy_if_possible; then
        return 0
    fi
    log "⏳ 隧道仍未恢复，代理端口保持关闭，等待下一轮"
    return 1
}

fallback_backoff_next() {
    local cur next
    cur=$(cat "$FALLBACK_BACKOFF_FILE" 2>/dev/null)
    case "$cur" in
        ''|*[!0-9]*) cur=300 ;;
    esac
    [ "$cur" -lt 300 ] && cur=300
    next=$((cur * 2))
    [ "$next" -gt 3600 ] && next=3600
    echo "$next" > "$FALLBACK_BACKOFF_FILE"
    echo "$cur"
}

fallback_snooze() {
    local seconds="${1:-300}"
    echo $(( $(date +%s) + seconds )) > "$FALLBACK_NOT_BEFORE_FILE"
}

fallback_allowed() {
    local not_before
    not_before=$(cat "$FALLBACK_NOT_BEFORE_FILE" 2>/dev/null)
    case "$not_before" in ''|*[!0-9]*) not_before=0 ;; esac
    [ "$(date +%s)" -ge "$not_before" ]
}

fallback_backoff_clear() {
    rm -f "$FALLBACK_BACKOFF_FILE" "$FALLBACK_NOT_BEFORE_FILE"
}

# rc=4（注册 API 不可达）的正确处理：API 不可达只影响"新建注册"，
# 现有注册仍可复用。旧实现只打日志就返回，而 WARP 已在回退流程里被 disconnect，
# 于是下一轮又重复 disconnect→失败→rc=4，永久停在断开状态。
handle_fallback_api_unreachable() {
    log "⏳ 注册 API 不可达，保留原注册，先尝试用现有注册重连"
    if connect_current_registration 60 && check_proxy; then
        log "✅ 现有注册重连成功，取消回退"
        fallback_backoff_clear
        reset_failures
        return 0
    fi
    local backoff
    backoff=$(fallback_backoff_next)
    fallback_snooze "$backoff"
    close_proxy_if_fail_closed
    reset_failures
    log "↩️ 现有注册仍不可用，${backoff} 秒后再尝试（不删除注册）"
    return 1
}

register_free() {
    if has_registration; then
        return 0
    fi
    log "🆕 创建 Free WARP 注册"
    if ! warp-cli --accept-tos registration new >> "$LOG_FILE" 2>&1; then
        log "⚠️ registration new 命令失败"
    fi
    if ! wait_for_registration "$WARP_REGISTRATION_TIMEOUT"; then
        log "⚠️ Free 注册在 ${WARP_REGISTRATION_TIMEOUT} 秒内未完成"
        explain_registration_failure
        # 失败后必须清掉残留 organization，否则下一轮又走团队注册、永远注册不出来
        force_clear_registration_org || true
        return 1
    fi
    if ! apply_masque_protocol >> "$LOG_FILE" 2>&1; then
        log "⚠️ MASQUE 协议设置失败，将沿用 network policy 默认协议"
    fi
    log "✅ Free WARP 注册完成"
    return 0
}

fallback_to_free() {
    local original_type
    original_type=$(get_account_type)
    log "🛟 准备可用性回退，当前账户: $original_type"

    # 自动回退会删除注册再重建 Free——对 Plus/Teams 是破坏性的（凭据要回后台重取），
    # 账户类型无法判断（Unknown）时同样不该冒险。只有明确的 Free 才允许这条路径。
    if [ "$original_type" != "Free" ]; then
        log "⛔ 当前账户 ${original_type}：自动 Free 回退仅对 Free 生效，不会删除现有注册"
        pushdeer_send "WARP 自动回退已跳过" "当前账户: ${original_type}
为避免破坏 Plus/Teams 凭据，未删除注册。请用 vhwarp 菜单检查凭据，或等待自动重试。"
        if acquire_warp_lock 5; then
            connect_current_registration 60 || true
            release_warp_lock
        fi
        return 5
    fi

    if ! acquire_warp_lock 5; then
        log "⏸️ 用户配置正在进行，取消本轮回退"
        return 1
    fi

    warp-cli --accept-tos disconnect >> "$LOG_FILE" 2>&1 || true
    sleep 3
    if ! check_direct_network; then
        log "🌐 WARP 断开后基础网络仍不可用，保留原注册并取消回退"
        connect_current_registration 30 || true
        release_warp_lock
        return 2
    fi
    if ! check_registration_api; then
        log "🌐 WARP 注册 API 不可达，保留原注册并维持直连"
        release_warp_lock
        return 4
    fi

    # Threshold may have elapsed while the original registration recovered.
    if connect_current_registration 45 && check_proxy; then
        log "✅ 最后一次原注册重连成功，取消 Free 回退"
        release_warp_lock
        return 0
    fi

    # The final reconnect may change routing state, so verify direct access again
    # before performing the irreversible registration deletion.
    warp-cli --accept-tos disconnect >> "$LOG_FILE" 2>&1 || true
    sleep 2
    if ! check_direct_network; then
        log "🌐 最后重连后基础网络异常，保留原注册并取消回退"
        release_warp_lock
        return 2
    fi

    log "💥 已确认基础网络正常且 WARP 持续不可用，回退到 Free"
    if has_registration; then
        warp-cli --accept-tos registration delete >> "$LOG_FILE" 2>&1 || true
        if ! wait_for_registration_deleted 30; then
            log "⚠️ 原注册删除未确认，停止本轮操作"
            release_warp_lock
            return 1
        fi
    fi

    if ! register_free; then
        echo "FREE_PENDING" > "$STATE_FILE"
        pushdeer_send "WARP Free 注册等待中" "原账户 ${original_type} 已回退。注册 API 暂时不可用，代理当前使用服务器直连，后台将退避重试。"
        release_warp_lock
        return 3
    fi

    if connect_current_registration "$WARP_CONNECT_TIMEOUT" && check_proxy; then
        log "✅ Free WARP 回退成功"
        pushdeer_send "WARP 已恢复为 Free" "$(printf '原账户: %s\n当前账户: Free\n回退期间代理可能使用了服务器直连出口。' "$original_type")"
        release_warp_lock
        return 0
    fi

    echo "FREE_PENDING" > "$STATE_FILE"
    log "⚠️ Free 已注册但暂未连通，后续继续重试"
    warp-cli --accept-tos disconnect >> "$LOG_FILE" 2>&1 || true
    release_warp_lock
    return 3
}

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
            restart_gost || log "⚠️ Free 恢复等待期间 GOST 重启失败"
        fi
        if [ "$attempt" -lt "${#delays[@]}" ]; then
            delay="${delays[$attempt]}"
            attempt=$((attempt + 1))
        else
            delay=900
        fi
        if fail_closed_enabled; then
            log "⏳ Free 恢复等待 ${delay} 秒；代理端口保持关闭（FAIL_CLOSED=1）"
        else
            log "⏳ Free 恢复等待 ${delay} 秒；GOST 保持直连可用"
        fi
        sleep "$delay"
        if ! acquire_warp_lock 5; then
            log "⏸️ 用户配置正在进行，暂缓 Free 恢复"
            continue
        fi
        warp-cli --accept-tos disconnect >> "$LOG_FILE" 2>&1 || true
        sleep 2
        if ! check_direct_network; then
            log "🌐 基础网络不可用，暂缓 Free 注册/连接"
            release_warp_lock
            continue
        fi
        if ! has_registration && ! check_registration_api; then
            log "🌐 WARP 注册 API 不可达，暂缓 Free 注册"
            release_warp_lock
            continue
        fi
        if register_free; then
            connect_current_registration "$WARP_CONNECT_TIMEOUT" || true
        fi
        release_warp_lock
    done
}

tick() {
    write_status_file "${1:-unknown}"
    sleep "$HEALTH_CHECK_INTERVAL"
}

monitor_loop() {
    local count elapsed fallback_rc rss backoff
    log "💚 健康检测启动: interval=${HEALTH_CHECK_INTERVAL}s soft=${HEALTH_SOFT_FAILURES} fallback=${HEALTH_FALLBACK_AFTER}s"

    while true; do
        # 内存回收：进程长期运行不归还内存时主动重启，避免容器被 OOM 杀掉
        rss=$(rss_kb gost)
        if [ "${rss:-0}" -ge "$GOST_RSS_MAX_KB" ]; then
            log "🧠 gost 占用 $((rss / 1024))MB，超过阈值 $((GOST_RSS_MAX_KB / 1024))MB，重启以回收内存"
            restart_gost || log "⚠️ GOST 内存回收重启失败"
        fi

        rss=$(rss_kb warp-svc)
        if [ "${rss:-0}" -ge "$WARP_SVC_RSS_MAX_KB" ]; then
            recycle_warp_svc "$rss" || true
        fi

        if ! check_gost; then
            if fail_closed_enabled; then
                # 端口已按 fail-closed 关闭：只做"隧道恢复后再开放"的判断，
                # 隧道仍不通时不会把直连端口重新打开。
                ensure_tunnel_and_open_proxy || true
                tick "port-closed"
                continue
            fi
            restart_gost || log "⚠️ GOST 重启失败"
        fi

        if check_proxy; then
            reset_failures
            tick "warp"
            continue
        fi

        if [ "$(cat "$STATE_FILE" 2>/dev/null)" = "FREE_PENDING" ]; then
            retry_free_until_healthy || true
            tick "free-pending"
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

        count=$(increment_failures)
        elapsed=$(failure_elapsed)
        log "❌ 代理检测失败 #${count}，持续 ${elapsed} 秒，cli_connected=$(is_warp_connected && echo yes || echo no)"

        if [ "$count" -eq 1 ]; then
            pushdeer_send "WARP 检测异常" "首次检测异常，正在观察；不会立即删除账户注册。"
        fi

        if [ "$count" -eq "$HEALTH_SOFT_FAILURES" ]; then
            if do_soft_reconnect; then
                reset_failures
                tick "warp"
                continue
            fi
        fi

        if [ "$elapsed" -ge "$HEALTH_FALLBACK_AFTER" ] && fallback_allowed; then
            fallback_to_free
            fallback_rc=$?
            case "$fallback_rc" in
                0)
                    fallback_backoff_clear
                    reset_failures
                    ;;
                2)
                    log "⏳ 基础网络异常，保留注册并重新开始观察"
                    is_warp_connected || close_proxy_if_fail_closed
                    reset_failures
                    ;;
                3)
                    retry_free_until_healthy || true
                    ;;
                4)
                    handle_fallback_api_unreachable || true
                    ;;
                5)
                    # 非 Free 账户：不做破坏性回退，只退避后继续尝试恢复
                    backoff=$(fallback_backoff_next)
                    fallback_snooze "$backoff"
                    close_proxy_if_fail_closed
                    reset_failures
                    log "↩️ 非 Free 账户不做自动回退，${backoff} 秒后再尝试恢复"
                    ;;
                *)
                    log "⚠️ 本轮 Free 回退未执行，继续观察"
                    ;;
            esac
        fi

        tick "probe-failed"
    done
}

# 直接执行时进入监控循环；被测试脚本 source 时只加载函数
if [ "${BASH_SOURCE[0]:-$0}" = "$0" ]; then
    log "🩺 健康检测守护进程启动中"
    monitor_loop
fi
