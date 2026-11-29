# dsh-Docker

把 [DeepSeek Harness](https://github.com/deepseek-ai)（`dsh`）打包成单个 Docker 镜像，
**自动处理 launch token**，让你用域名直接访问、完全不用管 token。

域名和 HTTPS 证书都在容器外由你自己已有的 Caddy / nginx 负责 —— 容器只暴露一个
普通 HTTP 端口，把它反代过去就行。

```
浏览器
  │  https://dsh.example.com
  ▼
宿主机 Caddy / nginx          ← 绑定域名、申请证书、终止 TLS（你来配）
  │  http://127.0.0.1:3080
  ▼
dsh-Docker 容器
  ├── Caddy   :3080           ← 自动 token 跳转（无感登录）
  └── dsh     :3081 (loopback)
```

## 为什么需要它

`dsh web` 每次启动都会生成一个一次性的 launch token，并要求用
`http://host:port/?token=...` 访问才能拿到登录 cookie。这在本地用没什么问题，
但一旦挂到域名后面就很别扭：token 每次重启都变，你还得去容器日志里翻。

这个镜像把这一步自动化了：

1. 启动 `dsh`，从它的启动日志里读出当次的 launch token
2. 生成一段 Caddy 配置，监听 `3080`
3. 访问者打开 `https://你的域名/` 时，容器发现请求没有 token，就 `302` 跳到
   `https://你的域名/?token=<当次token>`
4. `dsh` 校验通过，下发 30 天有效的登录 cookie，再 `303` 回到干净的 `/`
5. 之后浏览器只带 cookie，**再也不会看到 token**

整个过程对访问者是透明的：输入域名，回车，直接进应用。

## 快速开始

### 1. 用预构建镜像

```bash
mkdir dsh && cd dsh
curl -fsSLO https://raw.githubusercontent.com/cjjia/dsh-Docker/main/docker-compose.yml
docker compose up -d
```

容器起来后，本机 `http://127.0.0.1:3080/` 就应该会跳转并进入应用。

### 2. 或者自己构建

```bash
git clone https://github.com/cjjia/dsh-Docker.git
cd dsh-Docker
docker build -t dsh-docker .
docker run -d --name dsh -p 3080:3080 \
  -v "$PWD/home:/root" \
  -v "$PWD/data:/root/.dsh" \
  -v "$PWD/workspace:/workspace" \
  dsh-docker
```

> 三条 `-v` 都要带上，而且 `home` 必须排在 `data` 前面 —— 原因见
> [为什么整体挂载 /root](#为什么整体挂载-root)。少挂一条，重建容器就会丢东西。

## 在宿主机上绑定域名

容器不碰 TLS，你只需要把域名反代到容器的 `3080` 端口。

### Caddy（推荐，自动申请证书）

```caddyfile
dsh.example.com {
    reverse_proxy 127.0.0.1:3080
}
```

就这两行。Caddy 会自动申请 Let's Encrypt 证书、自动续期、自动把 HTTP 跳到 HTTPS。

> **不要**手动写 `header_up Host {host}`。Caddy 的 `{host}` 会丢掉非标准端口，
> 而默认的 `reverse_proxy` 已经会透传原始 `Host`（含端口），不需要额外配置。

### nginx

```nginx
server {
    listen 443 ssl http2;
    server_name dsh.example.com;

    ssl_certificate     /etc/letsencrypt/live/dsh.example.com/fullchain.pem;
    ssl_certificate_key /etc/letsencrypt/live/dsh.example.com/privkey.pem;

    location / {
        proxy_pass http://127.0.0.1:3080;
        proxy_http_version 1.1;

        # 用 $http_host 而不是 $host —— $host 会丢掉非标准端口。
        proxy_set_header Host $http_host;
        proxy_set_header X-Forwarded-Proto $scheme;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;

        # dsh 的终端/实时输出需要 WebSocket。
        proxy_set_header Upgrade $http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_read_timeout 3600s;
    }
}
```

### 用别的端口

容器默认用 `3080`。想换端口，直接改 `docker-compose.yml` 里的 `BRIDGE_PORT`
（以及 `ports` 那一行），然后重建容器：

```yaml
    environment:
      BRIDGE_PORT: 8080
    ports:
      - "8080:8080"
```

```bash
docker compose up -d
```

## 配置

所有变量都直接写在 `docker-compose.yml` 的 `environment` 里，**不需要 `.env` 文件**。
要改哪一项就直接改文件，然后 `docker compose up -d`。

| 变量 | 当前值 | 说明 |
|---|---|---|
| `BRIDGE_PORT` | `3080` | 对外暴露的端口，宿主机反代到这里 |
| `BRIDGE_BIND` | `0.0.0.0` | 容器内监听地址 |
| `DSH_PORT` | `3081` | dsh 自身端口，只在容器内 loopback 监听 |
| `TZ` | `Asia/Shanghai` | 容器时区 |
| `DSH_HOME` | `/root/.dsh` | dsh 的配置与会话目录 |
| `DSH_ALLOW_UNPERSISTED` | `0` | 持久化自检不通过时是否仍然启动（仅临时试跑用） |

数据持久化在以下目录：

| 宿主目录 | 容器内 | 说明 |
|---|---|---|
| `./home` | `/root` | 整个 home：任意工作目录、SSH 密钥等 |
| `./data` | `/root/.dsh` | dsh home：会话、凭证、profile、插件 |
| `./workspace` | `/workspace` | dsh 的工作目录 |

### 为什么整体挂载 `/root`

容器只把少数路径挂到持久卷上，其余都在**容器可写层**——`docker compose up -d`
（升级）重建容器时会全部丢弃。

如果只给某个具体目录单独加挂载（例如 `./data/foo:/root/foo`），那么：

- 换个工作目录就得再加一行
- 同时用多个目录就要加很多行
- 一旦忘记加，那个目录里的东西重建后就没了

所以这里直接**整体挂载 `/root`**：你在容器内 `/root` 下创建的任何目录都会落到
宿主 `./home/`，重建容器后原样保留，不需要为每个目录单独配置。

> **顺序很重要。** Docker 按声明顺序挂载，后挂的覆盖先挂的。`./home:/root`
> 必须排在 `./data:/root/.dsh` **之前**，否则 dsh home 会被 `/root` 遮住、
> 读出来是空的。

### 初始化 `./home`

`/root` 被挂载后，镜像里自带的 `.bashrc` / `.profile` 会被遮蔽（不影响 dsh 启动，
但如果你想要它们，可以初始化一次）：

```bash
mkdir -p home
docker run --rm -v "$PWD/home:/out" --entrypoint sh \
  ghcr.io/cjjia/dsh-docker:latest -c "cp -a /root/. /out/"
rm -rf home/.dsh   # 真实 dsh home 由 ./data 单独挂载
```

不初始化也能正常跑——`./home` 为空时，容器照样启动，
只是没有那两三个 shell 配置文件。

## 升级与数据安全

升级镜像本身只需要两步，但**先备份**是个好习惯：

```bash
./backup.sh                 # 打包 data / home / workspace 到 ./backups/
docker compose pull
docker compose up -d
```

`backup.sh` 会校验归档、只保留最近 5 份（`DSH_BACKUP_KEEP` 可调），并在结束时
打印回滚命令。想定时备份就挂个 cron：

```cron
0 4 * * * cd /path/to/dsh && ./backup.sh >/dev/null 2>&1
```

### 启动时的自检

容器每次启动都会先检查挂载状态，再启动 dsh，日志大概长这样：

```
dsh: 持久化自检：/root 与 /root/.dsh 都是挂载点，数据可持久化
dsh: 数据概览：会话文件 42 个，附件 7 个，凭证 有
```

正常情况就这两行。出问题时它会明确告诉你属于哪一种：

| 情形 | 日志特征 | 后果 |
|---|---|---|
| 只挂了 `.dsh`，没挂 `/root` | `/root 不是挂载点` | 工作目录、SSH 密钥重建即丢 |
| 挂载顺序写反 | `已被 /root 的整体挂载遮蔽` | 界面空白，**旧数据还在磁盘上** |
| 完全没挂卷 | `都不是挂载点` | 重建容器全部消失 |

后两种默认会 **中止启动**（退出码 78），避免 dsh 在空 home 里初始化新会话、
写新凭证把问题搅得更乱。真要跑一次性实例，设 `DSH_ALLOW_UNPERSISTED=1` 放行。

> 挂载顺序写反是最坑的一种：容器不报错、dsh 正常起、页面能打开，只是"数据没了"。
> 这时**不要**急着重建或删目录 —— 先 `docker compose down`，把 `volumes` 里
> `./home:/root` 调回 `./data:/root/.dsh` 前面，再 `up -d`，数据原样回来。
> 宿主 `./data` 目录里的东西从头到尾没被动过。

## 镜像

预构建镜像发布在 GitHub Container Registry：

```
ghcr.io/cjjia/dsh-docker:latest
```

除了 `latest`，每次发布还有 `vX.Y.Z` 版本标签、`sha-<commit>` 和日期标签。
生产环境建议钉版本、不用 `latest`，这样升级是有意识的操作，而且随时能退回上一版：

```yaml
    image: ghcr.io/cjjia/dsh-docker:v1.1.0
```

镜像里带了构建信息，升级出问题时先对一下号：

```bash
docker inspect --format '{{index .Config.Labels "org.opencontainers.image.version"}}' \
  ghcr.io/cjjia/dsh-docker:v1.1.0
docker exec dsh cat /etc/dsh-build-info
```

每周一 02:00 UTC 会自动从零重建一次（不带缓存），这样 `dsh`、Caddy 和基础镜像
都能跟上最新版本。每次构建也会打上 `sha-` 前缀的标签和日期标签。

CI 里包含端到端冒烟测试：拉取镜像、启动容器、验证 `302 → 303 + cookie → 200`
整条链路；另有一个持久化回归测试，写入数据后重建容器，确认 `data` / `home` /
`workspace` 三处内容都还在。任何一环不对构建就会失败。

## 安全说明

- **不要把 `3080` 直接暴露到公网。** 建议在 compose 里把端口映射改成
  `127.0.0.1:3080:3080`，只让本机的反向代理访问。
- **launch token 会出现在两个地方**：容器内的 Caddyfile，以及 `docker logs`
  （entrypoint 需要从 dsh 日志里读它）。它不会长期有效 —— 每次容器重启都会重新生成，
  且浏览器拿到 cookie 后就不再发送。如果在意，可以关掉反向代理 access log 里的
  query 记录，并限制谁能读 `docker logs`。
- **容器内会把转发给 dsh 的 `Host` 改写成 `127.0.0.1`**，并删除 `Origin` /
  `Referer` 头。这是为了通过 dsh 的 `/api` 浏览器信任校验 —— 副作用是你换任何域名
  都不用改容器配置。
- 本仓库不含任何密钥。运行时数据（`data/`、`workspace/`）已被 `.gitignore` 忽略。

## 工作方式（实现细节）

想了解为什么这么写，可以看这几个文件：

- `entrypoint.sh` — 启动 dsh、等它就绪、抓 launch token、渲染 Caddyfile、
  启动桥接、监护两个进程
- `Caddyfile.tpl` — token 桥接模板，50 行
- `Dockerfile` — `node:24-trixie` + Caddy 二进制，没有多余依赖

几个踩过的坑，都写在注释里了：

1. **跳转必须是绝对 URL。** 在 `handle_response` 里用相对路径（`/?token=...`），
   Caddy 会返回一个空的 `200` 而不是 `302`。
2. **`0.0.0.0:3080` 不能直接当监听地址。** Caddy 会把它当成 Host 匹配器，
   外部域名就匹配不上了。要用 `:3080` 加 `bind 0.0.0.0`。
3. **`{http.request.host}` 会丢掉非标准端口。** 用 `{http.request.hostport}`。
4. **`dsh --host` 只接受具体 IP**，不接受 `0.0.0.0` 这类通配地址。

## 许可

[MIT](LICENSE)
