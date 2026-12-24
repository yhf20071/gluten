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
# 进入容器时按架构装配构建环境，然后执行用户命令。
# 可用环境变量:
#   NUM_THREADS            并行编译线程数 (默认 6; Velox 编译吃内存，默认的 nproc-2 会把 20G 出头的 VM 打爆)
#   VCPKG_MAX_CONCURRENCY  vcpkg 依赖阶段的并行度 (默认跟随 NUM_THREADS)
#   GLUTEN_JAVA_VERSION    8 (默认) 或 17

# 基础镜像没有把 gcc-toolset-13 设为默认编译器，不 source 这行会退回系统 GCC 8 而编译失败。
source /opt/rh/gcc-toolset-13/enable

if [ "$(uname -m)" = "aarch64" ]; then
  export CPU_TARGET=aarch64             # 选用 vcpkg triplet arm64-linux-neon
  export VCPKG_FORCE_SYSTEM_BINARIES=1   # 使用镜像自带的 cmake / ninja
fi

export NUM_THREADS="${NUM_THREADS:-6}"

# vcpkg 依赖阶段的并行度不受 NUM_THREADS 控制（默认是核数 + 1），
# 实测 fbthrift 等大包在 13 路并行时单个容器占用约 14G 内存。
export VCPKG_MAX_CONCURRENCY="${VCPKG_MAX_CONCURRENCY:-$NUM_THREADS}"

case "${GLUTEN_JAVA_VERSION:-8}" in
  17) export JAVA_HOME=/usr/lib/jvm/java-17-openjdk ;;
  *)  export JAVA_HOME=/usr/lib/jvm/java-1.8.0-openjdk ;;
esac
export PATH="$JAVA_HOME/bin:$PATH"

exec "$@"
