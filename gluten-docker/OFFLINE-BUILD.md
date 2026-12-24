# 方案二：内网离线构建 Gluten

配套文档：[README.md](README.md)（方案一，以及两套方案共用的构建镜像、产物校验和上线步骤）。

- 更新日期：2026-12-24
- 本目录文件：[offline/in-container-build.sh](offline/in-container-build.sh)（容器内执行的离线构建脚本）、[offline/run.sh](offline/run.sh)（内网节点上的启动脚本）

## 1. 是否需要内网构建

**不是必需。** 方案一在本机构建的产物可以直接在生产集群上运行，依据见 README 第 1.3 节：glibc 基线一致、两种 CPU 的指令集都满足、静态链接产物不依赖节点上的系统库。

建议把内网构建能力建起来，有三个原因：

| 原因 | 说明 |
|---|---|
| 迭代速度 | Mac 上 arm64 是原生编译，amd64 走 Rosetta，原生部分以小时计。内网海光节点 64 逻辑核、鲲鹏 64 核，全部原生编译，后续打补丁、升级版本、改连接器开关的迭代快得多。实测 Java 侧：arm64 2 分 50 秒，amd64 在 Rosetta 下 15 分钟。 |
| 鲲鹏调优 | 在鲲鹏节点上构建时，Velox 按构建机 CPU 型号选择 `-mcpu=neoverse-n1`；在 Mac 上型号不匹配，只能得到最保守的 `-march=armv8-a+crc+crypto`。这只影响 Velox 自身代码，vcpkg 依赖在任何机器上构建都是基线指令集，所以收益预计不大，没有量化数据。 |
| 制度要求 | 生产制品必须在内网从源码构建、可追溯时，只有方案二满足。 |

x86 产物没有这种差异：在 Mac 上和在内网海光节点上，Velox 的编译参数完全相同（`-mavx2 -mfma -mavx -mf16c -mlzcnt -mbmi2`）。

建议路径：先用方案一把上线流程跑通并验证，同时按本文准备离线包，之后的正式版本改用内网构建的产物。

## 2. 思路

在联网机器（Mac）上把构建的全部输入做成"离线包"，摆渡进内网；内网节点用与方案一完全相同的镜像，在 `--network none` 的容器里构建。构建环境相同，产物与方案一等价。

构建过程会联网的环节，以及离线包里的对应物：

| 环节 | 联网时获取的内容 | 离线包里的对应物 | 与架构相关 |
|---|---|---|---|
| 构建环境 | Docker Hub 上的基础镜像 | `docker save` 导出的镜像包 | 是，每种架构一份 |
| Gluten 源码 | git 仓库 | 源码目录，含 `build/.mvn` 里的 Maven 发行版 | 否 |
| Velox 源码 | GitHub 上的 IBM/velox 及其子模块 | `velox_ep` 目录，含 git 元数据 | 否 |
| Maven 依赖和插件 | Maven Central | 填充好的 Maven 本地仓库，两种架构合用一个 | 否 |
| vcpkg 依赖库 | vcpkg 仓库、git registry、各依赖的源码包 | 联网机器上按同一镜像编好的 `vcpkg_installed` 目录 | 是，每种架构一份 |

**关于第三方依赖库**：方案二里由 vcpkg 管理的第三方库（Arrow、Folly、Protobuf 等约 120 个）不在内网编译，直接使用联网机器上按同一镜像、同一源码版本编好的成品。在内网编译的是 Velox、Gluten C++ 和全部 Java/Scala 代码。

这样做的原因：Gluten 的 CMake 工具链运行在 vcpkg classic 模式，这个模式下 CMake 不会调用 vcpkg 可执行文件（`vcpkg.cmake` 只在 manifest 模式下调用），所以内网构建时可以完全不运行 vcpkg。而 `vcpkg install` 本身离不开网络（启动时要向 GitHub 拉取 registry 信息，断网即失败，实测见第 7 节），因此不能在内网执行。如果制度要求第三方库也必须在内网编译，同样见第 7 节。

## 3. 第一阶段：在联网机器上制作离线包

### 3.1 前提

