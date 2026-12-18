#!/bin/sh
# configureopnsense.sh — turn a FreeBSD 15.1 Azure VM into an OPNsense NVA for the
# Azure Gateway Load Balancer (GLB) lab.
#
# Build method follows dmauser/opnazure (master): FreeBSD marketplace image +
# opnsense-bootstrap, run by the Custom Script extension (CustomScriptForLinux 1.5).
# The extension fetches this script itself (no fileUris) and runs it with:
#
#   sh configureopnsense.sh <URI> <OpnVersion> <WALinuxVersion> <Primary|Secondary> \
#      <TrustedGW> <LocalIP> <GLBIP> <PeerIP> <PasswordB64>
#
#   $1 URI          Base URI (trailing slash) for the config XMLs and actions_waagent.conf
#   $2 OpnVersion   OPNsense series (26.7+ on FreeBSD 15)
#   $3 WALinux      WALinuxAgent version built from source
#   $4 Role         Primary | Secondary
#   $5 TrustedGW    Trusted subnet gateway (first host), used as LAN_GW
#   $6 LocalIP      This NVA's trusted NIC IP = local VXLAN endpoint (no prefix)
#   $7 GLBIP        Gateway Load Balancer frontend IP = VXLAN remote endpoint
#   $8 PeerIP       Other NVA's trusted IP (HA sync target, Primary only)
#   $9 PasswordB64  Base64 OPNsense root password (empty = default "opnsense")
#
# VXLAN data path (what this script and the XML set up):
#   GLB  --VXLAN VNI 800 / UDP 10800 (internal tunnel)-->  vxlan0 (glbint) --+
#   GLB  --VXLAN VNI 801 / UDP 10801 (external tunnel)-->  vxlan1 (glbext) --+-- bridge0
#   Both tunnels: local = LocalIP on hn1 (trusted NIC), remote = GLBIP.
#   A packet arriving on one tunnel is bridged out of the other one back to the GLB.
#   pf filters on the bridge members (net.link.bridge.pfil_member=1, the default), so
#   rules on glbint / glbext decide what passes. Nothing passes until you add rules.
#   MTU: inner frames are 1500 bytes, the VXLAN outer packet is 1550, so both NICs
#   (hn0, hn1) run at MTU 4000 and the vxlan/bridge interfaces at 1500 (bridge members must
#   share one MTU; the FreeBSD vxlan default of 1450 would drop full-size frames).
#
# Exits non-zero (failing the extension and the deployment) on a bad argument, a failed
# download, an unreplaced placeholder, or when OPNsense is not installed after bootstrap.

URI="${1:-}"
OPN_VERSION="${2:-}"
WA_VERSION="${3:-}"
ROLE="${4:-}"
TRUSTED_GW="${5:-}"
LOCAL_IP="${6:-}"
GLB_IP="${7:-}"
PEER_IP="${8:-}"
PASSWORD_B64="${9:-}"

log() { echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*"; }
die() { log "ERROR: $*"; exit 1; }
fetch_or_die() { fetch -q "$1" || die "Failed to download $1"; }
is_ipv4() { echo "$1" | grep -qE '^([0-9]{1,3}\.){3}[0-9]{1,3}$'; }

# ── Input validation ─────────────────────────────────────────────────────────
[ -n "$URI" ] && [ -n "$OPN_VERSION" ] && [ -n "$WA_VERSION" ] || \
    die "Usage: $0 <URI> <OpnVersion> <WALinuxVersion> <Primary|Secondary> <TrustedGW> <LocalIP> <GLBIP> [PeerIP] [PasswordB64]"
case "$ROLE" in Primary|Secondary) ;; *) die "Invalid role '$ROLE' (Primary|Secondary)." ;; esac
for v in "$TRUSTED_GW" "$LOCAL_IP" "$GLB_IP"; do is_ipv4 "$v" || die "Invalid IPv4 address '$v'."; done
if [ "$ROLE" = "Primary" ]; then is_ipv4 "$PEER_IP" || die "Primary requires PeerIP."; fi

# ── Password ─────────────────────────────────────────────────────────────────
DEFAULT_HASH='$2b$10$YRVoF4SgskIsrXOvOQjGieB9XqHPRra9R7d80B3BZdbY/j21TwBfS'  # "opnsense"
OPN_PASSWORD="opnsense"
if [ -n "$PASSWORD_B64" ]; then
    OPN_PASSWORD=$(echo "$PASSWORD_B64" | b64decode -r 2>/dev/null) || OPN_PASSWORD="opnsense"
    [ -n "$OPN_PASSWORD" ] || OPN_PASSWORD="opnsense"
fi

