# Gluten（Velox 后端）异构集群构建与上线方案

目标：用 Docker 构建 Apache Gluten `v1.8.0`（Velox 后端，静态链接），产出 x86 和 arm64 两种架构的 jar，部署到海光与鲲鹏混合的 Spark on YARN 生产集群。

- 更新日期：2026-12-25
- 本目录文件：[Dockerfile](Dockerfile)、[entrypoint.sh](entrypoint.sh)、[maven-settings.xml](maven-settings.xml)、[OFFLINE-BUILD.md](OFFLINE-BUILD.md)
- 方案一的脚本：[build.sh](build.sh)（一键构建）、[verify.sh](verify.sh)（校验产物）、[merge.sh](merge.sh)（合并 jar）、[common.sh](common.sh)（三者共用的部分）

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
- **内网构建不是必需，但建议建起来**。原因见 [OFFLINE-BUILD.md](OFFLINE-BUILD.md) 第 1 节：内网节点原生编译，而 Mac 上 amd64 走 Rosetta，后续打补丁、升级的迭代在内网快得多。作为参照，在 M2 Ultra（24 核，Docker 虚拟机内存 64 GiB）上两个架构各从零构建一次，arm64 约 38 分钟，amd64 约 77 分钟（见 4.3）；内网节点的耗时未实测。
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

整个流程由 `build.sh` 一键执行，在仓库根目录运行：

```bash
gluten-docker/build.sh            # 增量构建：保留已有的产物，只重编有变化的部分
gluten-docker/build.sh --full     # 全量构建：清掉构建产物后从头来
```

它依次完成 2.2 到 2.7：构建镜像 → 准备 amd64 的 worktree → ① 原生部分 → ② 打包 → 校验 → 合并。产物在仓库同级的 `gluten-dist/`，日志在同级的 `gluten-build-logs/`。各模式和选项见第 3 节。

下面各小节说明每一步在做什么，并给出等价的手动命令，供单独执行或排查问题时使用。手动命令都在仓库根目录执行，`$GLUTEN` 是仓库根目录，`$DOCKER` 是本目录：

```bash
export GLUTEN=$(pwd) DOCKER=$(pwd)/gluten-docker
```

### 2.1 为什么不复用 Auron 的构建镜像

`rust-jdk8:glibc2.28` 实际是 Debian 10（glibc 2.28）+ GCC 8.3 + Temurin JDK 8。Gluten 的 C++ 部分使用 C++20，并检查 GCC 版本不低于 11（`cpp/CMakeLists.txt`），GCC 8 无法编译。glibc 2.28 这个基线本身没有问题，官方镜像同为 glibc 2.28（AlmaLinux 8）。

与 Auron 构建流程的主要差异：Gluten 的原生部分是 Velox + Arrow + Gluten C++，依赖和 Velox 都要从源码编译，官方建议 64G 内存，首轮耗时以小时计。

### 2.2 构建镜像

两个构建镜像：`gluten-jdk8:glibc2.28`（arm64）和 `gluten-jdk8:glibc2.28-amd64`，基于官方多架构镜像 `apache/gluten:vcpkg-almalinux-8-gcc13`。`build.sh` 在镜像不存在时自动构建。手动构建，或者 Dockerfile、基础镜像变化后重建：

```bash
docker pull --platform linux/arm64  apache/gluten:vcpkg-almalinux-8-gcc13
docker pull --platform linux/amd64 apache/gluten:vcpkg-almalinux-8-gcc13
docker build --platform linux/arm64  -t gluten-jdk8:glibc2.28 "$DOCKER"
docker build --platform linux/amd64 -t gluten-jdk8:glibc2.28-amd64 "$DOCKER"
```

必须先显式 `pull`：有的网络下 Docker Hub 的 DNS 解析被污染，`docker build` 解析本地没有的基础镜像会超时。`build.sh` 也是先 pull 再 build；`--full` 会重新 pull，并且不用缓存重建。

镜像在官方基础镜像之上做了三件事：

