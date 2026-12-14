# virsh-demo1 — Fedora 44 虚拟机（libvirt + QEMU/HVF on macOS）

一个真正可用（正在运行）的 **Fedora Linux 44 (Cloud Edition) aarch64** 虚拟机：
UEFI 引导、HVF 硬件加速、20 GiB 系统盘、cloud-init 自动初始化、
SSH（密钥 + 密码）和串口控制台均可登录。

```
virsh -c qemu:///system define my-vm.xml   # 你给的原命令（Linux 上可直接用，见“qemu:///system 说明”）
virsh -c qemu:///session define my-vm.xml  # 本机 macOS 上实际使用的命令
```

## 1. 结论先行：本机为什必须用 `qemu:///session`

| 尝试 | 结果 |
|---|---|
| `virsh -c qemu:///system list` | `error: internal error: unexpected qemu URI path '/system', try qemu:///session` |

原因：Homebrew 版 libvirt 的守护进程以**普通用户**身份运行，非 root 守护进程会
直接拒绝 `/system` 的 URI（libvirt 用 `geteuid()` 判定"特权模式"）。macOS 上
`sudo` 起 root 守护进程既不被推荐也不必要——`qemu:///session` 与 `qemu:///system`
用的是同一套 libvirtd/virtqemud，只是权限模型不同。

**在 Linux 主机上**（root 拥有的 `libvirtd` 或 `virtqemud`），你给的那条命令
`virsh -c qemu:///system define my-vm.xml` 可以直接使用，`my-vm.xml` 只需两处调整：

```diff
-  <domain type='hvf'>
+  <domain type='kvm'>
-    <emulator>/opt/homebrew/bin/qemu-system-aarch64</emulator>
+    <emulator>/usr/bin/qemu-system-aarch64</emulator>   <!-- 或整行删除让 libvirt 自动选择 -->
-  <qemu:commandline> … </qemu:commandline>
+    <interface type='user'><model type='virtio'/></interface>
```
（Linux 上 libvirt 自带 slirp，网络直接写 `<interface type='user'>` 即可；
macOS 这份 libvirt 编译时没有 slirp，才用 `qemu:commandline` 兜底，见第 4 节。）

## 2. 本机环境

| 项 | 值 |
|---|---|
| 主机 | macOS (Darwin 27.2.0), Apple Silicon arm64, 24 GiB RAM / 15 vCPU |
| QEMU | 11.1.4（Homebrew） |
| libvirt | 12.10.0（Homebrew，modular daemon `virtqemud`） |
| 加速 | `hvf`（libvirt capabilities 中对 aarch64 提供 `<domain type='hvf'/>`） |
| 固件 | `edk2-aarch64-code.fd` + `edk2-arm-vars.fd`（libvirt firmware 自动选择） |
| 镜像 | `Fedora-Cloud-Base-Generic-44-1.7.aarch64.qcow2`（清华 TUNA 镜像站） |

## 3. 交付物

```
my-vm.xml                      # 域定义（define 用的就是它）
disks/my-vm.qcow2              # 20 GiB qcow2 覆盖盘，backing = images/ 下的官方镜像
images/Fedora-Cloud-Base-Generic-44-1.7.aarch64.qcow2   # 基础镜像（只读，不要动）
seed/user-data, seed/meta-data # cloud-init 配置
seed/seed.iso                  # 卷标 CIDATA 的 NoCloud seed（hdiutil makehybrid 生成）
.ssh/id_ed25519(.pub)          # 登录用密钥，已写入 guest 的 fedora 用户
vm.sh                          # 日常操作助手：up/down/status/ssh/console/daemon/define/xml
```

虚拟机的实际参数：4 vCPU / 4 GiB RAM / 20 GiB 磁盘 / virtio-blk + virtio-scsi(CDROM) /
virtio-net / virtio-rng / QEMU guest agent 通道 / 串口 pty / VNC(127.0.0.1)。

## 4. 关键细节（都是踩过的坑）

1. **GICv3 必须显式声明**。默认 `gic-version=2` 会让 QEMU 直接报
   `HVF does not support GICv2 emulation` 并退出。XML 里已写 `<gic version='3'/>`。
