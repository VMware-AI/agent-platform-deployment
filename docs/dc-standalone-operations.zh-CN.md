# dc-standalone 操作手册（运维指南）

本手册覆盖 dc-standalone 的**运维**侧：如何部署、健康检查、更新配置、卸载。
简明的快速上手在 [README.md](../docker-compose/standalone/README.md)；本文是详细、
分步骤的参考。

> Tarball 目录结构（`make package-dc-standalone` 产物）：
>
> ```
> agent-platform-dc-standalone-<v>/
> ├── install.sh, verify.sh, uninstall.sh
> ├── manifest.yaml, README.md, dc-standalone-operations.<locale>.md  ← 本文件
> ├── .env.example
> ├── prometheus.yml.tmpl                ← install.sh 渲染 → ./prometheus.yml
> ├── config/                              ← litellm-config.yaml（prometheus.yml 不在这里）
> ├── manifests/docker-compose.yml + init-db.sh
> └── scripts/preflight.sh + load-images.sh
> ```
>
> 同级目录：`agent-platform-marketplace-dist-<v>/dist/`（agent 包完整包，可选）、
> `agent-platform-images-<v>-<arch>/images/images.tar.gz`（离线镜像包 —— 发布包
> **不含**它，需要气隙安装时由运维用 `make package-images` 自建）

---

## 1. 用发布包部署

