# Gluten（Velox 后端）异构集群构建与上线方案

目标：用 Docker 构建 Apache Gluten `v1.8.0`（Velox 后端，静态链接），产出 x86 和 arm64 两种架构的 jar，部署到海光与鲲鹏混合的 Spark on YARN 生产集群。

- 更新日期：2026-12-24
- 本目录文件：[Dockerfile](Dockerfile)、[entrypoint.sh](entrypoint.sh)、[maven-settings.xml](maven-settings.xml)、[OFFLINE-BUILD.md](OFFLINE-BUILD.md)

两套方案：

| | 方案一（本文） | 方案二（[OFFLINE-BUILD.md](OFFLINE-BUILD.md)） |
|---|---|---|
| 构建位置 | 本机（Mac）上的 Docker | 内网节点上的 Docker，全程不联网 |
| 依赖来源 | 联网下载 | 联网机器预先打包的离线包 |
| 适用 | 首次上线、快速验证 | 长期迭代、要求制品在内网从源码构建 |

## 1. 目标环境与结论

### 1.1 生产环境

| 项 | 值 |
|---|---|
| Spark | 3.4.2（Scala 2.12，JDK 8） |
| Hadoop / YARN | 3.2.2 |
| x86 节点 | 海光 C86 5380（16 核 × 2 路 × 2 线程，64 逻辑核） |
| arm64 节点 | 鲲鹏 920（32 核 × 2 路，64 核） |
| glibc | 2.28 基线 |

### 1.2 结论

- **方案一的产物可以直接在这套集群上运行**，不需要为了兼容性改在内网构建。依据见 1.3。
- **内网构建不是必需，但建议建起来**。原因见 [OFFLINE-BUILD.md](OFFLINE-BUILD.md) 第 1 节：内网节点原生编译，而 Mac 上 amd64 走 Rosetta，后续打补丁、升级的迭代在内网快得多（具体耗时取决于节点核数，未实测）。
- 建议的路径：先用方案一把上线流程跑通并验证，同时按方案二准备离线包，之后的正式版本改用内网构建的产物。

### 1.3 CPU 与产物指令集

| 节点 | `/proc/cpuinfo` 里的关键特性 | 产物用到的指令 | 结论 |
|---|---|---|---|
| 海光 5380 | `avx2` `fma` `avx` `f16c` `bmi2`，以及代表 `lzcnt` 的 `abm`；没有 AVX-512 | Velox 和 vcpkg 依赖都按 `-mavx2 -mfma -mavx -mf16c -mlzcnt -mbmi2` 编译，不使用 AVX-512 | 满足 |
| 鲲鹏 920 | ARMv8.2：`crc32` `aes` `pmull` `sha1` `sha2` `atomics` `fphp` `asimdrdm` `asimddp` 等 | Mac 上构建的产物：Velox 为 `-march=armv8-a+crc+crypto`，依赖为 `-march=armv8-a+crc` | 满足 |

其他兼容性依据：

- **glibc**：构建镜像和生产节点同为 glibc 2.28 基线，静态链接产物只依赖 glibc 基础库。
- **Java 部分**：字节码与架构无关；两个架构的 jar 只有原生库目录不同。
- **Hadoop**：按 3.2.2 编译（见 2.5），Gluten 对 Hadoop 的依赖是 `provided`，运行时用的是 Spark 自带的 Hadoop 客户端。
- **Spark**：Gluten 的 `spark-3.4` profile 按 Spark 3.4.4 编译，官方文档写明用于 Spark 3.4.x。3.4.2 与 3.4.4 是同一个小版本线，但官方只测试过 3.4.4，上线前需要在测试队列验证。

## 2. 方案一：本机构建，内网上线

### 2.1 为什么不复用 Auron 的构建镜像

`rust-jdk8:glibc2.28` 实际是 Debian 10（glibc 2.28）+ GCC 8.3 + Temurin JDK 8。Gluten 的 C++ 部分使用 C++20，并检查 GCC 版本不低于 11（`cpp/CMakeLists.txt`），GCC 8 无法编译。glibc 2.28 这个基线本身没有问题，官方镜像同为 glibc 2.28（AlmaLinux 8）。

