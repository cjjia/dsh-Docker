# 更新记录

## 未发布

### 新增

- **镜像版本与 dsh 版本同步**：构建时从 npm 解析 `@deepseek-ai/dsh`
  的 `next` 通道当前版本，按确切版本安装，并以该版本号作为镜像标签
  （如 `ghcr.io/cjjia/dsh-docker:0.3.0-rc.1`，不带 `v` 前缀）和
  OCI version label。每天自动检查上游版本，dsh 有新版才构建发布，
  没有新版就跳过。
  原来按 git tag 生成的 `vX.Y.Z` 镜像标签不再生成。

### 破坏性变更

- **端口布局调整**：桥接（Caddy）端口从 `3080` 改为 `8030`，
  dsh 自身回到它的默认端口 `3080`（loopback）。容器内只有这两个
  端口：宿主机反代到 `8030`，`3080` 不对外暴露。dsh 远程连接
  地址里显示的端口就是 `DSH_PORT` 本身，没有额外的远程端口。
  升级时要同步改 `docker-compose.yml` 里的 `BRIDGE_PORT` /
  `DSH_PORT` / `ports`，以及宿主机反代的目标端口（改为 `8030`）；
  只换镜像不改 compose 会继续用旧布局运行。

## v1.1.0 — 2026-11-30

围绕"升级镜像后数据看起来丢了"这件事做加固。镜像运行方式、端口、
挂载结构都没变，v1.0 的部署可以原地升级。

### 新增

- **启动持久化自检**（`entrypoint.sh`）。启动 dsh 之前检查 `/root`、
  `$DSH_HOME`、`/workspace` 是否为挂载点，并打印数据概览
  （会话数、附件数、凭证有无），让"数据在不在"一眼可见：

  ```
  dsh: 持久化自检：/root 与 /root/.dsh 都是挂载点，数据可持久化
  dsh: 数据概览：会话文件 6 个，附件 4 个，凭证 有
  ```

  四种情况分别对待：
  - 都挂了 → 正常；
  - 只挂 `/root` → 提示会话落在 `/root` 之内（`./home/.dsh`）；
  - 只挂 `.dsh` → 警告 `/root` 下其它目录会随重建丢失；
  - 一个卷都没挂 → **拒绝启动**，退出码 78。

  另外，home 里既没有 `sessions` 也没有凭证时，提示"这是一个全新的 home"，
  让人有机会在写坏数据之前停下来核对卷路径。这一点很关键：容器只能看见
  挂进来的目录，看不见宿主上是不是还有一份旧数据躺在改名前的路径里。

- **`backup.sh`**：升级前快照 `data` / `home` / `workspace`，写临时文件后
  原子改名，校验归档条目数，默认保留最近 5 份，结束时打印回滚命令。

- **镜像版本标识**：`Dockerfile` 接受 `BUILD_VERSION` / `BUILD_DATE` /
  `VCS_REF` 构建参数，写入 OCI label 和 `/etc/dsh-build-info`。
  升级后可以一眼确认容器里跑的到底是哪一版：
  `docker exec dsh cat /etc/dsh-build-info`。

- **CI 持久化回归测试**：写入数据 → 删容器 → 同卷重建 → 逐项断言
  `sessions` / 工作目录 / SSH 密钥 / workspace 都还在。

- `DSH_DIST_TAG` 构建参数，可指定 `next` / `latest` / 具体版本。

### 修复

- **纠正一处错误结论。** README 和 compose 注释此前写着"Docker 按声明顺序
  挂载、后挂的覆盖先挂的，所以 `/root` 必须排在 `/root/.dsh` 前面，否则
  dsh home 会被遮住"。实测（`/proc/self/mountinfo`）不成立：Docker 会先挂
  父目录再挂子目录，volumes 的书写顺序不影响结果，`/root/.dsh` 的父挂载 ID
  就是 `/root` 那个挂载。把挂载顺序写反，容器内读到的仍是 `data` 里的真实数据。

  这意味着此前"顺序写反导致数据全丢"的判断是误判 —— 更可能的原因是
  `./home` 指向了改名后的空目录，旧数据还在宿主原来的路径里。
  这个坑已写进 README 的排查步骤。

- README 里"自己构建"的 `docker run` 示例漏挂 `/root` 和 `/workspace`，
  照着敲会得到一个不持久化的容器。
- `entrypoint.sh` 在 `/workspace` 不存在时直接退出，改为先 `mkdir -p`；
  镜像里 `/workspace` 被空卷覆盖时不再启动失败。
- 镜像此前没有任何版本信息，升级出问题无法回溯是哪个 commit 构建的。

## v1.0.0 — 2026-11-24

- 单容器镜像：`node:24-trixie` + Caddy，自动抓 launch token 做 302 跳转。
- 挂载方案改为整体挂载 `/root`，并把 `home` 与 `data` 改为平级，
  避免 `data/home` 嵌套。
