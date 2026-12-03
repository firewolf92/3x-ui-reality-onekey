#!/usr/bin/env bash
set -Eeuo pipefail
IFS=$'\n\t'
umask 077

PROJECT_DIR="/etc/3xui-onekey"
STATE_FILE="$PROJECT_DIR/config.env"
CLIENT_FILE="$PROJECT_DIR/client-link.txt"
SITE_ROOT="/var/www/onekey-site"
INSTALL_MARKER="$PROJECT_DIR/.installation-incomplete"
XRAY_INTERNAL_PORT_DEFAULT="2443"
CADDY_TLS_PORT_DEFAULT="8443"
REALITY_SNI_DEFAULT="www.microsoft.com"
REALITY_PORT="443"
# Pinned upstream release: vendor mirror archives are tied to these exact assets.
XUI_PINNED_TAG="v3.11.0"
XUI_MIRROR_TAG="mirror-3xui-v3.11.0"
XUI_MIRROR_BASE="https://github.com/firewolf92/3x-ui-reality-onekey/releases/download/${XUI_MIRROR_TAG}"
XUI_UPSTREAM_BASE="https://github.com/MHSanaei/3x-ui/releases/download/${XUI_PINNED_TAG}"

log() { printf '\033[1;32m[+]\033[0m %s\n' "$*"; }
die() { printf '\033[1;31m[x]\033[0m %s\n' "$*" >&2; exit 1; }

cleanup() { if [[ -n "${COOKIE_FILE:-}" ]]; then rm -f -- "$COOKIE_FILE"; fi; }
trap cleanup EXIT
trap 'die "安装过程中发生错误（行 $LINENO）。请保存屏幕输出后再排查，不要重复强行安装。"' ERR

require_root() {
  [[ ${EUID:-$(id -u)} -eq 0 ]] || die "请使用 root 用户执行。"
}

load_os() {
  [[ -r /etc/os-release ]] || die "无法识别系统。"
  # shellcheck disable=SC1091
  . /etc/os-release
  OS_ID="${ID:-}"
  case "$OS_ID" in
    debian|ubuntu) ;;
    *) die "当前仅支持 Debian/Ubuntu，检测到: $OS_ID" ;;
  esac
}

random_port() {
  local p
  for _ in $(seq 1 50); do
    p=$(shuf -i 20000-45000 -n 1)
    if ! ss -ltnH 2>/dev/null | awk '{print $4}' | grep -Eq "(:|\\])${p}$"; then
      printf '%s' "$p"
      return 0
    fi
  done
  return 1
}

prompt_values() {
  SITE_DOMAIN="${SITE_DOMAIN:-}"
  PANEL_DOMAIN="${PANEL_DOMAIN:-}"
  ACME_EMAIL="${ACME_EMAIL:-}"
  REALITY_SNI="${REALITY_SNI:-$REALITY_SNI_DEFAULT}"

  if [[ -t 0 ]]; then
    [[ -n "$SITE_DOMAIN" ]] || read -r -p "正常网站域名（例如 example.com）: " SITE_DOMAIN
    [[ -n "$PANEL_DOMAIN" ]] || read -r -p "面板域名（例如 panel.example.com）: " PANEL_DOMAIN
    [[ -n "$ACME_EMAIL" ]] || read -r -p "证书联系邮箱: " ACME_EMAIL
    read -r -p "Reality SNI [${REALITY_SNI}]: " _sni || true
    [[ -z "${_sni:-}" ]] || REALITY_SNI="$_sni"
  fi

  [[ "$SITE_DOMAIN" =~ ^([A-Za-z0-9-]+\.)+[A-Za-z]{2,}$ ]] || die "SITE_DOMAIN 格式不正确。"
  [[ "$PANEL_DOMAIN" =~ ^([A-Za-z0-9-]+\.)+[A-Za-z]{2,}$ ]] || die "PANEL_DOMAIN 格式不正确。"
  [[ "$REALITY_SNI" =~ ^([A-Za-z0-9-]+\.)+[A-Za-z]{2,}$ ]] || die "REALITY_SNI 格式不正确。"
  [[ "$SITE_DOMAIN" != "$PANEL_DOMAIN" ]] || die "站点域名和面板域名不能相同。"
  [[ "$ACME_EMAIL" =~ ^[^[:space:]@]+@[^[:space:]@]+\.[^[:space:]@]+$ ]] || die "ACME_EMAIL 格式不正确。"
}

preflight_clean_host() {
  if [[ -e "$INSTALL_MARKER" ]]; then
    die "发现上次未完成的安装记录。请先检查机器；确需清理时使用 install.sh --cleanup-failed。"
  fi
  if [[ -e /etc/x-ui/x-ui.db || -e /usr/local/x-ui ]]; then
    die "检测到现有 3x-ui/x-ui。第一版仅支持干净 VPS，为避免覆盖现有配置已停止。"
  fi
  if systemctl list-unit-files 2>/dev/null | grep -Eq '^(caddy|haproxy)\.service'; then
    die "检测到已有 Caddy/HAProxy。第一版不会覆盖已有反代配置。"
  fi
  if command -v ss >/dev/null 2>&1; then
    local used
    used=$(ss -ltnH | awk '{print $4}' | grep -E '(:80|:443)$' || true)
    [[ -z "$used" ]] || die "端口 80/443 已被占用:\n$used"
  fi
}

mark_install_incomplete() {
  install -d -m 0700 "$PROJECT_DIR"
  printf 'started_utc=%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$INSTALL_MARKER"
  chmod 0600 "$INSTALL_MARKER"
}