与 Auron 构建流程的主要差异：Gluten 的原生部分是 Velox + Arrow + Gluten C++，依赖和 Velox 都要从源码编译，官方建议 64G 内存，首轮耗时以小时计。

### 2.2 构建镜像

两个镜像在 2026-12-24 已构建完成：`gluten-jdk8:glibc2.28`（arm64）和 `gluten-jdk8:glibc2.28-amd64`，基于官方多架构镜像 `apache/gluten:vcpkg-almalinux-8-gcc13`。Dockerfile 或基础镜像变化时重建：

```bash
cd /Users/yanghuafeng/IdeaProj/gluten/gluten-docker
docker pull --platform linux/arm64  apache/gluten:vcpkg-almalinux-8-gcc13
docker pull --platform linux/amd64 apache/gluten:vcpkg-almalinux-8-gcc13
docker build --platform linux/arm64  -t gluten-jdk8:glibc2.28 .
docker build --platform linux/amd64 -t gluten-jdk8:glibc2.28-amd64 .
```

必须先显式 `pull`：本机对 Docker Hub 的 DNS 解析被污染，`docker build` 直接解析本地没有的基础镜像会超时。

镜像在官方基础镜像之上做了三件事：

- 安装 JDK 17（启用 `-Piceberg` 或构建 Spark 4.x 时需要，其余情况用基础镜像自带的 JDK 8）和 `procps`；
- 设置 entrypoint：启用 gcc-toolset-13，在 arm64 上导出 `CPU_TARGET=aarch64` 和 `VCPKG_FORCE_SYSTEM_BINARIES=1`，把 `NUM_THREADS` 默认设为 6 并让 vcpkg 依赖阶段的并行度 `VCPKG_MAX_CONCURRENCY` 跟随它，按 `GLUTEN_JAVA_VERSION`（8 或 17）选择 JDK；
- 默认工作目录 `/gluten`。

### 2.3 准备源码目录

arm64 直接用现有目录，amd64 单独开一个 worktree：

```bash
cd /Users/yanghuafeng/IdeaProj/gluten
git worktree add --detach ../gluten-amd64 v1.8.0
```

两个架构不能共用一个目录：`dev/vcpkg/.vcpkg/vcpkg` 是按架构编译出的可执行文件，Velox 构建目录（`ep/build-velox/build`）和各模块的 `target/` 也都是架构相关的。这些目录都已被 git 忽略，构建不会弄脏工作区。

### 2.4 进入容器

```bash
DOCKER=/Users/yanghuafeng/IdeaProj/gluten/gluten-docker

# arm64
docker run --platform linux/arm64 -it --rm \
  -v /Users/yanghuafeng/IdeaProj/gluten:/gluten \
  -v /Users/yanghuafeng/.m2:/root/.m2 \
  -v $DOCKER/maven-settings.xml:/root/.m2/settings.xml:ro \
  -w /gluten gluten-jdk8:glibc2.28 bash

# amd64
docker run --platform linux/amd64 -it --rm \
  -v /Users/yanghuafeng/IdeaProj/gluten-amd64:/gluten \
  -v /Users/yanghuafeng/.m2:/root/.m2 \
  -v $DOCKER/maven-settings.xml:/root/.m2/settings.xml:ro \
  -w /gluten gluten-jdk8:glibc2.28-amd64 bash
```

- 末尾的 `bash` 不能省，镜像设置了 entrypoint。
- `maven-settings.xml` 必须挂载，原因见 4.1。
- 先跑 arm64，再跑 amd64，不要同时跑，构建期间也不要跑其他构建（例如 Auron 的 amd64 构建），内存会不够。
- 构建要跑数小时，建议改用后台容器，断开终端不会中断构建：

  ```bash
  docker run -d --name gluten-amd64 --platform linux/amd64 \
    -v /Users/yanghuafeng/IdeaProj/gluten-amd64:/gluten \
    -v /Users/yanghuafeng/.m2:/root/.m2 \
    -v $DOCKER/maven-settings.xml:/root/.m2/settings.xml:ro \
    gluten-jdk8:glibc2.28-amd64 tail -f /dev/null
  docker exec -it gluten-amd64 bash
  ```

