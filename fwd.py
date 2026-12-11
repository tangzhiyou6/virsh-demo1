# 极简 HTTP CONNECT 代理：把 CONNECT 请求转发到 GitHub 真实 IP（本机 DNS 对 github.com 被劫持）
import socket, threading, sys

TARGET = ("140.82.113.4", 443)

def pipe(a, b):
    try:
        while True:
            d = a.recv(65536)
            if not d: break
            b.sendall(d)
    except Exception: pass
    finally:
        for s in (a, b):
            try: s.shutdown(socket.SHUT_RDWR)
            except Exception: pass
            try: s.close()
            except Exception: pass

def handle(c):
    try:
        req = b""
        while b"\r\n\r\n" not in req:
            chunk = c.recv(4096)
            if not chunk: return c.close()
            req += chunk
        line = req.split(b"\r\n", 1)[0].decode(errors="replace")
        if not line.upper().startswith("CONNECT"):
            c.sendall(b"HTTP/1.1 405 Method Not Allowed\r\n\r\n"); return c.close()
        up = socket.create_connection(TARGET, timeout=20)
        c.sendall(b"HTTP/1.1 200 Connection Established\r\n\r\n")
        print("CONNECT %s -> %s:%d" % (line.split()[1], *TARGET), flush=True)
        threading.Thread(target=pipe, args=(c, up), daemon=True).start()
        threading.Thread(target=pipe, args=(up, c), daemon=True).start()
    except Exception as e:
        print("err:", e, flush=True)
        try: c.close()
        except Exception: pass

srv = socket.socket(); srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
srv.bind(("127.0.0.1", 8443)); srv.listen(32)
print("CONNECT proxy on 127.0.0.1:8443 -> %s:%d" % TARGET, flush=True)
while True:
    c, _ = srv.accept()
    threading.Thread(target=handle, args=(c,), daemon=True).start()
