# dsh-Docker：DeepSeek Harness 单容器镜像
#
#   dsh（容器内 loopback :3080，dsh 的默认端口，需要 launch token）
#     <- Caddy（容器内 :8030，自动 token 跳转）
#       <- 宿主机 Caddy / nginx（绑定域名 + 终止 TLS）
#
# 容器只做两件事：把 dsh 跑起来，让访问者完全感知不到 launch token。
# 域名和证书都在容器外处理 —— 在宿主机上把域名反代到本容器的 8030 端口即可，
# 容器内不需要配置任何域名。
#
# 转发给 dsh 的请求会把 Host 改写为 127.0.0.1，因此外部域名是什么都不影响
# dsh 的 /api 信任校验。
FROM node:24-trixie

# ---- 构建参数 --------------------------------------------------------------
# 用来把"这一版镜像到底是什么"写进镜像里，升级出问题时能一眼对上号：
#   docker inspect --format '{{index .Config.Labels "org.opencontainers.image.version"}}'
# CI 会把这里传成解析出的确切 dsh 版本（如 0.3.0-rc.1）再安装，
# 保证镜像标签与实际装入的 dsh 版本一致；本地构建默认跟 next 通道。
ARG DSH_DIST_TAG=next
ARG BUILD_VERSION=dev
ARG BUILD_DATE=unknown
ARG VCS_REF=unknown

LABEL org.opencontainers.image.title="dsh-Docker" \
      org.opencontainers.image.description="DeepSeek Harness 单容器镜像，自动处理 launch token" \
      org.opencontainers.image.source="https://github.com/cjjia/dsh-Docker" \
      org.opencontainers.image.version="${BUILD_VERSION}" \
      org.opencontainers.image.created="${BUILD_DATE}" \
      org.opencontainers.image.revision="${VCS_REF}" \
      org.opencontainers.image.licenses="MIT"

ENV TZ=Asia/Shanghai \
    DSH_HOME=/root/.dsh \
    DEBIAN_FRONTEND=noninteractive

# curl 用于就绪探测；dsh 需要 Node 24。
RUN apt-get update \
    && apt-get install -y --no-install-recommends ca-certificates curl \
    && rm -rf /var/lib/apt/lists/*

RUN npm install -g "@deepseek-ai/dsh@${DSH_DIST_TAG}" \
    && dsh --version

# Caddy 二进制取自官方镜像。容器内只做纯 HTTP token 桥接，
# 不编译任何 DNS 模块 —— TLS 由宿主机负责。
COPY --from=caddy:2-alpine /usr/bin/caddy /usr/bin/caddy

WORKDIR /workspace

COPY entrypoint.sh /usr/local/bin/dsh-entrypoint.sh
COPY Caddyfile.tpl /etc/caddy/Caddyfile.tpl

RUN chmod +x /usr/local/bin/dsh-entrypoint.sh \
    && mkdir -p /root/.dsh /workspace \
    && caddy version

# 记录实际装进来的 dsh 版本与构建信息，容器里 `cat /etc/dsh-build-info` 可查。
# 注意这里用的是 npm 解析后的真实版本，而不是 dist-tag —— next 会漂移。
RUN DSH_REAL_VERSION="$(dsh --version 2>/dev/null | head -1)" \
    && printf 'version=%s\ndsh_tag=%s\ndsh_version=%s\nbuild_date=%s\nvcs_ref=%s\n' \
         "${BUILD_VERSION}" "${DSH_DIST_TAG}" "${DSH_REAL_VERSION}" \
         "${BUILD_DATE}" "${VCS_REF}" > /etc/dsh-build-info \
    && cat /etc/dsh-build-info

# 桥接端口：宿主机把域名反代到这里。dsh 自身的 3080 只绑 loopback，
# 不 EXPOSE、不映射到宿主机。
EXPOSE 8030

ENTRYPOINT ["/usr/local/bin/dsh-entrypoint.sh"]