### 2.5 构建

容器内两个架构的命令完全相同：

```bash
# ① 原生部分：vcpkg 依赖 + Velox + Gluten C++
./dev/builddeps-veloxbe.sh --enable_vcpkg=ON --build_arrow=OFF \
  --build_tests=OFF --build_benchmarks=OFF --build_examples=OFF \
  --enable_hdfs=ON --enable_s3=OFF --enable_gcs=OFF --enable_abfs=OFF

# ② Java 部分 + 打包，按生产的 Spark 3.4 和 Hadoop 3.2.2
./build/mvn clean package -Pbackends-velox -Pspark-3.4 -Dhadoop.version=3.2.2 -DskipTests
```

产物在 `package/target/`：

- arm64：`gluten-velox-bundle-spark3.4_2.12-linux_aarch64-1.8.0.jar`
- amd64：`gluten-velox-bundle-spark3.4_2.12-linux_amd64-1.8.0.jar`

说明：

- **Hadoop 版本**：pom 里 `hadoop-3.2` profile 对应的是 3.2.0，所以用 `-Dhadoop.version=3.2.2` 直接指定，这也是官方打包流水线使用的方式。实测 Gluten 的 `hadoop-client` 及其子模块全部按 3.2.2 解析。
- **对象存储**：默认只开 HDFS。要走 S3 兼容存储时加 `--enable_s3=ON`，GCS、ABFS 同理。开关决定哪些连接器被静态链接进 jar，构建后不能更改。
- **可选 profile**（按需追加到 ②，本机未验证）：`-Pceleborn`、`-Puniffle`、`-Pdelta`、`-Ppaimon`。`-Piceberg` 需要 JDK 17，启动容器时加 `-e GLUTEN_JAVA_VERSION=17`。
- `./build/mvn` 首次运行会自动下载 Maven 3.9.16 到 `build/.mvn`。

### 2.6 校验产物

在构建所用的同架构容器内执行（amd64 把 `aarch64` 换成 `amd64`）：

```bash
cd package/target
unzip -q gluten-velox-bundle-spark3.4_2.12-linux_aarch64-1.8.0.jar 'linux/*' -d /tmp/chk
readelf -h /tmp/chk/linux/aarch64/*.so | grep -E 'Class|Machine'
objdump -T /tmp/chk/linux/aarch64/*.so | grep -oE 'GLIBC_[0-9.]+' | sort -uV | tail -1
readelf -d /tmp/chk/linux/aarch64/*.so | grep NEEDED
unzip -p gluten-velox-bundle-spark3.4_2.12-linux_aarch64-1.8.0.jar gluten-build-info.properties
```

按官方文档的预期：

- `readelf -h` 显示 `ELF64`、`AArch64`（amd64 为 `X86-64`）；
- `objdump` 一行不高于 `GLIBC_2.28`；
- `NEEDED` 只有 libc、libm、libpthread、libdl、librt；
- `gluten-build-info.properties` 里 `spark_version=3.4.4`、`hadoop_version=3.2.2`、`velox_revision` 非空。

前三条预期来自官方文档，尚未用真实产物验证，以实际输出为准。

### 2.7 合并为单个 jar（推荐）

Gluten 运行时按 JVM 的 `os.arch` 从 jar 内的 `linux/<架构>/` 目录解压原生库（`VeloxListenerApi.scala`），Arrow 的 JNI 库在 jar 里本来就同时带有 `aarch_64/` 和 `x86_64/` 两份，其他内容都是架构无关的字节码。所以可以把两个架构的 jar 合成一个，整个集群用同一个文件。

