# prod-deplyment — 生产环境部署脚手架

面向云上生产节点的**构建环境就绪脚本**：在目标节点上安装/核验构建三组件交付包（hub / runner / console）所需的全部工具链。脚本均幂等，可重复执行；`--check-only` 只核验不安装。

## 脚本清单

| 脚本 | 目标 OS | 说明 |
| --- | --- | --- |
| `centos-stream-9-64bit-env.sh` | CentOS Stream 9 (x86_64) | 通用 ECS 节点：docker + containerd 路线 |
| `hce-2.0-64bit-env.sh` | Huawei Cloud EulerOS 2.0 (x86_64) | **CCE 托管 K8s 节点**：复用宿主 containerd，走 nerdctl + buildkitd 路线（禁装 docker / containerd.io，会与 CCE 托管 containerd.service 冲突） |
| `hce-2.0-64bit-deploy.sh` | Huawei Cloud EulerOS 2.0 (x86_64) | **SDP 平台一键部署（依赖 harbor）**：工具检查 → ns/secrets（幂等）→ postgresql → hub/console/runner（组件包）；网关/DNS/验证不在职责内 |
| `deploy-without-harbor.sh` | 任意云 K8s（外部 OCI registry） | **SDP 平台一键部署（无需 harbor）**：证书+4 TLS secret+sdp-ca → 平台网关 → Envoy proxy 资源收敛 → 默认 SC 预检 → 委托 run.sh 把组件包直推任意 OCI registry（如 SWR）并 helm 安装；镜像不必事先入 harbor。拉取凭据经 `--pull-secret` 配置（默认 `default-secret`，留空=公开仓库）；`--pg-image` 接受相对 `--registry` 的 `name:tag` 或完整镜像地址 |
| `run.sh` | —— | 部署运行入口（组件包 → 推镜像 → helm install）；`deploy-without-harbor.sh` 的前置/推送/安装委托对象。组件包兼容新旧两种命名：新格式 `{组件}_{版本}_{架构}_{时间戳}.tar.gz` 与旧格式 `software-distribution-platform-<组件>-<版本>.tar.gz`；同组件同版本多架构并存时须 `--arch amd64\|arm64` 指定；`--harbor-node-access` 可在部署前为每节点建立 registry 可达性 |
| `harbor-ca-trust.yaml` | —— | 节点侧 harbor 镜像拉取可达性模板（DaemonSet）：每节点幂等写 `/etc/hosts`（域名→网关 IP）与 `certs.d/<host>/hosts.toml`（`skip_verify=true`）；不落 CA、不改 `config.toml`、不重启 containerd（热更新）。由 `run.sh --harbor-node-access` 渲染占位符后 apply，真源同 pytest 内嵌模板 |
| `stock-images.sh` | 任意（nerdctl/docker） | **第三方镜像备货**：把 chart 依赖的非本仓产出镜像备入 `REGISTRY_ADDR/REGISTRY_PROJECT`。三个来源：keycloak 优先 env 仓根 `public-images/` 离线 tar（缺失才回退 pull quay.io）；postgres 走离线 tar（`PG_TAR`，缺省同在 `public-images/`）；`--only tars` 把 `public-images/` 全量 tar load 后按文件名还原引用重打 tag 推送——bitnamilegacy/\* 等"归档仓库"镜像的离线备货主路径，不依赖 docker.io/bitnamilegacy 可达性。前置=目标 registry 已登录（`${DOCKER_CONFIG:-$HOME/.docker}/config.json` 有凭据）。tar 命名约定与 public-images 目录说明见脚本头注释 |

### E2E 验证与云上验收 gate

云上验证脚本（页面级 E2E / 协调冒烟 / `gate-cloud.sh` 验收编排 / 后台执行辅助）真源统一在 [`../test/`](../test/README.md)，本地 kind 与云上节点跑同一份，自动探测环境；用法、前置条件与两层 E2E 边界说明见该目录 README。

### 环境清理脚本（云上节点直跑，与部署/验收同源）

默认仅做**可逆卸载**（保留命名空间与 PVC 数据，可重新部署恢复）；加 `--delete-namespace` / `--delete-pvc` 才触碰不可逆数据。每条删除前默认把各命名空间 manifest 备份到 `.cleanup-backup/`（节点本地目录，`--no-backup` 跳过）。均支持 `--dry-run` 预览、`--kubeconfig` 指定。

