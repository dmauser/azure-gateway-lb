# VXLAN proof — how traffic really flows between the GLB and OPNsense

Everything below was captured on a live deployment (OPNsense 26.7.11 on FreeBSD 15.1,
provider internal subnet `10.0.0.32/27`, consumer ELB public IP `172.182.232.59`).

## Addressing

| Item | Address | How it is set |
|---|---|---|
| Trusted subnet gateway (`LAN_GW`) | `10.0.0.33` | `cidrHost(prefix, 0)` |
| GLB frontend (`provider-nva-glb` / `FW`) | `10.0.0.36` | static, `cidrHost(prefix, 3)` |
| provider-nva-primary `hn1` | `10.0.0.37` | static, `cidrHost(prefix, 4)` |
| provider-nva-secondary `hn1` | `10.0.0.38` | static, `cidrHost(prefix, 5)` |

The GLB encapsulates from its **frontend IP** (`10.0.0.36`), not from `168.63.129.16`.
`168.63.129.16` is only the source of the TCP 443 health probe.

## Interfaces on each NVA

| OPNsense | Device | GLB tunnel | VNI | UDP port | `ifconfig` shows |
|---|---|---|---|---|---|
| glbint (opt1) | `vxlan0` | Internal | 800 | 10800 | `vxlan vni 800 local 10.0.0.37:10800 remote 10.0.0.36:10800`, mtu 1500 |
| glbext (opt2) | `vxlan1` | External | 801 | 10801 | `vxlan vni 801 local 10.0.0.37:10801 remote 10.0.0.36:10801`, mtu 1500 |
| glbbr (opt3) | `bridge0` | — | — | — | `member: vxlan0`, `member: vxlan1`, mtu 1500 |
| LAN | `hn1` | — | — | — | mtu 4000 (VXLAN adds 50 bytes; Microsoft requires ≥ 1550) |
| WAN | `hn0` | — | — | — | mtu 4000 (management / untrusted NIC, not in the VXLAN path) |

`net.link.bridge.pfil_member=1` (default): pf filters each packet on the member it enters,
so rules on glbext / glbint decide what passes.

## Observed flows

Inbound, Internet client → consumer-vm (`curl http://172.182.232.59`):

```
hn1     10.0.0.36.62190 > 10.0.0.37.10801: UDP, length 74          <- External tunnel
vxlan1  47.187.112.62.62125 > 172.182.232.59.80: Flags [S]   .750955  <- arrives on glbext
vxlan0  47.187.112.62.62125 > 172.182.232.59.80: Flags [S]   .750967  <- bridged out glbint
vxlan0  172.182.232.59.80 > 47.187.112.62.62125: Flags [S.]  .753012  <- reply arrives on glbint
vxlan1  172.182.232.59.80 > 47.187.112.62.62125: Flags [S.]  .753023  <- bridged out glbext
```

Outbound, consumer-vm → Internet (`curl http://example.com` on consumer-vm):

```
vxlan0  172.182.232.59.1024 > 172.66.147.243.80: Flags [S]   .133623  <- arrives on glbint
vxlan1  172.182.232.59.1024 > 172.66.147.243.80: Flags [S]   .133641  <- bridged out glbext
vxlan1  172.66.147.243.80 > 172.182.232.59.1024: Flags [S.]  .142622  <- reply arrives on glbext
vxlan0  172.66.147.243.80 > 172.182.232.59.1024: Flags [S.]  .142634
```

So: **anything coming from the Internet enters on vxlan1 (External, glbext); anything coming
from the consumer side enters on vxlan0 (Internal, glbint).** The inner source of outbound
traffic is already the consumer ELB public IP (SNAT happened before the GLB).

The GLB balances flows across both NVAs (each saw different flows of the same test).

## Expected results

| Rules | Inbound `curl` to consumer ELB | consumer-vm `curl ifconfig.io` |
|---|---|---|
| none (as deployed) | timeout; SYN visible on vxlan1, nothing on vxlan0 | timeout; SYN visible on vxlan0 only |
| glbext: pass TCP dst 80; glbint: pass any | `Test Website on consumer-vm` | consumer ELB public IP |

## How to capture

The root shell is csh: run `/bin/sh` first. Output of a `tcpdump` killed by `timeout` inside
an SSH session can be lost, so write to a file:

```sh
/bin/sh
timeout 30 tcpdump -l -nn -i hn1 -c 10 'udp port 10800 or udp port 10801' > /tmp/hn1.txt 2>&1 &
timeout 30 tcpdump -l -nn -i vxlan1 -c 10 tcp port 80 > /tmp/vx1.txt 2>&1 &
timeout 30 tcpdump -l -nn -i vxlan0 -c 10 tcp port 80 > /tmp/vx0.txt 2>&1 &
# generate traffic, then:
cat /tmp/hn1.txt /tmp/vx1.txt /tmp/vx0.txt
```

## Troubleshooting

| Symptom | Check |
|---|---|
| Nothing on hn1 UDP 10800/10801 | GLB health probe: `tcpdump -nn -i hn1 host 168.63.129.16` must show TCP 443 handshakes answered. Chain present? (`az network lb frontend-ip show ... --query gatewayLoadBalancer.id`) |
| UDP on hn1 but nothing on vxlan1 | `ifconfig vxlan1`: VNI 801, local = this NVA's hn1 IP, ports 10801. Re-run `/usr/local/etc/rc.syshook.d/start/25-glb-vxlan` |
| Packets on vxlan1 but not on vxlan0 | Expected when no glbext rule allows them (Firewall > Log Files > Live View). Also check `ifconfig bridge0` lists both members and all three MTUs are 1500 |
| Small requests work, large transfers stall | MTU: hn1 must be ≥ 1550 (4000 here); vxlan0/vxlan1/bridge0 1500 |
