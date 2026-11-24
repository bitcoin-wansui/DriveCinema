# 下载节点：VPS 部署与真实任务验收

本文是在一台 VPS 上部署 DriveCinema 下载节点、并用真实任务完成验收的操作手册。原理与接口见 `Server/README.md` 的「下载节点」一节，代码在 `Server/drivecinema/node.py`（节点）与 `Server/drivecinema/nodes.py`（主服务器）。

## 1. 一个任务在节点上的完整过程

| 阶段 | 主服务器状态 | 节点做什么 | 用户在 App 看到 |
|---|---|---|---|
| 排队 | `queued` | 每 5 秒调用 `POST /v1/nodes/claim` 上报可用空间。主服务器本机有空位时不交给节点 | 排队中 |
| 领取 | `adding` | 收到来源（磁力 / 种子），在 `下载目录/<任务 ID>` 加入 Transmission，限速 1 KiB/s 后启动 | 准备中 |
| 下载 | `downloading` | 每次上报名称、hash、大小、已下载字节、速度，同时续租约（180 秒）。主服务器首次拿到真实大小时检查单任务与月流量配额，通过后节点才解除限速 | 下载进度与速度 |
| 超额 | `failed` | 主服务器判定超额后节点停止种子，保留文件 | 失败及原因 |
| 上传 | `uploading` | 下载完成后申请进入上传；向主服务器取 1 小时有效的 access token，按主服务器保存的目录和断点分块上传，每个文件核对大小与 MD5 | 上传进度与速度 |
| 做种 | `uploaded` | 继续做种并续租约；上传量达到下载量 2 倍时停止种子并上报 | 已完成 |
| 清理 | `uploaded` + 已清理 | 到 24 小时、上传量达到下载量 2 倍或用户点「清理服务器副本」：重新核对 Drive 副本，再删除种子和文件，交回任务 | 已清理 |

用户操作（暂停、继续、重试、取消、清理）写在主服务器，节点在下一轮读到后执行并回报。取消时节点直接删除种子和文件。

节点离线超过 180 秒：主服务器收回任务，下载中 / 暂停 / 上传中的任务回到队列，从头下载，再按上传断点与 MD5 续传；已上传和已取消的任务视为副本已随节点清除；失败任务保持失败，可重试。节点恢复后发现不再持有的任务会删除其文件。

## 2. VPS 要求

- Ubuntu 22.04 / 24.04，Python ≥ 3.10，root 权限。
- 磁盘：`并行数 × 单任务上限（默认 4 GiB）+ 1 GiB 预留`，2 并行至少 10 GiB 空闲。
- 网络：出站 TCP 与 UDP 不受限（DHT、uTP、UDP tracker 需要 UDP）；不需要任何入站端口。带宽决定节点价值，优先选上下行都大的机房。
- 能访问 `https://dc.example.com`。

## 3. 主服务器：部署与注册

1. 主服务器已部署包含下载节点的代码（2026-11-10 起）。确认：

   ```sh
   systemctl is-active drivecinema
   curl -s -o /dev/null -w '%{http_code}\n' -A DriveCinema/1.0 https://dc.example.com/v1/nodes/jobs   # 期望 401
   ```

2. 注册节点，令牌只显示这一次，复制保存：

   ```sh
   cd /opt/drivecinema/app
   /opt/drivecinema/venv/bin/python -m drivecinema.admin node-add vps-1 --slots 2
   ```

## 4. VPS：安装

以下命令在 VPS 上以 root 执行，除非注明在 Mac 上。

```sh
apt-get update
apt-get install -y transmission-daemon python3-venv
systemctl stop transmission-daemon
useradd --system --user-group --home-dir /var/lib/drivecinema --shell /usr/sbin/nologin drivecinema
install -d -o drivecinema -g debian-transmission -m 2770 /srv/drivecinema-node
install -d -o root -g root -m 755 /opt/drivecinema/app
```

在 Mac 的仓库根目录上传代码（不带 macOS 扩展属性文件）：

