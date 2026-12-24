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
# 方案二：在内网的构建节点上执行（需要 root 或 docker 权限，且节点已安装 Docker）。
#
# 用法：
#   ./run.sh <离线包目录> [工作目录]
#
# 例如：
#   tar -xf gluten-offline-kit-1.8.0.tar.gz && cd gluten-offline-kit-1.8.0
#   bash offline/run.sh "$PWD" /data/gluten-build
#
# 脚本会按当前节点的架构选择镜像（首次运行时从离线包导入），然后以 --network none
# 启动容器执行 offline/in-container-build.sh。产物在 <离线包目录>/out/ 下。
set -euo pipefail

KIT=$(cd "${1:?用法: run.sh <离线包目录> [工作目录]}" && pwd)
WORK=${2:-$KIT/work}
OUT=$KIT/out

# macOS 的 uname -m 返回 arm64，Linux 返回 aarch64，两种写法都接受。
ARCH=$(uname -m)
case "$ARCH" in
  aarch64|arm64)
    IMG=gluten-jdk8:glibc2.28
    IMG_TAR=gluten-jdk8-glibc2.28-arm64.tar.gz
    ;;
  x86_64|amd64)
    IMG=gluten-jdk8:glibc2.28-amd64
    IMG_TAR=gluten-jdk8-glibc2.28-amd64.tar.gz
    ;;
  *)
    echo "不支持的架构: $ARCH" >&2
    exit 1
    ;;
esac

if ! docker image inspect "$IMG" >/dev/null 2>&1; then
  echo "导入镜像 $IMG_TAR ..."
  gunzip -c "$KIT/images/$IMG_TAR" | docker load
fi

mkdir -p "$WORK" "$OUT" "$WORK/m2"

# 镜像的 entrypoint 会把未设置的 NUM_THREADS 默认成 6；内网节点核多，这里默认用满。
NUM_THREADS=${NUM_THREADS:-$(nproc)}
export NUM_THREADS

# Maven 本地仓库放在工作目录里，重复构建时不必每次解包。
exec docker run --rm --network none \
  -v "$KIT":/kit:ro \
  -v "$WORK":/work \
  -v "$WORK/m2":/root/.m2 \
  -v "$OUT":/out \
  -e NUM_THREADS -e VCPKG_MAX_CONCURRENCY -e ENABLE_S3 -e ENABLE_GCS -e ENABLE_ABFS \
  "$IMG" bash /kit/offline/in-container-build.sh
