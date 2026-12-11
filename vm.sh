#!/usr/bin/env bash
# my-vm 日常操作助手（macOS + Homebrew libvirt 12.x）
#   ./vm.sh up|down|status|ssh|console|daemon|xml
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

case "${1:-status}" in
  up)
    ensure_daemon || exit 1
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
  xml)
    "${V[@]}" dumpxml my-vm 2>/dev/null || cat my-vm.xml
    ;;
  *)
    echo "用法: $0 {up|down|status|ssh [cmd]|console|daemon|xml}" >&2
    exit 1
    ;;
esac
