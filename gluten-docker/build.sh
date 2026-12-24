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
# 方案一的一键构建，步骤与 README 第 2 节的手动命令一致：
#   构建镜像（2.2）→ 准备 amd64 的 worktree（2.3）→ 原生部分（2.5 ①）→ Java 打包（2.5 ②）
#   → 校验产物（2.6）→ 合并 multiarch jar（2.7）
#
# 用法：
#   ./build.sh                   增量构建：保留已有的产物，只重编有变化的部分（README 第 3 节）
#   ./build.sh --full            全量构建：清理源码目录里的构建产物，重新拉取基础镜像，
#                                不用缓存重建构建镜像，然后从头构建
#   ./build.sh --java-only       只重跑 Java/Scala 打包，跳过原生部分
#   ./build.sh --arch=amd64      只构建一个架构：arm64 或 amd64（默认两个都构建，先 arm64 后 amd64）
#   ./build.sh --threads=16      并行编译线程数（默认按 Docker 虚拟机内存推算，见 README 4.2）
#   ./build.sh --enable_s3=ON    对象存储连接器，--enable_gcs、--enable_abfs 同理（默认只开 HDFS）
#   ./build.sh --dry-run         只检查环境、打印将要执行的步骤，不构建也不删除
#
# 环境变量：
#   GLUTEN_JAVA_VERSION=17       用 JDK 17（-Piceberg 或 Spark 4.x 需要）
#   GLUTEN_MVN_EXTRA_ARGS="..."  追加给 Maven 的参数，例如 "-Pceleborn"
#   其余路径的覆盖见 common.sh。
#
# 产物在 GLUTEN_DIST_DIR（默认仓库同级的 gluten-dist/），日志在 GLUTEN_LOG_DIR（同级的 gluten-build-logs/）。
set -euo pipefail

source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/common.sh"

FULL=OFF
JAVA_ONLY=OFF
ARCHES="arm64 amd64"
THREADS=""
ENABLE_S3=OFF
ENABLE_GCS=OFF
ENABLE_ABFS=OFF
DRY_RUN=OFF

usage() { sed -n '/^# 用法：/,/^set -euo pipefail/p' "$0" | sed '$d;s/^# \{0,1\}//'; }

for arg in "$@"; do
    case $arg in
        --full) FULL=ON ;;
        --java-only|--java_only) JAVA_ONLY=ON ;;
        --arch=*) ARCHES="${arg#*=}" ;;
        --threads=*) THREADS="${arg#*=}" ;;
        --enable_s3=*) ENABLE_S3="${arg#*=}" ;;
        --enable_gcs=*) ENABLE_GCS="${arg#*=}" ;;
        --enable_abfs=*) ENABLE_ABFS="${arg#*=}" ;;
        --dry-run|--dry_run) DRY_RUN=ON ;;
        -h|--help) usage; exit 0 ;;
        *) die "不认识的参数: ${arg}。--help 查看用法。" ;;
    esac
done

ARCHES="${ARCHES//,/ }"
for a in $ARCHES; do
    valid_arch "$a" || die "不认识的架构: ${a}（arm64 或 amd64）"
done
if [ "$JAVA_ONLY" = ON ] && [ "$FULL" = ON ]; then
    die "--full 与 --java-only 不能同时使用：--java-only 不构建原生部分。"
fi
if [ "$JAVA_ONLY" = ON ] && { [ "$ENABLE_S3" = ON ] || [ "$ENABLE_GCS" = ON ] || [ "$ENABLE_ABFS" = ON ]; }; then
    log "警告: --java-only 不构建原生部分，--enable_s3 / --enable_gcs / --enable_abfs 不起作用。"
fi

# README 2.5 ①、② 的参数。Spark 和 Hadoop 按生产的 3.4 和 3.2.2。
SPARK_PROFILE="${GLUTEN_SPARK_PROFILE:-spark-3.4}"
HADOOP_VERSION="${GLUTEN_HADOOP_VERSION:-3.2.2}"
NATIVE_FLAGS="--enable_vcpkg=ON --build_arrow=OFF --build_tests=OFF --build_benchmarks=OFF \
--build_examples=OFF --enable_hdfs=ON --enable_s3=$ENABLE_S3 --enable_gcs=$ENABLE_GCS --enable_abfs=$ENABLE_ABFS"
MVN_ARGS="clean package -Pbackends-velox -P$SPARK_PROFILE -Dhadoop.version=$HADOOP_VERSION -DskipTests${GLUTEN_MVN_EXTRA_ARGS:+ $GLUTEN_MVN_EXTRA_ARGS}"

