# VPN server setup

Search has an optional, browser-only VPN built around [Hysteria 2](https://v2.hysteria.network/). When it is on, Search starts its own `hysteria client` and routes only Search's pages — and WebRTC calls — through your server. The rest of the Mac stays on its normal connection.

This guide sets up a Linux VPS with **Hysteria 2** (for page traffic) and **Coturn** (for WebRTC calls such as Discord voice/video and Google Meet).

## How it works

- **Pages (TCP / HTTP / WebSockets):** Search runs a small loopback SOCKS5 relay in front of `hysteria client` and points every WebKit data store at it (`WKWebsiteDataStore.proxyConfigurations`). Switching the VPN on closes any direct connections WebKit was holding open; if the tunnel drops, pages wait or fail rather than leaking around it. Local addresses (`localhost`, `.local`, private LAN ranges) always go direct.
- **Calls (WebRTC / UDP):** WebRTC sends UDP straight from WebKit, bypassing any SOCKS5 proxy. While the VPN is on, Search forces every page's `RTCPeerConnection` into `iceTransportPolicy: "relay"` and points it at a local UDP relay that forwards through Hysteria's `udpForwarding` to Coturn on the server's loopback (`127.0.0.1:3478`). Calls exit from the VPN server just like pages; if **Call relay** is left empty, calls are blocked rather than going direct.

## 1. Hysteria 2 server (`/etc/hysteria/config.yaml`)

Install Hysteria 2 on the VPS (see the [official install guide](https://v2.hysteria.network/docs/getting-started/Installation/)), provide a TLS certificate and key (or configure `acme`), and write `/etc/hysteria/config.yaml`:

```yaml
listen: :8443

tls:
  cert: /etc/hysteria/cert.pem
  key: /etc/hysteria/key.pem

auth:
  type: password
  password: <PASSWORD>

# Optional: Salamander obfuscation (must match "Obfuscation password" in Search)
# obfs:
#   type: salamander
#   salamander:
#     password: <OBFS_PASSWORD>

# Hysteria's default is 60s; 5m matches Search's 300s client udpForwarding timeout
# so quiet TURN sessions are not torn down mid-call.
udpIdleTimeout: 5m

acl:
  inline:
    # Allow forwarded TURN traffic to reach Coturn on loopback — must come first.
    - direct(127.0.0.1, udp/3478)
    # Block everything else on loopback, link-local, and cloud metadata endpoints.
    - reject(127.0.0.0/8)
    - reject(::1/128)
    - reject(169.254.0.0/16)
    - reject(localhost)
    - direct(all)
```

Hysteria evaluates `acl.inline` rules from top to bottom, so `direct(127.0.0.1, udp/3478)` **must** precede `reject(127.0.0.0/8)`.

Enable and start the service:

```sh
sudo systemctl enable --now hysteria-server
```

## 2. Coturn (`/etc/turnserver.conf`)

Install Coturn (e.g. `sudo apt install coturn`) and replace `/etc/turnserver.conf` with the config below, substituting `<PRIVATE_IP>` (the server's NIC address, from `ip -4 addr`) and `<PUBLIC_IP>` (the server's public IPv4 address):

```ini
listening-ip=127.0.0.1
listening-port=3478

relay-ip=<PRIVATE_IP>
# Cloud VMs behind 1:1 NAT (GCP, AWS, OCI, etc.) need the public/private form
# so Coturn advertises <PUBLIC_IP> while binding <PRIVATE_IP>.
# On bare metal or a VPS with the public IP directly on the NIC, set:
#   relay-ip=<PUBLIC_IP>
#   external-ip=<PUBLIC_IP>
external-ip=<PUBLIC_IP>/<PRIVATE_IP>

min-port=49152
max-port=65535

# Required for WebKit / libwebrtc — do not replace with no-auth (see below).
lt-cred-mech
realm=search-vpn
user=search:search

fingerprint
no-tcp
no-tls
no-dtls
no-tcp-relay
no-cli
no-multicast-peers

# Prevent peers from using the relay to reach loopback, private networks, or this host.
denied-peer-ip=0.0.0.0-0.255.255.255
denied-peer-ip=10.0.0.0-10.255.255.255
denied-peer-ip=100.64.0.0-100.127.255.255
denied-peer-ip=127.0.0.0-127.255.255.255
denied-peer-ip=169.254.0.0-169.254.255.255
denied-peer-ip=172.16.0.0-172.31.255.255
denied-peer-ip=192.168.0.0-192.168.255.255
denied-peer-ip=::1
denied-peer-ip=fc00::-fdff:ffff:ffff:ffff:ffff:ffff:ffff:ffff
denied-peer-ip=fe80::-febf:ffff:ffff:ffff:ffff:ffff:ffff:ffff
denied-peer-ip=<PUBLIC_IP>

total-quota=200
syslog
simple-log
```

If you prefer custom TURN credentials, change `user=search:search` to `user=<USER>:<PASS>` and enter `<USER>:<PASS>@127.0.0.1:3478` in Search's **Call relay** field.

Enable and start Coturn (on Debian/Ubuntu, make sure `TURNSERVER_ENABLED=1` is uncommented in `/etc/default/coturn` if that file exists):

```sh
sudo systemctl enable --now coturn
```

> **Why `lt-cred-mech` is required (do not use `no-auth`)**
>
> Even though Coturn only listens on `127.0.0.1` behind the authenticated Hysteria tunnel, **do not run it with `no-auth`**.
>
> With `no-auth`, Coturn omits `MESSAGE-INTEGRITY` from its `Allocate` (`0x0103`), `CreatePermission` (`0x0108`), and `ChannelBind` (`0x0109`) responses. WebKit's `libwebrtc` (`TurnPort`) accepts the initial unauthenticated `Allocate` — so audio and video connect and stream normally at first — but sends `CreatePermission` and `ChannelBind` with `MESSAGE-INTEGRITY`, drops Coturn's unsigned replies, retransmits 8 times (`0.25s..8s` = `39.75s`, `STUN_TOTAL_TIMEOUT`), and tears down the peer connection every ~40 seconds.
>
> Enabling `lt-cred-mech` with `realm` and `user` fixes this at the protocol level per RFC 5766. Search's local UDP relay also wraps `no-auth` servers as a compatibility fallback so older setups don't drop, but `lt-cred-mech` is the recommended configuration for every server.

## 3. Firewall rules

Apply these rules on both your host firewall (`ufw` / `nftables`) and your cloud provider's VPC firewall / security group:

| Port | Direction | Action | Purpose |
|---|---|---|---|
| `8443/udp` | Inbound | Allow | Hysteria 2 tunnel (match `listen` in `config.yaml`) |
| `49152–65535/udp` | Inbound & outbound | Allow | Coturn WebRTC media relay ports |
| `3478/udp` | Public / external | **Do not open** | Coturn listens on `127.0.0.1` only; reached exclusively through Hysteria |

## 4. Search client settings

Install the Hysteria client on your Mac:

```sh
brew install hysteria
```

Then open **Settings › VPN** in Search (or click **Import `client.yaml`…** to load an existing Hysteria client config):

| Field | What to enter |
|---|---|
| **Server** | `vpn.example.com:8443` (or `<PUBLIC_IP>:8443`) |
| **Password** | The `auth.password` from `/etc/hysteria/config.yaml` |
| **Certificate name** | TLS SNI, only if the certificate's hostname differs from **Server** |
| **Certificate authority** / **Pinned SHA-256** | Optional CA file or certificate SHA-256 pin for self-signed certificates. Leave **Skip the certificate check** off outside testing. |
| **Obfuscation password** | Salamander password if `obfs` is enabled on the server; otherwise leave empty |
| **Call relay** | `127.0.0.1:3478` (uses default `search:search`), or `<USER>:<PASS>@127.0.0.1:3478` for custom Coturn credentials. Leave empty to block WebRTC calls while the VPN is on. |
| **Bandwidth** | Optional `up` and `down` Mbps for Hysteria Brutal (set slightly below your line's real speed). Leave both empty to use BBR. |

Click **Save** (or **Save and reconnect**). Server settings are stored locally in `vpn.json` (`0600`) and are never synced to iCloud. Turn on **Connect when Search opens** if you want the tunnel up before the first tab loads.

## 5. Verification & troubleshooting

### On the server

Check that both services are running and Coturn is bound only to loopback:

```sh
sudo systemctl status hysteria-server coturn
ss -ulnp | grep 3478
```

`ss` should show `127.0.0.1:3478` — never `0.0.0.0:3478` or `<PUBLIC_IP>:3478`.

Confirm `lt-cred-mech` is active by sending an unauthenticated TURN `Allocate` request on loopback:

```sh
python3 -c '
import os, socket, struct
pkt = struct.pack("!HHI12sHH4s", 0x0003, 8, 0x2112A442, os.urandom(12), 0x0019, 4, b"\x11\x00\x00\x00")
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
s.settimeout(2)
s.sendto(pkt, ("127.0.0.1", 3478))
resp, _ = s.recvfrom(1500)
msg = struct.unpack("!H", resp[:2])[0]
print(f"type=0x{msg:04x}", "Unauthorized" if b"Unauthorized" in resp else resp)
'
```

- `type=0x0113 Unauthorized` (`401 Unauthorized` challenge): `lt-cred-mech` is active and working as expected.
- `type=0x0103`: Coturn accepted an unauthenticated `Allocate` — check `/etc/turnserver.conf` for `no-auth` and restart `coturn`.

### In Search

Open Hysteria's log from the log icon in the VPN panel, **Settings › VPN › Log**, or directly at:

```text
~/Library/Application Support/Search/vpn/client.log
```

A healthy connection logs both listeners:

- `SOCKS5 server listening` — page traffic is wired through the tunnel.
- `UDP forwarding listening` — WebRTC call traffic is wired to the server's TURN relay.

### Common issues

- **Pages work, calls fail to connect:** Verify `direct(127.0.0.1, udp/3478)` appears *above* `reject(127.0.0.0/8)` in Hysteria's `acl.inline`, that `coturn` is running on `127.0.0.1:3478`, that UDP `49152–65535` is open inbound and outbound on the host and cloud firewall, and that `external-ip=<PUBLIC_IP>/<PRIVATE_IP>` is set if the server sits behind 1:1 NAT.
- **Calls connect, then drop every ~40 seconds:** Coturn is running with `no-auth` instead of `lt-cred-mech`, or the `user` credentials in `/etc/turnserver.conf` don't match **Call relay** in Search.
- **VPN panel says `Search only · calls blocked`:** The **Call relay** field in **Settings › VPN** is empty. Set it to `127.0.0.1:3478` (or `<USER>:<PASS>@127.0.0.1:3478`) and save.
