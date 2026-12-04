#!/usr/bin/env bash
set -euo pipefail
readonly SCRIPT_VERSION="1.12.0"

# Cloudflare 橙云 HTTPS 回源端口（本脚本 VLESS+WS / VLESS+XHTTP 固定 SSL=Full，源站必须 TLS）
# https://developers.cloudflare.com/fundamentals/reference/network-ports/
readonly CF_HTTPS_ORIGIN_PORTS=(8443 2053 2083 2087 2096 443)
# 保留 HTTP 列表仅用于诊断提示（不再作为安装选项）
readonly CF_HTTP_ORIGIN_PORTS=(80 8080 8880 2052 2082 2086 2095)

readonly SANDBOX_ROOT="/etc/vps_proxy_mgr"
readonly BIN_DIR="/usr/local/bin"
readonly XRAY_BIN="${BIN_DIR}/vps_xray"
readonly HY2_BIN="${BIN_DIR}/vps_hysteria"
readonly XRAY_DIR="${SANDBOX_ROOT}/xray"
readonly HY2_DIR="${SANDBOX_ROOT}/hysteria2"
readonly OPT_DIR="${SANDBOX_ROOT}/optimize"
readonly LOG_DIR="${SANDBOX_ROOT}/logs"
readonly CACHE_DIR="${SANDBOX_ROOT}/cache"
readonly SHARE_DIR="${SANDBOX_ROOT}/share"
readonly STATE_FILE="${SANDBOX_ROOT}/state.env"
readonly WARP_DIR="${SANDBOX_ROOT}/warp"
readonly SHARE_LINKS="${SHARE_DIR}/client-links.txt"

# 缓存与测速参数
readonly IP_CACHE_TTL=600
readonly APT_CACHE_TTL=1800
readonly VER_CACHE_TTL=3600
readonly SNI_CACHE_TTL=43200
readonly SNI_PROBE_TIMEOUT=3
readonly SNI_PROBE_PARALLEL=8
readonly SNI_PROBE_ROUNDS=2
readonly DL_CONNECT_TIMEOUT=15
readonly DL_MAX_TIME=600

readonly XRAY_SVC="xray-custom.service"
readonly HY2_SVC="hy2-custom.service"
readonly SYSCTL_FILE="/etc/sysctl.d/99-vps-proxy-mgr.conf"

readonly XRAY_GITHUB_API="https://api.github.com/repos/XTLS/Xray-core/releases/latest"
readonly HY2_GITHUB_API="https://api.github.com/repos/apernet/hysteria/releases/latest"
readonly XRAY_FALLBACK_TAGS=("v25.12.8" "v25.9.11" "v25.6.8" "v25.3.6" "v1.8.24")
readonly HY2_FALLBACK_TAGS=("app/v2.6.1" "app/v2.5.0")

# 高稳定 SNI 池：已移除 Cloudflare 域名，避免成为开放 CF 中转入口
readonly SNI_POOL=(
  "www.apple.com"
  "gateway.icloud.com"
  "dl.google.com"
  "www.gstatic.com"
  "www.fastly.com"
  "www.mozilla.org"
  "addons.mozilla.org"
  "www.ubuntu.com"
)

readonly SNI_STABLE_FALLBACKS=(
  "www.apple.com"
  "dl.google.com"
  "www.mozilla.org"
  "www.ubuntu.com"
)

readonly FINGERPRINT_POOL=("chrome" "safari" "firefox" "edge")

readonly TG_CIDRS=(
  "91.108.4.0/22"
  "91.108.8.0/22"
  "91.108.12.0/22"
  "91.108.16.0/22"
  "91.108.20.0/22"
  "91.108.56.0/22"
  "149.154.160.0/20"
  "149.154.164.0/22"
  "149.154.168.0/22"
  "149.154.172.0/22"
  "2001:67c:4e8::/48"
  "2001:b28:f23c::/48"
  "2001:b28:f23d::/48"
  "2001:b28:f23f::/48"
)

# 颜色 / 样式
readonly C_RESET='\033[0m'
readonly C_RED='\033[0;31m'
readonly C_GREEN='\033[0;32m'
readonly C_YELLOW='\033[0;33m'
readonly C_BLUE='\033[0;34m'
readonly C_MAGENTA='\033[0;35m'
readonly C_CYAN='\033[0;36m'
readonly C_WHITE='\033[1;37m'
readonly C_BOLD='\033[1m'
readonly C_DIM='\033[2m'

readonly PORT_HIGH_MIN=20000
readonly PORT_HIGH_MAX=60000

#-------------------------------------------------------------------------------
#  日志与 UI
#-------------------------------------------------------------------------------
log_info()  { echo -e "  ${C_CYAN}●${C_RESET} $*" >&2; }
log_ok()    { echo -e "  ${C_GREEN}✔${C_RESET} $*" >&2; }
log_warn()  { echo -e "  ${C_YELLOW}!${C_RESET} $*" >&2; }
log_err()   { echo -e "  ${C_RED}✘${C_RESET} $*" >&2; }
log_step()  { echo -e "\n  ${C_MAGENTA}▸${C_RESET} ${C_BOLD}$*${C_RESET}" >&2; }
log_tip()   { echo -e "  ${C_DIM}· $*${C_RESET}" >&2; }

die() {
  log_err "$*"
  exit 1
}

hr() {
  echo -e "  ${C_DIM}────────────────────────────────────────${C_RESET}"
}

ui_section() {
  echo
  echo -e "  ${C_CYAN}◆${C_RESET} ${C_BOLD}$1${C_RESET}"
  hr
}

badge_run()  { echo -e "${C_GREEN}● 运行中${C_RESET}"; }
badge_stop() { echo -e "${C_YELLOW}○ 已停止${C_RESET}"; }
badge_off()  { echo -e "${C_DIM}· 未安装${C_RESET}"; }

pause_return() {
  echo
  _tty_read "$(echo -e "  ${C_DIM}按 Enter 返回主菜单…${C_RESET}")" >/dev/null || true
}

preflight() {
  command -v curl &>/dev/null || log_warn "缺少 curl"
  command -v systemctl &>/dev/null || { log_err "需要 systemd"; return 1; }
  local free_kb
  free_kb=$(df -Pk /usr/local 2>/dev/null | awk 'NR==2{print $4}' || echo 999999)
  if [[ "$free_kb" =~ ^[0-9]+$ ]] && (( free_kb < 102400 )); then
    log_warn "磁盘空间偏低（/usr/local 可用 <100MB）"
  fi
  ( get_public_ipv4 &>/dev/null || true ) &
  ( get_public_ipv6 &>/dev/null || true ) &
  return 0
}

emit_line() {
  printf "  ${C_DIM}%-10s${C_RESET} %b\n" "$1" "$2"
}

emit_link_block() {
  local title="$1" link="$2"
  share_append_link "$title" "$link"
  echo -e "  ${C_CYAN}▸ ${title}${C_RESET}"
  echo -e "  ${C_WHITE}${link}${C_RESET}"
  echo
  print_qr "$link" "$title"
  echo
}

share_write_header() {
  mkdir -p "$SHARE_DIR"
  {
    echo "# VPS Proxy Manager v${SCRIPT_VERSION} · $(date '+%F %T %z')"
    echo "# 完整导入链接 · chmod 600 · 卸载协议时会清理"
    echo "# sudo cat ${SHARE_LINKS}"
    echo
  } > "$SHARE_LINKS"
  chmod 600 "$SHARE_LINKS"
}

share_append_link() {
  local title="$1" link="$2"
  mkdir -p "$SHARE_DIR"
  [[ -f "$SHARE_LINKS" ]] || share_write_header
  {
    echo "## ${title}"
    echo "${link}"
    echo
  } >> "$SHARE_LINKS"
  chmod 600 "$SHARE_LINKS"
}

share_flush_notice() {
  if [[ -f "$SHARE_LINKS" ]]; then
    chmod 600 "$SHARE_LINKS"
    log_ok "已同步节点文件: ${SHARE_LINKS}"
  fi
}

refresh_share_file() {
  if ! any_protocol_installed; then
    rm -rf "$SHARE_DIR"
    return 0
  fi
  share_write_header
  if is_reality_installed; then
    share_append_link "REALITY" "$(build_vless_link "$(get_public_ip)")"
  fi
  if is_rxh_installed; then
    share_append_link "XHTTP-REALITY" "$(build_reality_xhttp_link "$(get_public_ip)")"
  fi
  if is_ws_installed; then
    local host ip4
    host=$(state_get "XRAY_WS_HOST")
    ip4=$(get_public_ipv4 2>/dev/null || true)
    share_append_link "VLESS-WS-CF" "$(build_ws_link "$host")"
    share_append_link "VLESS-WS-direct" "$(build_ws_link "${ip4:-$host}" "direct")"
  fi
  if is_xhttp_installed; then
    local xhost xip4
    xhost=$(state_get "XRAY_XHTTP_HOST")
    xip4=$(get_public_ipv4 2>/dev/null || true)
    share_append_link "VLESS-XHTTP-CF" "$(build_xhttp_link "$xhost")"
    share_append_link "VLESS-XHTTP-direct" "$(build_xhttp_link "${xip4:-$xhost}" "direct")"
  fi
  if is_hy2_installed; then
    local hy2_l
    hy2_l=$(build_hy2_link "$(get_public_ip)")
    share_append_link "Hysteria2" "${hy2_l%%#*}"
  fi
  chmod 600 "$SHARE_LINKS" 2>/dev/null || true
}

purge_all_script_artifacts() {
  log_step "清理脚本产生的全部文件"
  remove_hy2_port_hop 2>/dev/null || true
  fw_remove_all_recorded 2>/dev/null || true
  if svc_exists "$XRAY_SVC"; then
    systemctl stop "$XRAY_SVC" 2>/dev/null || true
    systemctl disable "$XRAY_SVC" 2>/dev/null || true
    rm -f "/etc/systemd/system/${XRAY_SVC}"
  fi
  if svc_exists "$HY2_SVC"; then
    systemctl stop "$HY2_SVC" 2>/dev/null || true
    systemctl disable "$HY2_SVC" 2>/dev/null || true
    rm -f "/etc/systemd/system/${HY2_SVC}"
  fi
  systemctl daemon-reload 2>/dev/null || true
  rm -f "$XRAY_BIN" "$HY2_BIN"
  if [[ -f "$SYSCTL_FILE" ]]; then
    rm -f "$SYSCTL_FILE"
    sysctl --system >/dev/null 2>&1 || true
  fi
  rm -f /etc/apt/sources.list.d/vps-cloudflare-warp.list 2>/dev/null || true
  rm -rf "$SANDBOX_ROOT"
  log_ok "已清理 ${SANDBOX_ROOT}、二进制、systemd、sysctl、防火墙规则"
}

_tty_read() {
  local prompt="$1" reply=""
  if [[ -r /dev/tty ]]; then
    read -r -p "$prompt" reply < /dev/tty || true
  else
    read -r -p "$prompt" reply || true
  fi
  printf '%s' "$reply"
}

ask() {
  local prompt="$1"
  local default="${2:-}"
  local reply
  if [[ -n "$default" ]]; then
    reply=$(_tty_read "$(echo -e "  ${C_YELLOW}?${C_RESET} ${prompt} ${C_DIM}[${default}]${C_RESET}: ")")
    echo "${reply:-$default}"
  else
    reply=$(_tty_read "$(echo -e "  ${C_YELLOW}?${C_RESET} ${prompt}: ")")
    echo "${reply:-}"
  fi
}

confirm() {
  local prompt="$1"
  local reply
  reply=$(_tty_read "$(echo -e "  ${C_YELLOW}?${C_RESET} ${prompt} ${C_DIM}[y/N]${C_RESET}: ")")
  [[ "${reply,,}" == "y" || "${reply,,}" == "yes" ]]
}

random_high_port() {
  local proto="${1:-tcp}" tries=0 port span r
  span=$((PORT_HIGH_MAX - PORT_HIGH_MIN + 1))
  while (( tries < 80 )); do
    r=$(( (RANDOM << 15) ^ RANDOM ))
    port=$(( PORT_HIGH_MIN + (r % span + span) % span ))
    if ! port_in_use "$port" "$proto"; then
      echo "$port"
      return 0
    fi
    tries=$((tries + 1))
  done
  for port in $(seq "$PORT_HIGH_MIN" 97 "$PORT_HIGH_MAX"); do
    if ! port_in_use "$port" "$proto"; then
      echo "$port"
      return 0
    fi
  done
  die "无法找到空闲高位端口"
}

random_ws_path() {
  local a b c
  a=$(openssl rand -hex 6 2>/dev/null || printf '%x' $((RANDOM * RANDOM)))
  b=$(openssl rand -hex 4 2>/dev/null || printf '%x' $RANDOM)
  c=$(openssl rand -hex 3 2>/dev/null || printf '%x' $RANDOM)
  case $((RANDOM % 6)) in
    0) echo "/ray/${a}" ;;
    1) echo "/ws/${a}${b}" ;;
    2) echo "/vless/${a}" ;;
    3) echo "/tunnel/${a}/${b}" ;;
    4) echo "/stream/${b}${c}" ;;
    *) echo "/${a}/${b}${c}" ;;
  esac
}

random_xhttp_path() {
  local a b
  a=$(openssl rand -hex 6 2>/dev/null || printf '%x' $((RANDOM * RANDOM)))
  b=$(openssl rand -hex 4 2>/dev/null || printf '%x' $RANDOM)
  case $((RANDOM % 5)) in
    0) echo "/xhttp/${a}" ;;
    1) echo "/api/v2/${a}${b}" ;;
    2) echo "/data/${a}/${b}" ;;
    3) echo "/edge/${a}" ;;
    *) echo "/${a}/${b}" ;;
  esac
}

random_spider_x() {
  local s
  s=$(openssl rand -hex 4 2>/dev/null || printf '%x' $RANDOM)
  case $((RANDOM % 4)) in
    0) echo "/" ;;
    1) echo "/${s}" ;;
    2) echo "/assets/${s}" ;;
    *) echo "/v/${s}" ;;
  esac
}

random_fingerprint() {
  echo "${FINGERPRINT_POOL[$((RANDOM % ${#FINGERPRINT_POOL[@]}))]}"
}

pick_port() {
  local proto="$1" label="${2:-端口}"
  local suggested port
  suggested=$(random_high_port "$proto")
  echo -e "  ${C_DIM}${label} · ${proto^^} · 随机高位 ${suggested}${C_RESET}" >&2
  while true; do
    port=$(ask "端口（回车采用 ${suggested}）" "$suggested")
    if ! [[ "$port" =~ ^[0-9]+$ ]] || (( port < 1 || port > 65535 )); then
      log_warn "请输入 1–65535" >&2
      continue
    fi
    if port_in_use "$port" "$proto"; then
      log_warn "端口 ${port}/${proto} 已被占用" >&2
      port_who "$port" "$proto" | sed 's/^/    /' >&2 || true
      if ! confirm "仍要使用？"; then
        suggested=$(random_high_port "$proto")
        echo -e "  ${C_DIM}重新生成: ${suggested}${C_RESET}" >&2
        continue
      fi
    fi
    printf '%s\n' "$port"
    return 0
  done
}

