#!/bin/bash
# deploy-without-harbor.sh — 云上 SDP 平台一键部署（无需 harbor 的自签/任意 registry 路径）。
#
# 与 hce-2.0-64bit-deploy.sh 的差异：
#   - 不要求镜像事先入 harbor；由本脚本把构建包（charts+images）直推到目标 registry（SWR 等）再 helm 安装。
#   - 补齐 hce 脚本缺失的集群前置：证书+TLS secret、平台网关、Envoy proxy 资源收敛（T6）、默认 StorageClass（T9）。
#   - 推送+安装委托 run.sh（已支持 --keycloak-image 透传，eliminates T10）。
#   - 复用 local-kind-dev/deploy-local.sh 的 4 个正确命名 TLS secret 接线（cert-create.sh 输出命名不匹配，此处显式建）。
#
# 覆盖的规避点：
#   T2 由 sexec 推送侧解决；T1/T3/T5/T7/T8/T9/T10/T11 已固化进三仓 chart/build.sh；
#   本脚本固化 T6（envoy 资源）、T9（默认 SC）、以及证书/网关前置，使人工跑标准流程无需临时传值或手改。
#
# 用法：
#   ./deploy-without-harbor.sh --registry <registry[/project]> [选项]
# 例：
#   ./deploy-without-harbor.sh --registry swr.cn-north-4.myhuaweicloud.com/sdp-20261022
#   ./deploy-without-harbor.sh --registry swr.cn-north-4.myhuaweicloud.com/sdp-20261022 --verify --dry-run

set -euo pipefail

# ---------- 可变输入（参数化，逻辑体不写死） ----------
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
NAMESPACE="sdp-workflow"
REGISTRY=""                       # 必填：镜像上传目标（含 project），如 swr.cn-north-4.myhuaweicloud.com/sdp-20261022
KUBECONFIG_PATH=""                # 可选；空=继承环境 KUBECONFIG 或节点 /root/.kube/config
RUNTIME="nerdctl"                 # 镜像操作运行时：nerdctl | docker
KEYCLOAK_IMAGE=""                 # 可选：覆盖 keycloak 镜像 repository；默认 ${REGISTRY}/keycloak
STORAGE_CLASS="csi-disk"          # 无默认 SC 时设为默认的 StorageClass（CCE 标准盘）
GATEWAY_YAML="${SCRIPT_DIR}/gateway-sdp-cce.yaml"
PG_MANIFEST="${SCRIPT_DIR}/postgres.yaml"  # hub 依赖的 PostgreSQL；__PG_IMAGE__ 占位符按 --registry 替换
PG_IMAGE_TAG="postgres:16-alpine"         # PG 镜像名与 tag（须预先存在于 --registry 所指仓库）
PULL_SECRET="default-secret"      # 私有 registry 拉取凭据（SWR 预置 default-secret）；留空=公开仓库
CERT_DIR="${SCRIPT_DIR}/../cert-build/certs"  # 固定约定路径（cert-create.sh 产出地）；存在性在使用时刻校验，
                                              # 不在解析时刻探测——cert-create.sh 生成阶段会创建该目录
CERT_SCRIPT="${SCRIPT_DIR}/../cert-build/cert-create.sh"
VERIFY=0                         # 1 = 部署后跑 e2e-smoke 验收
E2E_BASE="${E2E_BASE:-https://www.sdpworkflow.com/api/v1}"  # 本脚本只服务云端，验收 BASE 显式指向网关
DRY_RUN=0

