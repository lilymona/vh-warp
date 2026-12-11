#!/bin/bash

WARP_LOCK_DIR="${WARP_LOCK_DIR:-/run/lock/vh-warp-registration.lock}"
# 端口只在 gost-setup 里被用到过，而 health-check / 菜单各写死了一份 1111，
# 改 PROXY_PORT 后健康检测会一直判定"端口未监听"。统一到一处。
PROXY_PORT="${PROXY_PORT:-1111}"

# warp-cli 在 warp-svc 卡死时会无限挂起。用同名函数遮蔽二进制，
# 调用点无需改动；内部使用绝对路径避免函数递归。
WARP_CLI_BIN="${WARP_CLI_BIN:-/usr/bin/warp-cli}"
WARP_CLI_CMD_TIMEOUT="${WARP_CLI_CMD_TIMEOUT:-60}"

warp-cli() {
    timeout "${WARP_CLI_CMD_TIMEOUT}s" "$WARP_CLI_BIN" "$@"
}

warp_cli_ready() {
    warp-cli --accept-tos status > /dev/null 2>&1
}

# FAIL_CLOSED=1（默认）：WARP 未连通时不开代理端口，客户端会立即失败，
# 而不是在不知情的情况下走宿主直连。设为 0 恢复旧行为。
fail_closed_enabled() {
    [ "${FAIL_CLOSED:-1}" != "0" ]
}

wait_for_warp_cli() {
    local timeout="${1:-60}"
    local elapsed=0
    while [ "$elapsed" -lt "$timeout" ]; do
        if warp_cli_ready; then
            return 0
        fi
        sleep 1
        elapsed=$((elapsed + 1))
    done
    return 1
}

registration_info() {
    warp-cli --accept-tos registration show 2>/dev/null
}

has_registration() {
    registration_info | grep -q "Device ID"
}

wait_for_registration() {
    local timeout="${1:-60}"
    local elapsed=0
    while [ "$elapsed" -lt "$timeout" ]; do
        if has_registration; then
            return 0
        fi
        sleep 2
        elapsed=$((elapsed + 2))
    done
    return 1
}

wait_for_registration_deleted() {
    local timeout="${1:-30}"
    local elapsed=0
    while [ "$elapsed" -lt "$timeout" ]; do
        if ! has_registration; then
            return 0
        fi
        sleep 1
        elapsed=$((elapsed + 1))
    done
    return 1
}

is_warp_connected() {
    warp-cli --accept-tos status 2>/dev/null | grep -q "Connected"
}

wait_for_connected() {
    local timeout="${1:-180}"
    local elapsed=0
    while [ "$elapsed" -lt "$timeout" ]; do
        if is_warp_connected; then
            return 0
        fi
        sleep 3
        elapsed=$((elapsed + 3))
    done
    return 1
}

get_account_type() {
    local info
    info=$(registration_info)
    if echo "$info" | grep -q "Organization"; then
        echo "Teams"
    elif echo "$info" | grep -qE "Premium|Unlimited|WARP[+]"; then
        echo "WARP+"
    elif echo "$info" | grep -q "Device ID"; then
        echo "Free"
    else
        echo "Unknown"
    fi
}

# MASQUE 协议只能在"已有注册"之后设置：没有注册时 warp-cli 会报
# "Missing registration"，而 Cloudflare 的 network policy 默认恰好是 MASQUE，
# 所以旧顺序（先 set 再 new）只是碰巧没出事，日志里那条警告才是真实错误。
# 返回值：0=已设置，1=没有注册可设置，其它=warp-cli 失败。
apply_masque_protocol() {
    has_registration || return 1
    warp-cli --accept-tos tunnel protocol set MASQUE
}

WARP_SETTINGS_FILE="${WARP_SETTINGS_FILE:-/var/lib/cloudflare-warp/settings.json}"

# 残留的 Zero Trust 组织配置会让 registration new 走"团队注册"流程：
# 它只把 organization 写进 settings.json 就返回成功，既不产生注册也不报错，
# 于是 entrypoint 里只会看到"注册超时"，真正原因被吞掉。
registration_org() {
    [ -f "$WARP_SETTINGS_FILE" ] || return 0
    sed -n 's/.*"organization"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$WARP_SETTINGS_FILE" 2>/dev/null | head -1
}

