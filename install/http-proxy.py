#!/usr/bin/env python3
"""Zero-sudo dual-stack (IPv4 + IPv6) HTTP/CONNECT proxy + sub-ms /__time responder on port 8888."""
import asyncio
import email.utils
import socket
import sys
import time
import urllib.parse


async def pipe(reader: asyncio.StreamReader, writer: asyncio.StreamWriter) -> None:
    try:
        while True:
            data = await reader.read(65536)
            if not data:
                break
            writer.write(data)
            await writer.drain()
    except Exception:
        pass
    finally:
        try:
            writer.close()
        except Exception:
            pass


async def handle_client(client_r: asyncio.StreamReader, client_w: asyncio.StreamWriter) -> None:
    try:
        line = await asyncio.wait_for(client_r.readline(), timeout=15)
        if not line:
            client_w.close()
            return
        parts = line.decode("latin1").strip().split(" ")
        if len(parts) < 3:
            client_w.close()
            return
        method, target, version = parts[0], parts[1], parts[2]
        headers = []
        while True:
            hline = await asyncio.wait_for(client_r.readline(), timeout=15)
            if not hline or hline in (b"\r\n", b"\n"):
                break
            if not hline.lower().startswith(b"proxy-"):
                headers.append(hline)

        if method.upper() != "CONNECT":
            u = urllib.parse.urlsplit(target)
            if target == "/__time" or u.path == "/__time":
                now = time.time()
                body = f"{now:.6f}\n".encode("ascii")
                date_hdr = email.utils.formatdate(now, usegmt=True).encode("ascii")
                client_w.write(
                    b"HTTP/1.1 200 OK\r\n"
                    b"Content-Type: text/plain\r\n"
                    b"Cache-Control: no-store\r\n"
                    b"Date: " + date_hdr + b"\r\n"
                    b"X-Epoch: " + body.strip() + b"\r\n"
                    b"Content-Length: " + str(len(body)).encode("ascii") + b"\r\n"
                    b"Connection: close\r\n\r\n"
                )
                if method.upper() != "HEAD":
                    client_w.write(body)
                await client_w.drain()
                client_w.close()
                return

        if method.upper() == "CONNECT":
            host, _, port_s = target.rpartition(":")
            port = int(port_s) if port_s else 443
            host = host.strip("[]")
            rem_r, rem_w = await asyncio.wait_for(asyncio.open_connection(host, port), timeout=15)
            client_w.write(b"HTTP/1.1 200 Connection Established\r\n\r\n")
            await client_w.drain()
            await asyncio.gather(pipe(client_r, rem_w), pipe(rem_r, client_w))
        else:
            u = urllib.parse.urlsplit(target)
            host = u.hostname or ""
            port = u.port or 80
            path = (u.path or "/") + (f"?{u.query}" if u.query else "")
            rem_r, rem_w = await asyncio.wait_for(asyncio.open_connection(host, port), timeout=15)
            rem_w.write(f"{method} {path} {version}\r\n".encode("latin1"))
            for h in headers:
                rem_w.write(h)
            rem_w.write(b"\r\n")
            await rem_w.drain()
            await asyncio.gather(pipe(client_r, rem_w), pipe(rem_r, client_w))
    except Exception:
        try:
            client_w.write(b"HTTP/1.1 502 Bad Gateway\r\nConnection: close\r\n\r\n")
            await client_w.drain()
        except Exception:
            pass
        try:
            client_w.close()
        except Exception:
            pass


async def main() -> None:
    bind_host = sys.argv[1] if len(sys.argv) > 1 else "::"
    bind_port = int(sys.argv[2]) if len(sys.argv) > 2 else 8888
    sock = None
    if bind_host == "::":
        try:
            sock = socket.socket(socket.AF_INET6, socket.SOCK_STREAM)
            sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            sock.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 0)
            sock.bind(("::", bind_port))
        except Exception:
            if sock:
                sock.close()
            sock = None
    if sock is not None:
        srv = await asyncio.start_server(handle_client, sock=sock)
        print(f"imac-g3 dual-stack proxy + /__time listening on [::]:{bind_port}", flush=True)
    else:
        host = "0.0.0.0" if bind_host == "::" else bind_host
        srv = await asyncio.start_server(handle_client, host, bind_port)
        print(f"imac-g3 proxy + /__time listening on {host}:{bind_port}", flush=True)
    async with srv:
        await srv.serve_forever()


if __name__ == "__main__":
    asyncio.run(main())