pick_ws_path() {
  local suggested path
  suggested=$(random_ws_path)
  echo -e "  ${C_DIM}WebSocket 路径 · 随机 ${suggested}${C_RESET}" >&2
  path=$(ask "路径（回车采用随机）" "$suggested")
  [[ "$path" == /* ]] || path="/${path}"
  path=$(echo "$path" | tr -d '[:space:]')
  printf '%s\n' "$path"
}

pick_xhttp_path() {
  local suggested path
  suggested=$(random_xhttp_path)
  echo -e "  ${C_DIM}XHTTP 路径 · 随机 ${suggested}${C_RESET}" >&2
  path=$(ask "路径（回车采用随机）" "$suggested")
  [[ "$path" == /* ]] || path="/${path}"
  path=$(echo "$path" | tr -d '[:space:]')
  printf '%s\n' "$path"
}

pick_xhttp_mode() {
  local choice
  echo -e "  ${C_DIM}XHTTP 模式: auto(自动) | packet-up(分包上行，抗分析) | stream-up(流式上行)${C_RESET}" >&2
  choice=$(ask "XHTTP 模式" "auto")
  case "${choice,,}" in
    auto|packet-up|stream-up)
      printf '%s\n' "${choice,,}"
      ;;
    *)
      log_warn "无效模式，使用 auto" >&2
      printf 'auto\n'
      ;;
  esac
}

_first_free_port() {
  local p
  for p in "$@"; do
    if ! port_in_use "$p" "tcp"; then
      echo "$p"
      return 0
    fi
  done
  return 1
}

_is_cf_https_port() {
  local p="$1" x
  for x in "${CF_HTTPS_ORIGIN_PORTS[@]}"; do [[ "$p" == "$x" ]] && return 0; done
  return 1
}

pick_cf_origin_port() {
  local label="${1:-源站}"
  local suggested p
  suggested=$(_first_free_port "${CF_HTTPS_ORIGIN_PORTS[@]}") || suggested="8443"
  log_tip "CF SSL=Full · ${label}端口 ${CF_HTTPS_ORIGIN_PORTS[*]}"
  while true; do
    p=$(ask "${label}端口" "$suggested")
    if ! [[ "$p" =~ ^[0-9]+$ ]] || (( p < 1 || p > 65535 )); then
      log_warn "请输入有效端口" >&2
      continue
    fi
    if ! _is_cf_https_port "$p"; then
      log_warn "${p} 不在 CF HTTPS 列表: ${CF_HTTPS_ORIGIN_PORTS[*]}" >&2
      if ! confirm "仍使用？（橙云 Full 通常失败）"; then continue; fi
    fi
    if port_in_use "$p" "tcp"; then
      log_warn "端口 ${p} 已被占用" >&2
      port_who "$p" "tcp" | sed 's/^/    /' >&2 || true
      if ! confirm "仍要使用？"; then
        suggested=$(_first_free_port "${CF_HTTPS_ORIGIN_PORTS[@]}") || suggested="8443"
        continue
      fi
    fi
    printf '%s\n' "$p"
    return 0
  done
}

prompt_cf_domain() {
  local state_key="$1" label="${2:-域名 Host/SNI}"
  local ip4 ip6 last_host def_host host
  ip4=$(get_public_ipv4 2>/dev/null || true)
  ip6=$(get_public_ipv6 2>/dev/null || true)
  last_host=$(state_get "$state_key")
  def_host=""
  if [[ -n "$last_host" ]] && ! is_ipv4 "$last_host" && ! is_ipv6 "$last_host"; then
    def_host="$last_host"
  fi
  [[ -n "$ip4" ]] && log_tip "CF DNS A → ${ip4}" >&2
  [[ -n "$ip6" ]] && log_tip "CF DNS AAAA → ${ip6}" >&2
  if [[ -n "$def_host" ]]; then
    host=$(ask "${label}（勿填 IP）" "$def_host")
  else
    host=$(ask "${label}（如 yx.example.com）" "")
  fi
  host=$(echo "$host" | tr -d '[:space:]')
  while [[ -z "$host" ]] || is_ipv4 "$host" || is_ipv6 "$host"; do
    log_warn "请填写 Cloudflare 橙云域名（不是 IP）" >&2
    host=$(ask "${label}" "")
    host=$(echo "$host" | tr -d '[:space:]')
  done
  printf '%s\n' "$host"
}

gen_ws_origin_cert() {
  local cn="${1:-localhost}"
  mkdir -p "$XRAY_DIR"
  openssl req -x509 -nodes -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 \
    -days 3650 \
    -keyout "${XRAY_DIR}/ws-origin.key" \
    -out "${XRAY_DIR}/ws-origin.crt" \
    -subj "/CN=${cn}" \
    >/dev/null 2>&1
  chmod 600 "${XRAY_DIR}/ws-origin.key" "${XRAY_DIR}/ws-origin.crt"
  log_ok "源站 TLS 自签证书已生成（CN=${cn} · 配合 CF Full）"
}

rand_hex() {
  local len="${1:-16}"
  openssl rand -hex "$((len / 2))" 2>/dev/null || head -c "$((len / 2))" /dev/urandom | od -An -tx1 | tr -d ' \n'
}

rand_password() {
  local len="${1:-24}"
  openssl rand -base64 48 2>/dev/null | tr -dc 'A-Za-z0-9' | head -c "$len"
}

is_ipv4() {
  [[ "${1:-}" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]
}

is_ipv6() {
  local ip="${1:-}"
  [[ -n "$ip" && "$ip" == *:* ]] || return 1
  [[ "$ip" == fe80:* || "$ip" == Fe80:* || "$ip" == FE80:* ]] && return 1
  [[ "$ip" == ff* || "$ip" == FF* ]] && return 1
  [[ "$ip" == "::" || "$ip" == "::1" ]] && return 1
  return 0
}

cache_get() {
  local key="$1" ttl="${2:-600}" f now ts val
  f="${CACHE_DIR}/${key}"
  [[ -f "$f" ]] || return 1
  now=$(date +%s)
  ts=$(head -1 "$f" 2>/dev/null || echo 0)
  val=$(tail -n +2 "$f" 2>/dev/null | head -1 || true)
  [[ -n "$val" ]] || return 1
  if (( now - ts < ttl )); then
    echo "$val"
    return 0
  fi
  return 1
}

cache_set() {
  local key="$1" val="$2"
  mkdir -p "$CACHE_DIR"
  printf '%s\n%s\n' "$(date +%s)" "$val" > "${CACHE_DIR}/${key}"
  chmod 600 "${CACHE_DIR}/${key}" 2>/dev/null || true
}

mem_tier() {
  local kb mb
  kb=$(awk '/MemTotal/ {print $2}' /proc/meminfo 2>/dev/null || echo 0)
  mb=$((kb / 1024))
  if (( mb < 1024 )); then
    echo "small"
  elif (( mb < 4096 )); then
    echo "medium"
  else
    echo "large"
  fi
}

detect_nic_mbps() {
  local iface speed
  iface=$(ip -4 route show default 2>/dev/null | awk '{print $5; exit}')
  [[ -z "$iface" ]] && iface=$(ip -6 route show default 2>/dev/null | awk '{print $5; exit}')
  if [[ -n "$iface" && -r "/sys/class/net/${iface}/speed" ]]; then
    speed=$(cat "/sys/class/net/${iface}/speed" 2>/dev/null || echo -1)
    if [[ "$speed" =~ ^[0-9]+$ ]] && (( speed > 0 )); then
      echo "$speed"
      return 0
    fi
  fi
  echo "1000"
}

get_public_ipv4() {
  local ip cached url
  cached=$(cache_get "public_ipv4" "$IP_CACHE_TTL" 2>/dev/null || true)
  if is_ipv4 "$cached"; then
    echo "$cached"
    return 0
  fi
  for url in \
    "https://api.ipify.org" \
    "https://ipv4.icanhazip.com" \
    "https://ifconfig.me/ip"; do
    ip=$(curl -4 -fsSL --connect-timeout 3 --max-time 5 "$url" 2>/dev/null | tr -d '[:space:]' || true)
    if is_ipv4 "$ip"; then
      cache_set "public_ipv4" "$ip"
      echo "$ip"
      return 0
    fi
  done
  ip=$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src"){print $(i+1); exit}}' || true)
  if is_ipv4 "$ip"; then
    cache_set "public_ipv4" "$ip"
    echo "$ip"
    return 0
  fi
  return 1
}

get_public_ipv6() {
  local ip cached a url
  cached=$(cache_get "public_ipv6" "$IP_CACHE_TTL" 2>/dev/null || true)
  if is_ipv6 "$cached"; then
    echo "$cached"
    return 0
  fi
  for url in \
    "https://api6.ipify.org" \
    "https://ipv6.icanhazip.com" \
    "https://ifconfig.co/ip" \
    "https://v6.ident.me"; do
    ip=$(curl -6 -fsSL --connect-timeout 3 --max-time 5 "$url" 2>/dev/null | tr -d '[:space:]' || true)
    if is_ipv6 "$ip"; then
      cache_set "public_ipv6" "$ip"
      echo "$ip"
      return 0
    fi
  done
  while read -r a; do
    a="${a%%/*}"
    if is_ipv6 "$a"; then
      cache_set "public_ipv6" "$a"
      echo "$a"
      return 0
    fi
  done < <(ip -6 -o addr show scope global 2>/dev/null | awk '{print $4}' || true)
  ip=$(ip -6 route get 2001:4860:4860::8888 2>/dev/null \
    | awk '{for(i=1;i<=NF;i++) if($i=="src"){print $(i+1); exit}}' || true)
  if is_ipv6 "$ip"; then
    cache_set "public_ipv6" "$ip"
    echo "$ip"
    return 0
  fi
  return 1
}

get_public_ip() {
  local ip6 ip4
  ip6=$(get_public_ipv6 2>/dev/null || true)
  is_ipv6 "$ip6" && { echo "$ip6"; return 0; }
  ip4=$(get_public_ipv4 2>/dev/null || true)
  is_ipv4 "$ip4" && { echo "$ip4"; return 0; }
  echo "127.0.0.1"
}

format_host_for_uri() {
  local ip="${1:-}"
  if is_ipv6 "$ip"; then
    [[ "$ip" == \[*\] ]] && echo "$ip" || echo "[${ip}]"
  else
    echo "$ip"
  fi
}

print_address_summary() {
  local primary ip4 ip6
  primary=$(get_public_ip)
  ip6=$(get_public_ipv6 2>/dev/null || true)
  ip4=$(get_public_ipv4 2>/dev/null || true)
  if is_ipv6 "$primary"; then
    emit_line "地址(优先)" "${C_GREEN}${primary}${C_RESET} ${C_DIM}[IPv6]${C_RESET}"
    [[ -n "$ip4" ]] && emit_line "地址(备用)" "${ip4} ${C_DIM}[IPv4]${C_RESET}"
  else
    emit_line "地址(优先)" "${C_GREEN}${primary}${C_RESET} ${C_DIM}[IPv4]${C_RESET}"
    is_ipv6 "$ip6" && emit_line "地址(IPv6)" "$ip6" || log_tip "未检测到公网 IPv6，已使用 IPv4"
  fi
}

detect_arch() {
  local m
  m=$(uname -m)
  case "$m" in
    x86_64|amd64)  echo "amd64" ;;
    aarch64|arm64) echo "arm64" ;;
    *) die "不支持的 CPU 架构: $m（仅支持 x86_64 / arm64）" ;;
  esac
}

#-------------------------------------------------------------------------------
#  系统环境检测
#-------------------------------------------------------------------------------
check_root() {
  if [[ "${EUID}" -ne 0 ]]; then
    die "请使用 root 运行，一行安装：
  sudo bash <(curl -fsSL https://raw.githubusercontent.com/wsx112233/debian11-Reality/main/proxy_manager.sh)"
  fi
}

check_debian() {
  [[ -f /etc/os-release ]] || die "无法识别操作系统（缺少 /etc/os-release）"
  # shellcheck source=/dev/null
  . /etc/os-release
  if [[ "${ID:-}" != "debian" ]]; then
    log_err "本脚本仅支持 Debian 系统，当前系统: ${PRETTY_NAME:-unknown}"
    exit 1
  fi
  local ver="${VERSION_ID%%.*}"
  case "$ver" in
    11|12|13)
      log_ok "检测到 Debian ${VERSION_ID} (${VERSION_CODENAME:-}) · arch=$(detect_arch)"
      ;;
    *)
      log_warn "当前 Debian 版本 ${VERSION_ID} 未在测试矩阵中，将尝试继续（官方支持 11/12/13）"
      confirm "是否继续？" || exit 0
      ;;
  esac
}

ensure_sandbox() {
  mkdir -p "$SANDBOX_ROOT" "$XRAY_DIR" "$HY2_DIR" "$OPT_DIR" "$LOG_DIR" "$CACHE_DIR" "$SHARE_DIR"
  chmod 700 "$SANDBOX_ROOT"
  touch "$STATE_FILE"
  chmod 600 "$STATE_FILE"
}

any_protocol_installed() {
  [[ "$(state_get XRAY_INSTALLED)" == "1" ]] \
    || [[ "$(state_get XRAY_RXH_INSTALLED)" == "1" ]] \
    || [[ "$(state_get XRAY_WS_INSTALLED)" == "1" ]] \
    || [[ "$(state_get XRAY_XHTTP_INSTALLED)" == "1" ]] \
    || [[ "$(state_get HY2_INSTALLED)" == "1" ]] \
    || svc_exists "$XRAY_SVC" \
    || svc_exists "$HY2_SVC"
}

state_set() {
  local key="$1" val="$2"
  ensure_sandbox
  local tmp
  tmp=$(mktemp)
  grep -v "^${key}=" "$STATE_FILE" > "$tmp" 2>/dev/null || true
  printf '%s=%s\n' "$key" "$val" >> "$tmp"
  mv "$tmp" "$STATE_FILE"
  chmod 600 "$STATE_FILE"
}

state_get() {
  local key="$1"
  if [[ -f "$STATE_FILE" ]]; then
    grep -E "^${key}=" "$STATE_FILE" 2>/dev/null | head -1 | cut -d= -f2- || true
  fi
}

#-------------------------------------------------------------------------------
#  依赖管理
#-------------------------------------------------------------------------------
NEED_PKGS=()

pkg_missing() {
  ! command -v "$1" &>/dev/null
}

collect_deps() {
  NEED_PKGS=()
  local map=(
    "curl:curl"
    "wget:wget"
    "jq:jq"
    "openssl:openssl"
    "tar:tar"
    "unzip:unzip"
    "qrencode:qrencode"
    "iptables:iptables"
    "ss:iproute2"
    "systemctl:systemd"
    "gpg:gnupg"
  )
  [[ -f /etc/ssl/certs/ca-certificates.crt ]] || NEED_PKGS+=("ca-certificates")
  local item bin pkg
  for item in "${map[@]}"; do
    bin="${item%%:*}"
    pkg="${item##*:}"
    pkg_missing "$bin" && NEED_PKGS+=("$pkg")
  done
  if [[ ${#NEED_PKGS[@]} -gt 0 ]]; then
    mapfile -t NEED_PKGS < <(printf '%s\n' "${NEED_PKGS[@]}" | awk 'NF && !seen[$0]++')
  fi
}

apt_update_throttled() {
  local last
  last=$(cache_get "apt_update_ts" "$APT_CACHE_TTL" 2>/dev/null || true)
  if [[ -n "$last" ]]; then
    log_info "跳过 apt update（${APT_CACHE_TTL}s 内已更新）"
    return 0
  fi
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -qq
  cache_set "apt_update_ts" "1"
}

install_deps() {
  collect_deps
  if [[ ${#NEED_PKGS[@]} -eq 0 ]]; then
    log_ok "标准依赖已齐全"
    return 0
  fi
  log_step "安装缺失依赖: ${NEED_PKGS[*]}"
  export DEBIAN_FRONTEND=noninteractive
  apt_update_throttled
  apt-get install -y -qq "${NEED_PKGS[@]}"
  log_ok "依赖安装完成"
}

#-------------------------------------------------------------------------------
#  服务状态与端口检测
#-------------------------------------------------------------------------------
svc_active() { systemctl is-active --quiet "$1" 2>/dev/null; }
svc_exists() { systemctl cat "$1" &>/dev/null; }

is_reality_installed() { [[ "$(state_get XRAY_INSTALLED)" == "1" ]]; }
is_rxh_installed()     { [[ "$(state_get XRAY_RXH_INSTALLED)" == "1" ]]; }
is_ws_installed()      { [[ "$(state_get XRAY_WS_INSTALLED)" == "1" ]]; }
is_xhttp_installed()  { [[ "$(state_get XRAY_XHTTP_INSTALLED)" == "1" ]]; }
is_hy2_installed()     { [[ "$(state_get HY2_INSTALLED)" == "1" ]]; }

_any_xray_inbound_installed() {
  is_reality_installed || is_rxh_installed || is_ws_installed || is_xhttp_installed
}

status_label() {
  local name="$1"
  case "$name" in
    xray)
      if is_reality_installed && [[ -x "$XRAY_BIN" ]] && svc_exists "$XRAY_SVC"; then
        svc_active "$XRAY_SVC" && badge_run || badge_stop
      else
        badge_off
      fi
      ;;
    rxh)
      if is_rxh_installed && [[ -x "$XRAY_BIN" ]] && svc_exists "$XRAY_SVC"; then
        svc_active "$XRAY_SVC" && badge_run || badge_stop
      else
        badge_off
      fi
      ;;
    ws)
      if is_ws_installed && [[ -x "$XRAY_BIN" ]] && svc_exists "$XRAY_SVC"; then
        svc_active "$XRAY_SVC" && badge_run || badge_stop
      else
        badge_off
      fi
      ;;
    xhttp)
      if is_xhttp_installed && [[ -x "$XRAY_BIN" ]] && svc_exists "$XRAY_SVC"; then
        svc_active "$XRAY_SVC" && badge_run || badge_stop
      else
        badge_off
      fi
      ;;
    hy2)
      if is_hy2_installed && [[ -x "$HY2_BIN" ]] && svc_exists "$HY2_SVC"; then
        svc_active "$HY2_SVC" && badge_run || badge_stop
      else
        badge_off
      fi
      ;;
  esac
}

status_extra() {
  local name="$1"
  case "$name" in
    xray)  is_reality_installed && printf " ${C_DIM}:%s (%s)${C_RESET}" "$(state_get XRAY_PORT)" "$(state_get XRAY_SNI)" || true ;;
    rxh)   is_rxh_installed && printf " ${C_DIM}:%s (%s · %s)${C_RESET}" "$(state_get XRAY_RXH_PORT)" "$(state_get XRAY_RXH_SNI)" "$(state_get XRAY_RXH_MODE)" || true ;;
    ws)    is_ws_installed && printf " ${C_DIM}:%s%s${C_RESET}" "$(state_get XRAY_WS_PORT)" "$(state_get XRAY_WS_PATH)" || true ;;
    xhttp) is_xhttp_installed && printf " ${C_DIM}:%s%s [%s]${C_RESET}" "$(state_get XRAY_XHTTP_PORT)" "$(state_get XRAY_XHTTP_PATH)" "$(state_get XRAY_XHTTP_MODE)" || true ;;
    hy2)
      if is_hy2_installed; then
        if [[ "$(state_get HY2_HOP)" == "1" ]]; then
          printf " ${C_DIM}:%s/udp hop${C_RESET}" "$(state_get HY2_PORT)"
        else
          printf " ${C_DIM}:%s/udp${C_RESET}" "$(state_get HY2_PORT)"
        fi
      fi
      ;;
  esac
}

port_in_use() {
  local port="$1" proto="${2:-tcp}"
  if command -v ss &>/dev/null; then
    if [[ "$proto" == "tcp" ]]; then
      ss -lntn 2>/dev/null | awk '{print $4}' | grep -qE "[:.]${port}$" && return 0
    else
      ss -lnun 2>/dev/null | awk '{print $4}' | grep -qE "[:.]${port}$" && return 0
    fi
  fi
  return 1
}

port_who() {
  local port="$1" proto="${2:-tcp}"
  if command -v ss &>/dev/null; then
    if [[ "$proto" == "tcp" ]]; then
      ss -lntp 2>/dev/null | grep -E "[:.]${port} " || true
    else
      ss -lnup 2>/dev/null | grep -E "[:.]${port} " || true
    fi
  fi
}

prompt_port() {
  pick_port "$1" "${3:-端口}"
}

#-------------------------------------------------------------------------------
#  防火墙（ufw / nftables / iptables）
#-------------------------------------------------------------------------------
FW_BACKEND=""

detect_firewall() {
  local quiet="${1:-}"
  if command -v ufw &>/dev/null && ufw status 2>/dev/null | grep -qi "Status: active"; then
    FW_BACKEND="ufw"
  elif command -v nft &>/dev/null && nft list ruleset 2>/dev/null | grep -q .; then
    FW_BACKEND="nft"
  elif command -v iptables &>/dev/null; then
    FW_BACKEND="iptables"
  else
    FW_BACKEND="none"
  fi
  [[ "$quiet" == "quiet" ]] || log_info "防火墙后端: ${FW_BACKEND}"
}

fw_state_drop() {
  local port="$1" proto="$2" rules new="" r
  rules=$(state_get "FW_RULES")
  IFS=',' read -ra arr <<< "$rules"
  for r in "${arr[@]}"; do
    [[ -z "$r" || "$r" == "${port}/${proto}" ]] && continue
    new+="${r},"
  done
  state_set "FW_RULES" "$new"
}

fw_allow() {
  local port="$1" proto="$2" comment="${3:-vps_proxy_mgr}"
  detect_firewall quiet
  case "$FW_BACKEND" in
    ufw)
      ufw allow "${port}/${proto}" comment "$comment" >/dev/null 2>&1 || true
      log_ok "UFW 已放行 ${port}/${proto}"
      ;;
    nft)
      nft list table inet vps_proxy_mgr &>/dev/null || nft add table inet vps_proxy_mgr 2>/dev/null || true
      nft list chain inet vps_proxy_mgr input &>/dev/null || \
        nft 'add chain inet vps_proxy_mgr input { type filter hook input priority -10; policy accept; }' 2>/dev/null || true
      if ! nft list chain inet vps_proxy_mgr input 2>/dev/null | grep -qE "${proto} dport ${port}"; then
        nft add rule inet vps_proxy_mgr input "${proto}" dport "${port}" counter accept comment \""${comment}"\" 2>/dev/null || true
      fi
      log_ok "nftables 已放行 ${port}/${proto} (inet)"
      ;;
    iptables)
      if ! iptables -C INPUT -p "$proto" --dport "$port" -m comment --comment "$comment" -j ACCEPT 2>/dev/null; then
        iptables -I INPUT -p "$proto" --dport "$port" -m comment --comment "$comment" -j ACCEPT
      fi
      if command -v ip6tables &>/dev/null; then
        if ! ip6tables -C INPUT -p "$proto" --dport "$port" -m comment --comment "$comment" -j ACCEPT 2>/dev/null; then
          ip6tables -I INPUT -p "$proto" --dport "$port" -m comment --comment "$comment" -j ACCEPT 2>/dev/null || true
        fi
      fi
      if command -v netfilter-persistent &>/dev/null; then
        netfilter-persistent save >/dev/null 2>&1 || true
      elif [[ -d /etc/iptables ]]; then
        iptables-save > /etc/iptables/rules.v4 2>/dev/null || true
        ip6tables-save > /etc/iptables/rules.v6 2>/dev/null || true
      fi
      log_ok "iptables/ip6tables 已放行 ${port}/${proto}"
      ;;
    *)
      log_warn "未检测到活动防火墙，请手动放行 ${port}/${proto}"
      ;;
  esac
  local rec
  rec=$(state_get "FW_RULES")
  if [[ ",${rec}," != *",${port}/${proto},"* ]]; then
    state_set "FW_RULES" "${rec}${port}/${proto},"
  fi
}

fw_remove() {
  local port="$1" proto="$2" comment="${3:-vps_proxy_mgr}"
  detect_firewall quiet
  case "$FW_BACKEND" in
    ufw)
      ufw delete allow "${port}/${proto}" >/dev/null 2>&1 || true
      log_ok "UFW 已移除 ${port}/${proto}"
      ;;
    nft)
      local handles h
      handles=$(nft -a list chain inet vps_proxy_mgr input 2>/dev/null \
        | grep -E "${proto} dport ${port}" \
        | grep -oE 'handle [0-9]+' \
        | awk '{print $2}' || true)
      for h in $handles; do
        nft delete rule inet vps_proxy_mgr input handle "$h" 2>/dev/null || true
      done
      if ! nft list chain inet vps_proxy_mgr input 2>/dev/null | grep -qE 'dport'; then
        nft delete table inet vps_proxy_mgr 2>/dev/null || true
      fi
      log_ok "nftables 已移除 ${port}/${proto}"
      ;;
    iptables)
      while iptables -C INPUT -p "$proto" --dport "$port" -m comment --comment "$comment" -j ACCEPT 2>/dev/null; do
        iptables -D INPUT -p "$proto" --dport "$port" -m comment --comment "$comment" -j ACCEPT 2>/dev/null || break
      done
      if command -v ip6tables &>/dev/null; then
        while ip6tables -C INPUT -p "$proto" --dport "$port" -m comment --comment "$comment" -j ACCEPT 2>/dev/null; do
          ip6tables -D INPUT -p "$proto" --dport "$port" -m comment --comment "$comment" -j ACCEPT 2>/dev/null || break
        done
      fi
      if command -v netfilter-persistent &>/dev/null; then
        netfilter-persistent save >/dev/null 2>&1 || true
      fi
      log_ok "iptables/ip6tables 已移除 ${port}/${proto}"
      ;;
  esac
  fw_state_drop "$port" "$proto"
}

fw_remove_all_recorded() {
  local rules port proto r start end
  rules=$(state_get "FW_RULES")
  IFS=',' read -ra arr <<< "$rules"
  for r in "${arr[@]}"; do
    [[ -z "$r" ]] && continue
    if [[ "$r" == range:* ]]; then
      r="${r#range:}"
      port="${r%/*}"
      proto="${r#*/}"
      start="${port%-*}"; end="${port#*-}"
      [[ "$proto" == "udp" ]] && fw_remove_udp_range "$start" "$end" "vps_proxy_mgr_hy2_hop" || true
      continue
    fi
    port="${r%/*}"
    proto="${r#*/}"
    case "$proto" in
      tcp)
        fw_remove "$port" "tcp" "vps_proxy_mgr_xray" || true
        fw_remove "$port" "tcp" "vps_proxy_mgr_rxh" || true
        fw_remove "$port" "tcp" "vps_proxy_mgr_ws" || true
        fw_remove "$port" "tcp" "vps_proxy_mgr_xhttp" || true
        ;;
      udp) fw_remove "$port" "udp" "vps_proxy_mgr_hy2" || true ;;
      *)   fw_remove "$port" "$proto" "vps_proxy_mgr" || true ;;
    esac
  done
  remove_hy2_port_hop 2>/dev/null || true
  nft delete table inet vps_proxy_mgr 2>/dev/null || true
  state_set "FW_RULES" ""
}

