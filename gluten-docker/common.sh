#!/bin/bash
# Licensed to the Apache Software Foundation (ASF) under one or more
# contributor license agreements.  See the NOTICE file distributed with
# this work for additional information regarding copyright ownership.
# The ASF licenses this file to You under the Apache License, Version 2.0
# (the "License"); you may not use this file except in compliance with
# the License.  You may obtain a copy of the License at
#
#    http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.
# 方案一各脚本（build.sh、verify.sh、merge.sh）的公共部分：路径、架构对照表、容器参数。
#
# 路径都从本文件的位置推导，换机器不需要改脚本；需要时用环境变量覆盖：
#   GLUTEN_DIR        arm64 的源码目录，即仓库本身（默认：gluten-docker 的上一级）
#   GLUTEN_AMD64_DIR  amd64 的源码目录，即仓库的 worktree（默认：仓库同级的 gluten-amd64）
#   GLUTEN_LOG_DIR    日志目录（默认：仓库同级的 gluten-build-logs）
#   GLUTEN_DIST_DIR   产物目录（默认：仓库同级的 gluten-dist）
#
# 要兼容 macOS 自带的 bash 3.2，写脚本时注意三点：
#   1. 不用关联数组、mapfile 等特性；数组赋值和嵌套引号的写法保持简单，3.2 的解析器处理不了
#      ${arr[@]+"${arr[@]}"} 这类写法。
#   2. 双引号里 $变量 后面紧跟中文或全角字符时，3.2 会把多字节字符算进变量名（报 unbound variable），
#      这种位置一律写 ${变量}。
#   3. bash -n 遇到文件末尾的语法错误时退出码仍是 0，检查语法要看有没有错误输出。

KIT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
GLUTEN_DIR="${GLUTEN_DIR:-$(cd "$KIT_DIR/.." && pwd -P)}"
GLUTEN_PARENT="$(cd "$GLUTEN_DIR/.." && pwd -P)"
GLUTEN_AMD64_DIR="${GLUTEN_AMD64_DIR:-$GLUTEN_PARENT/gluten-amd64}"
GLUTEN_LOG_DIR="${GLUTEN_LOG_DIR:-$GLUTEN_PARENT/gluten-build-logs}"
GLUTEN_DIST_DIR="${GLUTEN_DIST_DIR:-$GLUTEN_PARENT/gluten-dist}"

log() { printf '[%s] %s\n' "$(date '+%H:%M:%S')" "$*"; }
die() { log "错误: $*" >&2; exit 1; }
# duration <开始时刻的 date +%s>
duration() { local d=$(( $(date +%s) - $1 )); printf '%dm%02ds' $((d / 60)) $((d % 60)); }

require_docker() {
    docker info >/dev/null 2>&1 || die "连不上 Docker daemon，先启动 Docker Desktop。"
}

# arch_info <arm64|amd64> <platform|image|src|jar_arch>
# jar_arch 是 Java 的 os.arch 写法，jar 的文件名和 jar 里的原生库目录（linux/<jar_arch>/）都用它。
arch_info() {
    case "$1,$2" in
        arm64,platform) echo linux/arm64 ;;
        arm64,image) echo gluten-jdk8:glibc2.28 ;;
        arm64,src) echo "$GLUTEN_DIR" ;;
        arm64,jar_arch) echo aarch64 ;;
        amd64,platform) echo linux/amd64 ;;
        amd64,image) echo gluten-jdk8:glibc2.28-amd64 ;;
        amd64,src) echo "$GLUTEN_AMD64_DIR" ;;
        amd64,jar_arch) echo amd64 ;;
        *) return 1 ;;
    esac
}

valid_arch() {
    case "$1" in arm64|amd64) return 0 ;; esac
    return 1
}

# built_jar <arch>：该架构 package/target 下的 bundle jar；没有则输出为空。
built_jar() {
    local src jar_arch f
    src=$(arch_info "$1" src)
    jar_arch=$(arch_info "$1" jar_arch)
    for f in "$src"/package/target/gluten-velox-bundle-spark*-linux_"$jar_arch"-*.jar; do
        if [ -f "$f" ]; then
            echo "$f"
            return 0
        fi
    done
    return 0
}

# merged_jar：产物目录下的 multiarch jar；没有则输出为空。
merged_jar() {
    local f
    for f in "$GLUTEN_DIST_DIR"/gluten-velox-bundle-spark*-linux-multiarch-*.jar; do
        if [ -f "$f" ]; then
            echo "$f"
            return 0
        fi
    done
    return 0
}

# docker_run_args <arch> [额外的 docker run 参数...]
# 把 docker run 的公共参数放进数组 RUN_ARGS：架构、源码目录挂载到 /gluten、Maven 本地仓库和镜像配置。
# ~/.m2 只挂 repository 子目录：如果在 ~/.m2 的挂载里再嵌套 settings.xml 的挂载，Docker 会在宿主机的
# ~/.m2 下留下一个 0 字节的 settings.xml。
docker_run_args() {
    local arch=$1 platform src
    shift
    platform=$(arch_info "$arch" platform)
    src=$(arch_info "$arch" src)
    RUN_ARGS=(--platform "$platform"
        -v "$src:/gluten"
        -v "$HOME/.m2/repository:/root/.m2/repository"
        -v "$KIT_DIR/maven-settings.xml:/root/.m2/settings.xml:ro")
    if [ "$arch" = amd64 ]; then
        # worktree 的 .git 是指向主仓库绝对路径的文件，按同样的路径把主仓库的 .git 挂进来（只读），
        # 容器内 git 才读得到提交号；构建信息 gluten-build-info.properties 要记录它。
        RUN_ARGS+=(-v "$GLUTEN_DIR/.git:$GLUTEN_DIR/.git:ro")
    fi
    RUN_ARGS+=("$@")
}

vm_mem_mib() { docker info --format '{{.MemTotal}}' 2>/dev/null | awk '{printf "%d", $1 / 1048576}'; }
vm_cpus() { docker info --format '{{.NCPU}}' 2>/dev/null; }

# default_threads <arch>
# 默认并行度。README 4.2 的实测：Velox 编译时 arm64 约 1.8 GiB 一个线程，amd64 走 Rosetta 约 2.3 GiB。
# 这里按 2 GiB、3 GiB 一个线程估算，并给虚拟机里的其他容器留 6 GiB。
default_threads() {
    local mem cpus per n
    mem=$(vm_mem_mib)
    cpus=$(vm_cpus)
    if [ "$1" = amd64 ]; then per=3072; else per=2048; fi
    n=$(( (mem - 6144) / per ))
    if [ "$n" -lt 2 ]; then n=2; fi
    if [ "$n" -gt "$cpus" ]; then n=$cpus; fi
    echo "$n"
}

# is_network_failure <日志文件>
# 失败是不是网络原因。只有网络错误值得原样重试（README 4.4）；编译、配置错误重试也不会变。
is_network_failure() {
    tail -n 400 "$1" | grep -qiE \
        'could not resolve host|connection (refused|reset|timed out)|connect timed out|operation (has )?timed out|read timed out|recv failure|send failure|end of file from server|curl: \([0-9]+\)|unexpected eof|early eof|rpc failed|unable to access|failed to connect|network is unreachable|temporarily unavailable|could not transfer artifact|returned error: 5[0-9][0-9]|service unavailable|rate limit|download failed|failed to download'
}
