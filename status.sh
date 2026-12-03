#!/usr/bin/env bash
set -Eeuo pipefail
STATE_FILE="/etc/3xui-onekey/config.env"
CLIENT_FILE="/etc/3xui-onekey/client-link.txt"
[[ ${EUID:-$(id -u)} -eq 0 ]] || { echo "请使用 root 执行。" >&2; exit 1; }
[[ -r "$STATE_FILE" ]] || { echo "未找到 $STATE_FILE，可能尚未完成部署。" >&2; exit 1; }
# shellcheck disable=SC1090
. "$STATE_FILE"

failed=0
# Existing default output is preserved; --health omits node credentials and panel path.
show_secrets=1
if [[ "${1:-}" == --health && $# == 1 ]]; then show_secrets=0
elif (( $# != 0 )); then echo "用法：onekey-status [--health]" >&2; exit 2; fi
check_service() {
  local s="$1"
  if systemctl is-active --quiet "$s"; then
    printf '  %-10s %s\n' "$s" 'RUNNING'
  else
    printf '  %-10s %s\n' "$s" 'DOWN'
    failed=1
  fi
}

printf '\n3x-ui Reality OneKey 状态\n'
printf '%s\n' '----------------------------------------'
check_service x-ui
check_service caddy
check_service haproxy
printf '%s\n' '----------------------------------------'
printf '网站:   https://%s/\n' "$SITE_DOMAIN"
if (( show_secrets )); then
  printf '面板:   https://%s%s\n' "$PANEL_DOMAIN" "$PANEL_BASE"
else
  printf '面板域名: %s\n' "$PANEL_DOMAIN"
fi
printf '公网IP: %s\n' "$PUBLIC_IPV4"
printf 'Reality SNI: %s\n' "$REALITY_SNI"
printf '%s\n' '----------------------------------------'

site=FAIL
panel=FAIL
if curl --noproxy '*' -fsS --max-time 8 --resolve "${SITE_DOMAIN}:443:127.0.0.1" "https://${SITE_DOMAIN}/" >/dev/null; then site=OK; fi
if curl --noproxy '*' -fsS --max-time 8 --resolve "${PANEL_DOMAIN}:443:127.0.0.1" "https://${PANEL_DOMAIN}${PANEL_BASE}" >/dev/null; then panel=OK; fi
printf 'HTTPS 网站: %s\n' "$site"
printf 'HTTPS 面板: %s\n' "$panel"
if [[ "$site" != OK || "$panel" != OK ]]; then failed=1; fi

printf '\n===== 运行环境及连接诊断（只读） =====\n'
free -h || true
if command -v resolvectl >/dev/null; then resolvectl dns || true; fi
dns_ok=0
dns_total=0
for round in 1 2 3; do
  for host in "$REALITY_SNI" api.github.com raw.githubusercontent.com; do
    (( dns_total += 1 ))
    if result=$(timeout 5 getent ahostsv4 "$host" 2>/dev/null) && [[ -n "$result" ]]; then
      (( dns_ok += 1 ))
    else
      printf '[!] DNS round %s: %s failed\n' "$round" "$host"
    fi
  done
done
printf 'DNS 系统解析: %s/%s（可能命中缓存）\n' "$dns_ok" "$dns_total"
if (( dns_ok != dns_total )); then failed=1; fi
if curl --noproxy '*' -4 -s --connect-timeout 5 --max-time 12 -o /dev/null "https://${REALITY_SNI}/"; then
  printf '目标 HTTPS 连通性: OK（不代表 REALITY 认证成功）\n'
else
  printf '目标 HTTPS 连通性: FAIL\n'
  failed=1
fi
if command -v ss >/dev/null; then
  for p in 443 "$XRAY_INTERNAL_PORT" "$CADDY_TLS_PORT"; do
    if ss -ltnH "sport = :$p" | awk 'END {exit(NR==0)}'; then
      printf '端口 %s: LISTEN\n' "$p"
    else
      printf '端口 %s: DOWN\n' "$p"
      failed=1
    fi
  done
fi
if [[ -x /usr/local/x-ui/bin/xray-linux-amd64 ]]; then
  /usr/local/x-ui/bin/xray-linux-amd64 version | sed -n '1p'
fi
if journalctl -k --since "24 hours ago" --no-pager -q >/dev/null 2>&1; then
  printf '24h OOM 匹配日志行数: '
  journalctl -k --since "24 hours ago" --no-pager -q |
    awk 'tolower($0) ~ /oom-kill|out of memory|killed process/ {n++} END {print n+0}'
fi
if journalctl -u haproxy --since "1 hour ago" --no-pager -q >/dev/null 2>&1; then
  journalctl -u haproxy --since "1 hour ago" --no-pager -q |
    awk '{for(i=1;i<=NF;i++) if($i=="xray_reality/xray" && $(i+3) ~ /^(--|[a-zA-Z][a-zA-Z])$/) {
      total++; state[$(i+3)]++; if($(i+3)=="SD" && $(i+2)==0) zero++; break
    }} END {printf "1h REALITY 结束记录: %d; SD: %d; SD零字节: %d; CD: %d; cD: %d; sD: %d\n",total,state["SD"],zero,state["CD"],state["cD"],state["sD"]}'
fi
printf '日志统计包含公网其他来源连接，不等于用户访问失败率。\n'

if (( show_secrets )) && [[ -r "$CLIENT_FILE" ]]; then
  printf '\n客户端链接（root only）:\n'
  cat "$CLIENT_FILE"
fi

if (( failed != 0 )); then
  printf '\n[!] 检查发现异常，请确认服务状态、DNS 与 HTTPS 证书。\n' >&2
  exit 1
fi