#-------------------------------------------------------------------------------
#  高稳定 SNI 校验、多轮复测与并发优选
#-------------------------------------------------------------------------------
_now_ms() {
  if date +%s%3N 2>/dev/null | grep -qE '^[0-9]+$'; then
    date +%s%3N
  else
    echo $(( $(date +%s) * 1000 ))
  fi
}

_single_tls_rtt_ms() {
  local sni="$1" t="${SNI_PROBE_TIMEOUT}" t0 t1 out
  t0=$(_now_ms)
  out=$(echo | timeout "$t" openssl s_client -connect "${sni}:443" -servername "$sni" -tls1_3 2>/dev/null || true)
  if [[ -n "$out" ]] && echo "$out" | grep -qE 'Protocol\s*:\s*TLSv1\.3|New, TLSv1\.3'; then
    t1=$(_now_ms)
    echo $(( t1 - t0 ))
    return 0
  fi
  return 1
}

probe_sni_tls() {
  local sni="$1" rounds="${2:-$SNI_PROBE_ROUNDS}"
  local r rtt sum=0 ok=0
  for (( r=0; r<rounds; r++ )); do
    if rtt=$(_single_tls_rtt_ms "$sni"); then
      sum=$(( sum + rtt ))
      ok=$(( ok + 1 ))
    else
      if (( ok == 0 )); then
        local out t0 t1
        t0=$(_now_ms)
        out=$(echo | timeout "$SNI_PROBE_TIMEOUT" openssl s_client -connect "${sni}:443" -servername "$sni" 2>/dev/null || true)
        if [[ -n "$out" ]] && echo "$out" | grep -qE 'BEGIN CERTIFICATE|Peer certificate'; then
          t1=$(_now_ms)
          echo $(( t1 - t0 + 250 ))
          return 0
        fi
      fi
      return 1
    fi
  done
  (( ok > 0 )) || return 1
  echo $(( sum / ok ))
  return 0
}

_is_allowed_sni_candidate() {
  local sni="$1"
  [[ -n "$sni" ]] || return 1
  [[ "$sni" =~ ^[A-Za-z0-9.-]+\.[A-Za-z]{2,}$ ]] || return 1
  ! [[ "$sni" =~ (microsoft|bing|azure|office|live\.com|msn\.com|localhost|127\.0\.0\.1) ]]
}

pick_sni() {
  local force_refresh="${1:-0}"
  local winner cached shuffled workdir scores_dir rtt candidate pids=() pid

  if [[ "$force_refresh" != "1" ]]; then
    winner=$(cache_get "good_sni" "$SNI_CACHE_TTL" 2>/dev/null || true)
    if _is_allowed_sni_candidate "$winner" && ! [[ "$winner" =~ cloudflare\.com$ ]]; then
      if rtt=$(probe_sni_tls "$winner" 1 2>/dev/null); then
        log_ok "复用稳定 SNI: ${C_GREEN}${winner}${C_RESET} ${C_DIM}(~${rtt}ms)${C_RESET}"
        echo "$winner"
        return 0
      fi
    fi
  fi

  mapfile -t shuffled < <(printf '%s\n' "${SNI_POOL[@]}" | shuf 2>/dev/null || printf '%s\n' "${SNI_POOL[@]}")
  workdir=$(mktemp -d)
  scores_dir="${workdir}/scores"
  mkdir -p "$scores_dir"
  log_info "并发测速并复核稳定 SNI（${SNI_PROBE_PARALLEL} 路 · ${SNI_PROBE_ROUNDS} 轮复测 · 超时 ${SNI_PROBE_TIMEOUT}s）..."

  local running=0
  for candidate in "${shuffled[@]}"; do
    _is_allowed_sni_candidate "$candidate" || continue
    (
      if rtt=$(probe_sni_tls "$candidate" "$SNI_PROBE_ROUNDS"); then
        printf '%s %s\n' "$rtt" "$candidate" > "${scores_dir}/${candidate}" 2>/dev/null || true
      fi
    ) &
    pids+=($!)
    running=$((running + 1))
    if (( running >= SNI_PROBE_PARALLEL )); then
      wait -n 2>/dev/null || wait 2>/dev/null || true
      running=$((running - 1))
      local stable_cnt
      stable_cnt=$(awk '$1 < 220 {c++} END{print c+0}' "${scores_dir}"/* 2>/dev/null || echo 0)
      if (( stable_cnt >= 3 )); then
        break
      fi
    fi
  done

  local deadline=$(( $(date +%s) + SNI_PROBE_TIMEOUT * SNI_PROBE_ROUNDS + 1 ))
  while (( $(date +%s) < deadline )); do
    local any_alive=0
    for pid in "${pids[@]:-}"; do
      if kill -0 "$pid" 2>/dev/null; then
        any_alive=1
        break
      fi
    done
    [[ "$any_alive" -eq 0 ]] && break
    sleep 0.2 2>/dev/null || sleep 1
  done

  for pid in "${pids[@]:-}"; do
    kill "$pid" 2>/dev/null || true
  done
  wait 2>/dev/null || true

  local best_line best_rtt
  best_line=$(cat "${scores_dir}"/* 2>/dev/null | sort -n -k1,1 | head -1 || true)
  rm -rf "$workdir"

  if [[ -n "$best_line" ]]; then
    best_rtt=$(awk '{print $1}' <<< "$best_line")
    winner=$(awk '{print $2}' <<< "$best_line")
    cache_set "good_sni" "$winner"
    log_ok "优选稳定 SNI: ${C_GREEN}${winner}${C_RESET} ${C_DIM}(均值 ~${best_rtt}ms)${C_RESET}"
    echo "$winner"
    return 0
  fi

  local fb
  for fb in "${SNI_STABLE_FALLBACKS[@]}"; do
    if probe_sni_tls "$fb" 1 >/dev/null 2>&1; then
      cache_set "good_sni" "$fb"
      log_warn "并发测速未命中，启用保底稳定 SNI: ${C_GREEN}${fb}${C_RESET}"
      echo "$fb"
      return 0
    fi
  done

  log_warn "SNI 探测均未命中，回退 www.apple.com"
  echo "www.apple.com"
}

select_sni_interactive() {
  local input custom
  input=$(ask "伪装 SNI（回车自动优选稳定 SNI，输入 r 强制重测，或手动填域名）" "auto")
  case "${input,,}" in
    ""|"auto")
      pick_sni 0
      ;;
    "r"|"refresh")
      pick_sni 1
      ;;
    *)
      custom=$(echo "$input" | tr -d '[:space:]')
      if _is_allowed_sni_candidate "$custom"; then
        if [[ "$custom" =~ cloudflare\.com$ ]]; then
          log_warn "不建议将 Cloudflare 域名用作 REALITY SNI（易被当作免费 CF 中转入口）"
        fi
        log_info "校验自定义 SNI 稳定性: ${custom} …"
        if rtt=$(probe_sni_tls "$custom" 2 2>/dev/null); then
          log_ok "自定义 SNI 稳定可用: ${custom} (~${rtt}ms)"
        else
          log_warn "自定义 SNI ${custom} 复测未完全通过，仍将按你的选择写入"
        fi
        cache_set "good_sni" "$custom"
        echo "$custom"
      else
        log_warn "域名无效或不在允许列表，改用自动优选稳定 SNI"
        pick_sni 0
      fi
      ;;
  esac
}

#-------------------------------------------------------------------------------
#  下载工具
#-------------------------------------------------------------------------------
_dl_looks_valid() {
  local f="$1" min_bytes="${2:-1000}"
  [[ -f "$f" && -s "$f" ]] || return 1
  local sz
  sz=$(stat -c%s "$f" 2>/dev/null || stat -f%z "$f" 2>/dev/null || echo 0)
  (( sz >= min_bytes )) || return 1
  if head -c 200 "$f" 2>/dev/null | grep -qiE '<!DOCTYPE|<html|Not Found|"message"|AccessDenied|Error'; then
    return 1
  fi
  return 0
}

sanitize_release_tag() {
  local raw t
  raw=$(printf '%s' "${1:-}" | tr -d '\r\n\t' | sed -E 's/^[[:space:]]+//;s/[[:space:]]+$//')
  [[ -n "$raw" ]] || return 1
  if [[ "$raw" =~ ^(app/)?v[0-9]+\.[0-9]+(\.[0-9]+)?([.-][A-Za-z0-9._-]+)?$ ]]; then
    printf '%s\n' "$raw"
    return 0
  fi
  t=$(printf '%s' "$raw" | grep -oE 'app/v[0-9]+\.[0-9]+\.[0-9]+' | head -1 || true)
  [[ -z "$t" ]] && t=$(printf '%s' "$raw" | grep -oE 'v[0-9]+\.[0-9]+\.[0-9]+' | head -1 || true)
  [[ -z "$t" ]] && t=$(printf '%s' "$raw" | grep -oE 'app/v[0-9]+\.[0-9]+' | head -1 || true)
  if [[ -n "$t" && "$t" =~ ^(app/)?v[0-9]+\.[0-9]+(\.[0-9]+)?$ ]]; then
    printf '%s\n' "$t"
    return 0
  fi
  return 1
}

is_xray_release_tag() {
  local t="$1"
  [[ "$t" =~ ^v1\.[0-9]+\.[0-9]+$ ]] && return 0
  [[ "$t" =~ ^v(2[4-9]|[3-9][0-9])\.[0-9]{1,2}\.[0-9]{1,2}$ ]] && return 0
  return 1
}

is_hy2_release_tag() {
  local t="$1"
  [[ "$t" =~ ^app/v[0-9]+\.[0-9]+(\.[0-9]+)?$ ]]
}

download() {
  local url="$1" dest="$2" min_bytes="${3:-1000}" quiet="${4:-0}"
  local host code
  host=$(echo "$url" | sed -E 's|https?://([^/]+).*|\1|')
  [[ "$quiet" != "1" ]] && log_info "拉取 ${url##*/} ← ${host}"
  rm -f "$dest" 2>/dev/null || true
  code=$(curl -L --retry 1 --retry-delay 1 \
      --connect-timeout "$DL_CONNECT_TIMEOUT" \
      --max-time "$DL_MAX_TIME" \
      --speed-time 25 --speed-limit 256 \
      -A "Mozilla/5.0 (compatible; vps-proxy-mgr/${SCRIPT_VERSION})" \
      -o "$dest" -w '%{http_code}' "$url" 2>/dev/null || echo "000")
  if [[ "$code" == "200" || "$code" == "206" ]] && _dl_looks_valid "$dest" "$min_bytes"; then
    return 0
  fi
  if [[ "$code" != "404" && "$code" != "410" ]] && command -v wget &>/dev/null; then
    rm -f "$dest" 2>/dev/null || true
    if wget -q --tries=2 --timeout="$DL_CONNECT_TIMEOUT" \
        -U "Mozilla/5.0" -O "$dest" "$url" 2>/dev/null \
        && _dl_looks_valid "$dest" "$min_bytes"; then
      return 0
    fi
  fi
  rm -f "$dest" 2>/dev/null || true
  [[ "$code" == "404" || "$code" == "410" ]] && return 2
  return 1
}

