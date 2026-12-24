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
# Gluten (Velox 后端) 构建镜像 —— glibc 2.28 基线，arm64 / amd64 共用这一份 Dockerfile。
#
# 基础镜像由 Gluten 官方维护并多架构发布（linux/amd64 + linux/arm64）：
#   AlmaLinux 8 (glibc 2.28) + gcc-toolset-13 + CMake 3.31 + JDK 8。
# 注意: 镜像里的 vcpkg 二进制缓存 (/var/cache/vcpkg) 是按 main 分支的 triplet 生成的；
#   triplet 文件与所构建的 tag 不一致时缓存全部不命中 (v1.8.0 就是这种情况)，
#   首次构建会把依赖从源码完整编译一遍，之后留在源码目录的 dev/vcpkg/vcpkg_installed 里复用。
#
# 构建:
#   docker build --platform linux/arm64  -t gluten-jdk8:glibc2.28 .
#   docker build --platform linux/amd64 -t gluten-jdk8:glibc2.28-amd64 .
FROM apache/gluten:vcpkg-almalinux-8-gcc13

# JDK 17: 仅在构建 Spark 4.x 或启用 -Piceberg 时需要，其余情况用 JDK 8。
# procps: free / top，构建期间观察内存。
RUN dnf install -y java-17-openjdk-devel procps \
    && dnf clean all

COPY entrypoint.sh /usr/local/bin/entrypoint.sh
RUN chmod +x /usr/local/bin/entrypoint.sh

ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
WORKDIR /gluten
CMD ["/bin/bash"]
