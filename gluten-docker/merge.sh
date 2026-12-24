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
# README 2.7：把两个架构的 jar 合并成一个 multiarch jar，和两个原始 jar 一起放进产物目录，并生成 SHA256SUMS。
#
# 用法：
#   ./merge.sh                         用两个源码目录 package/target 下的 jar
#   ./merge.sh <arm64 jar> <amd64 jar>
#
# 合并的前提是两个 jar 来自同一份源码、同一组 Maven 参数。合并前核对两件事：
#   1. 两个 jar 的构建信息里，Gluten 和 Velox 的提交号相同；
#   2. 除 linux/ 和 gluten-build-info.properties 外，两个 jar 的条目及其 CRC 逐项相同。
# 不满足时拒绝合并（退出码 2）。有一个架构还没有 jar 时跳过（退出码 3）。
set -euo pipefail

source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/common.sh"

require_docker

if [ $# -ge 2 ]; then
    ARM64_JAR=$1
    AMD64_JAR=$2
else
    ARM64_JAR=$(built_jar arm64)
    AMD64_JAR=$(built_jar amd64)
fi
if [ -z "$ARM64_JAR" ] || [ -z "$AMD64_JAR" ]; then
    MISSING=""
    if [ -z "$ARM64_JAR" ]; then MISSING="$MISSING arm64"; fi
    if [ -z "$AMD64_JAR" ]; then MISSING="$MISSING amd64"; fi
    log "跳过合并：还没有构建出$MISSING 的 jar。两个架构都构建后才会生成 multiarch jar。"
    exit 3
fi
mkdir -p "$GLUTEN_DIST_DIR"

# 在 arm64 构建容器里合并（有 jar 和 unzip）。-i 加上 heredoc：脚本从 stdin 传给容器里的 bash。
docker run --rm -i --platform "$(arch_info arm64 platform)" \
    -v "$(dirname "$ARM64_JAR"):/arm64:ro" -v "$(dirname "$AMD64_JAR"):/amd64:ro" -v "$GLUTEN_DIST_DIR:/out" \
    "$(arch_info arm64 image)" bash -s -- "$(basename "$ARM64_JAR")" "$(basename "$AMD64_JAR")" <<'IN_CONTAINER'
set -eu
A="/arm64/$1"
M="/amd64/$2"
OUT=$(basename "$A" | sed 's/linux_aarch64/linux-multiarch/')
CHECK=/tmp/merge-check.diff

info() { unzip -p "$1" gluten-build-info.properties | grep "^$2=" | cut -d= -f2-; }
refuse() { echo "不能合并：$*" >&2; exit 2; }
# index <jar> <0|1>：输出“条目名 CRC”，每行一条。第二个参数为 1 时排除 linux/ 和构建信息。
index() {
    unzip -v "$1" | awk -v skip="$2" '
        NF >= 8 && $1 ~ /^[0-9]+$/ {
            name = $8
            for (i = 9; i <= NF; i++) name = name " " $i
            if (skip && (name ~ /^linux\// || name == "gluten-build-info.properties")) next
            print name, $7
        }' | sort
}

# 前提 1：两个 jar 来自同一份源码。
for key in revision velox_revision; do
    a=$(info "$A" "$key")
    m=$(info "$M" "$key")
    if [ -z "$a" ] || [ "$a" != "$m" ]; then
        refuse "两个 jar 的 $key 不一致（arm64=${a}，amd64=${m}）。两个架构要从同一份源码构建，请都重新构建后再合并。"
    fi
done

# 前提 2：除原生库和构建信息外逐项一致。
if ! diff <(index "$A" 1) <(index "$M" 1) > "$CHECK"; then
    refuse "两个 jar 除原生库和构建信息以外的条目或内容不一致，差异：
$(head -n 5 "$CHECK" | sed 's/^/    /')"
fi

# README 2.7 的合并命令：以 arm64 jar 为底，只把 amd64 jar 的 linux/amd64/ 加进去。
rm -rf /tmp/merge && mkdir -p /tmp/merge && cd /tmp/merge
unzip -q "$M" 'linux/*' -d .
cp "$A" "$OUT"
jar uf "$OUT" linux/amd64
unzip -tq "$OUT"

# 合并结果应当等于：arm64 jar 的全部条目 + amd64 jar 的 linux/amd64/。
if ! diff <(index "$OUT" 0) <( { index "$A" 0; index "$M" 0 | grep '^linux/amd64/'; } | sort) > "$CHECK"; then
    echo "合并后的 jar 与预期不一致：" >&2
    head -n 10 "$CHECK" >&2
    exit 1
fi

echo "== 合并后 linux/ 下的条目"
unzip -l "$OUT" | awk '$4 ~ /^linux\// { print "   " $1, $4 }'
echo "== 构建信息（取自 arm64 jar）"
unzip -p "$OUT" gluten-build-info.properties | grep -vE '^(date|url)=' | sed 's/^/   /'
echo "条目数: $(unzip -l "$OUT" | awk '$4 ~ /^linux\//' | wc -l | tr -d ' ') 个 linux/ 条目，共 $(unzip -l "$OUT" | tail -n 1 | awk '{print $2}') 个"

cp "$A" "$M" "$OUT" /out/
IN_CONTAINER

cd "$GLUTEN_DIST_DIR"
# 去掉 shasum 给 ./*.jar 加上的 ./ 前缀。
if command -v shasum >/dev/null 2>&1; then
    shasum -a 256 ./*.jar | sed 's|  \./|  |' > SHA256SUMS
else
    sha256sum ./*.jar | sed 's|  \./|  |' > SHA256SUMS
fi
log "产物目录 ${GLUTEN_DIST_DIR}（校验和见 SHA256SUMS）："
awk '{ printf "   %s…  %s\n", substr($1, 1, 16), $2 }' SHA256SUMS