github_release_urls() {
  local repo="$1" tag="$2" file="$3"
  local gh="https://github.com/${repo}/releases/download/${tag}/${file}"
  printf '%s\n' \
    "$gh" \
    "https://ghfast.top/${gh}" \
    "https://gh-proxy.com/${gh}" \
    "https://ghproxy.net/${gh}" \
    "https://mirror.ghproxy.com/${gh}" \
    "https://github.moeyy.xyz/${gh}" \
    "https://gh.ddlc.top/${gh}" \
    "https://gh.llkk.cc/${gh}" \
    "https://gitdl.cn/${gh}"
}

github_latest_tag() {
  local api="$1" cache_key="$2" fallback="$3" kind="${4:-any}"
  local ver mirror clean body

  _tag_ok() {
    local x="$1"
    case "$kind" in
      xray) is_xray_release_tag "$x" ;;
      hy2)  is_hy2_release_tag "$x" ;;
      *)    sanitize_release_tag "$x" >/dev/null ;;
    esac
  }

  ver=$(cache_get "$cache_key" "$VER_CACHE_TTL" 2>/dev/null || true)
  if clean=$(sanitize_release_tag "$ver") && _tag_ok "$clean"; then
    printf '%s\n' "$clean"
    return 0
  fi
  rm -f "${CACHE_DIR}/${cache_key}" 2>/dev/null || true

  for mirror in \
    "$api" \
    "https://ghfast.top/${api}" \
    "https://gh-proxy.com/${api}" \
    "https://ghproxy.net/${api}" \
    "https://github.moeyy.xyz/${api}"; do
    body=$(curl -fsSL --connect-timeout 8 --max-time 15 \
      -A "Mozilla/5.0 (compatible; vps-proxy-mgr/${SCRIPT_VERSION})" \
      -H "Accept: application/vnd.github+json" \
      "$mirror" 2>/dev/null || true)
    ver=$(printf '%s' "$body" | jq -r '.tag_name // empty' 2>/dev/null || true)
    if [[ -z "$ver" ]]; then
      ver=$(printf '%s' "$body" | grep -oE '"tag_name"[[:space:]]*:[[:space:]]*"[^"]+"' | head -1 \
        | sed -E 's/.*"([^"]+)"[[:space:]]*$/\1/' || true)
    fi
    if clean=$(sanitize_release_tag "$ver") && _tag_ok "$clean"; then
      cache_set "$cache_key" "$clean"
      printf '%s\n' "$clean"
      return 0
    fi
  done
  log_warn "版本 API 不可用，使用 ${fallback}"
  printf '%s\n' "$fallback"
}

download_from_list() {
  local dest="$1" min_bytes="${2:-1000}"
  shift 2
  local m n=0 seen="|" rc not_found=0
  for m in "$@"; do
    [[ -z "$m" || "$m" == *cdn.jsdelivr.net* ]] && continue
    [[ "$seen" == *"|${m}|"* ]] && continue
    seen+="${m}|"
    n=$((n + 1))
    rc=0
    download "$m" "$dest" "$min_bytes" || rc=$?
    if [[ $rc -eq 0 ]]; then
      log_ok "下载完成"
      return 0
    fi
    if [[ $rc -eq 2 ]]; then
      not_found=$((not_found + 1))
      log_warn "镜像 #${n} 404"
      if [[ $not_found -ge 2 ]]; then
        log_warn "该版本资源不存在，跳过剩余镜像"
        return 2
      fi
    else
      log_warn "镜像 #${n} 失败"
    fi
  done
  [[ $not_found -gt 0 && $not_found -eq $n ]] && return 2
  return 1
}

download_github_release() {
  local dest="$1" min_bytes="$2" repo="$3" asset="$4"
  shift 4
  local tag rc
  local -a urls=()
  for tag in "$@"; do
    [[ -n "$tag" ]] || continue
    log_info "尝试版本 ${tag}"
    mapfile -t urls < <(github_release_urls "$repo" "$tag" "$asset")
    rc=0
    download_from_list "$dest" "$min_bytes" "${urls[@]}" || rc=$?
    if [[ $rc -eq 0 ]]; then
      printf '%s\n' "$tag" > "${dest}.tag"
      return 0
    fi
    if [[ $rc -eq 2 ]]; then
      log_warn "跳过无效版本 ${tag}"
    else
      log_warn "版本 ${tag} 全部镜像失败，尝试下一版本"
    fi
  done
  return 1
}

#-------------------------------------------------------------------------------
#  Xray 核心与多入站配置
#-------------------------------------------------------------------------------
install_xray_binary() {
  if [[ -x "$XRAY_BIN" ]] && "$XRAY_BIN" version &>/dev/null; then
    log_ok "Xray 二进制已存在"
    return 0
  fi

  local arch asset_name tmp ver clean t
  local -a try_tags=()
  arch=$(detect_arch)
  case "$arch" in
    amd64) asset_name="Xray-linux-64.zip" ;;
    arm64) asset_name="Xray-linux-arm64-v8a.zip" ;;
  esac

  log_step "下载 Xray-core"
  rm -f "${CACHE_DIR}/xray_ver" 2>/dev/null || true
  ver=$(github_latest_tag "$XRAY_GITHUB_API" "xray_ver" "${XRAY_FALLBACK_TAGS[0]}" "xray")
  clean=$(sanitize_release_tag "$ver" || true)
  if [[ -n "$clean" ]] && is_xray_release_tag "$clean"; then
    ver="$clean"
  else
    ver="${XRAY_FALLBACK_TAGS[0]}"
  fi
  try_tags=("$ver")
  for t in "${XRAY_FALLBACK_TAGS[@]}"; do
    [[ "$t" == "$ver" ]] || try_tags+=("$t")
  done

  tmp=$(mktemp -d)
  if ! download_github_release "${tmp}/xray.zip" 500000 "XTLS/Xray-core" "$asset_name" "${try_tags[@]}"; then
    rm -rf "$tmp"
    log_err "Xray 下载失败"
    log_tip "手动: 下载 ${asset_name} → 解压后 install -m 755 xray ${XRAY_BIN}"
    die "请检查网络后重试"
  fi
  [[ -f "${tmp}/xray.zip.tag" ]] && ver=$(cat "${tmp}/xray.zip.tag")

  unzip -qo "${tmp}/xray.zip" -d "${tmp}/out" 2>/dev/null || true
  local found="${tmp}/out/xray"
  [[ -f "$found" ]] || found=$(find "${tmp}/out" -type f -name xray 2>/dev/null | head -1 || true)
  [[ -n "$found" && -f "$found" ]] || { rm -rf "$tmp"; die "压缩包损坏或非 zip"; }
  install -m 755 "$found" "$XRAY_BIN"
  [[ -f "${tmp}/out/geoip.dat" ]] && install -m 644 "${tmp}/out/geoip.dat" "${XRAY_DIR}/geoip.dat"
  [[ -f "${tmp}/out/geosite.dat" ]] && install -m 644 "${tmp}/out/geosite.dat" "${XRAY_DIR}/geosite.dat"
  rm -rf "$tmp"
  chmod +x "$XRAY_BIN"
  log_ok "Xray 已安装 ($("$XRAY_BIN" version 2>/dev/null | head -1 | awk '{print $2}' || echo "$ver"))"
}

_generate_x25519_pair() {
  local out priv pub
  out=$("$XRAY_BIN" x25519 2>/dev/null) || die "xray x25519 密钥生成失败"
  priv=$(echo "$out" | grep -iE '^(PrivateKey|Private key)\s*:' | head -1 | sed -E 's/^[^:]+:[[:space:]]*//' | tr -d '[:space:]' || true)
  pub=$(echo "$out" | grep -iE '^(PublicKey|Public key|Password)\s*:' | head -1 | sed -E 's/^[^:]+:[[:space:]]*//' | tr -d '[:space:]' || true)
  [[ -z "$priv" ]] && priv=$(echo "$out" | awk 'BEGIN{IGNORECASE=1} /Private/{print $NF; exit}')
  [[ -z "$pub" ]] && pub=$(echo "$out" | awk 'BEGIN{IGNORECASE=1} /Public|Password/{print $NF; exit}')
  [[ -n "$priv" && -n "$pub" ]] || die "解析 x25519 密钥失败: $out"
  printf '%s\n%s\n' "$priv" "$pub"
}

ensure_xray_uuid() {
  local uuid
  uuid=$(state_get "XRAY_UUID")
  if [[ -z "$uuid" ]]; then
    if [[ -x "$XRAY_BIN" ]]; then
      uuid=$("$XRAY_BIN" uuid 2>/dev/null || cat /proc/sys/kernel/random/uuid)
    else
      uuid=$(cat /proc/sys/kernel/random/uuid)
    fi
    state_set "XRAY_UUID" "$uuid"
  fi
  echo "$uuid"
}

gen_xray_keys() {
  local pair priv pub short_id spider_x fp
  mapfile -t pair < <(_generate_x25519_pair)
  priv="${pair[0]}"
  pub="${pair[1]}"
  ensure_xray_uuid >/dev/null
  short_id=$(rand_hex 16)
  spider_x=$(random_spider_x)
  fp=$(random_fingerprint)

  state_set "XRAY_PRIVKEY" "$priv"
  state_set "XRAY_PUBKEY" "$pub"
  state_set "XRAY_SHORTID" "$short_id"
  state_set "XRAY_SPIDERX" "$spider_x"
  state_set "XRAY_FP" "$fp"
  log_ok "已生成 REALITY-Vision 密钥与混淆参数（spiderX=${spider_x} · fp=${fp}）"
}

gen_rxh_keys() {
  local pair priv pub short_id spider_x fp
  mapfile -t pair < <(_generate_x25519_pair)
  priv="${pair[0]}"
  pub="${pair[1]}"
  ensure_xray_uuid >/dev/null
  short_id=$(rand_hex 16)
  spider_x=$(random_spider_x)
  fp=$(random_fingerprint)

  state_set "XRAY_RXH_PRIVKEY" "$priv"
  state_set "XRAY_RXH_PUBKEY" "$pub"
  state_set "XRAY_RXH_SHORTID" "$short_id"
  state_set "XRAY_RXH_SPIDERX" "$spider_x"
  state_set "XRAY_RXH_FP" "$fp"
  log_ok "已生成 XHTTP-REALITY 密钥与混淆参数（spiderX=${spider_x} · fp=${fp}）"
}

rebuild_xray_config() {
  local uuid r_port r_sni r_priv r_sid r_spider
  local xh_r_port xh_r_sni xh_r_priv xh_r_sid xh_r_path xh_r_mode xh_r_spider
  local w_port w_path w_host
  local x_port x_path x_host x_mode
  local inbounds="" need=0

  ensure_sandbox
  uuid=$(ensure_xray_uuid)

  if is_reality_installed; then
    r_port=$(state_get "XRAY_PORT")
    r_sni=$(state_get "XRAY_SNI")
    r_priv=$(state_get "XRAY_PRIVKEY")
    r_sid=$(state_get "XRAY_SHORTID")
    r_spider=$(state_get "XRAY_SPIDERX")
    [[ -z "$r_spider" ]] && r_spider="/"
    [[ -n "$r_port" && -n "$r_priv" ]] || die "REALITY 状态不完整，请重装"
    need=1
    inbounds+=$(cat <<EOF
    {
      "tag": "vless-reality",
      "listen": "::",
      "port": ${r_port},
      "protocol": "vless",
      "settings": {
        "clients": [{ "id": "${uuid}", "flow": "xtls-rprx-vision" }],
        "decryption": "none"
      },
      "streamSettings": {
        "network": "tcp",
        "security": "reality",
        "realitySettings": {
          "show": false,
          "dest": "${r_sni}:443",
          "xver": 0,
          "serverNames": ["${r_sni}"],
          "privateKey": "${r_priv}",
          "shortIds": ["", "${r_sid}"],
          "spiderX": "${r_spider}"
        },
        "sockopt": {
          "tcpFastOpen": true,
          "tcpNoDelay": true
        }
      },
      "sniffing": { "enabled": true, "destOverride": ["http", "tls", "quic"], "routeOnly": true }
    }
EOF
)
  fi

  if is_rxh_installed; then
    xh_r_port=$(state_get "XRAY_RXH_PORT")
    xh_r_sni=$(state_get "XRAY_RXH_SNI")
    xh_r_priv=$(state_get "XRAY_RXH_PRIVKEY")
    xh_r_sid=$(state_get "XRAY_RXH_SHORTID")
    xh_r_path=$(state_get "XRAY_RXH_PATH")
    xh_r_mode=$(state_get "XRAY_RXH_MODE")
    xh_r_spider=$(state_get "XRAY_RXH_SPIDERX")
    [[ -z "$xh_r_mode" ]] && xh_r_mode="auto"
    [[ -z "$xh_r_spider" ]] && xh_r_spider="/"
    [[ -n "$xh_r_port" && -n "$xh_r_priv" && -n "$xh_r_path" ]] || die "XHTTP-REALITY 状态不完整，请重装"
    need=1
    [[ -n "$inbounds" ]] && inbounds+=","
    inbounds+=$(cat <<EOF
    {
      "tag": "vless-reality-xhttp",
      "listen": "::",
      "port": ${xh_r_port},
      "protocol": "vless",
      "settings": {
        "clients": [{ "id": "${uuid}" }],
        "decryption": "none"
      },
      "streamSettings": {
        "network": "xhttp",
        "security": "reality",
        "realitySettings": {
          "show": false,
          "dest": "${xh_r_sni}:443",
          "xver": 0,
          "serverNames": ["${xh_r_sni}"],
          "privateKey": "${xh_r_priv}",
          "shortIds": ["", "${xh_r_sid}"],
          "spiderX": "${xh_r_spider}"
        },
        "xhttpSettings": {
          "path": "${xh_r_path}",
          "host": "${xh_r_sni}",
          "mode": "${xh_r_mode}"
        },
        "sockopt": {
          "tcpFastOpen": true,
          "tcpNoDelay": true
        }
      },
      "sniffing": { "enabled": true, "destOverride": ["http", "tls", "quic"], "routeOnly": true }
    }
EOF
)
  fi

  if is_ws_installed; then
    w_port=$(state_get "XRAY_WS_PORT")
    w_path=$(state_get "XRAY_WS_PATH")
    w_host=$(state_get "XRAY_WS_HOST")
    state_set "XRAY_WS_CF_MODE" "https"
    [[ -n "$w_port" && -n "$w_path" ]] || die "VLESS+WS 状态不完整，请重装"
    need=1
    [[ -n "$inbounds" ]] && inbounds+=","
    [[ -f "${XRAY_DIR}/ws-origin.crt" ]] || gen_ws_origin_cert "${w_host}"
    inbounds+=$(cat <<EOF
    {
      "tag": "vless-ws",
      "listen": "::",
      "port": ${w_port},
      "protocol": "vless",
      "settings": {
        "clients": [{ "id": "${uuid}" }],
        "decryption": "none"
      },
      "streamSettings": {
        "network": "ws",
        "security": "tls",
        "tlsSettings": {
          "certificates": [{
            "certificateFile": "${XRAY_DIR}/ws-origin.crt",
            "keyFile": "${XRAY_DIR}/ws-origin.key"
          }]
        },
        "wsSettings": {
          "path": "${w_path}",
          "headers": { "Host": "${w_host}" },
          "maxEarlyData": 2048,
          "earlyDataHeaderName": "Sec-WebSocket-Protocol"
        },
        "sockopt": {
          "tcpFastOpen": true,
          "tcpNoDelay": true
        }
      },
      "sniffing": { "enabled": true, "destOverride": ["http", "tls", "quic"], "routeOnly": true }
    }
EOF
)
  fi

  if is_xhttp_installed; then
    x_port=$(state_get "XRAY_XHTTP_PORT")
    x_path=$(state_get "XRAY_XHTTP_PATH")
    x_host=$(state_get "XRAY_XHTTP_HOST")
    x_mode=$(state_get "XRAY_XHTTP_MODE")
    [[ -z "$x_mode" ]] && x_mode="auto"
    [[ -n "$x_port" && -n "$x_path" ]] || die "VLESS+XHTTP 状态不完整，请重装"
    need=1
    [[ -n "$inbounds" ]] && inbounds+=","
    [[ -f "${XRAY_DIR}/ws-origin.crt" ]] || gen_ws_origin_cert "${x_host}"
    inbounds+=$(cat <<EOF
    {
      "tag": "vless-xhttp",
      "listen": "::",
      "port": ${x_port},
      "protocol": "vless",
      "settings": {
        "clients": [{ "id": "${uuid}" }],
        "decryption": "none"
      },
      "streamSettings": {
        "network": "xhttp",
        "security": "tls",
        "tlsSettings": {
          "certificates": [{
            "certificateFile": "${XRAY_DIR}/ws-origin.crt",
            "keyFile": "${XRAY_DIR}/ws-origin.key"
          }]
        },
        "xhttpSettings": {
          "path": "${x_path}",
          "host": "${x_host}",
          "mode": "${x_mode}"
        },
        "sockopt": {
          "tcpFastOpen": true,
          "tcpNoDelay": true
        }
      },
      "sniffing": { "enabled": true, "destOverride": ["http", "tls", "quic"], "routeOnly": true }
    }
EOF
)
  fi

  if [[ "$need" -eq 0 ]]; then
    if svc_exists "$XRAY_SVC"; then
      systemctl stop "$XRAY_SVC" 2>/dev/null || true
      systemctl disable "$XRAY_SVC" 2>/dev/null || true
      rm -f "/etc/systemd/system/${XRAY_SVC}"
      systemctl daemon-reload 2>/dev/null || true
    fi
    rm -f "${XRAY_DIR}/config.json"
    return 0
  fi

  cat > "${XRAY_DIR}/config.json" <<EOF
{
  "log": {
    "loglevel": "warning",
    "access": "none",
    "error": "${LOG_DIR}/xray-error.log"
  },
  "inbounds": [
${inbounds}
  ],
  "outbounds": [
    {
      "protocol": "freedom",
      "tag": "direct",
      "settings": { "domainStrategy": "UseIP" },
      "streamSettings": {
        "sockopt": { "tcpFastOpen": true, "tcpNoDelay": true }
      }
    },
    { "protocol": "blackhole", "tag": "block" }
  ]
}
EOF
  chmod 600 "${XRAY_DIR}/config.json"
  log_ok "Xray 配置已更新 ${XRAY_DIR}/config.json"
}