- 安装 JDK 17（启用 `-Piceberg` 或构建 Spark 4.x 时需要，其余情况用基础镜像自带的 JDK 8）和 `procps`；
- 设置 entrypoint：启用 gcc-toolset-13，在 arm64 上导出 `CPU_TARGET=aarch64` 和 `VCPKG_FORCE_SYSTEM_BINARIES=1`，把 `NUM_THREADS` 默认设为 6 并让 vcpkg 依赖阶段的并行度 `VCPKG_MAX_CONCURRENCY` 跟随它，按 `GLUTEN_JAVA_VERSION`（8 或 17）选择 JDK；
- 默认工作目录 `/gluten`。

手动进容器时 `NUM_THREADS` 默认是 6，这是按 20 GiB 的虚拟机定的；`build.sh` 会按 Docker 虚拟机的内存传入合适的值（见 4.2）。

### 2.3 准备源码目录

arm64 直接用仓库目录，amd64 单独开一个 worktree。`build.sh` 会自动创建它，并在每次运行时把它切到与主仓库相同的提交：

```bash
git worktree add --detach ../gluten-amd64 HEAD
```

两个架构不能共用一个目录：`dev/vcpkg/.vcpkg/vcpkg` 是按架构编译出的可执行文件，Velox 构建目录（`ep/build-velox/build`）和各模块的 `target/` 也都是架构相关的。这些目录都已被 git 忽略，构建不会弄脏工作区。

worktree 要与主仓库停在同一个提交上：合并 jar 的前提是两个架构来自同一份源码（见 2.7），构建信息里的提交号也要对得上。主仓库有未提交的修改时，arm64 会把它们编进去而 amd64 不会，`build.sh` 遇到这种情况会给出警告。

### 2.4 进入容器

手动执行某一步时，按下面的方式进入容器。`build.sh` 每一步用的就是这里的参数：

```bash
# arm64
docker run --platform linux/arm64 -it --rm \
  -v "$GLUTEN:/gluten" \
  -v "$HOME/.m2/repository:/root/.m2/repository" \
  -v "$DOCKER/maven-settings.xml:/root/.m2/settings.xml:ro" \
  -w /gluten gluten-jdk8:glibc2.28 bash

# amd64
docker run --platform linux/amd64 -it --rm \
  -v "$GLUTEN-amd64:/gluten" \
  -v "$GLUTEN/.git:$GLUTEN/.git:ro" \
  -v "$HOME/.m2/repository:/root/.m2/repository" \
  -v "$DOCKER/maven-settings.xml:/root/.m2/settings.xml:ro" \
  -w /gluten gluten-jdk8:glibc2.28-amd64 bash
```

- 末尾的 `bash` 不能省，镜像设置了 entrypoint；构建依赖它设置的 gcc-toolset-13、`CPU_TARGET` 和 `NUM_THREADS`。
- `~/.m2` 只挂 `repository` 子目录。如果在 `~/.m2` 的挂载里再嵌套 `settings.xml` 的文件挂载，Docker 会在宿主机的 `~/.m2` 下留下一个 0 字节的 `settings.xml`，宿主机上的 Maven 会因此报错。
- `maven-settings.xml` 必须挂载，原因见 4.1。
- amd64 多挂一个主仓库的 `.git`（只读）。worktree 的 `.git` 是指向主仓库绝对路径的文件，不这样挂的话容器里的 git 找不到仓库，构建信息里就没有 Gluten 的提交号。
- 先跑 arm64，再跑 amd64。两个架构的编译都是 CPU 密集型，同时跑并不会更快，内存却要翻倍；虚拟机内存不大时，构建期间也要停掉其他容器。
- 构建要跑几十分钟以上，想断开终端时改用后台容器。`docker exec` 不经过 entrypoint，进去时要把 entrypoint 带上，否则用的是系统自带的 GCC 8，`CPU_TARGET` 和 `NUM_THREADS` 也是空的：

  ```bash
  docker run -d --name gluten-amd64 --platform linux/amd64 \
    -v "$GLUTEN-amd64:/gluten" \
    -v "$GLUTEN/.git:$GLUTEN/.git:ro" \
    -v "$HOME/.m2/repository:/root/.m2/repository" \
    -v "$DOCKER/maven-settings.xml:/root/.m2/settings.xml:ro" \
    gluten-jdk8:glibc2.28-amd64 tail -f /dev/null
  docker exec -it gluten-amd64 /usr/local/bin/entrypoint.sh bash
  ```