2. **UEFI 用 firmware 自动选择**。`<os firmware='efi'>` + `machine='virt'` 让 libvirt 找到
   `60-edk2-aarch64.json`，自动生成 pflash0/pflash1 和 NVRAM
   （`~/.config/libvirt/qemu/nvram/my-vm_VARS.fd`）。
3. **网络只能走 `qemu:commandline`**。这份 Homebrew libvirt 没有编译 slirp 支持
   （`libvirt_driver_qemu.dylib` 里连 `slirp` 字符串都没有），也没有 `dnsmasq`，
   所以 `<interface type='user'>` 会失败：
   `Unable to create TAP devices on this platform: Function not implemented`；
   `default` NAT 网络也无法启动。改为把网卡参数直接透传给 QEMU：

   ```xml
   <qemu:commandline>
     <qemu:arg value='-netdev'/>
     <qemu:arg value='user,id=net0,hostfwd=tcp:127.0.0.1:2222-:22'/>
     <qemu:arg value='-device'/>
     <qemu:arg value='virtio-net-pci,netdev=net0,addr=0x8'/>
   </qemu:commandline>
   ```
   - `<qemu:commandline>` 必须是 `<domain>` 的**直接子元素**（放在 `<devices>` 里会被忽略），
     且 `<domain>` 上要声明 `xmlns:qemu='http://libvirt.org/schemas/domain/qemu/1.0'`。
   - `addr=0x8` 是给网卡指定的 PCIe 槽位：不指定的话 QEMU 会抢占 libvirt 已占用的 slot 1，
     启动时报 `PCI: slot 1 function 0 not available … in use by virtio-net-pci`。
   - 副作用：`virsh domiflist` 看不到这张网卡（libvirt 不知道它），但 guest 内 `enp0s8` 正常，
     且 `hostfwd` 把 guest 的 22 端口映射到宿主 `127.0.0.1:2222`。
4. **cloud-init seed** 用 `hdiutil makehybrid -iso -joliet -default-volume-name cidata` 生成。
   注意：这样只写了 Joliet 目录，文件名是 UTF-16，用 `grep` 在 ISO 里搜 `user-data` 是搜不到的，
   但 Linux 挂载后完全正常（已验证 `DataSourceNoCloud [seed=/dev/sr0]`）。

## 5. 已验证的结果

```
$ virsh -c qemu:///session dominfo my-vm
Name:           my-vm
State:          running
CPU(s):         4
Max memory:     4194304 KiB

$ virsh -c qemu:///session domifaddr my-vm --source agent
 enp0s8   52:54:00:12:34:56   ipv4   10.0.2.15/24

$ ssh -i .ssh/id_ed25519 -p 2222 fedora@127.0.0.1 '…'
NAME="Fedora Linux"
VERSION="44 (Cloud Edition)"
6.19.10-300.fc44.aarch64     # 内核
4                            # nproc
/dev/vda2  20G  678M  19G  4% /   # cloud-init growpart 已把根分区扩到 20 GiB
active  sshd
active  qemu-guest-agent     # 磁盘/网络/内存信息可经 agent 查询
https=200                    # guest 内可直接访问外网（经 QEMU user-mode NAT）
```

登录方式：

```bash
# 1) SSH（推荐，key 免密；也可用密码 fedora/fedora）
ssh -i .ssh/id_ed25519 -p 2222 fedora@127.0.0.1

# 2) 串口控制台（VNC 亦可：virsh vncdisplay my-vm → 127.0.0.1:0）
virsh -c qemu:///session console my-vm          # 退出按 Ctrl+]
```

## 6. 日常操作

```bash
V="virsh -c qemu:///session"     # 直接用，不需要设置任何环境变量

$V list --all
$V domstate my-vm
$V reboot my-vm
$V shutdown my-vm              # ACPI 关机
$V destroy my-vm               # 强制断电
$V undefine my-vm --nvram      # 删定义（带 NVRAM 时必须加 --nvram）
$V dumpxml my-vm > my-vm.xml   # 导出当前（已规范化的）XML
virt-xml-validate my-vm.xml domain
```

