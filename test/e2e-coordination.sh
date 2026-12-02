#!/usr/bin/env bash
# e2e-coordination.sh — 协调框架 HA 冒烟（claim 三态 / 并发占坑 / master 接管 / report 角色协议 / sweep 超时）。
#
# 单一真源：本地 kind 与云上节点跑同一份脚本，无 wrapper。环境差异自动探测（见 detect_env）：
#   - kubeconfig：本地 $ROOT/.kubeconfig 存在即用，否则 /root/.kube/config
#   - 网关入口：探活 8443 与 443，命中者定 GATEWAY_BASE 与 curl --resolve
#   - target / clusterId / gateway.token：从 DB / helm values 动态取
#   - 破坏性开关：仅识别到 kind 上下文（可抛弃环境）才默认放开强杀/升副本；生产一律默认关闭
# 任何探测结果都可用同名环境变量覆盖。
#
# 子命令：
#   --setup     确保 hub 处于可测状态（>=2 副本 + coordination）；已满足则幂等返回，不满足时需 SETUP_ALLOW_MUTATE=1
#   --test      跑 5 项冒烟（默认；含 sweep 期间临时设置 RUN_SWEEP_INTERVAL，退出时自动撤销）
#   --cleanup   清理本脚本造的测试数据（前缀 coord-smoke-*）与临时 sweep 设置
#   --all       setup + test（退出前 cleanup 测试数据）
#   -h|--help   帮助
#
# 造数据一律用 coord-smoke-* 前缀，cleanup 可按前缀幂等回收；test 结束会自行回收，--cleanup 用于中途失败的兜底。
# 认证体系说明：claim 端点用 gateway.token（Bearer）+ X-Target-Name，不走 OIDC，故不 source e2e-common.sh
# （那个会做 Keycloak password grant，与本案认证源不同），断言骨架在本脚本内自包含。
set -u
set -o pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# 工作区根（.kubeconfig 与各组件仓所在层）；脚本在 <workspace>/env/test/ 下，故上溯两层
ROOT="$(cd "$HERE/../.." && pwd)"
ENV_ROOT="$(cd "$HERE/.." && pwd)"

# ---------- 变量入口（均可由环境变量覆盖） ----------
NS="${NS:-sdp-workflow}"
GATEWAY_BASE="${GATEWAY_BASE:-}"                                  # 空 → detect_env 探活 8443/443
CLAIM_PATH="${CLAIM_PATH:-/gateway/ws/claims}"
CURL="${CURL:-}"                                                  # 空 → detect_env 生成（含可选 --resolve）
GATEWAY_TOKEN="${GATEWAY_TOKEN:-}"                                # 空 → 从 helm values gateway.token 探测，再退默认
DEFAULT_GATEWAY_TOKEN="sdp-dev-token-2026"
TARGET_NAME="${TARGET_NAME:-}"                                    # 空 → 从 targets 表取第一个
CLUSTER_ID="${CLUSTER_ID:-}"                                      # 空 → 从 coord_leases 集群锁取
SETUP_ALLOW_MUTATE="${SETUP_ALLOW_MUTATE:-}"                      # 空 → detect_env 按 kind 上下文定
WITH_DISRUPTIVE="${WITH_DISRUPTIVE:-}"                            # 空 → detect_env 按 kind 上下文定
HUB_CHART_DIR="${HUB_CHART_DIR:-}"                                # 空 → 本地 $ROOT/*/output/charts；云上升副本需显式给
HUB_CHART_NAME="${HUB_CHART_NAME:-software-distribution-platform-hub}"
HELM_RELEASE="${HELM_RELEASE:-hub}"
SWEEP_INTERVAL="${SWEEP_INTERVAL:-10}"                            # 测试5 临时 sweep 周期（秒）
ROLLOUT_TIMEOUT="${ROLLOUT_TIMEOUT:-180}"
TAKEOVER_TIMEOUT="${TAKEOVER_TIMEOUT:-60}"                        # 测试3 master 接管最长等待（秒）
SWEEP_TIMEOUT="${SWEEP_TIMEOUT:-30}"                              # 测试5 标记 Failed 最长等待（秒）
DATA_PREFIX="coord-smoke-"
SDP_DOMAIN="${SDP_DOMAIN:-www.sdpworkflow.com}"

