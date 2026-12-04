# software-distribution-platform-env

环境周边依赖清单（可替代）

> 本目录（`software-distribution-platform-env`）收口"平台周边部署脚手架与本地联调基础设施"，
> **不随 hub/runner/console 三仓打包**；各组件 chart 只按名字引用这里的 Gateway 等网关级资源。

## 0. 部署拓扑与入口

本仓承载云上部署的周边依赖；部署入口为 pytest 仓用例。差异项的判定方法与逐项落定结果见 docs 仓 `plans/FIDELITY-KIND-VS-CLOUD-2026-10-09.md`；验收状态见 docs 仓 `plans/STATUS.md`。

| 维度 | cloud（CCE 托管 K8s，部署入口=pytest 仓部署用例） |
| --- | --- |
| 定位 | 里程碑 / 发布前验收 gate；多节点、真 DNS、真证书、真 LB、canary 真流量 |
| 镜像仓库 | 默认集群内自建 harbor（ELB 443 暴露）；也可走部署用例 registry-remote 组合直推外部 OCI registry（如 SWR），此时不需要 harbor 网关与 harbor 内网 DNS |
| 平台入口网关 | CCE 官方「Envoy Gateway」插件（GatewayClass `envoy-gateway`），按 Gateway listener 自动创建独享 ELB，平台 https listener = **443**；Gateway 资源由部署用例幂等 apply |
| EG 插件来源 | 云控制台安装的 CCE 官方插件，不装社区 chart；平台 Gateway 真源=部署用例内嵌模板，harbor 网关真源=本仓 `harbor/harbor-gateway.yaml` |
| DNS | 真内网 DNS：`harbor.sdpworkflow.com` / `www.sdpworkflow.com` 分别指向两个 ELB IP；节点 hosts 固化由部署用例在 Gateway address 就绪后幂等写入 |
| 证书入口 | 自签 CA 经 privileged DaemonSet `harbor-ca-trust`（真源=部署用例内嵌 manifest）分发全节点并重启 containerd，网关 TLS 终结处配 4 个 TLS secret；正规 CA 消除分发为后续项；不装 cert-manager |
| 重建成本 | 部署用例幂等（clean→证书→备货→部署→收敛全链）；节点运维统一走 hub 仓 `scripts/sdp-node-ops.sh`，清理默认可逆（保留 ns/PVC），删数据须显式 `--delete-namespace` / `--delete-pvc` |

### 何时选哪条（决策树）

```
你要做什么？
├─ 发布前验收 / canary 真流量 / 多节点调度与 PV / 真 DNS / 真证书链 / ELB 行为
│   └─ 跑 pytest 仓部署用例（TestCase/ssh/test_deploy_sdp.py，
│       clean→证书→网关→备货→部署→收敛全链，4 组合矩阵）
│       ├─ 节点初始化 / 镜像备货 / 清理：hub 仓 scripts/sdp-node-ops.sh
│       │   （init-hce / init-centos / stock / cleanup-*）
│       └─ 大版本聚合打包：hub 仓 scripts/release.sh
├─ 改代码 / 单元与契约测试：各仓 README 的 start-dev / build / test
└─ 只想搞清历史两套拓扑差在哪
    └─ 读 docs/plans/FIDELITY-KIND-VS-CLOUD-2026-10-09.md
```

> 验证脚本真源统一在本仓 `test/`（页面级 E2E `e2e-smoke/cancel-rerun/canary/example-release`、协调框架 HA 冒烟 `e2e-coordination`、云上验收 gate `gate-cloud.sh`、后台执行辅助 `run-bg/stop-bg`）；脚本内自动探测 kubeconfig / 网关 / target / 破坏性权限，不设按环境分叉的 wrapper。用法与前置条件见 `test/README.md`；新增验证类脚本进 `test/`。结果状态见 docs 仓 `plans/STATUS.md`。

