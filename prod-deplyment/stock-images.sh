#!/bin/bash
# =============================================================================
# stock-images.sh —— 部署机镜像备货：把平台依赖的第三方镜像备入目标 registry
#
# 覆盖 deploy-without-harbor.sh / run.sh 之外的两类"非本仓产出"镜像：
#   1. keycloak（chart 子 chart 依赖，upstream 在 quay.io，不经三仓构建链）
#   2. postgres（hub/keycloak 数据库，来源为离线 tar 包时经 load 后重打 tag）
# 三组件自身镜像由 release.sh 聚合的组件包自带，不在本脚本范围。
#
# 前置：
#   * 目标 registry 已登录（凭据落 ${DOCKER_CONFIG:-$HOME/.docker}/config.json；
#     containerd/nerdctl 与 docker 共用该凭据文件）
#   * 容器运行时可用：nerdctl（CCE 节点，复用宿主 containerd）或 docker
#
# 用法:
#   ./stock-images.sh                        # 全量备货（keycloak + postgres）
#   ./stock-images.sh --only keycloak       # 只备 keycloak
#   ./stock-images.sh --only postgres       # 只备 postgres
#   ./stock-images.sh -h | --help
#
# 覆盖示例:
#   REGISTRY_ADDR=swr.cn-north-4.myhuaweicloud.com REGISTRY_PROJECT=sdp-2026 ./stock-images.sh
#   PG_TAR=/root/sdp/postgres_16-alpine.tar ./stock-images.sh --only postgres
# =============================================================================

set -euo pipefail

# ---------- 可变输入（参数化，逻辑体不写死） ----------
REGISTRY_ADDR="${REGISTRY_ADDR:-swr.cn-north-4.myhuaweicloud.com}"
REGISTRY_PROJECT="${REGISTRY_PROJECT:-sdp-2026}"

# keycloak：chart values 默认指向 harbor.sdpworkflow.com（仅 kind 可达），云上须换成
# 可达 registry；upstream = quay.io/keycloak/keycloak
KEYCLOAK_VERSION="${KEYCLOAK_VERSION:-26.7.4}"
KEYCLOAK_SOURCE="${KEYCLOAK_SOURCE:-quay.io/keycloak/keycloak}"

# postgres：离线 tar 备货路径与 tar 内镜像的 name:tag（load 产出原始 tag）
PG_TAR="${PG_TAR:-}"
PG_IMAGE="${PG_IMAGE:-postgres:16-alpine}"

ONLY=""

usage() {
    cat <<'USAGE'
用法: ./stock-images.sh [选项]

选项:
  --only keycloak|postgres   只备货指定镜像（缺省全量）
  -h, --help                 显示本帮助

环境变量覆盖（示例）:
  REGISTRY_ADDR=<host>        目标 registry 地址
  REGISTRY_PROJECT=<project>  目标 registry 项目/组织
  KEYCLOAK_VERSION=26.7.4     keycloak 版本 tag
  KEYCLOAK_SOURCE=<image>     keycloak 上游镜像（缺省 quay.io/keycloak/keycloak）
  PG_TAR=<path>               postgres 离线镜像 tar 路径
  PG_IMAGE=<name:tag>         tar 内 postgres 镜像的 name:tag（load 后的原始 tag）
USAGE
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --only)  ONLY="${2:?--only 需要值}"; shift 2 ;;
        -h|--help) usage; exit 0 ;;
        *) echo "错误: 未知参数 $1"; usage; exit 1 ;;
    esac
done

log()  { echo "[stock] $*"; }
die()  { echo "[stock][ERROR] $*" >&2; exit 1; }

# ---------- 前置检查 ----------
RUNTIME=""
if command -v nerdctl >/dev/null 2>&1; then
    RUNTIME="nerdctl"
elif command -v docker >/dev/null 2>&1; then
    RUNTIME="docker"
else
    die "未找到 nerdctl 或 docker（CCE 节点请先跑 hce-2.0-64bit-env.sh 装 nerdctl）"
fi
log "容器运行时: ${RUNTIME}"

# registry 登录态：凭据文件里须含目标 registry（push 未经认证会直接 401）
CRED_FILE="${DOCKER_CONFIG:-$HOME/.docker}/config.json"
if [[ ! -f "${CRED_FILE}" ]] || ! grep -q "\"${REGISTRY_ADDR}" "${CRED_FILE}"; then
    die "registry ${REGISTRY_ADDR} 未登录（${CRED_FILE} 无凭据）——先执行 registry login"
fi

repo() { echo "${REGISTRY_ADDR}/${REGISTRY_PROJECT}/$1"; }

stock_keycloak() {
    local dst; dst="$(repo keycloak):${KEYCLOAK_VERSION}"
    log "keycloak: ${KEYCLOAK_SOURCE}:${KEYCLOAK_VERSION} -> ${dst}"
    "${RUNTIME}" pull "${KEYCLOAK_SOURCE}:${KEYCLOAK_VERSION}"
    "${RUNTIME}" tag "${KEYCLOAK_SOURCE}:${KEYCLOAK_VERSION}" "${dst}"
    "${RUNTIME}" push "${dst}"
    log "keycloak 备货完成: ${dst}"
}

stock_postgres() {
    [[ -n "${PG_TAR}" ]] || die "PG_TAR 未设置（postgres 走离线 tar 备货）"
    [[ -f "${PG_TAR}" ]] || die "PG_TAR 不存在: ${PG_TAR}"
    local dst; dst="$(repo postgres):${PG_IMAGE##*:}"
    log "postgres: ${PG_TAR} (${PG_IMAGE}) -> ${dst}"
    "${RUNTIME}" load -i "${PG_TAR}"
    "${RUNTIME}" tag "${PG_IMAGE}" "${dst}"
    "${RUNTIME}" push "${dst}"
    log "postgres 备货完成: ${dst}"
}

# ---------- 主流程 ----------
case "${ONLY}" in
    "")        stock_keycloak; stock_postgres ;;
    keycloak)  stock_keycloak ;;
    postgres)  stock_postgres ;;
    *)         echo "错误: --only 仅支持 keycloak|postgres"; usage; exit 1 ;;
esac
log "镜像备货结束"