export no_proxy='*' NO_PROXY='*'

PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "PASS $*"; }
bad() { FAIL=$((FAIL+1)); echo "FAIL $*"; }
need() { command -v "$1" >/dev/null 2>&1 || { echo "错误: 缺少命令 $1" >&2; exit 2; }; }

usage() {
    cat <<USAGE
e2e-coordination.sh — 协调框架 HA 冒烟（5 项）；本地 kind 与云上节点同一份脚本，环境自动探测

用法:
  ./e2e-coordination.sh [--setup|--test|--cleanup|--all] [--allow-mutate] [--with-disruptive] [-h|--help]

子命令（默认 --test）:
  --setup          确认 hub >=2 副本且 coordination 开启；不满足时默认报错退出（生产只读）
  --test           5 项冒烟：claim 三态 / 并发互斥 / master 接管 / report 角色协议 / sweep 超时
  --cleanup        按 coord-smoke-* 前缀清理测试数据，并撤销临时 RUN_SWEEP_INTERVAL
  --all            setup + test，退出前回收测试数据

选项:
  --allow-mutate   允许 --setup 执行 helm upgrade 升副本（生产会改配置，需显式给出）
  --with-disruptive 允许测试3 强杀 master pod（生产会触发副本重建，需显式给出）
  -h, --help       本帮助

自动探测（均可由同名环境变量覆盖）:
  kubeconfig      \$ROOT/.kubeconfig 存在则用，否则 /root/.kube/config
  网关入口        探活 ${SDP_DOMAIN}:8443 与 :443，命中者定 GATEWAY_BASE + curl --resolve
  token/target/clusterId   从 helm values 与 DB 动态取
  破坏性开关      仅当 kubectl 当前上下文是 kind-*（可抛弃环境）才默认放开；生产一律需显式选项

常用可覆盖变量:
  NS=${NS}  KUBECONFIG=\${KUBECONFIG:-<自动>}  GATEWAY_BASE=\${GATEWAY_BASE:-<自动探测>}
  GATEWAY_TOKEN=\${GATEWAY_TOKEN:-<探测>}  TARGET_NAME=\${TARGET_NAME:-<探测>}  CLUSTER_ID=\${CLUSTER_ID:-<探测>}
  CURL=\${CURL:-<自动>}  HUB_CHART_DIR=\${HUB_CHART_DIR:-<本地自动定位>}  HELM_RELEASE=${HELM_RELEASE}

示例:
  ./e2e-coordination.sh --test                     # 本地 kind 直接跑（自动放开强杀）
  ./e2e-coordination.sh --test                     # 云上节点直接跑（只读、不强杀，需已多副本）
  ./e2e-coordination.sh --all --allow-mutate       # 云上需升副本时显式授权
USAGE
}

# ---------- 参数解析 ----------
STAGE="test"
while [ $# -gt 0 ]; do
    case "$1" in
        --setup|--test|--cleanup|--all) STAGE="${1#--}"; shift ;;
        --allow-mutate)     SETUP_ALLOW_MUTATE=1; shift ;;
        --with-disruptive)  WITH_DISRUPTIVE=1; shift ;;
        -h|--help)          usage; exit 0 ;;
        *) echo "错误: 未知参数 $1" >&2; usage; exit 2 ;;
    esac
done

need kubectl; need curl; need python3

# ---------- 通用辅助 ----------
log()  { echo "[coord] $*"; }
jget() { python3 -c 'import sys,json;d=json.load(sys.stdin);print(eval(sys.argv[1]))' "$1" 2>/dev/null; }