# bcrypt ($2b$, cost 10). Prints only the hash on stdout; Python crypt module when
# present, else libc crypt(3) through ctypes (crypt was removed in Python 3.13).
generate_bcrypt_hash() {
    PY=$(command -v python3 2>/dev/null || command -v python 2>/dev/null) || return 1
    "$PY" - "$1" <<'PYEOF'
import random, sys, warnings
pw = sys.argv[1]
chars = "./ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789"
salt = "$2b$10$" + "".join(random.SystemRandom().choice(chars) for _ in range(22))
h = None
try:
    warnings.simplefilter("ignore")
    import crypt
    h = crypt.crypt(pw, salt)
except Exception:
    h = None
if not h or not h.startswith("$2b$10$"):
    try:
        import ctypes, ctypes.util
        lib = ctypes.CDLL(ctypes.util.find_library("crypt") or "libcrypt.so")
        lib.crypt.restype = ctypes.c_char_p
        lib.crypt.argtypes = [ctypes.c_char_p, ctypes.c_char_p]
        r = lib.crypt(pw.encode(), salt.encode())
        h = r.decode() if r else None
    except Exception:
        h = None
if not h or not h.startswith("$2b$10$") or len(h) != 60:
    sys.exit(1)
print(h)
PYEOF
}

OPN_HASH="$DEFAULT_HASH"
if [ "$OPN_PASSWORD" != "opnsense" ]; then
    if h=$(generate_bcrypt_hash "$OPN_PASSWORD"); then
        OPN_HASH="$h"
    else
        log "WARNING: bcrypt hashing failed; keeping the default password 'opnsense' (change it after first login)."
        OPN_PASSWORD="opnsense"
    fi
fi