或者用助手脚本（会先确保守护进程在跑）：

```bash
./vm.sh up          # 启动 VM，并等 SSH 就绪
./vm.sh status      # 域状态 + guest IP + 进程
./vm.sh ssh         # 免密登录（可跟命令：./vm.sh ssh 'uname -r'）
./vm.sh console     # 串口控制台，Ctrl+] 退出
./vm.sh down        # 优雅关机
./vm.sh daemon      # 看 virtqemud 是否在跑
./vm.sh define      # 按当前目录重新 define（路径搬动后用它）
./vm.sh xml         # dumpxml --inactive（看注册的磁盘路径）
```

### 守护进程，以及「域未运行」这个坑

域定义存在 `~/.config/libvirt/qemu/my-vm.xml`，**任何**守护进程都能把它列出来，
但只有真正持有 qemu 进程的那个实例里它才是 running。客户端连哪个 socket 由
`XDG_RUNTIME_DIR` 决定（默认 `~/.cache/libvirt/virtqemud-sock`）。

所以踩过一次坑：如果一边用 `XDG_RUNTIME_DIR=/tmp/xxx` 起了守护进程并启动 VM，
另一边直接用 `virsh -c qemu:///session console my-vm`，就会连到 `~/.cache/libvirt` 下
由客户端自动拉起的 `virtqemud --timeout=120`，那个实例里域是 **shut off**：

```
$ virsh -c qemu:///session console my-vm
错误：域未运行          # ← 不是 VM 挂了，是连错了守护进程
```

正确做法：**只跑一个守护进程，并用默认运行目录**，然后普通 `virsh` 命令就直接可用。

```bash
# 查看是否有多个实例（应当只有一个）
pgrep -fl virtqemud
ls -l ~/.cache/libvirt/virtqemud-sock

# 启动（brew services start libvirt 起的是废弃的单体 libvirtd，12.10 不会创建
# virtqemud-sock，客户端会报 Failed to connect socket … virtqemud-sock）
/opt/homebrew/opt/libvirt/sbin/virtqemud -f /opt/homebrew/etc/libvirt/virtqemud.conf -d
```

这样起的守护进程不会随登录自启；重启电脑后跑一次 `./vm.sh up`（它会顺手把守护进程拉起来）。

> 更稳的「域未运行」自查顺序：
> 1. `pgrep -fl virtqemud` — 是不是两个实例？
> 2. `echo "${XDG_RUNTIME_DIR:-<unset>}"` — 有没有被设成非默认目录？
> 3. `virsh -c qemu:///session domstate my-vm` — 在**同一个 shell 环境**里看状态。

## 7. 从零复现

```bash
# 1. 基础镜像
curl -L -o images/Fedora-Cloud-Base-Generic-44-1.7.aarch64.qcow2 \
  https://mirrors.tuna.tsinghua.edu.cn/fedora/releases/44/Cloud/aarch64/images/Fedora-Cloud-Base-Generic-44-1.7.aarch64.qcow2

# 2. 系统盘（20 GiB 覆盖盘，保留基础镜像不被修改）
qemu-img create -f qcow2 -F qcow2 \
  -b "$PWD/images/Fedora-Cloud-Base-Generic-44-1.7.aarch64.qcow2" disks/my-vm.qcow2 20G

# 3. cloud-init seed
rm -rf /tmp/cidata && mkdir -p /tmp/cidata && cp seed/user-data seed/meta-data /tmp/cidata/
hdiutil makehybrid -iso -joliet -default-volume-name cidata -o seed/seed.iso /tmp/cidata

# 4. 定义 + 启动（define 前会把 XML 里的路径渲染成当前目录的绝对路径）
./vm.sh define
./vm.sh up
```

## 8. 搬家 / 重命名目录后报 `Cannot access storage file`

```
错误：启动域 'my-vm' 失败
错误：Cannot access storage file '…/virsh-demo1/seed/seed.iso': No such file or directory
```

两个原因叠在一起，都不是文件真的丢了：

