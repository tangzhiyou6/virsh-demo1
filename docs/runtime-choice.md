# 运行时怎么选：Lima(vz) / libvirt+QEMU / Apple container / libkrun

本仓库现在有（或本机已有）四条跑 Linux 的路子。它们不是互相替代关系，
按"要隔离什么、要持久什么、要不要 GPU/快照"分工最省事。

> 性能数据见 [bench/RESULTS.md](../bench/RESULTS.md)；本文只讲定位、边界和实践。

## 1. TL;DR：三层分工

| 层 | 用什么 | 干什么 |
|---|---|---|
| 一次性 / 不可信 | `container run --rm`（Apple container） | 跑一次工具、试不可信代码，用完即弃 |
| 持久工作机 | lima `fedora44`（或 `container machine`） | 日常 Linux 开发环境，SSH 进去干活 |
| 快照 / 内核实验 | libvirt `my-vm` + QEMU | 要 `virsh snapshot-create`、gdb、自定义设备时才开 |
| GPU / AI 容器 | podman machine + **libkrun** | 需要把 Mac GPU 透给容器时（molten-vk 路线） |

## 2. 四个东西的定位

| | 是什么 | 一 VM 几容器 | 关键能力 | 关键短板 |
|---|---|---|---|---|
| Apple `container` | 运行时，无 dockerd，per-user launchd 服务 | **1 容器 1 微 VM** | 隔离强、启动快、Rosetta 跑 amd64、OCI 兼容 | 无 daemon/socket、compose 是插件、密度低 |
| `container machine` | 同一框架上的**持久**轻量 Linux 环境（WWDC26） | 多容器（1 台 VM） | 像容器一样快、像 VM 一样持久、免 ssh 管理 | 生态还新，能力面比完整 VM 少 |
| **libkrun** | **VMM 库**（不是运行时） | — | podman machine 的 provider；**GPU 直通** | 不是容器 CLI，切 provider 有破坏性 |
| lima / QEMU | 完整 VM | 多容器（你自己在里面装） | 可快照（QEMU）、可定制、YAML 可入库 | vz 上没快照；QEMU 在 macOS 是二等公民 |

**最容易搞错的点**：`libkrun` 不是"Apple container 的替代品"。前者解决
"podman 更轻 + 能吃到 GPU"，后者解决"单容器安全隔离 + 启动快"。

## 3. 决策表

| 你的目标 | 首选 | 说明 |
|---|---|---|
| 跑一次不可信/一次性工具 | `container run --rm` | 最快、隔离最好 |
| 一个持久 Linux 开发环境 | `container machine` 或 lima VM | 前者更轻；后者可定制、YAML 可版本化 |
| docker/podman + compose + k8s 工具链 | podman machine（libkrun）/ Colima / Lima | 你需要真 docker 语义 |
| 容器里吃 GPU / 跑模型 | podman machine + **libkrun** | macOS 上 GPU 直通基本只有这条路 |
| 快照、内核调试、自定义设备、跨架构 | **libvirt + QEMU** | 别在这上面省事 |
| 要 GUI/3D 桌面的 Linux | lima（vz） | QEMU 在 macOS 上没有可用 GPU 加速 |

## 4. Apple container 实践清单

1. **服务模型**：没有常驻 dockerd，是 per-user launchd，重启机器后不会自己起来。
   ```bash
   ./container.sh up                # 数据目录在外置盘，别裸跑 container system start
   container system status
   container system df          # 镜像/容器/卷占用
   ```
2. **脚本里用全限定镜像名**，别依赖 docker 的默认前缀解析：
   ```bash
   container run --rm -it docker.io/library/alpine:3.22 sh
   ```
3. **持久化只能靠显式挂载**。匿名卷会随容器删除被清掉（1.x 行为），数据不要放里面：
   ```bash
   container run --rm -v "$PWD":/work -w /work docker.io/library/golang:1.24 go test ./...
   # 脚本里更稳的写法：--mount type=bind,source=...,target=...
   ```
4. **跨架构用 `--rosetta` 但别误解它**：用户态翻译 x86_64 二进制，内核仍是 arm64，
   `uname -m` 不会变。要"完整 x86 环境"还是得 QEMU/TCG。
5. **网络按"每容器一台 VM"想**：容器之间不共享 netns，互访要显式建 network；
   `-p` 发布端口；`container system dns` 管本地域名；
   `--publish-socket` 把容器内 unix socket 直接映射到宿主机（比 TCP 转发省一层）。
6. **`container compose` 是插件不是内建**（1.7.1 实测报
   `Plugins are unavailable. Start the container system services and retry`）。
   简单栈可用；复杂编排（depends_on、build cache、healthcheck、多网络）回 podman/lima。
7. **构建走 `container build` 的 Dockerfile 子集**：CI 里固定 digest，别依赖 BuildKit 专属特性。
8. **内核可钉版本**：`container system kernel set`（1.7.1 只有 `set`），做可复现环境时一起记录。
9. **密度预期别搞错**：VM-per-container 隔离强，但每容器有 VM 固定开销。
   它是"开发沙箱 / 单容器服务"模型，不是 K8s 节点，别堆 100 个 sidecar。