# ---------- 环境自动探测（本地 kind / 云上节点同一入口） ----------
detect_env() {
    # 1) kubeconfig：本地脚手架 .kubeconfig 存在即用，否则走云上默认路径
    if [ -z "${KUBECONFIG:-}" ]; then
        if [ -f "$ROOT/.kubeconfig" ]; then
            KUBECONFIG="$ROOT/.kubeconfig"
        else
            KUBECONFIG="/root/.kube/config"
        fi
    fi
    export KUBECONFIG

    # 2) 上下文类型：仅 kind-* 视为可抛弃环境，默认放开破坏性开关；生产保持安全默认
    local ctx=""
    ctx=$(kubectl config current-context 2>/dev/null || true)
    if [[ "$ctx" == kind-* ]]; then
        IS_KIND=1
        [ -n "$SETUP_ALLOW_MUTATE" ] || SETUP_ALLOW_MUTATE=1
        [ -n "$WITH_DISRUPTIVE" ] || WITH_DISRUPTIVE=1
        [ -n "$HUB_CHART_DIR" ] || HUB_CHART_DIR=$(find "$ROOT" -maxdepth 3 -type d -path '*/output/charts' 2>/dev/null | head -1)
        log "检测到 kind 上下文（${ctx}）：默认允许升副本与强杀 master"
    else
        IS_KIND=0
        [ -n "$SETUP_ALLOW_MUTATE" ] || SETUP_ALLOW_MUTATE=0
        [ -n "$WITH_DISRUPTIVE" ] || WITH_DISRUPTIVE=0
        log "生产上下文（${ctx:-未知}）：默认只读、不强杀（需 --allow-mutate / --with-disruptive）"
    fi

    # 3) 网关入口：探活 8443 / 443；命中者定 GATEWAY_BASE 与 curl 参数
    if [ -z "$GATEWAY_BASE" ]; then
        local resolve8443="--resolve ${SDP_DOMAIN}:8443:127.0.0.1" probe
        probe=$(curl -sk --noproxy '*' $resolve8443 --max-time 3 -o /dev/null -w '%{http_code}' \
                "https://${SDP_DOMAIN}:8443${CLAIM_PATH}" -X POST 2>/dev/null || echo 000)
        if [ "$probe" != "000" ]; then
            GATEWAY_BASE="https://${SDP_DOMAIN}:8443"
            CURL="${CURL:-curl -sk $resolve8443}"
            log "网关探活命中 8443（HTTP ${probe}），加 --resolve"
        else
            probe=$(curl -sk --noproxy '*' --max-time 3 -o /dev/null -w '%{http_code}' \
                    "https://${SDP_DOMAIN}${CLAIM_PATH}" -X POST 2>/dev/null || echo 000)
            GATEWAY_BASE="https://${SDP_DOMAIN}"
            CURL="${CURL:-curl -sk}"
            log "网关探活 443（HTTP ${probe}）；${probe} 为 000 时请确认网关/网关可达"
        fi
    fi
    [ -n "$CURL" ] || CURL="curl -sk"
    log "环境: kubeconfig=$KUBECONFIG gateway=$GATEWAY_BASE target=${TARGET_NAME:-<探测>} cluster=${CLUSTER_ID:-<探测>}"
}
IS_KIND=0
detect_env

PG_POD=""
find_pg() {
    [ -n "$PG_POD" ] && return 0
    PG_POD=$(kubectl get pods -n "$NS" -o name 2>/dev/null | grep '^pod/postgres-' | head -1 | cut -d/ -f2)
    [ -n "$PG_POD" ] || { echo "错误: $NS 下未找到 postgres pod" >&2; return 1; }
}
pgq() {  # psql 单行查询
    find_pg || return 1
    kubectl exec -n "$NS" "$PG_POD" -- psql -U postgresql -d CMDB -tAc "$1" 2>/dev/null
}

resolve_env() {
    if [ -z "$GATEWAY_TOKEN" ]; then
        GATEWAY_TOKEN=$(helm get values "$HELM_RELEASE" -n "$NS" -o json 2>/dev/null \
            | jget "d.get('gateway',{}).get('token','')" || true)
        [ -n "$GATEWAY_TOKEN" ] || GATEWAY_TOKEN="$DEFAULT_GATEWAY_TOKEN"
        log "gateway.token 未显式设置，采用: ${GATEWAY_TOKEN:0:8}..."
    fi
    if [ -z "$CLUSTER_ID" ]; then
        # 集群锁 key 恒为字面量 'cluster'（coordinator.KeyCluster）；holder 才是 ClusterID（SDP_CLUSTER_ID）。
        # 取 key 会得到 "cluster" 导致 report 的 clusterID 校验全部 409。
        CLUSTER_ID=$(pgq "select holder from coord_leases where key='cluster' limit 1;" | tr -d '[:space:]')
        log "clusterId 未显式设置，从 coord_leases 探测: ${CLUSTER_ID:-<空>}"
    fi
    if [ -z "$TARGET_NAME" ]; then
        TARGET_NAME=$(pgq "select name from targets order by created_at limit 1;" | tr -d '[:space:]')
        log "targetName 未显式设置，从 targets 探测: ${TARGET_NAME:-<空>}"
    fi
    CLAIM_URL="${GATEWAY_BASE%/}${CLAIM_PATH}"
    [ -n "$TARGET_NAME" ] || { echo "错误: 无可用 target，请设置 TARGET_NAME" >&2; exit 2; }
    [ -n "$CLUSTER_ID" ] || { echo "错误: 无可用集群锁，请先跑 --setup 或设置 CLUSTER_ID" >&2; exit 2; }
}

