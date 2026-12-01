#!/usr/bin/env bash
# Usage: bash setup-tailscale.sh <authkey>
# Requires: bwrap, python3, curl
# Mac must run: ssh -R 9443 -N <this-vm> AFTER this script starts tailscaled
set -e
AUTHKEY="${1:?Usage: $0 <tailscale-authkey>}"
T="$HOME/.local/tailscale"
mkdir -p "$T/state"

echo "[1/6] Downloading Tailscale 1.104.7..."
curl -fsSL --proxy http://proxy:8080 \
  https://pkgs.tailscale.com/stable/tailscale_1.104.7_amd64.tgz \
  -o /tmp/ts.tgz
tar -xz -f /tmp/ts.tgz -C /tmp
cp /tmp/tailscale_1.104.7_amd64/tailscale "$T/tailscale"
cp /tmp/tailscale_1.104.7_amd64/tailscaled "$T/tailscaled"
chmod +x "$T/tailscale" "$T/tailscaled"
rm -rf /tmp/ts.tgz /tmp/tailscale_1.104.7_amd64

echo "[2/6] Writing ts-proxy.py..."
cat > "$T/ts-proxy.py" << 'PYEOF'
#!/usr/bin/env python3
import select, socket, threading, time

LISTEN_ADDRS = [("127.0.0.1", 8081), ("127.0.0.1", 8080)]
UPSTREAM_PROXY = ("proxy", 8080)
TUNNEL_SUFFIX = (".tailscale.com",)
SOCKS5_PROXY = ("127.0.0.1", 9443)

def _socks5_connect(proxy_addr, dst_host, dst_port):
    s = socket.create_connection(proxy_addr, timeout=10)
    s.sendall(b"\x05\x01\x00")
    r = s.recv(2)
    if r != b"\x05\x00":
        s.close()
        raise OSError(f"SOCKS5 auth rejected: {r!r}")
    host_b = dst_host.encode()
    req = bytes([5, 1, 0, 3, len(host_b)]) + host_b + dst_port.to_bytes(2, "big")
    s.sendall(req)
    resp = s.recv(10)
    if len(resp) < 2 or resp[1] != 0:
        s.close()
        raise OSError(f"SOCKS5 CONNECT failed: {resp!r}")
    return s

def relay(a, b):
    while True:
        r, _, _ = select.select([a, b], [], [], 60)
        if not r: break
        for s in r:
            try: data = s.recv(65536)
            except OSError: return
            if not data: return
            other = b if s is a else a
            try: other.sendall(data)
            except OSError: return

def handle(client):
    try:
        buf = b""
        while b"\r\n\r\n" not in buf:
            chunk = client.recv(4096)
            if not chunk: return
            buf += chunk
        first_line = buf.split(b"\r\n")[0].decode()
        parts = first_line.split()
        if len(parts) < 2 or parts[0].upper() != "CONNECT": return
        host_port = parts[1]
        host, _, port = host_port.rpartition(":")
        use_tunnel = any(host == s.lstrip(".") or host.endswith(s) for s in TUNNEL_SUFFIX)
        if use_tunnel:
            port_int = int(port) if port else 443
            print(f"[ts-proxy] {host}:{port_int} -> SOCKS5 tunnel", flush=True)
            try:
                server = _socks5_connect(SOCKS5_PROXY, host, port_int)
            except OSError as e:
                print(f"[ts-proxy] SOCKS5 to {host}:{port_int} failed: {e}", flush=True)
                client.sendall(b"HTTP/1.1 502 Bad Gateway\r\n\r\n")
                return
        else:
            print(f"[ts-proxy] {host}:{port} -> upstream proxy", flush=True)
            server = socket.create_connection(UPSTREAM_PROXY, timeout=10)
            server.sendall(buf)
            resp = b""
            while b"\r\n\r\n" not in resp:
                chunk = server.recv(4096)
                if not chunk: return
                resp += chunk
            if b"200" not in resp.split(b"\r\n")[0]:
                client.sendall(resp)
                return
        client.sendall(b"HTTP/1.1 200 Connection established\r\n\r\n")
        relay(client, server)
    except OSError: pass
    finally: client.close()

def main():
    for addr in LISTEN_ADDRS:
        srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        srv.bind(addr)
        srv.listen(32)
        print(f"ts-proxy listening on {addr[0]}:{addr[1]}", flush=True)
        threading.Thread(target=lambda s=srv: [
            threading.Thread(target=handle, args=(s.accept()[0],), daemon=True).start()
            for _ in iter(int, 1)
        ], daemon=True).start()
    while True:
        time.sleep(3600)

if __name__ == "__main__":
    main()
PYEOF

echo "[3/6] Writing /etc/hosts override..."
cp /etc/hosts "$T/hosts"
grep -q "^127.0.0.1 proxy" "$T/hosts" || echo "127.0.0.1 proxy" >> "$T/hosts"

echo "[4/6] Writing start-tailscaled.sh..."
cat > "$T/start-tailscaled.sh" << 'SHEOF'
#!/usr/bin/env bash
T="$HOME/.local/tailscale"
pkill -f ts-proxy.py 2>/dev/null; sleep 1
python3 "$T/ts-proxy.py" &>> "$T/ts-proxy.log" &
sleep 2
export HTTPS_PROXY=http://127.0.0.1:8081
export HTTP_PROXY=http://127.0.0.1:8081
export NO_PROXY=localhost,127.0.0.1,::1
exec bwrap \
  --ro-bind / / \
  --dev /dev \
  --proc /proc \
  --bind "$T/state" "$T/state" \
  --bind "$T/hosts" /etc/hosts \
  -- "$T/tailscaled" --tun=userspace-networking \
     --state="$T/state/tailscaled.state" \
     --socket="$T/state/tailscaled.sock"
SHEOF
chmod +x "$T/start-tailscaled.sh"

echo "[5/6] Starting tailscaled..."
bash "$T/start-tailscaled.sh" &>> "$T/tailscaled.log" &
sleep 3

echo "[6/6] Registering with Tailscale..."
echo "NOTE: Mac must be running: ssh -R 9443 -N <this-vm-environment-id>"
"$T/tailscale" --socket "$T/state/tailscaled.sock" up \
  --authkey="$AUTHKEY" \
  --hostname="$(hostname)" \
  --accept-routes

"$T/tailscale" --socket "$T/state/tailscaled.sock" status

echo ""
echo "Done! Now run on Mac to keep tunnel alive:"
echo "  ssh -R 9443 -o 'ProxyCommand=codex tcp-tunnel --environment-id %n' -N agent@$(hostname)"
echo ""
echo "And run this on the VM to reverse-tunnel back to Mac (replace MAC_TAILSCALE_IP):"
echo "  ssh -o ProxyCommand='$T/tailscale --socket $T/state/tailscaled.sock nc %h %p' istudy@MAC_TAILSCALE_IP -R 2222:localhost:22 -N"
