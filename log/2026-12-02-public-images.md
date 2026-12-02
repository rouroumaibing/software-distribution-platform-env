# 2026-12-02 离线镜像缓存收口：public-images 单一真源（临时方案盘点 #2/#3 落地）

## 背景

测试进展快照「临时方案盘点」#2：bitnamilegacy 归档镜像 + `allowInsecureImages: true` 旁路——
docker.io/bitnami 归档后镜像全灭，部署依赖归档仓库可达性，归档仓库随时可能消失。
#3：`PG_IMAGE_TAR` 依赖节点本地 tar（/root/sdp/postgres_16-alpine.tar）兜底。

## 落地

- **单一真源**：`public-images/`（env 仓根，已在 .gitignore）。17 个 docker save tar：
  bitnamilegacy/* 9 个（harbor 六件套 + nginx/postgresql/redis）+ envoy 控制面/数据面 +
  kind node + keycloak + postgres + registry + nginx + ubuntu。
  （bitnamilegacy__minio tar 曾短暂并入，因 hub chart 撤 MinIO 后零消费方已删除——
  hub chart values 里残留的 "MinIO" 字样仅为客户自备 S3 兼容存储的注释举例。）
- **local-kind-dev/images 撤销**：17 个 tar 与 public-images 逐一 md5 比对（9 个 SAME + 8 个拷贝后复核一致）后删除目录；
  `load-images.sh` 默认 `IMG_DIR` 改指 `../public-images`；`deploy-local.sh` 缺镜像提示、`kind.yaml` 注释、
  README、env 根 README 同步改指 public-images。
- **stock-images.sh 扩展**（pytest `stock_registry_images` 语义真源）：
  - `--only tars`：`IMAGES_DIR`（缺省 `../public-images`）全量 tar → load → 按文件名还原引用
    （`__`=/、末个 `_`=name:tag 分隔）→ tag 推 `${REGISTRY_ADDR}/${REGISTRY_PROJECT}/<ref>`；
  - keycloak 优先离线 tar（`quay.io__keycloak__keycloak_<ver>.tar`），缺失才回退 pull quay.io；
  - `PG_TAR` 缺省改指 `${IMAGES_DIR}/postgres_16-alpine.tar`。
- 11 个 tar 文件名解析逐一验证输出与既有镜像引用一致；`bash -n` 全过；仓内无 `local-kind-dev/images` 残留引用。

## 效果与边界

- bitnamilegacy/* 部署不再依赖归档仓库可达性：镜像从 public-images 离线备入目标 registry
  （harbor bootstrap / SWR），节点拉取走自家 registry。`harbor/values.yaml` 的
  `bitnamilegacy` repository 与 `allowInsecureImages` 保留——镜像本体仍是 bitnami 签名的归档镜像，
  chart 校验旁路是镜像来源属性，非网络依赖；换 maintained 镜像源 / 仓内 Dockerfile 固化属后续独立改造。
- 首次备货仍需一次性把 public-images/*.tar 传到部署机（scp / 包内携带，后续 release.sh 可考虑聚合）。