- 已按 README 第 2.2 节构建好两个架构的镜像。
- 已按 README 第 2.3 节准备好两个架构的源码目录。
- 本机空闲磁盘约 30G。

### 3.2 建立目录并导出镜像

```bash
KIT=~/gluten-offline-kit-1.8.0
mkdir -p $KIT/{images,src,maven,vcpkg/aarch64,vcpkg/x86_64,offline}

docker save gluten-jdk8:glibc2.28        | gzip > $KIT/images/gluten-jdk8-glibc2.28-arm64.tar.gz
docker save gluten-jdk8:glibc2.28-amd64  | gzip > $KIT/images/gluten-jdk8-glibc2.28-amd64.tar.gz
```

### 3.3 Velox 源码

在源码目录里执行一次 `get_velox`，让 Gluten 自己的脚本按锁定的提交拉取 Velox 和子模块，然后打包：

```bash
DOCKER=/Users/yanghuafeng/IdeaProj/gluten/gluten-docker
docker run --rm --platform linux/arm64 \
  -v /Users/yanghuafeng/IdeaProj/gluten:/gluten -v $KIT/src:/out \
  gluten-jdk8:glibc2.28 bash -c '
    cd /gluten &&
    ./dev/builddeps-veloxbe.sh --run_setup_script=OFF get_velox &&
    tar -C ep/build-velox/build -czf /out/velox_ep.tar.gz velox_ep'
```

拉下来的 `ep/build-velox/build/velox_ep` 留在源码目录里，方案一的构建会直接复用。

### 3.4 Gluten 源码

```bash
tar -C /Users/yanghuafeng/IdeaProj \
  --exclude='gluten/ep/build-velox/build' --exclude='gluten/cpp/build' \
  --exclude=target --exclude=.vcpkg --exclude=vcpkg_installed \
  -czf $KIT/src/gluten.tar.gz gluten
```

排除项都是构建产物（Maven 的 `target`、vcpkg 的 `.vcpkg` 和 `vcpkg_installed`、Velox 和 Gluten C++ 的构建目录），仓库里没有同名的源码目录。保留 `.git`：构建时 `gluten-build-info.properties` 要从中读取提交号。`build/.mvn`（Maven 发行版）也要带上，内网里 `./build/mvn` 不会再下载它。

### 3.5 vcpkg 依赖库（每种架构一次）

对每个架构，在容器里跑一次 vcpkg 依赖阶段，然后把工具脚本和编好的依赖各打成一个包：

```bash
run_vcpkg() {  # $1=平台  $2=镜像  $3=源码目录  $4=架构名
  docker run --rm --platform "$1" \
    -v "$3":/gluten -v $KIT/vcpkg/$4:/out "$2" bash -c '
      cd /gluten &&
      source dev/vcpkg/env.sh --build_tests=OFF --enable_s3=OFF --enable_gcs=OFF --enable_hdfs=OFF --enable_abfs=OFF &&
      tar -C dev/vcpkg --exclude=.vcpkg/buildtrees --exclude=.vcpkg/packages --exclude=.vcpkg/downloads \
          -czf /out/dot-vcpkg.tar.gz .vcpkg &&
      tar -C dev/vcpkg -czf /out/vcpkg_installed-$VCPKG_TRIPLET.tar.gz vcpkg_installed/$VCPKG_TRIPLET'
}
run_vcpkg linux/arm64  gluten-jdk8:glibc2.28        /Users/yanghuafeng/IdeaProj/gluten        aarch64
run_vcpkg linux/amd64  gluten-jdk8:glibc2.28-amd64  /Users/yanghuafeng/IdeaProj/gluten-amd64  x86_64
```

- 这一步和方案一的首轮构建做的是同一件事，结果留在源码目录的 `dev/vcpkg/vcpkg_installed/` 里，方案一直接复用。amd64 这一步在 Mac 上走 Rosetta，耗时最长。
- GitHub 经代理偶尔断连，vcpkg 会因此中断。直接重跑同一条命令即可，已装好的包会保留。
- 对象存储连接器需要在联网阶段就确定：方案二的内网脚本默认只开 HDFS。要开 S3 等连接器，这一步的 `source` 命令要加上对应的 `--enable_s3=ON`（它决定编出哪些依赖库），内网执行 `run.sh` 时再设置环境变量 `ENABLE_S3=ON`。