| 脚本 | 清理范围 |
| --- | --- |
| `cleanup-sdp-platform.sh` | `sdp-workflow` 下 hub/console/runner/postgresql 四个 release（hub 卸载连带 keycloak）+ `sdp-gateway` 网关与全部 HTTPRoute（释放 CCE ELB）；可选 `--delete-crds` 删集群级平台 CRD、`--delete-namespace`/`--delete-pvc` 删 ns 与数据 |
| `cleanup-nginx-canary.sh` | 两个 `nginx-canary` release（sdp-run / sdp-workflow）+ sdp-run 内 runner 动态创建的灰度遗留（Rollout / `nginx-canary-canary` Deploy / `nginx-canary-sdp` Svc / taskrun job）；可选 `--delete-namespace`/`--delete-pvc` |
| `cleanup-harbor.sh` | `harbor` release + `harbor-gateway` 网关/路由 + `harbor-tls` secret + kube-system 的 `harbor-ca-trust` DaemonSet（节点 registry 可达性）；registry PVC 设了 `resourcePolicy: keep`，需 `--delete-pvc`/`--delete-namespace` 才清数据 |

> 不触碰 `envoy-gateway` GatewayClass（CCE 托管插件，删除即破坏插件）。清理顺序建议：先 nginx 与平台，最后 harbor。

前提：平台已部署（`hce-2.0-64bit-deploy.sh`）、`nginx-canary` stable 已入 harbor 并 helm 部署（见 example 仓 `nginx-canary/`）。

## 网关与入口（云上约束）

- 云上统一使用 CCE 官方「Envoy Gateway」插件（GatewayClass `envoy-gateway`），插件按 Gateway listeners 自动创建独享型 ELB；**不装社区版 Envoy Gateway**——自建 EG 数据面 svc 为 ClusterIP，云上无 MetalLB，无法对外暴露。
- 网关 yaml：`gateway-harbor-cce.yaml`（harbor ELB）、`gateway-sdp-cce.yaml`（平台 ELB，https listener=443）。
- 内网 DNS：`harbor.sdpworkflow.com`、`www.sdpworkflow.com` 分别指向两个 ELB IP。

## harbor 自签 CA 与节点镜像拉取可达性

> 不走 harbor 时本节整体不适用：若改用 `deploy-without-harbor.sh`（镜像直推 SWR 等外部 registry），节点拉取的是云厂商 registry 或公网镜像，无需信任 harbor 自签 CA；同时只需 `gateway-sdp-cce.yaml`（平台 ELB），`gateway-harbor-cce.yaml` 与 `harbor.sdpworkflow.com` 的内网 DNS 均无需配置。

节点拉 harbor 镜像有两个障碍：节点宿主机 DNS 无 `harbor.sdpworkflow.com` 记录（NXDOMAIN），且 harbor 用自签 CA。这取决于**拉镜像的节点**而非 harbor 所在位置，固定 harbor 节点不能消除。现状方案为每节点 DaemonSet（`harbor-ca-trust`，`run.sh --harbor-node-access` 渲染 apply）：① `/etc/hosts` 写域名→网关 svc ClusterIP（Envoy 按 SNI 路由，直连 IP 返回 000，故保留域名）；② `certs.d/<host>/hosts.toml` 用 `skip_verify=true` 跳过自签校验。containerd v2 已废弃 `config.toml` 的 `insecure_skip_verify`/`registry.mirrors`（仅 `hosts.toml` 生效），且 `hosts.toml` 支持热更新——不落 CA、不改 `config.toml`、不重启 containerd，新节点纳管即由 DaemonSet 收敛，无启动竞态。根治优先级：

1. **正规 CA + 内网 DNS**（推荐根治）：网关 TLS 终结处换节点已信任的证书，内网 DNS 配好域名记录，节点侧零改动。
2. **节点池初始化脚本 / 自定义镜像**：把 hosts 映射与 CA 固化进节点池"安装后执行脚本"。
3. **DaemonSet 客户端覆盖**（现状）：每节点幂等收敛，已消除新节点竞态。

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