require_docker
MEM_MIB=$(vm_mem_mib)
CPUS=$(vm_cpus)
# 看门狗的上限：给虚拟机里的其他容器和内核留 4 GiB。
WATCHDOG_LIMIT_MIB=$((MEM_MIB - 4096))

# 原生构建的内存下限。README 4.2 建议 18G 以上；--java-only 只有 Maven，占 6G 左右。
NEED_MIB=16384
if [ "$JAVA_ONLY" = ON ]; then NEED_MIB=8192; fi
if [ "$MEM_MIB" -lt "$NEED_MIB" ]; then
    die "Docker 虚拟机内存只有 $((MEM_MIB / 1024)) GiB，构建至少需要 $((NEED_MIB / 1024)) GiB（README 4.2）。
在 Docker Desktop → Settings → Resources → Memory 调大（128G 内存的机器建议 64 GiB），重启 Docker Desktop 后再运行。"
fi

# 同一个架构同时只跑一个构建。
RUNNING=$(docker ps --format '{{.Names}}' | grep -E '^gluten-(arm64|amd64)-(vcpkg|build|mvn)$' || true)
if [ -n "$RUNNING" ]; then
    die "已有构建容器在运行：${RUNNING}。等它结束，或者用 docker rm -f 停掉它再运行。"
fi

has_arch() {
    case " $ARCHES " in
        *" $1 "*) return 0 ;;
    esac
    return 1
}

threads_for() {
    if [ -n "$THREADS" ]; then echo "$THREADS"; else default_threads "$1"; fi
}

# README 2.2：构建镜像不存在时构建它；--full 时重新拉取基础镜像，并且不用缓存重建。
# 基础镜像必须先显式 pull：有的网络下 docker build 解析不了 Docker Hub 的地址。
ensure_image() {
    local arch=$1 img platform base setup
    img=$(arch_info "$arch" image)
    platform=$(arch_info "$arch" platform)
    base=$(awk '/^FROM /{print $2; exit}' "$KIT_DIR/Dockerfile")
    if [ "$FULL" = OFF ] && [ "$(docker image inspect --format '{{.Architecture}}' "$img" 2>/dev/null || true)" = "$arch" ]; then
        log "$arch: 构建镜像 $img 已存在，跳过（--full 会重建）"
        return 0
    fi
    if [ "$DRY_RUN" = ON ]; then
        log "$arch: 将拉取基础镜像 $base 并构建 $img"
        return 0
    fi
    setup="$GLUTEN_LOG_DIR/setup"
    mkdir -p "$setup"
    log "$arch: 拉取基础镜像 $base"
    if ! docker pull --platform "$platform" "$base" > "$setup/pull-$arch.log" 2>&1; then
        tail -n 20 "$setup/pull-$arch.log"
        die "$arch: 拉取基础镜像失败，日志: $setup/pull-$arch.log"
    fi
    if [ "$FULL" = ON ]; then
        log "$arch: 不用缓存重建构建镜像 $img"
        BUILD_OPT=--no-cache
    else
        log "$arch: 构建构建镜像 $img"
        BUILD_OPT=""
    fi
    if ! docker build $BUILD_OPT --platform "$platform" -t "$img" "$KIT_DIR" > "$setup/build-image-$arch.log" 2>&1; then
        tail -n 20 "$setup/build-image-$arch.log"
        die "$arch: 构建镜像失败，日志: $setup/build-image-$arch.log"
    fi
}

# amd64 在 Apple Silicon 上应该走 Rosetta（README 1.3 的指令集和 4.3 的耗时都以此为准）；QEMU 模拟慢一个数量级。
check_rosetta() {
    [ "$(uname -m)" = arm64 ] || return 0
    if ! docker run --rm --privileged --pid=host --platform "$(arch_info arm64 platform)" \
            "$(arch_info arm64 image)" nsenter -t 1 -m -- test -f /proc/sys/fs/binfmt_misc/rosetta >/dev/null 2>&1; then
        log "警告: Docker 没有启用 Rosetta，amd64 会走 QEMU 模拟，慢一个数量级。在 Docker Desktop → Settings → General 里打开 \"Use Rosetta for x86_64/amd64 emulation on Apple Silicon\" 后重启 Docker Desktop。"
    fi
}