### 2.5 构建

`build.sh` 按同样的参数执行这两步（① 拆成「vcpkg 依赖 + Velox 源码」和「编译」两个子步骤，见第 3 节）。手动方式：容器内两个架构的命令完全相同：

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
- **对象存储**：默认只开 HDFS。要走 S3 兼容存储时加 `--enable_s3=ON`，GCS、ABFS 同理。开关决定哪些连接器被静态链接进 jar，构建后不能更改。用 `build.sh` 时同样写成 `--enable_s3=ON`。
- **可选 profile**（按需追加到 ②，未验证）：`-Pceleborn`、`-Puniffle`、`-Pdelta`、`-Ppaimon`。`-Piceberg` 需要 JDK 17，启动容器时加 `-e GLUTEN_JAVA_VERSION=17`。用 `build.sh` 时对应 `GLUTEN_MVN_EXTRA_ARGS="-Pceleborn"` 和 `GLUTEN_JAVA_VERSION=17`。
- `./build/mvn` 首次运行会自动下载 Maven 3.9.16 到 `build/.mvn`。

### 2.6 校验产物

`build.sh` 每次构建完都会自动校验。单独校验用 `gluten-docker/verify.sh`：不带参数时校验所有存在的 jar，也可以指定 `arm64`、`amd64`、`merged`，或者跟上 jar 的路径。

手动校验时，在构建所用的同架构容器内执行（amd64 把 `aarch64` 换成 `amd64`）：

```bash
cd package/target
unzip -q gluten-velox-bundle-spark3.4_2.12-linux_aarch64-1.8.0.jar 'linux/*' -d /tmp/chk
readelf -h /tmp/chk/linux/aarch64/*.so | grep -E 'Class|Machine'
objdump -T /tmp/chk/linux/aarch64/*.so | grep -oE 'GLIBC_[0-9.]+' | sort -uV | tail -1
readelf -d /tmp/chk/linux/aarch64/*.so | grep NEEDED
unzip -p gluten-velox-bundle-spark3.4_2.12-linux_aarch64-1.8.0.jar gluten-build-info.properties
```

预期：

- `readelf -h` 显示 `ELF64`、`AArch64`（amd64 为 `Advanced Micro Devices X86-64`）；
- `objdump` 一行不高于 `GLIBC_2.28`。实测 `libgluten.so` 要求 `GLIBC_2.28`，`libvelox.so` 只要求 `GLIBC_2.27`；
- `NEEDED` 只有 glibc 的基础库（libc、libm、libpthread、libdl、librt）和 glibc 的动态加载器。`libvelox.so` 还依赖同目录的 `libgluten.so`：Gluten 的目标 `velox` 链接了 `gluten`（`cpp/velox/CMakeLists.txt`），加载时 `libgluten.so` 先于它加载；
- `gluten-build-info.properties` 里 `spark_version=3.4.4`、`hadoop_version=3.2.2`，`velox_revision` 和 `revision` 都是完整的提交号。

前三条最初来自官方文档，比实际输出少了两项（glibc 加载器和 `libgluten.so`）。2026-12-24 用两个架构的真实产物核对过，全部符合，记录见第 5 节。`verify.sh` 检查的就是这几条。

### 2.7 合并为单个 jar（推荐）

Gluten 运行时按 JVM 的 `os.arch` 从 jar 内的 `linux/<架构>/` 目录解压原生库（`VeloxListenerApi.scala`），Arrow 的 JNI 库在 jar 里本来就同时带有 `aarch_64/` 和 `x86_64/` 两份，其他内容都是架构无关的字节码。所以可以把两个架构的 jar 合成一个，整个集群用同一个文件。

`build.sh` 在两个架构都构建完后自动合并。单独合并用 `gluten-docker/merge.sh`，不带参数时取两个源码目录 `package/target` 下的 jar，也可以把两个 jar 的路径作为参数。

手动合并是在 arm64 构建容器里执行下面的命令，启动容器时把两个 `package/target` 目录分别挂到 `/arm64` 和 `/amd64`（`-v "$GLUTEN/package/target:/arm64:ro" -v "$GLUTEN-amd64/package/target:/amd64:ro"`）：