1. **域定义里记的是老路径**。`my-vm.xml` 为了可移植写成相对路径
   （`virsh-demo1/disks/my-vm.qcow2`），而 libvirt 是拿**当时 cwd** 把它解析成绝对
   路径再存进 `~/.config/libvirt/qemu/my-vm.xml` 的。仓库一搬（iCloud → `/Volumes/Samsung`），
   注册的域仍然指着 iCloud。`./vm.sh up` 现在会先比对
   `virsh dumpxml --inactive` 里的路径，不一致就按当前目录自动 `define`，所以这个坑已自愈；
   也可以手动 `./vm.sh define`。
2. **qcow2 覆盖盘里写死了 backing file 的绝对路径**。搬目录后
   `disks/my-vm.qcow2` 指向的 `images/…qcow2` 也失效，表现为
   `Cannot access backing file …`。基础镜像内容没变、只是换了位置，用 `-u`
   只改指针、不重写数据：

```bash
qemu-img rebase -u -F qcow2 \
  -b "$PWD/images/Fedora-Cloud-Base-Generic-44-1.7.aarch64.qcow2" \
  disks/my-vm.qcow2

qemu-img info --backing-chain disks/my-vm.qcow2   # 校验链可读
./vm.sh up
```

> 排查顺序：`./vm.sh xml | grep "source file"` 看注册的路径 →
> `qemu-img info disks/my-vm.qcow2 | grep backing` 看覆盖盘指向 →
> 再 `./vm.sh define && ./vm.sh up`。
> 顺带一提，外置盘的卷名变化会重挂到新路径，所以尽量固定目录名，别把 VM 放在 iCloud
> 「桌面与文稿」这类会被系统搬家的目录里。

## 9. Lima 版：同一台 Fedora 44，不用 libvirt

`fedora44.yaml` + `lima.sh`：用 macOS 原生 `Virtualization.framework`（Lima 的 `vz` 驱动）
跑同一个 Fedora Cloud Base 44 aarch64，省掉 libvirt/QEMU 那一整套，冷启动 10 秒左右。

| 项 | 值 |
|---|---|
| Lima | 2.3.1（Homebrew），`vmType: vz` |
| 实例 | `fedora44`，4 vCPU / 4 GiB / 20 GiB，镜像复用仓库里的官方 qcow2（sha256 与 Lima 模板一致） |
| 用户 | `fedora`（uid 501），家目录 `/home/fedora.guest` |
| SSH | `127.0.0.1:22022` → guest 22（my-vm 的 hostfwd 占了 2222，这里避开） |

```bash
./lima.sh up                    # 创建/启动并等 SSH 就绪
./lima.sh ssh                   # 免密登录，可跟命令：./lima.sh ssh 'uname -r'
./lima.sh status                # limactl list + 端口占用
./lima.sh shell                 # 走 limactl shell（用 lima 自己的密钥）
./lima.sh stop                  # 关机
./lima.sh delete                # 连实例盘一起删（$LIMA_HOME/fedora44）

# 或者直接 ssh（密钥 / 密码 fedora:fedora，仅绑 127.0.0.1）
ssh -i .ssh/id_ed25519 -p 22022 -o UserKnownHostsFile=.ssh/known_hosts fedora@127.0.0.1
# 去掉 -o UserKnownHostsFile=.ssh/known_hosts 也行，只是首次连会问一次 "yes"
# 也可以直接用 lima 生成的 Host 别名（主机密钥已由 lima 钉住）：
ssh -F .lima/fedora44/ssh.config lima-fedora44
```

### 三个必须知道的点

1. **`LIMA_HOME` 只认一套**。`lima.sh` 用 `${LIMA_HOME:-$PWD/.lima}`：shell 里已经
   设过 `LIMA_HOME`（例如外置盘 `/Volumes/Samsung/data/lima-data`）就沿用，
   否则落在仓库的 `.lima/`。裸跑 `limactl list` 显示"No instance found"就是没对上，
   用 `LIMA_HOME=<同一目录> limactl list` 查。**两套 `LIMA_HOME` 会出现两个同名
   `fedora44`**：改目录后先 `limactl list` 确认 `DIR` 再操作。
