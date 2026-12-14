#!/usr/bin/env bash
# fedora44（Lima 版）日常操作助手 —— 与 vm.sh 的用法对齐
#   ./lima.sh up|status|ssh|shell|stop|delete|list|show-ssh
set -uo pipefail
cd "$(dirname "$0")" || exit 1

# 实例数据默认放仓库内；外部已设 LIMA_HOME（例如外置盘）时沿用，避免两套实例
export LIMA_HOME="${LIMA_HOME:-$PWD/.lima}"

NAME=fedora44
PORT=22022
KEY=.ssh/id_ed25519
SSH_OPTS=(-i "$KEY" -p "$PORT"
  -o UserKnownHostsFile="$PWD/.ssh/known_hosts" -o StrictHostKeyChecking=accept-new
  -o LogLevel=ERROR -o IdentitiesOnly=yes)

case "${1:-status}" in
  up)
    if limactl list "$NAME" --format '{{.Status}}' 2>/dev/null | grep -q Running; then
      echo "$NAME 已在运行"
    else
      limactl start --tty=false "$NAME" || exit 1
    fi
    printf '等待 SSH'
    for _ in $(seq 1 60); do
      if ssh "${SSH_OPTS[@]}" -o ConnectTimeout=2 fedora@127.0.0.1 true 2>/dev/null; then
        echo " — 就绪 (ssh -p $PORT fedora@127.0.0.1)"; exit 0
      fi
      printf '.'; sleep 2
    done
    echo " — 端口 $PORT 未就绪，试试 ./lima.sh shell"
    ;;
  status)
    limactl list
    echo "--- 端口 ---"
    lsof -nP -iTCP:"$PORT" -sTCP:LISTEN 2>/dev/null || echo "$PORT 未监听"
    ;;
  ssh)
    shift
    exec ssh "${SSH_OPTS[@]}" fedora@127.0.0.1 "$@"
    ;;
  shell)   # 走 limactl（自动用 lima 自己的密钥，不依赖上面的端口）
    shift
    if [ $# -gt 0 ]; then exec limactl shell "$NAME" -- bash -lc "$*"; fi
    exec limactl shell "$NAME"
    ;;
  stop)
    limactl stop "$NAME"
    ;;
  delete)
    limactl delete --force "$NAME"
    ;;
  list)
    limactl list
    ;;
  show-ssh)
    limactl show-ssh --format=options "$NAME"
    ;;
  *)
    echo "用法: $0 {up|status|ssh [cmd]|shell [cmd]|stop|delete|list|show-ssh}" >&2
    exit 1
    ;;
esac