## 5. container machine 实践

想要"持久 Linux 环境"时，用它而不是长跑 `container run -d`：

```bash
container machine create alpine:3.22 --name dev
container machine run -n dev -- uname -a
container machine set -n dev cpus=4 memory=8G home-mount=ro   # 改配置，重启生效
container machine list
container machine stop dev && container machine delete dev
```

也可以走仓库里的封装：`./container.sh machine {list|start [名字]|stop [名字]|rm <名字>|shell [名字]|inspect [名字]}`
（`machine start` 用 `machine run -- true` 引导，CLI 本身没有 start 子命令；
`machine shell` 直接进 VM，停着会自动引导）。

注意 machine 的镜像是**当根文件系统引导**的，必须自带 `/sbin/init`：官方
`fedora`/`ubuntu`/`debian` 容器镜像不行（报 `no PID data from sync pipe`），
Alpine 可以，Fedora 要用 `quay.io/fedora/fedora-bootc:44` 这类 bootc 镜像。
另外引用必须写成镜像库里的全名（走镜像站的是 `docker.m.daocloud.io/...`），
短名会触发 Docker Hub 连接超时。
Debian/Ubuntu 没有 bootc 镜像时，可以用 `container run/cp/commit` 给它补一个最小
`/sbin/init` 再建 machine（见 README 10.5），代价是没有 systemd。

## 6. libkrun 实践

**主流路径只有一条：podman machine + krunkit provider。**

```bash
brew install podman krunkit          # 本机 brew 有 libkrun 1.19.8 / krunkit 的 arm64 bottle
# 让 machine 走 libkrun（二选一）：
#   ~/.config/containers/containers.conf -> [machine] provider="libkrun"
#   或环境变量 CONTAINERS_MACHINE_PROVIDER=libkrun
podman machine init && podman machine start
podman run --rm -it docker.io/library/alpine uname -a
```

- **换 provider 是破坏性的**：官方建议先 `podman machine reset`，它会删掉所有
  machine 和镜像缓存 —— 先备份。
- **用它的核心理由是 GPU 直通，不是"更快"**：libkrun 依赖里有 `molten-vk`（本机
  `brew info libkrun` 实测），`ramalama` 在 macOS 上要 GPU 也强制要求 libkrun provider。
- **`krunvm` 不在 brew core**（`brew search krun` 只有 `krunkit/libkrun/libkrunfw`），
  别把它写进团队标准流程。
- **不要用它求快照/迁移/内核调试**：那些仍然是 QEMU + libvirt 的领域。

## 7. 反模式

- 把 Apple `container` 当 docker 直替去跑 CI：没有 `docker.sock`、compose 是插件、
  BuildKit 特性缺失，脚本会碎。
- 为了"快"把需要快照的工作负载从 libvirt 搬到 vz：`limactl snapshot` 在 vz 上是
  `unimplemented`（本仓库实测）。
- 在 macOS 上为了 GPU 折腾 QEMU：virgl 基本不可用，直接上 libkrun。
- 用 `container machine` 替代"需要 systemd/内核模块/自定义设备"的完整 VM。

## 8. 本文的事实来源

本机实测（`container` 1.7.1，macOS 27.2.1，Apple M5 Pro）：

- CLI 面：`machine` 子命令、`system kernel set` / `system df` / `system dns`、
  `run --rosetta` / `--publish-socket` / `--mount` / `-v` 均来自 `container --help` 输出。
- 2026-12-13 已在把数据目录迁到 `/Volumes/Samsung/data/apple-container` 后真实跑通：
  Alpine arm64 容器、vmnet 网络、bind mount、命名卷、centos7-test（amd64/Rosetta）、
  `container machine dev` 均验证通过（详见 [README 第 10 节](../README.md)）。
  两个关键前提：卷必须 `Owners: Enabled`（否则 launchd 拒绝 bootstrap 服务 plist）；
  复制数据必须保留稀疏文件（用 `cp -a`，别用 `ditto`）。
- `brew info libkrun` 显示 1.19.8 + 依赖 `libkrunfw/libepoxy/molten-vk`。

外部资料：[apple/container](https://github.com/apple/container)、
[WWDC25 Meet Containerization](https://developer.apple.com/videos/play/wwdc2025/346/)、
[WWDC26 container machines](https://developer.apple.com/videos/play/wwdc2026/389/)、
[Podman and libkrun](https://blog.podman.io/2024/07/podman-and-libkrun/)、
[Podman Desktop 1.21（libkrun 成为 macOS 默认 provider）](https://podman-desktop.io/blog/podman-desktop-release-1.21)、
[libkrun](https://github.com/libkrun/libkrun)、
[ramalama macOS：GPU 需要 libkrun](https://github.com/containers/ramalama/blob/main/docs/ramalama-macos.7.md)。
