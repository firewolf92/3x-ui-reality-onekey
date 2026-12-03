#!/usr/bin/env bash
# No real DNS, network config, packages or daemons are modified.
set -Eeuo pipefail
root=$(cd -- "$(dirname -- "$0")/.." && pwd)
# shellcheck disable=SC1091
. "$root/install.sh"
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
REALITY_SNI=example.com
timeout() { shift; "$@"; }
sleep() { :; }
getent() {
  if [[ -f "$tmp/nss-fails" && "$2" == example.com ]]; then return 124; fi
  printf '192.0.2.10 STREAM %s\n' "$2"
}
dig() {
  if [[ -f "$tmp/direct-fails" && "$1" == @192.0.2.53 ]]; then return 9; fi
  if [[ -f "$tmp/no-answer" ]]; then printf 'example.net.\n'; return; fi
  printf '192.0.2.10\n'
}
ip() { printf 'default via 192.0.2.1 dev ens3 proto dhcp\n'; }
resolvectl() { printf 'Link 2 (ens3): 192.0.2.53 192.0.2.54\n'; }

dns_stability_probe
touch "$tmp/nss-fails"
if dns_stability_probe; then echo 'FAIL: system DNS failure ignored'; exit 1; fi
rm "$tmp/nss-fails"
touch "$tmp/direct-fails"
if dns_stability_probe; then echo 'FAIL: configured upstream timeout ignored'; exit 1; fi
dns_direct_probe 8.8.8.8
touch "$tmp/no-answer"
if dns_direct_probe 8.8.8.8; then echo 'FAIL: missing A record accepted'; exit 1; fi
rm "$tmp/no-answer"

# Read-only preflight must never call the repair path.
dns_repair() { touch "$tmp/repair-called"; }
if (dns_stability_gate 1) >/dev/null 2>&1; then echo 'FAIL: failed preflight accepted'; exit 1; fi
[[ ! -e "$tmp/repair-called" ]]

# Exact DHCPv4/networkd layout observed on the real VPS.
cat > "$tmp/netplan.yaml" <<'YAML'
network:
  version: 2
  ethernets:
    ens3:
      match:
        macaddress: "02:00:00:00:00:01"
      set-name: ens3
      dhcp4: true
      mtu: 1500
YAML
[[ "$(dns_netplan_id ens3 < "$tmp/netplan.yaml")" == ens3 ]]
if dns_netplan_id ens4 < "$tmp/netplan.yaml"; then echo 'FAIL: wrong interface accepted'; exit 1; fi
sed 's/dhcp4: true/dhcp4: false/' "$tmp/netplan.yaml" > "$tmp/static.yaml"
if dns_netplan_id ens3 < "$tmp/static.yaml"; then echo 'FAIL: static config accepted'; exit 1; fi
sed 's/dhcp4: true/dhcp4: true\n      dhcp6: true/' "$tmp/netplan.yaml" > "$tmp/dual.yaml"
if dns_netplan_id ens3 < "$tmp/dual.yaml"; then echo 'FAIL: dual DHCP accepted'; exit 1; fi
sed 's/dhcp4: true/dhcp4: true\n      nameservers:\n        addresses: [192.0.2.53]/' "$tmp/netplan.yaml" > "$tmp/manual.yaml"
if dns_netplan_id ens3 < "$tmp/manual.yaml"; then echo 'FAIL: manual DNS accepted'; exit 1; fi
sed 's/dhcp4: true/dhcp4: true\n      renderer: NetworkManager/' "$tmp/netplan.yaml" > "$tmp/nm.yaml"
if dns_netplan_id ens3 < "$tmp/nm.yaml"; then echo 'FAIL: NetworkManager accepted'; exit 1; fi

# Timeout must be isolated to the intended backend, never global.
awk '
/^backend / {backend=$2}
/^[[:space:]]*timeout tunnel/ {
  n++; if(backend!="xray_reality" || $3!="30m") exit 1
}
END {if(n!=1) exit 1}
' "$root/install.sh"
echo 'DNS stability, fail-closed preflight, Netplan guards and scoped tunnel timeout passed'