# README 2.3：amd64 用主仓库的 worktree，两个架构的构建目录不能共用。
# worktree 停在与主仓库相同的提交上：合并 jar 的前提是两个架构来自同一份源码（README 2.7），
# 构建信息里的提交号也要对得上。
ensure_worktree() {
    local sha cur registered
    if [ "$GLUTEN_AMD64_DIR" = "$GLUTEN_DIR" ]; then
        die "GLUTEN_AMD64_DIR 不能与主仓库相同: $GLUTEN_DIR"
    fi
    sha=$(git -C "$GLUTEN_DIR" rev-parse HEAD) || die "$GLUTEN_DIR 不是 git 仓库"
    if [ ! -e "$GLUTEN_AMD64_DIR" ]; then
        if [ "$DRY_RUN" = ON ]; then
            log "将创建 amd64 的 worktree: ${GLUTEN_AMD64_DIR}（${sha:0:9}）"
            return 0
        fi
        # 目录已经不在但登记还在时，先清掉登记。
        registered=$(git -C "$GLUTEN_DIR" worktree list --porcelain | grep -Fx "worktree $GLUTEN_AMD64_DIR" || true)
        if [ -n "$registered" ]; then git -C "$GLUTEN_DIR" worktree prune; fi
        log "创建 amd64 的 worktree: ${GLUTEN_AMD64_DIR}（${sha:0:9}）"
        if ! git -C "$GLUTEN_DIR" worktree add --detach "$GLUTEN_AMD64_DIR" "$sha" 2>&1 | tail -n 2; then
            die "创建 worktree 失败"
        fi
        return 0
    fi
    cur=$(git -C "$GLUTEN_AMD64_DIR" rev-parse HEAD 2>/dev/null) \
        || die "$GLUTEN_AMD64_DIR 已存在但不是 git 仓库。换一个 GLUTEN_AMD64_DIR，或者删掉它。"
    if [ "$cur" = "$sha" ]; then
        log "amd64 的 worktree 已在 ${sha:0:9}，与主仓库一致"
        return 0
    fi
    if [ -n "$(git -C "$GLUTEN_AMD64_DIR" status --porcelain --untracked-files=no)" ]; then
        die "amd64 的 worktree 有未提交的修改，不能切到 ${sha:0:9}。先提交或还原它们。"
    fi
    if [ "$DRY_RUN" = ON ]; then
        log "将把 amd64 的 worktree 从 ${cur:0:9} 切到 ${sha:0:9}，与主仓库一致"
        return 0
    fi
    log "amd64 的 worktree 从 ${cur:0:9} 切到 ${sha:0:9}，与主仓库一致"
    if ! git -C "$GLUTEN_AMD64_DIR" checkout --detach "$sha" 2>&1 | tail -n 2; then
        die "切换 worktree 的提交失败"
    fi
}

# --full：清掉一个源码目录里的构建产物（vcpkg 依赖、Velox 构建目录、Gluten C++ 构建目录、Maven 的 target 和发行版）。
# 只删 git 忽略的路径，不碰已跟踪的文件，也不碰 .idea 这类本机文件。
clean_tree() {
    local src=$1 p n=0
    local fixed=(dev/vcpkg/.vcpkg dev/vcpkg/vcpkg_installed ep/build-velox/build cpp/build build/.mvn)
    local targets
    targets=$(git -C "$src" ls-files --others --ignored --exclude-standard --directory \
        | awk '$0 ~ /(^|\/)target\/?$/ || $0 ~ /scalastyle-output\.xml$/ { sub(/\/$/, ""); print }')
    while IFS= read -r p; do
        case "$p" in
            ""|/*|*..*) die "拒绝删除意外的路径: $p" ;;
        esac
        if [ ! -e "$src/$p" ]; then continue; fi
        if [ "$DRY_RUN" = ON ]; then
            log "  将删除 $src/$p"
        else
            rm -rf "${src:?}/$p"
        fi
        n=$((n + 1))
    done < <(printf '%s\n' "${fixed[@]}" "$targets")
    if [ "$DRY_RUN" = ON ]; then
        log "$src: --full 将删除以上 $n 个路径"
    else
        log "清理 ${src}：删除 $n 个路径"
    fi
}

# watch_step <容器名> <步骤名>   由 do_step 放到后台执行，容器结束后自行退出。
# 容器内存超过 WATCHDOG_LIMIT_MIB 就停掉它，避免 OOM 波及同一虚拟机里的其他容器；每 30 秒左右打印一行进度。
watch_step() {
    local name=$1 step=$2 mib tick=0 progress
    # 用进程替换而不是管道：pipefail 下 grep -q 提前退出会让 docker ps 吃到 SIGPIPE，循环被意外结束。
    while grep -qx "$name" < <(docker ps --format '{{.Names}}'); do
        mib=$(docker stats --no-stream --format '{{.MemUsage}}' "$name" 2>/dev/null \
            | awk '{ v = $1 + 0; u = $1; sub(/[0-9.]+/, "", u); if (u == "GiB") v *= 1024; else if (u == "KiB") v /= 1024; else if (u == "B") v /= 1048576; printf "%d", v }' || true)
        if [ -n "$mib" ] && [ "$mib" -gt "$WATCHDOG_LIMIT_MIB" ]; then
            log "警告: $step 的内存达到 ${mib} MiB，超过上限 $WATCHDOG_LIMIT_MIB MiB，已停止它。减小并行度（--threads）后重跑。"
            touch "$GLUTEN_LOG_DIR/${step%/*}/${step#*/}.log.watchdog"
            docker kill "$name" >/dev/null 2>&1 || true
            return 0
        fi
        tick=$((tick + 1))
        if [ $((tick % 3)) -eq 0 ]; then
            progress=$(docker logs --tail 30 "$name" 2>/dev/null | tr '\r' '\n' | grep -oE '^\[[0-9]+/[0-9]+\]' | tail -n 1 || true)
            log "  $step 进行中：容器内存 $(awk -v m="${mib:-0}" 'BEGIN { printf "%.1f", m / 1024 }') GiB${progress:+，编译进度 $progress}"
        fi
        sleep 10
    done
}

