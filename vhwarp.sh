#!/bin/bash

LOG_FILE="/var/log/warp-gost/vhwarp.log"
mkdir -p /var/log/warp-gost
source /usr/local/bin/warp-common.sh

log() {
    echo "[$(date +'%Y-%m-%d %H:%M:%S')] $1" | tee -a "$LOG_FILE"
}

check_warp_svc() {
    if ! pgrep -x "warp-svc" > /dev/null; then
        echo "❌ 错误: warp-svc 未运行"
        return 1
    fi
    return 0
}

wait_for_connected() {
    local max_attempts=${1:-60}
    local count=0
    while [ $count -lt $max_attempts ]; do
        local status
        status=$(warp-cli --accept-tos status 2>/dev/null)
        echo "$status" >> "$LOG_FILE"
        if echo "$status" | grep -q "Connected" 2>/dev/null; then
            return 0
        fi
        echo -n "."
        sleep 3
        count=$((count + 1))
    done
    return 1
}

wait_for_registration() {
    local i=0
    while [ $i -lt 30 ]; do
        if warp-cli --accept-tos registration show 2>/dev/null | grep -q "Device ID"; then
            echo ""
            return 0
        fi
        echo -n "."
        sleep 2
        i=$((i + 1))
    done
    echo ""
    return 1
}

clean_config() {
    echo "🧹 正在清理旧配置..."
    log "清理旧配置..."
    warp-cli --accept-tos disconnect > /dev/null 2>&1 || true
    if has_registration; then
        warp-cli --accept-tos registration delete >> "$LOG_FILE" 2>&1 || true
        if ! wait_for_registration_deleted 30; then
            echo "❌ 旧注册删除超时，请稍后重试"
            log "旧注册删除未在 30 秒内完成"
            return 1
        fi
    fi
    return 0
}

begin_configuration() {
    if ! acquire_warp_lock 30; then
        echo "❌ 另一个 WARP 配置或恢复操作正在进行，请稍后重试"
        return 1
    fi
}

finish_configuration() {
    echo "MONITORING" > /var/log/warp-gost/health-state.txt
    rm -f /var/log/warp-gost/health-failure-since.txt
    release_warp_lock
}

configure_free() {
    echo ""
echo "📡 正在配置 WARP 免费版..."
echo "📡 协议: MASQUE"

    if ! check_warp_svc; then
        return 1
    fi

    local current_type confirm
    current_type=$(get_account_type)
    if [ "$current_type" = "WARP+" ] || [ "$current_type" = "Teams" ]; then
        echo "⚠️ 当前账户为 ${current_type}，切换到 Free 将删除当前设备注册。"
        read -r -p "确认继续？(y/N): " confirm
        if [ "$confirm" != "y" ] && [ "$confirm" != "Y" ]; then
            echo "↩️ 已取消"
            return 0
        fi
    fi

    begin_configuration || return 1

    if ! clean_config; then
        finish_configuration
        return 1
    fi
    log "开始配置 WARP Free"

    warp-cli --accept-tos registration new > /dev/null 2>&1
    if ! wait_for_registration; then
        echo "❌ 注册失败"
        log "WARP Free 注册失败"
        explain_registration_failure
        force_clear_registration_org || true
        finish_configuration
        return 1
    fi

    # set 协议必须在注册之后，否则报 Missing registration
    if ! apply_masque_protocol > /dev/null 2>&1; then
        echo "⚠️ MASQUE 协议设置失败，将沿用默认隧道协议"
        log "MASQUE 协议设置失败"
    fi

    warp-cli --accept-tos mode warp+doh > /dev/null 2>&1
    sleep 1

    warp-cli --accept-tos connect > /dev/null 2>&1
    echo -n "⏳ 正在连接（最长等待 3 分钟）..."
    if wait_for_connected 60; then
        echo ""
        echo "✅ WARP 免费版连接成功 (MASQUE)"
        log "WARP Free 配置成功"
        show_status

        echo ""
        echo "🔍 检查 GOST 代理..."
        if /usr/local/bin/gost-setup.sh start; then
            echo "✅ GOST 代理已启动，端口: ${PROXY_PORT}"
        else
            echo "❌ GOST 代理启动失败"
        fi
    else
        echo ""
        echo "❌ WARP 连接失败"
        log "WARP Free 连接失败"
        finish_configuration
        return 1
    fi
    finish_configuration
}