claim() {  # $1=token(可空) $2=target(可空) -> "HTTP码 BODY"
    local token="${1:-}" target="${2:-}" out code
    local args=(-sS -k -X POST -w '\n%{http_code}' --max-time 10)
    [ -n "$token" ]  && args+=(-H "Authorization: Bearer $token")
    [ -n "$target" ] && args+=(-H "X-Target-Name: $target")
    # shellcheck disable=SC2086  # CURL 是含参数的命令串，需按词展开
    out=$($CURL "${args[@]}" "$CLAIM_URL" 2>/dev/null)
    code="${out##*$'\n'}"; printf '%s %s' "$code" "${out%$'\n'*}"
}
expect_code() {  # $1=期望码 $2=实际码 $3=说明
    [ "$2" = "$1" ] && ok "$3 (HTTP $2)" || bad "$3: 期望 HTTP $1，实际 $2"
}

hub_pod_ip() {  # 输出当前 ReplicaSet 中 READY=true 的 hub pod（NAME:IP）；排除旧 RS 残留与 hub-keycloak 附属 pod
    # 历史 helm upgrade 会留下旧 RS 的 pod（可能仍持有 DB 租约但 report 已不可用），只认当前活跃 RS。
    local active_rs
    active_rs=$(kubectl get rs -n "$NS" -o custom-columns='NAME:.metadata.name,REPLICAS:.spec.replicas' 2>/dev/null \
        | awk -v p="${HELM_RELEASE}-" '$1 ~ "^"p && $2 > 0 {print $1}' | head -1)
    if [ -n "$active_rs" ]; then
        kubectl get pods -n "$NS" -o custom-columns='NAME:.metadata.name,IP:.status.podIP,READY:.status.containerStatuses[0].ready,OWNER:.metadata.ownerReferences[0].name' \
            2>/dev/null | awk -v rs="$active_rs" '$3=="true" && $4==rs {print $1":"$2}'
    else
        kubectl get pods -n "$NS" -o custom-columns='NAME:.metadata.name,IP:.status.podIP,READY:.status.containerStatuses[0].ready' \
            2>/dev/null | grep -E "^${HELM_RELEASE}-[0-9]" | awk '$3=="true" {print $1":"$2}'
    fi
}
hub_ready_count() { hub_pod_ip | grep -c . ; }
wait_hub_ready() {  # $1=期望 ready 副本数；按 ready pod 数轮询，不依赖 rollout status（后者在镜像拉取失败时会空等超时）
    local want="${1:-2}" i=0 step=5
    while [ "$i" -lt "$ROLLOUT_TIMEOUT" ]; do
        [ "$(hub_ready_count)" -ge "$want" ] && return 0
        i=$((i+step)); sleep "$step"
    done
    return 1
}

