#!/usr/bin/env bash
# Apple container 日常操作助手 —— 与 lima.sh / vm.sh 的用法对齐
#   ./container.sh up|status|down|start|stop|rm|list|images|run|shell|exec|logs
#                  machine {list|start|stop|rm|shell|inspect|fwd}
#                  check|migrate|rollback|test|path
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

# launchd 的硬性条件：服务 plist 所在卷必须启用属主（不能是 noowners）。
# 否则 `container system start` 只会报一句 “failed to get a response from
# apiserver”，真实原因是 `Bootstrap failed: 5` / “bad ownership/permissions”（122）。
# 已实测：同一份 plist 在 ~/Library、/tmp、`hdiutil attach -owners on` 的镜像上都
# 能加载，唯独 noowners 卷上失败。
volume_check() {
  if [ ! -d "$VOLUME_ROOT" ]; then
    echo "外置卷 $VOLUME_ROOT 未挂载" >&2
    return 1
  fi
  if ! mount | grep -q "on $VOLUME_ROOT "; then
    echo "$VOLUME_ROOT 不是独立挂载点" >&2
    return 1
  fi
  if diskutil info "$VOLUME_ROOT" 2>/dev/null | grep -q 'Owners:[[:space:]]*Disabled'; then
    echo "$VOLUME_ROOT 是 noowners 挂载：launchd 会拒绝加载其上的服务 plist。" >&2
    echo "修复（一次性、失败可回退）：" >&2
    echo "  sudo diskutil enableOwnership $VOLUME_ROOT" >&2
    return 1
  fi
  return 0
}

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
  local old="$1" new="$2" esc_old pct_old f n=0
  # 元数据里的路径有两种写法：plist 里的 /Users/…，JSON 里的 \/Users\/…
  # 还有 file:// URL 里把空格写成 %20 的（kernel.json / runtime-configuration.json）。
  # 用 perl 把 "/" 变成 "\\?/"、空格变成 "(?:%20| )"，一次匹配所有写法。
  esc_old=$(printf '%s' "$old" | sed 's|/|\\/|g')
  pct_old=$(printf '%s' "$old" | sed 's| |%20|g; s|/|\\/|g')
  export RW_OLD="$old" RW_NEW="$new"
  # 不能按扩展名找：snapshots/<hash>/snapshot-info 就没有扩展名，漏了它容器会报
  # “The file “snapshot” couldn’t be opened … No such file or directory”。
  # 策略：所有小文件（元数据都很小；513 GiB 的稀疏镜像按大小排除），
  # 命中“原始路径”或“JSON 转义的 \/ 形式”才改写。
  while IFS= read -r -d '' f; do
    if grep -qF -- "$old" "$f" 2>/dev/null || grep -qF -- "$esc_old" "$f" 2>/dev/null \
       || grep -qF -- "$pct_old" "$f" 2>/dev/null; then
      perl -pi -e 'BEGIN { $o = $ENV{RW_OLD}; $n = $ENV{RW_NEW};
        $p = join("", map { $_ eq "/" ? "\\\\?/" : $_ eq " " ? "(?:%20| )" : quotemeta($_) } split(//, $o)); }
        s/$p/$n/g;' "$f" 2>/dev/null && n=$((n+1))
    fi
  done < <(find "$APP_ROOT" -type f -size -2000000c -print0)
  # 符号链接也要改：kernels/default.kernel-arm64 -> …/kernels/vmlinux-…
  # 漏掉它的话容器会报 “default kernel not configured for architecture arm64”
  local t
  while IFS= read -r -d '' f; do
    t=$(readlink "$f" 2>/dev/null) || continue
    case "$t" in
      "$old"/*) ln -sfn "${new}${t#"$old"}" "$f" ;;
    esac
  done < <(find "$APP_ROOT" -type l -print0)
  local left
  left=$(find "$APP_ROOT" -type f -size -2000000c -print0 2>/dev/null |
    xargs -0 grep -lF -e "$old" -e "$esc_old" -e "$pct_old" 2>/dev/null | wc -l | tr -d ' ')
  echo "   已改写 $n 个文件"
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
      volume_check || exit 1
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

  # ── 容器生命周期 ──────────────────────────────────────────────
  start)
    shift
    [ $# -gt 0 ] || { echo "用法: $0 start <容器...>   （先用 $0 list 看有哪些）" >&2; exit 1; }
    container start "$@"
    ;;

  stop)
    shift
    [ $# -gt 0 ] || { echo "用法: $0 stop <容器...|--all>   （只停容器；停服务用 $0 down）" >&2; exit 1; }
    container stop "$@"
    ;;

  rm|delete)
    shift
    [ $# -gt 0 ] || { echo "用法: $0 rm <容器...|--all> [-f]   （-f 可删运行中的容器）" >&2; exit 1; }
    container delete "$@" || {
      echo "提示：运行中的容器要加 -f，或先 $0 stop <容器>" >&2
      exit 1
    }
    ;;

  # ── container machine 生命周期（CLI 没有 machine start，用 machine run 引导）──
  machine)
    shift
    sub="${1:-list}"; [ $# -gt 0 ] && shift
    case "$sub" in
      list|ls)
        container machine list
        ;;
      start)
        # 不传名字就用默认 machine；true 只是为了让 VM 起来后立即返回
        if [ $# -gt 0 ]; then
          container machine run -n "$1" -- true
        else
          container machine run -- true
        fi || exit 1
        container machine list
        ;;
      stop)
        if [ $# -gt 0 ]; then
          container machine stop "$1"
        else
          container machine stop
        fi
        ;;
      rm|delete)
        [ $# -gt 0 ] || { echo "用法: $0 machine rm <machine>   （machine delete 必须点名）" >&2; exit 1; }
        # 运行中先停再删；已停的 stop 会报错，忽略即可
        container machine stop "$1" >/dev/null 2>&1 || true
        container machine delete "$1"
        ;;
      shell)
        # 直接进 machine；没启动的话 machine run 会先引导，省略名字用默认 machine
        if [ $# -gt 0 ]; then
          exec container machine run -n "$1" -i -t
        fi
        exec container machine run -i -t
        ;;
      inspect)
        # CLI 本来就支持省略 id（用默认 machine），这里只做透传
        if [ $# -gt 0 ]; then
          container machine inspect "$1"
        else
          container machine inspect
        fi
        ;;
      fwd|forward)
        # machine 没有 -p，用宿主侧转发把固定 localhost 端口接到 machine IP
        name=""; hostp=8082; guestp=80
        [ $# -gt 0 ] && { name="$1"; shift; }
        [ $# -gt 0 ] && { hostp="$1"; shift; }
        [ $# -gt 0 ] && { guestp="$1"; }
        fwd_args=(-l "$hostp" -g "$guestp")
        [ -n "$name" ] && fwd_args+=(-n "$name")
        exec python3 "$PWD/machine-fwd.py" "${fwd_args[@]}"
        ;;
      *)
        echo "用法: $0 machine {list|start [名字]|stop [名字]|rm <名字>|shell [名字]|inspect [名字]|fwd [名字] [宿主端口] [guest端口]}" >&2
        exit 1
        ;;
    esac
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

  repair)
    # 幂等补刀：只把 APP_ROOT 里残留的旧 root 路径改掉（迁移中断/漏文件时用）
    volume_check || exit 1
    rewrite_paths "$OLD_ROOT" "$APP_ROOT" || exit 1
    ;;

  check)
    # 迁移/启动的前置条件自检：都是“不满足就会静默失败”的点，先查省事
    rc=0
    echo "== 1. 外置卷 =="
    df -h "$VOLUME_ROOT" 2>/dev/null | tail -1
    volume_check || rc=1
    mount | grep " $VOLUME_ROOT " || true

    echo "== 2. 目标目录 =="
    if [ -d "$APP_ROOT" ]; then
      echo "存在：$APP_ROOT（实占 $(du -sh "$APP_ROOT" | cut -f1)）"
      if touch "$APP_ROOT/.write-test" 2>/dev/null; then
        rm -f "$APP_ROOT/.write-test"; echo "可写：是"
      else
        echo "可写：否"; rc=1
      fi
      esc_old=$(printf '%s' "$OLD_ROOT" | sed 's|/|\\/|g')
      pct_old=$(printf '%s' "$OLD_ROOT" | sed 's| |%20|g; s|/|\\/|g')
      left=$(find "$APP_ROOT" -type f -size -2000000c -print0 2>/dev/null |
        xargs -0 grep -lF -e "$OLD_ROOT" -e "$esc_old" -e "$pct_old" 2>/dev/null | wc -l | tr -d ' ')
      echo "元数据里残留旧 root 路径的文件：$left"
      [ "$left" = 0 ] || rc=1
      dangling=$(find "$APP_ROOT" -type l ! -exec test -e {} \; -print 2>/dev/null | wc -l | tr -d ' ')
      echo "悬空符号链接：$dangling"
      [ "$dangling" = 0 ] || { find "$APP_ROOT" -type l ! -exec test -e {} \; -print 2>/dev/null | sed 's/^/    /'; rc=1; }
      if compgen -G "$APP_ROOT/kernels/*" >/dev/null; then echo "内核：有"; else echo "内核：缺"; rc=1; fi
    else
      echo "不存在（migrate 会创建，至少需要 $(du -sh "$OLD_ROOT" 2>/dev/null | cut -f1) 空间）"
    fi

    echo "== 3. 源目录 =="
    if [ -d "$OLD_ROOT" ]; then
      echo "存在：$OLD_ROOT（实占 $(du -sh "$OLD_ROOT" | cut -f1)）"
    else
      echo "不存在：$OLD_ROOT（没有可搬的数据，或已经搬完）"
    fi

    echo "== 4. 服务状态 =="
    echo "状态=$(svc_status)；服务 root=$(svc_root)；目标 root=$APP_ROOT"
    [ "$(svc_status)" = running ] && [ "$(svc_root)" != "$APP_ROOT" ] && {
      echo "注意：服务正跑在旧 root，migrate 会先把它停掉"
    }
    leftover=$(launchctl print gui/$(id -u) 2>/dev/null | grep -c "com\.apple\.container")
    echo "launchd 中 container 相关条目数：$leftover（migrate 会先全部 stop 再 start）"

    echo "== 5. 已有的容器/镜像（按当前服务 root 读）=="
    container list -a 2>/dev/null | head -5 || true
    echo "-----"
    [ "$rc" = 0 ] && echo "自检通过：可以执行 ./container.sh migrate 或 up" \
                 || echo "自检有问题，先按上面的提示处理"
    exit "$rc"
    ;;

  migrate)
    # 默认从 ~/Library 搬到 APP_ROOT；目标已有数据时需 FORCE=1 明确覆盖
    case "$APP_ROOT" in
      */apple-container) ;;
      *) echo "拒绝迁移，APP_ROOT 不像专用目录：$APP_ROOT" >&2; exit 1 ;;
    esac
    volume_check || exit 1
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
    # 用本地已有镜像的短名，避免 docker.io 直连超时（镜像已缓存，不会真的拉）
    IMG="${CTR_IMAGE:-alpine:3.22}"
    echo "== 1/5 基础运行（arm64 原生）=="
    container run --rm "$IMG" \
      sh -c 'uname -m; head -1 /etc/os-release; hostname' || fail=1

    echo "== 2/5 网络（默认 vmnet 网络 + 出网）=="
    container run --rm "$IMG" \
      sh -c 'ip -4 addr show eth0 | sed -n "s/^ *inet \([^ ]*\).*/\1/p"' || fail=1
    container run --rm "$IMG" \
      sh -c 'wget -q -T 8 -O /dev/null https://mirrors.aliyun.com && echo 出网=OK || echo 出网=FAIL（可能要走代理）' || true

    echo "== 3/5 绑定挂载（宿主目录 ↔ 容器）=="
    mkdir -p .container-test
    echo "from-host-$STAMP" > .container-test/host.txt
    container run --rm -v "$PWD/.container-test:/mnt" "$IMG" \
      sh -c 'cat /mnt/host.txt; echo from-container > /mnt/container.txt' || fail=1
    echo "宿主看到：$(cat .container-test/container.txt 2>/dev/null || echo '<缺失>')"

    echo "== 4/5 命名卷持久化 =="
    container volume create ctest-$STAMP >/dev/null 2>&1
    container run --rm -v ctest-$STAMP:/data "$IMG" \
      sh -c 'echo persisted-$RANDOM > /data/x' || fail=1
    container run --rm -v ctest-$STAMP:/data "$IMG" cat /data/x || fail=1
    container volume delete ctest-$STAMP >/dev/null 2>&1

    echo "== 5/5 已有容器 centos7-test（linux/amd64 → Rosetta）=="
    if start_out=$(container start centos7-test 2>&1); then
      container exec centos7-test cat /etc/redhat-release || fail=1
      container exec centos7-test uname -m || fail=1
      container stop centos7-test >/dev/null 2>&1
    else
      echo "    centos7-test 没起来：$start_out"
      echo "    （绑定挂载源不存在也会这样，见 container inspect centos7-test 的 mounts）"
      fail=1
    fi

    echo "-----"
    [ "$fail" = 0 ] && echo "全部通过" || { echo "有失败项，见上面的输出"; exit 1; }
    ;;

  *)
    echo "用法: $0 {check|up|status|down}" >&2
    echo "      容器: start <容器...> | stop <容器...|--all> | rm <容器...|--all> [-f]" >&2
    echo "            list | images | run ... | shell [容器] | exec <容器> <命令> | logs <容器>" >&2
    echo "      machine: list | start [名字] | stop [名字] | rm <名字> | shell [名字] | inspect [名字]" >&2
    echo "      其他: migrate | repair | rollback | test | path" >&2
    exit 1
    ;;
esac
