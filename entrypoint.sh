#!/bin/bash

LOG_DIR="/var/log/warp-gost"
LOG_FILE="$LOG_DIR/entrypoint.log"
WARP_CLI_TIMEOUT="${WARP_CLI_TIMEOUT:-60}"
WARP_REGISTRATION_TIMEOUT="${WARP_REGISTRATION_TIMEOUT:-60}"
WARP_CONNECT_TIMEOUT="${WARP_CONNECT_TIMEOUT:-60}"

source /usr/local/bin/warp-common.sh

mkdir -p "$LOG_DIR"

log() {
    echo "[$(date +'%Y-%m-%d %H:%M:%S')] $1" | tee -a "$LOG_FILE"
}

log "🚀 vh-warp 容器启动中..."

ln -sf /usr/local/bin/vhwarp.sh /usr/bin/vhwarp 2>/dev/null
ln -sf /usr/local/bin/gost-setup.sh /usr/bin/gost-setup 2>/dev/null
ln -sf /usr/local/bin/log-monitor.sh /usr/bin/log-monitor 2>/dev/null
ln -sf /usr/local/bin/health-check.sh /usr/bin/health-check 2>/dev/null

# PID 1 启动时清掉上一轮遗留的注册锁：/run 属于容器文件系统，restart 会保留，
# 而此刻还没有任何合法持有者（health-check 尚未启动）。
rm -rf "$WARP_LOCK_DIR" 2>/dev/null || true

if [ ! -e /dev/net/tun ]; then
    mkdir -p /dev/net
    mknod /dev/net/tun c 10 200 >> "$LOG_FILE" 2>&1 || true
fi
if [ -c /dev/net/tun ]; then
    chmod 600 /dev/net/tun
    log "🔌 TUN 设备已就绪"
else
    log "⚠️ TUN 设备不可用，WARP 无法建立隧道，代理将暂时使用直连"
fi

if ! pgrep -x "dbus-daemon" > /dev/null 2>&1; then
    dbus-daemon --system --fork 2>/dev/null || \
    service dbus start 2>/dev/null || \
    mkdir -p /var/run/dbus && dbus-daemon --system --fork 2>/dev/null || \
    true
    sleep 2
    log "✅ dbus 已启动"
fi

log "⏳ 正在启动 warp-svc..."
mkdir -p /run/cloudflare-warp

start_warp_svc() {
    warp-svc >> "$LOG_DIR/warp-svc.log" 2>&1 &
    WARP_PID=$!
}

start_warp_svc

attempt=1
MAX_ATTEMPTS=5
while true; do
    sleep 10
    if kill -0 $WARP_PID 2>/dev/null; then
        log "✅ warp-svc 启动成功 (PID: $WARP_PID)"
        break
    fi
    if [ $attempt -ge $MAX_ATTEMPTS ]; then
        log "❌ warp-svc 启动失败，已重试 ${MAX_ATTEMPTS} 次，容器退出"
        exit 1
    fi
    log "⏳ warp-svc 未就绪，第 ${attempt}/${MAX_ATTEMPTS} 次尝试，10 秒后重试..."
    attempt=$((attempt + 1))
    start_warp_svc
done

log "⏳ 等待 warp-cli 就绪（最长 ${WARP_CLI_TIMEOUT} 秒）..."
warp_cli_available=false
if wait_for_warp_cli "$WARP_CLI_TIMEOUT"; then
    warp_cli_available=true
    log "✅ warp-cli 已就绪"
else
    log "⚠️ warp-cli 未就绪，跳过自动配置，代理将暂时使用直连"
fi

connect_warp() {
    local attempt delay
    for attempt in 1 2 3; do
        log "⚡ WARP 连接尝试 ${attempt}/3..."
        if ! warp-cli --accept-tos connect >> "$LOG_FILE" 2>&1; then
            log "⚠️ connect 命令失败（尝试 ${attempt}/3）"
        fi
        if wait_for_connected "$WARP_CONNECT_TIMEOUT"; then
            log "🌐 WARP 连接成功"
            return 0
        fi
        warp-cli --accept-tos disconnect >> "$LOG_FILE" 2>&1 || true
        case "$attempt" in
            1) delay=5 ;;
            2) delay=15 ;;
            *) delay=0 ;;
        esac
        [ "$delay" -gt 0 ] && sleep "$delay"
    done
    return 1
}

