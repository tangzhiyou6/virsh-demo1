#!/bin/bash
# 统一基准：Fedora 44 aarch64 / 4 vCPU / 4 GiB
# 磁盘测试一律放 /var/tmp（两个 guest 的 /tmp 都是 tmpfs，测出来的是内存）
set -u
echo "### host=$(hostname) kernel=$(uname -r) cpus=$(nproc)"
echo "### cpu-model: $(lscpu | awk -F: '/Model name/{gsub(/^ +/,"",$2);print $2}')"
echo "### hypervisor: $(systemd-detect-virt 2>/dev/null)"

echo "### sysbench-cpu-1thr (events/s)"
sysbench cpu --cpu-max-prime=20000 --threads=1 --time=15 run 2>/dev/null | grep -E 'events per second'
echo "### sysbench-cpu-4thr (events/s)"
sysbench cpu --cpu-max-prime=20000 --threads=4 --time=15 run 2>/dev/null | grep -E 'events per second'

echo "### sysbench-memory-1thr (MiB/s, 1M blocks, 10G total)"
sysbench memory --memory-block-size=1M --memory-total-size=10G --threads=1 run 2>/dev/null | grep -E 'MiB/sec'

echo "### openssl-sha256"
openssl speed -seconds 3 sha256 2>/dev/null | tail -3 | sed 's/^/    /'
echo "### openssl-aes-256-gcm"
openssl speed -seconds 3 -evp aes-256-gcm 2>/dev/null | tail -3 | sed 's/^/    /'

echo "### fio-randread-4k-qd16"
sudo fio --name=rr --filename=/var/tmp/fio.dat --size=1G --rw=randread --bs=4k \
  --iodepth=16 --ioengine=libaio --direct=1 --numjobs=1 --time_based --runtime=15 \
  --group_reporting 2>/dev/null | grep -E 'read: IOPS|^  lat' | head -2 | sed 's/^/    /'
echo "### fio-randwrite-4k-qd16"
sudo fio --name=rw --filename=/var/tmp/fio.dat --size=1G --rw=randwrite --bs=4k \
  --iodepth=16 --ioengine=libaio --direct=1 --numjobs=1 --time_based --runtime=15 \
  --group_reporting 2>/dev/null | grep -E 'write: IOPS|^  lat' | head -2 | sed 's/^/    /'
echo "### fio-seqwrite-1M-qd4"
sudo fio --name=sw --filename=/var/tmp/fio.dat --size=2G --rw=write --bs=1M \
  --iodepth=4 --ioengine=libaio --direct=1 --numjobs=1 --time_based --runtime=15 \
  --group_reporting 2>/dev/null | grep -E 'write: IOPS|BW=' | head -2 | sed 's/^/    /'
sudo rm -f /var/tmp/fio.dat

echo "### dd-seqwrite-1G-fdatasync"
sudo dd if=/dev/zero of=/var/tmp/dd.dat bs=1M count=1024 conv=fdatasync 2>&1 | tail -1 | sed 's/^/    /'
echo "### dd-seqread-1G-direct"
sync; sudo sh -c 'echo 3 > /proc/sys/vm/drop_caches'
sudo dd if=/var/tmp/dd.dat of=/dev/null bs=1M count=1024 iflag=direct 2>&1 | tail -1 | sed 's/^/    /'
sudo rm -f /var/tmp/dd.dat

echo "### done"