write_xray_systemd() {
  cat > "/etc/systemd/system/${XRAY_SVC}" <<EOF
[Unit]
Description=VPS Proxy Manager - Xray (REALITY / XHTTP-REALITY / VLESS-WS / VLESS-XHTTP)
Documentation=https://github.com/XTLS/Xray-core
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=root
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
AmbientCapabilities=CAP_NET_BIND_SERVICE
NoNewPrivileges=true
ExecStart=${XRAY_BIN} run -c ${XRAY_DIR}/config.json
Restart=on-failure
RestartSec=3s
LimitNOFILE=1048576
LimitNPROC=65535
TasksMax=infinity
StandardOutput=append:${LOG_DIR}/xray-stdout.log
StandardError=append:${LOG_DIR}/xray-stderr.log
ProtectSystem=full
ProtectHome=true
ReadWritePaths=${SANDBOX_ROOT}
PrivateTmp=true

[Install]
WantedBy=multi-user.target
EOF
  if [[ -f "${XRAY_DIR}/config.json" ]]; then
    if "$XRAY_BIN" run -test -c "${XRAY_DIR}/config.json" >/dev/null 2>&1 \
      || "$XRAY_BIN" -test -config "${XRAY_DIR}/config.json" >/dev/null 2>&1; then
      log_ok "Xray 配置语法校验通过"
    else
      log_warn "配置预检未通过（若核心版本较旧不支持 xhttp，请升级 Xray-core），仍将尝试启动服务"
    fi
  fi
  systemctl daemon-reload
  systemctl enable --now "$XRAY_SVC"
  sleep 1
  if svc_active "$XRAY_SVC"; then
    log_ok "Xray 服务已启动 (${XRAY_SVC})"
  else
    log_err "Xray 服务启动失败，最近日志："
    journalctl -u "$XRAY_SVC" -n 30 --no-pager || true
    die "请检查配置后重试"
  fi
}

#-------------------------------------------------------------------------------
#  内核与传输性能调优
#-------------------------------------------------------------------------------
ensure_tg_accel() {
  write_tg_cidr_hint
  apply_transport_sysctl
  state_set "TG_ACCEL" "1"
}

apply_transport_sysctl() {
  local tier rmax wmax
  tier=$(mem_tier)
  case "$tier" in
    small)  rmax=8388608;  wmax=8388608 ;;
    medium) rmax=16777216; wmax=16777216 ;;
    *)      rmax=33554432; wmax=33554432 ;;
  esac
  cat > "$SYSCTL_FILE" <<EOF
