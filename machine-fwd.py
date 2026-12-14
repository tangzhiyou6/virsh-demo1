#!/usr/bin/env python3
"""把宿主机端口转发到 Apple container machine 里的端口。

Apple `container` 1.7.1 的 machine 没有 `-p/--publish`（那是 `container run`
的能力），machine 直接挂在 vmnet 网段上，宿主可以用 `IP:端口` 直连；
但 IP 每次重建/重启都可能变，这个脚本把「固定 localhost 端口 -> 当前 IP」
这一层补上，写法跟 lima 的 portForwards 等价。

用法：
    python3 machine-fwd.py [-n 机器名] [-l 8082] [-g 80] [--bind 127.0.0.1]

IP 从 `container machine inspect` 解析，每个新连接重新查一次（2 秒缓存），
所以 machine 重启换了 IP 也不用重启转发。Ctrl-C 退出。
"""
import argparse
import json
import socket
import subprocess
import sys
import threading
import time

_cache = {"ip": None, "at": 0.0}


def resolve_ip(name: str) -> str:
    now = time.monotonic()
    if _cache["ip"] and now - _cache["at"] < 2.0:
        return _cache["ip"]
    cmd = ["container", "machine", "inspect"]
    if name:
        cmd.append(name)
    result = subprocess.run(cmd, capture_output=True, text=True, timeout=15)
    if result.returncode != 0:
        raise RuntimeError(result.stderr.strip() or "container machine inspect 失败")
    data = json.loads(result.stdout or "[]")
    if not data:
        raise RuntimeError("找不到 machine: %s" % (name or "(默认)"))
    ip = data[0].get("ipAddress")
    if not ip:
        raise RuntimeError("machine 还没有 IP（可能没在运行）")
    _cache.update(ip=ip, at=time.monotonic())
    return ip


def pipe(src: socket.socket, dst: socket.socket) -> None:
    try:
        while True:
            chunk = src.recv(65536)
            if not chunk:
                break
            dst.sendall(chunk)
    except OSError:
        pass
    finally:
        for sock in (src, dst):
            try:
                sock.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass


def handle(client: socket.socket, name: str, guest_port: int) -> None:
    try:
        upstream = socket.create_connection((resolve_ip(name), guest_port), timeout=5)
    except Exception as exc:  # noqa: BLE001 - 连接失败要尽量把原因打出来
        print("连接失败: %s" % exc, file=sys.stderr, flush=True)
        client.close()
        return
    threading.Thread(target=pipe, args=(client, upstream), daemon=True).start()
    threading.Thread(target=pipe, args=(upstream, client), daemon=True).start()


def main() -> None:
    parser = argparse.ArgumentParser(description="宿主机端口 -> container machine 端口")
    parser.add_argument("-n", "--name", default="", help="machine 名（省略用默认 machine）")
    parser.add_argument("-l", "--listen", type=int, default=8082, help="宿主机端口（默认 8082）")
    parser.add_argument("-g", "--guest", type=int, default=80, help="machine 里的端口（默认 80）")
    parser.add_argument("--bind", default="127.0.0.1", help="宿主机监听地址（默认 127.0.0.1）")
    args = parser.parse_args()

    ip = resolve_ip(args.name)  # 先探一次，machine 没起来就直接退出

    srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    try:
        srv.bind((args.bind, args.listen))
    except OSError as exc:
        print("监听 %s:%d 失败: %s" % (args.bind, args.listen, exc), file=sys.stderr)
        raise SystemExit(1)
    srv.listen(64)

    print(
        "转发 %s:%d -> %s(%s):%d  （Ctrl-C 退出）"
        % (args.bind, args.listen, args.name or "(默认)", ip, args.guest),
        flush=True,
    )

    try:
        while True:
            client, _ = srv.accept()
            threading.Thread(
                target=handle, args=(client, args.name, args.guest), daemon=True
            ).start()
    except KeyboardInterrupt:
        print("已停止", flush=True)
    finally:
        srv.close()


if __name__ == "__main__":
    main()