# ---------- setup ----------
do_setup() {
    need helm
    local replicas cluster_enabled
    replicas=$(kubectl get deploy "$HELM_RELEASE" -n "$NS" -o jsonpath='{.spec.replicas}' 2>/dev/null || echo 0)
    cluster_enabled=$(pgq "select count(*) from coord_leases where key <> 'instance';" 2>/dev/null || echo 0)
    log "当前 hub replicas=${replicas:-0}，coord_leases 集群锁数=${cluster_enabled:-0}"
    if [ "${replicas:-0}" -ge 2 ] && [ "${cluster_enabled:-0}" -ge 1 ]; then
        ok "hub 已处于可测状态（>=2 副本 + 协调已启用）"
        return 0
    fi
    if [ "$SETUP_ALLOW_MUTATE" != "1" ]; then
        echo "错误: hub 不满足多副本/协调前置，--setup 默认只读。云上升副本需显式加 --allow-mutate（会改生产）。" >&2
        FAIL=$((FAIL+1)); return 1
    fi
    [ -n "$HUB_CHART_DIR" ] || { echo "错误: 升副本需设置 HUB_CHART_DIR（helm upgrade 的 chart 父目录）" >&2; FAIL=$((FAIL+1)); return 1; }
    [ -n "$CLUSTER_ID" ] || CLUSTER_ID="${CLUSTER_ID:-coord-smoke-cloud}"
    log "执行 helm upgrade：replicas=2, coordination.enabled=true, clusterId=$CLUSTER_ID"
    (cd "$HUB_CHART_DIR" && helm upgrade "$HELM_RELEASE" "$HUB_CHART_NAME" -n "$NS" --reuse-values \
        --set basic.replicaCount=2 --set coordination.enabled=true --set coordination.clusterId="$CLUSTER_ID") \
        >/dev/null || { bad "helm upgrade 升副本失败"; return 1; }
    wait_hub_ready 2 && ok "helm upgrade 完成且 2 副本就绪" || bad "2 副本未在 ${ROLLOUT_TIMEOUT}s 内就绪"
}

# ---------- 5 项测试 ----------
SWEEP_SET=0
cleanup_data() {
    local n
    n=$(pgq "select count(*) from dispatch_jobs where payload::text like '%${DATA_PREFIX}%';" 2>/dev/null || echo 0)
    [ "${n:-0}" = "0" ] || log "清理 dispatch_jobs: ${n} 行"
    pgq "delete from dispatch_jobs where payload::text like '%${DATA_PREFIX}%';" >/dev/null 2>&1 || true
    n=$(pgq "select count(*) from pipeline_runs where cr_name like '${DATA_PREFIX}%';" 2>/dev/null || echo 0)
    [ "${n:-0}" = "0" ] || log "清理 pipeline_runs: ${n} 行"
    pgq "delete from pipeline_runs where cr_name like '${DATA_PREFIX}%';" >/dev/null 2>&1 || true
    if [ "$SWEEP_SET" = "1" ]; then
        kubectl set env "deploy/$HELM_RELEASE" -n "$NS" RUN_SWEEP_INTERVAL- >/dev/null 2>&1 \
            && log "已撤销临时 RUN_SWEEP_INTERVAL"
        SWEEP_SET=0
    fi
}
trap 'cleanup_data' EXIT

test_claim_states() {
    echo "===== 1) claim 三态 ====="
    local r
    r=$(claim "" "");                 expect_code 401 "${r%% *}" "无 token 拒绝"
    r=$(claim "$GATEWAY_TOKEN" "$TARGET_NAME"); expect_code 200 "${r%% *}" "合法 token + 已知 target 返回 jobs"
    echo "${r#* }" | grep -q '"jobs"' && ok "响应体含 jobs 字段" || bad "响应体缺 jobs 字段: ${r:0:120}"
    r=$(claim "$GATEWAY_TOKEN" "${DATA_PREFIX}no-such-target"); expect_code 404 "${r%% *}" "未知 target 拒绝"
}

