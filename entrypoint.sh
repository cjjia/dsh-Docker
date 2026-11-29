#!/bin/bash
# dsh entrypoint：在一个容器里跑 dsh web + Caddy token 桥接。
#
#   dsh（loopback :3081，需要 launch token）
#     <- Caddy（:3080，自动跳转，把无 token 的访问带到 token 链接）
#       <- 宿主机 Caddy / nginx（绑定域名 + 终止 TLS）
#
# 容器不处理域名和证书：在宿主机上把域名反代到本容器的 3080 端口即可，
# 用户全程感知不到 token。
#
# 反代时请保留 Host 头（Caddy 默认行为）并传 X-Forwarded-Proto，跳转就会
# 用正确的 scheme + 域名。容器内会把 Host 改写为 127.0.0.1 再转发给 dsh，
# 因此不需要在容器里配置任何域名。
set -u

DSH_PORT="${DSH_PORT:-3081}"
BRIDGE_PORT="${BRIDGE_PORT:-3080}"
BRIDGE_BIND="${BRIDGE_BIND:-0.0.0.0}"
DSH_HOME="${DSH_HOME:-/root/.dsh}"
# 检测到 home 未持久化时默认拒绝启动（见下文"持久化自检"）。
# 确实需要用一次性 home 跑临时实例时，设成 1 放行。
DSH_ALLOW_UNPERSISTED="${DSH_ALLOW_UNPERSISTED:-0}"

log()  { echo "dsh: $*"; }
warn() { echo "dsh: [警告] $*"; }

# 判断路径是否为挂载点。直接读 /proc/self/mountinfo，不依赖 util-linux，
# 因为在精简镜像里 mountpoint 命令不保证存在。挂载点是第 5 字段。
is_mountpoint() {
  awk -v p="$1" '$5 == p { found = 1 } END { exit !found }' /proc/self/mountinfo 2>/dev/null
}

# 统计 home 里的数据量，让"数据在不在"一眼可见。
describe_home() {
  local sessions credentials attachments
  sessions=$(find "$DSH_HOME/sessions" -type f 2>/dev/null | wc -l | tr -d ' ')
  attachments=$(find "$DSH_HOME/attachments" -type f 2>/dev/null | wc -l | tr -d ' ')
  if [ -f "$DSH_HOME/.credentials.yaml" ]; then credentials="有"; else credentials="无"; fi
  log "数据概览：会话文件 ${sessions} 个，附件 ${attachments} 个，凭证 ${credentials}"
}

# ---- 持久化自检 ------------------------------------------------------------
# 这是本镜像最容易出事故的地方，原因有两次真实案例：
#
#   1) 只挂了 /root/.dsh，/root 下别的东西（工作目录、SSH 密钥）留在可写层，
#      升级重建容器后全部消失；
#   2) compose 里把 ./home:/root 排到了 ./data:/root/.dsh 后面 ——
#      Docker 按声明顺序挂载、后挂覆盖先挂，结果是 /root 的整体挂载把
#      .dsh 又盖了回去，dsh 读到一个空 home，看起来"数据全丢"。
#
# 第 2 种最吓人：进程正常启动、不报任何错，只是首页空空如也。所以这里在
# 启动 dsh **之前** 检查挂载状态，有问题就大声说出来，绝不静默。
HOME_MOUNTED=0
DSH_HOME_MOUNTED=0
is_mountpoint /root && HOME_MOUNTED=1
is_mountpoint "$DSH_HOME" && DSH_HOME_MOUNTED=1

if [ "$HOME_MOUNTED" = "1" ] && [ "$DSH_HOME_MOUNTED" = "1" ]; then
  log "持久化自检：/root 与 $DSH_HOME 都是挂载点，数据可持久化"
elif [ "$DSH_HOME_MOUNTED" = "1" ]; then
  # 兼容老 compose：只挂了 .dsh，没整体挂 /root。
  warn "/root 不是挂载点，只有 $DSH_HOME 会持久化。"
  warn "容器内 /root 下的其它目录（工作目录、SSH 密钥）留在可写层，重建容器即丢失。"
  warn "建议按 README 改用 ./home:/root + ./data:/root/.dsh 的写法。"
elif [ "$HOME_MOUNTED" = "1" ]; then
  # 最危险的情形：/root 被整体挂载，但 .dsh 的挂载被它遮住了。
  warn "=============================================================="
  warn " $DSH_HOME 不是挂载点，已被 /root 的整体挂载遮蔽！"
  warn ""
  warn " 现在读到的 home 是 /root 挂载点下的普通目录，不是你挂载的"
  warn " dsh home —— 所以界面看起来是空的，但磁盘上的旧数据通常还在。"
  warn ""
  warn " 通常是 docker-compose.yml 里挂载顺序写反了。正确顺序："
  warn "     volumes:"
  warn "       - ./home:/root        # 必须在前"
  warn "       - ./data:/root/.dsh   # 必须在后（后挂的覆盖先挂的）"
  warn ""
  warn " 改完执行 docker compose up -d 重建容器即可，旧数据不会动。"
  warn "=============================================================="
  describe_home
  if [ "$DSH_ALLOW_UNPERSISTED" = "1" ]; then
    warn "DSH_ALLOW_UNPERSISTED=1，仍继续启动（本次写入很可能是临时的）。"
  else
    warn "已中止启动，避免 dsh 在空 home 里初始化新会话、覆盖凭证。"
    warn "确实要用一次性 home：设置 DSH_ALLOW_UNPERSISTED=1。"
    exit 78
  fi
