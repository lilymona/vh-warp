#!/bin/bash
# 在镜像内运行：docker run --rm -v $PWD/tests:/tests --entrypoint bash <image> /tests/run-tests.sh
# 只测纯逻辑（参数拼装、fail-closed 开关、回退退避），不需要真实 WARP 连接。

set -u
PASS=0
FAIL=0

ok() { PASS=$((PASS + 1)); echo "  ✅ $1"; }
ng() { FAIL=$((FAIL + 1)); echo "  ❌ $1"; }

expect_eq() {
    local desc="$1" want="$2" got="$3"
    if [ "$want" = "$got" ]; then ok "$desc"; else ng "$desc（期望 [$want]，实际 [$got]）"; fi
}

# 让脚本里的硬编码状态文件落到 /tmp，避免污染容器
mkdir -p /var/log/warp-gost

source /usr/local/bin/warp-common.sh
source /usr/local/bin/gost-setup.sh
source /usr/local/bin/health-check.sh
source /usr/local/bin/log-monitor.sh

echo "== 1. 监听参数与认证"
unset PROXY_AUTH
spec=$(build_listen_spec)
case "$spec" in
    mixed://0.0.0.0:1111\?*) ok "无认证时监听 0.0.0.0:1111（容器内，端口由宿主机映射控制）" ;;
    mixed://*@0.0.0.0:1111\?*) ng "无认证时不应带凭据" ;;
    *) ng "监听参数格式异常: $spec" ;;
esac

PROXY_AUTH="user:secret"
spec=$(build_listen_spec)
case "$spec" in
    mixed://user:secret@0.0.0.0:1111\?*) ok "设置 PROXY_AUTH 后凭据进入监听参数" ;;
    *) ng "认证未生效: $spec" ;;
esac
expect_eq "日志脱敏" "user:****" "$(mask_auth "user:secret")"

PROXY_AUTH="nopass"
build_listen_spec > /dev/null 2>&1
rc=$?
expect_eq "非法 PROXY_AUTH 被拒绝" "1" "$rc"
PROXY_AUTH=""

echo "== 2. FAIL_CLOSED 开关"
unset FAIL_CLOSED
if fail_closed_enabled; then ok "默认 fail-closed"; else ng "默认应为 fail-closed"; fi
FAIL_CLOSED=0
if fail_closed_enabled; then ng "FAIL_CLOSED=0 应关闭 fail-closed"; else ok "FAIL_CLOSED=0 关闭 fail-closed"; fi
FAIL_CLOSED=1

echo "== 3. 回退退避序列"
rm -f "$FALLBACK_BACKOFF_FILE" "$FALLBACK_NOT_BEFORE_FILE"
seq_out=""
for _ in 1 2 3 4 5 6; do seq_out="$seq_out $(fallback_backoff_next)"; done
expect_eq "退避递增并封顶 3600" " 300 600 1200 2400 3600 3600" "$seq_out"

echo "== 4. 回退冷却窗口"
fallback_snooze 2
if fallback_allowed; then ng "冷却期内不应允许回退"; else ok "冷却期内阻止回退"; fi
sleep 3
if fallback_allowed; then ok "冷却结束允许回退"; else ng "冷却结束仍未放行"; fi
fallback_snooze 600
fallback_backoff_clear
if fallback_allowed && [ ! -f "$FALLBACK_BACKOFF_FILE" ]; then ok "恢复后清空退避状态"; else ng "退避状态未清空"; fi

echo
echo "== 5. 回退 rc=4：复用现有注册 + 退避（不再死循环）"
rm -f "$FALLBACK_BACKOFF_FILE" "$FALLBACK_NOT_BEFORE_FILE"
REACHED=0
CLOSED=0
connect_current_registration() { REACHED=$((REACHED + 1)); return 1; }
check_proxy() { return 1; }
close_proxy_if_fail_closed() { CLOSED=1; }
reset_failures() { :; }

if handle_fallback_api_unreachable; then
    ng "重连失败时不应返回成功"
