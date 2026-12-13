#!/bin/bash
# dsh entrypoint：在一个容器里跑 dsh web + Caddy token 桥接。
#
#   dsh（loopback :3080，需要 launch token；:3081 是 dsh 0.3 起的远程
#        连接端口，留给 dsh 自己，本镜像不对外暴露）
#     <- Caddy（:8030，自动跳转，把无 token 的访问带到 token 链接）
#       <- 宿主机 Caddy / nginx（绑定域名 + 终止 TLS）
#
# 容器不处理域名和证书：在宿主机上把域名反代到本容器的 8030 端口即可，
# 用户全程感知不到 token。
#
# 反代时请保留 Host 头（Caddy 默认行为）并传 X-Forwarded-Proto，跳转就会
# 用正确的 scheme + 域名。容器内会把 Host 改写为 127.0.0.1 再转发给 dsh，
# 因此不需要在容器里配置任何域名。
set -u

DSH_PORT="${DSH_PORT:-3080}"
BRIDGE_PORT="${BRIDGE_PORT:-8030}"
BRIDGE_BIND="${BRIDGE_BIND:-0.0.0.0}"
DSH_HOME="${DSH_HOME:-/root/.dsh}"
# 检测到 home 未持久化时默认拒绝启动（见下文"持久化自检"）。
# 确实需要用一次性 home 跑临时实例时，设成 1 放行。
DSH_ALLOW_UNPERSISTED="${DSH_ALLOW_UNPERSISTED:-0}"

log()  { echo "dsh: $*"; }
warn() { echo "dsh: [警告] $*"; }

# dsh 0.3 起自己占用 3081 做远程连接端口。旧版 compose 把 DSH_PORT 写死
# 成 3081、BRIDGE_PORT 写死成 3080，只换镜像不换 compose 就会撞上。
# 不拦启动（钉旧版 dsh 的人可能就需要旧布局），但把话说清楚。
if [ "$DSH_PORT" = "3081" ] || [ "$BRIDGE_PORT" = "3081" ]; then
  warn "端口布局疑似旧版：DSH_PORT=$DSH_PORT BRIDGE_PORT=$BRIDGE_PORT"
  warn "dsh 0.3 起 3081 是它自己的远程连接端口，建议改成"
  warn "DSH_PORT=3080、BRIDGE_PORT=8030，并同步宿主机反代目标端口。"
fi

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
# 这套挂载方案出过事故，但根因不是"挂载顺序"—— Docker 会先挂父目录
# （/root）再挂子目录（/root/.dsh），volumes 里的书写顺序不影响结果，
# 实测 mountinfo 里 /root/.dsh 的父挂载就是 /root。真正会丢数据的是：
#
#   1) 一个卷都没挂：数据全在容器可写层，重建即丢；
#   2) 只挂了 /root/.dsh：dsh 的会话保住了，但工作目录、SSH 密钥在可写层；
#   3) 挂载路径和上次不一样（比如换了目录名）：容器看到的是一个空 home，
#      旧数据还躺在宿主另一个目录里 —— 这种容器内无法自动识别，只能提示。
#
# 所以这里做的是"如实报告 + 拦下必丢的情况"，不猜、不假装能检测一切。
HOME_MOUNTED=0
DSH_HOME_MOUNTED=0
WS_MOUNTED=0
is_mountpoint /root && HOME_MOUNTED=1
is_mountpoint "$DSH_HOME" && DSH_HOME_MOUNTED=1
is_mountpoint /workspace && WS_MOUNTED=1

if [ "$HOME_MOUNTED" = "0" ] && [ "$DSH_HOME_MOUNTED" = "0" ]; then
  warn "=============================================================="
  warn " /root 和 $DSH_HOME 都不是挂载点。"
  warn " 容器内所有数据都在可写层，重建容器后会全部消失。"
  warn ""
  warn " docker-compose.yml 的 volumes 至少要有："
  warn "     - ./home:/root"
  warn "     - ./data:/root/.dsh"
  warn "     - ./workspace:/workspace"
  warn "=============================================================="
  if [ "$DSH_ALLOW_UNPERSISTED" = "1" ]; then
    warn "DSH_ALLOW_UNPERSISTED=1，仍继续启动（本次写入都是临时的）。"
  else
    warn "已中止启动，避免在一堆临时数据上继续干活。"
    warn "确实只用一次：设置 DSH_ALLOW_UNPERSISTED=1。"
    exit 78
  fi
elif [ "$DSH_HOME_MOUNTED" = "0" ]; then
  # 只挂了 /root。数据仍然持久化，只是 dsh home 落在 ./home/.dsh 里。
  log "持久化自检：/root 是挂载点，$DSH_HOME 未单独挂载，会话会存到 /root 之内。"
  if [ -d "$DSH_HOME" ] && [ -n "$(ls -A "$DSH_HOME" 2>/dev/null)" ]; then
    log "$DSH_HOME 里已有内容，沿用即可。"
  else
    warn "$DSH_HOME 目前是空的。如果之前用的是单独的 ./data 卷，"
    warn "检查 compose 里是不是漏了 ./data:/root/.dsh 这一行 —— 挂错路径时"
    warn "旧数据还在宿主原来的目录里，容器这边只会看到空 home。"
  fi
elif [ "$HOME_MOUNTED" = "0" ]; then
  warn "/root 不是挂载点，只有 $DSH_HOME 会持久化。"
  warn "容器内 /root 下的其它目录（工作目录、SSH 密钥）重建容器即丢失。"
  warn "建议改用 ./home:/root + ./data:/root/.dsh 的写法。"
else
  log "持久化自检：/root 与 $DSH_HOME 都是挂载点，数据可持久化"
fi

if [ "$HOME_MOUNTED" = "1" ] || [ "$DSH_HOME_MOUNTED" = "1" ]; then
  describe_home
  # 有挂载但 home 是空的：可能是首次部署，也可能是卷指错了地方。
  if [ ! -d "$DSH_HOME/sessions" ] && [ ! -f "$DSH_HOME/.credentials.yaml" ]; then
    log "注意：这是一个全新的 home（没有会话、没有凭证）。"
    log "如果这里本应有历史会话，先停容器，去宿主确认卷指向的目录对不对。"
  fi
fi

if [ "$WS_MOUNTED" = "0" ]; then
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
# dsh 启动时会打印：dsh web: http://127.0.0.1:3080/?token=XXXX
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