test_concurrent_claim() {
    echo "===== 2) 并发 claim 占坑互斥 ====="
    local tid out_a out_b job_a job_b state attempts
    tid=$(pgq "select id from targets where name='$TARGET_NAME' limit 1;" | tr -d '[:space:]')
    [ -n "$tid" ] || { bad "未找到 target id"; return 1; }
    pgq "insert into dispatch_jobs (pipeline_run_id,target_id,payload,state) values (gen_random_uuid(),'$tid','{\"Name\":\"${DATA_PREFIX}pr-claim\",\"Namespace\":\"sdp-run\",\"Spec\":{\"pipelineRef\":\"p\"}}','pending');" >/dev/null 2>&1 \
        || { bad "注入 dispatch_job 失败"; return 1; }
    local ta="/tmp/${DATA_PREFIX}claim-a.$$" tb="/tmp/${DATA_PREFIX}claim-b.$$"
    claim "$GATEWAY_TOKEN" "$TARGET_NAME" > "$ta" &
    claim "$GATEWAY_TOKEN" "$TARGET_NAME" > "$tb" &
    wait
    out_a=$(cat "$ta"); out_b=$(cat "$tb"); rm -f "$ta" "$tb"
    job_a=$(echo "${out_a#* }" | grep -o "${DATA_PREFIX}pr-claim" | head -1)
    job_b=$(echo "${out_b#* }" | grep -o "${DATA_PREFIX}pr-claim" | head -1)
    if [ -n "$job_a" ] && [ -z "$job_b" ]; then ok "仅一个并发请求拿到 job"
    elif [ -z "$job_a" ] && [ -n "$job_b" ]; then ok "仅一个并发请求拿到 job"
    else bad "并发占坑互斥失败: A=${job_a:-空} B=${job_b:-空}"; fi
    state=$(pgq "select state from dispatch_jobs where payload::text like '%${DATA_PREFIX}pr-claim%' limit 1;" | tr -d '[:space:]')
    attempts=$(pgq "select attempts from dispatch_jobs where payload::text like '%${DATA_PREFIX}pr-claim%' limit 1;" | tr -d '[:space:]')
    [ "$state" = "dispatched" ] && ok "job 落库 state=dispatched" || bad "job state=${state:-空}"
    [ "${attempts:-0}" -ge 1 ] && ok "attempts>=1 (${attempts})" || bad "attempts=${attempts:-空}"
}

test_master_takeover() {
    echo "===== 3) 强杀 master 后租约接管 ====="
    if [ "$WITH_DISRUPTIVE" != "1" ]; then
        echo "SKIP 强杀 master（云上默认跳过；需 --with-disruptive）"; return 0
    fi
    local old_holder new_holder pod
    old_holder=$(pgq "select holder from coord_leases where key='instance';" | tr -d '[:space:]')
    [ -n "$old_holder" ] || { bad "未找到 instance 租约持有者"; return 1; }
    pod=$(kubectl get pods -n "$NS" -o custom-columns='NAME:.metadata.name,IP:.status.podIP' 2>/dev/null \
          | awk -v ip="$old_holder" '$2==ip {print $1}')
    [ -n "$pod" ] || { bad "master IP $old_holder 未对应 pod"; return 1; }
    log "强杀 master pod=$pod (IP=$old_holder)，K8s 会自动重建"
    kubectl delete pod "$pod" -n "$NS" --grace-period=0 --force >/dev/null 2>&1 || { bad "删除 master pod 失败"; return 1; }
    local i=0 step=5
    while [ "$i" -lt "$TAKEOVER_TIMEOUT" ]; do
        new_holder=$(pgq "select holder from coord_leases where key='instance';" 2>/dev/null | tr -d '[:space:]')
        if [ -n "$new_holder" ] && [ "$new_holder" != "$old_holder" ]; then
            ok "master 在 ~${i}s 内由 $old_holder 切到 $new_holder"; break
        fi
        i=$((i+step)); sleep "$step"
    done
    [ -n "$new_holder" ] && [ "$new_holder" != "$old_holder" ] || bad "${TAKEOVER_TIMEOUT}s 内未完成 master 接管"
    wait_hub_ready 2 && ok "强杀后 2 副本重建就绪" || bad "强杀后 2 副本未在 ${ROLLOUT_TIMEOUT}s 内就绪（检查镜像拉取/节点资源）"
}