```bash
mkdir -p /tmp/merge && cd /tmp/merge
ARM64_JAR=/Users/yanghuafeng/IdeaProj/gluten/package/target/gluten-velox-bundle-spark3.4_2.12-linux_aarch64-1.8.0.jar
AMD64_JAR=/Users/yanghuafeng/IdeaProj/gluten-amd64/package/target/gluten-velox-bundle-spark3.4_2.12-linux_amd64-1.8.0.jar
OUT=gluten-velox-bundle-spark3.4_2.12-linux-multiarch-1.8.0.jar

unzip -q $AMD64_JAR 'linux/*' -d .
cp $ARM64_JAR $OUT
jar uf $OUT linux/amd64
unzip -l $OUT | grep -E ' linux/'
```

最后一行应同时列出 `linux/amd64/` 和 `linux/aarch64/` 下的 `libgluten.so` 和 `libvelox.so`。`jar` 和 `unzip` 命令在构建容器里都有，可以把这段放在容器内执行。

前提：两个 jar 来自同一份源码、同一组 Maven 参数。合并后的 jar 体积约为单个架构的两倍原生库之和，首次提交时 YARN 分发会慢一些，之后走本地缓存。

### 2.8 上线

**部署方式，二选一：**

- 合并后的单个 jar：放到提交节点（Edge 节点）的任意路径，用 `--jars` 提交，Spark 通过 YARN 分发给所有节点，不需要逐节点放置。
- 不合并：每个节点把本架构的 jar 放到同一个路径（改名或软链均可），例如 `/opt/gluten/gluten-velox-bundle-spark3.4_2.12.jar`，用 `spark.driver.extraClassPath` 和 `spark.executor.extraClassPath` 指向它。

**Spark 配置**（静态配置，必须在提交时指定）：

```bash
spark-sql --master yarn --deploy-mode client \
  --jars /opt/gluten/gluten-velox-bundle-spark3.4_2.12-linux-multiarch-1.8.0.jar \
  --conf spark.plugins=org.apache.gluten.GlutenPlugin \
  --conf spark.shuffle.manager=org.apache.spark.shuffle.sort.ColumnarShuffleManager \
  --conf spark.memory.offHeap.enabled=true \
  --conf spark.memory.offHeap.size=16g \
  --conf spark.executor.memory=16g \
  --conf spark.executor.memoryOverhead=4g \
  --conf spark.executorEnv.JAVA_HOME=/path/to/jdk8 \
  --conf spark.executorEnv.HADOOP_HOME=/path/to/hadoop
```

- 前四项是 Gluten 的必需配置；内存三项是起点值，`offHeap.size` 按 Executor 分到的核数和节点内存调整，`memoryOverhead` 要留够给线程栈和直接内存，否则容器会被 YARN 杀掉。
- `JAVA_HOME` 和 `HADOOP_HOME`：Gluten 通过 `dlopen` 在运行时加载 `${HADOOP_HOME}/lib/native/libhdfs.so` 访问 HDFS，需要这两个环境变量。YARN 容器不一定继承 NodeManager 的环境，所以显式配置；driver 端在 cluster 模式下对应 `spark.yarn.appMasterEnv.*`。arm64 节点上的 `libhdfs.so` 必须是 aarch64 版本（集群既有的 Hadoop 发行版自带）。
- 回退：去掉 `spark.plugins` 配置即回到原生 Spark；运行中也可以 `SET spark.gluten.enabled=false` 让后续查询全部回退到原生执行。

**上线前验证，按顺序：**

1. 第 2.6 节的产物校验。
2. 每种架构各选一台节点，用 `--master 'local[4]'` 加上上述配置跑一个读 HDFS Parquet 的聚合查询，确认原生库加载成功、执行计划里出现 `Transformer` 或 `Velox` 节点。
3. 在测试队列用 YARN 模式跑一批有代表性的 SQL，和原生 Spark 对比结果是否一致，用 `df.fallbackSummary` 查看回退原因。这一步同时验证 Spark 3.4.2 与按 3.4.4 编译的 Gluten 是否兼容。
4. 灰度一个业务队列，观察内存和回退情况，再全量。全量时把配置写入提交节点的 `spark-defaults.conf`。