# Managed by vps_proxy_mgr — TCP/QUIC/UDP performance — removed on full uninstall
net.core.rmem_max = ${rmax}
net.core.wmem_max = ${wmax}
net.core.rmem_default = 1048576
net.core.wmem_default = 1048576
net.core.optmem_max = 204800
net.core.netdev_max_backlog = 250000
net.core.somaxconn = 4096
net.ipv4.udp_rmem_min = 16384
net.ipv4.udp_wmem_min = 16384
net.ipv4.udp_mem = 65536 131072 262144
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
net.ipv4.tcp_fastopen = 3
net.ipv4.tcp_slow_start_after_idle = 0
net.ipv4.tcp_mtu_probing = 1
net.ipv4.ip_local_port_range = 1024 65535
EOF
  modprobe tcp_bbr 2>/dev/null || true
  local key val line
  while IFS= read -r line || [[ -n "$line" ]]; do
    [[ -z "$line" || "$line" =~ ^[[:space:]]*# ]] && continue
    key=$(echo "$line" | sed -E 's/^[[:space:]]*([^=[:space:]]+)[[:space:]]*=.*/\1/')
    val=$(echo "$line" | sed -E 's/^[^=]+=[[:space:]]*//')
    [[ -n "$key" && -n "$val" ]] || continue
    sysctl -w "${key}=${val}" >/dev/null 2>&1 || true
  done < "$SYSCTL_FILE"

  local iface
  iface=$(ip -4 route show default 2>/dev/null | awk '{print $5; exit}' || true)
  if [[ -n "$iface" ]] && command -v ethtool &>/dev/null; then
    ethtool -K "$iface" gro on gso on tso on 2>/dev/null || true
  fi
  log_ok "已应用传输优化参数（内存档位: ${tier} · 缓冲上限: $((rmax / 1048576))MB）"
}

apply_hy2_perf_sysctl() {
  apply_transport_sysctl
}

cleanup_tg_if_idle() {
  if any_protocol_installed; then
    refresh_share_file 2>/dev/null || true
    return 0
  fi
  uninstall_tg_accel
  rm -rf "$SHARE_DIR" "$CACHE_DIR" "$LOG_DIR" 2>/dev/null || true
  if [[ -d "$SANDBOX_ROOT" ]] && [[ -z "$(ls -A "$SANDBOX_ROOT" 2>/dev/null || true)" ]]; then
    rmdir "$SANDBOX_ROOT" 2>/dev/null || true
  fi
}

uninstall_tg_accel() {
  if [[ -f "$SYSCTL_FILE" ]]; then
    rm -f "$SYSCTL_FILE"
    sysctl --system >/dev/null 2>&1 || true
  fi
  rm -rf "$OPT_DIR" "$WARP_DIR" "$SHARE_DIR"
  rm -f /etc/apt/sources.list.d/vps-cloudflare-warp.list 2>/dev/null || true
  if [[ -f "$STATE_FILE" ]]; then
    state_set "TG_ACCEL" "0"
    state_set "OPT_INSTALLED" "0"
    state_set "BBR_APPLIED" "0"
    state_set "WARP_INSTALLED" "0"
    state_set "WARP_SOCKS" ""
  fi
}

_finalize_xray_uninstall_or_reload() {
  if _any_xray_inbound_installed; then
    rebuild_xray_config
    systemctl restart "$XRAY_SVC" 2>/dev/null || write_xray_systemd
  else
    if svc_exists "$XRAY_SVC"; then
      systemctl stop "$XRAY_SVC" 2>/dev/null || true
      systemctl disable "$XRAY_SVC" 2>/dev/null || true
      rm -f "/etc/systemd/system/${XRAY_SVC}"
      systemctl daemon-reload 2>/dev/null || true
    fi
    rm -f "$XRAY_BIN"
    rm -rf "$XRAY_DIR"
    state_set "XRAY_UUID" ""
  fi
  cleanup_tg_if_idle
}

#-------------------------------------------------------------------------------
#  REALITY-Vision 安装与卸载
#-------------------------------------------------------------------------------
install_reality() {
  local t0 port sni
  t0=$(date +%s)
  ui_section "安装 REALITY-Vision"
  log_info "协议: VLESS + TCP + REALITY + Vision · 随机高位端口 + 非 CF 稳定 SNI 优选"
  ensure_sandbox
  install_deps

  if is_reality_installed; then
    log_warn "已安装 REALITY"
    confirm "覆盖重装？" || return 0
    local oldp
    oldp=$(state_get "XRAY_PORT")
    [[ -n "$oldp" ]] && fw_remove "$oldp" "tcp" "vps_proxy_mgr_xray" || true
    state_set "XRAY_INSTALLED" "0"
  fi

  port=$(pick_port "tcp" "REALITY")
  sni=$(select_sni_interactive)

  [[ -x "$XRAY_BIN" ]] || install_xray_binary
  gen_xray_keys
  state_set "XRAY_PORT" "$port"
  state_set "XRAY_SNI" "$sni"
  state_set "XRAY_INSTALLED" "1"
  rebuild_xray_config
  fw_allow "$port" "tcp" "vps_proxy_mgr_xray"
  ensure_tg_accel
  write_xray_systemd

  echo
  log_ok "REALITY 完成 · 端口 ${C_GREEN}${port}${C_RESET} · SNI ${C_GREEN}${sni}${C_RESET} · 耗时 $(( $(date +%s) - t0 ))s"
  show_xray_link
}

uninstall_reality() {
  log_step "卸载 Xray REALITY"
  local port
  port=$(state_get "XRAY_PORT")
  [[ -n "$port" ]] && fw_remove "$port" "tcp" "vps_proxy_mgr_xray" || true
  state_set "XRAY_INSTALLED" "0"
  state_set "XRAY_PORT" ""
  state_set "XRAY_PRIVKEY" ""
  state_set "XRAY_PUBKEY" ""
  state_set "XRAY_SHORTID" ""
  state_set "XRAY_SPIDERX" ""
  state_set "XRAY_FP" ""
  state_set "XRAY_SNI" ""
  _finalize_xray_uninstall_or_reload
  log_ok "Xray REALITY 已卸载"
}

#-------------------------------------------------------------------------------
#  VLESS + XHTTP + REALITY（无域名直连）安装与卸载
#-------------------------------------------------------------------------------
install_reality_xhttp() {
  local t0 port sni path mode
  t0=$(date +%s)
  ui_section "安装 VLESS + XHTTP + REALITY（免域名直连）"
  log_info "协议: VLESS + XHTTP + REALITY · 非 CF 稳定 SNI 优选 · 无需域名/CDN"
  ensure_sandbox
  install_deps

  if is_rxh_installed; then
    log_warn "已安装 XHTTP-REALITY"
    confirm "覆盖重装？" || return 0
    local oldp
    oldp=$(state_get "XRAY_RXH_PORT")
    [[ -n "$oldp" ]] && fw_remove "$oldp" "tcp" "vps_proxy_mgr_rxh" || true
    state_set "XRAY_RXH_INSTALLED" "0"
  fi

  port=$(pick_port "tcp" "XHTTP-REALITY")
  sni=$(select_sni_interactive)
  path=$(pick_xhttp_path)
  mode=$(pick_xhttp_mode)

  [[ -x "$XRAY_BIN" ]] || install_xray_binary
  gen_rxh_keys
  state_set "XRAY_RXH_PORT" "$port"
  state_set "XRAY_RXH_SNI" "$sni"
  state_set "XRAY_RXH_PATH" "$path"
  state_set "XRAY_RXH_MODE" "$mode"
  state_set "XRAY_RXH_INSTALLED" "1"
  rebuild_xray_config
  fw_allow "$port" "tcp" "vps_proxy_mgr_rxh"
  ensure_tg_accel
  write_xray_systemd

  echo
  log_ok "XHTTP-REALITY 完成 · 端口 ${C_GREEN}${port}${C_RESET} · SNI ${C_GREEN}${sni}${C_RESET} · 耗时 $(( $(date +%s) - t0 ))s"
  show_reality_xhttp_link
}

uninstall_reality_xhttp() {
  log_step "卸载 XHTTP-REALITY"
  local port
  port=$(state_get "XRAY_RXH_PORT")
  [[ -n "$port" ]] && fw_remove "$port" "tcp" "vps_proxy_mgr_rxh" || true
  state_set "XRAY_RXH_INSTALLED" "0"
  state_set "XRAY_RXH_PORT" ""
  state_set "XRAY_RXH_SNI" ""
  state_set "XRAY_RXH_PRIVKEY" ""
  state_set "XRAY_RXH_PUBKEY" ""
  state_set "XRAY_RXH_SHORTID" ""
  state_set "XRAY_RXH_SPIDERX" ""
  state_set "XRAY_RXH_FP" ""
  state_set "XRAY_RXH_PATH" ""
  state_set "XRAY_RXH_MODE" ""
  _finalize_xray_uninstall_or_reload
  log_ok "XHTTP-REALITY 已卸载"
}

#-------------------------------------------------------------------------------
#  VLESS + WS + CF 安装与卸载
#-------------------------------------------------------------------------------
install_vless_ws() {
  local t0 port path host uuid
  t0=$(date +%s)
  ui_section "安装 VLESS + WebSocket（CF · 仅 Full）"
  log_info "源站 HTTPS 自签 · CF SSL 必须 Full · 支持 0-RTT EarlyData · 端口 ∈ ${CF_HTTPS_ORIGIN_PORTS[*]}"
  ensure_sandbox
  install_deps

  if is_ws_installed; then
    log_warn "已安装 VLESS+WS"
    confirm "覆盖重装？" || return 0
    local oldp
    oldp=$(state_get "XRAY_WS_PORT")
    [[ -n "$oldp" ]] && fw_remove "$oldp" "tcp" "vps_proxy_mgr_ws" || true
    state_set "XRAY_WS_INSTALLED" "0"
  fi

  port=$(pick_cf_origin_port "WS 源站")
  path=$(pick_ws_path)
  host=$(prompt_cf_domain "XRAY_WS_HOST" "WS 域名 Host/SNI")

  [[ -x "$XRAY_BIN" ]] || install_xray_binary
  gen_ws_origin_cert "$host"
  uuid=$(ensure_xray_uuid)
  state_set "XRAY_WS_PORT" "$port"
  state_set "XRAY_WS_PATH" "$path"
  state_set "XRAY_WS_HOST" "$host"
  state_set "XRAY_WS_CF_MODE" "https"
  state_set "XRAY_WS_INSTALLED" "1"
  rebuild_xray_config
  fw_allow "$port" "tcp" "vps_proxy_mgr_ws"
  ensure_tg_accel
  write_xray_systemd

  echo
  log_ok "VLESS+WS 完成 · :${port}${path} · ${host} · 耗时 $(( $(date +%s) - t0 ))s"
  log_tip "CF: 橙云 + SSL=Full + 放行 TCP ${port}（含 IPv6）"
  if [[ "$port" != "443" ]]; then
    log_tip "客户端端口填 ${port}（与源站相同）。填 443 会 521，除非建 Origin Rule→${port}"
  fi
  show_ws_link
}

uninstall_vless_ws() {
  log_step "卸载 VLESS+WS"
  local port
  port=$(state_get "XRAY_WS_PORT")
  [[ -n "$port" ]] && fw_remove "$port" "tcp" "vps_proxy_mgr_ws" || true
  state_set "XRAY_WS_INSTALLED" "0"
  state_set "XRAY_WS_PORT" ""
  state_set "XRAY_WS_PATH" ""
  state_set "XRAY_WS_HOST" ""
  state_set "XRAY_WS_CF_MODE" ""
  if ! is_xhttp_installed; then
    rm -f "${XRAY_DIR}/ws-origin.crt" "${XRAY_DIR}/ws-origin.key" 2>/dev/null || true
  fi
  _finalize_xray_uninstall_or_reload
  log_ok "VLESS+WS 已卸载"
}

#-------------------------------------------------------------------------------
#  VLESS + XHTTP + CF 安装与卸载
#-------------------------------------------------------------------------------
install_vless_xhttp() {
  local t0 port path host mode uuid
  t0=$(date +%s)
  ui_section "安装 VLESS + XHTTP（CF · 仅 Full）"
  log_info "源站 HTTPS 自签 · CF SSL 必须 Full · 抗特征增强 · 需新版 Xray 内核客户端"
  ensure_sandbox
  install_deps

  if is_xhttp_installed; then
    log_warn "已安装 VLESS+XHTTP"
    confirm "覆盖重装？" || return 0
    local oldp
    oldp=$(state_get "XRAY_XHTTP_PORT")
    [[ -n "$oldp" ]] && fw_remove "$oldp" "tcp" "vps_proxy_mgr_xhttp" || true
    state_set "XRAY_XHTTP_INSTALLED" "0"
  fi

  port=$(pick_cf_origin_port "XHTTP 源站")
  path=$(pick_xhttp_path)
  mode=$(pick_xhttp_mode)
  host=$(prompt_cf_domain "XRAY_XHTTP_HOST" "XHTTP 域名 Host/SNI")

  [[ -x "$XRAY_BIN" ]] || install_xray_binary
  gen_ws_origin_cert "$host"
  uuid=$(ensure_xray_uuid)
  state_set "XRAY_XHTTP_PORT" "$port"
  state_set "XRAY_XHTTP_PATH" "$path"
  state_set "XRAY_XHTTP_HOST" "$host"
  state_set "XRAY_XHTTP_MODE" "$mode"
  state_set "XRAY_XHTTP_INSTALLED" "1"
  rebuild_xray_config
  fw_allow "$port" "tcp" "vps_proxy_mgr_xhttp"
  ensure_tg_accel
  write_xray_systemd

  echo
  log_ok "VLESS+XHTTP 完成 · :${port}${path} (${mode}) · ${host} · 耗时 $(( $(date +%s) - t0 ))s"
  log_tip "CF: 橙云 + SSL=Full + 放行 TCP ${port}（含 IPv6）；客户端须支持 XHTTP 传输"
  if [[ "$port" != "443" ]]; then
    log_tip "客户端端口填 ${port}（与源站相同）。填 443 会 521，除非建 Origin Rule→${port}"
  fi
  show_xhttp_link
}

uninstall_vless_xhttp() {
  log_step "卸载 VLESS+XHTTP"
  local port
  port=$(state_get "XRAY_XHTTP_PORT")
  [[ -n "$port" ]] && fw_remove "$port" "tcp" "vps_proxy_mgr_xhttp" || true
  state_set "XRAY_XHTTP_INSTALLED" "0"
  state_set "XRAY_XHTTP_PORT" ""
  state_set "XRAY_XHTTP_PATH" ""
  state_set "XRAY_XHTTP_HOST" ""
  state_set "XRAY_XHTTP_MODE" ""
  if ! is_ws_installed; then
    rm -f "${XRAY_DIR}/ws-origin.crt" "${XRAY_DIR}/ws-origin.key" 2>/dev/null || true
  fi
  _finalize_xray_uninstall_or_reload
  log_ok "VLESS+XHTTP 已卸载"
}

#-------------------------------------------------------------------------------
#  Hysteria 2 安装与卸载
#-------------------------------------------------------------------------------
install_hy2_binary() {
  if [[ -x "$HY2_BIN" ]] && "$HY2_BIN" version &>/dev/null; then
    log_ok "Hysteria2 二进制已存在"
    return 0
  fi

  local arch asset_name tmp ver clean t
  local -a try_tags=()
  arch=$(detect_arch)
  case "$arch" in
    amd64) asset_name="hysteria-linux-amd64" ;;
    arm64) asset_name="hysteria-linux-arm64" ;;
  esac

  log_step "下载 Hysteria2"
  rm -f "${CACHE_DIR}/hy2_ver" 2>/dev/null || true
  ver=$(github_latest_tag "$HY2_GITHUB_API" "hy2_ver" "${HY2_FALLBACK_TAGS[0]}" "hy2")
  clean=$(sanitize_release_tag "$ver" || true)
  [[ -n "$clean" ]] && ver="$clean"
  if [[ "$ver" != app/* ]]; then
    [[ "$ver" == v* ]] && ver="app/${ver}" || ver="app/v${ver}"
  fi
  is_hy2_release_tag "$ver" || ver="${HY2_FALLBACK_TAGS[0]}"
  try_tags=("$ver")
  for t in "${HY2_FALLBACK_TAGS[@]}"; do
    [[ "$t" == "$ver" ]] || try_tags+=("$t")
  done

  tmp=$(mktemp -d)
  if ! download_github_release "${tmp}/hy2" 2000000 "apernet/hysteria" "$asset_name" "${try_tags[@]}"; then
    rm -rf "$tmp"
    log_err "Hysteria2 下载失败"
    log_tip "手动下载 ${asset_name} → ${HY2_BIN}"
    die "请检查网络后重试"
  fi
  install -m 755 "${tmp}/hy2" "$HY2_BIN"
  rm -rf "$tmp"
  chmod +x "$HY2_BIN"
  log_ok "Hysteria2 已安装"
}

gen_hy2_cert() {
  local pool=("www.apple.com" "dl.google.com" "www.fastly.com" "gateway.icloud.com")
  local masq_host
  masq_host="${pool[$((RANDOM % ${#pool[@]}))]}"
  log_info "生成自签证书 + HTTPS 伪装回源 CN=${masq_host}"
  openssl req -x509 -nodes -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 \
    -days 3650 \
    -keyout "${HY2_DIR}/server.key" \
    -out "${HY2_DIR}/server.crt" \
    -subj "/CN=${masq_host}" \
    >/dev/null 2>&1
  chmod 600 "${HY2_DIR}/server.key" "${HY2_DIR}/server.crt"
  state_set "HY2_MASQ" "https://${masq_host}"
}

random_hop_range() {
  local main_port="${1:-0}"
  local span=2000 start end tries=0
  while (( tries < 40 )); do
    start=$(( PORT_HIGH_MIN + RANDOM % (PORT_HIGH_MAX - PORT_HIGH_MIN - span) ))
    end=$(( start + span - 1 ))
    if (( end > PORT_HIGH_MAX )); then
      end=$PORT_HIGH_MAX
      start=$(( end - span + 1 ))
    fi
    if (( main_port < start || main_port > end )); then
      echo "${start}-${end}"
      return 0
    fi
    tries=$((tries + 1))
  done
  echo "30000-32000"
}

fw_allow_udp_range() {
  local start="$1" end="$2" comment="${3:-vps_proxy_mgr_hy2_hop}"
  detect_firewall quiet
  case "$FW_BACKEND" in
    ufw)
      ufw allow "${start}:${end}/udp" comment "$comment" >/dev/null 2>&1 || true
      log_ok "UFW 已放行 UDP ${start}-${end}"
      ;;
    nft)
      nft list table inet vps_proxy_mgr &>/dev/null || nft add table inet vps_proxy_mgr 2>/dev/null || true
      nft list chain inet vps_proxy_mgr input &>/dev/null || \
        nft 'add chain inet vps_proxy_mgr input { type filter hook input priority -10; policy accept; }' 2>/dev/null || true
      nft add rule inet vps_proxy_mgr input udp dport "${start}-${end}" counter accept comment \""${comment}"\" 2>/dev/null || true
      log_ok "nftables 已放行 UDP ${start}-${end}"
      ;;
    iptables)
      if ! iptables -C INPUT -p udp --dport "${start}:${end}" -m comment --comment "$comment" -j ACCEPT 2>/dev/null; then
        iptables -I INPUT -p udp --dport "${start}:${end}" -m comment --comment "$comment" -j ACCEPT
      fi
      if command -v ip6tables &>/dev/null; then
        if ! ip6tables -C INPUT -p udp --dport "${start}:${end}" -m comment --comment "$comment" -j ACCEPT 2>/dev/null; then
          ip6tables -I INPUT -p udp --dport "${start}:${end}" -m comment --comment "$comment" -j ACCEPT 2>/dev/null || true
        fi
      fi
      log_ok "iptables 已放行 UDP ${start}-${end}"
      ;;
    *) log_warn "请手动放行 UDP ${start}-${end}" ;;
  esac
  local rec
  rec=$(state_get "FW_RULES")
  state_set "FW_RULES" "${rec}range:${start}-${end}/udp,"
}

fw_remove_udp_range() {
  local start="$1" end="$2" comment="${3:-vps_proxy_mgr_hy2_hop}"
  detect_firewall quiet
  case "$FW_BACKEND" in
    ufw)
      ufw delete allow "${start}:${end}/udp" >/dev/null 2>&1 || true
      ;;
    nft)
      local handles h
      handles=$(nft -a list chain inet vps_proxy_mgr input 2>/dev/null \
        | grep -E "udp dport ${start}-${end}|dport \\{ ${start}" \
        | grep -oE 'handle [0-9]+' | awk '{print $2}' || true)
      for h in $handles; do
        nft delete rule inet vps_proxy_mgr input handle "$h" 2>/dev/null || true
      done
      ;;
    iptables)
      while iptables -C INPUT -p udp --dport "${start}:${end}" -m comment --comment "$comment" -j ACCEPT 2>/dev/null; do
        iptables -D INPUT -p udp --dport "${start}:${end}" -m comment --comment "$comment" -j ACCEPT 2>/dev/null || break
      done
      if command -v ip6tables &>/dev/null; then
        while ip6tables -C INPUT -p udp --dport "${start}:${end}" -m comment --comment "$comment" -j ACCEPT 2>/dev/null; do
          ip6tables -D INPUT -p udp --dport "${start}:${end}" -m comment --comment "$comment" -j ACCEPT 2>/dev/null || break
        done
      fi
      ;;
  esac
}

setup_hy2_port_hop() {
  local main_port="$1" hop_start="$2" hop_end="$3"
  local cmt="vps_proxy_mgr_hy2_hop"
  if command -v iptables &>/dev/null; then
    while iptables -t nat -C PREROUTING -p udp --dport "${hop_start}:${hop_end}" -m comment --comment "$cmt" -j REDIRECT --to-ports "$main_port" 2>/dev/null; do
      iptables -t nat -D PREROUTING -p udp --dport "${hop_start}:${hop_end}" -m comment --comment "$cmt" -j REDIRECT --to-ports "$main_port" 2>/dev/null || break
    done
    iptables -t nat -A PREROUTING -p udp --dport "${hop_start}:${hop_end}" -m comment --comment "$cmt" -j REDIRECT --to-ports "$main_port"
  fi
  if command -v ip6tables &>/dev/null; then
    while ip6tables -t nat -C PREROUTING -p udp --dport "${hop_start}:${hop_end}" -m comment --comment "$cmt" -j REDIRECT --to-ports "$main_port" 2>/dev/null; do
      ip6tables -t nat -D PREROUTING -p udp --dport "${hop_start}:${hop_end}" -m comment --comment "$cmt" -j REDIRECT --to-ports "$main_port" 2>/dev/null || break
    done
    ip6tables -t nat -A PREROUTING -p udp --dport "${hop_start}:${hop_end}" -m comment --comment "$cmt" -j REDIRECT --to-ports "$main_port" 2>/dev/null || true
  fi
  if command -v netfilter-persistent &>/dev/null; then
    netfilter-persistent save >/dev/null 2>&1 || true
  fi
  fw_allow_udp_range "$hop_start" "$hop_end" "$cmt"
  state_set "HY2_HOP" "1"
  state_set "HY2_HOP_START" "$hop_start"
  state_set "HY2_HOP_END" "$hop_end"
  log_ok "端口跳跃已启用: UDP ${hop_start}-${hop_end} → ${main_port}"
}

remove_hy2_port_hop() {
  local main_port hop_start hop_end cmt="vps_proxy_mgr_hy2_hop"
  main_port=$(state_get "HY2_PORT")
  hop_start=$(state_get "HY2_HOP_START")
  hop_end=$(state_get "HY2_HOP_END")
  [[ -z "$hop_start" || -z "$hop_end" ]] && {
    state_set "HY2_HOP" "0"
    return 0
  }
  if command -v iptables &>/dev/null && [[ -n "$main_port" ]]; then
    while iptables -t nat -C PREROUTING -p udp --dport "${hop_start}:${hop_end}" -m comment --comment "$cmt" -j REDIRECT --to-ports "$main_port" 2>/dev/null; do
      iptables -t nat -D PREROUTING -p udp --dport "${hop_start}:${hop_end}" -m comment --comment "$cmt" -j REDIRECT --to-ports "$main_port" 2>/dev/null || break
    done
  fi
  if command -v ip6tables &>/dev/null && [[ -n "$main_port" ]]; then
    while ip6tables -t nat -C PREROUTING -p udp --dport "${hop_start}:${hop_end}" -m comment --comment "$cmt" -j REDIRECT --to-ports "$main_port" 2>/dev/null; do
      ip6tables -t nat -D PREROUTING -p udp --dport "${hop_start}:${hop_end}" -m comment --comment "$cmt" -j REDIRECT --to-ports "$main_port" 2>/dev/null || break
    done
  fi
  fw_remove_udp_range "$hop_start" "$hop_end" "$cmt" || true
  if command -v netfilter-persistent &>/dev/null; then
    netfilter-persistent save >/dev/null 2>&1 || true
  fi
  state_set "HY2_HOP" "0"
  state_set "HY2_HOP_START" ""
  state_set "HY2_HOP_END" ""
  log_ok "端口跳跃规则已移除"
}

write_hy2_config() {
  local port="$1"
  local password masq tier nic_mbps bw_up bw_down
  local sw_init sw_max cw_init cw_max streams
  local obfs_pass obfs_block=""
  password=$(state_get "HY2_PASSWORD")
  if [[ -z "$password" ]]; then
    password=$(rand_password 24)
    state_set "HY2_PASSWORD" "$password"
  fi
  masq=$(state_get "HY2_MASQ")
  [[ -z "$masq" ]] && masq="https://www.apple.com"

  obfs_pass=$(state_get "HY2_OBFS")
  if [[ -n "$obfs_pass" ]]; then
    obfs_block=$(cat <<OBFS
obfs:
  type: salamander
  salamander:
    password: "${obfs_pass}"
OBFS
)
  fi

  tier=$(mem_tier)
  nic_mbps=$(detect_nic_mbps)
  case "$tier" in
    small)
      sw_init=4194304; sw_max=8388608
      cw_init=10485760; cw_max=20971520
      streams=1024
      ;;
    medium)
      sw_init=8388608; sw_max=16777216
      cw_init=20971520; cw_max=41943040
      streams=2048
      ;;
    *)
      sw_init=16777216; sw_max=33554432
      cw_init=41943040; cw_max=83886080
      streams=4096
      ;;
  esac
  if (( nic_mbps >= 10000 )); then
    bw_up="10 gbps"; bw_down="10 gbps"
  elif (( nic_mbps >= 1000 )); then
    bw_up="1 gbps"; bw_down="1 gbps"
  elif (( nic_mbps >= 100 )); then
    bw_up="${nic_mbps} mbps"; bw_down="${nic_mbps} mbps"
  else
    bw_up="100 mbps"; bw_down="100 mbps"
  fi
  log_info "Hy2 档位=${tier} · 网卡≈${nic_mbps}Mbps · 带宽=${bw_up}"

  cat > "${HY2_DIR}/config.yaml" <<EOF
# Hysteria 2 — managed by vps_proxy_mgr
listen: :${port}

tls:
  cert: ${HY2_DIR}/server.crt
  key: ${HY2_DIR}/server.key

auth:
  type: password
  password: "${password}"

${obfs_block}

masquerade:
  type: proxy
  proxy:
    url: ${masq}
    rewriteHost: true

quic:
  initStreamReceiveWindow: ${sw_init}
  maxStreamReceiveWindow: ${sw_max}
  initConnReceiveWindow: ${cw_init}
  maxConnReceiveWindow: ${cw_max}
  maxIdleTimeout: 60s
  maxIncomingStreams: ${streams}
  disablePathMTUDiscovery: false

bandwidth:
  up: ${bw_up}
  down: ${bw_down}

ignoreClientBandwidth: true
udpIdleTimeout: 90s
EOF
  chmod 600 "${HY2_DIR}/config.yaml"
  state_set "HY2_PORT" "$port"
  state_set "HY2_TIER" "$tier"
  state_set "HY2_BW" "${bw_up}"
  log_ok "Hysteria2 配置已写入 ${HY2_DIR}/config.yaml"
}

write_hy2_systemd() {
  cat > "/etc/systemd/system/${HY2_SVC}" <<EOF
[Unit]
Description=VPS Proxy Manager - Hysteria2
Documentation=https://v2.hysteria.network/
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=root
CapabilityBoundingSet=CAP_NET_BIND_SERVICE CAP_NET_ADMIN
AmbientCapabilities=CAP_NET_BIND_SERVICE CAP_NET_ADMIN
NoNewPrivileges=true
ExecStart=${HY2_BIN} server -c ${HY2_DIR}/config.yaml
Restart=on-failure
RestartSec=3s
LimitNOFILE=1048576
LimitNPROC=65535
TasksMax=infinity
Environment=HYSTERIA_LOG_LEVEL=warn
StandardOutput=append:${LOG_DIR}/hy2-stdout.log
StandardError=append:${LOG_DIR}/hy2-stderr.log
ProtectSystem=full
ProtectHome=true
ReadWritePaths=${SANDBOX_ROOT}
PrivateTmp=true
TimeoutStopSec=10

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
  systemctl enable --now "$HY2_SVC"
  sleep 1
  if svc_active "$HY2_SVC"; then
    log_ok "Hysteria2 服务已启动 (${HY2_SVC})"
  else
    log_err "Hysteria2 启动失败，最近日志："
    journalctl -u "$HY2_SVC" -n 30 --no-pager || true
    die "请检查配置后重试"
  fi
}

install_hysteria2() {
  local t0 port hop_on="0" hop_range hop_start hop_end obfs_on="0" obfs_pass auto_pass
  t0=$(date +%s)
  ui_section "安装 Hysteria 2"
  log_info "QUIC / UDP · 随机高位端口 · 可选端口跳跃 / Salamander 混淆"
  ensure_sandbox
  install_deps

  if is_hy2_installed || svc_exists "$HY2_SVC"; then
    log_warn "已安装 Hysteria2"
    confirm "覆盖重装？" || return 0
    uninstall_hysteria2 || true
  fi

  port=$(pick_port "udp" "Hysteria2 主端口")

  echo
  log_info "抗封锁增强配置"
  if confirm "启用端口跳跃 Port Hopping？（推荐，抗 UDP 端口限速/QoS）"; then
    hop_on="1"
    hop_range=$(random_hop_range "$port")
    hop_range=$(ask "跳跃端口段 start-end" "$hop_range")
    if [[ "$hop_range" =~ ^([0-9]+)-([0-9]+)$ ]]; then
      hop_start="${BASH_REMATCH[1]}"
      hop_end="${BASH_REMATCH[2]}"
      if (( hop_start >= hop_end || hop_start < 1 || hop_end > 65535 )); then
        log_warn "端口段无效，已关闭跳跃"
        hop_on="0"
      elif (( port >= hop_start && port <= hop_end )); then
        log_warn "主端口 ${port} 落在跳跃段内，已关闭跳跃"
        hop_on="0"
      fi
    else
      log_warn "格式应为 30000-32000，已关闭跳跃"
      hop_on="0"
    fi
  fi

  auto_pass=$(rand_password 16)
  obfs_pass=$(ask "Salamander 混淆：输入密码启用、输入 g 生成随机(${auto_pass})、回车跳过" "")
  if [[ "${obfs_pass,,}" == "g" || "${obfs_pass,,}" == "gen" || "${obfs_pass,,}" == "y" ]]; then
    obfs_pass="$auto_pass"
  fi
  if [[ -n "$obfs_pass" ]]; then
    obfs_on="1"
    state_set "HY2_OBFS" "$obfs_pass"
    log_ok "已启用 Salamander 混淆"
  else
    state_set "HY2_OBFS" ""
    log_tip "未启用 Salamander 混淆（纯 QUIC TLS）"
  fi

  install_hy2_binary
  gen_hy2_cert
  write_hy2_config "$port"
  fw_allow "$port" "udp" "vps_proxy_mgr_hy2"

  if [[ "$hop_on" == "1" ]]; then
    setup_hy2_port_hop "$port" "$hop_start" "$hop_end"
  else
    state_set "HY2_HOP" "0"
    state_set "HY2_HOP_START" ""
    state_set "HY2_HOP_END" ""
  fi

  ensure_tg_accel
  write_hy2_systemd

  state_set "HY2_INSTALLED" "1"
  echo
  log_ok "Hysteria2 完成 · 主端口 UDP ${C_GREEN}${port}${C_RESET} · 耗时 $(( $(date +%s) - t0 ))s"
  [[ "$hop_on" == "1" ]] && log_ok "端口跳跃 ${hop_start}-${hop_end} → ${port}"
  [[ "$obfs_on" == "1" ]] && log_ok "Salamander 混淆已开启"
  show_hy2_link
}

uninstall_hysteria2() {
  log_step "卸载 Hysteria2"
  local port
  port=$(state_get "HY2_PORT")
  remove_hy2_port_hop || true
  if svc_exists "$HY2_SVC"; then
    systemctl stop "$HY2_SVC" 2>/dev/null || true
    systemctl disable "$HY2_SVC" 2>/dev/null || true
    rm -f "/etc/systemd/system/${HY2_SVC}"
    systemctl daemon-reload
  fi
  [[ -n "$port" ]] && fw_remove "$port" "udp" "vps_proxy_mgr_hy2" || true
  rm -f "$HY2_BIN"
  rm -rf "$HY2_DIR"
  state_set "HY2_INSTALLED" "0"
  state_set "HY2_PORT" ""
  state_set "HY2_PASSWORD" ""
  state_set "HY2_MASQ" ""
  state_set "HY2_TIER" ""
  state_set "HY2_BW" ""
  state_set "HY2_OBFS" ""
  state_set "HY2_HOP" "0"
  state_set "HY2_HOP_START" ""
  state_set "HY2_HOP_END" ""
  cleanup_tg_if_idle
  log_ok "Hysteria2 已彻底卸载"
}

#-------------------------------------------------------------------------------
#  Telegram 分流参考资料
#-------------------------------------------------------------------------------
write_tg_cidr_hint() {
  local f="${OPT_DIR}/telegram_cidrs.txt"
  mkdir -p "$OPT_DIR"
  {
    echo "# Telegram Official CIDRs"
    printf '%s\n' "${TG_CIDRS[@]}"
  } > "$f"
  cat > "${OPT_DIR}/README-TG.txt" <<EOF
Telegram 加速资料（随协议静默生成）
====================================
1. 已应用 BBR + fq 与 UDP/QUIC 缓冲区优化（${SYSCTL_FILE}）。
2. 客户端建议将 telegram.org / t.me / td.telegram.org / telegra.ph 及 ${f} 网段走代理。
3. VLESS+WS / XHTTP + Cloudflare 客户端端口必须与源站端口一致，Host/SNI 填域名。
4. 全部协议卸载后，上述文件与 sysctl 片段会自动清理。
EOF
}

#-------------------------------------------------------------------------------
#  客户端链接与二维码
#-------------------------------------------------------------------------------
urlencode() {
  local s="$1"
  if command -v jq &>/dev/null; then
    jq -rn --arg s "$s" '$s|@uri' 2>/dev/null && return 0
  fi
  local i c out="" hex
  local LC_ALL=C
  for (( i=0; i<${#s}; i++ )); do
    c="${s:i:1}"
    case "$c" in
      [a-zA-Z0-9.~_-]) out+="$c" ;;
      *)
        printf -v hex '%%%02X' "'${c}"
        out+="${hex}"
        ;;
    esac
  done
  echo "$out"
}

build_vless_link() {
  local ip host uuid port pub sni short_id fp name tag
  ip="${1:-}"
  [[ -z "$ip" ]] && ip=$(get_public_ip)
  host=$(format_host_for_uri "$ip")
  uuid=$(state_get "XRAY_UUID")
  port=$(state_get "XRAY_PORT")
  pub=$(state_get "XRAY_PUBKEY")
  sni=$(state_get "XRAY_SNI")
  short_id=$(state_get "XRAY_SHORTID")
  fp=$(state_get "XRAY_FP")
  [[ -z "$fp" ]] && fp="chrome"
  if is_ipv6 "$ip"; then
    tag="REALITY-IPv6-${sni}"
  else
    tag="REALITY-IPv4-${sni}"
  fi
  name=$(urlencode "$tag")
  echo "vless://${uuid}@${host}:${port}?encryption=none&flow=xtls-rprx-vision&security=reality&sni=${sni}&fp=${fp}&pbk=${pub}&sid=${short_id}&type=tcp#${name}"
}

build_reality_xhttp_link() {
  local ip host uuid port pub sni short_id fp path mode enc_path enc_mode name tag
  ip="${1:-}"
  [[ -z "$ip" ]] && ip=$(get_public_ip)
  host=$(format_host_for_uri "$ip")
  uuid=$(state_get "XRAY_UUID")
  port=$(state_get "XRAY_RXH_PORT")
  pub=$(state_get "XRAY_RXH_PUBKEY")
  sni=$(state_get "XRAY_RXH_SNI")
  short_id=$(state_get "XRAY_RXH_SHORTID")
  fp=$(state_get "XRAY_RXH_FP")
  path=$(state_get "XRAY_RXH_PATH")
  mode=$(state_get "XRAY_RXH_MODE")
  [[ -z "$fp" ]] && fp="chrome"
  [[ -z "$mode" ]] && mode="auto"
  enc_path=$(urlencode "$path")
  enc_mode=$(urlencode "$mode")
  if is_ipv6 "$ip"; then
    tag="XHTTP-REALITY-IPv6-${sni}"
  else
    tag="XHTTP-REALITY-IPv4-${sni}"
  fi
  name=$(urlencode "$tag")
  echo "vless://${uuid}@${host}:${port}?encryption=none&security=reality&sni=${sni}&fp=${fp}&pbk=${pub}&sid=${short_id}&type=xhttp&path=${enc_path}&mode=${enc_mode}#${name}"
}

build_hy2_link() {
  local ip host port pass name tag qs obfs hop_s hop_e
  ip="${1:-}"
  [[ -z "$ip" ]] && ip=$(get_public_ip)
  host=$(format_host_for_uri "$ip")
  port=$(state_get "HY2_PORT")
  pass=$(state_get "HY2_PASSWORD")
  obfs=$(state_get "HY2_OBFS")
  hop_s=$(state_get "HY2_HOP_START")
  hop_e=$(state_get "HY2_HOP_END")
  if is_ipv6 "$ip"; then
    tag="Hy2-IPv6"
  else
    tag="Hy2-IPv4"
  fi
  qs="insecure=1&sni=www.apple.com"
  if [[ "$(state_get HY2_HOP)" == "1" && -n "$hop_s" && -n "$hop_e" ]]; then
    qs+="&mport=${hop_s}-${hop_e}"
    tag="${tag}-hop"
  fi
  if [[ -n "$obfs" ]]; then
    qs+="&obfs=salamander&obfs-password=$(urlencode "$obfs")"
    tag="${tag}-obfs"
  fi
  name=$(urlencode "$tag")
  echo "hysteria2://${pass}@${host}:${port}?${qs}#${name}"
}

build_ws_link() {
  local addr host_hdr path port uuid name enc_path enc_host h mode
  addr="${1:-}"
  mode="${2:-cf}"
  host_hdr=$(state_get "XRAY_WS_HOST")
  path=$(state_get "XRAY_WS_PATH")
  port=$(state_get "XRAY_WS_PORT")
  uuid=$(state_get "XRAY_UUID")
  [[ -z "$addr" ]] && addr="$host_hdr"
  [[ -n "$host_hdr" && -n "$path" && -n "$uuid" ]] || die "VLESS+WS 状态不完整，无法生成链接"
  if [[ -z "$port" || ! "$port" =~ ^[0-9]+$ || "$port" -lt 1 || "$port" -gt 65535 ]]; then
    die "XRAY_WS_PORT 无效（${port:-空}），请重装 VLESS+WS 或检查 state.env"
  fi
  enc_path=$(urlencode "${path}%3Fed%3D2048")
  enc_host=$(urlencode "$host_hdr")
  h=$(format_host_for_uri "$addr")
  if [[ "$mode" == "direct" ]]; then
    name=$(urlencode "VLESS-WS-direct")
    echo "vless://${uuid}@${h}:${port}?encryption=none&security=tls&type=ws&host=${enc_host}&path=${enc_path}&sni=${enc_host}&fp=chrome&allowInsecure=1#${name}"
  else
    name=$(urlencode "VLESS-WS-CF")
    echo "vless://${uuid}@${h}:${port}?encryption=none&security=tls&type=ws&host=${enc_host}&path=${enc_path}&sni=${enc_host}&fp=chrome#${name}"
  fi
}

build_xhttp_link() {
  local addr host_hdr path mode port uuid name enc_path enc_host enc_mode h req_mode
  addr="${1:-}"
  req_mode="${2:-cf}"
  host_hdr=$(state_get "XRAY_XHTTP_HOST")
  path=$(state_get "XRAY_XHTTP_PATH")
  mode=$(state_get "XRAY_XHTTP_MODE")
  port=$(state_get "XRAY_XHTTP_PORT")
  uuid=$(state_get "XRAY_UUID")
  [[ -z "$mode" ]] && mode="auto"
  [[ -z "$addr" ]] && addr="$host_hdr"
  [[ -n "$host_hdr" && -n "$path" && -n "$uuid" ]] || die "VLESS+XHTTP 状态不完整，无法生成链接"
  if [[ -z "$port" || ! "$port" =~ ^[0-9]+$ || "$port" -lt 1 || "$port" -gt 65535 ]]; then
    die "XRAY_XHTTP_PORT 无效（${port:-空}），请重装 VLESS+XHTTP 或检查 state.env"
  fi
  enc_path=$(urlencode "$path")
  enc_host=$(urlencode "$host_hdr")
  enc_mode=$(urlencode "$mode")
  h=$(format_host_for_uri "$addr")
  if [[ "$req_mode" == "direct" ]]; then
    name=$(urlencode "VLESS-XHTTP-direct")
    echo "vless://${uuid}@${h}:${port}?encryption=none&security=tls&type=xhttp&host=${enc_host}&path=${enc_path}&mode=${enc_mode}&sni=${enc_host}&fp=chrome&allowInsecure=1#${name}"
  else
    name=$(urlencode "VLESS-XHTTP-CF")
    echo "vless://${uuid}@${h}:${port}?encryption=none&security=tls&type=xhttp&host=${enc_host}&path=${enc_path}&mode=${enc_mode}&sni=${enc_host}&fp=chrome#${name}"
  fi
}

print_qr() {
  local content="$1" title="${2:-QR}"
  if command -v qrencode &>/dev/null; then
    echo -e "  ${C_DIM}--- ${title} 二维码 ---${C_RESET}"
    qrencode -t ANSIUTF8 "$content" 2>/dev/null || qrencode -t UTF8 "$content" 2>/dev/null || true
  else
    log_warn "未安装 qrencode，跳过二维码（apt install qrencode）"
  fi
}

show_xray_link() {
  is_reality_installed || return 0
  local ip6 ip4 link_primary link_v4
  ip6=$(get_public_ipv6 2>/dev/null || true)
  ip4=$(get_public_ipv4 2>/dev/null || true)
  if is_ipv6 "$ip6"; then
    link_primary=$(build_vless_link "$ip6")
  else
    link_primary=$(build_vless_link "${ip4:-$(get_public_ip)}")
  fi
  ui_section "REALITY-Vision"
  print_address_summary
  emit_line "端口" "${C_GREEN}$(state_get XRAY_PORT)${C_RESET} ${C_DIM}(flow=xtls-rprx-vision)${C_RESET}"
  emit_line "UUID" "$(state_get XRAY_UUID)"
  emit_line "SNI" "${C_GREEN}$(state_get XRAY_SNI)${C_RESET}"
  emit_line "指纹/路径" "fp=$(state_get XRAY_FP) · spiderX=$(state_get XRAY_SPIDERX)"
  emit_line "公钥 PBK" "$(state_get XRAY_PUBKEY)"
  emit_line "短ID SID" "$(state_get XRAY_SHORTID)"
  hr
  emit_link_block "REALITY 导入链接" "$link_primary"
  if is_ipv6 "$ip6" && is_ipv4 "$ip4"; then
    link_v4=$(build_vless_link "$ip4")
    emit_link_block "REALITY IPv4 备用" "$link_v4"
  fi
}

show_reality_xhttp_link() {
  is_rxh_installed || return 0
  local ip6 ip4 link_primary link_v4
  ip6=$(get_public_ipv6 2>/dev/null || true)
  ip4=$(get_public_ipv4 2>/dev/null || true)
  if is_ipv6 "$ip6"; then
    link_primary=$(build_reality_xhttp_link "$ip6")
  else
    link_primary=$(build_reality_xhttp_link "${ip4:-$(get_public_ip)}")
  fi
  ui_section "VLESS + XHTTP + REALITY（免域名）"
  print_address_summary
  emit_line "端口" "${C_GREEN}$(state_get XRAY_RXH_PORT)${C_RESET} ${C_DIM}(type=xhttp · mode=$(state_get XRAY_RXH_MODE))${C_RESET}"
  emit_line "UUID" "$(state_get XRAY_UUID)"
  emit_line "稳定 SNI" "${C_GREEN}$(state_get XRAY_RXH_SNI)${C_RESET}"
  emit_line "路径 Path" "$(state_get XRAY_RXH_PATH)"
  emit_line "指纹/路径" "fp=$(state_get XRAY_RXH_FP) · spiderX=$(state_get XRAY_RXH_SPIDERX)"
  emit_line "公钥 PBK" "$(state_get XRAY_RXH_PUBKEY)"
  emit_line "短ID SID" "$(state_get XRAY_RXH_SHORTID)"
  hr
  emit_link_block "XHTTP-REALITY 导入链接" "$link_primary"
  if is_ipv6 "$ip6" && is_ipv4 "$ip4"; then
    link_v4=$(build_reality_xhttp_link "$ip4")
    emit_link_block "XHTTP-REALITY IPv4 备用" "$link_v4"
  fi
}

show_hy2_link() {
  is_hy2_installed || return 0
  local ip6 ip4 link_primary link_v4
  ip6=$(get_public_ipv6 2>/dev/null || true)
  ip4=$(get_public_ipv4 2>/dev/null || true)
  if is_ipv6 "$ip6"; then
    link_primary=$(build_hy2_link "$ip6")
  else
    link_primary=$(build_hy2_link "${ip4:-$(get_public_ip)}")
  fi
  ui_section "Hysteria 2"
  print_address_summary
  emit_line "主端口" "${C_GREEN}$(state_get HY2_PORT)/UDP${C_RESET}"
  if [[ "$(state_get HY2_HOP)" == "1" ]]; then
    emit_line "端口跳跃" "${C_GREEN}$(state_get HY2_HOP_START)-$(state_get HY2_HOP_END)${C_RESET} → $(state_get HY2_PORT)"
  else
    emit_line "端口跳跃" "未启用"
  fi
  emit_line "密码" "$(state_get HY2_PASSWORD)"
  if [[ -n "$(state_get HY2_OBFS)" ]]; then
    emit_line "混淆 obfs" "${C_GREEN}salamander${C_RESET} · $(state_get HY2_OBFS)"
  else
    emit_line "混淆 obfs" "未启用"
  fi
  emit_line "伪装回源" "$(state_get HY2_MASQ)"
  local _tier _bw
  _tier=$(state_get "HY2_TIER"); _bw=$(state_get "HY2_BW")
  [[ -n "$_tier" ]] && emit_line "性能档位" "${_tier} · ${_bw:-auto}"
  hr
  emit_link_block "Hysteria2 导入链接" "${link_primary%%#*}"
  if is_ipv6 "$ip6" && is_ipv4 "$ip4"; then
    link_v4=$(build_hy2_link "$ip4")
    emit_link_block "Hysteria2 IPv4 备用" "${link_v4%%#*}"
  fi
}

show_ws_link() {
  is_ws_installed || return 0
  local host path port uuid link_cf link_direct ip4 tip4 tip6
  host=$(state_get "XRAY_WS_HOST")
  path=$(state_get "XRAY_WS_PATH")
  port=$(state_get "XRAY_WS_PORT")
  uuid=$(state_get "XRAY_UUID")
  ip4=$(get_public_ipv4 2>/dev/null || true)
  link_cf=$(build_ws_link "$host")
  link_direct=$(build_ws_link "${ip4:-$host}" "direct")
  ui_section "VLESS + WebSocket (CF Full)"
  tip4=$(get_public_ipv4 2>/dev/null || true)
  tip6=$(get_public_ipv6 2>/dev/null || true)
  emit_line "UUID" "$uuid"
  emit_line "源站监听" "https :${port}${path} (ed=2048)"
  emit_line "链接端口" "${C_GREEN}${port}${C_RESET}（与源站端口一致）"
  emit_line "Host/SNI" "$host"
  emit_line "CF 策略" "橙云 + SSL=Full + 放行 ${port}/tcp"
  if [[ "$port" != "443" ]]; then
    emit_line "端口提示" "当前端口=${port} 非 443；客户端改 443 会 521（除非 Origin Rule→${port}）"
  fi
  [[ -n "$tip4" ]] && emit_line "DNS A" "$tip4"
  [[ -n "$tip6" ]] && emit_line "DNS AAAA" "$tip6"
  hr
  emit_link_block "VLESS-WS-CF" "$link_cf"
  emit_link_block "VLESS-WS-direct(调试)" "$link_direct"
}

show_xhttp_link() {
  is_xhttp_installed || return 0
  local host path mode port uuid link_cf link_direct ip4 tip4 tip6
  host=$(state_get "XRAY_XHTTP_HOST")
  path=$(state_get "XRAY_XHTTP_PATH")
  mode=$(state_get "XRAY_XHTTP_MODE")
  port=$(state_get "XRAY_XHTTP_PORT")
  uuid=$(state_get "XRAY_UUID")
  [[ -z "$mode" ]] && mode="auto"
  ip4=$(get_public_ipv4 2>/dev/null || true)
  link_cf=$(build_xhttp_link "$host")
  link_direct=$(build_xhttp_link "${ip4:-$host}" "direct")
  ui_section "VLESS + XHTTP (CF Full)"
  tip4=$(get_public_ipv4 2>/dev/null || true)
  tip6=$(get_public_ipv6 2>/dev/null || true)
  emit_line "UUID" "$uuid"
  emit_line "源站监听" "https :${port}${path} (mode=${mode})"
  emit_line "链接端口" "${C_GREEN}${port}${C_RESET}（与源站端口一致）"
  emit_line "Host/SNI" "$host"
  emit_line "客户端要求" "需支持 XHTTP 的新版 Xray 内核客户端"
  emit_line "CF 策略" "橙云 + SSL=Full + 放行 ${port}/tcp"
  if [[ "$port" != "443" ]]; then
    emit_line "端口提示" "当前端口=${port} 非 443；客户端改 443 会 521（除非 Origin Rule→${port}）"
  fi
  [[ -n "$tip4" ]] && emit_line "DNS A" "$tip4"
  [[ -n "$tip6" ]] && emit_line "DNS AAAA" "$tip6"
  hr
  emit_link_block "VLESS-XHTTP-CF" "$link_cf"
  emit_link_block "VLESS-XHTTP-direct(调试)" "$link_direct"
}

show_all_links() {
  local any=0
  is_reality_installed && any=1
  is_rxh_installed && any=1
  is_ws_installed && any=1
  is_xhttp_installed && any=1
  is_hy2_installed && any=1
  if [[ $any -eq 0 ]]; then
    ui_section "节点链接"
    log_warn "尚未安装任何协议"
    return 0
  fi
  share_write_header
  show_xray_link
  show_reality_xhttp_link
  show_ws_link
  show_xhttp_link
  show_hy2_link
  share_flush_notice
}

#-------------------------------------------------------------------------------
#  诊断与服务管理
#-------------------------------------------------------------------------------
run_diagnose() {
  ui_section "系统与连通诊断"
  svc_active "$XRAY_SVC" 2>/dev/null && log_ok "Xray 服务运行中" || log_info "Xray 服务未运行"
  svc_active "$HY2_SVC" 2>/dev/null && log_ok "Hysteria2 服务运行中" || log_info "Hysteria2 服务未运行"
  local cc qdisc
  cc=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo "unknown")
  qdisc=$(sysctl -n net.core.default_qdisc 2>/dev/null || echo "unknown")
  log_info "拥塞控制: ${C_GREEN}${cc}${C_RESET} · 队列调度: ${C_GREEN}${qdisc}${C_RESET} · 内存档位: $(mem_tier)"
  if command -v ss &>/dev/null; then
    ss -lntup 2>/dev/null | grep -E 'vps_xray|vps_hysteria' | awk '{printf "    %-5s %s\n", $1, $5}' || true
  fi
  if is_reality_installed; then
    local rs
    rs=$(state_get XRAY_SNI)
    if probe_sni_tls "$rs" 1 >/dev/null 2>&1; then
      log_ok "REALITY SNI (${rs}) TLS 握手正常"
    else
      log_warn "REALITY SNI (${rs}) 当前握手异常，建议重装时刷新 SNI"
    fi
  fi
  if is_rxh_installed; then
    local rxhs
    rxhs=$(state_get XRAY_RXH_SNI)
    if probe_sni_tls "$rxhs" 1 >/dev/null 2>&1; then
      log_ok "XHTTP-REALITY SNI (${rxhs}) TLS 握手正常 · mode=$(state_get XRAY_RXH_MODE)"
    else
      log_warn "XHTTP-REALITY SNI (${rxhs}) 当前握手异常，建议重装时刷新 SNI"
    fi
  fi
  if is_ws_installed; then
    local wp
    wp=$(state_get XRAY_WS_PORT)
    if _is_cf_https_port "$wp"; then
      log_ok "WS :${wp} 属于 CF HTTPS 回源端口列表"
    else
      log_err "WS :${wp} 不在 CF HTTPS 列表"
    fi
  fi
  if is_xhttp_installed; then
    local xp xm
    xp=$(state_get XRAY_XHTTP_PORT)
    xm=$(state_get XRAY_XHTTP_MODE)
    if _is_cf_https_port "$xp"; then
      log_ok "XHTTP :${xp} (mode=${xm:-auto}) 属于 CF HTTPS 回源端口列表"
    else
      log_err "XHTTP :${xp} 不在 CF HTTPS 列表"
    fi
  fi
  is_hy2_installed && log_ok "Hy2 :$(state_get HY2_PORT)/udp · hop=$(state_get HY2_HOP) · obfs=$( [[ -n "$(state_get HY2_OBFS)" ]] && echo on || echo off )"
  [[ -f "$SHARE_LINKS" ]] && log_tip "已保存链接文件: cat ${SHARE_LINKS}"
}

service_menu() {
  while true; do
    ui_section "服务管理"
    echo -e "  ${C_WHITE}[1]${C_RESET} 重启全部已装服务    ${C_WHITE}[2]${C_RESET} 停止全部服务"
    echo -e "  ${C_WHITE}[3]${C_RESET} 查看 systemctl 状态    ${C_WHITE}[4]${C_RESET} 仅重启 Xray"
    echo -e "  ${C_WHITE}[5]${C_RESET} 仅重启 Hysteria2     ${C_WHITE}[6]${C_RESET} 连通与性能诊断"
    echo -e "  ${C_WHITE}[7]${C_RESET} 查看最近错误日志      ${C_WHITE}[0]${C_RESET} 返回主菜单"
    echo
    local c
    c=$(ask "选择" "0")
    case "$c" in
      1)
        svc_exists "$XRAY_SVC" && systemctl restart "$XRAY_SVC" && log_ok "Xray 已重启" || true
        svc_exists "$HY2_SVC" && systemctl restart "$HY2_SVC" && log_ok "Hy2 已重启" || true
        ;;
      2)
        svc_exists "$XRAY_SVC" && systemctl stop "$XRAY_SVC" && log_ok "Xray 已停止" || true
        svc_exists "$HY2_SVC" && systemctl stop "$HY2_SVC" && log_ok "Hy2 已停止" || true
        ;;
      3)
        svc_exists "$XRAY_SVC" && systemctl --no-pager -l status "$XRAY_SVC" || true
        svc_exists "$HY2_SVC" && systemctl --no-pager -l status "$HY2_SVC" || true
        ;;
      4) systemctl restart "$XRAY_SVC" && log_ok "Xray 已重启" || log_err "失败" ;;
      5) systemctl restart "$HY2_SVC" && log_ok "Hy2 已重启" || log_err "失败" ;;
      6) run_diagnose ;;
      7)
        echo
        [[ -f "${LOG_DIR}/xray-error.log" ]] && { log_info "xray-error (尾部):"; tail -n 30 "${LOG_DIR}/xray-error.log" 2>/dev/null | sed 's/^/    /' || true; }
        journalctl -u "$XRAY_SVC" -u "$HY2_SVC" -n 40 --no-pager 2>/dev/null | sed 's/^/    /' || true
        ;;
      0) return 0 ;;
      *) log_warn "请输入 0–7" ;;
    esac
    echo
  done
}

#-------------------------------------------------------------------------------
#  协议状态与多选菜单
#-------------------------------------------------------------------------------
parse_multi_choice() {
  local raw="$1" allow="$2"
  local out=() seen="|" i d
  raw=$(echo "${raw:-}" | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]')
  [[ -z "$raw" ]] && return 1
  if [[ "$raw" == "a" || "$raw" == "all" || "$raw" == "*" ]]; then
    for (( i=0; i<${#allow}; i++ )); do
      out+=("${allow:i:1}")
    done
    printf '%s\n' "${out[*]}"
    return 0
  fi
  raw="${raw//,/}"
  [[ "$raw" =~ ^[0-9]+$ ]] || return 1
  for (( i=0; i<${#raw}; i++ )); do
    d="${raw:i:1}"
    [[ "$allow" == *"$d"* ]] || return 1
    if [[ "$seen" != *"|${d}|"* ]]; then
      out+=("$d")
      seen+="${d}|"
    fi
  done
  [[ ${#out[@]} -gt 0 ]] || return 1
  printf '%s\n' "${out[*]}"
}

menu_install() {
  local raw picks p t0 names=""
  ui_section "安装协议（可多选）"
  printf "  ${C_WHITE}[1]${C_RESET} REALITY-Vision      %b%b\n" "$(status_label xray)" "$(status_extra xray)"
  printf "  ${C_WHITE}[2]${C_RESET} Hysteria 2          %b%b\n" "$(status_label hy2)" "$(status_extra hy2)"
  printf "  ${C_WHITE}[3]${C_RESET} VLESS-WS (CF)       %b%b\n" "$(status_label ws)" "$(status_extra ws)"
  printf "  ${C_WHITE}[4]${C_RESET} VLESS-XHTTP (CF)    %b%b\n" "$(status_label xhttp)" "$(status_extra xhttp)"
  printf "  ${C_WHITE}[5]${C_RESET} XHTTP-REALITY(直连) %b%b\n" "$(status_label rxh)" "$(status_extra rxh)"
  echo -e "  ${C_DIM}输入如 1 / 15 / a 全选 / 0 返回${C_RESET}"
  echo
  raw=$(ask "选择要安装的编号" "")
  [[ -z "$raw" || "$raw" == "0" ]] && { log_info "已取消"; return 0; }
  if ! picks=$(parse_multi_choice "$raw" "12345"); then
    log_warn "输入 1–5，多选如 15 或 a"
    return 0
  fi
  for p in $picks; do
    case "$p" in
      1) names+="REALITY " ;;
      2) names+="Hy2 " ;;
      3) names+="VLESS-WS " ;;
      4) names+="VLESS-XHTTP " ;;
      5) names+="XHTTP-REALITY " ;;
    esac
  done
  log_ok "即将安装: ${names}"
  share_write_header
  t0=$(date +%s)
  for p in $picks; do
    case "$p" in
      1) install_reality ;;
      2) install_hysteria2 ;;
      3) install_vless_ws ;;
      4) install_vless_xhttp ;;
      5) install_reality_xhttp ;;
    esac
  done
  echo
  log_ok "全部所选任务完成 · 总耗时 $(( $(date +%s) - t0 ))s"
  share_flush_notice
}

menu_uninstall() {
  local ids=() labels=() allow="" i=0 names="" raw picks p idx
  ui_section "卸载协议"
  if is_reality_installed; then
    i=$((i + 1)); ids+=("reality"); labels+=("REALITY"); allow+="$i"
    printf "  ${C_WHITE}[%d]${C_RESET} REALITY-Vision      %b\n" "$i" "$(status_label xray)"
  fi
  if is_rxh_installed; then
    i=$((i + 1)); ids+=("rxh"); labels+=("XHTTP-REALITY"); allow+="$i"
    printf "  ${C_WHITE}[%d]${C_RESET} XHTTP-REALITY(直连) %b\n" "$i" "$(status_label rxh)"
  fi
  if is_hy2_installed; then
    i=$((i + 1)); ids+=("hy2"); labels+=("Hy2"); allow+="$i"
    printf "  ${C_WHITE}[%d]${C_RESET} Hysteria 2          %b\n" "$i" "$(status_label hy2)"
  fi
  if is_ws_installed; then
    i=$((i + 1)); ids+=("ws"); labels+=("VLESS-WS"); allow+="$i"
    printf "  ${C_WHITE}[%d]${C_RESET} VLESS-WS (CF)       %b\n" "$i" "$(status_label ws)"
  fi
  if is_xhttp_installed; then
    i=$((i + 1)); ids+=("xhttp"); labels+=("VLESS-XHTTP"); allow+="$i"
    printf "  ${C_WHITE}[%d]${C_RESET} VLESS-XHTTP (CF)    %b\n" "$i" "$(status_label xhttp)"
  fi
  if [[ $i -eq 0 ]]; then
    echo
    log_warn "当前没有已安装的协议"
    return 0
  fi
  hr
  echo -e "  ${C_DIM}多选编号 · 全选 ${C_CYAN}a${C_DIM} · 返回 ${C_CYAN}0${C_RESET}"
  echo
  raw=$(ask "要卸载哪些" "")
  [[ -z "$raw" || "$raw" == "0" ]] && { log_info "已取消"; return 0; }
  if ! picks=$(parse_multi_choice "$raw" "$allow"); then
    log_warn "只能选择上面列出的编号"
    return 0
  fi
  for p in $picks; do
    idx=$((p - 1))
    names+="${labels[idx]} "
  done
  confirm "确认卸载 ${C_BOLD}${names}${C_RESET}？" || { log_info "已取消"; return 0; }
  for p in $picks; do
    idx=$((p - 1))
    case "${ids[idx]}" in
      reality) uninstall_reality || true ;;
      rxh)     uninstall_reality_xhttp || true ;;
      hy2)     uninstall_hysteria2 || true ;;
      ws)      uninstall_vless_ws || true ;;
      xhttp)   uninstall_vless_xhttp || true ;;
    esac
  done
  if ! any_protocol_installed; then
    purge_all_script_artifacts
    log_ok "已全部卸载并清理脚本残留"
  else
    refresh_share_file 2>/dev/null || true
    log_ok "卸载完成 · 已刷新分享文件"
  fi
}

#-------------------------------------------------------------------------------
#  主菜单与命令行入口
#-------------------------------------------------------------------------------
print_banner() {
  clear 2>/dev/null || true
  echo
  echo -e "  ${C_CYAN}╔════════════════════════════════════════╗${C_RESET}"
  echo -e "  ${C_CYAN}║${C_RESET}  ${C_BOLD}Proxy Manager${C_RESET} ${C_DIM}v${SCRIPT_VERSION}${C_RESET}   ${C_DIM}Debian 11/12/13${C_RESET}   ${C_CYAN}║${C_RESET}"
  echo -e "  ${C_CYAN}╚════════════════════════════════════════╝${C_RESET}"
  printf "  ${C_DIM}REALITY       ${C_RESET} %b%b\n" "$(status_label xray)" "$(status_extra xray)"
  printf "  ${C_DIM}XHTTP-REALITY ${C_RESET} %b%b\n" "$(status_label rxh)" "$(status_extra rxh)"
  printf "  ${C_DIM}VLESS-WS      ${C_RESET} %b%b\n" "$(status_label ws)" "$(status_extra ws)"
  printf "  ${C_DIM}VLESS-XHTTP   ${C_RESET} %b%b\n" "$(status_label xhttp)" "$(status_extra xhttp)"
  printf "  ${C_DIM}Hy2           ${C_RESET} %b%b\n" "$(status_label hy2)" "$(status_extra hy2)"
  hr
  echo -e "  ${C_WHITE}[1]${C_RESET} 安装协议   ${C_WHITE}[2]${C_RESET} 卸载协议   ${C_WHITE}[3]${C_RESET} 查看节点"
  echo -e "  ${C_WHITE}[4]${C_RESET} 服务管理   ${C_WHITE}[5]${C_RESET} 连通诊断   ${C_WHITE}[0]${C_RESET} 退出"
  echo
}

main_loop() {
  while true; do
    print_banner
    local choice
    choice=$(ask "请选择" "")
    echo
    case "$choice" in
      1)  menu_install ;;
      2)  menu_uninstall ;;
      3)  show_all_links ;;
      4)  service_menu ;;
      5)  run_diagnose ;;
      0|q|Q)
        echo
        log_info "再见"
        exit 0
        ;;
      *)
        log_warn "请输入 0–5"
        ;;
    esac
    pause_return
  done
}

usage() {
  cat <<EOF
用法: sudo $0 [选项]

  (无参数)      打开交互式主菜单
  -h, --help    显示帮助信息
  -v, --version 显示脚本版本
  --status      打印各组件状态
  --diagnose    执行连通性与传输参数诊断
  --links       打印节点链接与二维码并写入文件

节点链接保存路径:
  ${SHARE_LINKS} (chmod 600)
EOF
}

print_status_once() {
  echo "REALITY       : $(status_label xray | sed 's/\x1b\[[0-9;]*m//g')$(status_extra xray | sed 's/\x1b\[[0-9;]*m//g')"
  echo "XHTTP-REALITY : $(status_label rxh | sed 's/\x1b\[[0-9;]*m//g')$(status_extra rxh | sed 's/\x1b\[[0-9;]*m//g')"
  echo "VLESS+WS      : $(status_label ws | sed 's/\x1b\[[0-9;]*m//g')$(status_extra ws | sed 's/\x1b\[[0-9;]*m//g')"
  echo "VLESS+XHTTP   : $(status_label xhttp | sed 's/\x1b\[[0-9;]*m//g')$(status_extra xhttp | sed 's/\x1b\[[0-9;]*m//g')"
  echo "Hy2           : $(status_label hy2 | sed 's/\x1b\[[0-9;]*m//g')$(status_extra hy2 | sed 's/\x1b\[[0-9;]*m//g')"
  echo "TG_ACCEL      : $(state_get TG_ACCEL)"
  echo "SHARE         : ${SHARE_LINKS}"
}

main() {
  local do_links=0 do_status=0 do_diag=0 a
  for a in "$@"; do
    case "$a" in
      -h|--help) usage; exit 0 ;;
      -v|--version) echo "proxy_manager.sh ${SCRIPT_VERSION}"; exit 0 ;;
      --links) do_links=1 ;;
      --status) do_status=1 ;;
      --diagnose) do_diag=1 ;;
      "") ;;
      *)
        log_err "未知参数: $a"
        usage
        exit 1
        ;;
    esac
  done

  check_root
  check_debian
  ensure_sandbox

  if [[ $do_status -eq 1 ]]; then
    print_status_once
    exit 0
  fi
  if [[ $do_diag -eq 1 ]]; then
    run_diagnose
    exit 0
  fi
  if [[ $do_links -eq 1 ]]; then
    show_all_links
    exit 0
  fi

  preflight || true
  main_loop
}

main "$@"
