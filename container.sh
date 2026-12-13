#!/usr/bin/env bash
# Apple container 日常操作助手 —— 与 lima.sh / vm.sh 的用法对齐
#   ./container.sh up|status|down|list|images|run|shell|exec|logs|migrate|rollback|test|path
#
# 和 lima.sh 最大的不同：Apple container 的数据目录默认在
#   ~/Library/Application Support/com.apple.container
# 这里统一改用外置盘（见第 3 节）。所有命令都带着 CONTAINER_APP_ROOT 跑，
# 所以裸敲 `container ...` 可能会连到另一个 root —— 要么用本脚本，要么先
#   export CONTAINER_APP_ROOT=/Volumes/Samsung/data/apple-container
set -uo pipefail
cd "$(dirname "$0")" || exit 1

# 数据目录：放外置盘，重装系统/清理 ~/Library 都不会丢；整个目录可直接备份
APP_ROOT="${CONTAINER_APP_ROOT:-/Volumes/Samsung/data/apple-container}"
OLD_ROOT="$HOME/Library/Application Support/com.apple.container"
export CONTAINER_APP_ROOT="$APP_ROOT"
STAMP=$(date +%Y%m%d-%H%M%S)
VOLUME_ROOT=/Volumes/Samsung

svc_status() { container system status 2>/dev/null | sed -n 's/^status *//p'; }
svc_root()   { container system status 2>/dev/null | sed -n 's/^paths.appRoot *//p' | sed 's:/*$::'; }

wait_ready() {
  printf '等待 apiserver'
  for _ in $(seq 1 30); do
    if [ "$(svc_status)" = running ] && container list >/dev/null 2>&1; then
      echo " — 就绪 (appRoot: $(svc_root))"
      return 0
    fi
    printf '.'; sleep 1
  done
  echo " — 超时，看 container system logs 排查"
  return 1
}

start_services() {
  local root="${1:-$APP_ROOT}"
  # 数据卷还没挂上时直接报错，别让 CLI 在 root 下自建一套空数据
  if [ ! -d "$VOLUME_ROOT" ]; then
    echo "外置卷 $VOLUME_ROOT 未挂载（数据目录在上面）" >&2
    return 1
  fi
  mkdir -p "$root" || return 1
  local args=(system start --app-root "$root")
  # 内核已在数据目录里就不用再问；没有则让 CLI 自己提示安装
  if compgen -G "$root/kernels/*" >/dev/null; then
    args+=(--disable-kernel-install)
  fi
  container "${args[@]}"
}

stop_all() {
  local m
  for m in $(container machine list -q 2>/dev/null); do
    container machine stop "$m" >/dev/null 2>&1
  done
  container stop --all >/dev/null 2>&1 || true
  container system stop
}

copy_tree() {
  # 坑：数据目录里的 ext4 镜像（snapshots/*/snapshot、machine 的 rootfs.ext4）
  # 逻辑大小 513 GiB，实际只占几百 MB —— 是 APFS 稀疏文件。
  # ditto 会把空洞展开成真实零写入（实测搬一半就写了 294 GiB），
  # rsync 虽然 --sparse 但要把 2.6 TB 逻辑数据读一遍，也慢。
  # macOS 自带 cp 默认按 SEEK_HOLE 跳过空洞（注意 -S 是关闭识别，别加），
  # 既保稀疏又能带上 xattr/ACL。
  local src="$1" dst="$2"
  /bin/cp -a "$src/." "$dst/"
}

rewrite_paths() {
  local old="$1" new="$2" esc_old esc_new f
  esc_old="${old//\//\\/}"
  esc_new="${new//\//\\/}"
  # 元数据里既有普通路径（plist），也有 JSON 转义过的 \/ 形式（config.json 等），两种都换
  while IFS= read -r -d '' f; do
    sed -i '' -e "s|$old|$new|g" -e "s|$esc_old|$esc_new|g" "$f" 2>/dev/null || true
  done < <(find "$APP_ROOT" -type f \
    \( -name '*.json' -o -name '*.plist' -o -name '*.toml' -o -name '*.conf' \) -print0)
  local left
  left=$(grep -rlF --include='*.json' --include='*.plist' --include='*.toml' \
    --include='*.conf' "$old" "$APP_ROOT" 2>/dev/null | wc -l | tr -d ' ')
  echo "   残留旧路径的元数据文件：$left"
  [ "$left" = 0 ]
}

