#!/bin/bash

# WARP 容器入口：启动 warp-svc，自动注册/连接 WARP，可选启动 GOST 代理

set -uo pipefail

LOG_DIR="${LOG_DIR:-/var/log/warp-gost}"
LOG_FILE="$LOG_DIR/startup.log"
WARP_DATA_DIR="${WARP_DATA_DIR:-/var/lib/cloudflare-warp}"
WARP_CONNECT_TIMEOUT="${WARP_CONNECT_TIMEOUT:-60}"
START_GOST="${START_GOST:-true}"

mkdir -p "$LOG_DIR" "$WARP_DATA_DIR"

log() {
    local msg="$(date '+%Y-%m-%d %H:%M:%S') $1"
    # 同时写日志文件与 stderr：旧实现把日志丢进文件，docker logs 里什么都不剩。
    echo "$msg" | tee -a "$LOG_FILE" >&2
}

source /usr/local/bin/warp-common.sh

cleanup() {
    log "收到停止信号，退出中..."
    [ -n "${WARP_SVC_PID:-}" ] && kill -TERM "$WARP_SVC_PID" 2>/dev/null || true
    [ -n "${MONITOR_PID:-}" ] && kill -TERM "$MONITOR_PID" 2>/dev/null || true
    /usr/local/bin/gost-setup.sh stop > /dev/null 2>&1 || true
    exit 0
}

# 严格 POSIX 信号处理：旧实现在 sh 下不响应 SIGTERM，
# docker stop 要等满 10s 再 SIGKILL，端口可能来不及真正关闭。
trap cleanup SIGTERM SIGINT

main() {
    log "=========================================="
    log "VH-WARP 启动"
    log "=========================================="

    # 上一轮 SIGKILL 可能留下锁目录
    if [ -d "$WARP_LOCK_DIR" ]; then
        local old_pid
        old_pid=$(cat "$WARP_LOCK_DIR/pid" 2>/dev/null)
        if [ -z "$old_pid" ] || ! kill -0 "$old_pid" 2>/dev/null; then
            log "清理残留注册锁 $WARP_LOCK_DIR（pid=${old_pid:-空}）"
            rm -rf "$WARP_LOCK_DIR"
        fi
    fi

    log "准备 warp-svc 运行环境..."
    chmod 755 /usr/bin/warp-cli /usr/bin/warp-svc 2>/dev/null || true
    chmod 700 "$WARP_DATA_DIR" 2>/dev/null || true

    log "启动 warp-svc..."
    /usr/bin/warp-svc > "$LOG_DIR/warp-svc.log" 2>&1 &
    WARP_SVC_PID=$!
    sleep 2

    if ! kill -0 "$WARP_SVC_PID" 2>/dev/null; then
        log "❌ warp-svc 启动失败，见 $LOG_DIR/warp-svc.log"
        exit 1
    fi
    log "✅ warp-svc 已启动（PID=${WARP_SVC_PID}）"

    local warp_cli_available=false
    if wait_for_warp_cli 60; then
        warp_cli_available=true
        log "✅ warp-cli 已就绪"
    else
        log "⚠️ warp-cli 响应超时，跳过自动注册"
    fi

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
        local retry_count=0
        local max_retries=3

        while [ $retry_count -lt $max_retries ]; do
            if has_registration; then
                log "✅ 已找到 WARP 注册"
                break
            fi

            log "⚠️ 未找到注册，尝试注册（第 $((retry_count + 1))/$max_retries 次）..."
            local reg_start=$(date +%s)
            warp-cli --accept-tos registration new > "$LOG_DIR/registration.log" 2>&1
            local reg_rc=$?

            if [ $reg_rc -eq 0 ]; then
                log "⚠️ 注册未完成，请手动执行 init-warp.sh"
                break
            else
                log "❌ 免费版注册失败（rc=$reg_rc），尝试重新连接 warp-svc..."
                pkill -9 -x warp-svc 2>/dev/null || true
                sleep 5
                /usr/bin/warp-svc >> "$LOG_DIR/warp-svc.log" 2>&1 &
                WARP_SVC_PID=$!
                sleep 3
                if ! wait_for_warp_cli 30; then
                    log "❌ warp-svc 重启后 warp-cli 仍不可用"
                    break
                fi
            fi
            retry_count=$((retry_count + 1))
        done

        if ! has_registration; then
            log "⚠️ 没有有效注册，尝试自动注册（等待 ${WARP_CONNECT_TIMEOUT} 秒）..."
            warp-cli --accept-tos registration new > /dev/null 2>&1
            if wait_for_registration "$WARP_CONNECT_TIMEOUT"; then
                log "✅ 自动注册成功"
            else
                log "⚠️ 注册超时，代理将暂时使用直连，健康检测稍后重试"
                explain_registration_failure
                # 客户端失败时已经把 organization 写进 settings.json 且不回滚，
                # 不清掉的话下一轮 registration new 又走团队注册，永远注册不出来
                force_clear_registration_org || true
            fi
        fi

        if has_registration; then
            log "🔗 连接 WARP..."
            warp-cli --accept-tos connect > /dev/null 2>&1 || true

            if wait_for_connected "$WARP_CONNECT_TIMEOUT"; then
                log "✅ WARP 已连接"
                # MASQUE 必须在注册之后设置，且 teams 策略下不支持自由切换
                if apply_masque_protocol > /dev/null 2>&1; then
                    log "🚀 已切换至 MASQUE 协议"
                else
                    log "⚠️ MASQUE 仅对支持该协议的账户可用，保持默认协议"
                fi
            else
                log "⚠️ WARP 连接超时，继续尝试..."
            fi
        fi

        # 只在真的连通时才开端口；FAIL_CLOSED 下否则宁可不监听
        if [ "$START_GOST" = true ]; then
            if is_warp_connected; then
                log "启动 GOST 代理..."
                /usr/local/bin/gost-setup.sh start
            elif fail_closed_enabled; then
                log "⚠️ WARP 未连通，FAIL_CLOSED=1，代理端口保持关闭"
            else
                log "启动 GOST 代理（FAIL_CLOSED=0）..."
                /usr/local/bin/gost-setup.sh start
            fi
        fi

        log "启动健康监测..."
        /usr/local/bin/health-check.sh monitor >> "$LOG_DIR/health-monitor.log" 2>&1 &
        MONITOR_PID=$!
    fi

    log "=========================================="
    log "启动完成"
    log "=========================================="

    wait "$WARP_SVC_PID"
}

main "$@"