发布包提供的是 **flavor tarball** 和 **marketplace agent 包完整包**，
**不含镜像包** —— 默认安装路径在安装时从 `quay.io` 拉取所有镜像，
目标主机需要有 registry 访问权限。气隙安装见
[§1.1](#11-离线部署目标机访问不到-registry)。

```bash
# 在目标主机（Linux 机器，已装 docker）：
mkdir -p /opt/agent-platform && cd /opt/agent-platform

# 把 tar 包解压到同级目录：
tar -xzf /path/to/agent-platform-dc-standalone-<v>.tar.gz  # → agent-platform-dc-standalone-<v>/
# 可选 —— agent 包完整包（441MB）。必须是 flavor 目录的**同级**目录：
# install.sh 找的是 ../agent-platform-marketplace-dist-*/dist
tar -xzf /path/to/agent-platform-marketplace-dist-<v>.tar.gz # → agent-platform-marketplace-dist-<v>/

cd agent-platform-dc-standalone-<v>
cp .env.example .env

# （可选）编辑 .env — 见 §3 看哪些变量需要改
$EDITOR .env

./install.sh
```

### 1.1 离线部署（目标机访问不到 registry）

先在能访问 `quay.io` 的机器上把镜像导出来，再把镜像包带到目标机。

**导出哪些镜像。**
[`origin-images-list.txt`](../origin-images-list.txt) 是权威清单 —— 每行一个
`<repo>:<tag>`，和 compose / helm manifest 里的默认镜像引用完全一致：

| 镜像 | 作用 |
|---|---|
| `quay.io/vmware-ai/litellm:v1.89.4` | LiteLLM 数据面 |
| `quay.io/vmware-ai/agent-platform-backend:latest` | 后端控制面 |
| `quay.io/vmware-ai/agent-platform-console:latest` | console SPA + nginx |
| `quay.io/vmware-ai/postgres:16` | postgres |
| `quay.io/vmware-ai/redis:7` | redis |
| `quay.io/vmware-ai/prometheus:v3.5.4` | prometheus |
| `quay.io/vmware-ai/grafana:10.4.0` | grafana |
| `quay.io/vmware-ai/opentelemetry-collector-contrib:0.110.0` | OTel collector（request_log 采集） |
| `quay.io/vmware-ai/agent-marketplace-api:latest` | marketplace-api（agent 包 + 技能） |

**怎么导出。** 按目标机的架构选包（x86_64 → `amd64`，aarch64 → `arm64`）：

```bash
make package-images-amd64      # → dist/agent-platform-images-<ver>-amd64.tar.gz
make package-images-arm64      # → dist/agent-platform-images-<ver>-arm64.tar.gz
```

它会按目标架构逐个拉镜像、`docker save` 合成一个 tar、gzip、写
`SHA256SUMS`，最后把整个 `agent-platform-images-<ver>-<arch>/` 目录打成
tarball。手工做也可以：

```bash
case "$(uname -m)" in
  x86_64)  IMG_ARCH=linux/amd64 ;;
  aarch64|arm64) IMG_ARCH=linux/arm64 ;;
esac

while read -r img; do
  [[ -z "$img" || "$img" == \#* ]] && continue
  docker pull --platform="$IMG_ARCH" "$img"
done < origin-images-list.txt

docker save --platform="$IMG_ARCH" \
  -o images.tar $(grep -v '^#' origin-images-list.txt | grep -v '^$')
gzip images.tar
sha256sum images.tar.gz > SHA256SUMS
```

**在目标机上离线部署。** 把镜像包带过去（scp / 移动介质 / U 盘都行），
解到 flavor 目录的**同级**位置，然后照常跑 `install.sh`：

```bash
cd /opt/agent-platform
tar -xzf "agent-platform-images-<ver>-amd64.tar.gz"   # → ./agent-platform-images-<ver>-amd64/
tar -xzf agent-platform-dc-standalone-<ver>.tar.gz    # → ./agent-platform-dc-standalone-<ver>/
cd agent-platform-dc-standalone-<ver>
cp .env.example .env
$EDITOR .env
./install.sh    # 找到 ../agent-platform-images-*/images/images.tar.gz → docker load
```

`install.sh` 会在 flavor 目录旁边找镜像包
（`../agent-platform-images-*/images/images.tar.gz`），找到就 `docker load`，
不再走 `docker compose pull`。镜像包放在别处的话，用
`--images=<path-to-images.tar.gz>` 显式指定。

`install.sh` 会按顺序执行：

1. 如果传了 `--env-file` 而文件不存在则报错；否则用内嵌的密钥填充逻辑
   （等价 `common/scripts/generate-secrets.sh`）从 `.env.example`
   自动生成 `.env`。
2. 校验 `EXTERNAL_IP` —— 拒绝 empty / `0.0.0.0` / `localhost` /
   `127.x.x.x` / `::1`。必须填真实服务器 IP。
3. 自动生成任何空的密钥：`LITELLM_MASTER_KEY`（`sk-local-<hex>`）、
   `LITELLM_SALT_KEY`、`POSTGRES_PASSWORD`、`ADMIN_BOOTSTRAP_PASSWORD`
   （含大小写+数字）、`SECRETS_ENCRYPTION_KEY`（32-byte hex）。
   操作员已设置的非空值不会被覆盖。`SECRETS_ENCRYPTION_KEY` **同时**
   镜像到同级 `.secrets_encryption_key` 文件供备份。
4. 给 `.env` 缺失但 compose 引用的变量填默认值（如 `POSTGRES_USER`、
   `POSTGRES_DB`），避免 compose 收到空字符串。
5. 自举 TLS：`${SSL_CERT_PATH:-certs/tls.crt}` /
   `${SSL_KEY_PATH:-certs/tls.key}`。如果操作员已经放了证书就直接复用，
   否则生成 365 天的自签名证书，SAN 含 `EXTERNAL_IP`、`127.0.0.1`、
   `localhost`（让宿主 `curl -k` 也能跑 smoke test）。
6. 自动填充 `ALLOWED_ORIGINS` —— 空值时设为 `https://${EXTERNAL_IP}`
   （console 强制 HTTPS，默认端口 443，不带端口后缀）；非空但缺这个
   URL 就追加。
7. 跑 `scripts/preflight.sh`（docker、compose 插件、架构、磁盘）。
8. 如 `manifest.yaml` 里 `images.sha256` 非空，先校验 SHA256，
   再 `scripts/load-images.sh ../agent-platform-images-*/images/images.tar.gz`
   → `docker load -i`。只有运维自建了镜像包并放在同级目录时才会走这一步；
   否则本发布包不含镜像包，安装时直接从 registry 拉
   （`docker compose pull`）。
9. **渲染 `prometheus.yml.tmpl` → `prometheus.yml`** 到 `manifests/`
   —— 把 `LITELLM_MASTER_KEY` 代入 Bearer 凭据，使 prometheus 能抓
   litellm 的 `/metrics`。每次 install 都重新渲染，密钥轮换后自动
   生效；文件内容变了还会给 prometheus 发 `SIGHUP` 让它重载 ——
   它自己的 fsnotify 监听在 bind mount 上不一定触发，bearer 没换过来
   的话 litellm 那个 target 会 401 变 DOWN。渲染是**原地写**（同一个
   inode），因为容器 bind-mount 挂的就是这个文件。渲染产物已 gitignore，
   宿主权限 644（world-readable，因为 prometheus 容器以 `nobody` 用户运行）。
10. `docker compose -f manifests/docker-compose.yml --env-file .env
    -p agent-platform up -d`。compose 里所有 bind-mount 路径都是相对
    它自己目录的 `./...`，无需在 `.env` 里塞任何 layout 相关的变量。
11. `./verify.sh` —— smoke test，**9 个容器** + **8 个 HTTP 探针** +
    prometheus 抓取状态（包含 grafana、litellm、self）+ 数据库认证探针。

**预计耗时**：60–120 秒（取决于 docker 缓存冷热，包含首次 postgres
初始化和后端迁移）。

---

## 2. 从源码树部署（在线）

```bash
git clone <repo>
cd agent_platform-deployment/docker-compose/standalone
./install.sh
```

`install.sh` 会自动检测布局 —— 流程和 §1 一样，但有这些区别：

- 在源码树下执行；compose 文件的 `./...` bind-mount 解析到 `manifests/`
  目录（跟 tarball 里完全一致，**没有 layout 切换**）。
- 走 `docker compose pull`，不走 `load-images.sh`；直接从镜像仓库
  拉取。需要出口网络能访问 `quay.io/vmware-ai/*` 和
  `quay.io/agent-platform-*`。
- 末尾会调 `./verify.sh`，所以 smoke test 摘要和 §1 一致。

---

## 3. 从其他机器用浏览器访问

服务对外绑定按用途分两类（默认）：

| 服务 | 主机绑定 | 容器内端口 | 备注 |
|---|---|---|---|
| console | `${BIND_IP:-0.0.0.0}:${CONSOLE_HTTPS_PORT:-443}` → EXTERNAL_IP 侧 | 443 (HTTPS) | console 强制 HTTPS；这就是浏览器要打开的地址 |
| console | `${BIND_IP:-0.0.0.0}:${CONSOLE_HTTP_PORT:-80}` → EXTERNAL_IP 侧 | 80 (HTTP) | 明文入口，301 跳到上面的 HTTPS 入口 |
| backend | `127.0.0.1:${BACKEND_PORT:-8080}` | 8080 | 仅回环 —— 由 console 反代 |
| litellm | `127.0.0.1:4000` | 4000 | 仅回环 —— 同 backend |
| prometheus | `${BIND_IP:-0.0.0.0}:9090` | 9090 | 暴露出来便于临时查看抓取状态 |
| grafana | `${BIND_IP:-0.0.0.0}:3000` | 3000 | 暴露出来便于看仪表盘 |

1. **`EXTERNAL_IP`** —— 必填，浏览器 URL 里写的 IP。`.env.example`
   留空，`install.sh` 拒绝 empty / `0.0.0.0` / `localhost` /
   `127.x.x.x` / `::1`：
   ```bash
   EXTERNAL_IP=192.168.1.42   # 只在这张网卡上对外服务 UI
   ```
2. **`CONSOLE_HTTPS_PORT`** —— 映射到 console :443（HTTPS）的主机端口，
   默认 443。Linux 上 1024 以下端口需要 root 或
   `CAP_NET_BIND_SERVICE`，可改：
   ```bash
   CONSOLE_HTTPS_PORT=8443
   ```
   然后访问 `https://<EXTERNAL_IP>:8443/`（不是 `:443`）。console 的
   明文入口会跟着一起跳 —— 跳转目标是**对外**的 HTTPS 端口，所以
   `http://<EXTERNAL_IP>/` 也会落到 `:8443`。
   `CONSOLE_HTTP_PORT`（默认 80）单独控制明文入口的主机端口，80 没被
   占用就不用管。
   > 老的 `.env` 里有一个 `CONSOLE_PORT=80`。它当年指的是明文入口的
   > 端口，而且**从来没生效过**（compose 里两个端口都是写死的），所以
   > `install.sh` 会把它迁移到 `CONSOLE_HTTP_PORT` 并打印提示。
3. **`BIND_IP`** —— 独立于 `EXTERNAL_IP` 控制监听网卡。
   默认 `0.0.0.0`。需要让 console/grafana/prometheus **只**绑特定
   NIC 时设置（例如双网卡服务器、`EXTERNAL_IP` 和实际监听 NIC 是
   不同网段）。
4. **`ALLOWED_ORIGINS`** 由 `install.sh` 自动管理 —— 空值设为
   `https://${EXTERNAL_IP}`（console 不在 443 上时是
   `https://${EXTERNAL_IP}:<端口>`：浏览器的 Origin 头只在非默认端口
   时才带端口）；非空但缺这个 URL 就追加。通常不需要手动改。

**首次登录** —— 安装成功后，`install.sh` 末尾 banner 会打印 console
URL 和初始登录凭据：

- URL：`https://${EXTERNAL_IP}[:${CONSOLE_HTTPS_PORT:-443}]/`
- 用户名：`admin@platform.local`
- 密码：`${ADMIN_BOOTSTRAP_PASSWORD}` —— 首次运行时若 `.env` 没设
  就自动生成。查看当前值：`grep ^ADMIN_BOOTSTRAP_PASSWORD .env`。
- 自签名证书 → 浏览器首次访问会告警，点 *高级 → 继续访问* 即可。
  要永久消除，把 `SSL_CERT_PATH` / `SSL_KEY_PATH` 换成自己的证书
  （比如 Let's Encrypt），重跑 `./install.sh up`。

**应用改动**：

```bash
./install.sh up                                # 两种模式都能用 —— 重新跑 up -d
# 或者（源码树，等价）：
docker compose -p agent-platform up -d
```

只改 `ALLOWED_ORIGINS` 的话，重启后端就够了：

```bash
docker compose -p agent-platform restart backend
```

---

## 4. 健康检查

`verify.sh` 会跑 9 个命名容器 + 8 个 HTTP 探针 + 1 个 prometheus 抓取状态
断言 + 1 个数据库认证探针。每个都应当静默成功（exit 0、无输出）。下面的命令
是 `verify.sh` 跑过的同一组检查。

```bash
# 容器层面（不走网络）
docker compose -p agent-platform ps   # 9 个都应 running / healthy：
                                       # litellm, postgres, redis,
                                       # litellm-prometheus,
                                       # agent-platform-backend,
                                       # agent-platform-console, grafana,
                                       # otel-collector, marketplace-api

# HTTP 探针
curl -fsS http://localhost:4000/health/liveliness                    # litellm
# prom + console + grafana + marketplace 绑在 EXTERNAL_IP 侧 —— 用这个 IP，
# 别用回环：
PROM_HOST="${EXTERNAL_IP:-127.0.0.1}"
curl -fsS "http://${PROM_HOST}:9090/-/ready"                          # prometheus
# prom 必须真正在抓 litellm（Bearer 凭据来自渲染的 prometheus.yml）。
# 应有 ≥2 个 active up-target（litellm + self）。
curl -fsS "http://${PROM_HOST}:9090/api/v1/targets?state=active" \
  | grep '"health":"up"'
curl -fsS "http://localhost:${BACKEND_PORT:-8080}/healthz"             # backend
# readiness —— 真查数据库和 redis（/healthz 只看进程存活：连不上依赖也照样
# 返 200）
curl -fsS "http://localhost:${BACKEND_PORT:-8080}/healthz/ready"
# postgres 认证 —— 连容器自己的地址，**不要**用 127.0.0.1：pg_hba 对回环是
# `trust`，只有走网络路径才会真正校验密码。密码在容器内部展开，不进宿主的
# 进程列表。
PG_IP="$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' postgres \
  | awk '{print $1}')"
docker exec postgres sh -c \
  'PGPASSWORD="$POSTGRES_PASSWORD" psql -h "$1" -U "$POSTGRES_USER" -d "$POSTGRES_DB" -Atc "select 1"' \
  sh "${PG_IP}"
# console SPA —— HTTPS + 自签证书 → 加 -k。端口是**主机**端口
# （CONSOLE_HTTPS_PORT），容器内固定 443。
curl -fsSk "https://${PROM_HOST}:${CONSOLE_HTTPS_PORT:-443}/"
# 容器内 reach 一次（捕获 Mac/OrbStack 上宿主机 EXTERNAL_IP 偶发不能
# 到达、但容器其实正常的场景）。用容器内端口 443；证书是自签的，
# 所以 curl -k -L（busybox wget 没有 insecure 选项）。
docker exec grafana curl -ksS -L -o /dev/null -w '%{http_code}' \
  "https://console:443/"
curl -fsS "http://${PROM_HOST}:3000/api/health"                       # grafana
# marketplace-api —— /api/v1/health 是唯一免认证的端点。自签证书
# （复用 console 那套）→ 加 -k。
curl -fsSk "https://${PROM_HOST}:${MARKETPLACE_PORT:-8443}/api/v1/health"

# 端到端 GraphQL（浏览器 → console → 后端）—— console 起来之后再做：
curl -fsS -X POST "http://localhost:${BACKEND_PORT:-8080}/query" \
  -H 'Content-Type: application/json' \
  -d '{"query":"{ __typename }"}'
# 应该返回 JSON: "data": {"__typename": "Query"}

# 一键 smoke test（install.sh 也会跑）
./verify.sh
```

### 4.1. Marketplace 健康检查

这里有两处独立的问题，表现不一样：

```bash
# 1) 服务本身起来了吗？
curl -fsSk "https://${EXTERNAL_IP}:${MARKETPLACE_PORT:-8443}/api/v1/health"
# 401 → 服务是起来的，但打到了需要认证的端点（health 是免认证的，
#       这里出 401 说明路径写错了）。

# 2) 后端跟它连上了吗？后端启动时会打一行日志：
docker compose -p agent-platform logs backend | grep -i marketplace
```
- `marketplace sync: enabled endpoint=... interval=5m0s dataDir=...` → 已接上。
- `marketplace sync: disabled (MARKETPLACE_API_BASE_URL unset)` → 后端没有上游，
  marketplace 相关功能整体关闭。查 `.env` 里的 `MARKETPLACE_API_BASE_URL`。
- `marketplace sync: disabled — invalid config: ...` → URL 格式不对。

容器还带了 compose healthcheck（marketplace-api 镜像里没有 curl/wget，
探针走 `openssl s_client`）：

```bash
docker compose -p agent-platform ps marketplace-api   # STATUS = healthy
```

**`MARKETPLACE_API_USERNAME` 不能为空。** backend 的 marketplace client
只在用户名非空时才带上 Basic Auth 认证头 —— 用户名为空就是**完全不发
Authorization 头**，marketplace-api 对所有 catalog / skills / schema 请求
一律回 401。compose 默认给 `marketplace`；如果你把它覆盖成了空字符串，
marketplace 相关功能会静默地什么都不做：

```bash
docker compose -p agent-platform exec backend env | grep MARKETPLACE_API_USERNAME
```

**技能包上传上限 50 MiB。** 三层限制从外到内：console 的 nginx
`client_max_body_size 64m` → backend 的 60 MiB 请求上限 → marketplace-api
的 50 MiB 文件上限。上传更大的包会拿到 marketplace-api 的
`bad_skill_zip` / `invalid_multipart`（400），**不是** nginx 的 413 — 说明
请求已经走完了整条链路，只是包本身太大。

**改了 `POSTGRES_PASSWORD` 之后连不上库？** postgres 只在**数据目录首次
初始化**时读取 `POSTGRES_PASSWORD`，之后改 `.env` 里的值不会生效 —— 卷里
存的还是旧密码，报错是 `P1000: Authentication failed`（或 litellm 起不来，
因为它 `depends_on: litellm: service_healthy`）。

**现在不用再重建卷了。** `install.sh` 把 `.env` 当成唯一事实来源，每次
安装都会把**活着的数据库**对齐到 `.env`（改密码、改用户名、改库名都
行），数据一行都不会丢：

```bash
# 改 .env 里的 POSTGRES_PASSWORD，然后
./install.sh up
# >>> postgres: password for role 'agentplatform_user' aligned with .env
```

原理：postgres 的 `pg_hba.conf` 里 `local` 和 `127.0.0.1` 都是 `trust`，
所以从容器内部走回环地址连库**不需要密码** —— 直接 `ALTER ROLE` 把密码
改成 `.env` 里的值即可。`install.sh` 用 TCP（`-h 127.0.0.1`）而不是 unix
socket 连，就是为了区分「初始化阶段的临时 server（只听 socket）」和
「真正起来的服务」。

改密码名（`POSTGRES_USER`）时，旧角色会保留，新角色由 `install.sh` 创建
（`SUPERUSER`）。

**`verify.sh` 会盯住这个漂移**：它用 `.env` 里的密码走**网络路径**（scram
那条规则，不是回环的 `trust`）真连一次库 ——

```
✓ postgres accepts the .env password over the network path
✗ postgres REJECTS the .env password (POSTGRES_PASSWORD does not match the volume)
```

第二种情况说明数据库的密码和 `.env` 对不上，跑一次 `./install.sh up` 即可
（或者手工执行下面这条，注意别用 `down -v`）：

```bash
docker compose -p agent-platform exec -T postgres \
  psql -h 127.0.0.1 -U agentplatform_user -d postgres \
  -c "ALTER USER agentplatform_user WITH PASSWORD '新密码'"
```

**`down -v` 会删掉整个数据卷**（所有业务数据），它不是换密码的手段，只在
确实要清库重来时才用。

再确认目录确实同步进了数据库（只有解压了
`agent-platform-marketplace-dist-<v>` 完整包时才非空，见下文）：

```bash
docker compose -p agent-platform exec postgres \
  psql -U agentplatform_user -d agentplatform -c \
  'select name, runtime_type, count(*) from agent_marketplace_templates group by 1,2;'
```

如果这里为空、而上面日志说 "enabled"，说明上游目录本身是空的 —— 用的是空种子
而不是真包。见
[flavor README 的 marketplace 一节](../docker-compose/standalone/README.md#22-marketplace-agent-packages--skills)。

如果 `marketplace-api` 容器在反复重启，通常是 `dist/` 缺失或不完整：进程在
读不到 `dist/index.json`、或 index 引用的某个 tarball 缺失 / sha256 不匹配时
会直接 exit(1)。看 `docker compose logs marketplace-api` 里的
`load index.json` / `validate dist/` 报错。

---

## 5. 更新配置

| 配置项 | 控制什么 | 重载方式 |
|---|---|---|
| `EXTERNAL_IP`, `BIND_IP` | console/grafana/prometheus 绑定的网卡 | `docker compose up -d`（重建容器，应用新端口绑定） |
| `CONSOLE_HTTPS_PORT`、`CONSOLE_HTTP_PORT` | 映射到 console :443（HTTPS）/ :80（明文跳转）的主机端口 | `docker compose up -d` |
| `BACKEND_PORT` | 映射到 backend :8080（回环）的主机端口 | `docker compose up -d` |
| `ALLOWED_ORIGINS` | backend CORS 白名单 | `docker compose restart backend` |
| `ADMIN_BOOTSTRAP_PASSWORD` | 管理员登录 | `docker compose restart backend` |
| `LITELLM_RECONCILE_*`、`POOL_SYNC_*`、`DB_MAX_*`、`SECRETS_AUDIT_ENABLED`、`SECRETS_ROTATION_INTERVAL_SECONDS` | 后端运行时调优 | `docker compose restart backend` |
| `LITELLM_MASTER_KEY`、`LITELLM_SALT_KEY` | litellm admin API | **重跑 `./install.sh up`** —— 它会用新 key 重新渲染 `prometheus.yml` 并通知 prometheus 重载（只 `docker compose restart litellm` 的话，prometheus 还在用旧 bearer 抓，litellm 那个 target 会 401 变 DOWN） |
| `POSTGRES_USER` / `POSTGRES_PASSWORD` / `POSTGRES_DB` | 数据库身份 | **不支持热更新** —— 重跑 `./install.sh up`，会把活着的库对齐到 `.env`（不丢数据） |
| `IMAGE_REGISTRY` | 把全栈镜像切换到私有仓库 | `docker compose pull && docker compose up -d` |
| `LITELLM_IMAGE` / `BACKEND_IMAGE` / `CONSOLE_IMAGE` / `POSTGRES_IMAGE` / `REDIS_IMAGE` / `PROMETHEUS_IMAGE` / `GRAFANA_IMAGE` | 各服务的镜像 tag | `docker compose pull && docker compose up -d` |

任何改动后，重新跑 `./verify.sh`。

---

## 6. 日志与排障

```bash
# 单个服务 tail
docker compose -p agent-platform logs -f --tail=100 backend
docker compose -p agent-platform logs -f --tail=100 litellm
docker compose -p agent-platform logs -f --tail=100 console

# 全部一起 tail
docker compose -p agent-platform logs -f --tail=50

# 进容器 shell
docker compose -p agent-platform exec backend sh
docker compose -p agent-platform exec postgres psql -U agentplatform_user agentplatform

# 查看 compose 状态
docker compose -p agent-platform ps -a
docker compose -p agent-platform top backend
```

常见故障与首选排查位置：

| 现象 | 第一手排查 |
|---|---|
| console `/query` 返 502 | `docker compose logs backend`（多半是迁移或 DB 连接问题） |
| 浏览器 console 报 CORS 错误 | `.env` 里 `ALLOWED_ORIGINS` 不含 `https://${EXTERNAL_IP}`（install.sh 自动管） |
| backend 起不来 | `docker compose logs backend`（多半是 `DATABASE_URL` 或 `SECRETS_ENCRYPTION_KEY` 问题） |
| console 报 HTTPS 证书警告 | 正常 —— 自签名证书。要消可以预置自己的证书到 `SSL_CERT_PATH` / `SSL_KEY_PATH`。 |
| litellm `/key/generate` 返 500 | `docker compose logs litellm`（DB schema 未迁移 —— 首次启动约需 10s） |
| prometheus 抓取返 502 | `docker compose logs litellm-prometheus`（`prometheus.yml` 语法错 —— 每次 install 由 `prometheus.yml.tmpl` 重新渲染） |

---

## 7. 停 / 卸载 对比

| 命令 | 容器 | 数据卷（pg_data, redis_data, litellm_prom_data, grafana_data） | compose 声明的镜像 | `.env`, `.secrets_encryption_key`, `certs/`, `manifests/prometheus.yml` | 兄弟目录 `agent-platform-images-*/` 镜像包 |
|---|---|---|---|---|---|
| `./install.sh down` | 删除 | 保留 | 保留 | 保留 | 保留 |
| `./install.sh status` | （不动，只看状态） | — | — | — | — |
| `./uninstall.sh` | 删除 | **清空**（compose `down -v`） | 保留 | 保留 | 保留 |
| `./uninstall.sh --purge` | 删除 | 清空 | **删除**（`--rmi all`） | **删除** | **保留** |
| `./uninstall.sh --purge -y` | 同 `--purge`，跳过确认提示 | | | | |

注意事项：

- 数据卷在 docker 的命名卷存储里，不在你的 install-root 目录中。
  `./uninstall.sh` 会加 `--volumes` 走 `docker compose down`，所以会清掉。
  如果你把 `pg_data` 改成了宿主机 bind mount，得手动 `rm -rf`——`--purge`
  不会动宿主 bind mount。
- **`--purge` 会删除 `.secrets_encryption_key`**。这是有意且有破坏性的：
  丢了它会让 `platform_secrets` 里所有加密凭证变成无法解密的死数据。
  如果还需要恢复任何加密凭证，**执行 `--purge` 之前务必先备份**。
- `agent-platform-images-*/` 和 `agent-platform-marketplace-dist-*/` 目录在
  install-root 的兄弟位置（不是 install-root 下），是运维从离线镜像包 /
  agent 包 tarball 解出来的。
  **`--purge` 不会删它们**——它们是运维的部署资产，不是运行时状态。
  保留它们能让下一次 `./install.sh up` 直接复用，不用重新下载/解包。
  想手动删的话：`rm -rf <flavor-root>/../agent-platform-images-*`、
  `rm -rf <flavor-root>/../agent-platform-marketplace-dist-*`。
- `certs/` 下的 TLS 证书和 `manifests/tls.crt` / `manifests/tls.key`
  （install.sh 把它们 stage 到 manifests/，让 compose 的相对路径
  bind-mount 能解析）都会被 `--purge` 一起删掉。

---

## 8. 重装 / 升级

保留数据，升级到新版本：

1. `./install.sh down`（停容器，**保留数据卷和配置文件**）。
2. 用新 tarball 替换 install-root 目录。
3. **从备份恢复 `.env` 和 `.secrets_encryption_key`**，否则让 `install.sh`
   生成新的（这会让所有加密凭证失效，因为新 `SECRETS_ENCRYPTION_KEY` 跟
   DB 里旧的对不上）。
4. `cd <new-install-root> && ./install.sh`。

只升级镜像（不改 compose）：

```bash
docker compose -p agent-platform pull
docker compose -p agent-platform up -d
```

---

## 9. 部署完成后的文件系统布局

```
<deploy-root>/                              # tar 包解压出来的目录
├── agent-platform-images-<v>-<arch>/     # 离线镜像包（同级；可选；发布包不含，需自建）
├── agent-platform-marketplace-dist-<v>/   # agent 包完整包（同级；可选）
│   └── dist/                              #   index.json + *.tar.gz + *.sha256
└── agent-platform-dc-standalone-<v>/      # ← install-root
    ├── .env                              # install.sh 创建（或先 `cp .env.example .env`）
    ├── .secrets_encryption_key           # install.sh 创建（SECRETS_ENCRYPTION_KEY 的镜像备份）
    ├── certs/tls.crt + tls.key           # SSL_CERT_PATH/SSL_KEY_PATH 没设时由 install.sh 创建
    ├── install.sh, verify.sh, uninstall.sh
    ├── README.md, dc-standalone-operations.md
    ├── manifest.yaml
    ├── prometheus.yml.tmpl               # 渲染前的源模板
    ├── prometheus.yml                    # 渲染后产物；gitignored；mode 600
    ├── config/
    │   └── litellm-config.yaml
    ├── manifests/
    │   ├── docker-compose.yml
    │   ├── init-db.sh
    │   └── marketplace/                  # marketplace-api（agent 包 + 技能）
    │       ├── config.yaml               # marketplace-api 配置（只读挂载）
    │       ├── seed/                     # 空 catalog 兜底
    │       │   └── index.json            #   agents: [] —— 服务靠它正常起来
    │       ├── dist/                     # agent 包源（容器内只读）
    │       │   ├── index.json            #   install.sh 从完整包或种子落位
    │       │   └── *.tar.gz + *.sha256   #   agent 包（只有装了完整包才有）
    │       ├── skills/                   # 技能 zip 存储（容器内可写）
    │       │   └── .gitkeep              #   console「技能管理」上传的落点
    │       └── backend-data/             # 后端的 logo 缓存（bind-mount）
    │           └── logos/                #   每个模板的 logo，挂在 /static/marketplace-logos/
    └── scripts/…

# Docker 状态（不在 <install-root> 里）：
docker volume ls | grep agent-platform
  agent-platform_pg_data
  agent-platform_redis_data
  agent-platform_litellm_prom_data
  agent-platform_grafana_data
```