```sh
COPYFILE_DISABLE=1 tar -C Server -czf - drivecinema deploy requirements.txt | ssh root@<VPS> 'tar -xzf - -C /opt/drivecinema/app --no-same-owner'
```

回到 VPS：

```sh
python3 -m venv /opt/drivecinema/venv
/opt/drivecinema/venv/bin/pip install --disable-pip-version-check -r /opt/drivecinema/app/requirements.txt
```

配置 Transmission：RPC 只监听本机并启用认证；`umask` 设为 7，使节点（同属 `debian-transmission` 组）能读写下载文件。

```sh
RPC_PASSWORD=$(python3 -c 'import secrets; print(secrets.token_urlsafe(32))')
python3 - "$RPC_PASSWORD" <<'EOF'
import json, sys
path = '/etc/transmission-daemon/settings.json'
config = json.load(open(path))
config.update({'rpc-enabled': True, 'rpc-bind-address': '127.0.0.1', 'rpc-port': 9091,
               'rpc-authentication-required': True, 'rpc-username': 'drivecinema', 'rpc-password': sys.argv[1],
               'rpc-whitelist-enabled': True, 'rpc-whitelist': '127.0.0.1',
               'rpc-host-whitelist-enabled': True, 'rpc-host-whitelist': 'localhost,127.0.0.1',
               'download-dir': '/srv/drivecinema-node', 'incomplete-dir-enabled': False,
               'dht-enabled': True, 'pex-enabled': True, 'utp-enabled': True, 'umask': 7})
json.dump(config, open(path, 'w'), indent=2)
EOF
systemctl start transmission-daemon
```

节点配置与服务（令牌为第 3 步的输出）：

```sh
umask 077
cat > /etc/drivecinema-node.env <<EOF
DRIVECINEMA_CONTROL_URL=https://dc.example.com
DRIVECINEMA_NODE_TOKEN=<node-add 输出的令牌>
DRIVECINEMA_DOWNLOAD_DIR=/srv/drivecinema-node
TRANSMISSION_RPC_URL=http://127.0.0.1:9091/transmission/rpc
TRANSMISSION_RPC_USER=drivecinema
TRANSMISSION_RPC_PASSWORD=$RPC_PASSWORD
DISK_RESERVE_BYTES=1073741824
EOF
cp /opt/drivecinema/app/deploy/drivecinema-node.service /etc/systemd/system/
systemctl daemon-reload
systemctl enable --now transmission-daemon drivecinema-node
```

确认：

```sh
systemctl status drivecinema-node --no-pager
journalctl -u drivecinema-node -n 20 --no-pager      # 正常时没有输出错误
```

主服务器上 `node-list` 应显示 vps-1 的「最近连接」在几秒内。

## 5. 真实任务验收

主服务器本机有空位时不会把任务交给节点。验收期间让主服务器暂停接收新任务（已在主服务器运行的任务不受影响）：

```sh
# 主服务器
echo 'ACTIVE_GLOBAL=0' >> /etc/drivecinema.env
systemctl restart drivecinema
```

> 验收期间若节点离线，新任务会一直排队；验收结束务必按第 6 节恢复。

### 5.1 完整链路

1. 用测试账号在 App 的云端下载添加一个小而热门的合法种子，例如 Debian netinst（约 800 MB）：
   `https://cdimage.debian.org/debian-cd/current/amd64/bt-cd/` 下的 `debian-*-amd64-netinst.iso.torrent`。会计入该账号当月流量。
2. 观察主服务器任务记录（只读）：

   ```sh
   sqlite3 -readonly /var/lib/drivecinema/jobs.sqlite3 \
     "SELECT substr(id,1,8),state,(SELECT name FROM nodes WHERE id=jobs.node),downloaded,total,uploaded,error FROM jobs ORDER BY created DESC LIMIT 3"
   ```

   期望依次看到 `adding` → `downloading`（节点名为 vps-1）→ `uploading` → `uploaded`。若服务器没有 sqlite3，可用 `/opt/drivecinema/venv/bin/python -c` 执行同样的查询。