else
  warn "/root 和 $DSH_HOME 都不是挂载点，容器内数据全部不会持久化。"
  warn "重建容器后会话、凭证、工作目录都会消失。生产环境请务必挂载卷。"
  if [ "$DSH_ALLOW_UNPERSISTED" = "1" ]; then
    warn "DSH_ALLOW_UNPERSISTED=1，继续启动。"
  else
    warn "已中止启动。仅用于临时试跑时设置 DSH_ALLOW_UNPERSISTED=1 放行。"
    exit 78
  fi
fi

if [ "$HOME_MOUNTED" = "1" ]; then
  describe_home
fi

if ! is_mountpoint /workspace; then
  warn "/workspace 不是挂载点，dsh 的工作目录不会持久化，重建容器后文件会丢。"
fi

# ---- 启动 dsh --------------------------------------------------------------
# dsh 的 --host 只接受具体 IP（拒绝通配地址），所以绑 127.0.0.1；
# 对外由 Caddy 桥接。
mkdir -p /workspace
cd /workspace || { log "错误：/workspace 不存在"; exit 1; }
dsh web --no-open --port "$DSH_PORT" --host 127.0.0.1 > /tmp/dsh.log 2>&1 &
DSH_PID=$!
log "dsh 启动中（pid $DSH_PID，监听 127.0.0.1:$DSH_PORT）"
tail -F /tmp/dsh.log 2>/dev/null &
TAIL_PID=$!

shutdown() {
  kill "${DSH_PID:-}" ${CADDY_PID:-} ${TAIL_PID:-} 2>/dev/null || true
}
trap shutdown TERM INT

# ---- 等 dsh 就绪 -----------------------------------------------------------
# 不带 token 访问 / 返回 401 也算就绪（401 正说明 dsh 在正常要求认证）。
READY=0
for _i in $(seq 1 60); do
  CODE=$(curl -s -o /dev/null -w "%{http_code}" --max-time 2 \
    "http://127.0.0.1:${DSH_PORT}/" 2>/dev/null || true)
  if [ -n "$CODE" ] && [ "$CODE" != "000" ]; then
    log "dsh 已就绪（HTTP $CODE）"
    READY=1
    break
  fi
  sleep 1
done
if [ "$READY" != "1" ]; then
  log "错误：dsh 在 60 秒内没有响应，最近日志："
  tail -40 /tmp/dsh.log >&2
  shutdown
  exit 1
fi

# ---- 从日志里取 launch token ----------------------------------------------
# dsh 启动时会打印：dsh web: http://127.0.0.1:3081/?token=XXXX
TOKEN=""
for _i in $(seq 1 30); do
  TOKEN=$(grep -o 'token=[A-Za-z0-9_-]*' /tmp/dsh.log 2>/dev/null \
    | tail -1 | cut -d= -f2 || true)
  [ -n "$TOKEN" ] && break
  sleep 1
done
if [ -z "$TOKEN" ]; then
  log "错误：dsh 日志里没有 launch token，无法启动 token 桥接。日志："
  tail -40 /tmp/dsh.log >&2
  shutdown
  exit 1
fi
log "已取得 launch token（${#TOKEN} 字符）"

# ---- 生成 Caddyfile --------------------------------------------------------
# 只替换占位符，不做条件分支：容器内永远只有一种桥接模式。
TPL=$(cat /etc/caddy/Caddyfile.tpl)
CADDYFILE="${TPL//\{DSH_PORT\}/$DSH_PORT}"
CADDYFILE="${CADDYFILE//\{BRIDGE_PORT\}/$BRIDGE_PORT}"
CADDYFILE="${CADDYFILE//\{BRIDGE_BIND\}/$BRIDGE_BIND}"
CADDYFILE="${CADDYFILE//\{TOKEN\}/$TOKEN}"
printf '%s' "$CADDYFILE" > /etc/caddy/Caddyfile

if ! validate_out=$(caddy validate --config /etc/caddy/Caddyfile \
      --adapter caddyfile 2>&1); then
  log "错误：生成的 Caddyfile 校验失败："
  echo "$validate_out" >&2
  cat /etc/caddy/Caddyfile >&2
  shutdown
  exit 1
fi

caddy run --config /etc/caddy/Caddyfile --adapter caddyfile > /tmp/caddy.log 2>&1 &
CADDY_PID=$!
log "Caddy 启动中（pid $CADDY_PID，桥接 ${BRIDGE_BIND}:${BRIDGE_PORT}）"

# ---- 等桥接生效 ------------------------------------------------------------
# 无 token 访问桥接的 / 应返回 302（跳到 token 链接）。
BRIDGE_OK=0
for _i in $(seq 1 30); do
  CODE=$(curl -s -o /dev/null -w "%{http_code}" --max-time 3 \
    "http://127.0.0.1:${BRIDGE_PORT}/" 2>/dev/null || true)
  if [ "$CODE" = "302" ]; then
    log "桥接已就绪（:${BRIDGE_PORT} 返回 302）"
    BRIDGE_OK=1
    break
  fi
  sleep 1
done
if [ "$BRIDGE_OK" != "1" ]; then
  log "警告：桥接没有返回 302（最后状态 HTTP ${CODE:-000}），Caddy 日志："
  tail -30 /tmp/caddy.log >&2
fi

log "就绪：宿主机把域名反代到本容器 :${BRIDGE_PORT} 即可（无需配置域名）"

# ---- 进程监护 --------------------------------------------------------------
wait -n "$DSH_PID" "$CADDY_PID"
EXIT=$?
log "有进程退出（$EXIT），正在关闭"
shutdown
exit "$EXIT"
