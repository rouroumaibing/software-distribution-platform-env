#!/bin/bash
# =============================================================================
# stock-images.sh —— 部署机镜像备货：把平台依赖的第三方镜像备入目标 registry
#
# 三个来源，按镜像分别取用：
#   1. keycloak（chart 子 chart 依赖）：优先离线 tar（public-images/，不出网），
#      tar 缺失时回退 pull upstream（quay.io）
#   2. postgres（hub/keycloak 数据库）：离线 tar（public-images/ 或 PG_TAR 覆盖）load 后重打 tag
#   3. public-images/ 全量（--only tars）：目录内每个 tar load 后按文件名还原的
#      镜像引用重打 tag 推送（harbor bitnamilegacy/* 等"归档仓库"镜像的离线备货主路径，
#      不再依赖 docker.io/bitnamilegacy 归档仓库可达性）
#   4. runner Job 镜像（--only job-images）：executor/job_builder.go 四个默认镜像的
#      上游映射固化（git/curl/helm/kubectl）。kubectl 上游 bitnami/kubectl 已随 bitnami
#      归档 404，缺省源改 bitnamilegacy/kubectl（KUBECTL_SOURCE 可指 registry.k8s.io/kubectl
#      官方源，注意其 tag 形如 v1.30.3）。四镜像各有离线 tar 快路径（IMAGES_DIR 内
#      docker.io__<path>_<tag>.tar 命名，与 public-images/ 单一真源共用），缺失才 pull。
#      pull/push 按宿主平台单架构复制；arm 集群需
#      --all-platforms 能力的工具或 SDP_JOB_IMAGE_* 覆盖（多架构复制属独立工程）
#
# tar 命名约定（public-images/ 单一真源，local-kind-dev 与 prod-deployment 共用）：
#   镜像完整引用中的 "/" 编码为 "__"、name 与 tag 间的 ":" 编码为最后一个 "_"；
#   例：bitnamilegacy__harbor-core_2.13.2-debian-12-r3.tar -> bitnamilegacy/harbor-core:2.13.2-debian-12-r3
#       quay.io__keycloak__keycloak_26.7.4.tar             -> quay.io/keycloak/keycloak:26.7.4
#       registry_2.tar                                     -> registry:2
#
# 三组件自身镜像由 release.sh 聚合的组件包自带，不在本脚本范围。
#
# 前置：
#   * 目标 registry 已登录（凭据落 ${DOCKER_CONFIG:-$HOME/.docker}/config.json；
#     containerd/nerdctl 与 docker 共用该凭据文件）
#   * 容器运行时可用：nerdctl（CCE 节点，复用宿主 containerd）或 docker
#
# 用法:
#   ./stock-images.sh                        # 全量备货（keycloak + postgres + tars）
#   ./stock-images.sh --only keycloak       # 只备 keycloak
#   ./stock-images.sh --only postgres       # 只备 postgres
#   ./stock-images.sh --only tars           # 只备 public-images/ 全量 tar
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

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# 离线镜像缓存目录（单一真源 = env 仓根 public-images/）
IMAGES_DIR="${IMAGES_DIR:-${SCRIPT_DIR}/../public-images}"

# keycloak：chart values 默认指向 harbor.sdpworkflow.com（仅 kind 可达），云上须换成
# 可达 registry；upstream = quay.io/keycloak/keycloak（仅离线 tar 缺失时才出网 pull）
KEYCLOAK_VERSION="${KEYCLOAK_VERSION:-26.7.4}"
KEYCLOAK_SOURCE="${KEYCLOAK_SOURCE:-quay.io/keycloak/keycloak}"

# postgres：离线 tar 备货路径与 tar 内镜像的 name:tag（load 产出原始 tag）
PG_TAR="${PG_TAR:-${IMAGES_DIR}/postgres_16-alpine.tar}"
PG_IMAGE="${PG_IMAGE:-postgres:16-alpine}"

# runner Job 镜像（上游映射与 runner/pkg/executor/job_builder.go Default* 同源）
# kubectl 上游 bitnami/kubectl:1.30 已随 bitnami 归档 404，缺省走 bitnamilegacy 残留
# （amd64+arm64 齐全）；官方替代 registry.k8s.io/kubectl（tag 形如 v1.30.3，multi-arch）
GIT_SOURCE="${GIT_SOURCE:-docker.io/alpine/git:2.45.2}"
CURL_SOURCE="${CURL_SOURCE:-docker.io/curlimages/curl:8.8.0}"
HELM_SOURCE="${HELM_SOURCE:-docker.io/alpine/helm:3.14.4}"
KUBECTL_SOURCE="${KUBECTL_SOURCE:-docker.io/bitnamilegacy/kubectl:1.30}"

ONLY=""