else
    ok "重连失败返回 1"
fi
expect_eq "尝试复用现有注册" "1" "$REACHED"
expect_eq "fail-closed 下关闭代理端口" "1" "$CLOSED"
expect_eq "首次退避 600s" "600" "$(cat "$FALLBACK_BACKOFF_FILE" 2>/dev/null)"
if fallback_allowed; then ng "冷却窗口未生效"; else ok "冷却窗口生效（下一轮不再空转）"; fi

connect_current_registration() { REACHED=$((REACHED + 1)); return 0; }
check_proxy() { return 0; }
fallback_snooze 600
echo 600 > "$FALLBACK_BACKOFF_FILE"
if handle_fallback_api_unreachable; then ok "现有注册重连成功返回 0"; else ng "重连成功却返回失败"; fi
if fallback_allowed; then ok "恢复后清空冷却"; else ng "恢复后冷却未清空"; fi
if [ -f "$FALLBACK_BACKOFF_FILE" ]; then ng "恢复后退避状态未清空"; else ok "恢复后清空退避状态"; fi

echo "== 6. MASQUE 协议只在注册之后设置"
MASQUE_CALLS=$(mktemp)
warp-cli() { echo "$*" >> "$MASQUE_CALLS"; return 0; }
has_registration() { return 1; }
apply_masque_protocol > /dev/null 2>&1
expect_eq "无注册时跳过设置" "1" "$?"
if grep -q "protocol set" "$MASQUE_CALLS" 2>/dev/null; then ng "无注册却调用了 protocol set"; else ok "无注册时未调用 protocol set"; fi

has_registration() { return 0; }
if apply_masque_protocol > /dev/null 2>&1; then ok "有注册时设置 MASQUE"; else ng "有注册时设置失败"; fi
if grep -q "tunnel protocol set MASQUE" "$MASQUE_CALLS" 2>/dev/null; then ok "确实调用了 protocol set MASQUE"; else ng "未调用 protocol set MASQUE"; fi

echo "== 7. Plus/Teams 账户不被自动删注册"
CALLS=$(mktemp)
warp-cli() { echo "$*" >> "$CALLS"; return 0; }
get_account_type() { echo "Teams"; }
acquire_warp_lock() { return 0; }
release_warp_lock() { :; }
connect_current_registration() { return 0; }
pushdeer_send() { :; }
has_registration() { return 0; }
fallback_to_free > /dev/null 2>&1
expect_eq "Teams 回退返回 5（跳过删除）" "5" "$?"
if grep -q "registration delete" "$CALLS"; then ng "Teams 账户注册被删除"; else ok "Teams 账户注册未被删除"; fi

echo "== 8. Free 账户仍会回退（未被误伤）"
get_account_type() { echo "Free"; }
check_direct_network() { return 0; }
check_registration_api() { return 0; }
connect_current_registration() { return 1; }
check_proxy() { return 1; }
wait_for_registration_deleted() { return 0; }
register_free() { return 0; }
fallback_to_free > /dev/null 2>&1
expect_eq "Free 回退返回 3（已重建注册待连通）" "3" "$?"
if grep -q "registration delete" "$CALLS"; then ok "Free 账户仍会重建注册"; else ng "Free 账户未重建注册"; fi

echo "== 9. WARP 状态文件与 PushDeer 共用实现"
STATUS_FILE=/tmp/warp-status-test.txt
rm -f "$STATUS_FILE"
write_status_file "warp"
if [ -f "$STATUS_FILE" ]; then ok "状态文件已写入"; else ng "状态文件未生成"; fi
for k in time cli account proxy_listening egress fail_closed; do
    if grep -q "^${k}=" "$STATUS_FILE" 2>/dev/null; then ok "状态包含 ${k}"; else ng "状态缺少 ${k}"; fi
done
expect_eq "egress 取值" "egress=warp" "$(grep '^egress=' "$STATUS_FILE" 2>/dev/null)"