2. **关掉 containerd**。`containerd: {system: false, user: false}`：这个演示不需要容器，
   不关的话 Lima 会去 `~/Library/Caches/lima` 下载 nerdctl，装不上就直接 fatal。
3. **密码登录要抢在 cloud-init 前面**。sshd 对同一关键字只认**首次出现**的值，
   而 cloud-init 的 `50-cloud-init.conf` 写了 `PasswordAuthentication no`，
   所以配置必须落成 `/etc/ssh/sshd_config.d/00-lima-demo.conf`（`60-` 之类改不动）。

### 从零复现

```bash
export LIMA_HOME=/Volumes/Samsung/data/lima-data   # 与 lima.sh 保持一致
limactl start --name=fedora44 --tty=false ./fedora44.yaml
./lima.sh ssh 'cat /etc/os-release | head -3; uname -r; nproc; df -h / | tail -1'
```

实测（2026-12-12）：

```
NAME="Fedora Linux"          VERSION="44 (Cloud Edition)"
6.19.10-300.fc44.aarch64     4        /dev/vda2 20G 677M 19G 4% /
hostname=lima-fedora44       home=/home/fedora.guest   btrfs /dev/vda2[/root]
ssh 免密 + 密码均可登录      https=200（guest 可直连外网）
```

### 从 macOS 访问 guest 里的服务（以 nginx 为例）

```bash
# guest 内：systemd 正常，装完直接启用
sudo dnf install -y nginx && sudo systemctl enable --now nginx

# macOS：临时隧道（实测 HTTP 200），然后浏览器开 http://127.0.0.1:8081
ssh -i .ssh/id_ed25519 -p 22022 -N -L 8081:127.0.0.1:80 fedora@127.0.0.1
```

guest 拿的是 Lima user-v2 网段（`192.168.5.15/24`），**宿主没有到该网段的路由**，
所以 `curl http://192.168.5.15/` 会超时。要让端口常驻，在 `fedora44.yaml` 里配：

```yaml
portForwards:
- guestPort: 80
  hostPort: 8081
```

已有实例生效：`limactl stop fedora44 && limactl start --tty=false --port-forward 8081:80 fedora44`
（会改写实例目录里的 `lima.yaml`）。端口不想占 8081 就改 `hostPort`；
8080 留给 libvirt 的 `debian13` VM（见 `debian13-vm.xml`），别撞。

### 运行时怎么选？

这台机器上现在有四条路：本文的 **Lima(vz)**、第 1-8 节的 **libvirt+QEMU**、本机已装的
**Apple `container`（1.7.1，VM-per-container）**、以及可选的 **podman machine + libkrun（GPU）**。
它们的分工、决策表、各自的最佳实践（含踩坑点）见
[docs/runtime-choice.md](docs/runtime-choice.md)；性能对比见
[bench/RESULTS.md](bench/RESULTS.md)。

## 10. Apple container 版：数据目录搬到外置盘 + `container.sh`

`container.sh` 把 Apple `container`（1.7.1，VM-per-container）的日常操作做成和
`lima.sh` 一致的入口，并把数据目录从 `~/Library/Application Support/com.apple.container`
整体搬到 `/Volumes/Samsung/data/apple-container`（`CONTAINER_APP_ROOT` / `--app-root`）。

### 10.1 常用命令

| 命令 | 作用 |
|---|---|
| `./container.sh up` | 用外置数据目录启动服务，等 apiserver 就绪 |
| `./container.sh status` | 服务状态 + 容器 + 磁盘占用 |
| `./container.sh test` | 5 项功能验证（见 10.3） |
| `./container.sh check` | 迁移/启动前置条件自检（卷属主、可写、残留路径、悬空链接…） |
| `./container.sh migrate` | 数据目录搬家（目标有数据时需 `FORCE=1`） |
| `./container.sh repair` | 只改写数据目录里残留的旧绝对路径（幂等补刀） |
| `./container.sh start <容器...>` / `stop <容器...\|--all>` | 启动 / 停止容器 |
| `./container.sh rm <容器...\|--all> [-f]` | 删除容器（`-f` 可直接删运行中的） |
| `./container.sh machine list` | 列出 container machine |
| `./container.sh machine start [名字]` / `stop [名字]` | 启动 / 停止 machine（不带名字用默认 machine） |
| `./container.sh machine rm <名字>` | 删除 machine（运行中会先 stop） |
| `./container.sh machine shell [名字]` | 直接进 machine（没启动会先引导；不带名字用默认） |
| `./container.sh machine inspect [名字]` | 查看 machine 详情（JSON） |
| `./container.sh shell [容器]` / `exec` / `logs` / `run` | 进容器、跑命令、看日志、跑一次性容器 |
| `./container.sh down` | 停 machine、停容器、停服务（`stop` 只停容器） |
| `./container.sh rollback` | 回滚到 `~/Library/…bak-*` |