usage() {
    cat <<USAGE
用法: ./deploy-without-harbor.sh --registry <registry[/project]> [选项]

选项:
  --registry <addr>        必填，镜像上传目标（含 project），如 swr.cn-north-4.myhuaweicloud.com/sdp-20261022
  --namespace <ns>         部署命名空间，默认 ${NAMESPACE}
  --kubeconfig <path>      指定 kubeconfig，默认继承环境 KUBECONFIG
  --runtime <name>         镜像操作运行时 nerdctl|docker，默认 ${RUNTIME}
  --keycloak-image <repo>  覆盖 hub 子 chart 的 keycloak 镜像 repository（tag 沿用 chart 值）；默认 ${REGISTRY}/keycloak
  --storage-class <sc>     无默认 SC 时设为默认的 StorageClass，默认 ${STORAGE_CLASS}
  --gateway-yaml <file>    平台网关 yaml，默认 ${GATEWAY_YAML}
  --pg-manifest <file>     PostgreSQL manifest，默认 ${PG_MANIFEST}
  --pg-image <name:tag>    PostgreSQL 镜像，默认 ${PG_IMAGE_TAG}；name:tag 相对 --registry 拼接，
                            含 / 的值视为完整引用不再拼接；须已推送到目标仓库
  --pull-secret <name>     私有 registry 拉取凭据名，默认 ${PULL_SECRET}；留空=公开仓库
  --cert-dir <dir>         证书目录（ca.crt/console.crt/...），默认 ${CERT_DIR:-未找到}
  --cert-script <file>     证书生成脚本，默认 ${CERT_SCRIPT}
  --verify                 部署后跑 e2e-smoke 验收
  --dry-run                只打印将执行的命令，不实际执行
  -h, --help               显示本帮助

前置：组件包须与本脚本同目录（prod-deplyment/），支持新格式 {hub,runner,console}_<版本>_<架构>_<时间戳>.tar.gz 与旧格式 software-distribution-platform-{hub,runner,console}-<版本>.tar.gz。
USAGE
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --registry)       [[ $# -lt 2 ]] && { echo "错误: $1 缺少参数"; usage; exit 1; }; REGISTRY="$2"; shift 2 ;;
        --namespace)      [[ $# -lt 2 ]] && { echo "错误: $1 缺少参数"; usage; exit 1; }; NAMESPACE="$2"; shift 2 ;;
        --kubeconfig)     [[ $# -lt 2 ]] && { echo "错误: $1 缺少参数"; usage; exit 1; }; KUBECONFIG_PATH="$2"; shift 2 ;;
        --runtime)        [[ $# -lt 2 ]] && { echo "错误: $1 缺少参数"; usage; exit 1; }; RUNTIME="$2"; shift 2 ;;
        --keycloak-image) [[ $# -lt 2 ]] && { echo "错误: $1 缺少参数"; usage; exit 1; }; KEYCLOAK_IMAGE="$2"; shift 2 ;;
        --storage-class)  [[ $# -lt 2 ]] && { echo "错误: $1 缺少参数"; usage; exit 1; }; STORAGE_CLASS="$2"; shift 2 ;;
        --gateway-yaml)   [[ $# -lt 2 ]] && { echo "错误: $1 缺少参数"; usage; exit 1; }; GATEWAY_YAML="$2"; shift 2 ;;
        --pg-manifest)    [[ $# -lt 2 ]] && { echo "错误: $1 缺少参数"; usage; exit 1; }; PG_MANIFEST="$2"; shift 2 ;;
        --pg-image)       [[ $# -lt 2 ]] && { echo "错误: $1 缺少参数"; usage; exit 1; }; PG_IMAGE_TAG="$2"; shift 2 ;;
        --cert-dir)       [[ $# -lt 2 ]] && { echo "错误: $1 缺少参数"; usage; exit 1; }; CERT_DIR="$2"; shift 2 ;;
        --cert-script)    [[ $# -lt 2 ]] && { echo "错误: $1 缺少参数"; usage; exit 1; }; CERT_SCRIPT="$2"; shift 2 ;;
        --pull-secret)    [[ $# -lt 2 ]] && { echo "错误: $1 缺少参数"; usage; exit 1; }; PULL_SECRET="$2"; shift 2 ;;
        --verify)         VERIFY=1; shift ;;
        --dry-run)        DRY_RUN=1; shift ;;
        -h|--help)        usage; exit 0 ;;
        *)                echo "错误: 未知参数 $1"; usage; exit 1 ;;
    esac
done

log()  { echo "[deploy] $*"; }
warn() { echo "[deploy][WARN] $*" >&2; }

run() {  # dry-run 感知的命令执行
    if [[ "${DRY_RUN}" -eq 1 ]]; then
        echo "[dry-run] $*"
    else
        "$@"
    fi
}

# ---------- 阶段 0：前置工具检查 ----------
for tool in kubectl helm tar python3 "${RUNTIME}"; do
    command -v "${tool}" >/dev/null 2>&1 || { echo "错误: 未找到 ${tool}"; exit 1; }
done
[[ -n "${REGISTRY}" ]] || { echo "错误: --registry 必填"; usage; exit 1; }
[[ -f "${GATEWAY_YAML}" ]] || { echo "错误: 网关 yaml 不存在: ${GATEWAY_YAML}"; exit 1; }
[[ -f "${PG_MANIFEST}" ]] || { echo "错误: PG manifest 不存在: ${PG_MANIFEST}"; exit 1; }

# ---------- 阶段 1：kubeconfig + 集群可达 ----------
if [[ -z "${KUBECONFIG_PATH}" && -f /root/.kube/config ]]; then
    KUBECONFIG_PATH=/root/.kube/config
fi
if [[ -n "${KUBECONFIG_PATH}" ]]; then
    [[ -f "${KUBECONFIG_PATH}" ]] || { echo "错误: kubeconfig 不存在: ${KUBECONFIG_PATH}"; exit 1; }
    export KUBECONFIG="${KUBECONFIG_PATH}"
fi
run kubectl cluster-info >/dev/null || { echo "错误: 集群不可达，检查 kubeconfig"; exit 1; }
log "集群可达"

# ---------- 阶段 1.5：命名空间（后续 secret/gateway 依赖） ----------
if kubectl get ns "${NAMESPACE}" >/dev/null 2>&1; then
    log "ns ${NAMESPACE} 已存在，跳过"
else
    run kubectl create ns "${NAMESPACE}"
fi

# ---------- 阶段 1.6：PostgreSQL（hub 与 keycloak 的硬依赖） ----------
# hub chart 不带 PG，10-postgres.yaml 已挪到本目录自包含；镜像按 --registry 替换。
pg_phase() {
    # PG_IMAGE_TAG 含 / 即完整引用（已含仓库 host 或 project），不再拼 REGISTRY
    local pg_ref="${PG_IMAGE_TAG}"
    [[ "${pg_ref}" == */* ]] || pg_ref="${REGISTRY}/${pg_ref}"
    log "阶段 1.6：PostgreSQL（镜像 ${pg_ref}）"
    local pg_tmp
    pg_tmp="$(mktemp)"
    sed -e "s#__PG_IMAGE__#${pg_ref}#g" \
        -e "s#__PULL_SECRET__#${PULL_SECRET}#g" "${PG_MANIFEST}" > "${pg_tmp}"
    # Pod 创建时快照 SA 的 imagePullSecrets，之后 patch 不影响存量 Pod；
    # PG manifest 已显式声明凭据，此处 patch 前置仅为 chart 未声明时的兜底。
    run kubectl -n "${NAMESPACE}" patch sa default \
        -p "{\"imagePullSecrets\":[{\"name\":\"${PULL_SECRET}\"}]}" \
        || warn "default SA patch 失败（凭据已存在时可忽略）"
    run kubectl apply -f "${pg_tmp}"
    if [[ "${DRY_RUN}" -ne 1 ]]; then
        log "等待 PostgreSQL Ready（hub/keycloak 依赖）"
        kubectl -n "${NAMESPACE}" rollout status deploy/postgres --timeout=180s \
            || warn "PG 未在 180s 内 Ready，后续 hub/keycloak 可能 CrashLoop"
    fi
    rm -f "${pg_tmp}"
}
pg_phase

ensure_secret() {  # ensure_secret <name> <type> [kubectl create secret 参数...]
                   # 声明式收敛：期望内容与集群不一致即替换（create --dry-run 输出后 apply），
                   # 证书重新生成后重跑部署即生效——幂等对象是 secret 内容而非名字
    local name="$1" type="$2"; shift 2
    if [[ "${DRY_RUN}" -eq 1 ]]; then
        echo "[dry-run] kubectl create secret ${type} ${name} -n ${NAMESPACE} $* --dry-run=client -o yaml | kubectl apply -f -"
    else
        log "收敛 secret ${name} (${type}) 到期望内容（apply 语义）"
        kubectl create secret "${type}" "${name}" -n "${NAMESPACE}" "$@" --dry-run=client -o yaml | kubectl apply -f -
    fi
}

# ---------- 阶段 2：证书 + 4 个正确命名 TLS secret + sdp-ca（复用 deploy-local.sh 接线） ----------
# cert-create.sh 产出 ${component}-server-secret（命名不匹配且不自动 apply），
# 平台 chart 实际期望 console-tls/hub-tls/hub-keycloak-tls（generic 三 key）与 console-ingress-tls（tls 类型）。
# 故此处显式建 4 个正确命名的 secret，不依赖 cert-create.sh 的输出命名。
cert_phase() {
    log "阶段 2：证书与 TLS secret（CERT_DIR=${CERT_DIR}）"
    # 证书目录不存在时生成；cert-create.sh 会创建该目录，CERT_DIR 为固定约定路径，生成后无需重解析
    if [[ ! -d "${CERT_DIR}" ]]; then
        warn "证书目录不存在（${CERT_DIR}），运行 cert-create.sh 生成"
        [[ -f "${CERT_SCRIPT}" ]] && bash "${CERT_SCRIPT}" "${NAMESPACE}" || { echo "错误: 证书生成失败"; exit 1; }
    fi
    # 证书文件缺失才生成（避免每次重跑都换新 CA，使既有集群 secret 失效）
    local need_gen=0
    for f in ca.crt console.crt console.key hub.crt hub.key hub-keycloak-http.crt hub-keycloak-http.key; do
        [[ -f "${CERT_DIR}/${f}" ]] || { need_gen=1; break; }
    done
    if [[ "${need_gen}" -eq 1 ]]; then
        log "证书缺失，运行 cert-create.sh"
        [[ -f "${CERT_SCRIPT}" ]] || { echo "错误: 未找到 ${CERT_SCRIPT}"; exit 1; }
        run bash "${CERT_SCRIPT}" "${NAMESPACE}"
    fi
    for f in ca.crt console.crt console.key hub.crt hub.key hub-keycloak-http.crt hub-keycloak-http.key; do
        [[ -f "${CERT_DIR}/${f}" ]] || { echo "错误: ${CERT_DIR} 缺 ${f}"; exit 1; }
    done
    ensure_secret console-ingress-tls tls \
        --cert="${CERT_DIR}/console.crt" --key="${CERT_DIR}/console.key"
    ensure_secret console-tls generic \
        --from-file=ca.crt="${CERT_DIR}/ca.crt" \
        --from-file=server.crt="${CERT_DIR}/console.crt" \
        --from-file=server.key="${CERT_DIR}/console.key"
    ensure_secret hub-tls generic \
        --from-file=ca.crt="${CERT_DIR}/ca.crt" \
        --from-file=server.crt="${CERT_DIR}/hub.crt" \
        --from-file=server.key="${CERT_DIR}/hub.key"
    ensure_secret hub-keycloak-tls generic \
        --from-file=ca.crt="${CERT_DIR}/ca.crt" \
        --from-file=tls.crt="${CERT_DIR}/hub-keycloak-http.crt" \
        --from-file=tls.key="${CERT_DIR}/hub-keycloak-http.key"
    # sdp-ca：hub 挂 /etc/sdp-ca/ca.crt 信任自签证书（auth.trustedCASecret 开启时）
    ensure_secret sdp-ca generic --from-file=ca.crt="${CERT_DIR}/ca.crt"
}
cert_phase

# ---------- 阶段 3：平台入口网关（Gateway API，CCE Envoy Gateway 插件） ----------
log "阶段 3：应用平台入口网关（${GATEWAY_YAML}）"
run kubectl apply -f "${GATEWAY_YAML}" --validate=false

# ---------- 阶段 4：Envoy proxy 资源预检（T6） ----------
# CCE「Envoy Gateway」插件默认给 proxy 每副本 request 8 核×2 副本，8 核节点 CPU 不足导致 Gateway PROGRAMMED=False。
# 持久修复优先走 EnvoyProxy CR（EG 原生、会 reconcile 进 Deployment）；无 CR 时打印手动命令并继续。
envoy_preflight() {
    log "阶段 4：Envoy Gateway proxy 资源预检（T6）"
    local eg_ns eg_ep
    eg_ep=$(kubectl get envoyproxy -A -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)
    eg_ns=$(kubectl get envoyproxy -A -o jsonpath='{.items[0].metadata.namespace}' 2>/dev/null || true)
    if [[ -n "${eg_ep}" && -n "${eg_ns}" ]]; then
        log "发现 EnvoyProxy ${eg_ns}/${eg_ep}，收敛 proxy 资源 requests 至 500m/512Mi"
        run kubectl -n "${eg_ns}" patch envoyproxy "${eg_ep}" --type=merge \
            -p '{"spec":{"provider":{"kubernetes":{"envoyDeployment":{"pod":{"resources":{"requests":{"cpu":"500m","memory":"512Mi"}}}}}}}}' \
            || warn "EnvoyProxy patch 失败，见下方手动命令"
        return 0
    fi
    # CCE 官方插件不暴露 EnvoyProxy CR，配置在 kube-system/envoy-gateway-config 的
    # envoy-gateway.yaml 里（envoyDeployment.container.resources.requests 默认 8000m）。
    # 收敛到 500m/512Mi，否则 8 核节点上 proxy 副本 Insufficient cpu、Gateway 无法 PROGRAMMED。
    if kubectl -n kube-system get cm envoy-gateway-config >/dev/null 2>&1; then
        log "发现 CCE EG configmap，收敛 envoy proxy requests 至 500m/512Mi"
        local eg_cm_tmp
        eg_cm_tmp=$(mktemp)
        kubectl -n kube-system get cm envoy-gateway-config -o json > "${eg_cm_tmp}"
        python3 - "${eg_cm_tmp}" <<'PYCODE' || { warn "EG configmap 收敛失败，保留原配置"; rm -f "${eg_cm_tmp}"; return 0; }
import json, sys
p = sys.argv[1]
with open(p) as f:
    d = json.load(f)
raw = d["data"]["envoy-gateway.yaml"]
lines = raw.splitlines(keepends=True)
in_envoy = False
in_req = False
done = 0
for i, line in enumerate(lines):
    if "envoyDeployment:" in line:
        in_envoy = True
    if in_envoy and line.strip() == "requests:":
        in_req = True
        continue
    if in_req and line.strip().startswith("cpu:"):
        indent = line[:len(line)-len(line.lstrip())]
        lines[i] = indent + "cpu: 500m\n"
        done += 1
    elif in_req and line.strip().startswith("memory:"):
        indent = line[:len(line)-len(line.lstrip())]
        lines[i] = indent + "memory: 512Mi\n"
        done += 1
        in_req = False
        in_envoy = False
if done != 2:
    sys.exit("expected 2 resource fields, got %d" % done)
d["data"]["envoy-gateway.yaml"] = "".join(lines)
with open(p, "w") as f:
    json.dump(d, f)
PYCODE
        run kubectl -n kube-system replace -f "${eg_cm_tmp}" || warn "EG configmap replace 失败"
        rm -f "${eg_cm_tmp}"
        run kubectl -n kube-system rollout restart deploy/envoy-gateway || warn "EG controller 重启失败"
        return 0
    fi
    warn "未找到 EnvoyProxy CR 或 CCE EG configmap，无法自动收敛 envoy proxy 资源。"
}
envoy_preflight

# ---------- 阶段 5：默认 StorageClass 预检（T9） ----------
# hub-artifacts PVC 依赖默认 SC（chart 的 artifact.storageClassName 留空时）；CCE 无默认 SC 须显式设。
storageclass_preflight() {
    log "阶段 5：默认 StorageClass 预检（T9）"
    local def
    def=$(kubectl get sc -o jsonpath='{.items[*].metadata.annotations.storageclass\.kubernetes\.io/is-default-class}' 2>/dev/null | tr ' ' '\n' | grep -c '^true$' || true)
    if [[ "${def:-0}" -gt 0 ]]; then
        log "已存在默认 StorageClass，跳过"
        return 0
    fi
    if ! kubectl get sc "${STORAGE_CLASS}" >/dev/null 2>&1; then
        warn "未找到 StorageClass '${STORAGE_CLASS}'，无法设为默认；hub-artifacts PVC 将 Pending"
        warn "  解决：云控制台创建默认 SC，或部署时 --set artifact.storageClassName=<sc>（run.sh 透传 helm --set）"
        return 0
    fi
    log "无默认 StorageClass，将 '${STORAGE_CLASS}' 设为默认（hub-artifacts PVC 依赖默认 SC）"
    run kubectl patch storageclass "${STORAGE_CLASS}" \
        -p '{"metadata":{"annotations":{"storageclass.kubernetes.io/is-default-class":"true"}}}'
}
storageclass_preflight

# ---------- 阶段 6：推送镜像并 helm 安装（委托 run.sh） ----------
# run.sh 已支持 --keycloak-image / --rollout-pull-secret 透传；helm 用 upgrade --install（幂等，re-run 不报 release 已存在）。
deploy_phase() {
    log "阶段 6：推送镜像并 helm 安装（委托 run.sh）"
    local keycloak_img="${KEYCLOAK_IMAGE:-${REGISTRY}/keycloak}"
    local args=(--registry "${REGISTRY}" --keycloak-image "${keycloak_img}" --runtime "${RUNTIME}" \
        --rollout-pull-secret "${PULL_SECRET}")
    [[ -n "${KUBECONFIG_PATH}" ]] && args+=(--kubeconfig "${KUBECONFIG_PATH}")
    [[ "${DRY_RUN}" -eq 1 ]] && args+=(--dry-run)
    run bash "${SCRIPT_DIR}/run.sh" "${args[@]}"
}
deploy_phase

# ---------- 阶段 6.5：runner 工作命名空间拉取凭据 ----------
# runner 安装的 chart 会创建 sdp-run 命名空间；其中 canary pod 用 default SA，
# 私有 registry 场景需挂拉取凭据，否则 ErrImagePull 401。凭据名单一来源 ${PULL_SECRET}。
if [[ "${DRY_RUN}" -ne 1 ]] && kubectl get ns sdp-run >/dev/null 2>&1; then
    log "阶段 6.5：sdp-run default SA 挂拉取凭据"
    kubectl -n sdp-run patch sa default \
        -p "{\"imagePullSecrets\":[{\"name\":\"${PULL_SECRET}\"}]}" \
        || warn "sdp-run default SA patch 失败"
fi

# ---------- 阶段 7：可选 e2e-smoke 验收 ----------
if [[ "${VERIFY}" -eq 1 ]]; then
    log "阶段 7：e2e-smoke 验收（BASE 默认走网关对外地址）"
    smoke="${SCRIPT_DIR}/e2e-smoke.sh"
    if [[ -f "${smoke}" ]]; then
        run env BASE="${E2E_BASE}" bash "${smoke}"
    else
        warn "未找到 e2e-smoke.sh，跳过验收"
    fi
fi

log "部署流程结束"

# ---------- 入口域名解析提示（脚本不写 DNS/hosts） ----------
# 根治 = 云内网 DNS（private zone 把入口域名指到网关 ELB）；在此之前，入口域名的
# 消费方（跳板机 / 本机浏览器等客户端）用 hosts 方案。Envoy 按 SNI 路由，直连
# ELB IP 会 TLS reset，必须保留域名。ELB 地址自动取自 sdp-gateway status。
if [[ "${DRY_RUN}" -ne 1 ]]; then
    elb_ip="$(kubectl get gateway sdp-gateway -n sdp-workflow -o jsonpath='{.status.addresses[0].value}' 2>/dev/null || true)"
    if [[ -n "${elb_ip}" ]]; then
        log "入口域名解析（临时方案：在访问入口域名的客户端上执行以下幂等命令；根治=内网 DNS）："
        log "  grep -q ' www.sdpworkflow.com\$' /etc/hosts || echo '${elb_ip} www.sdpworkflow.com harbor.sdpworkflow.com' >> /etc/hosts"
    else
        warn "未取到 sdp-gateway 地址（status.addresses），入口域名 hosts 命令需手工填 ELB IP"
    fi
fi