## 3. 增量构建

| 改动 | 操作 |
|---|---|
| 只改 Java/Scala | 重跑 ②。原生库在 `cpp/build/releases/`，② 会原样打进 jar，之后重新执行 2.7 的合并 |
| 改 C++，或切换 tag/分支 | 重跑 ①，再跑 ②。Velox 是增量编译，Gluten C++ 每次全量重编 |
| ① 在 vcpkg 阶段中断 | 直接重跑 ①，已装好的包会保留 |

## 4. 已知问题与注意点

### 4.1 Maven 必须换镜像

Gluten 的 pom 把 Google 的 Maven Central 镜像（`maven-central.storage-download.googleapis.com`）排在 `central` 之前。在本机网络下这个地址能通，但一个几 KB 的文件要 30 多秒，速率只有几 KB/s，首轮依赖下载会拖到数小时。`maven-settings.xml` 把这两个仓库指向阿里云镜像，`mirrorOf` 只列这两个 id，不影响其他私有仓库。

实测对比：直连官方源 0.6 秒响应、1.7 MB/s；阿里云镜像 5.1 MB/s。换镜像后整个 Java 侧构建 2 分 50 秒。

### 4.2 内存与并行度

构建有两段并行度：

- **Velox 和 Gluten C++ 编译**由 `NUM_THREADS` 控制，entrypoint 默认设为 6。脚本自身的默认值是核数减 2（本机为 10）。实测以 8 路并行编译 Velox 时，容器内存占用峰值 13.3G（cgroup 统计，含页缓存）。如果编译进程被 OOM 杀掉（退出码 137），启动容器时加 `-e NUM_THREADS=4`。
- **vcpkg 依赖阶段**不受 `NUM_THREADS` 控制，默认用满所有核（本机实测 13 个编译进程同时运行）。这个阶段的内存占用峰值很高：默认并行度下测到 14G，8 路并行下测到 16.5G（cgroup 统计，含页缓存），峰值出现在 `folly`、`fbthrift` 这类大包上，曾把 23G 的虚拟机压到只剩 2G 可用。entrypoint 因此默认把 `VCPKG_MAX_CONCURRENCY` 设成与 `NUM_THREADS` 相同（已验证生效：设为 2 时该阶段最多只有 2 个编译进程同时运行）。6 路并行时这个阶段的峰值没有测量，所以构建期间要停掉其他容器，保证虚拟机有 18G 以上可用内存。

### 4.3 耗时

- Java 侧：实测 arm64 2 分 50 秒；amd64 在 Rosetta 下 15 分钟。
- vcpkg 依赖阶段（只开 HDFS，127 个包）：8 路并行实测约 1 小时，其中因 GitHub 断连自动重启了 6 次。
- Velox 编译还没有完整的耗时数据。断网验证构建以 8 路并行编译 Velox 的第一个目标，约 19 步每分钟（545 步用了约 29 分钟）；该目标共 932 步，之后还有多个目标。在本机完整编完 Velox 预计需要数小时，未实测。
- amd64 的原生部分同样通过 Rosetta 运行，同一份 C++ 代码的单文件编译时间约为 arm64 原生的 2.3 倍；Scala 编译这类负载放大得更明显（上面的 15 分钟对 2 分 50 秒）。

### 4.4 vcpkg 二进制缓存对 v1.8.0 不命中

官方镜像内的 vcpkg 缓存（`/var/cache/vcpkg`）是按 `main` 分支生成的。`main` 的两个 triplet 文件比 `v1.8.0` 多了一段 curl 证书路径的修正（commit `f14685801`），而 triplet 内容是缓存键的一部分，所以 `v1.8.0` 一个包都命中不了，首轮构建会把全部依赖从源码编译一遍。编译结果留在源码目录的 `dev/vcpkg/vcpkg_installed/`，之后复用。这个阶段要从 GitHub 和 Apache 归档站下载一百多个源码包，网络不稳时会中断，直接重跑 ① 即可，已装好的包会保留。