# 第 7 节为了静音把 pushdeer_send 换成了空实现，这里恢复真实实现
unset -f pushdeer_send
source /usr/local/bin/warp-common.sh
PUSHKEY_FILE=/tmp/pushdeer-key-absent
if pushdeer_send "标题" "正文" > /dev/null 2>&1; then ng "没有 key 时不应发送"; else ok "没有 key 时直接返回失败"; fi


echo "== 10. 端口可配 / 凭据编码 / 日志轮转 / 残留锁"
unset PROXY_AUTH
spec=$(PROXY_PORT=7890 build_listen_spec)
case "$spec" in
    mixed://0.0.0.0:7890\?*) ok "PROXY_PORT 可覆盖监听端口" ;;
    *) ng "PROXY_PORT 未生效: $spec" ;;
esac

PROXY_AUTH='u:p@ss/w#rd'
spec=$(build_listen_spec)
case "$spec" in
    mixed://u:p%40ss%2Fw%23rd@0.0.0.0:1111\?*) ok "凭据里的 @ / # 被百分号编码" ;;
    *) ng "凭据未编码: $spec" ;;
esac
unset PROXY_AUTH

LOGDIR=$(mktemp -d)
head -c 4000 /dev/zero | tr '\0' 'x' > "$LOGDIR/big.log"
MAX_LOG_SIZE=2000 KEEP_SIZE=1000 rotate_log "$LOGDIR/big.log"
new_size=$(stat -c%s "$LOGDIR/big.log" 2>/dev/null || echo 999999)
if [ "$new_size" -le 2000 ]; then ok "日志轮转后体积下降（${new_size} 字节）"; else ng "日志未缩小（${new_size} 字节）"; fi
rm -rf "$LOGDIR"

WARP_LOCK_DIR=/tmp/locktest-stale
rm -rf "$WARP_LOCK_DIR"; mkdir -p "$WARP_LOCK_DIR"
started=$(date +%s)
if acquire_warp_lock 10; then
    took=$(( $(date +%s) - started ))
    if [ "$took" -le 6 ]; then ok "无 pid 的残留锁可自愈（${took}s）"; else ng "残留锁自愈过慢（${took}s）"; fi
    release_warp_lock
else
    ng "无 pid 的残留锁无法自愈"
fi
rm -rf "$WARP_LOCK_DIR"

SETTINGS_TEST=/tmp/settings-team.json
printf '{\n  "version": 1,\n  "organization": "team-abc"\n}\n' > "$SETTINGS_TEST"
expect_eq "能识别残留团队配置" "team-abc" "$(WARP_SETTINGS_FILE=$SETTINGS_TEST registration_org)"
printf '{\n  "version": 1\n}\n' > "$SETTINGS_TEST"
expect_eq "无团队配置时为空" "" "$(WARP_SETTINGS_FILE=$SETTINGS_TEST registration_org)"
rm -f "$SETTINGS_TEST"

echo
echo "== 11. fail-closed 关端口 / 残留 organization 清理"
# 这一节钉住"什么时候必须关端口"和"什么时候必须清 organization"。
# 这两条都已经漏过一次：entrypoint 修了 fail-closed，health-check 的等待循环漏了，
# 结果端口开着、出口是宿主直连；不写断言就只能靠人回头看。

# 11.1 隧道不可用时，retry_free_until_healthy 必须先关端口再等
RETRY_LOG=$(mktemp)
FAIL_CLOSED=1
RECOVER_ATTEMPT=0
recover_proxy_if_possible() { RECOVER_ATTEMPT=$((RECOVER_ATTEMPT + 1)); [ "$RECOVER_ATTEMPT" -ge 2 ]; }
close_proxy_if_fail_closed() { echo "closed" >> "$RETRY_LOG"; return 0; }
acquire_warp_lock() { return 1; }
check_gost() { return 1; }
sleep() { :; }
retry_free_until_healthy > /dev/null 2>&1
expect_eq "等待循环恢复成功后返回 0" "0" "$?"
if grep -q "^closed$" "$RETRY_LOG" 2>/dev/null; then
    ok "等待期间先关端口（fail-closed 不被绕过）"
