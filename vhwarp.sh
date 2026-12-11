#!/bin/bash

# WARP 配置管理工具（容器内菜单）

set -uo pipefail

source /usr/local/bin/warp-common.sh

# 菜单里的提示不能刷到监控日志里
log() {
    echo "$(date '+%Y-%m-%d %H:%M:%S') $1" >&2
}

clear_screen() {
    clear 2>/dev/null || printf '\033c'
}

print_banner() {
    echo ""
    echo "╔══════════════════════════════════════════════════════╗"
    echo "║              VH-WARP 配置工具                        ║"
    echo "╚══════════════════════════════════════════════════════╝"
    echo ""
}

show_current_status() {
    echo "当前状态："
    if timeout 10 warp-cli --accept-tos status 2>/dev/null | grep -q "Connected"; then
        echo "  WARP: ✅ 已连接"
    else
        echo "  WARP: ❌ 未连接"
    fi

    if has_registration; then
        local acc_type
        acc_type=$(get_account_type)
        echo "  注册: ✅ ${acc_type}"
    else
        echo "  注册: ❌ 无注册"
    fi

    if check_gost_port; then
        echo "  代理: ✅ 端口 ${PROXY_PORT} 监听中"
    else
        echo "  代理: ❌ 端口未监听"
    fi
    echo ""
}

check_gost_port() {
    (exec 3<>/dev/tcp/127.0.0.1/${PROXY_PORT}) 2>/dev/null
}

configure_free() {
    clear_screen
    print_banner
    echo "🔧 配置免费版 WARP"
    echo ""

    if has_registration; then
        echo "检测到已有注册，将先删除..."
        acquire_warp_lock 60 || { echo "❌ 获取锁失败"; return 1; }
        warp-cli --accept-tos registration delete > /dev/null 2>&1
        wait_for_registration_deleted 30
        release_warp_lock
    fi

    echo "正在注册免费版..."
    warp-cli --accept-tos registration new > /dev/null 2>&1
    if ! wait_for_registration; then
        echo "❌ 注册失败"
        log "WARP Free 注册失败"
        explain_registration_failure
        force_clear_registration_org || true
        finish_configuration
        return 1
    fi

    echo "✅ 注册成功（设备 ID: $(registration_info | sed -n 's/^Device ID: *//p' | head -1)）"
    echo "正在连接 WARP..."
    warp-cli --accept-tos connect > /dev/null 2>&1 || true

    if wait_for_connected 60; then
        echo "✅ WARP 已连接"
    else
        echo "⚠️ WARP 连接超时，可稍后在容器内重试"
    fi

    finish_configuration
}

