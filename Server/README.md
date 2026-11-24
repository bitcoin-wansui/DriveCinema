# DriveCinema 云端下载服务

App 把磁力链接或种子交给这个服务：服务器用 Transmission 下载，完成后通过 Google Drive API 上传到该用户自己 Drive 的「DriveCinema 下载」目录，App 随后自动扫描入库。一个进程同时提供 App API、MCP 端点、SQLite 任务记录和下载 / 上传轮询；不需要 rclone、消息队列或数据库服务。

各账号只能看到和操作自己的任务；服务器在后台持续工作，手机不必开着。

## 用 Docker 部署（推荐）

需要：

- 一台 Linux 服务器（x86_64 或 arm64），装好 Docker 和 Compose 插件。
- 磁盘至少 `并行任务数 × 单任务上限 + 1 GiB`，默认配置约 21 GiB。
- 一个解析到服务器的域名，开放 80 / 443 端口（自带 Caddy 自动申请 HTTPS 证书）；没有域名时可用自己的反向代理或 Cloudflare Tunnel。App 只接受 HTTPS 地址。
- 建议开放 BT 端口 51413（TCP / UDP）。
- 在 Google Cloud 项目里建好的 **Web application** OAuth 客户端 JSON（见根目录 README 第 1 步）。它含 client secret，只放在服务器上。

```sh
cd Server
./setup.sh dc.example.com                                   # 生成 .env（域名、随机 Transmission 密码）
cp /path/to/client_secret_xxx.json config/google-web-client.json
docker compose up -d
docker compose logs -f api                                  # 看到 Uvicorn running 即可
curl https://dc.example.com/health                          # {"status":"ok","googleConfigured":true}
```

然后在 App「设置 → 云端下载服务」填 `https://dc.example.com`（或编译前写进 `Config/Local.xcconfig` 的 `DRIVECINEMA_SERVER`），在「云端下载」页授权即可添加任务。

`compose.yaml` 启动三个容器：