裸敲 `container ...` 默认仍用旧 root；脚本里已 `export CONTAINER_APP_ROOT`。

`container` 1.7.1 没有 `machine start` 子命令，`./container.sh machine start`
内部用 `container machine run -- true` 把 VM 引导起来后立即返回；`machine stop`
不写名字时停默认 machine，`machine delete` 必须点名。

### 10.2 为什么先 `check` 再搬：三个坑

1. **noowners 卷上 launchd 不加载服务 plist（最致命）**
   卷按 `noowners` 挂载时，`launchctl bootstrap` 直接失败：
   `Bootstrap failed: 5: Input/output error`，launchd 日志里的真实原因是
   `Caller specified a plist with bad ownership/permissions`（122）；而
   `container system start` 只转述成 `failed to get a response from apiserver`。
   解决：`sudo diskutil enableOwnership /Volumes/Samsung`（卷级属性，可 `disableOwnership` 还原）。
   已实测：同一份 plist 在 `~/Library`、`/tmp`、`-owners on` 的 APFS 镜像上都能加载，
   只在 noowners 卷上失败。
2. **ext4 镜像基本都是稀疏文件**
   `snapshots/*/snapshot`、machine 的 `rootfs.ext4` 逻辑大小 513 GiB，实占只有几百 MB。
   `ditto` 会把空洞展开成真实零写入（实测搬一半就写了 294 GiB）；
   `rsync --sparse` 正确但要把 2.6 TB 逻辑数据读一遍。
   `cp -a`（macOS 自带，按 SEEK_HOLE 跳过空洞，`-S` 反而关闭）既快又保稀疏。
   搬完 `du` 是 4.5 GB、`ls -l` 仍是 513 GB —— 正常，别当成数据损坏。
3. **元数据里的绝对路径不止 JSON**
   搬家要改的不只是 `*.json/plist`：
   - `snapshots/<hash>/snapshot-info` 没有扩展名，漏掉会报
     `The file “snapshot” couldn’t be opened … no such file`；
   - `kernels/default.kernel-arm64` 是绝对路径**符号链接**，漏掉会报
     `default kernel not configured for architecture arm64`；
   - `kernel.json` 里是 `file:///…/Application%20Support/…`（斜杠转义 + 空格 `%20`），
     普通字符串替换匹配不到。
   `migrate` 现在按“所有 <2 MB 的小文件 + 符号链接”处理，三种写法都覆盖。

### 10.3 验证结果（2026-12-13）

```
paths.appRoot   /Volumes/Samsung/data/apple-container/
镜像 7 个、容器 centos7-test（amd64）、machine dev 全部保留
数据目录实占 4.5 GiB（513 GiB 稀疏镜像未被展开）
```

| `./container.sh test` 项 | 结果 |
|---|---|
| arm64 Alpine 原生运行 | ✅ `aarch64` / Alpine Linux |
| vmnet 网络 | ✅ 拿到 `192.168.64.11/24` |
| 出网 | ⚠️ `wget https://mirrors.aliyun.com` 超时（宿主本身也连不上 docker.io，需代理；与迁移无关） |
| 宿主机目录 ↔ 容器双向读写 | ✅ |
| 命名卷持久化（写 → 另一容器读） | ✅ |
| 既有 centos7-test（amd64 → Rosetta） | ✅ `CentOS Linux 7.9.2009` / `x86_64` |
| `container machine run -n dev` | ✅ Alpine 3.22.8，`/dev/vdb 504G` 稀疏盘正常 |