usage() {
    cat <<'USAGE'
用法: ./stock-images.sh [选项]

选项:
  --only keycloak|postgres|tars|job-images
                              只备货指定镜像（缺省全量；tars = public-images/ 全量，
                              job-images = runner Job 四镜像）

环境变量覆盖（示例）:
  REGISTRY_ADDR=<host>        目标 registry 地址
  REGISTRY_PROJECT=<project>  目标 registry 项目/组织
  IMAGES_DIR=<dir>            离线镜像缓存目录（缺省 env 仓根 public-images/）
  KEYCLOAK_VERSION=26.7.4     keycloak 版本 tag
  KEYCLOAK_SOURCE=<image>     keycloak 上游镜像（离线 tar 缺失时的 pull 回退源）
  PG_TAR=<path>               postgres 离线镜像 tar 路径（缺省 IMAGES_DIR/postgres_16-alpine.tar）
  PG_IMAGE=<name:tag>         tar 内 postgres 镜像的 name:tag（load 后的原始 tag）
  GIT_SOURCE / CURL_SOURCE / HELM_SOURCE / KUBECTL_SOURCE=<image>
                              runner Job 镜像上游（kubectl 缺省 bitnamilegacy/kubectl:1.30，
                              原 bitnami/kubectl 已随归档 404）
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

# tar 文件名 -> 镜像完整引用（约定见文件头：__=/、末个 _=:）
tar_ref() {
    local base="${1%.tar}"
    local ref="${base%_*}:${base##*_}"
    echo "${ref//__//}"
}

stock_keycloak() {
    local dst; dst="$(repo keycloak):${KEYCLOAK_VERSION}"
    # 离线快路径：public-images/ 内有对应版本 tar 时直接 load，不出网
    local tar="${IMAGES_DIR}/quay.io__keycloak__keycloak_${KEYCLOAK_VERSION}.tar"
    if [[ -f "${tar}" ]]; then
        log "keycloak: ${tar} -> ${dst}（离线 tar）"
        "${RUNTIME}" load -i "${tar}"
    else
        log "keycloak: ${KEYCLOAK_SOURCE}:${KEYCLOAK_VERSION} -> ${dst}（离线 tar 缺失，回退 pull upstream）"
        "${RUNTIME}" pull "${KEYCLOAK_SOURCE}:${KEYCLOAK_VERSION}"
    fi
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

stock_tars() {
    # 目标名保留完整原始 repo 路径（<registry>/<project>/bitnamilegacy/harbor-core 等），
    # 与 harbor values 的 global.imageRegistry 拼接结果一致（SWR 侧既有实证见 pytest config
    # harbor.envoy_image = <addr>/<project>/envoyproxy/envoy）。keycloak/postgres 另有专用
    # 函数推扁平名（<project>/keycloak），本函数的全量镜像路径不替代它们。
    [[ -d "${IMAGES_DIR}" ]] || die "离线镜像缓存目录不存在: ${IMAGES_DIR}"
    local tars=("${IMAGES_DIR}"/*.tar)
    [[ ${#tars[@]} -gt 0 && -e "${tars[0]}" ]] || die "${IMAGES_DIR} 下无 *.tar"
    local tar ref dst ok=0 fail=0
    for tar in "${tars[@]}"; do
        ref="$(tar_ref "$(basename "${tar}")")"
        dst="${REGISTRY_ADDR}/${REGISTRY_PROJECT}/${ref}"
        log "tar 备货: $(basename "${tar}") (${ref}) -> ${dst}"
        if "${RUNTIME}" load -i "${tar}" \
            && "${RUNTIME}" tag "${ref}" "${dst}" \
            && "${RUNTIME}" push "${dst}"; then
            ok=$((ok+1))
        else
            echo "[stock][ERROR] 备货失败: ${ref}" >&2
            fail=$((fail+1))
        fi
    done
    log "public-images 全量备货结束: ok=${ok} fail=${fail}"
    [[ ${fail} -eq 0 ]] || die "存在备货失败镜像（见上）"
}

stock_job_images() {
    # 目标名扁平（<project>/git:2.45.2 等），与 job_builder.go Default* 一致；
    # 离线快路径：IMAGES_DIR 内有对应 tar 时直接 load 不出网，缺失才回退 pull upstream
    local item src dst name tar
    for item in \
        "git|docker.io__alpine__git_2.45.2.tar|${GIT_SOURCE}|git:2.45.2" \
        "curl|docker.io__curlimages__curl_8.8.0.tar|${CURL_SOURCE}|curl:8.8.0" \
        "helm|docker.io__alpine__helm_3.14.4.tar|${HELM_SOURCE}|helm:3.14.4" \
        "kubectl|docker.io__bitnamilegacy__kubectl_1.30.tar|${KUBECTL_SOURCE}|kubectl:1.30"; do
        name="${item%%|*}"; item="${item#*|}"
        tar="${IMAGES_DIR}/${item%%|*}"; item="${item#*|}"
        src="${item%%|*}"; dst="$(repo "${item##*|}")"
        if [[ -f "${tar}" ]]; then
            log "job 镜像 ${name}: ${tar} -> ${dst}（离线 tar）"
            "${RUNTIME}" load -i "${tar}"
        else
            log "job 镜像 ${name}: ${src} -> ${dst}（离线 tar 缺失，回退 pull upstream）"
            "${RUNTIME}" pull "${src}"
        fi
        "${RUNTIME}" tag "${src}" "${dst}"
        "${RUNTIME}" push "${dst}"
    done
    log "job 镜像备货结束（单架构=宿主平台；arm 集群见头注释）"
}

# ---------- 主流程 ----------
case "${ONLY}" in
    "")         stock_keycloak; stock_postgres; stock_tars ;;
    keycloak)   stock_keycloak ;;
    postgres)   stock_postgres ;;
    tars)       stock_tars ;;
    job-images) stock_job_images ;;
    *)          echo "错误: --only 仅支持 keycloak|postgres|tars|job-images"; usage; exit 1 ;;
esac
log "镜像备货结束"
