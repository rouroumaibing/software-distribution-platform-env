# prod-deplyment — 生产环境部署脚手架

面向云上生产节点的**构建环境就绪脚本**：在目标节点上安装/核验构建三组件交付包（hub / runner / console）所需的全部工具链。脚本均幂等，可重复执行；`--check-only` 只核验不安装。

## 脚本清单

| 脚本 | 目标 OS | 说明 |
| --- | --- | --- |
| `centos-stream-9-64bit-env.sh` | CentOS Stream 9 (x86_64) | 通用 ECS 节点：docker + containerd 路线 |
| `hce-2.0-64bit-env.sh` | Huawei Cloud EulerOS 2.0 (x86_64) | **CCE 托管 K8s 节点**：复用宿主 containerd，走 nerdctl + buildkitd 路线（禁装 docker / containerd.io，会与 CCE 托管 containerd.service 冲突） |
| `hce-2.0-64bit-deploy.sh` | Huawei Cloud EulerOS 2.0 (x86_64) | **SDP 平台一键部署（依赖 harbor）**：工具检查 → ns/secrets（幂等）→ postgresql → hub/console/runner（组件包）；网关/DNS/验证不在职责内 |
| `deploy-without-harbor.sh` | 任意云 K8s（外部 OCI registry） | **SDP 平台一键部署（无需 harbor）**：证书+4 TLS secret+sdp-ca → 平台网关 → Envoy proxy 资源收敛 → 默认 SC 预检 → 委托 run.sh 把组件包直推任意 OCI registry（如 SWR）并 helm 安装；镜像不必事先入 harbor。拉取凭据经 `--pull-secret` 配置（默认 `default-secret`，留空=公开仓库）；`--pg-image` 接受相对 `--registry` 的 `name:tag` 或完整镜像地址 |
| `run.sh` | —— | 部署运行入口（组件包 → 推镜像 → helm install）；`deploy-without-harbor.sh` 的前置/推送/安装委托对象 |

### E2E 验证脚本（云上节点直跑）

云上验证脚本（认证/取数全部脚本内动态完成，一条命令直跑；脚本真源在本目录）：

| 脚本 | 覆盖范围 |
| --- | --- |
| `e2e-smoke.sh` | 全页面 API 契约冒烟（PASS=15） |
| `e2e-cancel-rerun.sh` | 取消/重跑定向验证（PASS=11） |
| `e2e-canary.sh` | canary 真流量验收：release 流水线 → Rollout 步进 → 50% 暂停窗口合成流量采样 → 权重快照回流 → 100% 收口 |
| `e2e-example-release.sh` | example 软件经 SDP API 单 stable 镜像直发验收 |
| `../test/e2e-coordination.sh` | 协调框架 HA 冒烟（claim 三态 / 并发占坑 / master 接管 / report 角色协议 / sweep 超时）；本地与云上共用一份，自动探测环境 |

协调冒烟脚本真源在 `../test/`，不在本目录——它与上述四个页面级 E2E 分属不同层：前者验 hub 多副本协调的正确性（依赖 >=2 副本 + coordination 已启用，且会强杀 master pod），是环境前置；后者验业务 API 契约。故不纳入 `gate-cloud.sh` 的串行编排。云上节点跑时默认只读、不强杀；`--setup` 升副本需 `--allow-mutate`、强杀测试需 `--with-disruptive` 显式开启。

#### 云上验收 gate：`gate-cloud.sh`

把四个脚本串成一条可复现的验收 gate：按 `smoke → cancel-rerun → canary → example` 串行（前者是后者的前置，不可换序），每步 stdout/stderr `tee` 到 `gate-evidence/<UTC>/<script>.log`。判定**只认结尾 `RESULT: PASS=n FAIL=m` 行，不能只看退出码**（smoke / cancel-rerun 恒返回 0）：FAIL>0、无 RESULT 行或脚本非 0 退出即停，汇总写入同目录 `summary.txt`（步骤 / BASE / RESULT / 退出码 / 镜像 tag / 时间）。脚本只编排，不重写断言、不部署、不清理。

前置条件：

- 平台已部署、Runner online（`GET /targets` 有 online 项），且执行节点能访问 `BASE`（预检探活 `${BASE}/targets`）。
- `TOKEN` 可由环境变量注入；留空时依赖 Keycloak password grant（`KC_ISSUER/KC_CLIENT/KC_USER/KC_PASS` 可覆盖），预检会先换取一次确认获取能力。
- 仅 `canary` / `example` 需要 `kubectl` 与可读的 `KUBECONFIG`（默认 `/root/.kube/config`），以及 SWR 上的 stable / canary 镜像；预检按需检查，单项演练可跳过。

用法与覆盖项：

```bash
./gate-cloud.sh                          # 全量四步
./gate-cloud.sh --only=smoke             # 单项演练
./gate-cloud.sh --only=canary,example    # 指定多步
BASE=https://www.sdpworkflow.com/api/v1 \
STABLE_IMG=swr.cn-north-4.myhuaweicloud.com/sdp-20261022/nginx-canary:v0.0.1 \
CANARY_IMG=swr.cn-north-4.myhuaweicloud.com/sdp-20261022/nginx-canary:v0.0.2 \
./gate-cloud.sh --only=canary
```