证书生成
- `cert-build/`
  - `cert-create.sh`         统一证书生成器（自签 CA + 各组件 server/client 证书，
                             `kubectl create secret ... --dry-run=client -o yaml` 产物落 `certs/*-server-secret.yaml` / `*-client-secret.yaml`）
  - `self-signed-ca-cert.sh` 底层 openssl 封装（CA 仅生成一次、跨组件共用）
  - 证书链与消费契约见 `docs/shared/CERTIFICATES.md`

离线镜像缓存（单一真源）
- `public-images/`：平台依赖的第三方镜像 docker save 落盘 tar（bitnamilegacy/*、envoy 控制面/数据面、
  kind node、keycloak、postgres、registry、nginx、git/curl/helm/kubectl job 镜像等）。消费方共用同一份：
  消费方为 hub 仓 `scripts/sdp-node-ops.sh stock`（load 后重打 tag 备入目标 registry，云上部署）——
  bitnamilegacy/* 不再依赖 docker.io 归档仓库可达性。tar 命名约定（`__`=/、末个 `_`=name:tag 分隔）
  见 sdp-node-ops.sh stock 执行体头注释；不入库（.gitignore）。

云上部署入口（pytest 仓部署用例 + hub 仓运维脚本）
- 平台部署/验收链路真源 = pytest 仓 `TestCase/ssh/test_deploy_sdp.py`：
  clean→StorageClass 预检→证书 secret→平台网关（控制器探测/安装 + Gateway apply + envoy 资源收敛 + 节点 hosts 固化）→
  harbor（registry-local 组合）→备货→PG→三组件 helm 安装→收敛断言→入口探针，4 组合矩阵。
- hub 仓 `scripts/sdp-node-ops.sh`：节点运维单脚本（init-hce / init-centos / stock / cleanup-harbor / cleanup-canary / cleanup-platform）。
- hub 仓 `scripts/release.sh`：三仓构建 → 大版本聚合包（hub/runner/console 交付包 + SHA256SUMS + scripts/ 附带）。

网关级资源 manifest
- 平台 Gateway 本体真源 = pytest 仓 `TestCase/ssh/test_deploy_sdp.py` 内嵌 `PLATFORM_GATEWAY_YAML_TEMPLATE`；
  Harbor 网关真源 = 本仓 `harbor/harbor-gateway.yaml`。GatewayClass / EnvoyProxy 由 CCE 官方插件托管，
  均不随三仓 chart 分发。

不入库清单（`.gitignore` 节选提示，非穷举：以下为需人工知晓的非显然项；完整忽略规则以根 `.gitignore` 为准，二者非镜像关系）
- `.DS_Store`（macOS 系统文件）
- 第三方 helm chart 二进制：`harbor/*.tgz`（bitnamicharts/harbor 27.0.3）
- 证书生成产物 `cert-build/certs/`：`cert-create.sh` 运行期生成，含 `ca.key` 等私钥，**绝不入库**
- `harbor/harbor-secrets.txt`：harbor 固定密钥记录（CORE_SECRET 等），**绝不入库**，仅本地保存、helm upgrade 时引用
- 外部参考材料：`envoygateway/`（EG 官方命令速查 + examples/ 官方 coffee 示例）、`harbor/harbor-command-guide.txt`（安装/命令笔记，含明文口令；正式 values 以 `harbor/values.yaml` 为准）

在 k8s 中 helm 部署
- envoy gateway（chart 本地 vendor 或从 registry 拉）
- harbor（已落地：集群内 registry，由 pytest 部署用例 `deploy_harbor()` 安装——harbor 先行于平台组件；`cert-create.sh` 组件列表含 harbor，产出 `harbor-server-secret` / `harbor-client-secret` 供集群内消费；网关对外 TLS Secret `harbor-tls` 由用例单独 `create secret tls` 生成）
- keycloak（已集成到 hub chart，随 hub 安装）
- cert-manager：**不安装**，证书自导入

测试 / 开发环境工作负载部署（helm 部署均可）；生产环境必须高可用、非容器
- postgresql