if [ "$warp_cli_available" = true ]; then
    # 可选：强制指定隧道端点。默认空 = 不覆盖，沿用 API 下发的端点。
    # 只有在"默认端点被网络针对、同段另一个端口却可达"时才需要（例如 162.159.198.2:8095）。
    if [ -n "${WARP_ENDPOINT:-}" ]; then
        if warp-cli --accept-tos tunnel endpoint set "$WARP_ENDPOINT" >> "$LOG_FILE" 2>&1; then
            log "🎯 已指定 WARP 端点: ${WARP_ENDPOINT}"
        else
            log "⚠️ WARP_ENDPOINT=${WARP_ENDPOINT} 设置失败，沿用 API 下发的端点"
        fi
    fi

    log "🔍 检测 WARP 注册状态..."
    if is_warp_connected; then
        log "🌐 WARP 已连接"
    elif acquire_warp_lock 30; then
        if ! has_registration; then
            log "🆕 未注册，自动注册免费版..."
            if ! warp-cli --accept-tos registration new >> "$LOG_FILE" 2>&1; then
                log "⚠️ registration new 命令失败"
            fi
            if wait_for_registration "$WARP_REGISTRATION_TIMEOUT"; then
                log "✅ 免费版注册完成"
                # 顺序很重要：没有注册时 set 协议必然报 Missing registration
                if ! apply_masque_protocol >> "$LOG_FILE" 2>&1; then
                    log "⚠️ MASQUE 协议设置失败，将沿用 network policy 默认协议"
                fi
            else
                log "⚠️ 注册超时，代理将暂时使用直连，健康检测稍后重试"
                explain_registration_failure
                # 客户端失败时已经把 organization 写进 settings.json 且不回滚，
                # 不清掉的话下一轮 registration new 又走团队注册，永远注册不出来
                force_clear_registration_org || true
            fi
        else
            log "⚡ 检测到现有 $(get_account_type) 注册"
        fi

        if has_registration; then
            if ! warp-cli --accept-tos mode warp+doh >> "$LOG_FILE" 2>&1; then
                log "⚠️ WARP 模式设置失败"
            fi
            if ! connect_warp; then
                log "⚠️ WARP 暂时无法连接，代理将使用直连，健康检测继续恢复"
            fi
        fi
        release_warp_lock
    else
        log "⚠️ 无法取得 WARP 操作锁，跳过自动配置"
    fi
fi

# 代理端口只在 WARP 真正连上之后再开放。FAIL_CLOSED=1（默认）时，
# 连不上就干脆不监听：客户端立刻收到 connection refused，
# 而不是在不知情的情况下走宿主直连（旧行为是 fail-open）。
if fail_closed_enabled && ! is_warp_connected; then
    log "🔒 FAIL_CLOSED=1：WARP 未连通，代理端口保持关闭（不会静默走直连）"
else
    /usr/local/bin/gost-setup.sh start || log "⚠️ GOST 启动失败，交由健康检测重试"
fi

log "📋 正在启动日志监控..."
/usr/local/bin/log-monitor.sh > /dev/null 2>&1 &

log "🩺 正在启动健康检测..."
/usr/local/bin/health-check.sh > /dev/null 2>&1 &

echo ""
echo "========================================"
echo "  🥝 vh-warp Cloudflare WARP 隐私保护 + 网络加速"
echo ""
echo "  📝 下一步："
echo "  1) docker exec -it vh-warp bash"
echo "  2) vhwarp"
echo ""
echo "  🔧 配置选项："
echo "  1) WARP 免费版 (MASQUE)"
echo "  2) Teams / Zero Trust"
echo "  3) WARP+ (License Key)"
echo ""
echo "  🌐 SOCKS5/HTTP: 127.0.0.1:${PROXY_PORT} (默认仅本机)"
echo "  ⚠️  首次配置可能需等待 3 分钟，请耐心等待"
echo "========================================"
echo ""

log "✅ 日志监控已启动"
log "✅ 健康检测已启动"

# PID 1 是 bash：必须自己接管 SIGTERM/SIGINT，否则 docker stop 只能打满
# grace period 再 SIGKILL，warp-svc/gost 会被硬杀，路由与 DNS 状态来不及清理。
SHUTDOWN=0
on_signal() {
    [ "$SHUTDOWN" = 1 ] && return
    SHUTDOWN=1
    log "🛑 收到 SIG$1，开始优雅停止"
    # 先停看护进程，避免它们在我们退出时又把服务拉起来
    pkill -TERM -f "health-check.sh" 2>/dev/null || true
    pkill -TERM -f "log-monitor.sh" 2>/dev/null || true
    sleep 1
    /usr/local/bin/gost-setup.sh stop > /dev/null 2>&1 || true
    warp-cli --accept-tos disconnect > /dev/null 2>&1 || true
    if [ -n "${WARP_PID:-}" ] && kill -0 "$WARP_PID" 2>/dev/null; then
        kill -TERM "$WARP_PID" 2>/dev/null || true
        local i=0
        while [ "$i" -lt 10 ] && kill -0 "$WARP_PID" 2>/dev/null; do
            sleep 0.5
            i=$((i + 1))
        done
        kill -KILL "$WARP_PID" 2>/dev/null || true
    fi
    pkill -KILL -x gost 2>/dev/null || true
    log "✅ 已停止"
    exit 0
}
trap 'on_signal TERM' TERM
trap 'on_signal INT' INT

# PID 1 监督循环：warp-svc 崩溃或被健康检测主动重启（内存回收）后自动拉起，
# 容器不再因为 warp-svc 退出而整体退出。
log "🛡️ 进入 warp-svc 监督模式"
svc_restart_delay=5
while true; do
    wait "$WARP_PID"
    rc=$?
    [ "$SHUTDOWN" = 1 ] && exit 0
    log "⚠️ warp-svc 已退出 (exit=${rc})，${svc_restart_delay} 秒后自动重启"
    sleep "$svc_restart_delay"
    start_warp_svc
    sleep 15
    if kill -0 "$WARP_PID" 2>/dev/null; then
        svc_restart_delay=5
        if ! wait_for_warp_cli "$WARP_CLI_TIMEOUT"; then
            log "⚠️ warp-svc 重启后 warp-cli 未就绪"
        fi
    else
        if [ "$svc_restart_delay" -lt 60 ]; then
            svc_restart_delay=$((svc_restart_delay * 2))
        fi
        log "⚠️ warp-svc 启动后立即退出，重启间隔调整为 ${svc_restart_delay} 秒"
    fi
done