```bash
mkdir -p /tmp/merge && cd /tmp/merge
ARM64_JAR=/arm64/gluten-velox-bundle-spark3.4_2.12-linux_aarch64-1.8.0.jar
AMD64_JAR=/amd64/gluten-velox-bundle-spark3.4_2.12-linux_amd64-1.8.0.jar
OUT=gluten-velox-bundle-spark3.4_2.12-linux-multiarch-1.8.0.jar

unzip -q $AMD64_JAR 'linux/*' -d .
cp $ARM64_JAR $OUT
jar uf $OUT linux/amd64
unzip -l $OUT | grep -E ' linux/'
```

最后一行应同时列出 `linux/amd64/` 和 `linux/aarch64/` 下的 `libgluten.so` 和 `libvelox.so`。`jar` 和 `unzip` 命令在构建容器里都有。

前提：两个 jar 来自同一份源码、同一组 Maven 参数。`merge.sh` 合并前会核对两点，不满足就拒绝合并：两个 jar 的构建信息里，Gluten 和 Velox 的提交号相同；除 `linux/` 和构建信息外，两个 jar 的条目和内容逐项相同。合并后的 jar 体积约为单个架构的两倍原生库之和，首次提交时 YARN 分发会慢一些，之后走本地缓存。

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

## 3. 一键构建：增量与全量

都在仓库根目录执行 `gluten-docker/build.sh`，`--help` 列出全部选项。

| 命令 | 做什么 | 什么时候用 |
|---|---|---|
| `gluten-docker/build.sh` | 增量构建。镜像已存在就跳过；vcpkg 依赖里已装好的包保留；Velox 增量编译；Gluten C++ 每次全量重编；Maven `clean package`；然后校验、合并 | 日常重跑：改了 C++，或者切换了 tag/分支 |
| `gluten-docker/build.sh --java-only` | 跳过原生部分，只做 Maven 打包，然后校验、合并 | 只改了 Java/Scala。原生库在 `cpp/build/releases/`，打包时原样打进 jar |
| `gluten-docker/build.sh --full` | 全量构建。先删掉两个源码目录里的构建产物（vcpkg 依赖、Velox 和 Gluten C++ 的构建目录、各模块的 `target/`、Maven 发行版），重新拉取基础镜像，不用缓存重建构建镜像，然后从头构建 | 怀疑产物被污染、Dockerfile 或基础镜像更新之后、想复现一次干净的构建 |

常用选项：

- `--arch=amd64` 或 `--arch=arm64`：只构建一个架构。默认两个都构建，先 arm64 后 amd64。只构建一个时，如果另一个架构的 jar 已经存在并且与它来自同一份源码，照样会合并出 multiarch jar。
- `--threads=16`：并行编译线程数。默认按 Docker 虚拟机的内存推算，见 4.2。
- `--enable_s3=ON`、`--enable_gcs=ON`、`--enable_abfs=ON`：对象存储连接器，默认只开 HDFS。它们决定哪些连接器被编进原生库，所以对 `--java-only` 不起作用。
- `--dry-run`：只检查环境、打印将要执行的步骤，不构建也不删除。`--full --dry-run` 可以先看会删掉哪些路径。
- 环境变量 `GLUTEN_JAVA_VERSION=17`（用 JDK 17）、`GLUTEN_MVN_EXTRA_ARGS="-Pceleborn"`（追加 Maven 参数）。源码目录、日志目录、产物目录的覆盖方式见 `common.sh` 开头的注释。

几点说明：

- **原生部分分两个子步骤**执行，用的是同一条命令和同一组参数，只是子命令不同：先是 vcpkg 依赖和 Velox 源码（`get_velox`），再是 Velox 和 Gluten C++ 的编译（`build_velox build_gluten_cpp`）。前一步依赖网络，GitHub 断连时脚本自动重试，已装好的包会保留；后一步失败不会被盲目重试。
- **每次都会把 Velox 源码重置到锁定的提交**。这是 `get-velox.sh` 的逻辑，手动执行 ① 也一样：直接改 `ep/build-velox/build/velox_ep` 里的文件，重跑后修改不会保留。
- **只有网络错误才自动重试**（vcpkg 步骤最多 8 次，其余 3 次）。编译、配置错误直接失败，日志在 `gluten-build-logs/<架构>/<步骤>.log`。
- **内存看门狗**：构建容器的内存超过「Docker 虚拟机内存减 4 GiB」时，脚本停掉它并提示减小 `--threads`。
- **产物和日志**：jar 在仓库同级的 `gluten-dist/`（两个架构的 jar、multiarch jar 和 `SHA256SUMS`），日志在 `gluten-build-logs/`。两个源码目录各自的 `package/target/` 下也保留着 jar。
- **Ctrl-C** 会停掉正在运行的构建容器，不让它留在后台；之后重跑即可。

