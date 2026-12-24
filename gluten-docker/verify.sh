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
# README 2.6：校验 bundle jar。在与 jar 相同架构的构建容器里执行（需要 readelf、objdump、unzip）。
#
# 用法：
#   ./verify.sh                   两个架构的 jar 和 multiarch jar，存在的都校验
#   ./verify.sh arm64 [jar 路径]  默认校验主仓库 package/target 下的 jar
#   ./verify.sh amd64 [jar 路径]  默认校验 amd64 worktree 的 package/target 下的 jar
#   ./verify.sh merged [jar 路径] 默认校验产物目录下的 multiarch jar，两种架构的 .so 都检查
#
# 环境变量 EXPECT_SPARK_VERSION、EXPECT_HADOOP_VERSION 是构建信息里的预期值（默认 3.4.4、3.2.2），设为空则不检查。
set -euo pipefail

source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/common.sh"

require_docker

# verify_jar <用哪个架构的镜像运行> <jar 路径> <要检查的目录名，空格分隔：aarch64 amd64>
verify_jar() {
    local runner=$1 jar=$2 dirs=$3
    if [ ! -f "$jar" ]; then die "找不到 jar: $jar"; fi
    log "校验 $jar"
    # -i 加上 heredoc：校验脚本从 stdin 传给容器里的 bash，避免多层引号转义。
    docker run --rm -i --platform "$(arch_info "$runner" platform)" \
        -v "$(dirname "$jar"):/jar:ro" "$(arch_info "$runner" image)" \
        bash -s -- "$(basename "$jar")" "$dirs" "${EXPECT_SPARK_VERSION-3.4.4}" "${EXPECT_HADOOP_VERSION-3.2.2}" <<'IN_CONTAINER'
set -u
JAR="/jar/$1"
DIRS="$2"
EXPECT_SPARK="$3"
EXPECT_HADOOP="$4"
rc=0
info() { unzip -p "$JAR" gluten-build-info.properties; }
fail() { echo "   [x] $*"; rc=1; }

echo "jar: $(basename "$JAR")（$(du -h "$JAR" | cut -f1)）"
echo "sha256: $(sha256sum "$JAR" | cut -d' ' -f1)"
echo "== linux/ 下的条目"
unzip -l "$JAR" | awk '$4 ~ /^linux\// { print "   " $1, $4 }'
echo "== gluten-build-info.properties"
info | sed 's/^/   /'

# README 2.6 对构建信息的预期
if [ -n "$EXPECT_SPARK" ] && ! info | grep -qxF "spark_version=$EXPECT_SPARK"; then
    fail "构建信息里没有 spark_version=$EXPECT_SPARK"
fi
if [ -n "$EXPECT_HADOOP" ] && ! info | grep -qxF "hadoop_version=$EXPECT_HADOOP"; then
    fail "构建信息里没有 hadoop_version=$EXPECT_HADOOP"
fi
info | grep -qE '^velox_revision=[0-9a-f]{40}$' || fail "构建信息里没有 Velox 的提交号"
info | grep -qE '^revision=[0-9a-f]{40}$' || fail "构建信息里没有 Gluten 的提交号"

rm -rf /tmp/chk && mkdir -p /tmp/chk
unzip -q "$JAR" 'linux/*' -d /tmp/chk
for dir in $DIRS; do
    machine=AArch64
    if [ "$dir" = amd64 ]; then machine=X86-64; fi
    if ! ls /tmp/chk/linux/$dir/*.so >/dev/null 2>&1; then
        fail "linux/$dir/ 下没有 .so"
        continue
    fi
    for so in /tmp/chk/linux/$dir/*.so; do
        hdr=$(readelf -h "$so")
        needed=$(readelf -d "$so" | grep NEEDED | awk -F'[][]' '{ print $2 }' | tr '\n' ' ')
        glibc=$(objdump -T "$so" | grep -oE 'GLIBC_[0-9.]+' | sort -uV | tail -n 1)
        class=$(echo "$hdr" | grep 'Class:' | sed 's/.*: *//')
        # readelf 对 amd64 输出的是 “Advanced Micro Devices X86-64”。
        read_machine=$(echo "$hdr" | grep 'Machine:' | sed 's/.*: *//')
        echo "== linux/$dir/$(basename "$so")"
        echo "   架构: $class / $read_machine"
        echo "   glibc 版本要求: ${glibc:-无}"
        echo "   NEEDED: $needed"
        if [ "$class" != ELF64 ]; then fail "不是 ELF64"; fi
        case "$read_machine" in
            "$machine"|*" $machine") ;;
            *) fail "架构不是 $machine" ;;
        esac
        # 预期不高于 GLIBC_2.28：构建镜像和生产节点同为 glibc 2.28 基线（README 1.3）。
        if [ -n "$glibc" ] && [ "$(printf 'GLIBC_2.28\n%s\n' "$glibc" | sort -V | tail -n 1)" != GLIBC_2.28 ]; then
            fail "glibc 版本要求高于 2.28: $glibc"
        fi
        # 预期 NEEDED 只有 glibc 的基础库、glibc 的动态加载器，以及 libvelox.so 依赖的同目录 libgluten.so。
        extra=$(echo "$needed" | tr ' ' '\n' \
            | grep -vE '^(libc\.so\.6|libm\.so\.6|libpthread\.so\.0|libdl\.so\.2|librt\.so\.1|ld-linux-[a-z0-9_-]+\.so\.[0-9]+|libgluten\.so)?$' \
            | tr '\n' ' ')
        if [ -n "$extra" ]; then fail "意外的动态依赖: $extra"; fi
    done
done
if [ "$rc" -eq 0 ]; then echo "校验结果: 通过"; else echo "校验结果: 未通过"; fi
exit "$rc"
IN_CONTAINER
}

target=${1:-all}
case "$target" in
    arm64|amd64)
        # jar 里的原生库目录用的是 Java 的 os.arch 写法：arm64 是 aarch64。
        jar_arch=$(arch_info "$target" jar_arch)
        if [ -n "${2:-}" ]; then
            jar=$2
        else
            jar=$(built_jar "$target")
        fi
        verify_jar "$target" "$jar" "$jar_arch"
        ;;
    merged)
        if [ -n "${2:-}" ]; then
            jar=$2
        else
            jar=$(merged_jar)
        fi
        verify_jar arm64 "$jar" "aarch64 amd64"
        ;;
    all)
        rc=0
        for a in arm64 amd64; do
            jar=$(built_jar "$a")
            if [ -n "$jar" ]; then
                verify_jar "$a" "$jar" "$(arch_info "$a" jar_arch)" || rc=1
            else
                log "跳过 $a: package/target 下没有 jar"
            fi
        done
        jar=$(merged_jar)
        if [ -n "$jar" ]; then
            verify_jar arm64 "$jar" "aarch64 amd64" || rc=1
        else
            log "跳过 multiarch jar: $GLUTEN_DIST_DIR 下没有"
        fi
        exit "$rc"
        ;;
    *)
        die "用法: verify.sh [arm64|amd64|merged|all] [jar 路径]"
        ;;
esac