### 10.4 日常注意

- **重启后**服务不会自启，跑一次 `./container.sh up`。
- **别裸跑 `container system start`**：不带 `--app-root` 会在 `~/Library` 新建一套空数据，
  看起来像“容器全丢了”。用脚本，或先 `export CONTAINER_APP_ROOT=/Volumes/Samsung/data/apple-container`。
- 外置盘**拔掉前先 `./container.sh down`**；运行中掉盘 VM 会直接挂，ext4 镜像有损坏风险。
- `~/Library/Application Support/com.apple.container.bak-20261213-110559` 是迁移前备份（4.3 GB），
  确认无误后可删；`./container.sh rollback` 会用它。
- 这块盘现在是 **Owners: Enabled**；若要给别的 Mac/用户用，属主检查可能让对方无权限，
  必要时 `sudo diskutil disableOwnership /Volumes/Samsung`。
- 备份/同步这个目录别用 Finder 直接拖、`ditto` 或无 `--sparse` 的 `rsync`，
  否则 513 GiB 稀疏镜像会被展开。
- Docker Hub 在本机不可达，拉镜像走 `config/config.toml` 里的 `docker.m.daocloud.io`；
  测试用本地 `alpine:3.22` 短名，避免 `docker.io/...` 触发连接超时。

### 10.5 machine 用哪个镜像？（两个坑）

1. **镜像必须自带 `/sbin/init`**。machine 启动时用镜像根文件系统、以
   `/sbin.machine/init` 作 PID 1，最后 `exec /sbin/init`：
   - Alpine 基础镜像自带 busybox init，`container machine create alpine:3.22` 直接可用；
   - 官方 `fedora` / `ubuntu` / `debian` 容器镜像**没有** systemd/init，会报
     `no PID data from sync pipe`（`container machine logs` 里是
     `/sbin/init: No such file or directory`）；
   - 想要 Fedora，用可引导镜像 `quay.io/fedora/fedora-bootc:44`（约 1.8 GB）：

     ```bash
     container image pull quay.io/fedora/fedora-bootc:44
     container machine create quay.io/fedora/fedora-bootc:44 --name fedora-44
     ```
   - Debian/Ubuntu 没有 bootc 镜像，可以用“最小 init 垫片”自己造一个 machine 镜像
     （和 Alpine 的 dev machine 一样，没有 systemd）：

     ```bash
     cat >/tmp/init.sh <<'EOF'
     #!/bin/sh
     mount -t proc proc /proc 2>/dev/null || true
     mount -t sysfs sysfs /sys 2>/dev/null || true
     exec sleep infinity
     EOF
     chmod +x /tmp/init.sh
     container run -d --name deb-shim docker.m.daocloud.io/debian:latest sleep 600
     container cp /tmp/init.sh deb-shim:/sbin/init
     container exec deb-shim chmod +x /sbin/init
     container commit deb-shim docker.m.daocloud.io/debian-machine:13
     container rm -f deb-shim
     container machine create docker.m.daocloud.io/debian-machine:13 --name debian-13
     ```

     实测 `debian-13`：Debian 13.8 / aarch64 / apt 3.0.4 / 内核 6.18.15，
     用户和 home 正常。没有 systemd，`systemctl` 不可用；要 systemd 就用 bootc 系镜像。
2. **镜像引用要写“存储里的全名”**。镜像站拉下来的镜像存成
   `docker.m.daocloud.io/fedora:latest`，但 `container image ls` 只显示短名 `fedora`。
   写 `fedora:latest` 会被当成新镜像去连 Docker Hub → `HTTPClientError.connectTimeout`；
   `container image tag` 出短名也不管用（`machine create` 仍会去 registry 解析）。
   真实引用看 `container image ls --format json` 里的 `name` 字段。
