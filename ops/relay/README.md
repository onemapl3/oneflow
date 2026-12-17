# 自建中转

中转服务在手机和发布机之间传递稿件与媒体。`relay.py` 处理配对和任务，`space.py` 处理跨设备共享，`model_proxy.py` 提供受认证的固定模型转发接口。只需要 Python 标准库。

## 在本机启动一个新实例

在仓库根目录运行。下列示例使用独立临时目录，生成随机凭据，终端只显示目录。服务器读取凭据的 SHA-256 摘要，原始凭据只留在该目录的两个文件里。请妥善保管它们。

```sh
umask 077
export CREDENTIALS_DIRECTORY="$(mktemp -d)"
export PUBFLOW_RELAY_DATA="$CREDENTIALS_DIRECTORY/data"
export PUBFLOW_RELAY_PORT=8091
python3 - <<'PY'
import hashlib, json, os, pathlib, secrets
folder = pathlib.Path(os.environ["CREDENTIALS_DIRECTORY"])
hashes = {}
for role in ("device", "worker"):
    value = secrets.token_hex(32)
    (folder / (role + ".token")).write_text(value)
    hashes[role] = hashlib.sha256(value.encode()).hexdigest()
(folder / "tokens.json").write_text(json.dumps(hashes))
print(folder)
PY
python3 ops/relay/relay.py
```

默认服务只监听 `127.0.0.1`。长期运行时把凭据和数据放进仓库外的持久目录，用 HTTPS 反向代理对外提供 `/api/`，并把 `PUBFLOW_PUBLIC_URL` 设为自己的 HTTPS 站点根地址。不要把本机端口直接暴露到公网。无需模型转发时，可在数据目录创建 `model-proxy.disabled` 空文件。

## 连接发布机

Mac 应用通过环境变量 `ONEFLOW_RELAY` 读取自己的 HTTPS 地址（含 `/api/`），通过 `ONEFLOW_WORKER_TOKEN_FILE` 读取发布机令牌文件的绝对路径。未配置时读 `~/.config/pubflow/worker.token`，连源码里的 `RelayAddress.owner`（占位地址，自己搭建时改成自己的）；没有令牌时 Mac 只经 iCloud 接单。不要把 `worker.token` 发给手机用户。手机可通过发布机生成的二维码和确认步骤配对。

独立 Node 发布脚本使用 `PUBFLOW_RELAY`，启动时必须显式提供地址。`pair.mjs` 通过 `PUBFLOW_TOKEN_FILE` 读取令牌文件，默认位置为用户目录下的 `.config/pubflow/worker.token`。独立 `worker.mjs` 还依赖外部浏览器工具，测试时请设置 `PUBFLOW_DRY_RUN=1`。模型地址、模型名称和密钥文件由 `PUBFLOW_MODEL_ADDRESS`、`PUBFLOW_MODEL`、`PUBFLOW_MODEL_KEY_FILE` 指定，默认留空。

这是自建实例示例。对外运营前需要自行处理 HTTPS、访问控制、流量与存储配额、数据保存期限、备份和源码获取入口。

## 对外开放（可选）

给不认识的人用时再开，默认都关着：

- `PUBFLOW_OFFICIAL_RELAY=1`：不提供安装页，按空间计数。
- `PUBFLOW_ACCOUNT_MONTH_GB`：每个空间每月经中转的流量；`PUBFLOW_SPACE_STORE_MB`：每个空间长期存储；`PUBFLOW_DISK_FLOOR_GB`：磁盘剩余低于它时不再写长期文件，发布照常。
- `PUBFLOW_APPLE_AUDIENCES`（App 的 bundle id，逗号分隔）、`PUBFLOW_APPLE_SERVICES_ID`（Mac 网页登录）：开启「通过 Apple 登录」；`PUBFLOW_SIGNUPS=open` 允许新账号自己开空间，`PUBFLOW_SPACES_MAX`、`PUBFLOW_SIGNUPS_PER_DAY`、`PUBFLOW_SIGNUPS_PER_SOURCE_DAY` 限总数和每天新开数。
- `traffic_guard.py`：按主机套餐的月流量（`PUBFLOW_ALLOWANCE_GB`、`PUBFLOW_SINCE`）计数，写到 `PUBFLOW_TRAFFIC_FILE`，90% 停收上传，98% 停掉网页服务直到下个月。
- `admin.py spaces | summary | disable <空间> | enable <空间>`：在服务器上看各空间用量、停用或恢复一个空间，不显示名字和钥匙。

