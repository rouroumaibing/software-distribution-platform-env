#!/bin/bash
# 平台大版本发布打包（env 仓发布入口）：
#   下载/更新三仓代码（hub / runner / console）→ 逐仓调用 build/<comp>/build.sh（小脚本）
#   → 收集三组件交付包 → 合成大版本聚合包 sdp_<version>_<arch>_<北京时间秒级时间戳>.tar.gz
# 版本号与交付包命名规范：docs 仓 software-distribution-platform-docs shared/VERSIONING.md（权威）
# 依赖：git / go / pnpm / docker|nerdctl（至少其一）；工具链版本要求见 docs 仓 shared/BUILD-TOOLCHAIN.md
# 用法: ./release.sh <version> [--amd64|--arm64] [--ref <git-ref>] [--workdir <dir>] [--repos-dir <dir>]
#   version    大版本号（SemVer 语法，如 26.12.0；v 前缀兼容、进包名前剥掉）
#   --ref      三仓 checkout 的 git ref（tag 或分支），默认 main；正式发布应指向 release tag（如 v26.12.0）
#   --workdir  代码与产物工作目录，默认 <脚本目录>/output；代码副本落 output/repos/，产物直接落 output/
#   --repos-dir 使用已有本地仓（不 fetch / 不 checkout，ref 由使用者自行管理；用于本地迭代出包）
set -ex

SCRIPT_DIR=$(cd "$(dirname "${0}")"; pwd)
REPO_BASE="https://github.com/rouroumaibing"
# 仓全名:build.sh 短名（短名同时是交付包名前缀，见 shared/VERSIONING.md）
COMPONENTS=(
    "software-distribution-platform-hub:hub"
    "software-distribution-platform-runner:runner"
    "software-distribution-platform-console:console"
)

function usage(){
    cat <<EOF
用法: $(basename "${0}") <version> [--amd64|--arm64] [--ref <git-ref>] [--workdir <dir>] [--repos-dir <dir>]
  version     大版本号（必填，SemVer 语法，如 26.12.0）
  --amd64     构建 x86_64（amd64）交付包（默认）
  --arm64     构建 arm64 交付包
  --ref       三仓 checkout 的 git ref，默认 main；正式发布应指向 release tag（如 v26.12.0）
  --workdir   代码与产物工作目录，默认 <脚本目录>/output（代码副本在 repos/，产物直接落本目录）
  --repos-dir 使用已有本地仓出包（不 fetch / 不 checkout，ref 自行管理）
EOF
}

# ----- 入参解析 -----
version=""
arch=amd64
ref="main"
workdir="${SCRIPT_DIR}/output"
repos_dir=""
while [ $# -gt 0 ]; do
    case "$1" in
        --amd64|--x86) arch=amd64 ;;
        --arm64|--arm) arch=arm64 ;;
        --ref) ref="$2"; shift ;;
        --workdir) workdir="$2"; shift ;;
        --repos-dir) repos_dir="$2"; shift ;;
        -h|--help) usage; exit 0 ;;
        *) if [ -z "${version}" ]; then
               version="$1"
           else
               echo "ERROR: 多余的入参 '${1}'" >&2
               usage >&2
               exit 1
           fi ;;
    esac
    shift
done
if [ -z "${version}" ]; then
    echo "ERROR: 缺少必填入参 <version>" >&2
    usage >&2
    exit 1
fi

# ----- 前置检查 -----
function require_cmd(){
    command -v "$1" >/dev/null 2>&1 || {
        echo "ERROR: 缺少命令 '${1}'（工具链要求见 docs 仓 shared/BUILD-TOOLCHAIN.md）" >&2
        exit 1
    }
}
require_cmd git
require_cmd go
require_cmd pnpm
if ! command -v docker >/dev/null 2>&1 && ! command -v nerdctl >/dev/null 2>&1; then
    echo "ERROR: 缺少 docker 或 nerdctl（镜像构建必需其一）" >&2
    exit 1
fi
# 校验和工具跨平台：Linux sha256sum / macOS shasum
if command -v sha256sum >/dev/null 2>&1; then
    SHACMD="sha256sum"
else
    SHACMD="shasum -a 256"
fi

# ----- 聚合包身份 -----
# 版本身份 = SemVer 字符串；制品身份 = 完整文件名（含架构与北京时间秒级时间戳）
pkgVersion=${version#v}
buildStamp=$(TZ=Asia/Shanghai date +%Y%m%d%H%M%S)
releaseName="sdp_${pkgVersion}_${arch}_${buildStamp}.tar.gz"
staging="${workdir}"
# 每次执行清空整个工作目录（产物 + repos/ 代码副本），从零重建
rm -rf "${staging}"
mkdir -p "${staging}/repos"

# ----- 下载/定位代码 + 逐仓构建 -----
for entry in "${COMPONENTS[@]}"; do
    repo=${entry%%:*}
    short=${entry##*:}
    dest="${repos_dir:-${staging}/repos}/${repo}"
    if [ -n "${repos_dir}" ]; then
        [ -d "${dest}" ] || { echo "ERROR: --repos-dir 下不存在仓库目录 ${dest}" >&2; exit 1; }
        echo "== 使用本地仓（不 fetch / 不 checkout，ref 自行管理）: ${dest} =="
    else
        if [ -d "${dest}/.git" ]; then
            git -C "${dest}" fetch --all --tags --prune
        else
            mkdir -p "${staging}/repos"
            git clone "${REPO_BASE}/${repo}.git" "${dest}"
        fi
        git -C "${dest}" rev-parse --verify --quiet "${ref}^{commit}" >/dev/null || {
            echo "ERROR: ref '${ref}' 不存在于 ${repo}（正式发布应指向 release tag，如 v${version}）" >&2
            exit 1
        }
        git -C "${dest}" checkout -f "${ref}"
    fi
    echo "== 构建 ${short} (${arch}) =="
    ( cd "${dest}" && bash "build/${short}/build.sh" "${version}" "--${arch}" )
    # 同版本可能存在多次构建的历史包，取最新一份进聚合包
    pkg=$(ls -t "${dest}/output/${short}_${pkgVersion}_${arch}_"*.tar.gz | head -1)
    [ -f "${pkg}" ] || { echo "ERROR: 未找到 ${short} 交付包（模式 ${short}_${pkgVersion}_${arch}_*.tar.gz）" >&2; exit 1; }
    cp "${pkg}" "${staging}/"
done

# ----- 校验和 + 合成大版本聚合包 -----
( cd "${staging}" && ${SHACMD} hub_*.tar.gz runner_*.tar.gz console_*.tar.gz > SHA256SUMS.txt )
( cd "${staging}" && COPYFILE_DISABLE=1 tar --exclude '._*' --exclude '.DS_Store' -zcvf "${releaseName}" hub_*.tar.gz runner_*.tar.gz console_*.tar.gz SHA256SUMS.txt )
echo "== 大版本聚合包: ${staging}/${releaseName} =="
cat "${staging}/SHA256SUMS.txt"