### 4.5 arm64 产物没有针对鲲鹏调优

Velox 会读取构建机 CPU 的型号寄存器来选 `-mcpu`（鲲鹏 920 会选 `neoverse-n1`）。在 Mac 上型号不匹配，回落到最保守的 `-march=armv8-a+crc+crypto`，能运行在所有 ARMv8 服务器上，但没有针对特定 CPU 调优。这项差异只影响 Velox 自身代码，vcpkg 依赖在任何机器上构建都是基线指令集，所以收益预计不大。需要这项调优时在鲲鹏节点上构建，见 [OFFLINE-BUILD.md](OFFLINE-BUILD.md)。

### 4.6 Maven 用 `package` 而不是 `install`

`install` 会把含原生库的 `backends-velox` jar 写进共享的 `~/.m2`，两个架构会互相覆盖。只有要运行 `gluten-ut` 单测时才需要 `install`（见仓库的 `AGENTS.md`）。

### 4.7 HTTPS 对象存储的证书路径

`v1.8.0` 的 libcurl 会把构建机的证书路径 `/etc/pki/tls/certs/ca-bundle.crt` 编译进去。如果集群节点不是 RHEL 系，并且要通过 HTTPS 访问 S3、GCS、ABFS，按 commit `f14685801`（GLUTEN-12711）的改动修改 `dev/vcpkg/triplets/` 下的两个 triplet 文件后再构建。这条来自该 commit 的说明，运行时表现未验证。只走 HDFS 不受影响。

## 5. 验证记录

2026-12-24 在本机完成的验证：

- 官方镜像的 manifest 同时包含 `linux/amd64` 和 `linux/arm64`，压缩后各约 1.75 GB。
- 两个架构的 `gluten-jdk8` 镜像构建成功。容器内 GCC 13.3.1、CMake 3.31.12、Ninja 1.8.2、JDK 8（1.8.0_514）、JDK 17（17.0.21.1）。
- entrypoint 生效：arm64 容器内 `CPU_TARGET=aarch64`、`VCPKG_FORCE_SYSTEM_BINARIES=1`；amd64 容器内 `CPU_TARGET` 未设置；两者 `NUM_THREADS=6`、`VCPKG_MAX_CONCURRENCY=6`，显式传入的值按传入值生效。
- vcpkg 并发上限：只设置 `NUM_THREADS=2` 时，entrypoint 导出 `VCPKG_MAX_CONCURRENCY=2`，vcpkg 依赖阶段（走到 16/127）观察到的最大并发编译进程数为 2，容器内存峰值 2.1G。
- 按第 2.4 节挂载源码后 git 正常；`./build/mvn help:evaluate` 在 arm64 容器得到 `linux_aarch64`，在 amd64 容器得到 `linux_amd64`。
- 锁定的 Velox 分支 `dft-2026_10_23` 和 vcpkg tag `2026.03.18` 可以从容器内访问。
- Java 侧按生产参数构建成功：`-Pbackends-velox -Pspark-3.4 -Dhadoop.version=3.2.2`，arm64 实测 2 分 50 秒，amd64（Rosetta）实测 15 分钟；`gluten-build-info.properties` 中 `hadoop_version=3.2.2`，`hadoop-client` 及其子模块均解析到 3.2.2。
- Java 侧断网重建成功：容器加 `--network none`、Maven 加 `-o`，arm64 实测 2 分 44 秒。
- bundle jar 内的 Arrow JNI 库同时包含 `aarch_64/libarrow_cdata_jni.so` 和 `x86_64/libarrow_cdata_jni.so`；运行时按 `os.arch` 选择 `linux/<架构>/` 目录加载原生库（`VeloxListenerApi.scala`）。
- 两个架构的 Java 侧产物各有 14097 个条目，没有一方独有的条目；逐项比对 CRC，只有 `gluten-build-info.properties`（记录了构建时间戳）不同。这是第 2.7 节合并 jar 的依据。
- vcpkg 依赖阶段试跑（容器内临时拷贝，四个开关全开，共 149 个包）：arm64 按默认并行度走到 115/149 用时 25 分钟，无失败，缓存命中数为 0；编译 `fbthrift` 时容器内存峰值 14G，因此手动停止。
- vcpkg 依赖阶段完整跑完一次（容器内，只开 HDFS，127 个包）：装好后 `vcpkg_installed` 1.5G，619 个静态库；下载中断后重跑可以断点续跑。
- 断网构建：在 `--network none` 的容器里，Velox 的 CMake 配置不到 1 分钟完成并开始编译，持续编译到第一个目标的 545/932 步（约 29 分钟）后手动停止，期间没有任何联网相关的输出。编译参数是 `-march=armv8-a+crc+crypto`，8 路并行时容器内存占用峰值 13.3G。
- 合并 jar 的命令（第 2.7 节）用两个架构的 Java 侧产物加占位的原生库文件验证过：合并后的 jar 同时包含 `linux/amd64/` 和 `linux/aarch64/`，完整性检查通过。
- 单文件 C++ 编译：arm64 原生 1.75 秒，amd64（Rosetta）4.09 秒。

