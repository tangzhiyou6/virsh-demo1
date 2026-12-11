#!/usr/bin/env bash
# my-vm 日常操作助手（macOS + Homebrew libvirt 12.x）
#   ./vm.sh up|down|status|ssh|console|daemon|define|xml
set -uo pipefail
cd "$(dirname "$0")" || exit 1

V=(virsh -c qemu:///session)
VIRTQEMUD=/opt/homebrew/opt/libvirt/sbin/virtqemud
VIRTQEMUD_CONF=/opt/homebrew/etc/libvirt/virtqemud.conf

# 确保 virtqemud 在运行（socket 在 ~/.cache/libvirt/virtqemud-sock）
ensure_daemon() {
  if "${V[@]}" list --all >/dev/null 2>&1; then return 0; fi
  echo "==> virtqemud 未运行，正在启动…"
  "$VIRTQEMUD" -f "$VIRTQEMUD_CONF" -d
  for _ in $(seq 1 40); do
    if "${V[@]}" list --all >/dev/null 2>&1; then echo "==> 就绪"; return 0; fi
    sleep 0.5
  done
  echo "!! 守护进程启动失败，检查 /Users/$USER/.cache/libvirt/*.log" >&2
  return 1
}

state() { "${V[@]}" domstate my-vm 2>/dev/null || echo "absent"; }

# my-vm.xml 里的磁盘路径是相对的（virsh-demo1/disks/…），libvirt 会拿守护进程当时的
# cwd 去解析 —— 仓库一换位置（外置盘、iCloud、改名）就会指向不存在的老路径。
# 所以 define 时先渲染成 $PWD 的绝对路径，并复用已有 UUID 覆盖同名域。
render_xml() {
  local out=$1 uuid
  uuid=$("${V[@]}" domuuid my-vm 2>/dev/null)
  sed -E \
    -e "s|file='[^']*/(disks/my-vm\.qcow2)'|file='$PWD/\1'|" \
    -e "s|file='[^']*/(seed/seed\.iso)'|file='$PWD/\1'|" \
    my-vm.xml >"$out" || return 1
  if [ -n "$uuid" ] && ! grep -q '<uuid>' "$out"; then
    sed -i '' -E "s|(<name>my-vm</name>)|\\1\\
  <uuid>$uuid</uuid>|" "$out" || return 1
  fi
  grep -q "file='$PWD/seed/seed.iso'" "$out"
}

define_dom() {
  local tmp
  tmp=$(mktemp -t my-vm-abs) || return 1
  if ! render_xml "$tmp"; then
    rm -f "$tmp"
    echo "!! 渲染 $PWD/my-vm.xml 失败" >&2
    return 1
  fi
  "${V[@]}" define "$tmp" || { rm -f "$tmp"; return 1; }
  rm -f "$tmp"
}

# 已注册的域里记录的路径是否指向当前目录（必须看 inactive 配置：运行中时
# dumpxml 返回的是 live XML，磁盘路径是启动时的旧值，看不出配置被改坏）
dom_in_sync() {
  local dumped
  dumped=$("${V[@]}" dumpxml --inactive my-vm 2>/dev/null) || return 1
  printf '%s' "$dumped" | grep -q "file='$PWD/disks/my-vm.qcow2'" &&
    printf '%s' "$dumped" | grep -q "file='$PWD/seed/seed.iso'"
}

case "${1:-status}" in
  up)
    ensure_daemon || exit 1
    if [ ! -f seed/seed.iso ]; then
      echo "!! 缺少 seed/seed.iso，cloud-init 将无法注入；见 README 的 hdiutil makehybrid 说明" >&2
    fi
    if ! dom_in_sync; then
      echo "==> 域定义里的磁盘路径与本目录（$PWD）不一致，按当前路径重新 define…"
      define_dom || exit 1
    fi
    if [ "$(state)" = "running" ]; then
      echo "my-vm 已在运行"
    else
      "${V[@]}" start my-vm || exit 1
      printf "等待 SSH"
      for _ in $(seq 1 30); do
        if nc -z 127.0.0.1 2222 2>/dev/null; then echo " — 就绪 (ssh -p 2222 fedora@127.0.0.1)"; exit 0; fi
        printf "."; sleep 2
      done
      echo " — 端口 2222 未就绪，试试 ./vm.sh console"
    fi
    ;;
  down)
    ensure_daemon || exit 1
    "${V[@]}" shutdown my-vm
    for _ in $(seq 1 30); do [ "$(state)" = "shut off" ] && { echo "已关机"; exit 0; }; sleep 2; done
    echo "关机超时，可强制断电：${V[*]} destroy my-vm" >&2
    ;;
  status)
    ensure_daemon || exit 1
    "${V[@]}" list --all
    "${V[@]}" domifaddr my-vm --source agent 2>/dev/null | sed -n '3,6p'
    pgrep -fl 'virtqemud|qemu-system-aarch64' | sed 's/ -blockdev.*//' | head -3
    ;;
  ssh)
    shift
    exec ssh -i .ssh/id_ed25519 -p 2222 \
      -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
      -o LogLevel=ERROR fedora@127.0.0.1 "$@"
    ;;
  console)
    ensure_daemon || exit 1
    exec "${V[@]}" console my-vm
    ;;
  daemon)
    pgrep -fl virtqemud || echo "virtqemud 未运行"
    ;;
  define)
    ensure_daemon || exit 1
    define_dom
    ;;
  xml)
    "${V[@]}" dumpxml --inactive my-vm 2>/dev/null || cat my-vm.xml
    ;;
  *)
    echo "用法: $0 {up|down|status|ssh [cmd]|console|daemon|define|xml}" >&2
    exit 1
    ;;
esac