else
    ng "等待期间没有关端口，端口会带着宿主直连继续监听"
fi
rm -f "$RETRY_LOG"

# 11.2 启动后发现注册丢失：进入等待前同样要关端口
MON_LOG=$(mktemp)
STATE_FILE=/tmp/monitor-state-test.txt
rm -f "$STATE_FILE"
reset_failures() { :; }
rss_kb() { echo 0; }
check_gost() { return 0; }
check_proxy() { return 1; }
check_direct_network() { return 0; }
has_registration() { return 1; }
close_proxy_if_fail_closed() { echo "closed" >> "$MON_LOG"; return 0; }
retry_free_until_healthy() { echo "retried" >> "$MON_LOG"; exit 0; }
( monitor_loop ) > /dev/null 2>&1
if grep -q "^closed$" "$MON_LOG" 2>/dev/null; then
    ok "无注册分支先关端口再进入等待"
else
    ng "无注册分支仍保持端口监听（会走宿主直连）"
fi
rm -f "$MON_LOG" "$STATE_FILE"

# 11.3 清残留 organization：只摘字段，不破坏文件其余内容
SETTINGS_CLEAR=/tmp/settings-clear.json
printf '{\n  "version": 1,\n  "organization": "team-abc",\n  "account_id": "x"\n}\n' > "$SETTINGS_CLEAR"
pkill() { :; }
wait_for_warp_cli() { return 0; }
has_registration() { return 1; }
WARP_SETTINGS_FILE="$SETTINGS_CLEAR"
if force_clear_registration_org; then ok "清理动作返回成功"; else ng "清理动作返回失败"; fi
if grep -q '"organization"' "$SETTINGS_CLEAR" 2>/dev/null; then
    ng "organization 仍在，下一轮 registration new 仍会走团队注册"
else
    ok "残留 organization 已移除"
fi
expect_eq "移除后大括号仍平衡" \
    "$(tr -cd '{' < "$SETTINGS_CLEAR" | wc -c)" \
    "$(tr -cd '}' < "$SETTINGS_CLEAR" | wc -c)"
if grep -q '"account_id": "x"' "$SETTINGS_CLEAR" 2>/dev/null; then ok "其余字段未被 sed 破坏"; else ng "相邻字段被 sed 误删"; fi

# 11.4 有有效注册时必须原样保留（避免把 Teams 配置删掉）
printf '{\n  "version": 1,\n  "organization": "team-abc"\n}\n' > "$SETTINGS_CLEAR"
has_registration() { return 0; }
force_clear_registration_org > /dev/null 2>&1
if grep -q '"organization"' "$SETTINGS_CLEAR" 2>/dev/null; then
    ok "有有效注册时不动 organization"
else
    ng "有有效注册却删掉了 organization（疑似误删 Teams 配置）"
fi
rm -f "$SETTINGS_CLEAR"

# 11.5 注册失败路径必须触发清理，否则自愈永久卡住
CLEAR_CALLED=$(mktemp)
# 第 8 节把 register_free 换成了空桩，这里恢复真实实现再打桩依赖
source /usr/local/bin/health-check.sh
has_registration() { return 1; }
warp-cli() { return 0; }
wait_for_registration() { return 1; }
explain_registration_failure() { :; }
force_clear_registration_org() { echo "cleared" >> "$CLEAR_CALLED"; return 0; }
register_free > /dev/null 2>&1
expect_eq "注册失败返回 1" "1" "$?"
if grep -q "^cleared$" "$CLEAR_CALLED" 2>/dev/null; then
    ok "注册失败后清理残留 organization"
else
    ng "注册失败未清理 organization，下一轮仍会被团队配置挡住"
fi
rm -f "$CLEAR_CALLED"

echo
echo "结果: ${PASS} 通过 / ${FAIL} 失败"
[ "$FAIL" -eq 0 ]