case "${1:-status}" in
  up)
    if [ "$(svc_status)" = running ]; then
      if [ "$(svc_root)" != "$APP_ROOT" ]; then
        echo "服务正跑在另一个数据目录：$(svc_root)" >&2
        echo "先搬家：./container.sh migrate   （或 ./container.sh down 后重试）" >&2
        exit 1
      fi
      echo "container 服务已在运行（appRoot: $APP_ROOT）"
    else
      start_services || exit 1
    fi
    wait_ready || exit 1
    ;;

  status)
    container system status
    echo "--- 容器 ---"
    container list -a
    echo "--- 资源 ---"
    container system df 2>/dev/null || true
    echo "--- 数据目录 ---"
    du -sh "$APP_ROOT" 2>/dev/null || echo "$APP_ROOT 不存在"
    df -h "$APP_ROOT" 2>/dev/null | tail -1
    ;;

  down)
    stop_all
    ;;

  list|ls)
    shift
    container list -a "$@"
    ;;

  images)
    shift
    container image list "$@"
    ;;

  run)
    shift
    exec container run "$@"
    ;;

  shell)
    shift
    name="${1:-}"; [ $# -gt 0 ] && shift
    [ -n "$name" ] || name=$(container list -q 2>/dev/null | head -1)
    if [ -z "$name" ]; then
      echo "没有运行中的容器；先 ./container.sh run -it --rm docker.io/library/alpine:3.22 sh" >&2
      exit 1
    fi
    if [ $# -gt 0 ]; then exec container exec -it "$name" "$@"; fi
    exec container exec -it "$name" sh
    ;;

  exec)
    shift
    name="${1:?用法: ./container.sh exec <容器> <命令...>}"; shift
    exec container exec "$name" "$@"
    ;;

  logs)
    shift
    name="${1:?用法: ./container.sh logs <容器> [-f]}"; shift
    exec container logs "$name" "$@"
    ;;

  path)
    echo "APP_ROOT  = $APP_ROOT"
    echo "OLD_ROOT  = $OLD_ROOT"
    echo "服务 root = $(svc_root)"
    echo "状态      = $(svc_status)"
    ;;

  migrate)
    # 默认从 ~/Library 搬到 APP_ROOT；目标已有数据时需 FORCE=1 明确覆盖
    case "$APP_ROOT" in
      */apple-container) ;;
      *) echo "拒绝迁移，APP_ROOT 不像专用目录：$APP_ROOT" >&2; exit 1 ;;
    esac
    [ -d "$OLD_ROOT" ] || { echo "旧数据目录不存在：$OLD_ROOT" >&2; exit 1; }
    if [ -d "$APP_ROOT/containers" ] && [ -n "$(ls -A "$APP_ROOT/containers" 2>/dev/null)" ]; then
      if [ "${FORCE:-0}" != 1 ]; then
        echo "$APP_ROOT 已有容器数据，未覆盖（确认要覆盖：FORCE=1 $0 migrate）" >&2
        exit 1
      fi
    fi
    if [ -e "$APP_ROOT" ]; then
      echo "清理目标目录（含上次中断的残留）：$APP_ROOT"
      rm -rf "$APP_ROOT" || exit 1
    fi

    echo "1/5 停止容器与系统服务（迁移前必须全停，否则状态文件在写）…"
    stop_all
    echo "    服务状态：$(svc_status)"

    echo "2/5 复制 $(du -sh "$OLD_ROOT" | cut -f1) 数据：$OLD_ROOT → $APP_ROOT …"
    mkdir -p "$APP_ROOT" || exit 1
    # 服务停了以后这个 socket 是残留文件，复制过去反而添乱
    [ -S "$OLD_ROOT/cluster-hoststore.sock" ] && rm -f "$OLD_ROOT/cluster-hoststore.sock"
    copy_tree "$OLD_ROOT" "$APP_ROOT" || { echo "复制失败（磁盘空间/权限？）" >&2; exit 1; }

    echo "3/5 改写元数据里的绝对路径（state.json / config.json / service.plist …）…"
    rewrite_paths "$OLD_ROOT" "$APP_ROOT" || exit 1

    echo "4/5 旧目录改名留底：$OLD_ROOT.bak-$STAMP"
    mv "$OLD_ROOT" "$OLD_ROOT.bak-$STAMP" || exit 1

    echo "5/5 用新数据目录启动服务 …"
    start_services || exit 1
    wait_ready || exit 1
    echo "--- 校验：镜像与容器都还在吗 ---"
    container image list
    container list -a
    echo "完成。旧数据保留在 $OLD_ROOT.bak-$STAMP，确认无误后可 rm -rf 删掉"
    ;;

  rollback)
    bak=$(ls -dt "$OLD_ROOT".bak-* 2>/dev/null | head -1)
    [ -n "$bak" ] || { echo "没有找到备份 $OLD_ROOT.bak-*" >&2; exit 1; }
    echo "回滚到 $bak …"
    stop_all
    if [ -d "$APP_ROOT" ]; then
      mv "$APP_ROOT" "$APP_ROOT.moved-$STAMP" || exit 1
      echo "    新目录暂存为 $APP_ROOT.moved-$STAMP"
    fi
    mv "$bak" "$OLD_ROOT" || exit 1
    export CONTAINER_APP_ROOT="$OLD_ROOT"
    start_services 2>/dev/null || container system start
    wait_ready || exit 1
    echo "已回滚（appRoot: $(svc_root)）"
    ;;

  test)
    [ "$(svc_status)" = running ] || { echo "服务未运行，先 ./container.sh up" >&2; exit 1; }
    fail=0
    echo "== 1/5 基础运行（arm64 原生）=="
    container run --rm docker.io/library/alpine:3.22 \
      sh -c 'uname -m; head -1 /etc/os-release; hostname' || fail=1

    echo "== 2/5 网络（默认 vmnet 网络 + 出网）=="
    container run --rm docker.io/library/alpine:3.22 \
      sh -c 'ip -4 addr show eth0 | sed -n "s/^ *inet \([^ ]*\).*/\1/p"' || fail=1
    container run --rm docker.io/library/alpine:3.22 \
      sh -c 'wget -q -T 8 -O /dev/null https://mirrors.aliyun.com && echo 出网=OK || echo 出网=FAIL（可能要走代理）' || true

    echo "== 3/5 绑定挂载（宿主目录 ↔ 容器）=="
    mkdir -p .container-test
    echo "from-host-$STAMP" > .container-test/host.txt
    container run --rm -v "$PWD/.container-test:/mnt" docker.io/library/alpine:3.22 \
      sh -c 'cat /mnt/host.txt; echo from-container > /mnt/container.txt' || fail=1
    echo "宿主看到：$(cat .container-test/container.txt 2>/dev/null || echo '<缺失>')"

    echo "== 4/5 命名卷持久化 =="
    container volume create ctest-$STAMP >/dev/null 2>&1
    container run --rm -v ctest-$STAMP:/data docker.io/library/alpine:3.22 \
      sh -c 'echo persisted-$RANDOM > /data/x' || fail=1
    container run --rm -v ctest-$STAMP:/data docker.io/library/alpine:3.22 cat /data/x || fail=1
    container volume delete ctest-$STAMP >/dev/null 2>&1

    echo "== 5/5 已有容器 centos7-test（linux/amd64 → Rosetta）=="
    if container start centos7-test >/dev/null 2>&1; then
      container exec centos7-test cat /etc/redhat-release || fail=1
      container exec centos7-test uname -m || fail=1
      container stop centos7-test >/dev/null 2>&1
    else
      echo "    centos7-test 没起来（看 ./container.sh logs centos7-test --boot）"
      fail=1
    fi

    echo "-----"
    [ "$fail" = 0 ] && echo "全部通过" || { echo "有失败项，见上面的输出"; exit 1; }
    ;;

  *)
    echo "用法: $0 {up|status|down|list|images|run ...|shell [容器]|exec <容器> <命令>|logs <容器>|migrate|rollback|test|path}" >&2
    exit 1
    ;;
esac
