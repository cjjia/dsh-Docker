# 更新记录

## v1.1.0 — 2026-11-30

围绕"升级镜像后数据看起来丢了"这件事做加固。镜像运行方式、端口、
挂载结构都没变，v1.0 的部署可以原地升级。

### 新增

- **启动持久化自检**（`entrypoint.sh`）。启动 dsh 之前先检查 `/root`、
  `$DSH_HOME`、`/workspace` 是否为挂载点，并在日志里打印数据概览
  （会话数、附件数、凭证有无）。区分四种情况：
  - 都挂了 → 正常；
  - 只挂 `.dsh` → 警告"`/root` 下其它目录会随可重建丢失"；
  - 挂载顺序写反、`.dsh` 被 `/root` 遮蔽 → **拒绝启动**，退出码 78；
  - 完全没挂卷 → 拒绝启动。

  退出码 78（`EX_CONFIG`）而不是静默启动，是为了避免 dsh 在空 home 里
  初始化新会话、写新凭证，把一次"看起来丢了"变成真的难恢复。
  临时实例可用 `DSH_ALLOW_UNPERSISTED=1` 放行。

- **`backup.sh`**：升级前快照 `data` / `home` / `workspace`，写临时文件后
 原子改名，校验归档条目数，默认保留最近 5 份，结束时打印回滚命令。

- **镜像版本标识**：`Dockerfile` 接受 `BUILD_VERSION` / `BUILD_DATE` /
  `VCS_REF` 构建参数，写入 OCI label 和 `/etc/dsh-build-info`。
  升级后可以一眼确认容器里跑的到底是哪一版：
  `docker exec dsh cat /etc/dsh-build-info`。

- **CI 持久化回归测试**：写数据 → 删容器 → 同卷重建 → 逐项断言
  `sessions` / 工作目录 / SSH 密钥 / workspace 都还在；再故意把挂载顺序
  写反，确认容器以 78 退出并打出遮蔽警告。

- `DSH_DIST_TAG` 构建参数，可指定 `next` / `latest` / 具体版本。

### 修复

- README 里"自己构建"的 `docker run` 示例漏挂 `/root` 和 `/workspace`，
  照着敲会得到一个不持久化的容器 —— 正是上次丢数据的形态。
- `entrypoint.sh` 在 `/workspace` 不存在时直接退出，改为先 `mkdir -p`；
  镜像里 `/workspace` 被空卷覆盖时不再启动失败。
- 镜像此前没有任何版本信息，升级出问题无法回溯是哪个 commit 构建的。

## v1.0.0 — 2026-11-24

- 单容器镜像：`node:24-trixie` + Caddy，自动抓 launch token 做 302 跳转。
- 挂载方案改为整体挂载 `/root`，并把 `home` 与 `data` 改为平级，
  避免 `data/home` 嵌套。