3. VPS 上看下载：

   ```sh
   . /etc/drivecinema-node.env
   transmission-remote 127.0.0.1:9091 --auth "$TRANSMISSION_RPC_USER:$TRANSMISSION_RPC_PASSWORD" -l
   ```

   任务目录为 `/srv/drivecinema-node/<任务 ID>`。元数据到达后、主服务器配额检查通过前速度应被限制在约 1 KiB/s，几秒后解除。
4. App 中下载与上传进度、速度正常刷新；完成后打开 Drive「DriveCinema 下载」，核对目录名与文件大小。主服务器 `uploads` 表中该任务的文件 `verified=1`。
5. 在 App 点「清理服务器副本」：VPS 上该任务的种子与目录被删除，主服务器任务显示已清理。

### 5.2 用户操作

再添加一个任务，在下载中依次：暂停（VPS 上种子停止，App 显示暂停）→ 继续（恢复下载）→ 取消（VPS 上种子和目录被删除，主服务器状态 `cancelled`、已清理）。

### 5.3 节点离线与恢复

1. 下载中执行 `systemctl stop drivecinema-node`。
2. 约 3 分钟后主服务器任务回到 `queued`，错误信息为「下载节点已离线，任务已重新排队。」。
3. `systemctl start drivecinema-node`：节点先删除旧副本，再重新领取该任务并从头下载；若此前已上传了一部分，上传阶段从断点继续。

### 5.4 记录

记录节点所在机房、峰值与平均下载速度、上传到 Drive 的速度、各阶段耗时，以及上述每一步是否符合期望，追加到 `Docs/Validation.md`。

## 6. 恢复主服务器

```sh
# 主服务器：删除 ACTIVE_GLOBAL=0 这一行
sed -i '/^ACTIVE_GLOBAL=0$/d' /etc/drivecinema.env
systemctl restart drivecinema
```

之后主服务器满载（5 个并行或磁盘不足）时，新任务才会交给节点。

## 7. 日常运维

- 更新节点代码：重复第 4 步的上传命令，然后 `systemctl restart drivecinema-node`。重启不丢任务：节点从主服务器取回自己持有的任务，并按下载目录找回种子。
- 下线节点：主服务器执行 `python -m drivecinema.admin node-remove vps-1`，其任务在下一轮回到队列；再在 VPS 上 `systemctl disable --now drivecinema-node` 并删除 `/srv/drivecinema-node` 中的文件。
- 更换令牌：`node-remove` 后重新 `node-add`，更新 VPS 的 `/etc/drivecinema-node.env` 并重启。
- 主服务器代码更新与节点可以先后进行；节点 API 只增不改时无需同步重启。

## 8. 故障排查

| 现象 | 原因与处理 |
|---|---|
| 日志「中心服务请求失败（HTTP 401）」 | 令牌错误或节点已被移除，重新 `node-add` |
| `node-list` 最近连接停止更新 | 检查 `journalctl -u drivecinema-node`、VPS 到 `dc.example.com` 的 HTTPS 连通 |
| 任务长期停在 `adding` / 0% | 磁力链接拿不到元数据：检查 VPS 出站 UDP（DHT）和 tracker 可达性 |
| 「Transmission 凭据无效」 | `/etc/drivecinema-node.env` 的 RPC 密码与 Transmission 不一致；Transmission 运行时修改 settings.json 会被覆盖，须先停服务 |
| 「下载节点剩余空间不足」 | 清理磁盘或降低 `--slots` |
| 上传失败、错误含 HTTP 403 | 用户 Drive 空间或 API 配额不足；文件与断点保留，在 App 重试 |
| 文件权限错误 | 确认 `/srv/drivecinema-node` 为 `drivecinema:debian-transmission`、模式 `2770`，Transmission `umask` 为 7 |

## 9. 安全边界

- 节点令牌在主服务器只存哈希，泄露后用 `node-remove` 立即失效。
- 节点只能读写自己持有的任务；Drive access token 只对上传中 / 已上传的任务签发，有效期约 1 小时，权限为 `drive.file`。刷新凭据与加密密钥只在主服务器。
- 节点会接触用户提交的种子来源和下载内容，应使用可信的 VPS，并在隐私政策中说明下载节点的存在。