脚本本身的验证情况见第 5 节。

## 4. 已知问题与注意点

### 4.1 Maven 必须换镜像

Gluten 的 pom 把 Google 的 Maven Central 镜像（`maven-central.storage-download.googleapis.com`）排在 `central` 之前。在最初那台 Mac 的网络下这个地址能通，但一个几 KB 的文件要 30 多秒，速率只有几 KB/s，首轮依赖下载会拖到数小时。`maven-settings.xml` 把这两个仓库指向阿里云镜像，`mirrorOf` 只列这两个 id，不影响其他私有仓库。

实测对比：直连官方源 0.6 秒响应、1.7 MB/s；阿里云镜像 5.1 MB/s。换镜像后整个 Java 侧构建 2 分 50 秒。

### 4.2 内存与并行度

构建的并行度由 `NUM_THREADS` 控制。Velox 和 Gluten C++ 的编译直接用它。vcpkg 依赖阶段本身不看这个变量，默认用满所有核（实测 13 个编译进程同时运行，峰值出现在 `folly`、`fbthrift` 这类大包上，曾把 23G 的虚拟机压到只剩 2G 可用），所以 entrypoint 让它的并行度 `VCPKG_MAX_CONCURRENCY` 跟随 `NUM_THREADS`（已验证生效：设为 2 时该阶段最多只有 2 个编译进程同时运行）。

手动进容器时 `NUM_THREADS` 默认是 6。`build.sh` 按 Docker 虚拟机的内存推算：arm64 按 2 GiB 一个线程、amd64 按 3 GiB 一个线程，先留出 6 GiB，结果不超过核数（M2 Ultra 的虚拟机设为 64 GiB 时，得到 arm64 24、amd64 18）。需要时用 `--threads` 改。

2026-12-24 在 M2 Ultra 上实测的容器内存峰值（`docker stats`，不含非活跃的页缓存）：

| 阶段 | 并行度 | 峰值 | 折合每个线程 |
|---|---|---|---|
| Velox + Gluten C++，arm64 | 24 | 42.1 GiB | 1.8 GiB |
| Velox + Gluten C++，amd64（Rosetta） | 16 | 35.3 GiB | 2.2 GiB |
| vcpkg 依赖，arm64 | 16 | 8.6 GiB | 0.5 GiB |
| vcpkg 依赖，amd64（Rosetta） | 20 | 18.7 GiB | 0.9 GiB |

Rosetta 下每个编译进程的内存明显更大，所以 amd64 的并行度要更保守。最初那台 Mac（虚拟机约 20 GiB）用 cgroup 统计（含页缓存）测到：8 路并行编译 Velox 时 13.3G，vcpkg 依赖阶段 8 路并行 16.5G、默认并行度 14G。两种统计口径不同，不能直接对比，量级是一致的：按每个线程 2 GiB 估算比较稳妥。

要求和建议：

- Docker Desktop 默认只给虚拟机 8 GiB 内存，不够用。先在 Settings → Resources → Memory 调大；`build.sh` 在虚拟机内存低于 16 GiB（`--java-only` 为 8 GiB）时拒绝运行并给出提示。构建期间建议保证虚拟机有 18 GiB 以上可用内存，虚拟机不大时停掉其他容器。
- 编译进程被 OOM 杀掉的表现是退出码 137。手动构建时降低 `NUM_THREADS`（例如启动容器时加 `-e NUM_THREADS=4`）。`build.sh` 另有看门狗：容器的内存超过「虚拟机内存减 4 GiB」时主动停掉它并提示减小 `--threads`，避免 OOM 波及同一虚拟机里的其他容器。

### 4.3 耗时