configure_teams() {
    echo ""
    echo "🔧 正在配置 Teams / Zero Trust..."
    echo "🔗 从 https://<团队名>.cloudflareaccess.com/warp 获取 Token URL"

    if ! check_warp_svc; then
        return 1
    fi

    read -p "请输入 Teams Token URL: " token_url

    if [ -z "$token_url" ]; then
        echo "❌ Token URL 不能为空"
        return 1
    fi

    begin_configuration || return 1

    if ! clean_config; then
        finish_configuration
        return 1
    fi
    log "开始配置 Teams"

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

    warp-cli --accept-tos mode warp+doh > /dev/null 2>&1
    sleep 1

    warp-cli --accept-tos connect > /dev/null 2>&1
    echo -n "⏳ 正在连接（最长等待 5 分钟）..."
    if wait_for_connected 100; then
        echo ""
        echo "✅ Teams 连接成功"
        log "Teams 配置成功"
        show_status

        echo ""
        echo "🔍 检查 GOST 代理..."
        if /usr/local/bin/gost-setup.sh start; then
            echo "✅ GOST 代理已启动，端口: ${PROXY_PORT}"
        else
            echo "❌ GOST 代理启动失败"
        fi
    else
        echo ""
        echo "❌ Teams 连接失败"
        echo ""
        echo "当前状态:"
        warp-cli --accept-tos status
        echo ""
        echo "日志: $LOG_FILE"
        log "Teams 连接失败"
        finish_configuration
        return 1
    fi
    finish_configuration
}

configure_plus() {
    echo ""
    echo "💎 正在配置 WARP+..."

    if ! check_warp_svc; then
        return 1
    fi

    read -p "请输入 WARP+ License Key: " license_key

    if [ -z "$license_key" ]; then
        echo "❌ License Key 不能为空"
        return 1
    fi

    begin_configuration || return 1

    if ! clean_config; then
        finish_configuration
        return 1
    fi
    log "开始配置 WARP+"

    warp-cli --accept-tos registration new > /dev/null 2>&1
    if ! wait_for_registration; then
        echo "❌ 注册失败"
        log "WARP+ 注册失败"
        finish_configuration
        return 1
    fi

    if ! warp-cli --accept-tos registration license "$license_key" > /dev/null 2>&1; then
        echo "❌ License 应用失败，请检查 Key 或设备数量限制"
        log "WARP+ License 命令失败"
        finish_configuration
        return 1
    fi
    sleep 2
    if [ "$(get_account_type)" != "WARP+" ]; then
        echo "❌ License 未生效，当前注册不是 WARP+"
        log "WARP+ 账户类型验证失败"
        finish_configuration
        return 1
    fi

    warp-cli --accept-tos mode warp+doh > /dev/null 2>&1
    sleep 1

    warp-cli --accept-tos connect > /dev/null 2>&1
    echo -n "⏳ 正在连接（最长等待 3 分钟）..."
    if wait_for_connected 60; then
        echo ""
        echo "✅ WARP+ 连接成功"
        log "WARP+ 配置成功"
        show_status

        echo ""
        echo "🔍 检查 GOST 代理..."
        if /usr/local/bin/gost-setup.sh start; then
            echo "✅ GOST 代理已启动，端口: ${PROXY_PORT}"
        else
            echo "❌ GOST 代理启动失败"
        fi
    else
        echo ""
        echo "❌ WARP+ 连接失败"
        log "WARP+ 连接失败"
        finish_configuration
        return 1
    fi
    finish_configuration
}