xml_escape() { printf '%s\n' "$1" | sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g'; }
sed_repl_escape() { printf '%s\n' "$1" | sed -e 's/[\\&|]/\\&/g'; }

# ── OPNsense configuration XML ───────────────────────────────────────────────
# Placeholders: yyy = trusted gateway (LAN_GW), lll = local VXLAN endpoint,
#               rrr = GLB frontend (VXLAN remote), xxx = HA sync peer (Primary only)
if [ "$ROLE" = "Primary" ]; then XML=glb-config-active-active-primary.xml; else XML=glb-config.xml; fi
log "Role ${ROLE}: local ${LOCAL_IP}, GLB ${GLB_IP}, gateway ${TRUSTED_GW}, peer ${PEER_IP:-none}"
fetch_or_die "${URI}${XML}"
tr -d '\r' < "$XML" > config.xml || die "Failed to normalise $XML"
sed -i "" \
    -e "s/yyy\.yyy\.yyy\.yyy/${TRUSTED_GW}/g" \
    -e "s/lll\.lll\.lll\.lll/${LOCAL_IP}/g" \
    -e "s/rrr\.rrr\.rrr\.rrr/${GLB_IP}/g" \
    -e "s/<hostname>OPNsense<\/hostname>/<hostname>OPNsense-${ROLE}<\/hostname>/" \
    config.xml
if [ "$ROLE" = "Primary" ]; then
    sed -i "" "s/xxx\.xxx\.xxx\.xxx/${PEER_IP}/g" config.xml
fi
if [ "$OPN_HASH" != "$DEFAULT_HASH" ]; then
    sed -i "" "s|${DEFAULT_HASH}|${OPN_HASH}|g" config.xml
    grep -qF "$OPN_HASH" config.xml || die "Failed to set the root password hash."
    # HA sync logs in to the Secondary as root: same password on both NVAs.
    repl=$(sed_repl_escape "$(xml_escape "$OPN_PASSWORD")")
    sed -i "" "s|<password>opnsense</password>|<password>${repl}</password>|" config.xml
    log "Custom root password applied."
fi
if grep -qE 'yyy\.yyy|lll\.lll|rrr\.rrr|xxx\.xxx' config.xml; then
    die "Unreplaced placeholder left in config.xml."
fi
mkdir -p /usr/local/etc
cp config.xml /usr/local/etc/config.xml || die "Failed to install config.xml"

# ── OPNsense bootstrap ───────────────────────────────────────────────────────
fetch_or_die https://raw.githubusercontent.com/opnsense/update/master/src/bootstrap/opnsense-bootstrap.sh.in
sed -i "" 's/#PermitRootLogin no/PermitRootLogin yes/' /etc/ssh/sshd_config
# pkg unlock/delete return non-zero: disable set -e; delay the reboot so this script finishes.
sed -i "" "s/set -e/#set -e/g" opnsense-bootstrap.sh.in
sed -i "" "s/reboot/shutdown -r +1/g" opnsense-bootstrap.sh.in
log "Running opnsense-bootstrap (series ${OPN_VERSION})..."
sh ./opnsense-bootstrap.sh.in -y -r "$OPN_VERSION"
[ -x /usr/local/sbin/opnsense-version ] || die "OPNsense bootstrap failed (is ${OPN_VERSION} built on this FreeBSD major version?)."
log "Installed: $(/usr/local/sbin/opnsense-version)"

# ── Azure WALinuxAgent ───────────────────────────────────────────────────────
log "Installing WALinuxAgent ${WA_VERSION}..."
PYV=$(python3 -c 'import sys; print("%d%d" % sys.version_info[:2])' 2>/dev/null)
[ -n "$PYV" ] && pkg install -y "py${PYV}-setuptools" >/dev/null 2>&1
fetch_or_die "https://github.com/Azure/WALinuxAgent/archive/refs/tags/v${WA_VERSION}.tar.gz"
tar -xzf "v${WA_VERSION}.tar.gz" || die "Failed to extract WALinuxAgent."
( cd "WALinuxAgent-${WA_VERSION}" && python3 setup.py install --register-service --lnx-distro=freebsd --force ) || \
    log "WARNING: WALinuxAgent install failed (the lab data path does not depend on it)."
PYBIN=$(ls /usr/local/bin/python3.* 2>/dev/null | grep -v '\.py$' | sort -V | tail -1)
[ -n "$PYBIN" ] && [ ! -e /usr/local/bin/python ] && ln -s "$PYBIN" /usr/local/bin/python
[ -f /etc/waagent.conf ] && sed -i "" 's/ResourceDisk.EnableSwap=y/ResourceDisk.EnableSwap=n/' /etc/waagent.conf
fetch_or_die "${URI}actions_waagent.conf"
cp actions_waagent.conf /usr/local/opnsense/service/conf/actions.d/

pkg install -y bash >/dev/null 2>&1 || log "WARNING: bash install failed."

# ── Azure platform fixes (same as opnazure) ──────────────────────────────────
# Static ARP for 168.63.129.16 (LB health probes, wireserver) and drop the host route
# Azure DHCP pushes for it.
cat > /usr/local/etc/rc.syshook.d/start/22-remoteroute <<'EOL'
#!/bin/sh
route delete 168.63.129.16
EOL
chmod +x /usr/local/etc/rc.syshook.d/start/22-remoteroute
{
    echo "# Azure internal VIP - LB health probes and platform services"
    echo 'static_arp_pairs="azvip"'
    echo 'static_arp_azvip="168.63.129.16 12:34:56:78:9a:bc"'
} >> /etc/rc.conf
service static_arp start
echo 'service static_arp start' >> /usr/local/etc/rc.syshook.d/start/20-freebsd

# ── GLB VXLAN safeguard hook ─────────────────────────────────────────────────
# OPNsense 26.7 builds vxlan0/vxlan1 (with ports 10800/10801) and bridge0 from
# config.xml. This hook re-asserts the data path at the end of every boot, in case
# the vxlans were skipped because hn1 had no address yet when they were configured.
cat > /usr/local/etc/rc.syshook.d/start/25-glb-vxlan <<EOL
#!/bin/sh
# NIC MTU 4000 on hn0 (untrusted) and hn1 (trusted). GLB VXLAN data path: vxlan0 (VNI 800/10800) + vxlan1 (VNI 801/10801)
# from ${LOCAL_IP} to GLB ${GLB_IP}, both bridged in bridge0 at MTU 1500.
ifconfig hn0 mtu 4000
ifconfig hn1 mtu 4000
for t in "0 800 10800" "1 801 10801"; do
    set -- \$t
    ifconfig vxlan\$1 >/dev/null 2>&1 || ifconfig vxlan create name vxlan\$1
    if ! ifconfig vxlan\$1 | grep -q "vxlan vni \$2 local ${LOCAL_IP}:\$3 remote ${GLB_IP}:\$3"; then
        ifconfig vxlan\$1 down
        ifconfig vxlan\$1 vxlanid \$2 vxlanlocal ${LOCAL_IP} vxlanremote ${GLB_IP} vxlanlocalport \$3 vxlanremoteport \$3
    fi
    ifconfig vxlan\$1 mtu 1500 up
done
ifconfig bridge0 >/dev/null 2>&1 || ifconfig bridge create name bridge0
for m in vxlan0 vxlan1; do
    ifconfig bridge0 | grep -q "member: \$m " || ifconfig bridge0 addm \$m
done
ifconfig bridge0 up
EOL
chmod +x /usr/local/etc/rc.syshook.d/start/25-glb-vxlan

# One-time WebGUI certificate renewal on first OPNsense boot.
cat > /usr/local/etc/rc.syshook.d/start/94-restartwebgui <<'EOL'
#!/bin/sh
configctl webgui restart renew
rm /usr/local/etc/rc.syshook.d/start/94-restartwebgui
EOL
chmod +x /usr/local/etc/rc.syshook.d/start/94-restartwebgui

log "OPNsense provisioning complete (${ROLE}). Rebooting in about 1 minute."
exit 0