2026-12-24 在 M2 Ultra（24 核，Docker 虚拟机内存 64 GiB）上，两个架构各从零构建一次的实测：

| 阶段 | arm64 | amd64（Rosetta） |
|---|---|---|
| vcpkg 依赖 + Velox 源码（127 个包，全部从源码编译） | 19 分 45 秒（16 路） | 46 分 07 秒（20 路） |
| Velox + Gluten C++ | 11 分 59 秒（24 路） | 20 分 43 秒（16 路） |
| Java 侧打包 | 4 分 02 秒 | 8 分 47 秒 |
| 合计 | 约 38 分钟 | 约 77 分钟 |

amd64 的合计里包含一次因调整并行度而中断重启的 42 秒。整个 vcpkg 阶段没有遇到 GitHub 断连。

作为对比，最初那台 Mac（虚拟机约 20 GiB）上：Java 侧 arm64 2 分 50 秒，amd64 在 Rosetta 下 15 分钟；vcpkg 依赖阶段 8 路并行约 1 小时，其中因 GitHub 断连自动重启了 6 次；当时没有把 Velox 编完，以 8 路并行编译 Velox 的第一个目标约 19 步每分钟。可见并行度对耗时的影响很大。

amd64 的原生部分同样通过 Rosetta 运行，同一份 C++ 代码的单文件编译时间约为 arm64 原生的 2.3 倍，Scala 编译这类负载放大得更明显。这次两个架构各阶段的耗时之比在 1.7 到 2.3 之间。

### 4.4 vcpkg 二进制缓存对 v1.8.0 不命中

官方镜像内的 vcpkg 缓存（`/var/cache/vcpkg`）是按 `main` 分支生成的。`main` 的两个 triplet 文件比 `v1.8.0` 多了一段 curl 证书路径的修正（commit `f14685801`），而 triplet 内容是缓存键的一部分，所以 `v1.8.0` 一个包都命中不了，首轮构建会把全部依赖从源码编译一遍。编译结果留在源码目录的 `dev/vcpkg/vcpkg_installed/`，之后复用。这个阶段要从 GitHub 和 Apache 归档站下载一百多个源码包，网络不稳时会中断，直接重跑 ① 即可，已装好的包会保留。

2026-12-24 在 M2 Ultra 上两个架构的日志都是 `Restored 0 package(s)`，127 个包全部从源码编译。`--full` 会删掉 `vcpkg_installed/`，所以每次 `--full` 这些依赖都要重新编译一遍（M2 Ultra 上 arm64 约 20 分钟，amd64 约 46 分钟）。

### 4.5 arm64 产物没有针对鲲鹏调优

Velox 会读取构建机 CPU 的型号寄存器来选 `-mcpu`（鲲鹏 920 会选 `neoverse-n1`）。在 Mac 上型号不匹配，回落到最保守的 `-march=armv8-a+crc+crypto`，能运行在所有 ARMv8 服务器上，但没有针对特定 CPU 调优。这项差异只影响 Velox 自身代码，vcpkg 依赖在任何机器上构建都是基线指令集，所以收益预计不大。需要这项调优时在鲲鹏节点上构建，见 [OFFLINE-BUILD.md](OFFLINE-BUILD.md)。

### 4.6 Maven 用 `package` 而不是 `install`

`install` 会把含原生库的 `backends-velox` jar 写进共享的 `~/.m2`，两个架构会互相覆盖。只有要运行 `gluten-ut` 单测时才需要 `install`（见仓库的 `AGENTS.md`）。

### 4.7 HTTPS 对象存储的证书路径

`v1.8.0` 的 libcurl 会把构建机的证书路径 `/etc/pki/tls/certs/ca-bundle.crt` 编译进去。如果集群节点不是 RHEL 系，并且要通过 HTTPS 访问 S3、GCS、ABFS，按 commit `f14685801`（GLUTEN-12711）的改动修改 `dev/vcpkg/triplets/` 下的两个 triplet 文件后再构建。这条来自该 commit 的说明，运行时表现未验证。只走 HDFS 不受影响。

## 5. 验证记录

### 5.1 2026-12-24，最初那台 Mac（Docker 虚拟机约 20 GiB）