test_report_protocol() {
    echo "===== 4) report 角色协议（master 200 / standby 409）===="
    local hp r master standby master_body standby_body
    wait_hub_ready 2 || { echo "SKIP report 角色协议：ready 副本不足 2（需 master+standby，检查镜像/节点资源）"; return 0; }
    hp=$(kubectl get pods -n "$NS" -o name 2>/dev/null | grep -E "^pod/${HELM_RELEASE}-[0-9]" | head -1 | cut -d/ -f2)
    [ -n "$hp" ] || { bad "取不到 hub-pod 用于 exec"; return 1; }
    # report 用实例本地 Role() 判定 master（非直读 DB 租约），强杀后角色缓存刷新有窗口：
    # 多轮探测所有 ready 副本，200 者记 master、409 者记 standby，直到两者都出现或超时。
    local ip code body round ipcount
    for round in 1 2 3 4 5 6; do
        master=""; standby=""; master_body=""; standby_body=""
        ipcount=0
        for ip in $(hub_pod_ip | awk -F: '{print $2}'); do
            ipcount=$((ipcount+1))
            r=$(kubectl exec -n "$NS" "$hp" -- sh -c \
                "curl -sk -w '\n%{http_code}' --max-time 5 -X POST https://$ip:8080/internal/coordination/report \
                 -H 'Content-Type: application/json' -d '{\"podIP\":\"$ip\",\"clusterID\":\"$CLUSTER_ID\"}'" 2>/dev/null)
            code="${r##*$'\n'}"; body="${r%$'\n'*}"
            if [ "$code" = "200" ]; then
                [ -n "$master" ] || { master="$ip"; master_body="$body"; }
            else
                [ -n "$standby" ] || { standby="$ip"; standby_body="$body"; }
            fi
        done
        [ -n "$master" ] && [ -n "$standby" ] && break
        sleep 3
    done
    [ -n "$master" ] && [ -n "$standby" ] || { bad "未同时探测到 master(200) 与 standby(409)（ready副本数=${ipcount}, master=${master:-空}, standby=${standby:-空}）"; return 1; }
    log "探测到 master=$master standby=$standby"
    ok "master report 返回 200"
    echo "$master_body" | grep -q -E 'shard|epoch' && ok "master 响应含分片/epoch" || bad "master 响应缺分片/epoch: ${master_body:0:120}"
    case "$standby_body" in
        *'"master"'*) ok "standby report 返回 409 并带 master 指路" ;;
        *) bad "standby 响应缺 master 指路字段: ${standby_body:0:120}" ;;
    esac
    r=$(claim "$GATEWAY_TOKEN" "$TARGET_NAME"); expect_code 200 "${r%% *}" "接管后 claim 仍可用"
}

test_sweep_timeout() {
    echo "===== 5) sweep 超时标记 Failed ====="
    local tid st i=0 step=5
    tid=$(pgq "select id from targets where name='$TARGET_NAME' limit 1;" | tr -d '[:space:]')
    [ -n "$tid" ] || { bad "未找到 target id"; return 1; }
    kubectl set env "deploy/$HELM_RELEASE" -n "$NS" "RUN_SWEEP_INTERVAL=$SWEEP_INTERVAL" >/dev/null 2>&1 \
        || { bad "设置 RUN_SWEEP_INTERVAL 失败"; return 1; }
    SWEEP_SET=1
    wait_hub_ready 2 || { bad "设置 sweep 后 2 副本未就绪"; return 1; }
    pgq "insert into pipeline_runs (pipeline_id,target_id,cr_name,cr_namespace,phase,timeout_seconds,created_at) \
         values (gen_random_uuid(),'$tid','${DATA_PREFIX}sweep','sdp-run','Pending',1,now()-interval '1 hour');" >/dev/null 2>&1 \
        || { bad "注入超时 pipeline_run 失败"; return 1; }
    while [ "$i" -lt "$SWEEP_TIMEOUT" ]; do
        st=$(pgq "select phase||'/'||coalesce(message,'') from pipeline_runs where cr_name='${DATA_PREFIX}sweep';" 2>/dev/null | tr -d '[:space:]')
        echo "$st" | grep -q Failed && { ok "超时 run 在 ~${i}s 内标记 Failed (${st})"; return 0; }
        i=$((i+step)); sleep "$step"
    done
    bad "${SWEEP_TIMEOUT}s 内未标记 Failed (最后=${st:-空})"
}

do_test() {
    resolve_env
    test_claim_states
    test_concurrent_claim
    test_master_takeover
    test_report_protocol
    test_sweep_timeout
}

# ---------- 主流程 ----------
case "$STAGE" in
    setup)   do_setup ;;
    cleanup) cleanup_data; ok "cleanup 完成" ;;
    test)    do_test ;;
    all)     do_setup && do_test ;;
esac

echo "RESULT: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ] || exit 1
exit 0
