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
  │  http://127.0.0.1:8030
  ▼
dsh-Docker 容器
  ├── Caddy   :8030           ← 自动 token 跳转（无感登录）
  └── dsh     :3080 (loopback)
```

## 为什么需要它

`dsh web` 每次启动都会生成一个一次性的 launch token，并要求用
`http://host:port/?token=...` 访问才能拿到登录 cookie。这在本地用没什么问题，
但一旦挂到域名后面就很别扭：token 每次重启都变，你还得去容器日志里翻。

这个镜像把这一步自动化了：

1. 启动 `dsh`，从它的启动日志里读出当次的 launch token
2. 生成一段 Caddy 配置，监听 `8030`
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

容器起来后，本机 `http://127.0.0.1:8030/` 就应该会跳转并进入应用。

### 2. 或者自己构建

```bash
git clone https://github.com/cjjia/dsh-Docker.git
cd dsh-Docker
docker build -t dsh-docker .
docker run -d --name dsh -p 8030:8030 \
  -v "$PWD/home:/root" \
  -v "$PWD/data:/root/.dsh" \
  -v "$PWD/workspace:/workspace" \
  dsh-docker
```

> **三条 `-v` 都要带上。** 少挂一条，重建容器就会丢东西 —— 原因见
> [为什么整体挂载 /root](#为什么整体挂载-root)。

> **关于挂载顺序：** 常见说法是"Docker 按声明顺序挂载、后挂的覆盖先挂的，所以
> `/root` 必须排在 `/root/.dsh` 前面，否则 dsh home 被遮住"——**实测不成立**。
> Docker 会先挂父目录再挂子目录，volumes 里的书写顺序不影响结果。验证方法：
> 进容器看 `/proc/self/mountinfo`，`/root/.dsh` 那行的父挂载 ID 就是 `/root`
> 的挂载 ID，说明它是挂在 `/root` **里面**的，没有被遮住。这里仍然建议把
> `home` 写在前面，纯粹是为了让读的人一眼看出层级。

## 在宿主机上绑定域名

容器不碰 TLS，你只需要把域名反代到容器的 `8030` 端口。

### Caddy（推荐，自动申请证书）

```caddyfile
dsh.example.com {
    reverse_proxy 127.0.0.1:8030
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
        proxy_pass http://127.0.0.1:8030;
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

容器默认用 `8030`。想换端口，直接改 `docker-compose.yml` 里的 `BRIDGE_PORT`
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
| `BRIDGE_PORT` | `8030` | 对外暴露的端口，宿主机反代到这里 |
| `BRIDGE_BIND` | `0.0.0.0` | 容器内监听地址 |
| `DSH_PORT` | `3080` | dsh 自身端口（dsh 的默认端口），只在容器内 loopback 监听 |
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

> **顺序不影响挂载结果，别在这上面浪费时间。** Docker 会先挂父目录 `/root`，
> 再挂子目录 `/root/.dsh`，跟 `volumes` 里谁写在前面无关。曾经的"顺序写反导致
> home 被遮蔽"是误判——真正的现场是 `./home` 指向了一个空目录（改了目录名），
> 容器当然读不到东西，而旧数据好端端躺在宿主原来的目录里。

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

> **从旧版端口布局升级注意：** 本镜像的桥接端口已从 `3080` 改为 `8030`，
> dsh 自身回到它的默认端口 `3080`。旧 `docker-compose.yml` 里写死的
> `BRIDGE_PORT` / `DSH_PORT` 和端口映射要同步改成新值，宿主机反代
> 目标也要改到 `8030`；只换镜像不改 compose 会继续用旧布局运行。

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
| 一个卷都没挂 | `都不是挂载点` | 重建容器全部消失，**会拒绝启动** |
| 只挂了 `.dsh`，没挂 `/root` | `/root 不是挂载点` | 工作目录、SSH 密钥重建即丢 |
| 只挂了 `/root`，没单独挂 `.dsh` | `未单独挂载` | 会话落在 `./home/.dsh`，换 compose 后容易"找不到" |
| 卷指向了别的目录 | `这是一个全新的 home` | 界面空白，旧数据在宿主旧目录里 |

只有"一个卷都没挂"会 **中止启动**（退出码 78）——那种情况必然丢数据，没法装看不见。
其余只告警不拦。真要跑一次性实例，设 `DSH_ALLOW_UNPERSISTED=1` 放行。

> **看到「这是一个全新的 home」时先别操作。** 停掉容器，去宿主 `ls -la ./data ./home`
> 看看里面有没有东西。如果这边是空的、而隔壁某个目录（改名前的路径）有内容，
> 那就是卷指错了地方：把 `volumes` 改回来再 `up -d`，旧数据一直好端端待在那儿。
> 这是唯一无法在容器内自动判断的情况 —— 容器只能看见挂进来的那个目录，
> 看不见宿主上还有什么。

## 镜像

预构建镜像发布在 GitHub Container Registry：

```
ghcr.io/cjjia/dsh-docker:latest
```

**镜像版本与 dsh 版本同步**：镜像里装的是哪个版本的 dsh，镜像标签就是
哪个版本（例如 dsh 0.3.0-rc.1 对应 `ghcr.io/cjjia/dsh-docker:0.3.0-rc.1`，
不带 `v` 前缀）。构建时先从 npm 解析 `next` 通道的当前版本，再按这个
确切版本安装和打标签，所以标签和镜像内容不会对不上。每天自动检查
上游版本，dsh 发了新版才构建发布，`latest` 和新的版本标签一起更新；
没有新版就跳过，不会重复构建同一个版本。

除了 `latest` 和 dsh 版本标签，每次发布还有 `sha-<commit>` 和日期标签。
生产环境建议钉 dsh 版本、不用 `latest`，这样升级是有意识的操作，
而且随时能退回上一版：

```yaml
    image: ghcr.io/cjjia/dsh-docker:0.3.0-rc.1
```

镜像里带了构建信息，升级出问题时先对一下号：

```bash
docker inspect --format '{{index .Config.Labels "org.opencontainers.image.version"}}' \
  ghcr.io/cjjia/dsh-docker:0.3.0-rc.1
docker exec dsh cat /etc/dsh-build-info
```

每天 02:00 UTC（北京时间 10:00）会自动检查一次上游 dsh 版本：有新版
就从零重建（不带缓存）并发布，没有新版就跳过。每次构建也会打上
`sha-` 前缀的标签和日期标签。

CI 里包含端到端冒烟测试：拉取镜像、启动容器、验证 `302 → 303 + cookie → 200`
整条链路；另有一个持久化回归测试，写入数据后重建容器，确认 `data` / `home` /
`workspace` 三处内容都还在。任何一环不对构建就会失败。

## 安全说明

- **不要把 `8030` 直接暴露到公网。** 建议在 compose 里把端口映射改成
  `127.0.0.1:8030:8030`，只让本机的反向代理访问。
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
2. **`0.0.0.0:8030` 不能直接当监听地址。** Caddy 会把它当成 Host 匹配器，
   外部域名就匹配不上了。要用 `:8030` 加 `bind 0.0.0.0`。
3. **`{http.request.host}` 会丢掉非标准端口。** 用 `{http.request.hostport}`。
4. **`dsh --host` 只接受具体 IP**，不接受 `0.0.0.0` 这类通配地址。

## 许可

[MIT](LICENSE)
