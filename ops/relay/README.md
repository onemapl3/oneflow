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

Mac 应用通过环境变量 `ONEFLOW_RELAY` 读取自己的 HTTPS 地址（含 `/api/`），通过 `ONEFLOW_WORKER_TOKEN_FILE` 读取发布机令牌文件的绝对路径。未配置时这条中转通道关闭。不要把 `worker.token` 发给手机用户。手机可通过发布机生成的二维码和确认步骤配对。

独立 Node 发布脚本使用 `PUBFLOW_RELAY`，启动时必须显式提供地址。`pair.mjs` 通过 `PUBFLOW_TOKEN_FILE` 读取令牌文件，默认位置为用户目录下的 `.config/pubflow/worker.token`。独立 `worker.mjs` 还依赖外部浏览器工具，测试时请设置 `PUBFLOW_DRY_RUN=1`。模型地址、模型名称和密钥文件由 `PUBFLOW_MODEL_ADDRESS`、`PUBFLOW_MODEL`、`PUBFLOW_MODEL_KEY_FILE` 指定，默认留空。

这是自建实例示例。对外运营前需要自行处理 HTTPS、访问控制、流量与存储配额、数据保存期限、备份和源码获取入口。