### 3.6 Maven 仓库

用一个全新的空仓库目录，对每个架构各跑一次 Java 侧构建，让这个目录恰好只包含 Gluten 需要的依赖和插件：

```bash
mkdir -p $KIT/maven/repository
MVN_ARGS="-Dmaven.repo.local=/out/repository clean package -Pbackends-velox -Pspark-3.4 -Dhadoop.version=3.2.2 -DskipTests"

docker run --rm --platform linux/arm64 \
  -v /Users/yanghuafeng/IdeaProj/gluten:/gluten -v $DOCKER/maven-settings.xml:/root/.m2/settings.xml:ro \
  -v $KIT/maven:/out gluten-jdk8:glibc2.28 \
  bash -c "cd /gluten && ./build/mvn $MVN_ARGS"

docker run --rm --platform linux/amd64 \
  -v /Users/yanghuafeng/IdeaProj/gluten-amd64:/gluten -v $DOCKER/maven-settings.xml:/root/.m2/settings.xml:ro \
  -v $KIT/maven:/out gluten-jdk8:glibc2.28-amd64 \
  bash -c "cd /gluten && ./build/mvn $MVN_ARGS"

tar -C $KIT/maven -czf $KIT/maven/repository.tar.gz repository
rm -rf $KIT/maven/repository
```

- 两个架构必须都跑：仓库里有少量按架构区分的构件（例如 `protoc` 的可执行文件）。
- Maven 参数必须和内网构建时完全一致，否则内网缺依赖。换 profile 就要重新做这一步。
- `maven-settings.xml` 必须挂载，原因见 README 第 4.1 节。
- 这一步不依赖原生库，产物 jar 里没有 `.so`，不能用于上线。

### 3.7 脚本、校验和、总包

```bash
cp $DOCKER/offline/*.sh $KIT/offline/
cd $KIT && find . -type f ! -name SHA256SUMS -exec shasum -a 256 {} \; > SHA256SUMS
cd ~ && tar -cf gluten-offline-kit-1.8.0.tar gluten-offline-kit-1.8.0
```

离线包里的压缩文件都已经是压缩格式，总包不再压缩，方便摆渡工具断点续传。

## 4. 第二阶段：内网构建

### 4.1 内网节点的要求

| 项 | 要求 |
|---|---|
| 架构 | x86_64（海光）或 aarch64（鲲鹏），每种架构至少一台 |
| Docker | 已安装，当前用户有权限 |
| glibc | 不低于 2.28（`ldd --version`），镜像里的工具链依赖这个基线 |
| 内存 | 不低于 32G，建议 64G 以上 |
| 磁盘 | 工作目录不少于 100G |

### 4.2 步骤

```bash
# 1. 校验并解开离线包
sha256sum -c SHA256SUMS
tar -xf gluten-offline-kit-1.8.0.tar && cd gluten-offline-kit-1.8.0

# 2. 在 x86 节点和 arm64 节点上各执行一次；NUM_THREADS 按节点可用内存设置
NUM_THREADS=32 bash offline/run.sh "$PWD" /data/gluten-build

# 3. 产物
ls out/
#   x86 节点：  gluten-velox-bundle-spark3.4_2.12-linux_amd64-1.8.0.jar
#   arm64 节点：gluten-velox-bundle-spark3.4_2.12-linux_aarch64-1.8.0.jar
```

`run.sh` 按节点架构选择镜像（首次运行时从离线包导入），然后以 `--network none` 启动容器执行 `in-container-build.sh`。构建日志在工作目录的 `logs/` 下：`native.log` 是 Velox 和 Gluten C++，`maven.log` 是 Java 部分。

`NUM_THREADS` 不设置时等于节点的逻辑核数，在大内存节点上会偏高。本机实测 8 路并行编译 Velox 时容器内存占用峰值为 13.3G，可以按每个线程 2G 估算，例如 64G 内存的节点设为 32。编译进程被 OOM 杀掉的表现是退出码 137。

### 4.3 校验与上线

