# Lima(vz) vs libvirt+QEMU/HVF 实测对比

同一台 Mac（Apple Silicon，macOS 27.2.1），两个 guest 都是
**Fedora 44 (Cloud Edition) aarch64，4 vCPU / 4 GiB**，镜像同为
`Fedora-Cloud-Base-Generic-44-1.7.aarch64.qcow2`，磁盘都在 `/Volumes/Samsung`（APFS）。

| | lima `fedora44` | libvirt `my-vm` |
|---|---|---|
| VMM | `vz`（Virtualization.framework） | `qemu-system-aarch64` + `hvf` |
| 磁盘 | 20 GiB raw sparse（`disk`） | 20 GiB qcow2 覆盖盘，backing = 同一 qcow2 |
| 网络 | gvproxy（gVisor netstack） | QEMU user-mode NAT（slirp） |
| SSH | 127.0.0.1:22022 | 127.0.0.1:2222 |

复现：`bench/bench.sh`，两个 guest 里执行同一份脚本（磁盘测试走 `/var/tmp`，
因为两者 `/tmp` 都是 tmpfs）。

## 结果

| 项目 | lima (vz) | libvirt (QEMU/HVF) | 差异 |
|---|---|---|---|
| sysbench CPU 单线程 (events/s) | **5949.5** | 5777.2 | vz +3.0% |
| sysbench CPU 4 线程 (events/s) | **22311** | 21975 | vz +1.5% |
| sysbench 内存 1M 块 (MiB/s) | **49628** | 48825 | vz +1.6% |
| openssl sha256 16K (MB/s) | **3399** | 3240 | vz +4.9% |
| openssl AES-256-GCM 16K (MB/s) | **8411** | 8089 | vz +4.0% |
| fio 4K 随机读 qd16 | **167k IOPS / 654 MiB/s** | 102k IOPS / 400 MiB/s | vz **+63%** |
| fio 4K 随机写 qd16 | **17.9k IOPS / 69.9 MiB/s** | 15.8k IOPS / 61.6 MiB/s | vz +13% |
| fio 1M 顺序写 qd4 | 731 MiB/s | **739 MiB/s** | 持平 |
| dd 1 GiB 写 + fdatasync | **2.4 GB/s** | 1.7 GB/s | vz +41% |
| dd 1 GiB 读 (direct) | **1.8 GB/s** | 1.5 GB/s | vz +20% |
| SSH 吞吐 host→guest | 390 MiB/s | **750 MiB/s** | QEMU +92% |
| SSH 吞吐 guest→host | **380 MiB/s** | 327 MiB/s | vz +16% |
| 重启 → SSH 可用 | **7.0 s** | 11.8 s | vz −41% |
| 冷启动（`limactl start` → READY） | 9.6 s | —（沙箱内无法 virsh） | — |

## 解读

- **CPU / 内存基本打平**。两者都通过 `Hypervisor.framework` 硬件虚拟化、CPU 直通，
  3~5% 的差距在单机单次噪声范围内。两者 guest 里都报 `Vendor ID: Apple`。
  （拓扑不同：vz 报 1 cluster × 4 core，QEMU 报 4 cluster × 1 core，只是呈现差异。）
- **磁盘随机读差 63%**，是差距最大的一项：vz 的 virtio-blk 直接落到单个 raw 稀疏文件；
  QEMU 要走 qemu 块层 → qcow2 L2 表查找 → `aio=threads` 线程池 → APFS，覆盖盘还多一层链。
  顺序写几乎持平，因为大块 I/O 摊薄了这层开销。
- **网络是最反直觉的一项**：两边都是 user-mode NAT（都不是 vhost/tap），
  QEMU/slirp 的 host→guest 反而快一倍（750 vs 390 MiB/s），但 guest→host 只有 327 MiB/s，
  不对称；gvproxy 双向稳定 ~390 MiB/s。注意这个数字里含 SSH 加密（固定
  `aes128-gcm@openssh.com`、512 MiB × 3 轮，三轮结果一致，差距不是抖动）。
- **启动**：vz 省掉整套 QEMU 设备模型初始化，冷启动 9.6 s、重启到 SSH 7 s；
  QEMU 侧重启到 SSH 11.8 s。

## 局限

- 单机、单次采样；4C/4G 小机器，多核压力测试没做。
- 网络用 SSH 打流测量，加了加密开销，只适合做**相对**比较。
- 磁盘都在外置 APFS 卷，换成内置 NVMe 时绝对数字会变，但块层结构的差异（raw vs qcow2）不变。
- 两台 VM 磁盘布局不同（raw vs qcow2 覆盖链）本身就是"两个方案默认怎么用"的真实差异，
  不是刻意构造的不公平。

## 能力面（比性能更容易决定选型）

| 能力 | lima (vz) | libvirt + QEMU |
|---|---|---|
| 快照 / 回滚 | ✗（`limactl snapshot` 在 vz 上 `unimplemented`，实测） | ✓ `virsh snapshot-create` + qcow2 链 |
| gdb / 内核调试、自定义设备、trace | ✗ | ✓ |
| 跨架构跑 x86_64 | ✗（vz 只能 Rosetta 用户态单进程） | ✓ 但要走 TCG，慢一个数量级 |
| GUI / 3D | ✓ virtio-gpu + ParavirtualizedGraphics | 弱（virgl on macOS 基本不可用） |
| 生态 | `limactl` CLI、yaml | virsh / virt-manager / terraform / vagrant 等 |
| macOS 上的成熟度 | 一等公民 | 二等公民（`qemu:///session`、Homebrew libvirt 无 slirp、GICv3、PCI slot 冲突——本仓库 README 第 4 节全是这些坑） |