show_status() {
    echo ""
    echo "========================================"
    echo "  📊 当前状态"
    echo "========================================"
    warp-cli --accept-tos status
    echo ""
    local reg_info
    reg_info=$(warp-cli --accept-tos registration show 2>/dev/null)
    if echo "$reg_info" | grep -q "Organization"; then
        echo "👥 账户类型: Teams (Zero Trust)"
    elif echo "$reg_info" | grep -qE "Premium|Unlimited|WARP[+]"; then
        echo "💎 账户类型: WARP+"
    elif echo "$reg_info" | grep -q "Device ID"; then
        echo "📡 账户类型: WARP 免费版"
    else
        echo "⭕ 账户类型: 未配置"
    fi
    echo ""
    if pgrep -x "gost" > /dev/null; then
        echo "✅ GOST 代理: 运行中（端口 ${PROXY_PORT}）"
    else
        echo "⭕ GOST 代理: 已停止"
    fi
    echo "========================================"
    echo ""
}

reset_config() {
    echo "🔄 正在重置配置..."

    if ! check_warp_svc; then
        return 1
    fi

    read -p "确认重置？(y/n): " confirm
    if [ "$confirm" != "y" ] && [ "$confirm" != "Y" ]; then
        echo "↩️ 已取消"
        return 0
    fi

    begin_configuration || return 1

    log "重置配置"
    warp-cli --accept-tos disconnect > /dev/null 2>&1 || true
    sleep 2
    warp-cli --accept-tos registration delete > /dev/null 2>&1 || true
    sleep 2

    echo "✅ 配置已重置"
    finish_configuration
}

pushdeer_menu() {
    local pushkey_file="/var/lib/cloudflare-warp/pushdeer.key"

    while true; do
        clear
        echo ""
echo "========================================"
echo "       🔔 PushDeer 断线通知"
echo "========================================"
        echo ""
        local current_key=""
        if [ -f "$pushkey_file" ]; then
            current_key=$(cat "$pushkey_file" 2>/dev/null)
            echo "  ✅ 状态: 已启用"
            echo "  Key:  ${current_key:0:8}..."
        else
            echo "  ⭕ 状态: 未启用"
        fi
        echo ""
        echo "1) 设置 / 更新 PushKey"
        echo "2) 测试推送通知"
        echo "3) 关闭通知"
        echo "0) 返回主菜单"
        echo ""
        echo "========================================"
        read -p "请选择 [0-3]: " choice

        case $choice in
            1)
                echo ""
                read -p "请输入 PushDeer PushKey: " new_key
                if [ -n "$new_key" ]; then
                    echo "$new_key" > "$pushkey_file"
                    chmod 600 "$pushkey_file" 2>/dev/null || true
                    echo "📥 PushKey 已保存。"
                    echo "📨 正在发送测试通知..."
                    if pushdeer_send "vh-warp 已就绪" "$(printf 'PushDeer 通知已成功配置！\n从现在开始，WARP 每次断线、重连、急救我都会第一时间告诉你！\n\n祝你网络永不断线！')" "$new_key"; then
                        echo "📨 测试通知已发送！"
                    else
                        echo "⚠️ 测试通知发送失败，请检查 PushKey 或容器网络"
                    fi
                    log "PushDeer 已配置"
                fi
                read -p "按回车键继续..."
                ;;
            2)
                if [ ! -f "$pushkey_file" ]; then
                    echo ""
                    echo "⚠️ 尚未配置 PushKey，请先设置。"
                else
                    echo ""
                    echo "📨 正在发送测试通知..."
                    if pushdeer_send "测试通知" "$(printf '如果你收到这条消息，说明 PushDeer 工作正常！\n\nvh-warp 断线监控一切就绪！')"; then
                        echo "📨 测试通知已发送！"
                    else
                        echo "⚠️ 发送失败，请检查网络或 PushKey"
                    fi
                fi
                read -p "按回车键继续..."
                ;;
            3)
                echo ""
                read -p "确认关闭 PushDeer 通知？(y/n): " confirm
                if [ "$confirm" = "y" ] || [ "$confirm" = "Y" ]; then
                    rm -f "$pushkey_file"
                    echo "🔕 PushDeer 通知已关闭。"
                    log "PushDeer 已关闭"
                else
                    echo "↩️ 已取消"
                fi
                read -p "按回车键继续..."
                ;;
            0)
                return
                ;;
            *)
                echo "⚠️ 无效选择，请重新输入"
                sleep 1
                ;;
        esac
    done
}