STEP_CID=""
# Ctrl-C 时停掉正在运行的构建容器，不让它留在后台继续跑。
on_signal() {
    log "已中断"
    if [ -n "$STEP_CID" ]; then docker rm -f "$STEP_CID" >/dev/null 2>&1 || true; fi
    exit 130
}
trap on_signal INT TERM

# do_step <arch> <phase> <最多尝试次数> <容器内命令>
# 执行一个构建步骤：启动容器，等它结束，把日志存到 GLUTEN_LOG_DIR/<arch>/<phase>.log；网络错误时重试。
# 容器用 docker run 启动，经过 entrypoint。不能用 docker exec 进一个已运行的容器来跑构建：
# exec 不走 ENTRYPOINT，会丢掉 gcc-toolset-13、CPU_TARGET、NUM_THREADS、VCPKG_MAX_CONCURRENCY（README 2.4）。
do_step() {
    local arch=$1 phase=$2 max=$3 cmd=$4
    # 同一行 local 里后面的赋值不能引用前面刚声明的变量（bash 3.2 会先全部展开），所以分开写。
    local dir logfile name attempt=1 rc=0 start nt fail cid wd
    dir="$GLUTEN_LOG_DIR/$arch"
    logfile="$dir/$phase.log"
    name="gluten-$arch-$phase"
    nt=$(threads_for "$arch")
    if [ "$DRY_RUN" = ON ]; then
        log "[dry-run] $arch/${phase}（NUM_THREADS=${nt}）: $cmd"
        return 0
    fi
    mkdir -p "$dir"
    rm -f "$logfile" "$logfile".watchdog "$logfile".[0-9]*
    while :; do
        start=$(date +%s)
        log "$arch/$phase 开始（NUM_THREADS=${nt}）；实时日志: docker logs -f $name"
        echo "$(date '+%Y-%m-%d %H:%M:%S') start $arch/$phase attempt=$attempt NUM_THREADS=$nt" >> "$dir/status.log"
        docker rm -f "$name" >/dev/null 2>&1 || true
        docker_run_args "$arch" -e "NUM_THREADS=$nt" -e GLUTEN_JAVA_VERSION
        cid=$(docker run -d --name "$name" "${RUN_ARGS[@]}" bash -c "$cmd") || die "$arch/$phase: 启动容器失败"
        STEP_CID=$cid
        watch_step "$name" "$arch/$phase" &
        wd=$!
        rc=1
        fail=0
        # docker wait 的连接断了就重新等，容器本身不受影响。
        while :; do
            if rc=$(docker wait "$cid" 2>/dev/null); then
                break
            fi
            fail=$((fail + 1))
            if [ "$fail" -ge 24 ]; then die "等待 $name 时一直连不上 Docker，它可能还在运行"; fi
            sleep 5
        done
        kill "$wd" 2>/dev/null || true
        wait "$wd" 2>/dev/null || true
        docker logs "$cid" > "$logfile.$attempt" 2>&1 || true
        docker rm "$cid" >/dev/null 2>&1 || true
        STEP_CID=""
        cp -f "$logfile.$attempt" "$logfile"
        echo "$(date '+%Y-%m-%d %H:%M:%S') end   $arch/$phase attempt=$attempt rc=$rc $(duration "$start")" >> "$dir/status.log"
        if [ "$rc" -eq 0 ]; then
            log "$arch/$phase 完成，用时 $(duration "$start")"
            return 0
        fi
        if [ -e "$logfile.watchdog" ]; then
            die "$arch/$phase 的内存超过上限，已被停止。减小并行度（--threads）后重跑；日志: $logfile"
        fi
        log "$arch/$phase 失败（退出码 ${rc}，第 $attempt 次尝试）"
        if [ "$attempt" -lt "$max" ] && is_network_failure "$logfile"; then
            log "  是网络错误，20 秒后重试；已下载、已编好的部分会保留"
            attempt=$((attempt + 1))
            sleep 20
            continue
        fi
        die "$arch/$phase 失败，日志: $logfile"
    done
}