- 官方镜像的 manifest 同时包含 `linux/amd64` 和 `linux/arm64`，压缩后各约 1.75 GB。
- 两个架构的 `gluten-jdk8` 镜像构建成功。容器内 GCC 13.3.1、CMake 3.31.12、Ninja 1.8.2、JDK 8（1.8.0_514）、JDK 17（17.0.21.1）。
- entrypoint 生效：arm64 容器内 `CPU_TARGET=aarch64`、`VCPKG_FORCE_SYSTEM_BINARIES=1`；amd64 容器内 `CPU_TARGET` 未设置；两者 `NUM_THREADS=6`、`VCPKG_MAX_CONCURRENCY=6`，显式传入的值按传入值生效。
- vcpkg 并发上限：只设置 `NUM_THREADS=2` 时，entrypoint 导出 `VCPKG_MAX_CONCURRENCY=2`，vcpkg 依赖阶段（走到 16/127）观察到的最大并发编译进程数为 2，容器内存峰值 2.1G。
- 按第 2.4 节挂载主仓库后 git 正常；`./build/mvn help:evaluate` 在 arm64 容器得到 `linux_aarch64`，在 amd64 容器得到 `linux_amd64`。（当时 amd64 的 worktree 也是按 2.4 挂载的，容器里的 git 其实不可用，见 5.2。）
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

### 5.2 2026-12-24，M2 Ultra（24 核，Docker 虚拟机内存 64 GiB）：第一次完整构建

两个架构第一次从零一路构建到合并，每个阶段都一次通过。耗时见 4.3，内存见 4.2。

- Docker Desktop 默认只给虚拟机 8 GiB 内存，调到 64 GiB 后构建。确认了 amd64 容器走 Rosetta 2（binfmt 的处理器是 `/run/rosetta/rosetta`）。
- 两个架构的镜像构建成功：`gluten-jdk8:glibc2.28`（3.01G）和 `gluten-jdk8:glibc2.28-amd64`（2.99G）。容器内 GCC 13.3.1、CMake 3.31.12、JDK 8（1.8.0_514）。
- vcpkg 依赖：两个架构各 127 个包全部从源码编译（`Restored 0 package(s)`），`vcpkg_installed` 各 1.5G，静态库 arm64 619 个、amd64 616 个。Velox 源码在 `0a477fa80`，与锁定的分支一致。
- Velox（932 步）和 Gluten C++（112 步）两个架构都编译成功，日志里没有编译错误。编译参数与 1.3 一致：arm64 为 `-march=armv8-a+crc+crypto`，amd64 为 `-mavx2 -mfma -mavx -mf16c -mlzcnt -mbmi2`。
- 产物按 2.6 核对，两个架构全部符合：`libgluten.so` 和 `libvelox.so` 都是 ELF64，架构分别为 AArch64 和 X86-64；glibc 版本要求 `libgluten.so` 是 GLIBC_2.28，`libvelox.so` 是 GLIBC_2.27；动态依赖只有 glibc 的基础库、glibc 加载器和（仅 `libvelox.so`）`libgluten.so`；构建信息里 `spark_version=3.4.4`、`hadoop_version=3.2.2`、`velox_revision` 和 `revision` 都是完整提交号。
- 两个架构的 jar 各 14101 个条目。除 `linux/` 和构建信息外的 14097 个条目逐项 CRC 相同，只有 `gluten-build-info.properties` 不同。合并后的 jar 14104 个条目，`unzip -t` 无错误。
- 构建前后两个源码目录都没有已跟踪文件的改动，构建只产生被 git 忽略的目录。
- 执行中发现并修正了本文档的四处问题，都已写回上文：
  - 2.4 的后台写法 `docker exec -it <容器> bash` 不经过 entrypoint，进去是 GCC 8.5.0，`CPU_TARGET`、`NUM_THREADS` 为空；
  - 2.4 在 `~/.m2` 的挂载里嵌套 `settings.xml` 的挂载，宿主机上会留下一个 0 字节的 `settings.xml`（用临时目录验证）；
  - 2.3 的 worktree 按 2.4 挂载后，容器里的 git 报 `not a git repository`，构建信息里没有 Gluten 的提交号；
  - 2.6 的 NEEDED 预期比实际少了 glibc 加载器和 `libgluten.so`。

