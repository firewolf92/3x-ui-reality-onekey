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

# Exercise the real overlay transaction against temporary files and mocked
# network commands. No live resolver or real /etc/netplan is touched.
fixture="$tmp/transaction"
mkdir -p "$fixture"
overlay="$fixture/99-onekey-dns.yaml"
cp "$tmp/netplan.yaml" "$fixture/merged-before.yaml"
printf '%s\n' 192.0.2.53 192.0.2.54 > "$fixture/original-dns"
cat > "$fixture/overlay.yaml" <<'YAML'
network:
  version: 2
  ethernets:
    ens3:
      dhcp4-overrides:
        use-dns: false
      nameservers:
        addresses:
          - 8.8.8.8
          - 9.9.9.9
YAML
cat > "$fixture/expected.yaml" <<'YAML'
network:
  version: 2
  ethernets:
    ens3:
      match:
        macaddress: "02:00:00:00:00:01"
      set-name: ens3
      dhcp4: true
      mtu: 1500
      dhcp4-overrides:
        use-dns: false
      nameservers:
        addresses:
          - 8.8.8.8
          - 9.9.9.9
YAML
netplan() {
  case "$1" in
    generate)
      if [[ -f "$fixture/generate-fails" && -f "$overlay" ]]; then return 1; fi
      ;;
    get)
      if [[ -f "$fixture/bad-merge" ]]; then
        sed 's/mtu: 1500/mtu: 1400/' "$fixture/expected.yaml"
      else
        cat "$fixture/expected.yaml"
      fi
      ;;
    *) return 2 ;;
  esac
}
resolvectl() {
  if [[ "$1" == dns && $# -gt 2 ]]; then
    shift 2
    printf '%s\n' "$@" > "$fixture/runtime"
  elif [[ "$1" == dns ]]; then
    printf 'Link 2 (ens3): '
    paste -sd ' ' "$fixture/runtime"
  elif [[ "$1" != flush-caches ]]; then return 2; fi
}
dns_stability_probe() { [[ ! -f "$fixture/probe-fails" ]]; }
cp "$fixture/original-dns" "$fixture/runtime"
for failure in generate-fails bad-merge probe-fails; do
  touch "$fixture/$failure"
  if (dns_apply_overlay "$fixture" "$overlay" ens3 ens3 8.8.8.8 9.9.9.9); then
    echo "FAIL: transaction accepted $failure"; exit 1
  fi
  [[ ! -e "$overlay" ]] || { echo 'FAIL: overlay not rolled back'; exit 1; }
  cmp "$fixture/runtime" "$fixture/original-dns"
  cmp "$fixture/merged-before.yaml" "$tmp/netplan.yaml"
  rm "$fixture/$failure"
done
printf 'existing config\n' > "$overlay"
if (dns_apply_overlay "$fixture" "$overlay" ens3 ens3 8.8.8.8 9.9.9.9); then
  echo 'FAIL: existing overlay was overwritten'; exit 1
fi
grep -Fxq 'existing config' "$overlay"
rm "$overlay"
dns_apply_overlay "$fixture" "$overlay" ens3 ens3 8.8.8.8 9.9.9.9
cmp "$overlay" "$fixture/overlay.yaml"
[[ "$(stat -c %a "$overlay")" == 600 ]]
[[ "$(paste -sd ' ' "$fixture/runtime")" == "8.8.8.8 9.9.9.9" ]]
echo 'DNS write, merged-config verification, failure rollback and no-overwrite fixtures passed'

# Timeout must be isolated to the intended backend, never global.
awk '
/^backend / {backend=$2}
/^[[:space:]]*timeout tunnel/ {
  n++; if(backend!="xray_reality" || $3!="30m") exit 1
}
END {if(n!=1) exit 1}
' "$root/install.sh"
echo 'DNS stability, fail-closed preflight, Netplan guards and scoped tunnel timeout passed'
