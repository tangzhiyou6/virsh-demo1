#!/usr/bin/env bash
# debian13 日常操作助手（macOS + Homebrew libvirt 12.x）
#   ./debian13.sh up|down|status|ssh|console|define|xml
#
# 与 vm.sh 同一套思路：qemu:///session、单实例 virtqemud、define 前把 XML 里的
# 磁盘路径渲染成本目录的绝对路径。SSH 走 QEMU user-mode hostfwd：
# 127.0.0.1:2223 -> guest:22（key 免密，也可用密码 debian/debian）；
# Web 服务（nginx）走 127.0.0.1:8080 -> guest:80。
set -uo pipefail
cd "$(dirname "$0")" || exit 1

V=(virsh -c qemu:///session)
VIRTQEMUD=/opt/homebrew/opt/libvirt/sbin/virtqemud
VIRTQEMUD_CONF=/opt/homebrew/etc/libvirt/virtqemud.conf
DOM=debian13

ensure_daemon() {
  if "${V[@]}" list --all >/dev/null 2>&1; then return 0; fi
  echo "==> virtqemud 未运行，正在启动…"
  "$VIRTQEMUD" -f "$VIRTQEMUD_CONF" -d
  for _ in $(seq 1 40); do
    if "${V[@]}" list --all >/dev/null 2>&1; then echo "==> 就绪"; return 0; fi
    sleep 0.5
  done
  echo "!! 守护进程启动失败，检查 ~/.cache/libvirt/*.log" >&2
  return 1
}

state() { "${V[@]}" domstate "$DOM" 2>/dev/null || echo "absent"; }

render_xml() {
  local out=$1 uuid
  uuid=$("${V[@]}" domuuid "$DOM" 2>/dev/null)
  sed -E \
    -e "s|file='[^']*/(disks/debian13\.qcow2)'|file='$PWD/\1'|" \
    -e "s|file='[^']*/(seed-debian13/seed\.iso)'|file='$PWD/\1'|" \
    debian13-vm.xml >"$out" || return 1
  if [ -n "$uuid" ] && ! grep -q '<uuid>' "$out"; then
    sed -i '' -E "s|(<name>$DOM</name>)|\\1\\
  <uuid>$uuid</uuid>|" "$out" || return 1
  fi
  grep -q "file='$PWD/seed-debian13/seed.iso'" "$out"
}

define_dom() {
  local tmp
  tmp=$(mktemp -t debian13-abs) || return 1
  if ! render_xml "$tmp"; then
    rm -f "$tmp"
    echo "!! 渲染 $PWD/debian13-vm.xml 失败" >&2
    return 1
  fi
  "${V[@]}" define "$tmp" || { rm -f "$tmp"; return 1; }
  rm -f "$tmp"
}

dom_in_sync() {
  local dumped
  dumped=$("${V[@]}" dumpxml --inactive "$DOM" 2>/dev/null) || return 1
  printf '%s' "$dumped" | grep -q "file='$PWD/disks/debian13.qcow2'" &&
    printf '%s' "$dumped" | grep -q "file='$PWD/seed-debian13/seed.iso'"
}

ssh_ready() {
  ssh -i .ssh/id_ed25519 -p 2223 \
    -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
    -o LogLevel=ERROR -o ConnectTimeout=3 -o BatchMode=yes \
    debian@127.0.0.1 true >/dev/null 2>&1
}

case "${1:-status}" in
  up)
    ensure_daemon || exit 1
    if [ ! -f seed-debian13/seed.iso ]; then
      echo "!! 缺少 seed-debian13/seed.iso（cloud-init 无法注入），见 README 的 hdiutil 说明" >&2
      exit 1
    fi
    if ! dom_in_sync; then
      echo "==> 域定义里的磁盘路径与本目录（$PWD）不一致，按当前路径重新 define…"
      define_dom || exit 1
    fi
    if [ "$(state)" = "running" ]; then
      echo "$DOM 已在运行"
    else
      "${V[@]}" start "$DOM" || exit 1
      printf "等待 SSH"
      for _ in $(seq 1 60); do
        if ssh_ready; then echo " — 就绪 (ssh debian@127.0.0.1 -p 2223)"; exit 0; fi
        printf "."; sleep 2
      done
      echo " — 超时，试试 ./debian13.sh console"
    fi
    ;;
  down)
    ensure_daemon || exit 1
    "${V[@]}" shutdown "$DOM"
    for _ in $(seq 1 30); do [ "$(state)" = "shut off" ] && { echo "已关机"; exit 0; }; sleep 2; done
    echo "关机超时，可强制断电：${V[*]} destroy $DOM" >&2
    ;;
  status)
    ensure_daemon || exit 1
    "${V[@]}" list --all
    "${V[@]}" domstate "$DOM" >/dev/null 2>&1 &&
      echo "SSH: $(ssh_ready && echo ok || echo 未就绪)  (127.0.0.1:2223 -> guest:22)"
    lsof -nP -iTCP:2223 -sTCP:LISTEN 2>/dev/null | tail -1
    echo "HTTP: 127.0.0.1:8080 -> guest:80（nginx 等；改 XML 后需 define + 重启生效）"
    lsof -nP -iTCP:8080 -sTCP:LISTEN 2>/dev/null | tail -1
    ;;
  ssh)
    shift
    exec ssh -i .ssh/id_ed25519 -p 2223 \
      -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
      -o LogLevel=ERROR debian@127.0.0.1 "$@"
    ;;
  console)
    ensure_daemon || exit 1
    exec "${V[@]}" console "$DOM"
    ;;
  define)
    ensure_daemon || exit 1
    define_dom
    ;;
  xml)
    "${V[@]}" dumpxml --inactive "$DOM" 2>/dev/null || cat debian13-vm.xml
    ;;
  *)
    echo "用法: $0 {up|down|status|ssh [cmd]|console|define|xml}" >&2
    exit 1
    ;;
esac