这次 arm64 是在 `docker` 分支（`cf284b6c4`，比 `v1.8.0` 多一个只含本文档的提交）上构建的，amd64 按当时 2.3 的写法用 `v1.8.0` 的 tag（`a060a44ee`），两个 jar 的提交号因此不同，靠上面的逐项比对确认了它们等价。2.3 后来改为让 worktree 与主仓库停在同一个提交上。

### 5.3 2026-12-25，M2 Ultra：脚本

把上面的流程整理成 `build.sh`、`verify.sh`、`merge.sh` 之后验证过的：

- `bash -n` 和 shellcheck（style 级别）对四个脚本都没有发现。仓库的 license header 检查（`license-header.py`）对四个脚本的结果都是 `OK`。
- `build.sh --dry-run`：默认增量、`--full`、`--java-only --arch=amd64 --enable_s3=ON` 三种组合都打印出预期的步骤，原生和 Maven 命令与 2.5 逐字一致。`--full --dry-run` 列出每个源码目录要删除的 21 个路径，不含 `.idea`，核对后没有删除任何东西。
- 参数检查：不认识的参数、不认识的架构、`--full` 与 `--java-only` 同时使用，都会报错退出；已有构建容器在运行时拒绝启动。
- 并行度推算：虚拟机 62 GiB 时得到 arm64 24、amd64 18。
- `verify.sh`：对 5.2 的三个 jar（arm64、amd64、multiarch）全部通过。对一份去掉了 `revision` 行的 jar 副本，报「构建信息里没有 Gluten 的提交号」并返回 1。
- `merge.sh`：对 5.2 的两个 jar（提交号不同）拒绝合并，返回 2，产物目录没有变化。把 amd64 副本的提交号改成与 arm64 一致后合并成功（输出到临时目录），合并结果的 SHA-256 与 5.2 手工合并得到的完全相同；`verify.sh merged` 通过，另外用一段独立的 Python 按条目 CRC 核对，结果等于「arm64 jar 的全部条目 + amd64 jar 的 `linux/amd64/`」。
- 网络错误判定：`fatal: unable to access … Could not resolve host`、Maven 的 `Could not transfer artifact … Connect timed out`、`git fetch … recv failure` 判为可重试；`error: 'x' was not declared`、`FAILED: … undefined reference …` 不重试。
- 写脚本时确认了 macOS 自带 bash 3.2 的三个坑，都已在脚本里避开并记在 `common.sh` 开头：双引号里 `$变量` 后紧跟中文或全角字符会被算进变量名；同一行 `local` 里后面的赋值引用不了前面刚声明的变量；`bash -n` 遇到文件末尾的语法错误时退出码仍是 0。

尚未验证：

- **脚本的真实构建过程**。`build.sh`（增量）、`--full`、`--java-only` 都只做了 dry-run，没有通过脚本跑过真实构建。脚本执行的原生和 Maven 命令与 5.2 中实际跑过的相同，但容器启动与等待、内存看门狗、失败重试、Ctrl-C 处理这些脚本逻辑没有在真实构建中运行过，`--full` 的清理和镜像重建也没有实际执行。第一次使用时建议先 `--dry-run`，再跑一次 `--java-only`。
- 合并后的 jar 在集群上的实际加载。
- 集群上的运行，包括 Spark 3.4.2 与 Gluten `spark-3.4` profile 的兼容性。

## 6. 已有的素材

最初那台 Mac 上，验证过程留下两份素材，可以直接利用，不需要就删掉。

用 `build.sh` 构建过的机器上，可复用的东西都在源码目录里，脚本会自动利用，不需要搬运：两个架构的 `dev/vcpkg/vcpkg_installed/`（各 1.5G，`--full` 之前一直保留）、Velox 的构建目录、`gluten-jdk8` 的两个镜像。

**Docker 数据卷 `gluten-kit-arm64`（2.8G）**：arm64 架构下已经完整编好的 vcpkg 依赖、vcpkg 工具和锁定提交的 Velox 源码。把它们拷进源码目录，方案一的 ① 就可以跳过约 1 小时的依赖编译：

```bash
docker run --rm --platform linux/arm64 \
  -v gluten-kit-arm64:/kit -v "$GLUTEN:/gluten" \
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