两个架构的产物按 README 的步骤处理：

1. README 第 2.6 节：校验产物的架构、glibc 版本上限、动态依赖和构建信息。
2. README 第 2.7 节：合并成一个 jar。
3. README 第 2.8 节：上线配置和验证步骤。

在鲲鹏节点上构建的产物，编译参数是 `-mcpu=neoverse-n1`，不能拿到其他型号的 ARM 服务器上运行。集群里只有鲲鹏 920 时没有问题。

## 5. 重复构建和修改代码

- **只改 Java/Scala**：修改工作目录 `/data/gluten-build/gluten` 里的源码，重跑 `run.sh`。原生部分会增量编译，Java 部分重新打包。
- **改 C++ 或升级 Gluten 版本**：换新的离线包。Gluten 版本变化时，Velox 的锁定提交、Maven 依赖、vcpkg 依赖都可能变化，必须重新执行第一阶段。

## 6. 没有 Docker 的节点

把镜像导出成根文件系统，在内网节点上解开后用 `chroot` 进入，得到和容器完全相同的构建环境：

```bash
# 联网机器
id=$(docker create gluten-jdk8:glibc2.28)
docker export $id | gzip > $KIT/images/rootfs-aarch64.tar.gz && docker rm $id

# 内网节点（需要 root）
mkdir -p /opt/gluten-rootfs && tar -xzf rootfs-aarch64.tar.gz -C /opt/gluten-rootfs
mount --bind /proc /opt/gluten-rootfs/proc && mount --bind /dev /opt/gluten-rootfs/dev
mkdir -p /opt/gluten-rootfs/work /opt/gluten-rootfs/out
cp -r gluten-offline-kit-1.8.0 /opt/gluten-rootfs/kit
chroot /opt/gluten-rootfs /bin/bash -c 'source /opt/rh/gcc-toolset-13/enable && bash /kit/offline/in-container-build.sh'
```

这条路径没有实测过。镜像里的程序要求节点 glibc 不低于 2.28。

## 7. 如果要求第三方库也在内网编译

**实测不可行，不要按这个方向设计。** Gluten 的 `dev/vcpkg/vcpkg-configuration.json` 用 5 个 GitHub 上的 git registry 管理 boost、google-cloud-cpp、libsodium、upb、libunwind 这些包的版本。`vcpkg install` 每次启动都会先向 GitHub 拉取 registry 信息，这一步失败后直接报所有 registry 里的包"不存在"并退出。把 registry 的 git 缓存和二进制缓存都放进离线包也不行，断网下 1 秒内失败。

所以方案二采用第 2 节的做法：依赖库在联网机器上编好，内网只编译 Velox、Gluten C++ 和 Java/Scala。

如果制度上确实要求所有第三方库都在内网编译，需要先改造 Gluten 的 vcpkg 配置，把 git registry 换成随离线包携带的本地目录 registry。这个改造工作量和风险都比较大，本文没有验证。

如果要求的是"依赖库的源码可追溯"，有两条代价小得多的路：

- 离线包里一并带上 `dev/vcpkg/.vcpkg/downloads`（各依赖的源码包，约 120 个压缩包，与架构无关）和对应的 SHA512 清单，作为审计材料。
- 依赖库的编译发生在联网机器上，用的是与内网完全相同的镜像和锁定版本，产物随离线包一起过摆渡审批。

## 8. 验证记录

2026-12-24 在本机完成的验证（arm64）：

