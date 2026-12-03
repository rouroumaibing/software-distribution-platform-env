#!/usr/bin/env bash
# 官方上游镜像拉取固化器：从各软件官方源 pull 镜像，按 public-images 命名规范
# （__ = /、末个 _ = :）docker save 落盘到 public-images/，作为迁移第二货源预置。
# 与 load-images.sh 配对（本脚本 save -> load-images.sh load -> 备货/部署消费）。
#
# 镜像清单（与现有 bitnamilegacy 备货版本对齐，goharbor 官方 = harbor chart 换血
# 迁移的预认证货源，ADR-0003）：
#   goharbor 官方全家桶 10 镜像（harbor ${HARBOR_VERSION}，与 bitnami chart 2.13.2 同代）
#   registry.k8s.io/kubectl 官方镜像（备查资产：无 shell，暂不可直接用作 runner
#   Job 镜像——runner 消费命令依赖 sh，见 sdp-node-ops.sh KUBECTL_SOURCE 注释）
#
# 用法：
#   ./pull-official-images.sh               # 全量拉取 + save
#   ./pull-official-images.sh -l            # 仅列出清单与已落盘状态
#   HARBOR_VERSION=v2.13.2 ./pull-official-images.sh   # 覆盖 harbor 版本
#   PLATFORM=linux/arm64 ./pull-official-images.sh     # 覆盖目标平台
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
IMG_DIR="${IMG_DIR:-${SCRIPT_DIR}/../public-images}"
PLATFORM="${PLATFORM:-linux/amd64}"
HARBOR_VERSION="${HARBOR_VERSION:-v2.13.2}"
KUBECTL_VERSION="${KUBECTL_VERSION:-v1.30.3}"

usage() {
    sed -n '2,17p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
    exit 1
}

[[ "${1:-}" == "-h" || "${1:-}" == "--help" ]] && usage
LIST_ONLY=false
[[ "${1:-}" == "-l" ]] && LIST_ONLY=true

command -v docker >/dev/null 2>&1 || { echo "ERROR: 未找到 docker 命令" >&2; exit 1; }
mkdir -p "${IMG_DIR}"

# 清单格式：tar 文件名|官方镜像引用（tar 名按 public-images 规范：__=/、末个 _=:）
IMAGES=(
    "goharbor__harbor-core_${HARBOR_VERSION}.tar|goharbor/harbor-core:${HARBOR_VERSION}"
    "goharbor__harbor-jobservice_${HARBOR_VERSION}.tar|goharbor/harbor-jobservice:${HARBOR_VERSION}"
    "goharbor__harbor-portal_${HARBOR_VERSION}.tar|goharbor/harbor-portal:${HARBOR_VERSION}"
    "goharbor__harbor-registry_${HARBOR_VERSION}.tar|goharbor/harbor-registry:${HARBOR_VERSION}"
    "goharbor__harbor-registryctl_${HARBOR_VERSION}.tar|goharbor/harbor-registryctl:${HARBOR_VERSION}"
    "goharbor__harbor-exporter_${HARBOR_VERSION}.tar|goharbor/harbor-exporter:${HARBOR_VERSION}"
    "goharbor__trivy-adapter_${HARBOR_VERSION}.tar|goharbor/trivy-adapter:${HARBOR_VERSION}"
    "goharbor__harbor-db_${HARBOR_VERSION}.tar|goharbor/harbor-db:${HARBOR_VERSION}"
    "goharbor__redis_${HARBOR_VERSION}.tar|goharbor/redis:${HARBOR_VERSION}"
    "goharbor__nginx-photon_${HARBOR_VERSION}.tar|goharbor/nginx-photon:${HARBOR_VERSION}"
    "registry.k8s.io__kubectl_${KUBECTL_VERSION}.tar|registry.k8s.io/kubectl:${KUBECTL_VERSION}"
)

if ${LIST_ONLY}; then
    echo "=== 官方镜像清单（platform=${PLATFORM}，harbor=${HARBOR_VERSION}）==="
    for item in "${IMAGES[@]}"; do
        tar="${IMG_DIR}/${item%%|*}"; ref="${item##*|}"
        if [[ -f "${tar}" ]]; then
            printf '%-46s %s\n' "${ref}" "已落盘: $(basename "${tar}") ($(du -h "${tar}" | cut -f1))"
        else
            printf '%-46s %s\n' "${ref}" "未落盘"
        fi
    done
    exit 0
fi

echo "=== 官方上游拉取固化：${#IMAGES[@]} 个镜像 -> ${IMG_DIR} ==="
ok=0; fail=0
for item in "${IMAGES[@]}"; do
    tar="${IMG_DIR}/${item%%|*}"; ref="${item##*|}"
    printf 'pull: %s (%s) ... ' "${ref}" "${PLATFORM}"
    if docker pull --platform "${PLATFORM}" "${ref}" >/dev/null 2>&1; then
        docker save -o "${tar}" "${ref}"
        echo "saved -> $(basename "${tar}") ($(du -h "${tar}" | cut -f1))"
        ok=$((ok + 1))
    else
        echo "FAIL"
        fail=$((fail + 1))
    fi
done
echo "=== 完成: ok=${ok} fail=${fail} ==="
[[ ${fail} -eq 0 ]] || { echo "ERROR: 存在拉取失败镜像（单失败不中断其余；重跑本脚本幂等续补）" >&2; exit 1; }