## 从零搭一台对外的中转

下面的 `relay.example.com` 换成自己的域名。用到的模板都在这个目录：`pubflow-relay.service`、`official-limits.conf`、`traffic-guard.service`、`traffic-guard.timer`、`Caddyfile.official`、`oneflow-tunnel.service`、`cf-tunnel.sh`。凭据、隧道钥匙和数据都不进仓库。

1. **机器**：1 GB 内存够（一个 Python 进程，加 Caddy、cloudflared）。盘要比 `PUBFLOW_DISK_FLOOR_GB` 大得多。挑按月给一大份流量的套餐：一个文件经中转先进后出，吃两份。防火墙只开 22、80、443；隧道只往外连，不用开口。
2. **装包**（Ubuntu）：`python3`（3.9 以上，只用标准库）、`caddy`，`cloudflared` 用 Cloudflare 的 apt 源：
   ```sh
   sudo mkdir -p --mode=0755 /usr/share/keyrings
   curl -fsSL https://pkg.cloudflare.com/cloudflare-main.gpg | sudo tee /usr/share/keyrings/cloudflare-main.gpg >/dev/null
   echo 'deb [signed-by=/usr/share/keyrings/cloudflare-main.gpg] https://pkg.cloudflare.com/cloudflared any main' | sudo tee /etc/apt/sources.list.d/cloudflared.list
   sudo apt-get update && sudo apt-get install -y caddy cloudflared
   ```
3. **中转程序**：`relay.py`、`space.py`、`model_proxy.py`、`traffic_guard.py`、`admin.py` 放 `/opt/pubflow/relay/`；`pubflow-relay.service` 放 `/etc/systemd/system/`；`official-limits.conf` 改好 bundle id、Services ID 和 `PUBFLOW_PUBLIC_URL` 后放 `/etc/systemd/system/pubflow-relay.service.d/limits.conf`。另要一个 `/etc/pubflow-relay/tokens.json`（600），内容是上面「在本机启动一个新实例」那样算出的两把钥匙的摘要，没有它程序起不来。然后 `systemctl enable --now pubflow-relay`。数据目录 `/var/lib/pubflow-relay` 里有给 Apple 账户编号算摘要的盐，丢了原来的人再登录会开成新空间，要备份。
4. **用量闸门**：`traffic-guard.service` 里填自己套餐每月的流量 `PUBFLOW_ALLOWANCE_GB` 和机器建好的时间 `PUBFLOW_SINCE`（UTC，首月按它折算）；只按出站收钱的服务商加 `PUBFLOW_COUNT=out`。和 `traffic-guard.timer` 一起放 `/etc/systemd/system/`，`systemctl enable --now traffic-guard.timer`，再重启 `pubflow-relay`。
5. **Caddy**：`Caddyfile.official` 放 `/etc/caddy/Caddyfile`，`systemctl reload caddy`。域名指着隧道时它签不了证书，不影响；回退到直连后它自己签。
6. **门口**：先在有 Cloudflare 登录的电脑上 `cloudflared tunnel login`，再用 `cf-tunnel.sh`（`RELAY_HOST=relay.example.com`）：`create` 建隧道，`push <ssh 主机>` 把隧道装到机器上，`route` 把域名指到隧道，`status` 看连上几条，`rollback` 改回原来的解析。Cloudflare 免费版单个请求最多 100 MB、等回应最多 100 秒，中转的分片上限和等候时长都在里面。
7. **检查**：机器上 `systemctl is-active pubflow-relay caddy oneflow-tunnel traffic-guard.timer` 都是 active，`sudo python3 /opt/pubflow/relay/admin.py summary` 有输出；外面 `https://relay.example.com/api/health` 回 200。
8. **App 里**：把 `OfficialRelay.address` 填成 `https://relay.example.com/api/`，再编译，App 里才会出现「OneFlow 官方服务器」和「通过 Apple 登录」。

**放在已有服务的机器上**：服务名、端口、目录都换成自己的，原有的一样不碰。端口挑空着的，`push` 时带上 `RELAY_PORT`；`PUBFLOW_STOP_UNITS` 只写这套自己的门口；`PUBFLOW_NET_CARDS` 写连外网的那块网卡，不然机器上别的服务互相传的也算进去；机器早就开着的，第一次跑会把开机以来网卡上的全算进当月，先写好 `/var/lib/pubflow-traffic/state.json` 再开定时器。