show_banner() {
    local current_time
    current_time=$(date +'%Y-%m-%d %H:%M:%S')
    clear
    echo ""
    echo "  ██╗   ██╗██╗  ██╗       ██╗    ██╗ █████╗ ██████╗ ██████╗ "
    echo "  ██║   ██║██║  ██║       ██║    ██║██╔══██╗██╔══██╗██╔══██╗"
    echo "  ██║   ██║███████║       ██║ █╗ ██║███████║██████╔╝██████╔╝"
    echo "  ╚██╗ ██╔╝██╔══██║       ██║███╗██║██╔══██║██╔══██╗██╔═══╝ "
    echo "   ╚████╔╝ ██║  ██║       ╚███╔███╔╝██║  ██║██║  ██║██║     "
    echo "    ╚═══╝  ╚═╝  ╚═╝        ╚══╝╚══╝ ╚═╝  ╚═╝╚═╝  ╚═╝╚═╝     "
    echo ""
    echo "  ─────────────────────────────────────────────────────────"
    echo "    ☁️  Cloudflare WARP 隐私保护 · 网络加速"
    echo "    📂 github.com/uxiaohan/vh-warp    🕐 $current_time"
    echo "  ─────────────────────────────────────────────────────────"
    echo ""
    echo "  👋 欢迎使用 vh-warp！隐私保护 + 网络加速一步到位"
    echo "     基于 Cloudflare WARP，支持 Free / Plus / Teams"
    echo ""
}

str_visual_width() {
    local str="$1"
    local chars=${#str}
    local bytes
    bytes=$(echo -n "$str" | wc -c)
    echo $(((chars + bytes) / 2))
}

show_menu() {
    show_banner
    local box_w=48

    menu_line() {
        local text="$1"
        local w
        w=$(str_visual_width "$text")
        local pad=$((box_w - 4 - w))
        local spaces
        spaces=$(printf '%*s' "$pad" '')
        echo "  |  ${text}${spaces} |"
    }

    draw_line() {
        local c="$1" l="$2" r="$3"
        local n=$((box_w - 3))
        local line
        line=$(printf '%*s' "$n" '' | tr ' ' "$c")
        echo "  ${l}${line}${r}"
    }

    draw_line "=" "+" "+"
menu_line "vh-warp 配置工具"
draw_line "=" "+" "+"
menu_line "1)  WARP 免费版       MASQUE 协议，无需账号"
menu_line "2)  Teams / Zero Trust  输入 Token URL"
menu_line "3)  WARP+ (License Key)  输入 License Key"
menu_line "4)  查看当前状态"
menu_line "5)  重置并清理配置"
menu_line "6)  PushDeer 断线通知"
menu_line "0)  退出"
    draw_line "=" "+" "+"
    echo ""
}

main() {
    while true; do
        show_menu
        read -p "  请选择 [0-6]: " choice

        case $choice in
            1) configure_free ;;
            2) configure_teams ;;
            3) configure_plus ;;
            4) show_status ;;
            5) reset_config ;;
            6) pushdeer_menu ;;
            0)
                echo "👋 再见！"
                exit 0
                ;;
            *)
                echo "⚠️ 无效选择，请重新输入"
                sleep 1
                ;;
        esac
        read -p "按回车键继续..."
    done
}

main