configure_teams() {
    clear_screen
    print_banner
    echo "🔧 配置 Teams/Zero Trust"
    echo ""
    echo "请先在 Cloudflare Zero Trust Dashboard 生成 Token："
    echo "  Settings → WARP Client → Device enrollment → 添加规则 → 复制 Token URL"
    echo ""
    echo "Token URL 形如："
    echo "  com.cloudflare.warp://<team>.cloudflareaccess.com/auth?token=<JWT>"
    echo ""
    read -rp "粘贴 Token URL: " token_url

    if [ -z "$token_url" ]; then
        echo "❌ 未输入 Token URL"
        finish_configuration
        return 1
    fi

    if has_registration; then
        echo "检测到已有注册，将先删除..."
        acquire_warp_lock 60 || { echo "❌ 获取锁失败"; return 1; }
        warp-cli --accept-tos registration delete > /dev/null 2>&1
        wait_for_registration_deleted 30
        release_warp_lock
    fi

    echo "⏳ 正在注册 Teams Token（有效期只有 60 秒，浏览器跳转后请立刻粘贴）..."
    local token_out token_rc
    token_out=$(warp-cli --accept-tos registration token "$token_url" 2>&1)
    token_rc=$?
    if [ "$token_rc" -ne 0 ]; then
        log "Teams Token 注册失败: $token_out"
        case "$token_out" in
            *"communicate with the WARP API"*)
                echo "❌ 注册请求没拿到应答：TCP 被重置 / API 不可达"
                echo "   这不是 Token 过期。可用: docker exec <容器> grep -i 'Request failed' /var/log/warp-gost/warp-svc.log"
                echo "   日志里若是 ConnectionReset，说明这条网络到云端注册接口被拦，换网络或走代理再试"
                ;;
            *"Invalid JWT"*|*"Invalid claim"*|*"expired"*)
                echo "❌ Token 无效或已过期（有效期 60 秒），请重新获取后立刻粘贴"
                ;;
            *)
                echo "❌ Teams Token 注册失败：${token_out:-未知错误}"
                ;;
        esac
        force_clear_registration_org || true
        finish_configuration
        return 1
    fi
    if ! wait_for_registration; then
        echo "❌ Teams 注册超时"
        log "Teams 注册未产生 Device ID"
        force_clear_registration_org || true
        finish_configuration
        return 1
    fi
    if [ "$(get_account_type)" != "Teams" ]; then
        echo "❌ 注册未关联到 Teams Organization，请重新获取 Token URL"
        log "Teams 账户类型验证失败"
        force_clear_registration_org || true
        finish_configuration
        return 1
    fi

    echo "✅ 注册成功"
    echo "正在连接 WARP..."
    warp-cli --accept-tos connect > /dev/null 2>&1 || true

    if wait_for_connected 60; then
        echo "✅ WARP 已连接"
    else
        echo "⚠️ WARP 连接超时，可稍后在容器内重试"
    fi

    finish_configuration
}

test_connection() {
    clear_screen
    print_banner
    echo "🧪 测试连接"
    echo ""

    if ! check_gost_port; then
        echo "❌ 代理端口 ${PROXY_PORT} 未监听"
        echo ""
        read -rp "按回车返回..."
        return 1
    fi

    echo "通过代理请求 cloudflare.com/cdn-cgi/trace..."
    local out
    out=$(timeout 10 curl -s --max-time 10 \
        --proxy "http://127.0.0.1:${PROXY_PORT}" \
        "https://www.cloudflare.com/cdn-cgi/trace" 2>/dev/null)
    if [ -z "$out" ]; then
        echo "❌ 请求失败"
    else
        echo "出口: $(echo "$out" | sed -n 's/^ip=//p' | head -1)"
        echo "warp: $(echo "$out" | sed -n 's/^warp=//p' | head -1)"
        echo "colo: $(echo "$out" | sed -n 's/^colo=//p' | head -1)"
    fi
    echo ""
    read -rp "按回车返回..."
}

show_status() {
    clear_screen
    print_banner
    show_current_status
    echo "=== WARP 状态 ==="
    timeout 10 warp-cli --accept-tos status 2>/dev/null || echo "无法获取状态"
    echo ""
    echo "=== 注册信息 ==="
    timeout 15 warp-cli --accept-tos registration show 2>/dev/null || echo "无注册信息"
    echo ""
    read -rp "按回车返回..."
}

finish_configuration() {
    echo ""
    echo "提示：重启容器后配置生效"
    echo "  docker restart <容器名>"
    echo ""
    read -rp "按回车返回主菜单..."
}

main_menu() {
    while true; do
        clear_screen
        print_banner
        show_current_status
        echo "  1) 配置免费版 WARP"
        echo "  2) 配置 Teams / Zero Trust"
        echo "  3) 测试连接"
        echo "  4) 查看状态"
        echo "  5) 退出"
        echo ""
        read -rp "请选择 [1-5]: " choice

        case "$choice" in
            1) configure_free ;;
            2) configure_teams ;;
            3) test_connection ;;
            4) show_status ;;
            5) echo "退出"; exit 0 ;;
            *) echo "无效选项" ; sleep 1 ;;
        esac
    done
}

main_menu