3. 已知小 bug：1.7.1 的 user setup 对已有 `/home` 的镜像（bootc 就是）会打印
   `mkdir: cannot create directory '/home': File exists` 并让 `create` 退出码非零，
   但 machine 已建好、用户和 home 都正常。`./container.sh machine start fedora-44`
   启动即可；`systemctl is-system-running` 显示 `degraded` 属正常（容器里部分 unit 起不来）。

### 10.6 从宿主机访问 machine 里的服务（端口转发）

**machine 没有端口发布能力**：`container run -p 8080:80` 那套只对容器有效，
`container machine create/run/set` 都没有 `-p`。machine 是直接挂在 vmnet 网段上的，
宿主用 `machine list` 里那个 IP 就能直连（实测 `http://192.168.65.x/` 返回 200）。

但 **IP 会变**：重建 machine 后从 `192.168.65.3` 变成了 `192.168.65.2`；
重启也可能重排。想要一个固定的 `127.0.0.1:8082`，用仓库里的宿主侧转发：

```bash
./container.sh machine fwd debian-13 8082 80
# 转发 127.0.0.1:8082 -> debian-13(192.168.65.2):80  （Ctrl-C 退出）
curl -s -o /dev/null -w '%{http_code}\n' http://127.0.0.1:8082/   # 200
```

参数顺序是 `fwd [机器名] [宿主端口] [guest端口]`：省略机器名就用默认 machine，
宿主端口默认 8082（8080 给 libvirt 的 debian13 VM，8081 给 lima）、guest 端口默认 80。
实现是 `machine-fwd.py`（纯标准库 TCP 中继，
每个新连接重新 `container machine inspect` 取 IP，machine 重启换 IP 也能跟上），
和 lima 的 `portForwards: 80->8080` 是同一个思路的两种实现。

## 11. Debian 13 实例（debian13）

同一套 libvirt/HVF 方案上再起一台 **Debian 13 (trixie) 13.8 aarch64** Cloud 虚拟机，
与 my-vm 并存（独立域、独立磁盘、独立端口），`debian13-vm.xml` 由 `my-vm.xml` 改写而来。

| 项 | 值 |
|---|---|
| 域 / 主机名 | `debian13` / `debian13` |
| 基础镜像 | `images/debian-13-genericcloud-arm64.qcow2`（20261209-2687，sha512 已校验） |
| 系统盘 | `disks/debian13.qcow2`（20 GiB 覆盖盘，backing = 上面的镜像） |
| cloud-init | `seed-debian13/{user-data,meta-data}` + `seed.iso`（同 hdiutil CIDATA） |
| 登录 | `ssh -i .ssh/id_ed25519 -p 2223 debian@127.0.0.1`（密码 `debian/debian`） |
| 规格 | 4 vCPU / 4 GiB / virtio-blk + virtio-scsi CDROM / virtio-net（hostfwd 2223） |

```bash
# 从零复现
curl -L -o images/debian-13-genericcloud-arm64.qcow2 \
  https://cloud.debian.org/images/cloud/trixie/latest/debian-13-genericcloud-arm64.qcow2
qemu-img create -f qcow2 -F qcow2 \
  -b "$PWD/images/debian-13-genericcloud-arm64.qcow2" disks/debian13.qcow2 20G
rm -rf /tmp/cidata && mkdir -p /tmp/cidata && cp seed-debian13/{user-data,meta-data} /tmp/cidata/
hdiutil makehybrid -iso -joliet -default-volume-name cidata -o seed-debian13/seed.iso /tmp/cidata
./debian13.sh define && ./debian13.sh up
```

日常操作：`./debian13.sh up|down|status|ssh|console`。`debian13-vm.xml` 里磁盘写的是绝对路径，
仓库换位置后跑一次 `./debian13.sh define`，它会按当前 `$PWD` 重新渲染再 define。

已验证（2026-12-14）：cloud-init `status: done`、根分区扩容到 20 GiB、SSH key 免密登录、
guest 重启后十余秒内 SSH 恢复、guest 内 `enp0s8 = 10.0.2.15`。

> 与 Fedora 版的差异：Debian genericcloud 镜像**没有预装 qemu-guest-agent**，
> 所以 `virsh domifaddr --source agent` 查不到 IP，属正常；guest 出网走 QEMU user-mode NAT。