尚未验证：

- Velox 编译、Gluten C++ 和最终的原生产物。断网验证构建在 Velox 第一个目标编到 58% 时手动停止，没有产出完整的原生库，因此第 2.6 节对 glibc 版本上限和动态依赖的预期还没有用真实产物核对。
- 合并后的 jar 在集群上的实际加载。
- 集群上的运行，包括 Spark 3.4.2 与 Gluten `spark-3.4` profile 的兼容性。

## 6. 本机已有的素材

验证过程在本机留下两份素材，可以直接利用，不需要就删掉。

**Docker 数据卷 `gluten-kit-arm64`（2.8G）**：arm64 架构下已经完整编好的 vcpkg 依赖、vcpkg 工具和锁定提交的 Velox 源码。把它们拷进源码目录，方案一的 ① 就可以跳过约 1 小时的依赖编译：

```bash
docker run --rm --platform linux/arm64 \
  -v gluten-kit-arm64:/kit -v /Users/yanghuafeng/IdeaProj/gluten:/gluten \
  gluten-jdk8:glibc2.28 bash -c '
    mkdir -p /gluten/ep/build-velox/build
    cp -Rn /kit/gluten/dev/vcpkg/.vcpkg /kit/gluten/dev/vcpkg/vcpkg_installed /gluten/dev/vcpkg/
    cp -Rn /kit/gluten/ep/build-velox/build/velox_ep /gluten/ep/build-velox/build/'
```

`cp -Rn` 不会覆盖已有文件。拷贝后照常执行 ①，vcpkg 发现依赖都已装好会直接跳过。这个组合本身没有单独跑过，依据的是同一机制在下载中断后续跑时已验证可用。只对 arm64 有效，amd64 的依赖需要另行编译。不需要这个卷时用 `docker volume rm gluten-kit-arm64` 删除。

**目录 `~/gluten-offline-kit-1.8.0/`（5.0G）**：方案二离线包已经完成的部分，现状见 [OFFLINE-BUILD.md](OFFLINE-BUILD.md) 第 9 节。

## 参考

- 构建参数说明：`docs/get-started/build-guide.md`
- 快速上手与必需配置：`docs/get-started/getting-started.md`、`docs/Configuration.md`
- Velox 后端构建与部署：`docs/backends/velox/get-started/Velox.md`
- Docker 构建：`docs/backends/velox/developers/velox-backend-build-in-docker.md`
- 官方镜像的 Dockerfile：`dev/docker/Dockerfile.almalinux8-gcc13-static-build`
- 发布构建脚本：`dev/release/build-release.sh`
