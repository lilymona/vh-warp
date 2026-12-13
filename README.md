# 🥝 vh-warp

> Lightweight Docker image powered by Cloudflare WARP. One-click deploy privacy protection + network acceleration. Supports Free / Plus / Teams accounts.

[![Docker Pulls](https://img.shields.io/docker/pulls/uxiaohan/vh-warp)](https://hub.docker.com/r/uxiaohan/vh-warp) [中文文档](#中文文档)

## ✨ Features

- 🚀 **One-click Deploy** — Docker Compose single command startup, auto-registers free tier on first run, truly zero-config
- 🔒 **Privacy Protection** — Cloudflare WARP encrypted tunnel, hides real IP, prevents tracking
- ⚡ **Network Acceleration** — WARP global edge network, lower latency, better connection experience
- 🔄 **Dual-Protocol Proxy** — Mixed SOCKS5 + HTTP on single port 1111, auto-detects protocol
- 👤 **Multi-Account** — WARP Free / WARP+ (License Key) / Teams (Zero Trust)
- 💓 **Self-Healing** — Built-in heartbeat monitoring, 4-level progressive auto-recovery, GOST process auto-restart
- 🔔 **Instant Notifications** — Optional PushDeer push for disconnection, recovery, and emergency events
- 🎮 **Interactive Menu** — `vhwarp` config tool, full menu-driven, beginner-friendly
- 🖥️ **Multi-Arch** — amd64 / arm64, works on servers, routers, and Raspberry Pi
- 📏 **Log Control** — Auto-rotated, keeps latest 3MB, ideal for low-memory environments
- 🧠 **Memory Guard** — Auto-restarts `warp-svc` / `gost` when RSS exceeds the threshold, with a container memory cap as the final safety net
- 🩺 **Docker Health Check** — Built-in HEALTHCHECK reports proxy status; recovery is handled by the in-container watchdog
- 🚅 **GOST Optimized** — UDP proxy, Nagle disabled, 64KB read/write buffers, TCP keepalive, tuned for router scenarios
## 🚀 Quick Start

### 🐳 Pull from Docker Hub (Recommended)

```bash
# Download docker-compose.yml
wget https://raw.githubusercontent.com/uxiaohan/vh-warp/main/docker-compose.yml
# Start
docker compose up -d
```

### 🔨 Build Locally

```bash
git clone https://github.com/uxiaohan/vh-warp.git
cd vh-warp
docker compose -f docker-compose.build.yml build
docker compose -f docker-compose.build.yml up -d
```

> 💡 **Docker Desktop users on Mac should use [OrbStack](https://orbstack.dev/) or [Colima](https://github.com/abiosoft/colima)**. Docker Desktop does not support `/dev/net/tun`, which prevents WARP from starting.

## ⚙️ Configuration

The container auto-registers WARP Free tier on first startup. To switch to WARP+ or Teams, use `vhwarp`:

```bash
docker exec -it vh-warp vhwarp
```

```
  ██╗   ██╗██╗  ██╗       ██╗    ██╗ █████╗ ██████╗ ██████╗
  ██║   ██║██║  ██║       ██║    ██║██╔══██╗██╔══██╗██╔══██╗
  ██║   ██║███████║       ██║ █╗ ██║███████║██████╔╝██████╔╝
  ╚██╗ ██╔╝██╔══██║       ██║███╗██║██╔══██║██╔══██╗██╔═══╝
   ╚████╔╝ ██║  ██║       ╚███╔███╔╝██║  ██║██║  ██║██║
    ╚═══╝  ╚═╝  ╚═╝        ╚══╝╚══╝ ╚═╝  ╚═╝╚═╝  ╚═╝╚═╝
  ────────────────────────────────────────────────────
    ☁️  Cloudflare WARP Privacy · Network Acceleration
  ────────────────────────────────────────────────────

  +==============================================+
  |           vh-warp Config Tool               |
  +==============================================+
  |  1)  WARP Free          MASQUE, no account   |
  |  2)  Teams / Zero Trust  Enter Token URL     |
  |  3)  WARP+ (License Key) Enter License Key   |
  |  4)  View Status                             |
  |  5)  Reset & Clean                           |
  |  6)  PushDeer Notification                   |
  |  0)  Exit                                    |
  +==============================================+

  Select [0-6]:
```

![proxy](proxy.png)

## 🌐 Proxy Usage

By default the port is published to `127.0.0.1` only — nothing on your LAN (or the internet) can reach it:

```
SOCKS5:  127.0.0.1:1111
HTTP:    127.0.0.1:1111
```

Sharing it with other devices is an explicit opt-in, and should always come with credentials. Put this in `.env` next to the compose file:

```bash
PROXY_HOST_BIND=0.0.0.0     # publish on every host interface
PROXY_AUTH=user:pass        # without it, anyone reaching the port uses your WARP egress
```

> `FAIL_CLOSED=1` (default): while WARP is not connected, the proxy port inside the container is closed, so nothing silently egresses through the host's own IP. Set `FAIL_CLOSED=0` for the previous fail-open behaviour.
>
> What the client actually sees in the default published-port setup: the host-side listener is held by Docker's (or Kiri's) port forwarder, not by gost, so `ss`/`lsof` still shows `LISTEN`. The request is aborted as soon as the forwarder finds no backend — measured `curl: (56) Proxy CONNECT aborted` after 0.17 s. That is *not* a TCP connection refused, and no traffic leaks. Do not judge health by "port is listening"; read `proxy_listening=` and `egress=` in `logs/warp-status.txt`.
>
> Port 1111 is Mixed mode — same port supports both HTTP and SOCKS5, no need to differentiate protocol type on the client.
> **TCP only in this default (bridge) setup.** UDP relay needs host networking, see [UDP](#-udp-quic--http3--games) below for the reason and the one-line switch.

## 🔌 UDP (QUIC / HTTP3 / games)

SOCKS5 UDP relay **cannot work through a published port**. Each `UDP ASSOCIATE` creates a fresh relay socket on a random port bound to the container's own address (measured: `172.17.0.2:52065`). Docker maps the fixed `1111` and nothing else, so an external client is told to send datagrams to an address it cannot reach — that is why the old "UDP is enabled" claim never held up.

Sharing the host network stack fixes it, because the random relay port then lives on the host network:

```bash
docker compose -f docker-compose.host.yml up -d
```

| Host | `GOST_LISTEN` | Client connects to |
|---|---|---|
| Linux (self use) | `127.0.0.1` (default) | `127.0.0.1:1111` |
| Linux (LAN sharing) | `0.0.0.0` + `PROXY_AUTH` | `<host-ip>:1111` |
| macOS + Kiri / Colima | `0.0.0.0` | the VM address (`192.168.64.2:1111` on Kiri) |

UDP relay is enabled by gost's `udp=true`; the relay port is still random, so UDP only works for clients that can reach the host network directly — remote clients behind another NAT still will not get UDP.

## 💓 Health Check & Auto-Recovery

The container runs a built-in self-healing daemon that continuously monitors `warp=on` and automates recovery for the entire chain:

| 🔁 Consecutive Failures | 🛠️ Action | 📢 PushDeer Notification |
|:---:|------|------|
| 1 | 📝 Log, check GOST process | 🟡 "WARP check failed..." |
| 2 | 🔧 Auto-restart GOST | — |
| 3 | 🔄 Soft reconnect `disconnect → connect` | 🔧 "WARP soft reconnect" |
| Unavailable for 10 min | 💥 Verify direct Internet, retry current registration, then fall back to Free (**Free accounts only**) | ✅ "WARP recovered as Free" |

When proxy checks fail, the watchdog first verifies GOST and tries two independent WARP trace endpoints. It preserves the current registration during transient failures and soft reconnects. Before falling back, it disconnects WARP and verifies that the host's direct Internet works, then makes one final attempt with the original registration.

If WARP remains unavailable for 10 minutes while direct Internet is healthy, the watchdog falls back to Free to restore service. **This destructive step only runs for accounts detected as Free**: Plus/Teams registrations are never deleted automatically, they are only reported, because re-creating them means fetching credentials from the dashboard again. An account whose type cannot be determined is treated the same way (no deletion). If Free registration is temporarily unavailable, GOST remains available through the host's direct connection and registration retries use backoff. Traffic may therefore expose the host egress IP during recovery. Set `HEALTH_FALLBACK_AFTER` to adjust the fallback delay.

The container `HEALTHCHECK` answers one question only: **is the proxy port usable right now?** It requires the port to listen and an egress probe to succeed. `warp=off` counts as healthy only in `FAIL_CLOSED=0` (fail-open) mode; with the default `FAIL_CLOSED=1`, a listening port that egresses directly is reported unhealthy. WARP state itself is written to `logs/warp-status.txt` for operators instead of being mixed into the probe, so an external supervisor (Swarm, autoheal, K8s) no longer fights the built-in self-healing.

`warp-svc` and `gost` are long-lived daemons that do not return freed memory. The watchdog recycles them automatically once RSS exceeds `WARP_SVC_RSS_MAX_KB` / `GOST_RSS_MAX_KB` (default 192MB), so a leak can no longer grow the container without bound. `MEM_LIMIT` (default `512m`) is the final safety net. The entrypoint supervises `warp-svc` and restarts it in place if it exits.

Cloudflare One Client 2026.6 and later requires outbound HTTPS access to `api.devices.cloudflare.com` for registration and settings. MASQUE also requires working UDP/HTTP3 connectivity.

## 🔔 PushDeer Notifications

Enter the config menu **6) PushDeer Notification** to set your PushKey:

1. 📲 Install the [PushDeer App](https://www.pushdeer.com/)
2. 🔑 Get your PushKey from the App
3. 📝 Enter the PushKey in vhwarp — a test notification confirms the setup

Once configured, all disconnect, reconnect, emergency, and recovery events are pushed to your phone in real time 📱

## 📋 Logs

Logs are stored in `/var/log/warp-gost/`, bind-mounted to `./logs` next to the compose file, capped at 3MB per file. Rotation truncates files in place instead of replacing them, because `warp-svc` and `gost` hold the file descriptors open — replacing the file would leave the old inode unlinked and grow forever:

| 📄 File | 📝 Content |
|------|------|
| `warp-svc.log` | Cloudflare WARP service log |
| `gost.log` | GOST proxy service log |
| `health-check.log` | 💓 Health check log |
| `vhwarp.log` | ⚙️ Config tool operation log |
| `entrypoint.log` | 🚀 Container startup log |
| `warp-status.txt` | 📊 Live WARP status (cli / account / port / egress / fail-closed) for operators |
```bash
# View health check logs in real time
docker exec -it vh-warp tail -f /var/log/warp-gost/health-check.log
```

## 📦 Docker Run

```bash
docker run -d \
  --name vh-warp \
  --init \
  --restart=always \
  --cap-add=NET_ADMIN \
  --cap-add=NET_RAW \
  --device=/dev/net/tun \
  -p 127.0.0.1:1111:1111 \
  --sysctl net.ipv4.conf.all.src_valid_mark=1 \
  -v $PWD/warp-data:/var/lib/cloudflare-warp \
  uxiaohan/vh-warp:latest
```

> Default timezone is `Asia/Shanghai`. Override with `-e TZ=Europe/London`. After WARP connects, all DNS traffic goes through the tunnel — no extra system DNS config needed.

## 🩺 Troubleshooting

```bash
# Check WARP connection status
docker exec -it vh-warp warp-cli status

# View health check history
docker exec -it vh-warp cat /var/log/warp-gost/health-check.log

# View Docker health status
docker inspect --format='{{.State.Health.Status}}' vh-warp

# Collect official Cloudflare diagnostics
docker exec -it vh-warp warp-diag

# Reset everything and start over
docker exec -it vh-warp vhwarp
# → Select "5) Reset & Clean"
```

### The tunnel stays in `Connecting`

For Zero Trust (Teams) accounts the edge address is bound to the registration: every `Endpoints:` entry the daemon receives points at a single IP, with several ports. Overriding it with `warp-cli tunnel endpoint set <other-ip>:443` does not help — the client does dial the address you give it, but the handshake with a different edge fails and it loops `Connecting` → `Unable`. Measured on one host: the assigned `162.159.197.2` connected, `162.159.193.1` and `162.159.197.3` (same /24) never did.

What the client does handle on its own: protocol racing between MASQUE and H2, and multiple ports on the assigned IP. If that single IP is blocked outright there is no IP-level failover — the tunnel cannot come up until the address is reachable again.

If you do experiment with an override, remove it afterwards; it is persisted to `settings.json` and survives a container restart:

```bash
docker exec vh-warp warp-cli --accept-tos tunnel endpoint reset
```

Note that TCP reachability says nothing about this tunnel: MASQUE runs QUIC over UDP/443, so a probe on TCP/443 can time out while the tunnel works, and the daemon's own outside-tunnel TLS probes can log failures in the same situation. Judge health by `warp-cli status` and the egress `warp=on` field, not by TCP probes.

---

## 中文文档

## ✨ 特性

- 🚀 **一键部署** — Docker Compose 一行命令启动，首次自动注册免费版，真正零配置
- 🔒 **隐私保护** — Cloudflare WARP 加密隧道，隐藏真实 IP，防止追踪
- ⚡ **网络加速** — WARP 全球边缘网络，降低延迟，提升连接体验
- 🔄 **双协议代理** — Mixed SOCKS5 + HTTP，单端口 1111 自动识别协议
- 👤 **多账号支持** — WARP Free / WARP+ (License Key) / Teams (Zero Trust)
- 💓 **断线自愈** — 内置心跳检测，四级渐进式自动恢复链路，GOST 进程自动重启
- 🔔 **即时通知** — 可选 PushDeer 推送，断线、恢复、急救实时报信
- 🎮 **交互菜单** — `vhwarp` 配置工具，全菜单操作，新手友好
- 🖥️ **多架构适配** — amd64 / arm64，服务器、软路由、树莓派均可运行
- 📏 **日志可控** — 自动轮转保留最新 3MB，适合低内存环境
- 🧠 **内存守护** — `warp-svc` / `gost` 内存超过阈值自动重启回收，并提供容器内存硬上限兜底
- 🩺 **Docker 健康检查** — 内置 HEALTHCHECK 上报代理状态，容器内守护进程负责恢复
- 🚅 **GOST 优化** — UDP 代理、Nagle 禁用、读写缓冲区 64KB、TCP keepalive，适配软路由场景

## 🚀 快速开始

### 🐳 直接拉取（推荐）

```bash
# 下载 docker-compose.yml
wget https://raw.githubusercontent.com/uxiaohan/vh-warp/main/docker-compose.yml
# 启动
docker compose up -d
```

### 🔨 本地构建

```bash
git clone https://github.com/uxiaohan/vh-warp.git
cd vh-warp
docker compose -f docker-compose.build.yml build
docker compose -f docker-compose.build.yml up -d
```

> 💡 **Mac 上的 Docker Desktop 用户建议使用 [OrbStack](https://orbstack.dev/) 或 [Colima](https://github.com/abiosoft/colima)**，Docker Desktop 不支持 `/dev/net/tun`，会导致 WARP 无法正常启动。

## ⚙️ 配置

容器首次启动时自动注册 WARP 免费版，开箱即用。如需切换 WARP+ 或 Teams，使用 `vhwarp`：

```bash
docker exec -it vh-warp vhwarp
```

```
  ██╗   ██╗██╗  ██╗       ██╗    ██╗ █████╗ ██████╗ ██████╗
  ██║   ██║██║  ██║       ██║    ██║██╔══██╗██╔══██╗██╔══██╗
  ██║   ██║███████║       ██║ █╗ ██║███████║██████╔╝██████╔╝
  ╚██╗ ██╔╝██╔══██║       ██║███╗██║██╔══██║██╔══██╗██╔═══╝
   ╚████╔╝ ██║  ██║       ╚███╔███╔╝██║  ██║██║  ██║██║
    ╚═══╝  ╚═╝  ╚═╝        ╚══╝╚══╝ ╚═╝  ╚═╝╚═╝  ╚═╝╚═╝
  ────────────────────────────────────────────────────
    ☁️  Cloudflare WARP 隐私保护 · 网络加速
  ────────────────────────────────────────────────────

  +==============================================+
  |              vh-warp 配置工具                |
  +==============================================+
  |  1)  WARP 免费版       MASQUE 协议，无需账号  |
  |  2)  Teams / Zero Trust  输入 Token URL       |
  |  3)  WARP+ (License Key)  输入 License Key    |
  |  4)  查看当前状态                             |
  |  5)  重置并清理配置                           |
  |  6)  PushDeer 断线通知                        |
  |  0)  退出                                    |
  +==============================================+

  请选择 [0-6]:
```

![proxy](proxy.png)

## 🌐 使用代理

默认只发布到 `127.0.0.1`，局域网和公网都连不进来：

```
SOCKS5:  127.0.0.1:1111
HTTP:    127.0.0.1:1111
```

要共享给其它设备必须显式开放，并且务必同时设认证。在 compose 同目录的 `.env` 里写：

```bash
PROXY_HOST_BIND=0.0.0.0     # 发布到所有网卡
PROXY_AUTH=user:pass        # 不设就等于把 WARP 出口送给任何能连到端口的人
```

> `FAIL_CLOSED=1`（默认）：WARP 没连上时容器内的代理端口会真的关掉，不会在不知情的情况下走宿主机自己的出口。需要旧行为（fail-open）时设 `FAIL_CLOSED=0`。
>
> 客户端实际看到的现象（默认端口映射方式）：宿主机那侧的监听 socket 握在 Docker/Kiri 的转发器手里，不是 gost，所以 `ss`/`lsof` 仍显示 `LISTEN`；转发器发现容器内没有后端就立刻中止连接，实测 `curl: (56) Proxy CONNECT aborted`、耗时 0.17 秒。这**不是** TCP connection refused，但也没有流量泄漏。判断健康不要看"端口在监听"，看 `logs/warp-status.txt` 里的 `proxy_listening=` 和 `egress=`。
>
> 端口 1111 为 Mixed 模式，同一端口同时支持 HTTP 和 SOCKS5，客户端无需区分协议类型。
> **默认（桥接 + 端口映射）只支持 TCP。** UDP 中继必须走 host 网络，原因和开关见下面的 [UDP](#-udp-quic--http3--游戏) 一节。

> ⚠️ 认证凭据通过命令行参数传给 gost，容器内 `ps` 可见；本补丁只在日志里做了脱敏。多租户场景请自行换成配置文件方式。

## 🔌 UDP（QUIC / HTTP3 / 游戏）

SOCKS5 的 UDP 中继**无法通过端口映射工作**。每次 `UDP ASSOCIATE` 都会新建一个随机端口的中继套接字，绑定在容器自己的地址上（实测返回 `172.17.0.2:52065`）。Docker 只映射固定的 `1111`，客户端被告知去连一个它根本到不了的地址——这就是原来"已启用 UDP"这句承诺站不住的原因。

让容器共享宿主机网络栈就能解决，随机中继端口落在宿主机网络上，客户端可达：

```bash
docker compose -f docker-compose.host.yml up -d
```

| 宿主机 | `GOST_LISTEN` | 客户端连 |
|---|---|---|
| Linux 本机自用 | `127.0.0.1`（默认） | `127.0.0.1:1111` |
| Linux 局域网共享 | `0.0.0.0` + `PROXY_AUTH` | `<宿主机IP>:1111` |
| macOS + Kiri / Colima | `0.0.0.0` | 虚拟机地址（Kiri 上是 `192.168.64.2:1111`） |

UDP 中继由 gost 的 `udp=true` 开启；中继端口仍是随机的，所以只有能直连宿主网络的客户端才用得上 UDP，隔一层 NAT 的远程客户端依然不行。

## 💓 心跳检测与自愈

容器内置断线自愈守护进程，后台持续检测 `warp=on`，自动化恢复整条链路：

| 🔁 连续失败 | 🛠️ 动作 | 📢 PushDeer 通知 |
|:---:|------|------|
| 1 | 📝 记录日志，检测 GOST 进程存活 | 🟡 "WARP 检测异常..." |
| GOST 异常 | 🔧 自动重启 GOST | — |
| 3 | 🔄 软重连 `disconnect → connect` | 🔧 "WARP 软重连" |
| 持续不可用 10 分钟 | 💥 验证直连、最后重试原注册，再回退 Free（**仅 Free 账户**） | ✅ "WARP 已恢复为 Free" |

代理检测失败时先检查 GOST，并使用两个独立 WARP trace 端点复核。短暂异常只执行保留注册的软重连。回退前会断开 WARP 验证宿主直连网络，再使用原注册做最后一次连接尝试；宿主网络本身异常时不会删除注册。

当 WARP 持续不可用 10 分钟、宿主直连正常且原注册最后重连仍失败时，系统才回退到 Free。**这个会删除注册的破坏性动作只对识别为 Free 的账户执行**：Plus/Teams 的注册不会被自动删除，只做告警（重建意味着要回后台重新取凭据）；账户类型无法判断时同样不删。Free 注册 API 暂时不可用时，GOST 保持宿主直连并使用退避策略重试；恢复期间流量可能暴露服务器真实出口 IP。可通过 `HEALTH_FALLBACK_AFTER` 调整回退时间。

容器的 `HEALTHCHECK` 现在只回答一个问题：**代理端口此刻能不能用**。它要求端口在监听且出口探测成功；`warp=off` 只有 `FAIL_CLOSED=0`（fail-open）时才算健康，默认 `FAIL_CLOSED=1` 下"端口开着但出口是直连"会被判为不健康。WARP 自身状态改为写入 `logs/warp-status.txt` 供运维查看，不再混进探针，避免接 Swarm/autoheal/K8s 时和内置自愈互相打架。

`warp-svc` 与 `gost` 都是长期驻留的守护进程，不会主动归还已释放的内存。心跳检测会在其 RSS 超过 `WARP_SVC_RSS_MAX_KB` / `GOST_RSS_MAX_KB`（默认 192MB）时自动重启进程回收内存，使泄漏无法无限增长；`MEM_LIMIT`（默认 `512m`）是最后的硬上限兜底。entrypoint 会监督 `warp-svc`，进程退出后就地拉起，容器不再整体重启。

Cloudflare One Client 2026.6 及更高版本注册和同步设置需要放行 `api.devices.cloudflare.com` 的出站 HTTPS；MASQUE 还要求 UDP/HTTP3 网络可用。

## 🔔 PushDeer 通知

进入配置菜单 **6) PushDeer 断线通知** 设置 PushKey：

1. 📲 安装 [PushDeer App](https://www.pushdeer.com/)
2. 🔑 在 App 中获取 PushKey
3. 📝 在 vhwarp 中输入 PushKey，自动发送测试通知确认

配置后，所有断线、重连、急救、恢复事件均实时推送到你手机 📱

## 📋 日志

日志保存在 `/var/log/warp-gost/`，通过绑定挂载映射到 compose 文件旁的 `./logs` 目录，单文件上限 3MB。轮转采用**就地截断**而非替换文件：`warp-svc` 与 `gost` 长期持有日志 fd，若用 `mv` 替换文件会导致旧 inode 被 unlink、空间永不回收而无限增长：

| 📄 文件 | 📝 内容 |
|------|------|
| `warp-svc.log` | Cloudflare WARP 服务日志 |
| `gost.log` | GOST 代理服务日志 |
| `health-check.log` | 💓 心跳检测日志 |
| `vhwarp.log` | ⚙️ 配置工具操作日志 |
| `entrypoint.log` | 🚀 容器启动日志 |
| `warp-status.txt` | 📊 WARP 实时状态（cli/账户/端口/出口/fail-closed），供运维查看 |

```bash
# 实时查看健康检测日志
docker exec -it vh-warp tail -f /var/log/warp-gost/health-check.log
```

## 📦 Docker Run

```bash
docker run -d \
  --name vh-warp \
  --init \
  --restart=always \
  --cap-add=NET_ADMIN \
  --cap-add=NET_RAW \
  --device=/dev/net/tun \
  -p 127.0.0.1:1111:1111 \
  --sysctl net.ipv4.conf.all.src_valid_mark=1 \
  -v $PWD/warp-data:/var/lib/cloudflare-warp \
  uxiaohan/vh-warp:latest
```

> 镜像默认时区 `Asia/Shanghai`，可通过 `-e TZ=Europe/London` 覆盖。WARP 连接后 DNS 全部走隧道，无需额外配系统 DNS。

## 🩺 故障排查

```bash
# 查看 WARP 连接状态
docker exec -it vh-warp warp-cli status

# 查看心跳检测历史
docker exec -it vh-warp cat /var/log/warp-gost/health-check.log

# 查看 Docker 健康状态
docker inspect --format='{{.State.Health.Status}}' vh-warp

# 收集 Cloudflare 官方诊断包
docker exec -it vh-warp warp-diag

# 重置所有配置并重新来过
docker exec -it vh-warp vhwarp
# → 选择 "5) 重置并清理配置"
```

### 隧道一直停在 `Connecting`

Zero Trust（Teams）账户的边缘地址与注册绑定：守护进程收到的每一条 `Endpoints:` 都指向同一个 IP 的多个端口。用 `warp-cli tunnel endpoint set <另一个IP>:443` 覆盖没有用——它确实会去拨你给的地址，但和别的边缘握手不成，结果是在 `Connecting` → `Unable` 之间循环。本机实测：分配到的 `162.159.197.2` 能连，`162.159.193.1` 和同 /24 的 `162.159.197.3` 都连不上。

它自己能处理的是：MASQUE 与 H2 之间的协议竞速，以及同一 IP 上的多端口轮试。如果这个 IP 本身被整段封锁，没有 IP 级故障转移，只能等该地址恢复可达。

如果确实做过覆盖实验，记得清掉——它会写进 `settings.json`，容器重启也不会自动消失：

```bash
docker exec vh-warp warp-cli --accept-tos tunnel endpoint reset
```

另外要注意，TCP 可达性对这个隧道没有参考价值：MASQUE 走 UDP/443 的 QUIC，TCP/443 探测超时时隧道可能完全正常，守护进程自己的 outside-tunnel TLS 探测也会在同样情况下报失败。判断健康请看 `warp-cli status` 和出口的 `warp=on`，不要用 TCP 探测。

---

## ☕ 捐赠支持

如果这个项目对你有帮助，欢迎请我喝杯咖啡～

![打赏](better.png)

> 感谢每一位 Sponsor，你的支持是我持续维护的动力 💪

---

## ⚠️ 免责声明

本项目仅供学习与技术研究使用。使用者应遵守所在国家/地区的法律法规，不得将此工具用于任何非法用途。项目作者不承担任何因使用本工具而产生的法律责任。

Cloudflare, the Cloudflare logo, and Cloudflare WARP are trademarks of Cloudflare, Inc. This project is not affiliated with, endorsed by, or sponsored by Cloudflare, Inc.

## 📜 License

MIT
