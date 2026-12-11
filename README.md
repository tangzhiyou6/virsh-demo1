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
vm.sh                          # 日常操作助手：up/down/status/ssh/console/daemon/xml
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
./vm.sh xml         # dumpxml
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

# 4. 定义 + 启动
virsh -c qemu:///session define my-vm.xml
virsh -c qemu:///session start my-vm
```