可覆盖环境变量：`BASE`、`TOKEN`、`KUBECONFIG`、`STABLE_IMG`、`CANARY_IMG`（另含 `KC_ISSUER/KC_CLIENT/KC_USER/KC_PASS`、`CURL`）；canary/example 另支持 `SAMPLE_IMAGE`（流量采样 pod 镜像，离线环境覆盖为私有 registry 地址）与 `REPLICAS`（复位/灰度基线副本数）。认证与断言骨架（token 换取 / `req` / `jqf` / `ok` / `bad` / `CURL`）抽在 `e2e-common.sh`，四个脚本 `source` 共享；smoke 保留自己的计数版 `req`（覆盖 common 定义）。

### 环境清理脚本（云上节点直跑，与部署/验收同源）

默认仅做**可逆卸载**（保留命名空间与 PVC 数据，可重新部署恢复）；加 `--delete-namespace` / `--delete-pvc` 才触碰不可逆数据。每条删除前默认把各命名空间 manifest 备份到 `.cleanup-backup/`（节点本地目录，`--no-backup` 跳过）。均支持 `--dry-run` 预览、`--kubeconfig` 指定。

| 脚本 | 清理范围 |
| --- | --- |
| `cleanup-sdp-platform.sh` | `sdp-workflow` 下 hub/console/runner/postgresql 四个 release（hub 卸载连带 keycloak）+ `sdp-gateway` 网关与全部 HTTPRoute（释放 CCE ELB）；可选 `--delete-crds` 删集群级平台 CRD、`--delete-namespace`/`--delete-pvc` 删 ns 与数据 |
| `cleanup-nginx-canary.sh` | 两个 `nginx-canary` release（sdp-run / sdp-workflow）+ sdp-run 内 runner 动态创建的灰度遗留（Rollout / `nginx-canary-canary` Deploy / `nginx-canary-sdp` Svc / taskrun job）；可选 `--delete-namespace`/`--delete-pvc` |
| `cleanup-harbor.sh` | `harbor` release + `harbor-gateway` 网关/路由 + `harbor-tls` secret + kube-system 的 `harbor-ca-trust` DaemonSet（节点 CA 分发）；registry PVC 设了 `resourcePolicy: keep`，需 `--delete-pvc`/`--delete-namespace` 才清数据 |

> 不触碰 `envoy-gateway` GatewayClass（CCE 托管插件，删除即破坏插件）。清理顺序建议：先 nginx 与平台，最后 harbor。

前提：平台已部署（`hce-2.0-64bit-deploy.sh`）、`nginx-canary` stable 已入 harbor 并 helm 部署（见 example 仓 `nginx-canary/`）。

## 网关与入口（云上约束）

- 云上统一使用 CCE 官方「Envoy Gateway」插件（GatewayClass `envoy-gateway`），插件按 Gateway listeners 自动创建独享型 ELB；**不装社区版 Envoy Gateway**——自建 EG 数据面 svc 为 ClusterIP，云上无 MetalLB，无法对外暴露。
- 网关 yaml：`gateway-harbor-cce.yaml`（harbor ELB）、`gateway-sdp-cce.yaml`（平台 ELB，https listener=443）；自建版备份在 `gw-backup-2026-10-19/`。
- 内网 DNS：`harbor.sdpworkflow.com`、`www.sdpworkflow.com` 分别指向两个 ELB IP。

## harbor 自签 CA 与节点分发

> 不走 harbor 时本节整体不适用：若改用 `deploy-without-harbor.sh`（镜像直推 SWR 等外部 registry），节点拉取的是云厂商 registry 或公网镜像，无需信任 harbor 自签 CA；同时只需 `gateway-sdp-cce.yaml`（平台 ELB），`gateway-harbor-cce.yaml` 与 `harbor.sdpworkflow.com` 的内网 DNS 均无需配置。

节点拉 harbor 镜像要求信任 harbor 的自签 CA（根 CA 见 `cert-build/certs/`），这取决于**拉镜像的节点**而非 harbor 所在位置，固定 harbor 节点不能消除该要求。现状方案为 privileged DaemonSet（`harbor-ca-trust`）向所有节点分发 CA 并重启 containerd，缺陷是新节点存在启动竞态。后续根治优先级：

1. **正规 CA 证书**（推荐根治）：网关 TLS 终结处替换为节点已信任的证书（云上托管证书 / 企业 CA 签发），节点无需任何分发。
2. **CCE 节点池初始化脚本 / 自定义镜像**：把 CA 安装固化进节点池"安装后执行脚本"，新节点纳管即带 CA，无竞态。
3. **DaemonSet 分发**（现状）：可用但需接受新节点启动竞态。

## 镜像构建工具链要求（containerd 路线）

三组件镜像由各仓 `build/<comp>/build.sh` 构建；nerdctl / buildkitd 的版本要求与构建脚本行为要点统一见 docs 仓 [`shared/BUILD-TOOLCHAIN.md`](https://github.com/rouroumaibing/software-distribution-platform-docs/blob/main/shared/BUILD-TOOLCHAIN.md)。

## buildkitd registry mirrors

buildkitd 读取默认配置 `/etc/buildkit/buildkitd.toml`。docker.io 直连不通的环境（如华为云内网节点）需在此配置 registry mirrors，env 脚本会自动写入：

```toml
[registry."docker.io"]
  mirrors = ["https://docker.1panel.live", "https://dockerproxy.net", "https://docker.m.daocloud.io", "https://docker.1ms.run"]
```

> 注意：buildkitd **启动时**读取该文件；若 buildkitd 已在运行，写入后需 `pkill -x buildkitd` 让 build.sh 下次构建时重新拉起才能生效。

## 构建工作日志

按日期记录在 [`log/`](../log/) 下（如 `log/2026-10-19-cloud-install.md`、`log/2026-10-19-hce2.0-build-env.md`、`log/2026-10-19-cloud-deploy.md`）。