| 服务 | 作用 |
| --- | --- |
| `transmission` | [linuxserver/transmission](https://docs.linuxserver.io/images/docker-transmission/)。RPC 只在内部网络，对外只开放 BT 端口 |
| `api` | 本目录的 `Dockerfile`：FastAPI + 下载 / 上传 worker，监听 `127.0.0.1:9191` |
| `caddy` | 自动 HTTPS 反向代理；`.env` 里的 `COMPOSE_PROFILES=https` 启用它 |

**自己的反向代理 / Tunnel**：运行 `./setup.sh`（不带域名）不启用 Caddy，把你的 HTTPS 入口转发到 `http://127.0.0.1:9191`。可以带路径前缀（例如 `https://example.com/drivecinema`），代理转发时去掉前缀即可。

### 配置

`.env` 由 docker compose 自动加载，不进 Git。除 `setup.sh` 写入的几项外都是可选的：

| 变量 | 默认 | 说明 |
| --- | --- | --- |
| `DRIVECINEMA_DOMAIN` | | Caddy 申请证书的域名 |
| `TRANSMISSION_RPC_PASSWORD` | | Transmission 与 API 共用的 RPC 密码 |
| `TZ` | `Asia/Shanghai` | 时区，也用于每月流量的自然月 |
| `MAX_TASK_BYTES` | `4294967296`（4 GiB） | 单任务上限；未知大小的磁力链接按此值预留空间 |
| `MONTHLY_TRAFFIC_BYTES` | `21474836480`（20 GiB） | 每账号每月下载流量，可设 `unlimited` |
| `DISK_RESERVE_BYTES` | `1073741824` | 始终保留的空闲磁盘 |
| `ACTIVE_GLOBAL` | `5` | 本机同时下载的任务数（每账号最多 2 个） |
| `QUEUED_PER_USER` | `15` | 每账号未完成任务上限 |
| `SEED_RETENTION_HOURS` / `SEED_RATIO_LIMIT` | `24` / `2` | 上传完成后做种到 24 小时或分享率 2，先到者为准 |
| `DOWNLOAD_STALL_SECONDS` | `1800` | 下载无进展多久判为失败，`0` 关闭 |
| `PEER_PORT` / `API_PORT` | `51413` / `9191` | BT 端口、本机 API 端口 |

改完执行 `docker compose up -d` 生效。

### 数据与备份

| 卷 | 内容 |
| --- | --- |
| `data` | SQLite 数据库、`encryption.key` |
| `downloads` | 下载中的文件（上传校验后自动清理） |
| `transmission-config` | Transmission 设置与种子记录 |

`encryption.key` 在首次启动时自动生成，用来加密用户的 Google 离线授权和上传断点。**备份时数据库和它必须一起保存**，换了 key 已有授权就无法读取，用户需要重新连接。

```sh
docker compose run --rm --no-deps --user 0 -v "$PWD:/backup" --entrypoint sh api \
  -c 'tar -czf /backup/drivecinema-data-$(date +%Y%m%d).tgz -C /data .'
```

### 升级

```sh
git pull
docker compose up -d --build
```

数据库结构在启动时自动迁移。

### 管理命令

```sh
docker compose exec api python -m drivecinema.admin list
docker compose exec api python -m drivecinema.admin set <Google sub 或邮箱> --task 8GiB --monthly unlimited
```

`--task` / `--monthly` 可填大小（如 `500MiB`、`20GiB`）、`unlimited` 或 `default`（恢复默认），只改指定的一项。邮箱在账号下次授权云端下载时记录，此前用 `list` 显示的 Google sub 指定账号。

## 不用 Docker

`deploy/` 里有 systemd 部署所需的文件：`drivecinema.service`、`drivecinema.env.example`（环境变量模板，放到 `/etc/drivecinema.env`）和 `install.py`。`install.py` 面向已经装好系统 `transmission-daemon` 的 Ubuntu：创建 `drivecinema` 用户和目录、虚拟环境与环境文件，把 Transmission RPC 限制在本机并设置专用密码。以 root 运行：

```sh
python3 /opt/drivecinema/app/deploy/install.py --oauth-json /path/to/google-web-client.json --bind-address 127.0.0.1
```

之后用你自己的反向代理提供 HTTPS。worker 持有独占文件锁，不要用多个 uvicorn workers。管理命令以 root 运行 `/opt/drivecinema/venv/bin/python -m drivecinema.admin …`，它会读取 `/etc/drivecinema.env` 并切换到 `drivecinema` 用户。

## Google 授权

App 连接云端下载时，用服务器公布的 Web client ID 取得一次性 `serverAuthCode`；服务器换取并加密保存离线刷新凭据，按 Google 账号的 `sub` 隔离用户。上传只需要 `drive.file`，即只能访问本服务创建的文件。用户撤销授权、会话过期或更换服务器时需在 App 里重新连接。

Google 项目处于 Testing 时，使用者需要在测试用户名单里，离线授权约 7 天失效。面向更多用户前，请核对 [OAuth 发布状态](https://developers.google.com/identity/protocols/oauth2/production-readiness/overview) 和所用 scope 的验证要求。

## 容量与清理

- 每个账号有单任务上限和每月下载流量配额，默认 4 GiB / 20 GiB，可按账号改为其他值或不限（见下方「账号配额」）。每用户最多 2 个活跃任务，服务器总计最多 5 个（`ACTIVE_GLOBAL`）；暂停的任务保留文件但不占活跃名额，继续时若名额已满则回到队列等待；每用户最多 15 个未完成任务（`queued`、`adding`、`downloading`、`uploading`、`paused` 合计，`QUEUED_PER_USER`）；这不是种子内的文件数或 GiB 限制，也不提高并发，按账号覆盖尚未实现。
- 每月流量按 Asia/Shanghai 自然月统计当月创建任务的下载字节：进行中和已完成的任务按完整大小计入，失败或取消的任务只计已下载部分。已知大小的种子在添加时检查；磁力链接在取得元数据、知道实际大小后检查，超出配额的任务暂停并标记失败。App 的云端下载页显示本月用量和两项上限。
- 保留 1 GiB 可用磁盘缓冲；创建任务时预留尚未下载的字节，未知大小磁力链接按完整 4 GiB 预留。服务器空间不足会拒绝或暂停任务，扩容前并非所有 4 GiB 任务都能接收。
- 上传采用可恢复分块，保留远端文件 ID、确认的偏移和加密的上传会话地址。每个文件都核对大小与 MD5。
- 全部上传成功后做种，到 24 小时或该种子的上传量达到自身下载量的 2 倍（`SEED_RATIO_LIMIT`，默认 `2`，设为 `0` 取消此上限）为止，先到者为准。上限同时写入 Transmission 的单种子分享率（`seedRatioLimit`），服务未运行时由 Transmission 自行停止做种；服务发现达到上限后停止种子并立即清理。下载途中就已达到上限时不中断下载，只把该种子的上传限速设为 0，上传到 Drive 校验后立即清理。清理前重新验证 Drive 副本，随后仅删除该 App 任务的服务器文件和 Transmission 记录，不删除 Drive 文件。
- 上传失败保留文件与进度，可重试。取消保留服务器文件和已经上传的部分；界面的「清理服务器副本」需再次确认。
- 本机下载连续 30 分钟没有文件字节进展（含等待磁力元数据）时，停止 Transmission 任务并标为失败，释放并发名额让后续任务继续。上传给 peer 的活动不重置计时；文件与断点保留，可在 App 重试。暂停、校验和已经下载完成等待上传的任务不触发此超时，继续 / 重试重新计时。进展时间存入 SQLite，服务重启不会重置；旧任务首次加载从当时开始计时。`DOWNLOAD_STALL_SECONDS` 默认为 `1800`，设为 `0` 可关闭；远端下载节点暂不执行此超时策略。
- 同一 info hash 已存在时拒绝重复添加，不接管其他账号或原有 Transmission 任务。

## AI 接入（MCP）

服务地址下的 `POST /mcp` 是 MCP 端点（Streamable HTTP，只返回 JSON，不开事件流），让 Claude、ChatGPT 等 AI 客户端管理账号的云端下载：`list_downloads`、`add_download`、`control_download`（暂停 / 继续 / 重试）、`remove_download`（取消 / 删除）。工具在 `drivecinema/jobs.py` 中与 REST API 共用同一套规则（配额、名额、同种子去重、删除语义）。

工具的名称、说明和参数 schema 来自 `drivecinema/mcp_tools.json`；其中每个工具都必须在 `mcp.py` 的 `HANDLERS` 中实现，否则服务启动即失败。参数按目录中的 schema 校验后才交给实现。App 内已不再有 AI 助手，外部 AI 客户端是使用这些能力的唯一途径。

客户端使用 App「设置 · 外部 AI 接入 · MCP 接入」创建的个人访问令牌（`Authorization: Bearer dcai_…`）。令牌只显示一次、只存 SHA-256，每账号最多 10 个，可随时撤销，账号注销时一并删除；它只能调用上述工具，不是 App 会话，也不能访问 Drive。每个账号每分钟最多 60 次工具调用。

## App 内账号删除

认证的 `POST /v1/account/delete` 返回 202，立即撤销该账号会话、取消任务，并由现有 worker 等待上传停止后清理账号、刷新凭据、任务、配额、上传断点和服务器暂存文件。清理失败自动重试，成功后移除删除请求。只处理该账号已核对归属的任务，不操作用户 Drive 副本及 appData 同步文件。删除中的账号不能创建会话或新任务；新任务事务内再次检查，以避免与删除请求竞态。前台重新授权时必须保持用户原来确认的账号。

## 下载节点

主服务器服务器容量不足时，排队任务可交给其他机器上的下载节点。节点运行 `python -m drivecinema.node` 和自己的 Transmission，主动连接主服务器（拉取式，节点无需入站端口），每 5 秒：向主服务器取自己持有的任务、按主服务器的状态和用户操作处理、上报进度，再尝试领取一个新任务。主服务器有空位时总是自己先做；每账号 2 个活跃任务的限制跨服务器与节点统一计算，单机 5 个并行与磁盘预留只约束主服务器本机。`ACTIVE_GLOBAL=0` 让主服务器不再启动新任务、全部交给节点，用于验收新节点。VPS 部署与真实任务验收步骤见 `Docs/DownloadNode-VPS.md`。

- 主服务器保留全部状态、配额与用户操作。节点上报文件大小后由主服务器检查单任务与月流量配额，通过前节点限速 1 KiB/s，与本机一致。
- 节点每次上报续租约（默认 180 秒，`Settings.node_lease_seconds`）。租约过期的任务回到队列（失败任务保持失败、可重试），重新下载后按上传断点和 MD5 续传；已上传或已取消的任务视为副本已随节点清除。节点发现不再持有的任务会删除其 Transmission 记录和文件。
- 节点拿不到账号刷新凭据。它只能为自己持有、处于上传中或已上传状态的任务向主服务器申请短期 access token，并读写这些任务的 Drive 目录与上传断点记录；种子来源仅在添加阶段下发。节点凭据只存哈希。
- 上传完成后节点做种至清理时间（24 小时）、上传量达到下载量 2 倍或用户清理，清理前同样重新核对 Drive 副本。分享率上限由主服务器随任务下发，节点写入自己的 Transmission，达到后上报，主服务器把清理时间提前。账号删除会等节点删除副本、交回任务后再清除账号数据。

在主服务器注册节点（令牌只显示一次）：

```sh
docker compose exec api python -m drivecinema.admin node-add vps-1 --slots 2
docker compose exec api python -m drivecinema.admin node-list
docker compose exec api python -m drivecinema.admin node-remove vps-1   # 其任务在下一轮回到队列
```

### VPS

使用与 systemd 部署相同的代码与虚拟环境（`/opt/drivecinema/app`、`/opt/drivecinema/venv`），系统 Transmission 的 `umask` 设为 7、RPC 只监听 `127.0.0.1`。下载目录需让节点和 Transmission 都能读写：

```sh
install -d -o drivecinema -g debian-transmission -m 2770 /srv/drivecinema-node
cat > /etc/drivecinema-node.env <<'ENV'
DRIVECINEMA_CONTROL_URL=https://dc.example.com
DRIVECINEMA_NODE_TOKEN=<node-add 输出的令牌>
DRIVECINEMA_DOWNLOAD_DIR=/srv/drivecinema-node
TRANSMISSION_RPC_URL=http://127.0.0.1:9091/transmission/rpc
TRANSMISSION_RPC_USER=<Transmission RPC 用户>
TRANSMISSION_RPC_PASSWORD=<Transmission RPC 密码>
ENV
chmod 600 /etc/drivecinema-node.env
cp /opt/drivecinema/app/deploy/drivecinema-node.service /etc/systemd/system/
systemctl daemon-reload && systemctl enable --now drivecinema-node
```

节点地址必须是 HTTPS。节点不需要 Google OAuth 配置和加密密钥。

### Docker 云沙箱 kit

`drivecinema-node.yaml` 是 Docker Sandboxes v3 workload kit，`Server/` 即构建上下文（`.dockerignore` 只放入 `requirements.txt`、`drivecinema/` 和 `deploy/sandbox/`）。镜像基于 Ubuntu 24.04；启动钩子每次开机以 `agent` 用户启动 Transmission（RPC 仅监听 `127.0.0.1:9091`，凭据在 `/home/agent/.config/drivecinema/rpc.env`），带节点环境变量创建时再启动节点进程，日志在 `/home/agent/.local/state/drivecinema/node.log`。网络策略放行全部出站；云沙箱不接受入站 peer 连接，也不支持 `long-running@1`，单台最长存活 24 小时。

```sh
docker buildx build Server -f Server/drivecinema-node.yaml \
  --platform linux/amd64,linux/arm64 --tag docker.io/<你的用户名>/drivecinema-node:0.2.0 --push
sbx --cloud create --name dc-node-1 --ttl 24h --on-timeout delete --allow-network '**' \
  -e DRIVECINEMA_CONTROL_URL=https://dc.example.com -e DRIVECINEMA_NODE_TOKEN=<令牌> \
  docker.io/<你的用户名>/drivecinema-node:0.2.0
sbx --cloud exec dc-node-1 drivecinema-probe 120
```

`drivecinema-probe` 报告出站 TCP / UDP、HTTP 上下行和以 Debian netinst 官方种子测得的 BT 速度与 peer 数。`sbx` 从本地目录构建 v3 kit 需要本机 Docker；也可以在一台云沙箱（自带 Docker 与 buildx）里构建，云沙箱默认 arm64，先执行 `docker run --privileged --rm tonistiigi/binfmt --install amd64` 再构建两种架构。账号默认网络策略为 deny-all，创建节点必须带 `--allow-network '**'`。私有 kit 由 `sbx` 以登录账号拉取。

2026-11-10 在云沙箱（AWS us-west-2，2 vCPU / 4 GiB / 20 GB）实测 0.1.0：任意端口出站 TCP 可用，Debian 13.7 DVD 种子（3.99 GB，HTTP tracker）约 70 秒下完，峰值约 70 MB/s、约 60 个 peer；HTTP 下行约 30 MB/s，上行约 12–28 MB/s；停止后恢复会还原内存快照，Transmission 继续运行。除 DNS 外出站 UDP 不通（DHT 引导节点、STUN、NTP 均超时），因此 DHT、uTP 与 UDP tracker 不可用，只靠 DHT 找 peer 的磁力链接拿不到元数据；控制台自定义策略可勾选 UDP，但未能验证。同日该账号随后被禁止创建沙箱（`Sandbox creation and start are disabled for this account`，控制台显示为资源上限），原因待 Docker 回复。0.2.0（含节点进程）尚未在云端运行。

## 测试

```sh
python3 -m venv .venv && .venv/bin/pip install -r requirements.txt pytest
.venv/bin/python -m pytest -q
```

测试使用临时数据库和 fixture，不连接真实的 Google 或 Transmission。