- **内网脚本断网运行**：容器以 `--network none` 启动（只有 `lo`，域名解析失败），执行 `offline/in-container-build.sh`。从解压离线包到 Velox 的 CMake 配置完成不到 1 分钟，随后开始编译，编到第一个目标的 545/932 步时手动停止；全程日志里没有任何联网相关的输出，编译参数是 `-march=armv8-a+crc+crypto`。
- **`run.sh` 按文档用法冒烟**：在宿主机上执行 `NUM_THREADS=4 bash offline/run.sh <离线包目录> <工作目录>`，确认容器的网络模式是 `none`，挂载点和 `NUM_THREADS` 的传递正确，并进入编译。这个测试发现并修复了一个问题：macOS 的 `uname -m` 返回 `arm64`，Linux 返回 `aarch64`，两个脚本现在两种写法都接受。
- **vcpkg 在断网下不能工作**：见第 7 节。
- **CMake 工具链不调用 vcpkg**：`vcpkg.cmake` 只在 manifest 模式下执行 vcpkg 可执行文件，Gluten 的 `toolchain.cmake` 强制 classic 模式。
- **Java 侧断网构建**：容器加 `--network none`、Maven 加 `-o`，使用预先填充的本地仓库，实测 2 分 44 秒，构建成功。
- **Maven 仓库填充**：用全新的空仓库对 arm64 跑一次 Java 侧构建，下载 2025 个构件，耗时 20 分钟，仓库 641M，构建成功。
- **两个架构的 jar 内容一致**：arm64 和 amd64 的 Java 侧产物各有 14097 个条目，没有一方独有的条目；逐项比对 CRC，只有 `gluten-build-info.properties`（记录了构建时间戳）不同。
- **vcpkg 依赖阶段可以断点续跑**：下载中断后重跑，已装好的包保留。HDFS-only 配置共 127 个包，8 路并行，期间因 GitHub 断连重启 6 次，全部完成；装好后 `vcpkg_installed` 1.5G，619 个静态库。
- **Velox 源码**：`get_velox` 拉到的提交是 `0a477fa8`，与 Gluten `v1.8.0` 锁定的分支 `dft-2026_10_23` 一致，该提交没有子模块。Velox 脚本里 `ARM_BUILD_TARGET` 的默认值是 `local`，所以在鲲鹏节点上构建时会自动按 CPU 型号选择 `-mcpu`。

离线包各部分的实测体积（压缩后）：

| 部分 | 体积 |
|---|---|
| `images/gluten-jdk8-glibc2.28-arm64.tar.gz` | 1.7G（`docker save` 加 `gzip`） |
| `images/gluten-jdk8-glibc2.28-amd64.tar.gz` | 1.8G |
| `src/gluten.tar.gz` | 320M |
| `src/velox_ep.tar.gz` | 225M |
| `vcpkg/aarch64/dot-vcpkg.tar.gz` | 145M |
| `vcpkg/aarch64/vcpkg_installed-arm64-linux-neon.tar.gz` | 321M |
| `vcpkg/x86_64/*` | 未制作，体积与 arm64 部分相当 |
| `maven/repository.tar.gz` | 560M |

尚未验证：

- 完整的端到端离线构建。断网验证构建在 Velox 第一个目标编到 545/932 步（约 29 分钟，8 路并行，容器内存占用峰值 13.3G）时手动停止，没有走到 Gluten C++ 和 Java 部分。
- amd64 路径（脚本按架构分支，逻辑相同）。
- 第 6 节的 `chroot` 方式。
- 在内网节点上的实际运行。本机的断网验证用的是同一个镜像和同一份脚本，差别只在硬件。

## 9. 本机离线包的现状

目录 `~/gluten-offline-kit-1.8.0/`（5.0G）里是已经按第 3 节做好的部分：

| 第 3 节的步骤 | arm64 | amd64 |
|---|---|---|
| 3.2 导出镜像 | 已完成 | 已完成 |
| 3.3 Velox 源码 | 已完成（与架构无关） | 同左 |
| 3.4 Gluten 源码 | 已完成（与架构无关） | 同左 |
| 3.5 vcpkg 依赖库 | 已完成 | **未做** |
| 3.6 Maven 仓库 | 已完成 | 构建被中断，但它需要的构件已经下载进仓库 |
| 3.7 校验和与总包 | 未做 | 未做 |

摆渡之前要补三件事：

1. 执行 3.5 的 amd64 那一行。这一步在 Mac 上走 Rosetta，是整个离线包里最耗时的一步。
2. 重新执行 3.6 的 amd64 命令并重新打包 `repository.tar.gz`，确保仓库对 amd64 是完整的。
3. 执行 3.7 生成校验和与总包。

另外，第 3.6 节往一个空仓库填充依赖需要下载约 2000 个构件，实测 arm64 用了 20 分钟（阿里云镜像）。
