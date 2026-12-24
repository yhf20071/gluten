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
# 方案二：在内网的构建容器里执行的离线构建脚本。容器必须以 --network none 启动。
#
# 目录约定（由 run.sh 挂载）：
#   /kit   离线包，只读
#   /work  构建工作区，挂到宿主机目录或数据卷，重复构建时复用
#   /out   产物输出目录
#
# 可用环境变量：
#   NUM_THREADS          并行编译线程数（默认 nproc）
#   ENABLE_S3/GCS/ABFS   对象存储连接器，默认 OFF；HDFS 始终开启
#
# 依赖库（vcpkg 部分）不在这里编译：使用离线包里联网机器上编好的成品。
# Gluten 的 CMake 工具链运行在 vcpkg classic 模式，这个模式下 CMake 不会调用 vcpkg，
# 所以整个过程不需要 vcpkg 访问网络。要求内网节点的 glibc 与构建镜像一致（2.28 基线）。
set -euo pipefail

KIT=${KIT:-/kit}
WORK=${WORK:-/work}
OUT=${OUT:-/out}
ENABLE_S3=${ENABLE_S3:-OFF}
ENABLE_GCS=${ENABLE_GCS:-OFF}
ENABLE_ABFS=${ENABLE_ABFS:-OFF}
export NUM_THREADS=${NUM_THREADS:-$(nproc)}
export VCPKG_MAX_CONCURRENCY=${VCPKG_MAX_CONCURRENCY:-$NUM_THREADS}

ARCH=$(uname -m)
case "$ARCH" in
  aarch64|arm64)
    ARCH=aarch64               # 与离线包目录 vcpkg/aarch64 的名字一致
    export CPU_TARGET=aarch64  # 让 dev/vcpkg/env.sh 选用 arm64-linux-neon triplet
    export VCPKG_FORCE_SYSTEM_BINARIES=1
    TRIPLET=arm64-linux-neon
    ;;
  x86_64|amd64)
    ARCH=x86_64
    TRIPLET=x64-linux-avx
    ;;
  *)
    echo "不支持的架构: $ARCH" >&2
    exit 1
    ;;
esac

mkdir -p "$WORK" "$OUT" "$WORK/logs"

# 1. Gluten 源码（含 build/.mvn 里的 Maven 发行版）
if [ ! -d "$WORK/gluten" ]; then
  tar -xf "$KIT/src/gluten.tar.gz" -C "$WORK"
fi
cd "$WORK/gluten"

# 2. Velox 源码（含子模块和 git 元数据，构建信息里要读取 Velox 的提交号）
if [ ! -d ep/build-velox/build/velox_ep ]; then
  mkdir -p ep/build-velox/build
  tar -xf "$KIT/src/velox_ep.tar.gz" -C ep/build-velox/build
fi

# 3. vcpkg 工具脚本和已编译好的依赖
if [ ! -d "dev/vcpkg/vcpkg_installed/$TRIPLET" ]; then
  tar -xf "$KIT/vcpkg/$ARCH/dot-vcpkg.tar.gz" -C dev/vcpkg
  tar -xf "$KIT/vcpkg/$ARCH/vcpkg_installed-$TRIPLET.tar.gz" -C dev/vcpkg
fi

# 4. Maven 本地仓库（含全部插件和依赖，构建时用 -o 离线模式）
if [ ! -d /root/.m2/repository ]; then
  mkdir -p /root/.m2
  tar -xf "$KIT/maven/repository.tar.gz" -C /root/.m2
fi

# 5. 原生部分：Velox + Gluten C++
#    --skip-install：只装配 vcpkg 环境变量，不执行 vcpkg install。
source dev/vcpkg/env.sh --skip-install
./dev/builddeps-veloxbe.sh --build_arrow=OFF --build_tests=OFF --build_benchmarks=OFF \
  --build_examples=OFF \
  --enable_hdfs=ON --enable_s3=$ENABLE_S3 --enable_gcs=$ENABLE_GCS --enable_abfs=$ENABLE_ABFS \
  build_velox build_gluten_cpp 2>&1 | tee "$WORK/logs/native.log"

# 6. Java 部分 + 打包，参数与方案一一致
./build/mvn -o clean package -Pbackends-velox -Pspark-3.4 -Dhadoop.version=3.2.2 -DskipTests \
  2>&1 | tee "$WORK/logs/maven.log"

rm -f "$OUT"/gluten-velox-bundle-*.jar
cp package/target/gluten-velox-bundle-*.jar "$OUT/"
echo "构建完成，产物在输出目录："
ls -la "$OUT"