# 注册没出来时补一句人话，说明到底是网络问题还是残留团队配置在挡路
explain_registration_failure() {
    local org
    org=$(registration_org)
    [ -n "$org" ] || return 0
    log "⚠️ 检测到残留的 Zero Trust 组织配置（organization=${org}）：registration new 会走团队注册，只写配置不产生注册，且需要浏览器授权。"
    log "   如需免费版：删除 ${WARP_SETTINGS_FILE} 里的 \"organization\" 字段（或清空该目录）后重启容器。"
}

# 客户端是"先把 organization 写进 settings.json，再发注册请求"，注册失败也不回滚。
# 于是失败一次之后所有 registration new 都走团队注册（只写配置、不产生注册、要浏览器授权），
# 自愈永远失败、日志里只剩"注册超时"，真实原因被组织字段挡住。
# 这里在确认没有注册之后把残留字段摘掉，让下一轮回到免费版流程。
# 注意：warp-svc 把设置缓存在内存里并会在之后覆写文件，运行中改文件无效（实测会被写回）。
# 所以必须先改文件、再 SIGKILL 掉 daemon 让它重启读盘；优雅退出会用旧值覆写。
force_clear_registration_org() {
    local org
    org=$(registration_org)
    [ -n "$org" ] || return 0
    has_registration && return 0

    log "🧹 清除残留的团队配置 organization=${org}（注册已失败且无有效注册）"
    sed -i -E 's/"organization": *"[^"]*",//; s/, *"organization": *"[^"]*"//' "$WARP_SETTINGS_FILE" 2>/dev/null || return 1
    if ! grep -q '"organization"' "$WARP_SETTINGS_FILE" 2>/dev/null; then
        log "✅ 已从 ${WARP_SETTINGS_FILE} 移除 organization"
    else
        log "⚠️ organization 未能移除，请手动检查 ${WARP_SETTINGS_FILE}"
        return 1
    fi

    pkill -9 -x warp-svc 2>/dev/null || true
    sleep 3
    wait_for_warp_cli 60 || log "⚠️ warp-svc 重启后 warp-cli 未就绪，等待下一轮检测"
    return 0
}

acquire_warp_lock() {
    local timeout="${1:-30}"
    local elapsed=0
    local owner empty_waits=0

    mkdir -p "$(dirname "$WARP_LOCK_DIR")"
    while ! mkdir "$WARP_LOCK_DIR" 2>/dev/null; do
        owner=$(cat "$WARP_LOCK_DIR/pid" 2>/dev/null)
        if [ -n "$owner" ] && ! kill -0 "$owner" 2>/dev/null; then
            # 持有者已退出（崩溃/被 OOM 杀掉）
            rm -rf "$WARP_LOCK_DIR"
            continue
        fi
        if [ -z "$owner" ]; then
            # 锁目录建好后还没来得及写 pid 就崩了：连续几轮仍为空即视为残留
            empty_waits=$((empty_waits + 1))
            if [ "$empty_waits" -ge 3 ]; then
                rm -rf "$WARP_LOCK_DIR"
                empty_waits=0
                continue
            fi
        else
            empty_waits=0
        fi
        if [ "$elapsed" -ge "$timeout" ]; then
            return 1
        fi
        sleep 1
        elapsed=$((elapsed + 1))
    done
    echo "$$" > "$WARP_LOCK_DIR/pid"
    return 0
}

release_warp_lock() {
    local owner
    owner=$(cat "$WARP_LOCK_DIR/pid" 2>/dev/null)
    if [ "$owner" = "$$" ]; then
        rm -rf "$WARP_LOCK_DIR"
    fi
}

# PushDeer 推送：URL 编码交给 curl 的 --data-urlencode，
# 镜像里没有 python3，旧实现（urllib.parse.quote）永远走 || echo 兜底，
# 发出去的是未编码中文。这里与 health-check / 菜单共用同一份实现。
PUSHKEY_FILE="${PUSHKEY_FILE:-/var/lib/cloudflare-warp/pushdeer.key}"
PUSHDEER_API="${PUSHDEER_API:-https://api2.pushdeer.com/message/push}"

pushdeer_send() {
    local title="${1:-}" body="${2:-}" key="${3:-}"
    [ -n "$key" ] || key=$(cat "$PUSHKEY_FILE" 2>/dev/null)
    [ -n "$key" ] || return 1
    curl -sS --max-time 10 --get \
        --data-urlencode "pushkey=$key" \
        --data-urlencode "text=$title" \
        --data-urlencode "desp=$body" \
        "$PUSHDEER_API" > /dev/null 2>&1
}
