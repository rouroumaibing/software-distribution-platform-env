# test — 验证脚本（环境无关，本地 kind 与云上节点共跑一份）

环境无关的真实验证脚本统一放本目录，脚本内自动探测环境（kubeconfig / 网关入口 / target / 凭据 / 破坏性权限），不设按环境分叉的 wrapper。新增验证类脚本进本目录，勿在 `local-kind-dev/` 或 `prod-deplyment/` 下另起副本。

## 脚本清单

| 脚本 | 覆盖范围 |
| --- | --- |
| `e2e-smoke.sh` | 全页面 API 契约冒烟（PASS=15） |
| `e2e-cancel-rerun.sh` | 取消/重跑定向验证（PASS=11） |
| `e2e-canary.sh` | canary 真流量验收：release 流水线 → Rollout 步进 → 50% 暂停窗口合成流量采样 → 权重快照回流 → 100% 收口 |
| `e2e-example-release.sh` | example 软件经 SDP API 单 stable 镜像直发验收 |
| `e2e-coordination.sh` | 协调框架 HA 冒烟（claim 三态 / 并发占坑 / master 接管 / report 角色协议 / sweep 超时）；环境前置脚本，见下 |
| `gate-cloud.sh` | 云上验收 gate：把四个页面级 E2E 串成一条可复现验收流 |
| `run-bg.sh` / `stop-bg.sh` | 后台执行辅助（长命令脱离 + 日志轮询 / 停止） |

## 两层 E2E 的边界

页面级 E2E（smoke / cancel-rerun / canary / example）验业务 API 契约；`e2e-coordination.sh` 验 hub 多副本协调的正确性（依赖 >=2 副本 + coordination 已启用，且会强杀 master pod），属环境前置。故 coordination 不纳入 `gate-cloud.sh` 的串行编排。云上节点跑 coordination 时默认只读、不强杀；`--setup` 升副本需 `--allow-mutate`、强杀测试需 `--with-disruptive` 显式开启。

## 云上验收 gate：`gate-cloud.sh`

按 `smoke → cancel-rerun → canary → example` 串行（前者是后者的前置，不可换序），每步 stdout/stderr `tee` 到 `gate-evidence/<UTC>/<script>.log`。判定**只认结尾 `RESULT: PASS=n FAIL=m` 行，不能只看退出码**（smoke / cancel-rerun 恒返回 0）：FAIL>0、无 RESULT 行或脚本非 0 退出即停，汇总写入同目录 `summary.txt`（步骤 / BASE / RESULT / 退出码 / 镜像 tag / 时间）。脚本只编排，不重写断言、不部署、不清理。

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