# Deliberate, manual cleanup only for an installation that this script marked
# incomplete. It never changes APT packages or existing firewall/SSH rules.
cleanup_failed_install() {
  require_root
  [[ -f "$INSTALL_MARKER" && ! -L "$INSTALL_MARKER" ]] ||
    die "没有本脚本创建的未完成安装标记；拒绝清理。"
  [[ -t 0 ]] || die "清理必须在交互式终端确认。"
  printf '将停止 x-ui/Caddy/HAProxy 并卸载失败安装时装入的 Caddy/HAProxy 软件包；其他基础软件包和 UFW 配置保持不变。\n'
  read -r -p '确认请输入 CLEANUP：' ans
  [[ "$ans" == CLEANUP ]] || die "用户取消。"
  local dir rel
  dir="/root/3xui-onekey-backups/failed-install-$(date -u +%Y%m%d-%H%M%S)-${BASHPID}"
  install -d -m 0700 "$dir"
  local -a save=()
  for rel in /etc/3xui-onekey /etc/x-ui /usr/local/x-ui /usr/bin/x-ui              /etc/systemd/system/x-ui.service /etc/systemd/system/x-ui.service.d              /etc/caddy/Caddyfile /etc/haproxy/haproxy.cfg /var/www/onekey-site; do
    [[ -e "$rel" || -L "$rel" ]] && save+=("$rel")
  done
  if (( ${#save[@]} > 0 )); then
    tar -czf "$dir/partial-state.tar.gz" "${save[@]}"
    ( cd "$dir"; sha256sum partial-state.tar.gz > partial-state.tar.gz.sha256 )
  fi
  for svc in haproxy caddy x-ui; do
    systemctl disable --now "$svc" 2>/dev/null || true
  done
  # Caddy/HAProxy were absent during the clean-host preflight and are
  # installed by this script. Remove them now so a second preflight does
  # not reject their leftover systemd units. No autoremove or UFW reset.
  DEBIAN_FRONTEND=noninteractive apt-get remove -y caddy haproxy ||
    die "无法卸载失败安装留下的 Caddy/HAProxy；请检查 APT 错误。安装标记仍保留。"
  rm -rf -- /usr/local/x-ui /etc/x-ui /etc/systemd/system/x-ui.service.d     /etc/3xui-onekey /var/www/onekey-site
  rm -f -- /usr/bin/x-ui /etc/systemd/system/x-ui.service     /etc/caddy/Caddyfile /etc/haproxy/haproxy.cfg     /usr/local/sbin/onekey-status /usr/local/sbin/onekey-update     /usr/local/sbin/onekey-uninstall /usr/local/sbin/onekey-recovery
  systemctl daemon-reload
  printf '清理完成；部分状态已保存至 %s。其他基础软件包及 UFW 规则未删除。\n' "$dir"
}

install_base_packages() {
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -y
  apt-get install -y ca-certificates curl jq openssl iproute2 dnsutils ufw haproxy python3 debian-keyring debian-archive-keyring apt-transport-https
  systemctl stop haproxy 2>/dev/null || true
}

install_caddy() {
  if apt-cache show caddy >/dev/null 2>&1; then
    apt-get install -y caddy
  else
    log "系统源没有 Caddy，切换到 Caddy 官方软件源。"
    apt-get install -y gnupg
    curl -1sLf 'https://dl.cloudsmith.io/public/caddy/stable/gpg.key' | gpg --dearmor -o /usr/share/keyrings/caddy-stable-archive-keyring.gpg
    curl -1sLf 'https://dl.cloudsmith.io/public/caddy/stable/debian.deb.txt' > /etc/apt/sources.list.d/caddy-stable.list
    apt-get update -y
    apt-get install -y caddy
  fi
  systemctl stop caddy 2>/dev/null || true
}

get_public_ipv4() {
  PUBLIC_IPV4=$(curl -4fsS --max-time 10 https://api.ipify.org || true)
  if [[ ! "$PUBLIC_IPV4" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
    PUBLIC_IPV4=$(curl -4fsS --max-time 10 https://ipv4.icanhazip.com | tr -d '[:space:]' || true)
  fi
  [[ "$PUBLIC_IPV4" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || die "无法获取 VPS 公网 IPv4。"
}

# Short bounded resolver checks. NSS may return cached answers; direct
# upstream tests (when dig is installed) complement, not replace, NSS.
dns_system_probe() {
  local host round result failed=0
  for round in 1 2 3; do
    for host in "$REALITY_SNI" api.github.com raw.githubusercontent.com; do
      if ! result=$(timeout 5 getent ahostsv4 "$host" 2>/dev/null) || [[ -z "$result" ]]; then
        printf '[!] DNS round %s: %s failed or timed out\n' "$round" "$host" >&2
        failed=1
      fi
    done
    [[ "$round" == 3 ]] || sleep 1
  done
  return "$failed"
}

dns_default_iface() {
  local routes
  routes=$(ip -4 route show default | awk '{for(i=1;i<NF;i++) if($i=="dev") print $(i+1)}' | sort -u)
  [[ "$routes" =~ ^[A-Za-z0-9_.-]+$ ]] || return 1
  printf '%s\n' "$routes"
}

dns_direct_probe() {
  local server="$1" round host result
  for round in 1 2 3; do
    for host in "$REALITY_SNI" api.github.com raw.githubusercontent.com; do
      result=$(dig @"$server" "$host" A +short +time=2 +tries=1 2>/dev/null) || return 1
      grep -Eq '^([0-9]{1,3}\.){3}[0-9]{1,3}$' <<< "$result" || return 1
    done
  done
}

dns_stability_probe() {
  local iface line server failed=0
  local -a servers=()
  dns_system_probe || failed=1
  if command -v dig >/dev/null && command -v resolvectl >/dev/null &&
     iface=$(dns_default_iface) && line=$(resolvectl dns "$iface" 2>/dev/null); then
    IFS=' ' read -r -a servers <<< "${line#*: }"
    for server in "${servers[@]}"; do
      [[ "$server" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || continue
      if ! dns_direct_probe "$server"; then
        printf '[!] Configured DNS %s failed direct tests\n' "$server" >&2
        failed=1
      fi
    done
  else
    printf '[!] Direct upstream DNS test unavailable; NSS results only.\n' >&2
  fi
  return "$failed"
}

# Only the tested single-interface Ubuntu DHCPv4/networkd layout is
# eligible for persistent repair. Refuse static or complex configurations.
dns_netplan_id() {
  python3 -c '
import sys,yaml,re
n=yaml.safe_load(sys.stdin)["network"]
e=n.get("ethernets",{})
if len(e)!=1 or any(n.get(k) for k in ("bridges","bonds","vlans","tunnels","wifis","vrfs","dummy-devices","modems")):
    sys.exit("Unsupported network layout")
k,v=next(iter(e.items()))
if not re.fullmatch(r"[A-Za-z0-9_.-]+",k) or (k!=sys.argv[1] and v.get("set-name")!=sys.argv[1]):
    sys.exit("Interface mismatch")
if v.get("renderer",n.get("renderer","networkd"))!="networkd" or v.get("dhcp4") is not True or v.get("dhcp6"):
    sys.exit("Unsupported renderer/DHCP configuration")
if v.get("nameservers",{}).get("addresses") or v.get("dhcp4-overrides",{}).get("use-dns") is False:
    sys.exit("Existing manual DNS: refuse overwrite")
print(k)
' "$1"
}

dns_repair() (
  require_root
  load_os
  [[ "$REALITY_SNI" =~ ^([A-Za-z0-9-]+\.)+[A-Za-z]{2,}$ ]] || die "目标域名格式错误。"
  [[ "$OS_ID" == ubuntu && -t 0 ]] || die "持久 DNS 修复仅支持交互式 Ubuntu Netplan；其他环境请人工修复。"
  for cmd in dig netplan resolvectl python3 ip; do
    command -v "$cmd" >/dev/null || die "缺少 $cmd；未修改 DNS。"
  done
  if ! systemctl is-active --quiet systemd-networkd || ! systemctl is-active --quiet systemd-resolved; then
    die "不支持的网络管理方式；未修改 DNS。"
  fi
  iface=$(dns_default_iface) || die "无法唯一识别默认网卡。"
  [[ -z "$(ip -6 route show default)" ]] || die "存在 IPv6 默认路由，需要人工核对 DNS。"
  id=$(netplan get | dns_netplan_id "$iface") || die "Netplan 配置不符合安全修复条件。"
  cfg=/etc/netplan/99-onekey-dns.yaml
  for path in "$cfg" /run/netplan/99-onekey-dns.yaml /lib/netplan/99-onekey-dns.yaml; do
    [[ ! -e "$path" && ! -L "$path" ]] || die "已有 DNS 覆盖文件；拒绝覆盖。"
  done
  old_line=$(resolvectl dns "$iface")
  IFS=' ' read -r -a old_dns <<< "${old_line#*: }"
  [[ "${#old_dns[@]}" -gt 0 ]] || die "无法保存当前 DNS。"
  for server in "${old_dns[@]}"; do
    [[ "$server" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || die "原 DNS 不是普通 IPv4；拒绝修改。"
  done
  chosen=()
  for server in 8.8.8.8 9.9.9.9 1.1.1.1; do
    if dns_direct_probe "$server"; then
      log "DNS $server 通过候选测试"
      chosen+=("$server")
    else
      printf '[!] DNS %s 未通过候选测试\n' "$server" >&2
    fi
    [[ "${#chosen[@]}" -lt 2 ]] || break
  done
  [[ "${#chosen[@]}" -eq 2 ]] || die "不足两个通过测试的公共 DNS；未修改系统。"
  printf '网卡 %s DNS 将从 %s 切换为 %s；保留 IP、网关和路由。\n' "$iface" "${old_dns[*]}" "${chosen[*]}"
  printf '公共 DNS 可能影响私有域名。仅在专用 VPS 上确认，并确保服务商控制台可用。\n'
  read -r -p '确认请输入 DNS-REPAIR：' answer
  [[ "$answer" == DNS-REPAIR ]] || die "已取消 DNS 修复。"
  backup=$(mktemp -d /root/onekey-dns-backup.XXXXXXXX)
  cp -a /etc/netplan "$backup/"
  netplan get > "$backup/merged-before.yaml"
  printf '%s\n' "$iface" > "$backup/interface"
  printf '%s\n' "${old_dns[@]}" > "$backup/original-dns"
  printf 'network:\n  version: 2\n  ethernets:\n    "%s":\n      dhcp4-overrides:\n        use-dns: false\n      nameservers:\n        addresses:\n          - %s\n          - %s\n' \
    "$id" "${chosen[0]}" "${chosen[1]}" > "$backup/overlay.yaml"
  dns_apply_overlay "$backup" "$cfg" "$iface" "$id" "${chosen[@]}"
)

# The write/verify transaction accepts explicit paths for isolated fixture tests.
# Only dns_repair calls it on a real host after the eligibility and consent checks.
dns_apply_overlay() (
  local backup="$1" cfg="$2" iface="$3" id="$4"
  shift 4
  local -a chosen=("$@") old_dns=()
  local created done_repair rc tmp_overlay
  mapfile -t old_dns < "$backup/original-dns"
  created=0
  done_repair=0
  rc=0
  trap 'rc=$?; if [[ "$done_repair" == 0 && "$created" == 1 ]]; then
      if cmp -s "$cfg" "$backup/overlay.yaml"; then
        rm -f -- "$cfg" || printf "[!] 无法撤销 DNS 文件\n" >&2
        netplan generate || printf "[!] 请从备份人工恢复 Netplan\n" >&2
      else
        printf "[!] DNS 文件已变化，请人工核对\n" >&2
      fi
      resolvectl dns "$iface" "${old_dns[@]}" || printf "[!] 请人工恢复运行 DNS\n" >&2
      resolvectl flush-caches || true
    fi
    printf "DNS 备份目录: %s\n" "$backup"
    exit "$rc"' EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  tmp_overlay=$(mktemp "$(dirname -- "$cfg")/.onekey-dns.XXXXXXXX") || die "无法创建临时文件。"
  if ! cp "$backup/overlay.yaml" "$tmp_overlay" || ! chmod 600 "$tmp_overlay" || ! ln -T -- "$tmp_overlay" "$cfg"; then
    rm -f -- "$tmp_overlay"
    die "无法创建 DNS 文件。"
  fi
  created=1
  rm -f -- "$tmp_overlay"
  netplan generate || die "Netplan 生成失败，撤销本次修改。"
  netplan get > "$backup/merged-after.yaml" || die "无法读取合并后的 Netplan。"
  if ! python3 - "$backup" "$id" "${chosen[@]}" <<'PY_VERIFY_DNS'
import sys,yaml,pathlib
p=pathlib.Path(sys.argv[1])
before=yaml.safe_load((p/"merged-before.yaml").read_text())
after=yaml.safe_load((p/"merged-after.yaml").read_text())
v=before["network"]["ethernets"][sys.argv[2]]
v.setdefault("dhcp4-overrides",{})["use-dns"]=False
v.setdefault("nameservers",{})["addresses"]=sys.argv[3:]
if before!=after:
    sys.exit("Unexpected effective Netplan changes")
PY_VERIFY_DNS
  then die "Netplan 合并结果不符合预期，撤销本次修改。"; fi
  resolvectl dns "$iface" "${chosen[@]}" || die "运行 DNS 切换失败。"
  resolvectl flush-caches || die "DNS 缓存清理失败。"
  [[ "$(resolvectl dns "$iface")" == *": ${chosen[0]} ${chosen[1]}" ]] || die "运行 DNS 未按预期生效。"
  dns_stability_probe || die "新 DNS 复测失败，撤销本次修改。"
  done_repair=1
  log "DNS 已持久化并通过复测；尚未重启验证。回滚见 README。"
)

dns_stability_gate() {
  local read_only="$1"
  if dns_stability_probe; then return 0; fi
  if [[ "$read_only" == 0 && -t 0 ]]; then
    local choice
    read -r -p 'DNS 检测失败。尝试受保护的 DNS 修复？[y/N] ' choice
    if [[ "$choice" == y || "$choice" == Y ]]; then
      dns_repair
      dns_stability_probe || die "DNS 仍未通过预检。"
      return 0
    fi
  fi
  die "DNS 稳定性预检失败；停止后续安装。请修复解析再运行安装。可在支持的 Ubuntu 上使用 --dns-repair。"
}

# Transport/HTTPS only; not a REALITY authentication test.
target_tls_check() {
  curl --noproxy '*' -4 -sS --connect-timeout 5 --max-time 12 \
    -o /dev/null "https://${REALITY_SNI}/"
}

resource_advice() {
  local mem swap
  IFS=' ' read -r mem swap < <(awk '/^MemTotal:/{m=$2}/^SwapTotal:/{s=$2}END{print m,s}' /proc/meminfo)
  if (( mem < 786432 && swap == 0 )); then
    printf '[!] 低内存 VPS 且无 Swap；建议按 README 创建 1 GiB Swap（不自动写入磁盘）。\n' >&2
  fi
  if [[ "$(systemd-detect-virt 2>/dev/null || true)" == kvm ]] &&
     systemctl is-active --quiet fwupd-refresh.timer; then
    printf '[!] KVM 的 fwupd 定时任务已启用；仅在确有内存压力时按 README 评估关闭。\n' >&2
  fi
}

# Read-only DNS validation before APT. getent is on stock Debian/Ubuntu.
preflight_dns() {
  local domain="$1" ips
  if command -v getent >/dev/null 2>&1; then
    ips=$(timeout 5 getent ahostsv4 "$domain" 2>/dev/null | awk '{print $1}' | sort -u || true)
  elif command -v dig >/dev/null 2>&1; then
    ips=$(dig +time=2 +tries=1 +short A "$domain" | tr -d '\r' | grep -E '^([0-9]{1,3}\.){3}[0-9]{1,3}$' || true)
  else
    die "缺少 getent/dig，无法进行无修改的 DNS 预检。"
  fi
  grep -Fxq "$PUBLIC_IPV4" <<< "$ips" ||
    die "$domain 没有解析到 VPS IPv4 $PUBLIC_IPV4。请先设置正确的 DNS A 记录，Cloudflare 首次部署使用灰云；尚未安装软件或写入配置。"
}
verify_dns() {
  local domain="$1" ips
  ips=$(dig +time=2 +tries=1 +short A "$domain" | tr -d '\r' | grep -E '^([0-9]{1,3}\.){3}[0-9]{1,3}$' || true)
  grep -Fxq "$PUBLIC_IPV4" <<<"$ips" || die "$domain 当前没有直接解析到 $PUBLIC_IPV4。请检查 A 记录；Cloudflare 首次部署请使用 DNS only（灰云）。"
}

# Download availability check only. Never install by probing a URL.
url_reachable() {
  curl -fsSLI --retry 1 --connect-timeout 8 --max-time 25 "$1" >/dev/null 2>&1
}

xui_arch() {
  case "$(uname -m)" in
    x86_64|amd64) printf 'amd64' ;;
    aarch64|arm64) printf 'arm64' ;;
    *) die "内置 3x-ui 版本镜像目前仅支持 amd64/arm64；检测到 $(uname -m)。" ;;
  esac
}

probe_3xui_upstream() {
  local arch="$1"
  url_reachable "https://raw.githubusercontent.com/MHSanaei/3x-ui/${XUI_PINNED_TAG}/install.sh" &&
    url_reachable "https://raw.githubusercontent.com/MHSanaei/3x-ui/${XUI_PINNED_TAG}/x-ui.sh" &&
    url_reachable "${XUI_UPSTREAM_BASE}/x-ui-linux-${arch}.tar.gz" &&
    url_reachable "${XUI_UPSTREAM_BASE}/x-ui-linux-${arch}.tar.gz.sha256"
}

probe_3xui_mirror() {
  local arch="$1"
  url_reachable "${XUI_MIRROR_BASE}/manifest.sha256" &&
    url_reachable "${XUI_MIRROR_BASE}/install.sh" &&
    url_reachable "${XUI_MIRROR_BASE}/x-ui.sh" &&
    url_reachable "${XUI_MIRROR_BASE}/x-ui.service.debian" &&
    url_reachable "${XUI_MIRROR_BASE}/x-ui-linux-${arch}.tar.gz" &&
    url_reachable "${XUI_MIRROR_BASE}/x-ui-linux-${arch}.tar.gz.sha256"
}

choose_3xui_source() {
  local arch="$1" preference="${ONEKEY_3XUI_SOURCE:-auto}"
  case "$preference" in
    auto)
      if probe_3xui_upstream "$arch"; then printf 'upstream'; return; fi
      if probe_3xui_mirror "$arch"; then printf 'mirror'; return; fi
      die "官方 3x-ui 和自有固定版本镜像均不可访问；拒绝开始安装 3x-ui。请检查网络及自有 Release 是否完整。"
      ;;
    upstream)
      probe_3xui_upstream "$arch" ||
        die "强制官方源，但 v3.11.0 的安装资源不可用；不自动改用镜像。"
      printf 'upstream'
      ;;
    mirror)
      probe_3xui_mirror "$arch" ||
        die "强制自有镜像，但 Release 中缺少必要资源或当前网络不可访问。"
      printf 'mirror'
      ;;
    *) die "ONEKEY_3XUI_SOURCE 仅支持 auto、upstream、mirror。" ;;
  esac
}

# Mirror manifest is checksummed against an installer retrieved from the
# same immutable release. The installer itself validates release tarballs
# against sidecars mirrored byte-for-byte from upstream.
download_mirror_installer() {
  local dest="$1" manifest="$2" expected actual
  curl -fLSs --retry 3 --connect-timeout 15 --max-time 120 \
    "${XUI_MIRROR_BASE}/manifest.sha256" -o "$manifest" ||
    die "无法下载自有镜像的 SHA256 清单。"
  curl -fLSs --retry 3 --connect-timeout 15 --max-time 120 \
    "${XUI_MIRROR_BASE}/install.sh" -o "$dest" ||
    die "无法下载自有镜像的固定版本安装脚本。"
  expected=$(awk '$2 == "install.sh" {print $1}' "$manifest")
  [[ "$expected" =~ ^[a-f0-9]{64}$ ]] ||
    die "自有镜像的安装脚本 SHA256 清单格式错误。"
  actual=$(sha256sum "$dest" | awk '{print $1}')
  [[ "$actual" == "$expected" ]] ||
    die "自有镜像的安装脚本 SHA256 不匹配，拒绝执行。"
  bash -n "$dest" || die "自有镜像安装脚本 Bash 语法检查失败。"
}

install_3xui() {
  PANEL_PORT=$(random_port) || die "无法找到可用的随机面板端口。"
  PANEL_USER="admin_$(openssl rand -hex 4)"
  PANEL_PASSWORD=$(openssl rand -base64 24 | tr -d '\n' | tr '/+' 'Aa' | cut -c1-28)
  PANEL_BASE="/$(openssl rand -hex 10)/"

  local arch source installer manifest work
  arch=$(xui_arch)
  source=$(choose_3xui_source "$arch")
  log "安装 3x-ui ${XUI_PINNED_TAG}（来源：${source}；无人值守模式）..."
  work=$(mktemp -d /tmp/3xui-onekey-upstream.XXXXXXXX)
  chmod 0700 "$work"
  installer="$work/install.sh"
  manifest="$work/manifest.sha256"
  if [[ "$source" == mirror ]]; then
    download_mirror_installer "$installer" "$manifest"
  else
    if ! curl -fLSs --retry 3 --connect-timeout 15 --max-time 120 \
      "https://raw.githubusercontent.com/MHSanaei/3x-ui/${XUI_PINNED_TAG}/install.sh" -o "$installer"; then
      rm -rf -- "$work"
      die "官方安装脚本下载失败；尚未启动上游安装，请改用 ONEKEY_3XUI_SOURCE=mirror 重试或使用失败清理。"
    fi
    bash -n "$installer" || { rm -rf -- "$work"; die "官方 3x-ui 安装脚本语法错误。"; }
  fi
  # Do not retry a second installer after a partial upstream failure: that
  # could overwrite an incompletely initialized panel or its credentials.
  if ! XUI_NONINTERACTIVE=1 \
    XUI_USERNAME="$PANEL_USER" XUI_PASSWORD="$PANEL_PASSWORD" \
    XUI_PANEL_PORT="$PANEL_PORT" XUI_WEB_BASE_PATH="$PANEL_BASE" \
    XUI_SSL_MODE=none bash "$installer" "$XUI_PINNED_TAG"; then
    rm -rf -- "$work"
    die "3x-ui 安装未完成；不要重复安装。请先检查失败标记及日志。"
  fi
  rm -rf -- "$work"
  [[ -r /etc/x-ui/install-result.env ]] || die "3x-ui 安装结果文件缺失。"
  systemctl is-active --quiet x-ui || die "3x-ui 服务未正常启动。"
}

wait_panel() {
  local url="http://127.0.0.1:${PANEL_PORT}${PANEL_BASE}"
  for _ in $(seq 1 30); do
    if curl -fsS --max-time 2 "$url" >/dev/null 2>&1; then return 0; fi
    sleep 1
  done
  die "3x-ui 面板在本机端口没有正常响应。"
}

fetch_panel_csrf() {
  local result
  result=$(curl -fsS --max-time 10 -b "$COOKIE_FILE" -c "$COOKIE_FILE" \
    "$PANEL_LOCAL/csrf-token") || die "无法取得 3x-ui CSRF Token。"
  CSRF_TOKEN=$(jq -er 'select(.success == true) | .obj | strings | select(length > 0)' \
    <<< "$result") || die "3x-ui 未返回有效 CSRF Token。"
}

panel_login() {
  PANEL_LOCAL="http://127.0.0.1:${PANEL_PORT}${PANEL_BASE%/}"
  local payload response
  COOKIE_FILE=$(mktemp /tmp/3xui-onekey-cookie.XXXXXXXX)
  chmod 0600 "$COOKIE_FILE"
  fetch_panel_csrf
  payload=$(jq -n --arg u "$PANEL_USER" --arg p "$PANEL_PASSWORD" '{username:$u,password:$p}')
  response=$(curl -fsS --max-time 10 -b "$COOKIE_FILE" -c "$COOKIE_FILE" \
    -H "X-CSRF-Token: $CSRF_TOKEN" -H 'Content-Type: application/json' \
    --data "$payload" "$PANEL_LOCAL/login") || die "3x-ui 自动登录请求失败。"
  jq -e '.success == true' <<< "$response" >/dev/null ||
    die "3x-ui API 登录失败；请确认安装凭据及后台安全设置。"
  # 3x-ui clears anonymous CSRF state when login privileges change.
  fetch_panel_csrf
}
create_reality_inbound() {
  UUID=$(cat /proc/sys/kernel/random/uuid)
  SHORT_ID=$(openssl rand -hex 8)
  CLIENT_EMAIL="default-$(openssl rand -hex 3)"
  XRAY_INTERNAL_PORT="$XRAY_INTERNAL_PORT_DEFAULT"

  local key_json private_key public_key payload response
  key_json=$(curl -fsS -b "$COOKIE_FILE" "$PANEL_LOCAL/panel/api/server/getNewX25519Cert")
  jq -e '.success == true' <<<"$key_json" >/dev/null || die "Reality X25519 密钥生成失败: $key_json"
  private_key=$(jq -r '.obj.privateKey' <<<"$key_json")
  public_key=$(jq -r '.obj.publicKey' <<<"$key_json")
  [[ -n "$private_key" && "$private_key" != null && -n "$public_key" && "$public_key" != null ]] || die "Reality 密钥为空。"

  payload=$(jq -n     --arg uuid "$UUID" --arg email "$CLIENT_EMAIL" --arg sni "$REALITY_SNI"     --arg priv "$private_key" --arg pub "$public_key" --arg sid "$SHORT_ID"     --argjson port "$XRAY_INTERNAL_PORT"     '{
      enable:true,remark:"onekey-reality-443",listen:"127.0.0.1",port:$port,protocol:"vless",expiryTime:0,total:0,
      settings:{clients:[{id:$uuid,email:$email,flow:"xtls-rprx-vision",enable:true,expiryTime:0,totalGB:0,limitIp:0,subId:""}],decryption:"none",fallbacks:[]},
      streamSettings:{network:"tcp",security:"reality",tcpSettings:{header:{type:"none"}},realitySettings:{
        show:false,xver:0,target:($sni + ":443"),serverNames:[$sni],privateKey:$priv,minClientVer:"",maxClientVer:"",maxTimediff:0,
        shortIds:[$sid],mldsa65Seed:"",settings:{publicKey:$pub,fingerprint:"chrome",serverName:"",spiderX:"/",mldsa65Verify:""}
      }},
      sniffing:{enabled:true,destOverride:["http","tls","quic"],metadataOnly:false,routeOnly:false}
    }')

  response=$(curl -fsS -b "$COOKIE_FILE" -H "X-CSRF-Token: $CSRF_TOKEN" -H 'Content-Type: application/json' --data "$payload" "$PANEL_LOCAL/panel/api/inbounds/add")
  jq -e '.success == true' <<<"$response" >/dev/null || die "创建 Reality 入站失败: $response"
  REALITY_PUBLIC_KEY="$public_key"

  for _ in $(seq 1 20); do
    if ss -ltnH | awk '{print $4}' | grep -Eq "(:|\\])${XRAY_INTERNAL_PORT}$"; then return 0; fi
    sleep 1
  done
  die "Reality 入站已写入面板，但 Xray 内部端口没有启动。"
}

create_site() {
  install -d -m 0755 "$SITE_ROOT"
  cat > "$SITE_ROOT/index.html" <<'HTML'
<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<meta name="robots" content="index,follow"><title>Aster Systems</title>
<meta name="description" content="Independent software and infrastructure studio.">
<style>
:root{color-scheme:light dark}*{box-sizing:border-box}body{margin:0;font:16px/1.6 system-ui,-apple-system,Segoe UI,sans-serif;background:#f7f7f5;color:#1b1b1b}.wrap{max-width:980px;margin:auto;padding:64px 24px}.nav{display:flex;justify-content:space-between;align-items:center}.brand{font-weight:700;letter-spacing:.06em}.hero{padding:120px 0 90px}.hero h1{font-size:clamp(42px,8vw,82px);line-height:1.02;margin:0 0 24px;max-width:850px}.hero p{max-width:620px;color:#555;font-size:19px}.grid{display:grid;grid-template-columns:repeat(auto-fit,minmax(220px,1fr));gap:18px}.card{padding:24px;border:1px solid #ddd;border-radius:18px;background:#fff}.card h2{font-size:18px;margin:0 0 8px}.footer{padding:80px 0 20px;color:#777;font-size:14px}@media(prefers-color-scheme:dark){body{background:#111;color:#eee}.hero p{color:#aaa}.card{background:#171717;border-color:#333}.footer{color:#888}}
</style>
</head><body><main class="wrap">
<nav class="nav"><div class="brand">ASTER SYSTEMS</div><div>Independent studio</div></nav>
<section class="hero"><h1>Software, systems and practical infrastructure.</h1><p>We build focused digital tools and reliable infrastructure for small teams and independent projects.</p></section>
<section class="grid"><article class="card"><h2>Software</h2><p>Small, maintainable applications designed around real workflows.</p></article><article class="card"><h2>Infrastructure</h2><p>Simple deployments, observability and operational automation.</p></article><article class="card"><h2>Research</h2><p>Prototype-driven technical research with clear documentation.</p></article></section>
<footer class="footer">© <span id="y"></span> Aster Systems</footer></main>
<script>document.getElementById('y').textContent=new Date().getFullYear()</script></body></html>
HTML
  printf 'User-agent: *\nAllow: /\n' > "$SITE_ROOT/robots.txt"
  # The installer runs with umask 077. Caddy runs as a different user and
  # needs world-readable permissions for these intentionally public files.
  chmod 0644 "$SITE_ROOT/index.html" "$SITE_ROOT/robots.txt"
}

render_caddyfile() {
  local output="$1"
  cat > "$output" <<EOF_CADDY
{
    email ${ACME_EMAIL}
    auto_https disable_redirects
    http_port 80
    https_port ${CADDY_TLS_PORT}
}
http://${SITE_DOMAIN} {
    redir https://${SITE_DOMAIN}{uri} permanent
}
http://${PANEL_DOMAIN} {
    redir https://${PANEL_DOMAIN}{uri} permanent
}
${SITE_DOMAIN} {
    root * ${SITE_ROOT}
    encode zstd gzip
    file_server
}
${PANEL_DOMAIN} {
    reverse_proxy 127.0.0.1:${PANEL_PORT}
}
EOF_CADDY
}

configure_caddy() {
  CADDY_TLS_PORT="$CADDY_TLS_PORT_DEFAULT"
  local candidate
  candidate=$(mktemp /etc/caddy/.Caddyfile.onekey.XXXXXXXX)
  render_caddyfile "$candidate"
  # Validation must complete BEFORE the live Caddyfile is replaced.
  if ! caddy validate --config "$candidate" --adapter caddyfile; then
    rm -f -- "$candidate"
    die "Caddyfile 语法检查失败；没有覆盖当前配置。"
  fi
  if [[ -e /etc/caddy/Caddyfile ]]; then
    cp -a -- /etc/caddy/Caddyfile "/etc/caddy/Caddyfile.pre-onekey.$(date -u +%Y%m%d%H%M%S).$$"
  fi
  install -m 0644 "$candidate" /etc/caddy/Caddyfile
  rm -f -- "$candidate"
  systemctl enable --now caddy
  for _ in $(seq 1 45); do
    if ss -ltnH | awk '{print $4}' | grep -Eq "(:|\\])${CADDY_TLS_PORT}$"; then return 0; fi
    sleep 1
  done
  journalctl -u caddy -n 80 --no-pager >&2 || true
  die "Caddy 没有在内部 TLS 端口启动。"
}
configure_haproxy() {
  cat > /etc/haproxy/haproxy.cfg <<EOF_HAPROXY
global
    log /dev/log local0
    log /dev/log local1 notice
    daemon
    maxconn 4096
defaults
    log global
    mode tcp
    option tcplog
    timeout connect 5s
    timeout client 1m
    timeout server 1m
frontend tls_mux
    bind *:443
    mode tcp
    tcp-request inspect-delay 5s
    tcp-request content accept if { req_ssl_hello_type 1 }
    acl is_site req_ssl_sni -i ${SITE_DOMAIN}
    acl is_panel req_ssl_sni -i ${PANEL_DOMAIN}
    use_backend caddy_tls if is_site
    use_backend caddy_tls if is_panel
    default_backend xray_reality
backend caddy_tls
    mode tcp
    server caddy 127.0.0.1:${CADDY_TLS_PORT} check
backend xray_reality
    mode tcp
    timeout tunnel 30m
    server xray 127.0.0.1:${XRAY_INTERNAL_PORT} check
EOF_HAPROXY
  haproxy -c -f /etc/haproxy/haproxy.cfg
  systemctl enable haproxy
  systemctl restart haproxy
  systemctl is-active --quiet haproxy || die "HAProxy 启动失败。"
}

resolve_ssh_port() {
  local port="" candidates=""
  if [[ -n "${ONEKEY_SSH_PORT:-}" ]]; then
    port="$ONEKEY_SSH_PORT"
  elif [[ -n "${SSH_CONNECTION:-}" ]]; then
    port=$(awk '{print $4}' <<< "$SSH_CONNECTION")
  elif command -v sshd >/dev/null 2>&1; then
    candidates=$(sshd -T 2>/dev/null | awk '$1 == "port" {print $2}' | sort -u)
    [[ $(wc -w <<< "$candidates") -eq 1 ]] ||
      die "无法唯一确定 SSH 端口；请显式传入 ONEKEY_SSH_PORT=实际端口。"
    port="$candidates"
  else
    die "无法确定 SSH 端口。为避免 UFW 锁定，请设置 ONEKEY_SSH_PORT=实际端口。"
  fi
  if [[ ! "$port" =~ ^[1-9][0-9]{0,4}$ ]]; then die "无效 SSH 端口：$port"; fi
  if (( port > 65535 )); then die "无效 SSH 端口：$port"; fi
  SSH_PORT="$port"
  log "UFW 将保留 SSH TCP 端口：$SSH_PORT"
}

configure_firewall() {
  local ssh_port="$SSH_PORT"
  ufw --force reset >/dev/null
  ufw default deny incoming >/dev/null
  ufw default allow outgoing >/dev/null
  ufw allow "${ssh_port}/tcp" >/dev/null
  ufw allow 80/tcp >/dev/null
  ufw allow 443/tcp >/dev/null
  ufw --force enable >/dev/null
  UFW_SSH_PORT="$ssh_port"
}

save_state() {
  install -d -m 0700 "$PROJECT_DIR"
  cat > "$STATE_FILE" <<EOF_STATE
SITE_DOMAIN=${SITE_DOMAIN}
PANEL_DOMAIN=${PANEL_DOMAIN}
ACME_EMAIL=${ACME_EMAIL}
PUBLIC_IPV4=${PUBLIC_IPV4}
PANEL_PORT=${PANEL_PORT}
PANEL_USER=${PANEL_USER}
PANEL_PASSWORD=${PANEL_PASSWORD}
PANEL_BASE=${PANEL_BASE}
XRAY_INTERNAL_PORT=${XRAY_INTERNAL_PORT}
CADDY_TLS_PORT=${CADDY_TLS_PORT}
REALITY_SNI=${REALITY_SNI}
UUID=${UUID}
SHORT_ID=${SHORT_ID}
REALITY_PUBLIC_KEY=${REALITY_PUBLIC_KEY}
UFW_SSH_PORT=${UFW_SSH_PORT}
EOF_STATE
  chmod 600 "$STATE_FILE"
  CLIENT_LINK="vless://${UUID}@${PUBLIC_IPV4}:${REALITY_PORT}?type=tcp&security=reality&sni=${REALITY_SNI}&pbk=${REALITY_PUBLIC_KEY}&sid=${SHORT_ID}&fp=chrome&spx=%2F&flow=xtls-rprx-vision#onekey-reality"
  printf '%s\n' "$CLIENT_LINK" > "$CLIENT_FILE"
  chmod 600 "$CLIENT_FILE"
}

install_helpers() {
  curl -fsSL https://raw.githubusercontent.com/firewolf92/3x-ui-reality-onekey/main/status.sh -o /usr/local/sbin/onekey-status
  curl -fsSL https://raw.githubusercontent.com/firewolf92/3x-ui-reality-onekey/main/update.sh -o /usr/local/sbin/onekey-update
  curl -fsSL https://raw.githubusercontent.com/firewolf92/3x-ui-reality-onekey/main/uninstall.sh -o /usr/local/sbin/onekey-uninstall
  curl -fsSL https://raw.githubusercontent.com/firewolf92/3x-ui-reality-onekey/main/recovery.sh -o /usr/local/sbin/onekey-recovery
  chmod 0755 /usr/local/sbin/onekey-status /usr/local/sbin/onekey-update /usr/local/sbin/onekey-uninstall /usr/local/sbin/onekey-recovery
}

health_check() {
  systemctl is-active --quiet x-ui || die "健康检查失败: x-ui 未运行。"
  systemctl is-active --quiet caddy || die "健康检查失败: caddy 未运行。"
  systemctl is-active --quiet haproxy || die "健康检查失败: haproxy 未运行。"
  ss -ltnH | awk '{print $4}' | grep -Eq '(:|\])443$' || die "健康检查失败: 公网 443 未监听。"
  ss -ltnH | awk '{print $4}' | grep -Eq "(:|\\])${XRAY_INTERNAL_PORT}$" || die "健康检查失败: Xray 内部端口未监听。"
  ss -ltnH | awk '{print $4}' | grep -Eq "(:|\\])${CADDY_TLS_PORT}$" || die "健康检查失败: Caddy 内部 TLS 端口未监听。"
  local ok=0 deadline=$((SECONDS + 180)) attempts=0 site_result panel_result
  while (( SECONDS < deadline )); do
    if curl --noproxy '*' -fsS --max-time 6 --resolve "${SITE_DOMAIN}:443:127.0.0.1" "https://${SITE_DOMAIN}/" >/dev/null 2>&1 &&
      curl --noproxy '*' -fsS --max-time 6 --resolve "${PANEL_DOMAIN}:443:127.0.0.1" "https://${PANEL_DOMAIN}${PANEL_BASE}" >/dev/null 2>&1; then
      ok=1
      break
    fi
    (( attempts += 1 ))
    if (( attempts % 10 == 0 )); then log "等待网站与面板 HTTPS 就绪（证书签发可能需要一些时间）..."; fi
    sleep 2
  done
  if [[ "$ok" != 1 ]]; then
    site_result=$(curl --noproxy '*' -sS --max-time 6 \
      --resolve "${SITE_DOMAIN}:443:127.0.0.1" -o /dev/null \
      -w 'HTTP=%{http_code} TLS=%{ssl_verify_result}' "https://${SITE_DOMAIN}/" 2>&1 || true)
    panel_result=$(curl --noproxy '*' -sS --max-time 6 \
      --resolve "${PANEL_DOMAIN}:443:127.0.0.1" -o /dev/null \
      -w 'HTTP=%{http_code} TLS=%{ssl_verify_result}' "https://${PANEL_DOMAIN}${PANEL_BASE}" 2>&1 || true)
    printf '[x] 健康检查诊断：网站 %s；面板 %s\n' "$site_result" "$panel_result" >&2
    journalctl -u caddy -n 40 --no-pager >&2 || true
    journalctl -u haproxy -n 20 --no-pager >&2 || true
    die "健康检查失败: 等待约 180 秒仍未通过；请根据以上 HTTP/TLS 状态检查站点权限、HAProxy 和证书。"
  fi
}

print_summary() {
  cat <<EOF_SUMMARY

============================================================
  3x-ui Reality OneKey 部署完成
============================================================
网站：      https://${SITE_DOMAIN}/
面板：      https://${PANEL_DOMAIN}${PANEL_BASE}
面板用户：  ${PANEL_USER}
面板密码：  ${PANEL_PASSWORD}

协议：      VLESS + REALITY + XTLS-Vision
公网端口：  443
Reality SNI: ${REALITY_SNI}
UUID：      ${UUID}
Public Key：${REALITY_PUBLIC_KEY}
Short ID：  ${SHORT_ID}

客户端链接：
${CLIENT_LINK}

状态： onekey-status
升级： onekey-update
卸载： onekey-uninstall
============================================================
EOF_SUMMARY
}


# Only resumes the narrow failure window after official 3x-ui installation
# and before this script has created the Reality inbound or written our state.
load_existing_panel() {
  local result_file=/etc/x-ui/install-result.env
  [[ -f "$INSTALL_MARKER" && ! -L "$INSTALL_MARKER" ]] ||
    die "没有上次安装未完成标记，拒绝续装。"
  [[ ! -e "$STATE_FILE" && ! -e "$CLIENT_FILE" && ! -e "$SITE_ROOT" ]] ||
    die "检测到已经生成的 OneKey 配置或站点；拒绝从早期阶段重复续装。"
  [[ -f "$result_file" && ! -L "$result_file" && -r "$result_file" ]] ||
    die "缺少官方 root 专用的 3x-ui 安装凭据文件，不能续装。"
  [[ "$(stat -c %u "$result_file")" == 0 ]] ||
    die "安装凭据文件不是 root 所有，拒绝加载。"
  [[ ! -e /etc/default/x-ui || "$(stat -c %u /etc/default/x-ui)" == 0 ]] ||
    die "检测到异常的 3x-ui 配置文件权限。"
  # Official installer writes a root-only shell-escaped file using printf %q.
  # shellcheck disable=SC1090
  . "$result_file"
  [[ "${XUI_DB_TYPE:-sqlite}" == sqlite ]] || die "仅支持 SQLite 3x-ui 部署续装。"
  [[ -n "${XUI_USERNAME:-}" && -n "${XUI_PASSWORD:-}" ]] ||
    die "安装凭据缺少用户或密码。"
  [[ "${XUI_PANEL_PORT:-}" =~ ^[1-9][0-9]{0,4}$ ]] ||
    die "安装凭据中的面板端口不合法。"
  (( XUI_PANEL_PORT <= 65535 )) || die "面板端口超出范围。"
  [[ -n "${XUI_WEB_BASE_PATH:-}" ]] || die "缺少原有面板路径。"
  PANEL_BASE="/${XUI_WEB_BASE_PATH#/}"
  PANEL_BASE="${PANEL_BASE%/}/"
  [[ "$PANEL_BASE" =~ ^/[A-Za-z0-9_-]{8,64}/$ ]] ||
    die "原有面板路径格式不符合 OneKey 预期，拒绝续装。"
  PANEL_USER="$XUI_USERNAME"
  PANEL_PASSWORD="$XUI_PASSWORD"
  PANEL_PORT="$XUI_PANEL_PORT"
  [[ -x /usr/local/x-ui/x-ui && -s /etc/x-ui/x-ui.db ]] ||
    die "已安装 3x-ui 程序或 SQLite 数据库缺失，拒绝续装。"
  systemctl is-active --quiet x-ui || die "x-ui 未运行，拒绝续装。"
  if ss -ltnH | awk '{print $4}' | grep -Eq ':2443$'; then
    die "Reality 内部端口 2443 已占用；请人工核查，不自动覆盖。"
  fi
  log "已确认可续装的 3x-ui 实例；将复用原有账号、端口及面板路径。"
}

ensure_reality_port_free_in_panel() {
  local result
  result=$(curl -fsS --max-time 10 -b "$COOKIE_FILE" \
    "$PANEL_LOCAL/panel/api/inbounds/list") ||
    die "无法检查面板已有入站；拒绝创建重复节点。"
  jq -e '.success == true and (.obj | type == "array")' <<< "$result" >/dev/null ||
    die "无法识别已有入站列表；拒绝重复创建节点。"
  if jq -e --argjson p "$XRAY_INTERNAL_PORT_DEFAULT" \
     '.obj[] | select((.port | tonumber) == $p)' <<< "$result" >/dev/null; then
    die "面板中已有 2443 端口入站；拒绝重复创建节点。"
  fi
}

resume_failed_install() {
  require_root
  load_os
  # No packages or existing 3x-ui installation are modified during preflight.
  prompt_values
  resolve_ssh_port
  load_existing_panel
  get_public_ipv4
  verify_dns "$SITE_DOMAIN"
  verify_dns "$PANEL_DOMAIN"
  log "继续未完成的一键部署，不重装 3x-ui..."
  complete_install 1
}

complete_install() {
  local resumed="$1"
  wait_panel
  panel_login
  if [[ "$resumed" == 1 ]]; then ensure_reality_port_free_in_panel; fi
  create_reality_inbound
  create_site
  configure_caddy
  configure_haproxy
  configure_firewall
  save_state
  install_helpers
  health_check
  rm -f -- "$INSTALL_MARKER"
  if ! /usr/local/sbin/onekey-recovery create; then
    printf '[!] 首次恢复快照创建失败；服务已完成部署，请检查磁盘空间和数据库后手动执行 onekey-recovery create。\n' >&2
  fi
  print_summary
}

main() {
  require_root
  if [[ "${1:-}" == "--cleanup-failed" && $# -eq 1 ]]; then
    cleanup_failed_install
    return
  fi
  if [[ "${1:-}" == "--resume-failed" && $# -eq 1 ]]; then
    resume_failed_install
    return
  fi
  if [[ "${1:-}" == "--dns-repair" && $# -eq 1 ]]; then
    REALITY_SNI="${REALITY_SNI:-$REALITY_SNI_DEFAULT}"
    dns_repair
    return
  fi
  local preflight_only=0
  if [[ "${1:-}" == "--preflight" && $# -eq 1 ]]; then
    preflight_only=1
  elif (( $# != 0 )); then
    die "不支持的安装参数。"
  fi
  load_os
  prompt_values
  resolve_ssh_port
  preflight_clean_host
  dns_stability_gate "$preflight_only"
  if ! target_tls_check; then
    die "目标站点 HTTPS 连接检查失败；请检查 DNS、TCP/TLS 及目标站点。尚未安装软件。"
  fi
  resource_advice
  get_public_ipv4
  log "检测到 VPS IPv4: $PUBLIC_IPV4"
  preflight_dns "$SITE_DOMAIN"
  preflight_dns "$PANEL_DOMAIN"
  if (( preflight_only == 1 )); then
    log "新 VPS 预检通过（DNS、SSH 端口及已有服务检查）；没有修改系统。"
    return
  fi
  mark_install_incomplete
  log "安装基础依赖..."
  install_base_packages
  # dnsutils is now available; repeat the direct DNS tests before upstream install.
  dns_stability_gate 0
  install_caddy
  # Reconfirm public DNS A records with dig once dnsutils is installed.
  verify_dns "$SITE_DOMAIN"
  verify_dns "$PANEL_DOMAIN"
  install_3xui
  complete_install 0
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