# 一个架构的全部步骤：README 2.5 的 ① 和 ②，以及 2.6 的校验。
build_arch() {
    local arch=$1 src so
    src=$(arch_info "$arch" src)
    mkdir -p "$GLUTEN_LOG_DIR/$arch"
    if [ "$JAVA_ONLY" = ON ]; then
        # Maven 把 cpp/build/releases 里已有的原生库原样打进 jar，所以它们必须已经在。
        for so in libgluten.so libvelox.so; do
            if [ ! -f "$src/cpp/build/releases/$so" ]; then
                die "$arch: 没有 cpp/build/releases/${so}。--java-only 只重新打包 Java/Scala，原生部分要先完整构建一次。"
            fi
        done
    else
        # ① 原生部分拆成两步，以便分别重试：前一步是 vcpkg 依赖和 Velox 源码，要联网，断连时重跑即可（README 4.4）；
        #    后一步是 Velox 和 Gluten C++ 的编译。两步是同一条命令、同一组参数，只是子命令不同。
        do_step "$arch" vcpkg 8 "./dev/builddeps-veloxbe.sh $NATIVE_FLAGS get_velox"
        do_step "$arch" build 3 "./dev/builddeps-veloxbe.sh $NATIVE_FLAGS build_velox build_gluten_cpp"
    fi
    # ② Java 部分 + 打包
    do_step "$arch" mvn 3 "./build/mvn $MVN_ARGS"
    if [ "$DRY_RUN" = ON ]; then return 0; fi
    if ! "$KIT_DIR/verify.sh" "$arch" > "$GLUTEN_LOG_DIR/$arch/verify.log" 2>&1; then
        cat "$GLUTEN_LOG_DIR/$arch/verify.log"
        die "$arch: 产物校验没有通过（README 2.6），日志: $GLUTEN_LOG_DIR/$arch/verify.log"
    fi
    log "$arch: 产物校验通过"
}

MODE="增量构建"
if [ "$FULL" = ON ]; then MODE="全量构建"; fi
if [ "$JAVA_ONLY" = ON ]; then MODE="增量构建（只重新打包 Java/Scala）"; fi
if [ "$DRY_RUN" = ON ]; then MODE="${MODE}，dry-run"; fi
START=$(date +%s)
log "模式: ${MODE}；架构: $ARCHES"
THREADS_DESC=""
for a in $ARCHES; do
    THREADS_DESC="$THREADS_DESC $a=$(threads_for "$a")"
done
log "Docker 虚拟机: $CPUS 核，$((MEM_MIB / 1024)) GiB；并行度:${THREADS_DESC}（--threads 可改）"
if has_arch amd64 && [ -n "$(git -C "$GLUTEN_DIR" status --porcelain --untracked-files=no)" ]; then
    log "警告: 主仓库有未提交的修改。arm64 会把它们编进去，amd64 的 worktree 只有已提交的内容，两个架构的源码会不一致。"
fi

for a in $ARCHES; do ensure_image "$a"; done
if has_arch amd64; then
    check_rosetta
    ensure_worktree
fi
if [ "$FULL" = ON ]; then
    for a in $ARCHES; do clean_tree "$(arch_info "$a" src)"; done
fi
for a in $ARCHES; do build_arch "$a"; done
if [ "$DRY_RUN" = ON ]; then
    log "dry-run 结束：没有构建，也没有删除任何东西。"
    exit 0
fi

# README 2.7：合并。merge.sh 在两个 jar 不是来自同一份源码时拒绝合并（退出码 2），
# 在另一个架构还没构建过时跳过（退出码 3）。
MERGE_RC=0
"$KIT_DIR/merge.sh" 2>&1 | tee "$GLUTEN_LOG_DIR/merge.log" || MERGE_RC=$?
log "总用时 $(duration "$START")"
if [ "$MERGE_RC" -eq 0 ]; then
    exit 0
fi
if has_arch arm64 && has_arch amd64; then
    die "两个架构的 jar 都构建并通过了校验，但 multiarch jar 没有生成，原因见上。"
fi
log "警告: 没有生成 multiarch jar，原因见上。本次构建的 jar 已通过校验。"
