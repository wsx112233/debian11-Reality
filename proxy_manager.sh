#!/usr/bin/env bash
set -euo pipefail
readonly SCRIPT_VERSION="2.1.0"

# Cloudflare 橙云 HTTPS 回源端口（本脚本 VLESS+WS 固定 SSL=Full，源站必须 TLS）
# https://developers.cloudflare.com/fundamentals/reference/network-ports/
readonly CF_HTTPS_ORIGIN_PORTS=(8443 2053 2083 2087 2096 443)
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

# 缓存与网络探测调优
readonly IP_CACHE_TTL=600
readonly APT_CACHE_TTL=1800
readonly VER_CACHE_TTL=3600
readonly SNI_CACHE_TTL=86400
readonly SNI_PROBE_TIMEOUT=3
readonly SNI_PROBE_PARALLEL=8
readonly SNI_TARGET_SAMPLES=5

# 下载参数：连接快失败、低速及时切换镜像
readonly DL_CONNECT_TIMEOUT=8
readonly DL_MAX_TIME=600
readonly DL_SPEED_TIME=15
readonly DL_SPEED_LIMIT=512

readonly XRAY_SVC="xray-custom.service"
readonly HY2_SVC="hy2-custom.service"
# 开机恢复端口跳跃 NAT 规则的一次性服务（NAT 规则不会随 systemd 服务自动还原）
readonly HY2_HOP_SVC="hy2-hop-rules.service"
readonly HY2_HOP_BOOT_SH="${HY2_DIR}/port-hop.sh"
readonly SYSCTL_FILE="/etc/sysctl.d/99-vps-proxy-mgr.conf"

# Hysteria 仓库已由 apernet/hysteria 迁移到 HyNetworks/hysteria（旧地址靠 GitHub 跳转，镜像站不一定跟随）
readonly XRAY_REPO="XTLS/Xray-core"
readonly HY2_REPO="HyNetworks/hysteria"
readonly XRAY_GITHUB_API="https://api.github.com/repos/${XRAY_REPO}/releases/latest"
readonly HY2_GITHUB_API="https://api.github.com/repos/${HY2_REPO}/releases/latest"
readonly XRAY_FALLBACK_TAGS=("v25.12.8" "v25.9.11" "v25.6.8" "v25.3.6" "v1.8.24")
readonly HY2_FALLBACK_TAGS=("app/v2.6.1" "app/v2.5.0")

# 精选稳定、低知名度、非 Cloudflare 且非 Microsoft/Azure/Bing 的 TLS 1.3 候选域名池
readonly SNI_POOL=(
  "dl.fbaipublicfiles.com"
  "s3.amazonaws.com"
  "static.wikia.nocookie.net"
  "cdn.jsdelivr.net"
  "fonts.gstatic.com"
  "ajax.googleapis.com"
  "secure.gravatar.com"
  "avatars.githubusercontent.com"
  "media.githubusercontent.com"
  "releases.ubuntu.com"
  "mirrors.kernel.org"
  "repo.anaconda.com"
  "registry.npmjs.org"
  "pypi.org"
  "files.pythonhosted.org"
  "static.hdslb.com"
  "i0.hdslb.com"
  "res.wx.qq.com"
  "cdn.bootcdn.net"
  "unpkg.com"
)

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

PURGING=0

#-------------------------------------------------------------------------------
#  日志与界面组件（日志一律输出至 stderr）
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

term_cols() {
  local c
  c=$(tput cols 2>/dev/null || echo 60)
  [[ "$c" =~ ^[0-9]+$ ]] || c=60
  (( c < 42 )) && c=42
  (( c > 72 )) && c=72
  echo "$c"
}

hr() {
  local w line
  w=$(term_cols)
  printf -v line '%*s' "$((w - 2))" ''
  echo -e "  ${C_DIM}${line// /─}${C_RESET}"
}

ui_section() {
  local title="$1" sub="${2:-}"
  echo
  hr
  if [[ -n "$sub" ]]; then
    echo -e "  ${C_BOLD}${C_CYAN}${title}${C_RESET}  ${C_DIM}${sub}${C_RESET}"
  else
    echo -e "  ${C_BOLD}${C_CYAN}${title}${C_RESET}"
  fi
  hr
}

badge_run()  { echo -e "${C_GREEN}● 运行${C_RESET}"; }
badge_stop() { echo -e "${C_YELLOW}○ 停止${C_RESET}"; }
badge_off()  { echo -e "${C_DIM}· 未装${C_RESET}"; }

pause_return() {
  echo
  # 不吞掉非零退出：输入流已结束（EOF）时 _tty_read 会报错退出，这里必须把退出传出去，
  # 否则主菜单拿不到任何输入又会转下去变成死循环
  _tty_read "$(echo -e "  ${C_DIM}按 Enter 返回主菜单…${C_RESET}")" >/dev/null
}

emit_line() {
  echo -e "  $1 $2"
}

_tty_read() {
  local prompt="$1" reply=""
  if [[ -r /dev/tty ]]; then
    # 有控制终端：Ctrl-D 产生的 EOF 是瞬时的，按“空输入”处理即可
    read -r -p "$prompt" reply < /dev/tty || reply=""
  elif ! read -r -p "$prompt" reply; then
    # 没有控制终端且输入流已到结尾：之后每次 read 都会立刻 EOF，
    # 交互菜单会变成刷屏死循环，所以直接带提示退出
    log_err "检测到输入结束（EOF）：当前不是交互终端，请改用参数方式运行（--status / --links / --diagnose）"
    exit 1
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

#-------------------------------------------------------------------------------
#  基础校验与沙盒状态管理
#-------------------------------------------------------------------------------
is_ipv4() {
  local ip="${1:-}" IFS=.
  [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
  read -r -a octets <<< "$ip"
  local o
  for o in "${octets[@]}"; do
    # 10# 前缀：避免 08/09 被当成八进制报错
    (( 10#$o >= 0 && 10#$o <= 255 )) || return 1
  done
  return 0
}

is_ipv6() {
  local ip="${1:-}"
  [[ -n "$ip" && "$ip" == *:* ]] || return 1
  [[ "$ip" == fe80:* || "$ip" == Fe80:* || "$ip" == FE80:* ]] && return 1
  [[ "$ip" == ff* || "$ip" == FF* ]] && return 1
  [[ "$ip" == "::" || "$ip" == "::1" ]] && return 1
  return 0
}

rand_hex() {
  local len="${1:-16}"
  local bytes=$(( len / 2 ))
  (( bytes < 1 )) && bytes=1
  if command -v openssl &>/dev/null; then
    openssl rand -hex "$bytes" 2>/dev/null
  else
    head -c "$bytes" /dev/urandom | od -An -tx1 | tr -d ' \n'
  fi
}

rand_password() {
  local len="${1:-24}"
  if command -v openssl &>/dev/null; then
    # head 提前关闭管道会让上游收到 SIGPIPE，在 pipefail 下整条管道被判失败，这里只取输出不看退出码
    openssl rand -base64 64 2>/dev/null | tr -dc 'A-Za-z0-9' | head -c "$len" || true
  else
    LC_ALL=C tr -dc 'A-Za-z0-9' < /dev/urandom 2>/dev/null | head -c "$len" || true
  fi
}

ensure_sandbox() {
  [[ "${PURGING:-0}" == "1" ]] && return 0
  mkdir -p "$SANDBOX_ROOT" "$XRAY_DIR" "$HY2_DIR" "$OPT_DIR" "$LOG_DIR" "$CACHE_DIR" "$SHARE_DIR"
  chmod 700 "$SANDBOX_ROOT"
  touch "$STATE_FILE"
  chmod 600 "$STATE_FILE"
}

state_set() {
  local key="$1" val="$2"
  [[ "${PURGING:-0}" == "1" ]] && return 0
  ensure_sandbox
  local tmp
  tmp=$(mktemp)
  if [[ -f "$STATE_FILE" ]]; then
    grep -v "^${key}=" "$STATE_FILE" > "$tmp" || true
  fi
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
  [[ "${PURGING:-0}" == "1" ]] && return 0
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

# 默认路由的出口网卡：按 "dev" 关键字取值，兼容 "default dev eth0" 这种没有网关的写法
_default_iface() {
  ip -4 route show default 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}' || true
}

_default_iface6() {
  ip -6 route show default 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}' || true
}

detect_nic_mbps() {
  local iface speed
  iface=$(_default_iface)
  [[ -z "$iface" ]] && iface=$(_default_iface6)
  if [[ -n "$iface" && -r "/sys/class/net/${iface}/speed" ]]; then
    speed=$(cat "/sys/class/net/${iface}/speed" 2>/dev/null || echo -1)
    if [[ "$speed" =~ ^[0-9]+$ ]] && (( speed > 0 )); then
      echo "$speed"
      return 0
    fi
  fi
  echo "1000"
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
  # IPv4 优先：所有客户端网络都能访问；IPv6 只作备用
  local ip4 ip6
  ip4=$(get_public_ipv4 2>/dev/null || true)
  if is_ipv4 "$ip4"; then
    echo "$ip4"
    return 0
  fi
  ip6=$(get_public_ipv6 2>/dev/null || true)
  if is_ipv6 "$ip6"; then
    echo "$ip6"
    return 0
  fi
  echo "127.0.0.1"
}

format_host_for_uri() {
  local ip="${1:-}"
  if is_ipv6 "$ip"; then
    if [[ "$ip" == \[*\] ]]; then
      echo "$ip"
    else
      echo "[${ip}]"
    fi
  else
    echo "$ip"
  fi
}

# 分享链接使用的地址列表：IPv4 在前（通用可达），检测到公网 IPv6 时再追加一条备用。
# 屏幕展示与分享文件都走这里，保证两处的链接完全一致。
share_addrs() {
  local ip4 ip6
  ip4=$(get_public_ipv4 2>/dev/null || true)
  ip6=$(get_public_ipv6 2>/dev/null || true)
  is_ipv4 "$ip4" && echo "$ip4"
  is_ipv6 "$ip6" && echo "$ip6"
  return 0
}

print_address_summary() {
  local ip4 ip6
  ip4=$(get_public_ipv4 2>/dev/null || true)
  ip6=$(get_public_ipv6 2>/dev/null || true)
  if is_ipv4 "$ip4"; then
    echo -e "  地址(首选) : ${C_GREEN}${ip4}${C_RESET}  ${C_DIM}[IPv4]${C_RESET}"
    if is_ipv6 "$ip6"; then
      echo -e "  地址(备用) : ${ip6}  ${C_DIM}[IPv6 · 客户端网络支持 IPv6 时可用]${C_RESET}"
    else
      echo -e "  ${C_DIM}(未检测到公网 IPv6，仅使用 IPv4)${C_RESET}"
    fi
  elif is_ipv6 "$ip6"; then
    echo -e "  地址(仅)   : ${C_GREEN}${ip6}${C_RESET}  ${C_DIM}[IPv6 · 本机没有公网 IPv4]${C_RESET}"
  else
    echo -e "  ${C_DIM}(未检测到公网 IP，链接将使用 127.0.0.1，请手动改成服务器地址)${C_RESET}"
  fi
}

#-------------------------------------------------------------------------------
#  系统环境检测与预热
#-------------------------------------------------------------------------------
check_root() {
  if [[ "${EUID}" -ne 0 ]]; then
    die "请使用 root 运行，一行安装：
  sudo bash <(curl -fsSL https://raw.githubusercontent.com/wsx112233/debian11-Reality/main/proxy_manager.sh)"
  fi
}

check_debian() {
  if [[ ! -f /etc/os-release ]]; then
    die "无法识别操作系统（缺少 /etc/os-release）"
  fi
  # shellcheck source=/dev/null
  . /etc/os-release
  if [[ "${ID:-}" != "debian" ]]; then
    log_err "本脚本仅支持 Debian 系统，当前系统: ${PRETTY_NAME:-unknown}"
    exit 1
  fi
  local ver
  ver="${VERSION_ID%%.*}"
  case "$ver" in
    11|12|13)
      log_ok "检测到 Debian ${VERSION_ID} (${VERSION_CODENAME:-}) · arch=$(detect_arch)"
      ;;
    *)
      log_warn "当前 Debian 版本 ${VERSION_ID} 未在测试矩阵中，将尝试继续（官方支持 11/12/13）"
      if ! confirm "是否继续？"; then
        exit 0
      fi
      ;;
  esac
}

preflight() {
  command -v curl &>/dev/null || log_warn "缺少 curl，安装依赖时将自动补全"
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
  if [[ ! -f /etc/ssl/certs/ca-certificates.crt ]]; then
    NEED_PKGS+=("ca-certificates")
  fi
  local item bin pkg
  for item in "${map[@]}"; do
    bin="${item%%:*}"
    pkg="${item##*:}"
    if pkg_missing "$bin"; then
      NEED_PKGS+=("$pkg")
    fi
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
    log_ok "基础依赖已齐全"
    return 0
  fi
  log_step "安装缺失依赖: ${NEED_PKGS[*]}"
  export DEBIAN_FRONTEND=noninteractive
  apt_update_throttled
  apt-get install -y -qq "${NEED_PKGS[@]}"
  log_ok "依赖安装完成"
}

#-------------------------------------------------------------------------------
#  服务状态与端口辅助
#-------------------------------------------------------------------------------
svc_active() {
  systemctl is-active --quiet "$1" 2>/dev/null
}

svc_exists() {
  systemctl cat "$1" &>/dev/null
}

# 对服务执行 systemctl 动作并汇报：未安装则跳过（传了 $5 就提示一句），失败必须打印原因（不能静默吞掉）
svc_action() { # $1=start|stop|restart  $2=unit  $3=成功文案  $4=失败文案  [$5=未安装时的提示]
  local err line
  if ! svc_exists "$2"; then
    [[ -z "${5:-}" ]] || log_warn "$5"
    return 0
  fi
  if err=$(systemctl "$1" "$2" 2>&1); then
    log_ok "$3"
  else
    log_err "$4"
    if [[ -n "$err" ]]; then
      while IFS= read -r line; do echo "    $line"; done <<< "$err"
    fi
  fi
}

is_reality_installed() { [[ "$(state_get XRAY_INSTALLED)" == "1" ]]; }
is_ws_installed()      { [[ "$(state_get XRAY_WS_INSTALLED)" == "1" ]]; }
is_hy2_installed()     { [[ "$(state_get HY2_INSTALLED)" == "1" ]]; }

any_protocol_installed() {
  is_reality_installed || is_ws_installed || is_hy2_installed || svc_exists "$XRAY_SVC" || svc_exists "$HY2_SVC"
}

status_label() {
  local name="$1"
  case "$name" in
    xray)
      if is_reality_installed && [[ -x "$XRAY_BIN" ]] && svc_exists "$XRAY_SVC"; then
        if svc_active "$XRAY_SVC"; then badge_run; else badge_stop; fi
      else
        badge_off
      fi
      ;;
    ws)
      if is_ws_installed && [[ -x "$XRAY_BIN" ]] && svc_exists "$XRAY_SVC"; then
        if svc_active "$XRAY_SVC"; then badge_run; else badge_stop; fi
      else
        badge_off
      fi
      ;;
    hy2)
      if is_hy2_installed && [[ -x "$HY2_BIN" ]] && svc_exists "$HY2_SVC"; then
        if svc_active "$HY2_SVC"; then badge_run; else badge_stop; fi
      else
        badge_off
      fi
      ;;
  esac
}

status_extra() {
  local name="$1"
  case "$name" in
    xray)
      if is_reality_installed; then
        echo " :$(state_get XRAY_PORT) · $(state_get XRAY_SNI)"
      fi
      ;;
    ws)
      if is_ws_installed; then
        echo " :$(state_get XRAY_WS_PORT)$(state_get XRAY_WS_PATH)"
      fi
      ;;
    hy2)
      if is_hy2_installed; then
        local extra
        extra=" :$(state_get HY2_PORT)/udp"
        [[ "$(state_get HY2_HOP)" == "1" ]] && extra+=" · hop"
        [[ -n "$(state_get HY2_OBFS)" ]] && extra+=" · obfs"
        echo "$extra"
      fi
      ;;
  esac
}

port_in_use() {
  local port="$1" proto="${2:-tcp}"
  # 在 awk 里过滤而不是 "ss | grep -q"：grep 提前退出会让 ss 收到 SIGPIPE，
  # pipefail 下整条管道判失败，端口会被误判成“未占用”
  if command -v ss &>/dev/null; then
    if [[ "$proto" == "tcp" ]]; then
      ss -lntn 2>/dev/null | awk -v p="$port" '$4 ~ ("[:.]" p "$") { f = 1 } END { exit f ? 0 : 1 }'
    else
      ss -lnun 2>/dev/null | awk -v p="$port" '$4 ~ ("[:.]" p "$") { f = 1 } END { exit f ? 0 : 1 }'
    fi
    return $?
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
  a=$(rand_hex 12)
  b=$(rand_hex 8)
  c=$(rand_hex 6)
  case $((RANDOM % 5)) in
    0) echo "/ray/${a}" ;;
    1) echo "/ws/${a}${b}" ;;
    2) echo "/vless/${a}" ;;
    3) echo "/tunnel/${a}/${b}" ;;
    *) echo "/${a}/${b}${c}" ;;
  esac
}

pick_port() {
  local proto="$1" label="${2:-端口}"
  local suggested port
  suggested=$(random_high_port "$proto")
  echo -e "  ${C_DIM}${label} · ${proto^^} · 推荐随机高位 ${suggested}${C_RESET}" >&2
  while true; do
    port=$(ask "端口（回车采用 ${suggested}）" "$suggested")
    # 10# 去掉前导零（否则 08443 这种输入既过不了算术运算，也会让 JSON 里的端口变成非法数字）
    if ! [[ "$port" =~ ^[0-9]{1,5}$ ]]; then
      log_warn "请输入 1–65535 之间的端口" >&2
      continue
    fi
    port=$(( 10#$port ))
    if (( port < 1 || port > 65535 )); then
      log_warn "请输入 1–65535 之间的端口" >&2
      continue
    fi
    if (( port == 22 )); then
      log_warn "端口 22 通常为 SSH 管理端口，强烈不建议占用" >&2
      if ! confirm "仍要使用 22？"; then
        continue
      fi
    fi
    if port_in_use "$port" "$proto"; then
      log_warn "端口 ${port}/${proto} 已被占用" >&2
      port_who "$port" "$proto" | sed 's/^/    /' >&2 || true
      if ! confirm "仍要强制使用该端口？"; then
        suggested=$(random_high_port "$proto")
        echo -e "  ${C_DIM}重新生成空闲端口: ${suggested}${C_RESET}" >&2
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
  while true; do
    path=$(ask "路径（回车采用随机）" "$suggested")
    path=$(echo "$path" | tr -d '[:space:]')
    [[ "$path" == /* ]] || path="/${path}"
    if [[ "${path#/}" == "" ]]; then
      log_warn "路径不能为空" >&2
      continue
    fi
    # 只放行 URL 里无需转义的字符：? # & % 等会被客户端/服务端当成分隔符处理，导致握手路径对不上
    if [[ ! "$path" =~ ^/[A-Za-z0-9._~/-]{1,128}$ ]]; then
      log_warn "路径只能包含字母、数字和 . _ ~ / - （以 / 开头，最多 128 个字符）" >&2
      continue
    fi
    printf '%s\n' "$path"
    return 0
  done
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
  local suggested p
  state_set "XRAY_WS_CF_MODE" "https"
  suggested=$(_first_free_port "${CF_HTTPS_ORIGIN_PORTS[@]}") || suggested="8443"
  log_tip "CF SSL=Full · 端口 ${CF_HTTPS_ORIGIN_PORTS[*]}"
  while true; do
    p=$(ask "源站端口" "$suggested")
    if ! [[ "$p" =~ ^[0-9]{1,5}$ ]]; then
      log_warn "请输入有效端口" >&2
      continue
    fi
    p=$(( 10#$p ))
    if (( p < 1 || p > 65535 )); then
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

gen_ws_origin_cert() {
  local cn="${1:-localhost}" err
  mkdir -p "$XRAY_DIR"
  # 失败时不能静默退出（set -e 下只会留下一个没有报错的半成品）
  if ! err=$(openssl req -x509 -nodes -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 \
      -days 3650 \
      -keyout "${XRAY_DIR}/ws-origin.key" \
      -out "${XRAY_DIR}/ws-origin.crt" \
      -subj "/CN=${cn}" 2>&1); then
    log_err "openssl 生成源站证书失败: ${err}"
    die "无法生成源站 TLS 证书，请检查 openssl 后重试"
  fi
  chmod 600 "${XRAY_DIR}/ws-origin.key" "${XRAY_DIR}/ws-origin.crt"
  log_ok "源站 TLS 自签证书已生成（CN=${cn} · 配合 CF Full）"
}

#-------------------------------------------------------------------------------
#  防火墙管理（ufw / nftables / iptables）
#-------------------------------------------------------------------------------
FW_BACKEND=""

detect_firewall() {
  local quiet="${1:-}"
  # 用命令替换读完整输出再判断：pipefail 下 "cmd | grep -q" 一旦 grep 提前退出，
  # 上游会收到 SIGPIPE 让整条管道判失败，把有防火墙的机器误判成“无”。
  # ufw 固定用 C locale，避免中文系统输出“状态：激活”导致匹配不上
  if command -v ufw &>/dev/null && [[ "$(LC_ALL=C ufw status 2>/dev/null)" == *"Status: active"* ]]; then
    FW_BACKEND="ufw"
  elif command -v nft &>/dev/null && [[ -n "$(nft list ruleset 2>/dev/null)" ]]; then
    FW_BACKEND="nft"
  elif command -v iptables &>/dev/null; then
    FW_BACKEND="iptables"
  else
    FW_BACKEND="none"
  fi
  [[ "$quiet" == "quiet" ]] || log_info "防火墙后端: ${FW_BACKEND}"
}

# nft 的 input 链里是否已有 "<proto> dport <端口或端口段>" 这条规则（参数就是要匹配的规则文本）。
# 端口段后面必须不是数字，否则 844 会匹配到 8443 的规则
_nft_has_rule() {
  local chain
  chain=$(nft list chain inet vps_proxy_mgr input 2>/dev/null || true)
  grep -qE "${1}([^0-9]|$)" <<< "$chain"
}

fw_state_drop() {
  local port="$1" proto="$2"
  local rules new="" r
  local arr=()
  rules=$(state_get "FW_RULES")
  IFS=',' read -r -a arr <<< "$rules"
  for r in "${arr[@]}"; do
    [[ -z "$r" ]] && continue
    [[ "$r" == "${port}/${proto}" ]] && continue
    new+="${r},"
  done
  state_set "FW_RULES" "$new"
}

# 防火墙操作统一原则：失败只告警、不中断（LXC/OpenVZ 等容器常没有 NET_ADMIN 权限），
# 并且以“规则确实存在”为准再报告成功，避免放行失败了却显示已放行。
fw_allow() {
  local port="$1" proto="$2" comment="${3:-vps_proxy_mgr}"
  local err="" err6="" ok4=0 ok6=0 have6=0
  detect_firewall quiet
  case "$FW_BACKEND" in
    ufw)
      if err=$(ufw allow "${port}/${proto}" comment "$comment" 2>&1); then
        log_ok "UFW 已放行 ${port}/${proto} (IPv4/IPv6)"
      else
        log_warn "UFW 放行 ${port}/${proto} 失败：${err}"
      fi
      ;;
    nft)
      nft list table inet vps_proxy_mgr &>/dev/null || nft add table inet vps_proxy_mgr 2>/dev/null || true
      nft list chain inet vps_proxy_mgr input &>/dev/null || \
        nft 'add chain inet vps_proxy_mgr input { type filter hook input priority -10; policy accept; }' 2>/dev/null || true
      if ! _nft_has_rule "${proto} dport ${port}"; then
        err=$(nft add rule inet vps_proxy_mgr input "${proto}" dport "${port}" counter accept comment \""${comment}"\" 2>&1) || true
      fi
      if _nft_has_rule "${proto} dport ${port}"; then
        log_ok "nftables 已放行 ${port}/${proto} (inet 双栈)"
      else
        log_warn "nftables 放行 ${port}/${proto} 失败：${err}"
      fi
      ;;
    iptables)
      local rule=(-p "$proto" --dport "$port" -m comment --comment "$comment" -j ACCEPT)
      if ! iptables -C INPUT "${rule[@]}" 2>/dev/null; then
        err=$(iptables -I INPUT "${rule[@]}" 2>&1) || true
      fi
      iptables -C INPUT "${rule[@]}" 2>/dev/null && ok4=1
      if command -v ip6tables &>/dev/null; then
        have6=1
        if ! ip6tables -C INPUT "${rule[@]}" 2>/dev/null; then
          err6=$(ip6tables -I INPUT "${rule[@]}" 2>&1) || true
        fi
        ip6tables -C INPUT "${rule[@]}" 2>/dev/null && ok6=1
      fi
      if command -v netfilter-persistent &>/dev/null; then
        netfilter-persistent save >/dev/null 2>&1 || true
      elif [[ -d /etc/iptables ]]; then
        iptables-save > /etc/iptables/rules.v4 2>/dev/null || true
        ip6tables-save > /etc/iptables/rules.v6 2>/dev/null || true
      fi
      if (( ok4 )); then
        log_ok "iptables/ip6tables 已放行 ${port}/${proto}"
      else
        log_warn "防火墙放行 ${port}/${proto} 失败：${err}（容器环境常见，请确认云安全组已放行）"
      fi
      (( have6 && ! ok6 )) && log_warn "ip6tables 放行 ${port}/${proto} 失败：${err6}（IPv6 客户端可能连不上）"
      ;;
    *)
      log_warn "未检测到活动防火墙，请手动放行 ${port}/${proto} (IPv4/IPv6)"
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
  local rule=(-p "$proto" --dport "$port" -m comment --comment "$comment" -j ACCEPT)
  detect_firewall quiet
  case "$FW_BACKEND" in
    ufw)
      # 只删带本脚本注释的规则，避免误删用户自己为同一端口加的放行。
      # status 输出先读进变量再匹配：pipefail 下 "ufw status | grep -q" 可能因 SIGPIPE 被误判成“没有这条规则”
      local st
      st=$(LC_ALL=C ufw status 2>/dev/null || true)
      if grep -qE "^${port}/${proto}[[:space:]].*# *${comment}\$" <<< "$st"; then
        ufw delete allow "${port}/${proto}" >/dev/null 2>&1 || true
        log_ok "UFW 已移除 ${port}/${proto}"
      else
        log_tip "UFW 中没有本脚本创建的 ${port}/${proto} 规则，无需移除"
      fi
      ;;
    nft)
      local chain handles h
      chain=$(nft -a list chain inet vps_proxy_mgr input 2>/dev/null || true)
      handles=$(grep -E "${proto} dport ${port}([^0-9]|$)" <<< "$chain" \
        | grep -oE 'handle [0-9]+' \
        | awk '{print $2}' || true)
      for h in $handles; do
        nft delete rule inet vps_proxy_mgr input handle "$h" 2>/dev/null || true
      done
      chain=$(nft list chain inet vps_proxy_mgr input 2>/dev/null || true)
      if ! grep -qE 'dport' <<< "$chain"; then
        nft delete table inet vps_proxy_mgr 2>/dev/null || true
      fi
      log_ok "nftables 已移除 ${port}/${proto}"
      ;;
    iptables)
      while iptables -C INPUT "${rule[@]}" 2>/dev/null; do
        iptables -D INPUT "${rule[@]}" 2>/dev/null || break
      done
      if command -v ip6tables &>/dev/null; then
        while ip6tables -C INPUT "${rule[@]}" 2>/dev/null; do
          ip6tables -D INPUT "${rule[@]}" 2>/dev/null || break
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

fw_allow_udp_range() {
  local start="$1" end="$2" comment="${3:-vps_proxy_mgr_hy2_hop}"
  local err="" err6="" ok=0
  detect_firewall quiet
  case "$FW_BACKEND" in
    ufw)
      if err=$(ufw allow "${start}:${end}/udp" comment "$comment" 2>&1); then
        log_ok "UFW 已放行 UDP ${start}-${end}"
      else
        log_warn "UFW 放行 UDP ${start}-${end} 失败：${err}"
      fi
      ;;
    nft)
      nft list table inet vps_proxy_mgr &>/dev/null || nft add table inet vps_proxy_mgr 2>/dev/null || true
      nft list chain inet vps_proxy_mgr input &>/dev/null || \
        nft 'add chain inet vps_proxy_mgr input { type filter hook input priority -10; policy accept; }' 2>/dev/null || true
      if ! _nft_has_rule "udp dport ${start}-${end}"; then
        err=$(nft add rule inet vps_proxy_mgr input udp dport "${start}-${end}" counter accept comment \""${comment}"\" 2>&1) || true
      fi
      if _nft_has_rule "udp dport ${start}-${end}"; then
        log_ok "nftables 已放行 UDP ${start}-${end}"
      else
        log_warn "nftables 放行 UDP ${start}-${end} 失败：${err}"
      fi
      ;;
    iptables)
      local rule=(-p udp --dport "${start}:${end}" -m comment --comment "$comment" -j ACCEPT)
      if ! iptables -C INPUT "${rule[@]}" 2>/dev/null; then
        err=$(iptables -I INPUT "${rule[@]}" 2>&1) || true
      fi
      iptables -C INPUT "${rule[@]}" 2>/dev/null && ok=1
      if command -v ip6tables &>/dev/null; then
        if ! ip6tables -C INPUT "${rule[@]}" 2>/dev/null; then
          err6=$(ip6tables -I INPUT "${rule[@]}" 2>&1) || true
        fi
        # 复核：IPv6 侧没写进去时要看得见（否则 IPv6 客户端只有主端口能通）
        if ! ip6tables -C INPUT "${rule[@]}" 2>/dev/null; then
          log_warn "ip6tables 放行 UDP ${start}-${end} 失败：${err6}（IPv6 客户端的端口跳跃可能不通）"
        fi
      fi
      if (( ok )); then
        log_ok "iptables 已放行 UDP ${start}-${end}"
      else
        log_warn "防火墙放行 UDP ${start}-${end} 失败：${err}"
      fi
      ;;
    *) log_warn "请手动放行 UDP ${start}-${end}" ;;
  esac
  local rec
  rec=$(state_get "FW_RULES")
  if [[ ",${rec}," != *",range:${start}-${end}/udp,"* ]]; then
    state_set "FW_RULES" "${rec}range:${start}-${end}/udp,"
  fi
}

fw_remove_udp_range() {
  local start="$1" end="$2" comment="${3:-vps_proxy_mgr_hy2_hop}"
  local rule=(-p udp --dport "${start}:${end}" -m comment --comment "$comment" -j ACCEPT)
  detect_firewall quiet
  case "$FW_BACKEND" in
    ufw)
      local st
      st=$(LC_ALL=C ufw status 2>/dev/null || true)
      if grep -qE "^${start}:${end}/udp[[:space:]].*# *${comment}\$" <<< "$st"; then
        ufw delete allow "${start}:${end}/udp" >/dev/null 2>&1 || true
        log_ok "UFW 已移除 UDP ${start}-${end}"
      fi
      ;;
    nft)
      local chain handles h
      chain=$(nft -a list chain inet vps_proxy_mgr input 2>/dev/null || true)
      handles=$(grep -E "udp dport ${start}-${end}([^0-9]|$)|dport \\{ ${start}" <<< "$chain" \
        | grep -oE 'handle [0-9]+' | awk '{print $2}' || true)
      for h in $handles; do
        nft delete rule inet vps_proxy_mgr input handle "$h" 2>/dev/null || true
      done
      ;;
    iptables)
      while iptables -C INPUT "${rule[@]}" 2>/dev/null; do
        iptables -D INPUT "${rule[@]}" 2>/dev/null || break
      done
      if command -v ip6tables &>/dev/null; then
        while ip6tables -C INPUT "${rule[@]}" 2>/dev/null; do
          ip6tables -D INPUT "${rule[@]}" 2>/dev/null || break
        done
      fi
      ;;
  esac
}

fw_remove_all_recorded() {
  local rules port proto r start end
  local arr=()
  rules=$(state_get "FW_RULES")
  IFS=',' read -r -a arr <<< "$rules"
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
        fw_remove "$port" "tcp" "vps_proxy_mgr_ws" || true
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
#  并发测速挑最低延迟 SNI（更稳）
#-------------------------------------------------------------------------------
# 测量单次 TLS 握手延迟（毫秒）；失败返回 1
measure_sni_rtt_ms() {
  local sni="$1"
  local t="${SNI_PROBE_TIMEOUT}"
  local start_ns end_ns elapsed_ms

  if command -v date &>/dev/null; then
    start_ns=$(date +%s%N 2>/dev/null || echo "")
  else
    start_ns=""
  fi

  if echo | timeout "$t" openssl s_client -connect "${sni}:443" -servername "$sni" -tls1_3 \
      >/dev/null 2>&1; then
    :
  elif echo | timeout "$t" openssl s_client -connect "${sni}:443" -servername "$sni" \
      >/dev/null 2>&1; then
    :
  else
    return 1
  fi

  if [[ -n "$start_ns" && "$start_ns" =~ ^[0-9]+$ ]]; then
    end_ns=$(date +%s%N 2>/dev/null || echo "$start_ns")
    if [[ "$end_ns" =~ ^[0-9]+$ && "$end_ns" -ge "$start_ns" ]]; then
      elapsed_ms=$(( (end_ns - start_ns) / 1000000 ))
      (( elapsed_ms < 1 )) && elapsed_ms=1
      printf '%s\n' "$elapsed_ms"
      return 0
    fi
  fi

  printf '250\n'
  return 0
}

# 并发探测多个候选 SNI，挑出握手延迟最低的域名
pick_sni() {
  local cached candidate workdir results_dir rtt pid winner="" best_rtt=999999
  local -a shuffled=() pids=()

  cached=$(cache_get "good_sni" "$SNI_CACHE_TTL" 2>/dev/null || true)
  if [[ -n "$cached" && ! "$cached" =~ (cloudflare|microsoft|bing|azure|office|live\.com|msn\.com|windows|xbox) ]]; then
    if measure_sni_rtt_ms "$cached" >/dev/null 2>&1; then
      log_ok "复用已验证低延迟 SNI: ${cached}"
      echo "$cached"
      return 0
    fi
  fi

  mapfile -t shuffled < <(printf '%s\n' "${SNI_POOL[@]}" | shuf 2>/dev/null || printf '%s\n' "${SNI_POOL[@]}")
  workdir=$(mktemp -d)
  results_dir="${workdir}/results"
  mkdir -p "$results_dir"

  log_info "并发测速伪装 SNI（并发 ${SNI_PROBE_PARALLEL} · 采集 ${SNI_TARGET_SAMPLES} 个可用样本挑最低延迟）..."

  local running=0 sampled=0
  for candidate in "${shuffled[@]}"; do
    [[ "$candidate" =~ (cloudflare|microsoft|bing|azure|office|live\.com|msn\.com|windows|xbox) ]] && continue

    # 凑够足够多的可用样本后即可停止派生新子进程
    sampled=$(find "$results_dir" -type f 2>/dev/null | wc -l | tr -d '[:space:]')
    if [[ "$sampled" =~ ^[0-9]+$ ]] && (( sampled >= SNI_TARGET_SAMPLES )); then
      break
    fi

    (
      ms=$(measure_sni_rtt_ms "$candidate" 2>/dev/null || true)
      if [[ -n "$ms" && "$ms" =~ ^[0-9]+$ ]]; then
        printf '%s %s\n' "$ms" "$candidate" > "${results_dir}/${candidate//[^A-Za-z0-9._-]/_}"
      fi
    ) &
    pids+=($!)
    running=$((running + 1))

    if (( running >= SNI_PROBE_PARALLEL )); then
      wait -n 2>/dev/null || wait 2>/dev/null || true
      running=$((running - 1))
    fi
  done

  # 等待并发探测收尾（最多等待超时时间 + 1s）
  local waited=0
  local max_wait=$(( SNI_PROBE_TIMEOUT + 1 ))
  while (( waited < max_wait * 4 )); do
    local alive=0 p
    for p in "${pids[@]:-}"; do
      kill -0 "$p" 2>/dev/null && alive=$((alive + 1))
    done
    sampled=$(find "$results_dir" -type f 2>/dev/null | wc -l | tr -d '[:space:]')
    if (( alive == 0 )) || ( [[ "$sampled" =~ ^[0-9]+$ ]] && (( sampled >= SNI_TARGET_SAMPLES && waited >= 4 )) ); then
      break
    fi
    sleep 0.25 2>/dev/null || sleep 1
    waited=$((waited + 1))
  done

  for pid in "${pids[@]:-}"; do
    kill "$pid" 2>/dev/null || true
  done
  wait 2>/dev/null || true

  # 汇总所有测速结果并挑选最低延迟
  if compgen -G "${results_dir}/*" >/dev/null 2>&1; then
    while read -r rtt host_sni; do
      [[ -z "$rtt" || -z "$host_sni" ]] && continue
      [[ "$rtt" =~ ^[0-9]+$ ]] || continue
      if (( rtt < best_rtt )); then
        best_rtt="$rtt"
        winner="$host_sni"
      fi
    done < <(cat "${results_dir}"/* 2>/dev/null || true)
  fi

  rm -rf "$workdir"

  if [[ -n "$winner" ]]; then
    cache_set "good_sni" "$winner"
    log_ok "优选低延迟 SNI: ${C_GREEN}${winner}${C_RESET} (${best_rtt}ms)"
    echo "$winner"
    return 0
  fi

  log_warn "SNI 测速未命中，回退 fonts.gstatic.com"
  echo "fonts.gstatic.com"
}

#-------------------------------------------------------------------------------
#  下载与版本解析（会话最快镜像记忆 + 严格 tag 校验）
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

  # curl 失败时 -w 仍会打印已拿到的状态码再以非零退出，所以失败统一记为 000，避免拼出 "200000" 这类值
  code=$(curl -L --retry 1 --retry-delay 1 \
      --connect-timeout "$DL_CONNECT_TIMEOUT" \
      --max-time "$DL_MAX_TIME" \
      --speed-time "$DL_SPEED_TIME" --speed-limit "$DL_SPEED_LIMIT" \
      -A "Mozilla/5.0 (compatible; vps-proxy-mgr/${SCRIPT_VERSION})" \
      -o "$dest" -w '%{http_code}' "$url" 2>/dev/null) || code="000"

  if [[ "$code" == "200" || "$code" == "206" ]] && _dl_looks_valid "$dest" "$min_bytes"; then
    return 0
  fi

  if [[ "$code" != "404" && "$code" != "410" ]] && command -v wget &>/dev/null; then
    rm -f "$dest" 2>/dev/null || true
    if wget -q --tries=1 --timeout="$DL_CONNECT_TIMEOUT" \
        -U "Mozilla/5.0" -O "$dest" "$url" 2>/dev/null \
        && _dl_looks_valid "$dest" "$min_bytes"; then
      return 0
    fi
  fi

  rm -f "$dest" 2>/dev/null || true
  [[ "$code" == "404" || "$code" == "410" ]] && return 2
  return 1
}

_mirror_prefixes() {
  local fast_prefix
  fast_prefix=$(cache_get "fast_gh_prefix" 1800 2>/dev/null || true)
  local -a all_prefixes=(
    ""
    "https://ghfast.top/"
    "https://ghproxy.net/"
    "https://gh-proxy.com/"
    "https://github.moeyy.xyz/"
    "https://gh.ddlc.top/"
    "https://gh.llkk.cc/"
  )
  local p
  if [[ -n "$fast_prefix" ]]; then
    printf '%s\n' "$fast_prefix"
  fi
  for p in "${all_prefixes[@]}"; do
    [[ "$p" == "$fast_prefix" ]] && continue
    printf '%s\n' "$p"
  done
}

github_release_urls() {
  local repo="$1" tag="$2" file="$3"
  local gh="https://github.com/${repo}/releases/download/${tag}/${file}"
  local p
  while IFS= read -r p; do
    printf '%s%s\n' "$p" "$gh"
  done < <(_mirror_prefixes)
}

_release_tag_ok() {
  local kind="$1" x="$2"
  case "$kind" in
    xray) is_xray_release_tag "$x" ;;
    hy2)  is_hy2_release_tag "$x" ;;
    *)    sanitize_release_tag "$x" >/dev/null ;;
  esac
}

github_latest_tag() {
  local api="$1" cache_key="$2" fallback="$3" kind="${4:-any}"
  local ver mirror clean body fast=""

  ver=$(cache_get "$cache_key" "$VER_CACHE_TTL" 2>/dev/null || true)
  if clean=$(sanitize_release_tag "$ver") && _release_tag_ok "$kind" "$clean"; then
    printf '%s\n' "$clean"
    return 0
  fi
  rm -f "${CACHE_DIR}/${cache_key}" 2>/dev/null || true

  # GitHub 镜像站基本不代理 api.github.com，逐个试只会在网络不通时白等；
  # 这里只查直连 + 本会话已验证可用的镜像，查不到就用回退版本号
  local -a api_prefixes=("")
  fast=$(cache_get "fast_gh_prefix" 1800 2>/dev/null || true)
  [[ -n "$fast" ]] && api_prefixes=("$fast" "")
  for mirror in "${api_prefixes[@]}"; do
    body=$(curl -fsSL --connect-timeout 6 --max-time 12 \
      -A "Mozilla/5.0 (compatible; vps-proxy-mgr/${SCRIPT_VERSION})" \
      -H "Accept: application/vnd.github+json" \
      "${mirror}${api}" 2>/dev/null || true)
    ver=$(printf '%s' "$body" | jq -r '.tag_name // empty' 2>/dev/null || true)
    if [[ -z "$ver" ]]; then
      ver=$(printf '%s' "$body" | grep -oE '"tag_name"[[:space:]]*:[[:space:]]*"[^"]+"' | head -1 \
        | sed -E 's/.*"([^"]+)"[[:space:]]*$/\1/' || true)
    fi
    if clean=$(sanitize_release_tag "$ver") && _release_tag_ok "$kind" "$clean"; then
      cache_set "$cache_key" "$clean"
      printf '%s\n' "$clean"
      return 0
    fi
  done

  log_warn "版本 API 不可用，使用回退版本 ${fallback}"
  printf '%s\n' "$fallback"
}

download_from_list() {
  local dest="$1" min_bytes="${2:-1000}"
  shift 2
  local m n=0 seen="|" rc not_found=0 prefix
  for m in "$@"; do
    [[ -z "$m" ]] && continue
    [[ "$seen" == *"|${m}|"* ]] && continue
    seen+="${m}|"
    n=$((n + 1))
    rc=0
    download "$m" "$dest" "$min_bytes" || rc=$?
    if [[ $rc -eq 0 ]]; then
      prefix="${m%%https://github.com/*}"
      [[ "$prefix" != "$m" ]] && cache_set "fast_gh_prefix" "$prefix"
      log_ok "下载完成"
      return 0
    fi
    if [[ $rc -eq 2 ]]; then
      not_found=$((not_found + 1))
      log_warn "镜像 #${n} 返回 404"
      if [[ $not_found -ge 2 ]]; then
        log_warn "该版本资源不存在，跳过剩余镜像"
        return 2
      fi
    else
      log_warn "镜像 #${n} 下载失败，切换下一个"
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
      log_warn "跳过无效/不存在版本 ${tag}"
    else
      log_warn "版本 ${tag} 全部镜像失败，尝试下一候选版本"
    fi
  done
  return 1
}

#-------------------------------------------------------------------------------
#  内核/传输性能调优与 Telegram 静默增强
#-------------------------------------------------------------------------------
_sysctl_apply_file() {
  local file="$1"
  local line key val
  while IFS= read -r line || [[ -n "$line" ]]; do
    [[ -z "$line" || "$line" =~ ^[[:space:]]*# ]] && continue
    key=$(echo "$line" | sed -E 's/^[[:space:]]*([^=[:space:]]+)[[:space:]]*=.*/\1/')
    val=$(echo "$line" | sed -E 's/^[^=]+=[[:space:]]*//')
    [[ -n "$key" && -n "$val" ]] || continue
    if [[ "$key" == "net.ipv4.tcp_congestion_control" ]]; then
      if ! grep -qw "$val" /proc/sys/net/ipv4/tcp_available_congestion_control 2>/dev/null; then
        continue
      fi
    fi
    sysctl -w "${key}=${val}" >/dev/null 2>&1 || true
  done < "$file"
}

apply_tg_sysctl_quiet() {
  local tier rmax wmax
  tier=$(mem_tier)
  case "$tier" in
    small)  rmax=4194304;  wmax=4194304 ;;
    medium) rmax=8388608;  wmax=8388608 ;;
    *)      rmax=16777216; wmax=16777216 ;;
  esac
  cat > "$SYSCTL_FILE" <<EOF
# Managed by vps_proxy_mgr (TG/UDP buffers) — removed on full uninstall
net.core.rmem_max = ${rmax}
net.core.wmem_max = ${wmax}
net.core.rmem_default = 262144
net.core.wmem_default = 262144
net.ipv4.udp_rmem_min = 8192
net.ipv4.udp_wmem_min = 8192
net.core.netdev_max_backlog = 8192
EOF
  _sysctl_apply_file "$SYSCTL_FILE"
}

apply_hy2_perf_sysctl() {
  local tier rmax wmax
  tier=$(mem_tier)
  case "$tier" in
    small)  rmax=8388608;  wmax=8388608 ;;
    medium) rmax=16777216; wmax=16777216 ;;
    *)      rmax=33554432; wmax=33554432 ;;
  esac
  modprobe tcp_bbr 2>/dev/null || true
  cat > "$SYSCTL_FILE" <<EOF
# Managed by vps_proxy_mgr — Hy2/TG performance — removed on full uninstall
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
  _sysctl_apply_file "$SYSCTL_FILE"

  local iface
  iface=$(_default_iface)
  if [[ -n "$iface" ]] && command -v ethtool &>/dev/null; then
    ethtool -K "$iface" gro on gso on tso on 2>/dev/null || true
  fi
  log_ok "已应用 Hy2/QUIC 传输优化 sysctl（档位 ${tier} · rmem_max=${rmax}）"
}

write_tg_cidr_hint() {
  [[ "${PURGING:-0}" == "1" ]] && return 0
  local f="${OPT_DIR}/telegram_cidrs.txt"
  mkdir -p "$OPT_DIR"
  {
    echo "# Telegram Official CIDRs (AS62041 / AS59930 etc.)"
    echo "# 客户端：将这些网段 / 域名走已安装代理即可加速 TG"
    printf '%s\n' "${TG_CIDRS[@]}"
  } > "$f"
  cat > "${OPT_DIR}/README-TG.txt" <<EOF
Telegram 加速（随协议静默安装）
================================
1. 服务端已写入 UDP/QUIC 友好缓冲（${SYSCTL_FILE}），改善 Hy2 与大流量视频传输。
2. 客户端请将下列域名与 ${f} 中 CIDR 走代理：
   telegram.org, t.me, td.telegram.org, telegra.ph,
   *.telegram.org, *.t.me
3. 使用 VLESS+WS + Cloudflare 时：客户端端口必须与源站监听端口一致（常见 8443）。
4. 本脚本不劫持系统路由、不改 resolv.conf、不装 WARP。
5. 全部协议卸载后，上述文件与 sysctl 片段会一并删除。
EOF
}

ensure_tg_accel() {
  [[ "${PURGING:-0}" == "1" ]] && return 0
  write_tg_cidr_hint
  if is_hy2_installed; then
    apply_hy2_perf_sysctl
  else
    apply_tg_sysctl_quiet
  fi
  state_set "TG_ACCEL" "1"
}

uninstall_tg_accel() {
  if [[ -f "$SYSCTL_FILE" ]]; then
    rm -f "$SYSCTL_FILE"
    sysctl --system >/dev/null 2>&1 || true
  fi
  rm -rf "$OPT_DIR" "$WARP_DIR" "$SHARE_DIR"
  rm -f /etc/apt/sources.list.d/vps-cloudflare-warp.list 2>/dev/null || true
  if [[ -f "$STATE_FILE" && "${PURGING:-0}" != "1" ]]; then
    state_set "TG_ACCEL" "0"
    state_set "OPT_INSTALLED" "0"
    state_set "BBR_APPLIED" "0"
    state_set "WARP_INSTALLED" "0"
    state_set "WARP_SOCKS" ""
  fi
}

#-------------------------------------------------------------------------------
#  Xray REALITY-Vision 与 VLESS+WS 管理
#-------------------------------------------------------------------------------
install_xray_binary() {
  if [[ -x "$XRAY_BIN" ]] && "$XRAY_BIN" version &>/dev/null; then
    log_ok "Xray 核心已存在"
    return 0
  fi

  local arch asset_name tmp ver clean t
  local -a try_tags=()
  arch=$(detect_arch)
  case "$arch" in
    amd64) asset_name="Xray-linux-64.zip" ;;
    arm64) asset_name="Xray-linux-arm64-v8a.zip" ;;
  esac

  # 版本号走 github_latest_tag 自带的 1 小时缓存，不在这里强制失效（每次都打 API 既慢又容易触发限流）
  ver=$(github_latest_tag "$XRAY_GITHUB_API" "xray_ver" "${XRAY_FALLBACK_TAGS[0]}" "xray")
  clean=$(sanitize_release_tag "$ver" || true)
  if [[ -n "$clean" ]] && is_xray_release_tag "$clean"; then
    ver="$clean"
  else
    ver="${XRAY_FALLBACK_TAGS[0]}"
  fi
  try_tags=("$ver")
  for t in "${XRAY_FALLBACK_TAGS[@]}"; do
    [[ "$t" == "$ver" ]] && continue
    try_tags+=("$t")
  done

  tmp=$(mktemp -d)
  if ! download_github_release "${tmp}/xray.zip" 500000 "$XRAY_REPO" "$asset_name" "${try_tags[@]}"; then
    rm -rf "$tmp"
    log_err "Xray 下载失败"
    log_tip "手动: 下载 ${asset_name} → 解压后 install -m 755 xray ${XRAY_BIN}"
    die "请检查网络后重试"
  fi
  [[ -f "${tmp}/xray.zip.tag" ]] && ver=$(cat "${tmp}/xray.zip.tag")

  unzip -qo "${tmp}/xray.zip" -d "${tmp}/out" 2>/dev/null || true
  local found="${tmp}/out/xray"
  [[ -f "$found" ]] || found=$(find "${tmp}/out" -type f -name xray 2>/dev/null | head -1 || true)
  if [[ -z "$found" || ! -f "$found" ]]; then
    rm -rf "$tmp"
    die "Xray 压缩包损坏或非合法 zip"
  fi
  install -m 755 "$found" "$XRAY_BIN"
  [[ -f "${tmp}/out/geoip.dat" ]] && install -m 644 "${tmp}/out/geoip.dat" "${XRAY_DIR}/geoip.dat"
  [[ -f "${tmp}/out/geosite.dat" ]] && install -m 644 "${tmp}/out/geosite.dat" "${XRAY_DIR}/geosite.dat"
  rm -rf "$tmp"
  chmod +x "$XRAY_BIN"
  log_ok "Xray 已就绪 ($("$XRAY_BIN" version 2>/dev/null | head -1 | awk '{print $2}' || echo "$ver"))"
}

gen_xray_keys() {
  local out priv pub uuid short_id
  out=$("$XRAY_BIN" x25519 2>/dev/null) || die "xray x25519 密钥生成失败"
  priv=$(echo "$out" | grep -iE '^(PrivateKey|Private key)\s*:' | head -1 | sed -E 's/^[^:]+:[[:space:]]*//' | tr -d '[:space:]' || true)
  pub=$(echo "$out" | grep -iE '^(PublicKey|Public key|Password)\s*:' | head -1 | sed -E 's/^[^:]+:[[:space:]]*//' | tr -d '[:space:]' || true)
  if [[ -z "$priv" ]]; then
    priv=$(echo "$out" | awk 'BEGIN{IGNORECASE=1} /Private/{print $NF; exit}')
  fi
  if [[ -z "$pub" ]]; then
    pub=$(echo "$out" | awk 'BEGIN{IGNORECASE=1} /Public|Password/{print $NF; exit}')
  fi
  [[ -n "$priv" && -n "$pub" ]] || die "解析 x25519 密钥失败: $out"

  uuid=$(state_get "XRAY_UUID")
  if [[ -z "$uuid" ]]; then
    uuid=$("$XRAY_BIN" uuid 2>/dev/null || cat /proc/sys/kernel/random/uuid)
    state_set "XRAY_UUID" "$uuid"
  fi
  short_id=$(rand_hex 16)

  state_set "XRAY_PRIVKEY" "$priv"
  state_set "XRAY_PUBKEY" "$pub"
  state_set "XRAY_SHORTID" "$short_id"
  log_ok "已生成 x25519 密钥对 / shortId / UUID（私钥不回显）"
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

rebuild_xray_config() {
  local uuid r_port r_sni r_priv r_sid
  local w_port w_path w_host
  local inbounds="" need=0

  ensure_sandbox
  uuid=$(ensure_xray_uuid)

  if is_reality_installed; then
    r_port=$(state_get "XRAY_PORT")
    r_sni=$(state_get "XRAY_SNI")
    r_priv=$(state_get "XRAY_PRIVKEY")
    r_sid=$(state_get "XRAY_SHORTID")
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
          "shortIds": ["", "${r_sid}"]
        }
      },
      "sniffing": { "enabled": true, "destOverride": ["http", "tls", "quic"] }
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
          "headers": { "Host": "${w_host}" }
        }
      },
      "sniffing": { "enabled": true, "destOverride": ["http", "tls", "quic"] }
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
      "settings": { "domainStrategy": "AsIs" },
      "streamSettings": {
        "sockopt": { "tcpFastOpen": true, "tcpNoDelay": true }
      }
    },
    { "protocol": "blackhole", "tag": "block" }
  ]
}
EOF
  chmod 600 "${XRAY_DIR}/config.json"
  log_ok "Xray 配置已写入 ${XRAY_DIR}/config.json"
}

write_xray_systemd() {
  cat > "/etc/systemd/system/${XRAY_SVC}" <<EOF
[Unit]
Description=VPS Proxy Manager - Xray (REALITY / VLESS-WS)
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
RestartSec=5s
LimitNOFILE=1048576
LimitNPROC=512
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
      log_err "Xray 配置校验失败"
      "$XRAY_BIN" run -test -c "${XRAY_DIR}/config.json" 2>&1 | sed 's/^/    /' >&2 || true
      die "请检查 Xray 配置后重试"
    fi
  fi

  systemctl daemon-reload 2>/dev/null || true
  systemctl enable "$XRAY_SVC" >/dev/null 2>&1 || log_warn "设置 Xray 开机自启失败（不影响本次运行）"
  # 必须用 restart：服务已在运行时 enable --now 不会做任何事，新写入的配置（比如后来加装的 WS 入站）就不会被加载
  systemctl restart "$XRAY_SVC" 2>/dev/null || true
  sleep 1
  if svc_active "$XRAY_SVC"; then
    log_ok "Xray 服务已启动 (${XRAY_SVC})"
  else
    log_err "Xray 服务启动失败，最近日志："
    journalctl -u "$XRAY_SVC" -n 30 --no-pager 2>/dev/null || true
    die "请检查配置后重试"
  fi
}

install_reality() {
  local t0 port sni oldp
  t0=$(date +%s)
  ui_section "安装 REALITY-Vision" "VLESS + TCP + REALITY + Vision"
  ensure_sandbox
  install_deps

  if is_reality_installed; then
    log_warn "检测到已安装 REALITY"
    if ! confirm "覆盖重装？"; then
      return 0
    fi
    oldp=$(state_get "XRAY_PORT")
    [[ -n "$oldp" ]] && fw_remove "$oldp" "tcp" "vps_proxy_mgr_xray" || true
    state_set "XRAY_INSTALLED" "0"
  fi

  log_step "1/4 · 交互配置端口与并发测速 SNI"
  port=$(pick_port "tcp" "REALITY")
  sni=$(pick_sni)

  log_step "2/4 · 部署 Xray 核心与密钥"
  install_xray_binary
  gen_xray_keys

  log_step "3/4 · 生成配置与放行防火墙"
  state_set "XRAY_PORT" "$port"
  state_set "XRAY_SNI" "$sni"
  state_set "XRAY_INSTALLED" "1"
  rebuild_xray_config
  fw_allow "$port" "tcp" "vps_proxy_mgr_xray"
  ensure_tg_accel

  log_step "4/4 · 启动 Systemd 服务"
  write_xray_systemd

  echo
  log_ok "REALITY 部署完成 · 端口 ${C_GREEN}${port}${C_RESET} · SNI ${C_CYAN}${sni}${C_RESET} · 耗时 $(( $(date +%s) - t0 ))s"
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
  state_set "XRAY_SNI" ""

  if is_ws_installed; then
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
  log_ok "Xray REALITY 已卸载"
}

install_vless_ws() {
  local t0 port path host uuid def_host ip4 ip6 last_host oldp
  t0=$(date +%s)
  ui_section "安装 VLESS + WebSocket" "Cloudflare 橙云 · 固定 SSL=Full"
  ensure_sandbox
  install_deps

  if is_ws_installed; then
    log_warn "检测到已安装 VLESS+WS"
    if ! confirm "覆盖重装？"; then
      return 0
    fi
    oldp=$(state_get "XRAY_WS_PORT")
    [[ -n "$oldp" ]] && fw_remove "$oldp" "tcp" "vps_proxy_mgr_ws" || true
    state_set "XRAY_WS_INSTALLED" "0"
  fi

  log_step "1/4 · 配置源站端口、WS 路径与域名"
  port=$(pick_cf_origin_port)
  path=$(pick_ws_path)

  ip4=$(get_public_ipv4 2>/dev/null || true)
  ip6=$(get_public_ipv6 2>/dev/null || true)
  last_host=$(state_get "XRAY_WS_HOST")
  def_host=""
  if [[ -n "$last_host" ]] && ! is_ipv4 "$last_host" && ! is_ipv6 "$last_host"; then
    def_host="$last_host"
  fi
  [[ -n "$ip4" ]] && log_tip "CF DNS A    → ${ip4}"
  [[ -n "$ip6" ]] && log_tip "CF DNS AAAA → ${ip6}"
  if [[ -n "$def_host" ]]; then
    host=$(ask "域名 Host/SNI（勿填 IP）" "$def_host")
  else
    host=$(ask "域名 Host/SNI（如 yx.example.com）" "")
  fi
  host=$(echo "$host" | tr -d '[:space:]')
  # 只接受纯域名：带协议/路径/端口或 IP 的输入会让 Xray 配置与分享链接一起出错
  while [[ -z "$host" ]] || is_ipv4 "$host" || is_ipv6 "$host" \
        || ! [[ "$host" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]] || [[ "$host" != *.* ]]; do
    log_warn "请填写有效的 Cloudflare 橙云域名（如 yx.example.com；不能是 IP，也不要带 https:// 或路径）"
    host=$(ask "域名 Host/SNI" "")
    host=$(echo "$host" | tr -d '[:space:]')
  done

  log_step "2/4 · 部署 Xray 核心与源站证书"
  install_xray_binary
  gen_ws_origin_cert "$host"
  uuid=$(ensure_xray_uuid)

  log_step "3/4 · 生成配置与放行防火墙"
  state_set "XRAY_WS_PORT" "$port"
  state_set "XRAY_WS_PATH" "$path"
  state_set "XRAY_WS_HOST" "$host"
  state_set "XRAY_WS_CF_MODE" "https"
  state_set "XRAY_WS_INSTALLED" "1"
  rebuild_xray_config
  fw_allow "$port" "tcp" "vps_proxy_mgr_ws"
  ensure_tg_accel

  log_step "4/4 · 启动 Systemd 服务"
  write_xray_systemd

  echo
  log_ok "VLESS+WS 部署完成 · :${port}${path} · ${host} · 耗时 $(( $(date +%s) - t0 ))s"
  log_tip "CF 控制台：开启橙云 + SSL/TLS 设为 Full + 放行 TCP ${port}（含 IPv6）"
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
  rm -f "${XRAY_DIR}/ws-origin.crt" "${XRAY_DIR}/ws-origin.key" 2>/dev/null || true

  if is_reality_installed; then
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
  log_ok "VLESS+WS 已卸载"
}

#-------------------------------------------------------------------------------
#  Hysteria 2 安装与卸载（默认自动生成 Salamander 混淆密码）
#-------------------------------------------------------------------------------
install_hy2_binary() {
  if [[ -x "$HY2_BIN" ]] && "$HY2_BIN" version &>/dev/null; then
    log_ok "Hysteria2 核心已存在"
    return 0
  fi

  local arch asset_name tmp ver clean t
  local -a try_tags=()
  arch=$(detect_arch)
  case "$arch" in
    amd64) asset_name="hysteria-linux-amd64" ;;
    arm64) asset_name="hysteria-linux-arm64" ;;
  esac

  ver=$(github_latest_tag "$HY2_GITHUB_API" "hy2_ver" "${HY2_FALLBACK_TAGS[0]}" "hy2")
  clean=$(sanitize_release_tag "$ver" || true)
  if [[ -n "$clean" ]]; then
    ver="$clean"
  fi
  if [[ "$ver" != app/* ]]; then
    [[ "$ver" == v* ]] && ver="app/${ver}" || ver="app/v${ver}"
  fi
  if ! is_hy2_release_tag "$ver"; then
    ver="${HY2_FALLBACK_TAGS[0]}"
  fi
  try_tags=("$ver")
  for t in "${HY2_FALLBACK_TAGS[@]}"; do
    [[ "$t" == "$ver" ]] && continue
    try_tags+=("$t")
  done

  tmp=$(mktemp -d)
  if ! download_github_release "${tmp}/hy2" 2000000 "$HY2_REPO" "$asset_name" "${try_tags[@]}"; then
    rm -rf "$tmp"
    log_err "Hysteria2 下载失败"
    log_tip "手动下载 ${asset_name} → ${HY2_BIN}"
    die "请检查网络后重试"
  fi
  install -m 755 "${tmp}/hy2" "$HY2_BIN"
  rm -rf "$tmp"
  chmod +x "$HY2_BIN"
  log_ok "Hysteria2 核心已就绪"
}

gen_hy2_cert() {
  local pool=("fonts.gstatic.com" "ajax.googleapis.com" "static.hdslb.com" "res.wx.qq.com" "secure.gravatar.com" "releases.ubuntu.com")
  local masq_host err
  masq_host="${pool[$((RANDOM % ${#pool[@]}))]}"
  log_info "生成自签 TLS 证书 + 伪装站点 CN=${masq_host}"
  if ! err=$(openssl req -x509 -nodes -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 \
    -days 3650 \
    -keyout "${HY2_DIR}/server.key" \
    -out "${HY2_DIR}/server.crt" \
    -subj "/CN=${masq_host}" 2>&1); then
    log_err "openssl 生成 Hysteria2 自签证书失败: ${err}"
    die "无法生成 Hysteria2 TLS 证书，请检查 openssl 后重试"
  fi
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

# 端口跳跃 NAT 规则（PREROUTING 之后的部分）。以 %q 形式输出，可直接拼进命令行；
# 脚本自身和开机恢复脚本共用这一份定义，避免两处写法不一致。
_hy2_nat_rule() {
  local main_port="$1" hop_start="$2" hop_end="$3"
  printf '%q ' -p udp --dport "${hop_start}:${hop_end}" \
    -m comment --comment "vps_proxy_mgr_hy2_hop" -j REDIRECT --to-ports "$main_port"
}

# <bin> <op(-C|-A|-D)> <main_port> <hop_start> <hop_end>
_hy2_nat_op() {
  local bin="$1" op="$2" main_port="$3" hop_start="$4" hop_end="$5"
  local args=()
  read -r -a args <<< "$(_hy2_nat_rule "$main_port" "$hop_start" "$hop_end")"
  "$bin" -t nat "$op" PREROUTING "${args[@]}" 2>/dev/null
}

# 确保 NAT 规则存在，并用 -C 复核。结果写入 HY2_NAT_V4 / HY2_NAT_V6（ok|fail|skip）。
# 返回 0 表示至少一个地址族可用；容器/受限内核里写 NAT 会失败，这种情况下不能开跳跃。
_hy2_nat_ensure() {
  local main_port="$1" hop_start="$2" hop_end="$3"
  HY2_NAT_V4="skip"
  HY2_NAT_V6="skip"
  if command -v iptables &>/dev/null; then
    _hy2_nat_op iptables -C "$main_port" "$hop_start" "$hop_end" \
      || _hy2_nat_op iptables -A "$main_port" "$hop_start" "$hop_end" || true
    if _hy2_nat_op iptables -C "$main_port" "$hop_start" "$hop_end"; then HY2_NAT_V4="ok"; else HY2_NAT_V4="fail"; fi
  fi
  if command -v ip6tables &>/dev/null; then
    _hy2_nat_op ip6tables -C "$main_port" "$hop_start" "$hop_end" \
      || _hy2_nat_op ip6tables -A "$main_port" "$hop_start" "$hop_end" || true
    if _hy2_nat_op ip6tables -C "$main_port" "$hop_start" "$hop_end"; then HY2_NAT_V6="ok"; else HY2_NAT_V6="fail"; fi
  fi
  [[ "$HY2_NAT_V4" == "ok" || "$HY2_NAT_V6" == "ok" ]]
}

# NAT 规则不会随服务自启而恢复：生成幂等的恢复脚本 + 开机一次性服务，重启后端口跳跃仍然有效
write_hy2_hop_boot_files() {
  local main_port="$1" hop_start="$2" hop_end="$3" rule
  rule=$(_hy2_nat_rule "$main_port" "$hop_start" "$hop_end")
  rule="${rule% }"
  mkdir -p "$HY2_DIR"
  cat > "$HY2_HOP_BOOT_SH" <<EOF
#!/usr/bin/env bash
# Generated by vps_proxy_mgr v${SCRIPT_VERSION} — 开机恢复 Hysteria2 端口跳跃 NAT 规则
# 主端口 UDP ${main_port} · 跳跃段 UDP ${hop_start}-${hop_end}
set -u
rule="${rule}"
for bin in iptables ip6tables; do
  command -v "\$bin" >/dev/null 2>&1 || continue
  "\$bin" -t nat -C PREROUTING \${rule} 2>/dev/null && continue
  "\$bin" -t nat -A PREROUTING \${rule} 2>/dev/null \\
    || echo "hy2-hop-rules: \$bin 无法恢复端口跳跃 NAT 规则" >&2
done
exit 0
EOF
  chmod 700 "$HY2_HOP_BOOT_SH"

  cat > "/etc/systemd/system/${HY2_HOP_SVC}" <<EOF
[Unit]
Description=VPS Proxy Manager - Hysteria2 port hopping NAT rules
After=network-online.target
Wants=network-online.target
Before=${HY2_SVC}

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=${HY2_HOP_BOOT_SH}

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload 2>/dev/null || true
  systemctl enable "$HY2_HOP_SVC" >/dev/null 2>&1 \
    || log_warn "端口跳跃规则的开机自启设置失败（重启后需重新安装一次 Hysteria2 才能恢复跳跃）"
}

setup_hy2_port_hop() {
  local main_port="$1" hop_start="$2" hop_end="$3"
  local cmt="vps_proxy_mgr_hy2_hop"

  log_info "配置端口跳跃 NAT：UDP ${hop_start}-${hop_end} → UDP ${main_port}"
  if ! _hy2_nat_ensure "$main_port" "$hop_start" "$hop_end"; then
    log_err "端口跳跃 NAT 规则未能生效（IPv4: ${HY2_NAT_V4} / IPv6: ${HY2_NAT_V6}）"
    log_tip "LXC/OpenVZ 等容器通常没有 NAT 权限；仅用主端口同样可以正常使用"
    return 1
  fi
  if command -v netfilter-persistent &>/dev/null; then
    netfilter-persistent save >/dev/null 2>&1 || true
  fi
  write_hy2_hop_boot_files "$main_port" "$hop_start" "$hop_end"
  fw_allow_udp_range "$hop_start" "$hop_end" "$cmt"

  state_set "HY2_HOP" "1"
  state_set "HY2_HOP_START" "$hop_start"
  state_set "HY2_HOP_END" "$hop_end"
  # 哪个地址族的 NAT 真正可用，就只给哪个地址族的链接加 mport
  if [[ "$HY2_NAT_V4" == "ok" ]]; then state_set "HY2_HOP_V4" "1"; else state_set "HY2_HOP_V4" "0"; fi
  if [[ "$HY2_NAT_V6" == "ok" ]]; then state_set "HY2_HOP_V6" "1"; else state_set "HY2_HOP_V6" "0"; fi
  log_ok "端口跳跃已启用: UDP ${hop_start}-${hop_end} → ${main_port}"
  [[ "$HY2_NAT_V4" == "ok" ]] || log_warn "IPv4 侧端口跳跃 NAT 未生效：IPv4 链接将只使用主端口 UDP ${main_port}"
  [[ "$HY2_NAT_V6" == "ok" ]] || log_warn "IPv6 侧端口跳跃 NAT 未生效：IPv6 链接将只使用主端口 UDP ${main_port}"
  return 0
}

remove_hy2_port_hop() {
  local main_port hop_start hop_end cmt="vps_proxy_mgr_hy2_hop"
  main_port=$(state_get "HY2_PORT")
  hop_start=$(state_get "HY2_HOP_START")
  hop_end=$(state_get "HY2_HOP_END")

  # 开机恢复用的服务与脚本一并清掉（先 stop：oneshot + RemainAfterExit 的单元停掉后才算真正结束）
  if svc_exists "$HY2_HOP_SVC"; then
    systemctl stop "$HY2_HOP_SVC" 2>/dev/null || true
    systemctl disable "$HY2_HOP_SVC" 2>/dev/null || true
    rm -f "/etc/systemd/system/${HY2_HOP_SVC}"
    systemctl daemon-reload 2>/dev/null || true
  fi
  rm -f "$HY2_HOP_BOOT_SH" 2>/dev/null || true

  if [[ -z "$hop_start" || -z "$hop_end" ]]; then
    [[ "${PURGING:-0}" != "1" ]] && state_set "HY2_HOP" "0"
    return 0
  fi

  if [[ -n "$main_port" ]]; then
    if command -v iptables &>/dev/null; then
      while _hy2_nat_op iptables -C "$main_port" "$hop_start" "$hop_end"; do
        _hy2_nat_op iptables -D "$main_port" "$hop_start" "$hop_end" || break
      done
    fi
    if command -v ip6tables &>/dev/null; then
      while _hy2_nat_op ip6tables -C "$main_port" "$hop_start" "$hop_end"; do
        _hy2_nat_op ip6tables -D "$main_port" "$hop_start" "$hop_end" || break
      done
    fi
  fi

  fw_remove_udp_range "$hop_start" "$hop_end" "$cmt" || true
  fw_state_drop "range:${hop_start}-${hop_end}" "udp"
  if command -v netfilter-persistent &>/dev/null; then
    netfilter-persistent save >/dev/null 2>&1 || true
  fi

  if [[ "${PURGING:-0}" != "1" ]]; then
    state_set "HY2_HOP" "0"
    state_set "HY2_HOP_START" ""
    state_set "HY2_HOP_END" ""
    state_set "HY2_HOP_V4" ""
    state_set "HY2_HOP_V6" ""
  fi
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

  # Hy2 默认自动生成 Salamander 混淆密码（若已存在则沿用）
  obfs_pass=$(state_get "HY2_OBFS")
  if [[ -z "$obfs_pass" ]]; then
    obfs_pass=$(rand_password 20)
    state_set "HY2_OBFS" "$obfs_pass"
  fi

  obfs_block=$(cat <<OBFS
# Salamander 混淆 — 默认开启，抗 UDP 特征识别与 QoS
obfs:
  type: salamander
  salamander:
    password: "${obfs_pass}"
OBFS
)

  masq=$(state_get "HY2_MASQ")
  [[ -z "$masq" ]] && masq="https://www.apple.com"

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
  log_info "Hy2 档位=${tier} · 网卡≈${nic_mbps}Mbps · 带宽上限 ${bw_up}"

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

  systemctl daemon-reload 2>/dev/null || true
  systemctl enable "$HY2_SVC" >/dev/null 2>&1 || log_warn "设置 Hysteria2 开机自启失败（不影响本次运行）"
  systemctl restart "$HY2_SVC" 2>/dev/null || true
  sleep 1
  if svc_active "$HY2_SVC"; then
    log_ok "Hysteria2 服务已启动 (${HY2_SVC})"
  else
    log_err "Hysteria2 启动失败，最近日志："
    journalctl -u "$HY2_SVC" -n 30 --no-pager 2>/dev/null || true
    die "请检查 Hysteria2 配置后重试"
  fi
}

install_hysteria2() {
  local t0 port hop_on="0" hop_range hop_start hop_end default_obfs custom_obfs oldp
  t0=$(date +%s)
  ui_section "安装 Hysteria 2" "QUIC / UDP · 默认 Salamander 混淆 · 可选端口跳跃"
  ensure_sandbox
  install_deps

  if is_hy2_installed || svc_exists "$HY2_SVC"; then
    log_warn "检测到已安装 Hysteria2"
    if ! confirm "覆盖重装？"; then
      return 0
    fi
    oldp=$(state_get "HY2_PORT")
    remove_hy2_port_hop || true
    [[ -n "$oldp" ]] && fw_remove "$oldp" "udp" "vps_proxy_mgr_hy2" || true
    if svc_exists "$HY2_SVC"; then
      systemctl stop "$HY2_SVC" 2>/dev/null || true
      systemctl disable "$HY2_SVC" 2>/dev/null || true
      rm -f "/etc/systemd/system/${HY2_SVC}"
      systemctl daemon-reload 2>/dev/null || true
    fi
    state_set "HY2_INSTALLED" "0"
  fi

  log_step "1/4 · 配置端口、Salamander 混淆与端口跳跃"
  port=$(pick_port "udp" "Hysteria2 主端口")

  # 默认自动生成 Salamander 混淆密码，允许用户回车采用或自定义
  default_obfs=$(state_get "HY2_OBFS")
  [[ -z "$default_obfs" ]] && default_obfs=$(rand_password 20)
  custom_obfs=$(ask "Salamander 混淆密码（默认自动生成，直接回车采用）" "$default_obfs")
  custom_obfs=$(echo "$custom_obfs" | tr -d '[:space:]')
  if [[ -z "$custom_obfs" ]]; then
    custom_obfs=$(rand_password 20)
  elif [[ "$custom_obfs" != "$default_obfs" && ! "$custom_obfs" =~ ^[A-Za-z0-9._~-]{8,64}$ ]]; then
    # 引号、冒号、井号之类会破坏 YAML（服务直接起不来），也会让分享链接解析出错；太短则混淆形同虚设。
    # 沿用原密码时不校验，兼容旧安装
    log_warn "混淆密码只能使用字母、数字和 . _ ~ -（8–64 位），已改用默认值"
    custom_obfs="$default_obfs"
  fi
  state_set "HY2_OBFS" "$custom_obfs"
  log_ok "Salamander 混淆密码已就绪（默认自动生成）"

  if confirm "启用端口跳跃 Port Hopping？（推荐，抗 UDP 限速与 QoS）"; then
    hop_on="1"
    hop_range=$(random_hop_range "$port")
    hop_range=$(ask "跳跃端口段 start-end" "$hop_range")
    if [[ "$hop_range" =~ ^([0-9]+)-([0-9]+)$ ]]; then
      hop_start=$(( 10#${BASH_REMATCH[1]} ))
      hop_end=$(( 10#${BASH_REMATCH[2]} ))
      if (( hop_start >= hop_end || hop_start < 1 || hop_end > 65535 )); then
        log_warn "端口段无效，已跳过端口跳跃"
        hop_on="0"
      elif (( port >= hop_start && port <= hop_end )); then
        log_warn "主端口 ${port} 落在跳跃段内，已跳过端口跳跃"
        hop_on="0"
      fi
    else
      log_warn "端口段格式应为 30000-32000，已跳过端口跳跃"
      hop_on="0"
    fi
  fi

  log_step "2/4 · 部署 Hysteria2 核心与伪装证书"
  install_hy2_binary
  gen_hy2_cert

  log_step "3/4 · 生成配置、放行端口与应用内核优化"
  write_hy2_config "$port"
  fw_allow "$port" "udp" "vps_proxy_mgr_hy2"
  if [[ "$hop_on" == "1" ]] && ! setup_hy2_port_hop "$port" "$hop_start" "$hop_end"; then
    # NAT 没生效就不能在链接里宣告跳跃段：客户端会往没有转发的端口发包，表现为“能导入但连不上”
    hop_on="0"
    log_warn "已关闭端口跳跃，Hysteria2 仍可通过主端口 UDP ${port} 正常使用"
  fi
  if [[ "$hop_on" != "1" ]]; then
    state_set "HY2_HOP" "0"
    state_set "HY2_HOP_START" ""
    state_set "HY2_HOP_END" ""
    state_set "HY2_HOP_V4" ""
    state_set "HY2_HOP_V6" ""
  fi
  ensure_tg_accel
  state_set "HY2_INSTALLED" "1"

  log_step "4/4 · 启动 Systemd 服务"
  write_hy2_systemd

  echo
  log_ok "Hysteria2 部署完成 · 主端口 UDP ${C_GREEN}${port}${C_RESET} · 混淆 Salamander · 耗时 $(( $(date +%s) - t0 ))s"
  [[ "$hop_on" == "1" ]] && log_ok "端口跳跃区间: UDP ${hop_start}-${hop_end} → ${port}"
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
    systemctl daemon-reload 2>/dev/null || true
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
  state_set "HY2_HOP_V4" ""
  state_set "HY2_HOP_V6" ""
  cleanup_tg_if_idle
  log_ok "Hysteria2 已卸载"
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

purge_all_script_artifacts() {
  PURGING=1
  log_step "彻底清理脚本产生的全部文件与规则"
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
  if svc_exists "$HY2_HOP_SVC"; then
    systemctl stop "$HY2_HOP_SVC" 2>/dev/null || true
    systemctl disable "$HY2_HOP_SVC" 2>/dev/null || true
    rm -f "/etc/systemd/system/${HY2_HOP_SVC}"
  fi
  systemctl daemon-reload 2>/dev/null || true
  rm -f "$XRAY_BIN" "$HY2_BIN"
  if [[ -f "$SYSCTL_FILE" ]]; then
    rm -f "$SYSCTL_FILE"
    sysctl --system >/dev/null 2>&1 || true
  fi
  rm -f /etc/apt/sources.list.d/vps-cloudflare-warp.list 2>/dev/null || true
  rm -rf "$SANDBOX_ROOT"
  log_ok "已清理 ${SANDBOX_ROOT}、二进制、systemd 服务、sysctl 与防火墙规则"
}

#-------------------------------------------------------------------------------
#  客户端分享链接、二维码与诊断
#-------------------------------------------------------------------------------
urlencode() {
  local s="$1" mode="${2:-}" out=""
  # 第二个参数传 keep-slash 时保留 /（WebSocket 路径用）：NekoBox / v2rayN 解析查询参数时
  # 都会做百分号解码，而少数客户端不解码，保留 / 对两边都兼容
  if command -v jq &>/dev/null; then
    out=$(jq -rn --arg s "$s" '$s|@uri' 2>/dev/null) || out=""
  fi
  if [[ -n "$out" ]]; then
    [[ "$mode" == "keep-slash" ]] && out="${out//%2F//}"
    echo "$out"
    return 0
  fi
  local i c hex
  local LC_ALL=C
  for (( i=0; i<${#s}; i++ )); do
    c="${s:i:1}"
    case "$c" in
      [a-zA-Z0-9.~_-]) out+="$c" ;;
      /)
        if [[ "$mode" == "keep-slash" ]]; then out+="$c"; else out+="%2F"; fi
        ;;
      *)
        printf -v hex '%%%02X' "'${c}"
        out+="${hex}"
        ;;
    esac
  done
  echo "$out"
}

share_write_header() {
  [[ "${PURGING:-0}" == "1" ]] && return 0
  mkdir -p "$SHARE_DIR"
  {
    echo "# VPS Proxy Manager v${SCRIPT_VERSION} · $(date '+%F %T %z')"
    echo "# 完整导入链接 · chmod 600 · 卸载协议时自动更新/清理"
    echo "# 可直接从文件导入 NekoBox（PC/安卓）或 v2rayN；以 # 开头的行会被客户端忽略"
    echo "# sudo cat ${SHARE_LINKS}"
    echo
  } > "$SHARE_LINKS"
  chmod 600 "$SHARE_LINKS"
}

share_append_link() {
  [[ "${PURGING:-0}" == "1" ]] && return 0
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
    log_ok "链接已保存至: ${SHARE_LINKS}"
  fi
}

# 重写分享文件。与屏幕展示走同一套 build_*_link + share_addrs，
# 保证“卸载某个协议”之后其余协议的 IPv4/IPv6 链接一条不少
refresh_share_file() {
  [[ "${PURGING:-0}" == "1" ]] && return 0
  if ! any_protocol_installed; then
    rm -rf "$SHARE_DIR"
    return 0
  fi
  share_write_header
  local addr ip4 host
  if is_reality_installed; then
    for addr in $(share_addrs); do
      share_append_link "REALITY" "$(build_vless_link "$addr")"
    done
  fi
  if is_ws_installed; then
    host=$(state_get "XRAY_WS_HOST")
    ip4=$(get_public_ipv4 2>/dev/null || true)
    share_append_link "VLESS-WS-CF" "$(build_ws_link "$host")"
    share_append_link "VLESS-WS-direct" "$(build_ws_link "${ip4:-$host}" "direct")"
  fi
  if is_hy2_installed; then
    for addr in $(share_addrs); do
      share_append_link "Hysteria2" "$(build_hy2_link "$addr")"
    done
  fi
  chmod 600 "$SHARE_LINKS" 2>/dev/null || true
}

build_vless_link() {
  local ip host uuid port pub sni short_id name tag
  ip="${1:-}"
  [[ -z "$ip" ]] && ip=$(get_public_ip)
  host=$(format_host_for_uri "$ip")
  uuid=$(state_get "XRAY_UUID")
  port=$(state_get "XRAY_PORT")
  pub=$(state_get "XRAY_PUBKEY")
  sni=$(state_get "XRAY_SNI")
  short_id=$(state_get "XRAY_SHORTID")
  # 节点名也是二维码内容的一部分，尽量短，二维码才小、才好扫
  if is_ipv6 "$ip"; then
    tag="REALITY-v6"
  else
    tag="REALITY-v4"
  fi
  name=$(urlencode "$tag")
  echo "vless://${uuid}@${host}:${port}?encryption=none&flow=xtls-rprx-vision&security=reality&sni=${sni}&fp=chrome&pbk=${pub}&sid=${short_id}&type=tcp#${name}"
}

build_hy2_link() {
  local ip host port pass name tag qs obfs hop_s hop_e masq_url masq_host hop_ok="0"
  ip="${1:-}"
  [[ -z "$ip" ]] && ip=$(get_public_ip)
  host=$(format_host_for_uri "$ip")
  port=$(state_get "HY2_PORT")
  pass=$(state_get "HY2_PASSWORD")
  obfs=$(state_get "HY2_OBFS")
  hop_s=$(state_get "HY2_HOP_START")
  hop_e=$(state_get "HY2_HOP_END")
  masq_url=$(state_get "HY2_MASQ")
  masq_host=$(printf '%s' "$masq_url" | sed -E 's|^https?://([^/:]+).*|\1|')
  [[ -z "$masq_host" ]] && masq_host="fonts.gstatic.com"

  if is_ipv6 "$ip"; then
    tag="Hy2-v6"
  else
    tag="Hy2-v4"
  fi
  # mport 是 NekoBox（PC/安卓）与 v2rayN 共同识别的端口跳跃参数。
  # 只给 NAT 真正生效的地址族加；旧版本安装没有 V4/V6 标记时按可用处理
  if [[ "$(state_get HY2_HOP)" == "1" && -n "$hop_s" && -n "$hop_e" ]]; then
    if is_ipv6 "$ip"; then
      [[ "$(state_get HY2_HOP_V6)" != "0" ]] && hop_ok="1"
    else
      [[ "$(state_get HY2_HOP_V4)" != "0" ]] && hop_ok="1"
    fi
  fi
  qs="insecure=1&sni=${masq_host}"
  if [[ "$hop_ok" == "1" ]]; then
    qs+="&mport=${hop_s}-${hop_e}"
    tag="${tag}-hop"
  fi
  if [[ -n "$obfs" ]]; then
    qs+="&obfs=salamander&obfs-password=$(urlencode "$obfs")"
  fi
  name=$(urlencode "$tag")
  echo "hysteria2://$(urlencode "$pass")@${host}:${port}?${qs}#${name}"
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
  enc_path=$(urlencode "$path" "keep-slash")
  enc_host=$(urlencode "$host_hdr")
  h=$(format_host_for_uri "$addr")
  if [[ "$mode" == "direct" ]]; then
    name=$(urlencode "VLESS-WS-direct")
    # 源站是自签证书，直连必须跳过校验。allowInsecure 是 v2rayN / NekoBox 的写法
    # （PC 端 NekoBox 只要该参数非空即开启，安卓端认 1/true），insecure 是 sing-box 系客户端的写法；
    # 两端各读各的，多带一个不影响，这样直连链接在哪边都不会因为证书校验失败而连不上
    echo "vless://${uuid}@${h}:${port}?encryption=none&security=tls&type=ws&host=${enc_host}&path=${enc_path}&sni=${enc_host}&fp=chrome&allowInsecure=1&insecure=1#${name}"
  else
    name=$(urlencode "VLESS-WS-CF")
    echo "vless://${uuid}@${h}:${port}?encryption=none&security=tls&type=ws&host=${enc_host}&path=${enc_path}&sni=${enc_host}&fp=chrome#${name}"
  fi
}

# 去掉 ANSI 转义后的可见宽度（逐行取最大值）
_qr_visible_width() {
  local line max=0 probe=$'\xe2\x96\x88' utf8=1
  # 未配置 UTF-8 locale 的会话（LANG 为空即 C locale）里 ${#line} 数的是字节，一个方块字符会被算成 3 列；
  # 这时先去掉 UTF-8 续字节再数，两种 locale 下得到的都是字符数
  [[ "${#probe}" == "1" ]] || utf8=0
  while IFS= read -r line || [[ -n "$line" ]]; do
    line=$(printf '%s' "$line" | sed $'s/\e\\[[0-9;]*m//g')
    (( utf8 )) || line="${line//[$'\x80'-$'\xbf']/}"
    (( ${#line} > max )) && max=${#line}
  done
  echo "$max"
}

# 控制终端的 "行 列"；拿不到（管道/无 tty）时输出为空
_term_size() {
  [[ -r /dev/tty && -w /dev/tty ]] || return 0
  stty size < /dev/tty 2>/dev/null || true
}

# 渲染二维码文本：纠错级别 L（同样的内容二维码更小，手机更容易扫）
_qr_render() {
  local content="$1" margin="${2:-2}" qr=""
  qr=$(qrencode -t ANSIUTF8 -l L -m "$margin" "$content" 2>/dev/null) \
    && { printf '%s\n' "$qr"; return 0; }
  # 终端不支持半块字符配色时的退路
  qrencode -t UTF8 -l L -m "$margin" "$content" 2>/dev/null \
    || qrencode -t ANSIUTF8 "$content" 2>/dev/null \
    || qrencode -t UTF8 "$content" 2>/dev/null \
    || true
}

print_qr() {
  local content="$1" title="${2:-QR}"
  if ! command -v qrencode &>/dev/null; then
    log_warn "未安装 qrencode，跳过二维码（apt install qrencode）"
    return 0
  fi
  local qr rows="" cols="" width=0 lines=0
  read -r rows cols < <(_term_size) || true
  qr=$(_qr_render "$content" 2)
  if [[ -z "$qr" ]]; then
    log_warn "二维码生成失败，请直接复制链接导入"
    return 0
  fi
  # 二维码一旦被折行或截断就无法识别：先量一下放不放得下，
  # 终端较窄时把留白边距从 2 降到 1，仍然放不下就明确提示
  if [[ "$cols" =~ ^[0-9]+$ ]]; then
    width=$(printf '%s\n' "$qr" | _qr_visible_width)
    if (( cols < width + 2 )); then
      qr=$(_qr_render "$content" 1)
      width=$(printf '%s\n' "$qr" | _qr_visible_width)
    fi
  fi
  if [[ "$rows" =~ ^[0-9]+$ && "$cols" =~ ^[0-9]+$ ]]; then
    lines=$(printf '%s\n' "$qr" | wc -l)
    if (( cols < width + 2 )); then
      log_warn "二维码宽 ${width} 列，当前终端只有 ${cols} 列，终端列数不足会被折行而无法扫描：请把窗口拉宽，或直接复制链接导入"
    elif (( rows < lines + 1 )); then
      log_warn "二维码高 ${lines} 行，当前终端只有 ${rows} 行，显示不完整：请先把窗口拉高/最大化再扫码，或直接复制链接导入"
    fi
  fi
  echo -e "  ${C_BOLD}--- ${title} 二维码 ---${C_RESET}"
  printf '%s\n' "$qr"
}

emit_link_block() {
  local title="$1" link="$2"
  share_append_link "$title" "$link"
  echo -e "  ${C_CYAN}${title}${C_RESET}"
  echo "  $link"
  echo
  print_qr "$link" "$title"
  echo
}

show_xray_link() {
  is_reality_installed || return 0
  local addr addrs first=1
  ui_section "REALITY-Vision 节点信息"
  print_address_summary
  emit_line "端口    " "${C_GREEN}$(state_get XRAY_PORT)${C_RESET}  flow=xtls-rprx-vision"
  emit_line "UUID    " "$(state_get XRAY_UUID)"
  emit_line "SNI     " "$(state_get XRAY_SNI)"
  emit_line "PBK     " "$(state_get XRAY_PUBKEY)"
  emit_line "SID     " "$(state_get XRAY_SHORTID)  fp=chrome"
  hr
  addrs=$(share_addrs)
  # 没有检测到任何公网地址时的兜底（地址会是 127.0.0.1，上面的地址栏已提示需要手改）
  [[ -z "$addrs" ]] && addrs=$(get_public_ip)
  for addr in $addrs; do
    if (( first )); then
      emit_link_block "REALITY 导入链接" "$(build_vless_link "$addr")"
      first=0
    else
      emit_link_block "REALITY IPv6 备用" "$(build_vless_link "$addr")"
    fi
  done
}

show_hy2_link() {
  is_hy2_installed || return 0
  local addr addrs first=1 masq_url masq_host hop_s hop_e
  masq_url=$(state_get "HY2_MASQ")
  masq_host=$(printf '%s' "$masq_url" | sed -E 's|^https?://([^/:]+).*|\1|')
  [[ -z "$masq_host" ]] && masq_host="fonts.gstatic.com"

  ui_section "Hysteria 2 节点信息"
  print_address_summary
  emit_line "主端口  " "${C_GREEN}$(state_get HY2_PORT)/UDP${C_RESET}"
  if [[ "$(state_get HY2_HOP)" == "1" ]]; then
    hop_s=$(state_get HY2_HOP_START); hop_e=$(state_get HY2_HOP_END)
    emit_line "端口跳跃" "UDP ${hop_s}-${hop_e} → 主端口（NekoBox 链接参数 mport）"
  else
    emit_line "端口跳跃" "未启用"
  fi
  emit_line "密码    " "$(state_get HY2_PASSWORD)"
  emit_line "混淆    " "salamander · $(state_get HY2_OBFS)"
  emit_line "SNI/伪装" "${masq_host} · insecure=1（自签证书，客户端需跳过校验）"
  local _tier _bw
  _tier=$(state_get HY2_TIER); _bw=$(state_get HY2_BW)
  [[ -n "$_tier" ]] && emit_line "档位    " "${_tier} · ${_bw:-auto}"
  hr
  addrs=$(share_addrs)
  [[ -z "$addrs" ]] && addrs=$(get_public_ip)
  for addr in $addrs; do
    if (( first )); then
      emit_link_block "Hysteria2 导入链接" "$(build_hy2_link "$addr")"
      first=0
    else
      emit_link_block "Hysteria2 IPv6 备用" "$(build_hy2_link "$addr")"
    fi
  done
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
  tip4=$(get_public_ipv4 2>/dev/null || true)
  tip6=$(get_public_ipv6 2>/dev/null || true)

  ui_section "VLESS + WebSocket (CF Full)"
  emit_line "UUID    " "$uuid"
  emit_line "源站    " "https :${port}${path}"
  emit_line "链接端口" "${port}（CF/直连均用此端口，= 源站监听）"
  emit_line "Host/SNI" "$host"
  emit_line "客户端  " "域名/优选IP · ${port} · TLS · 无 flow"
  emit_line "直连调试" "IP:${port} · TLS · 跳过证书校验 · 无 flow"
  emit_line "CF SSL  " "Full · 橙云 · 安全组 ${port}/tcp"
  if [[ "$port" != "443" ]]; then
    emit_line "注意    " "链接端口=${port} 非 443；强行改 443 会 521（除非 Origin Rule→${port}）"
  fi
  [[ -n "$tip4" ]] && emit_line "DNS A   " "$tip4"
  [[ -n "$tip6" ]] && emit_line "DNS AAAA" "$tip6"
  hr
  emit_link_block "VLESS-WS-CF" "$link_cf"
  emit_link_block "VLESS-WS-direct(调试)" "$link_direct"
}

# NekoBox（PC 版 NekoRay / 安卓版 NekoBox for Android）的导入方式
nekobox_import_tips() {
  echo
  log_tip "${C_BOLD}NekoBox 导入${C_RESET}${C_DIM}（链接已按 NekoBox PC/安卓两端的解析规则核对）${C_RESET}"
  log_tip "PC 端  ：复制上面的链接 → 主界面「从剪贴板添加」；或用「扫描 QR Code」对准屏幕二维码"
  log_tip "安卓端 ：主界面「添加服务器配置」→「扫描二维码」对准屏幕二维码；或复制链接后从剪贴板导入"
  log_tip "小提示 ：二维码显示不全时把终端窗口拉大再扫；全部节点可一次导出：sudo cat ${SHARE_LINKS}"
}

show_all_links() {
  local any=0
  is_reality_installed && any=1
  is_ws_installed && any=1
  is_hy2_installed && any=1
  if [[ $any -eq 0 ]]; then
    ui_section "节点链接"
    log_warn "尚未安装任何协议"
    return 0
  fi
  share_write_header
  show_xray_link
  show_ws_link
  show_hy2_link
  share_flush_notice
  nekobox_import_tips
}

run_diagnose() {
  ui_section "系统与协议连通诊断"
  if svc_active "$XRAY_SVC" 2>/dev/null; then log_ok "Xray 服务运行中"; else log_info "Xray 服务未运行"; fi
  if svc_active "$HY2_SVC" 2>/dev/null; then log_ok "Hysteria2 服务运行中"; else log_info "Hysteria2 服务未运行"; fi
  if command -v ss &>/dev/null; then
    ss -lntup 2>/dev/null | grep -E 'vps_xray|vps_hysteria' | awk '{print "  "$1,$5}' || true
  fi
  if is_ws_installed; then
    local wp code
    wp=$(state_get XRAY_WS_PORT)
    if _is_cf_https_port "$wp"; then
      log_ok "WS 源站端口 :${wp} 符合 CF HTTPS 回源列表"
    else
      log_err "WS 源站端口 :${wp} 不在 CF HTTPS 回源列表"
    fi
    code=$(curl -skS -o /dev/null -w '%{http_code}' --connect-timeout 2 \
      -H "Connection: Upgrade" -H "Upgrade: websocket" \
      -H "Sec-WebSocket-Version: 13" -H "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==" \
      -H "Sec-WebSocket-Protocol: binary" \
      -H "Host: $(state_get XRAY_WS_HOST)" \
      "https://127.0.0.1:${wp}$(state_get XRAY_WS_PATH)" 2>/dev/null) || true
    # curl 连不上时 -w 仍会输出 000 且退出码非 0：只取第一行，拿不到三位状态码一律按 000 处理
    code="${code%%$'\n'*}"
    [[ "$code" =~ ^[0-9]{3}$ ]] || code="000"
    if [[ "$code" == "101" ]]; then
      log_ok "本机 WS 握手返回 101"
    elif [[ "$code" == "400" || "$code" == "000" ]]; then
      log_tip "本机探测返回 ${code}（端口已监听则可忽略；以 CF Full 实际连接为准）"
    else
      log_warn "本机 WS 探测返回 HTTP ${code}"
    fi
  fi
  if is_hy2_installed; then
    log_ok "Hy2 主端口 :$(state_get HY2_PORT)/udp · hop=$(state_get HY2_HOP) · obfs=salamander"
    local hp hs he hv4="skip" hv6="skip"
    if [[ "$(state_get HY2_HOP)" == "1" ]]; then
      # NAT 规则在重启后可能丢失：只检查不改写，丢了带 mport 的链接会连不上
      hp=$(state_get HY2_PORT); hs=$(state_get HY2_HOP_START); he=$(state_get HY2_HOP_END)
      if command -v iptables &>/dev/null; then
        _hy2_nat_op iptables -C "$hp" "$hs" "$he" && hv4="ok" || hv4="missing"
      fi
      if command -v ip6tables &>/dev/null; then
        _hy2_nat_op ip6tables -C "$hp" "$hs" "$he" && hv6="ok" || hv6="missing"
      fi
      if [[ "$hv4" != "missing" && "$hv6" != "missing" ]]; then
        log_ok "端口跳跃 NAT 规则在位（IPv4: ${hv4} / IPv6: ${hv6}）"
      else
        log_err "端口跳跃 NAT 规则缺失（IPv4: ${hv4} / IPv6: ${hv6}），带 mport 的链接会连不上"
        log_tip "重新安装一次 Hysteria2 即可恢复（主菜单 → 安装 → 2）"
      fi
      if svc_exists "$HY2_HOP_SVC"; then
        log_ok "开机自动恢复跳跃规则：${HY2_HOP_SVC}"
      else
        log_warn "未安装开机自动恢复规则（${HY2_HOP_SVC}）"
      fi
    fi
  fi
  # 最后显式 return 0：函数末尾若是会失败的 && 短语，返回码会传出去被 set -e 当成致命错误
  # （分享文件不存在时，菜单里的“诊断”和 --diagnose 都会因此直接退出）
  if [[ -f "$SHARE_LINKS" ]]; then
    log_tip "已保存分享文件: cat ${SHARE_LINKS}"
  fi
  return 0
}

#-------------------------------------------------------------------------------
#  服务管理与安装/卸载菜单
#-------------------------------------------------------------------------------
service_menu() {
  while true; do
    ui_section "服务运维管理"
    echo -e "  ${C_WHITE}[1]${C_RESET}  重启全部已装服务"
    echo -e "  ${C_WHITE}[2]${C_RESET}  停止全部服务"
    echo -e "  ${C_WHITE}[3]${C_RESET}  查看 systemctl 状态"
    echo -e "  ${C_WHITE}[4]${C_RESET}  仅重启 Xray"
    echo -e "  ${C_WHITE}[5]${C_RESET}  仅重启 Hysteria2"
    echo -e "  ${C_WHITE}[6]${C_RESET}  连通诊断"
    echo -e "  ${C_WHITE}[7]${C_RESET}  查看最近错误日志"
    echo -e "  ${C_WHITE}[0]${C_RESET}  返回主菜单"
    echo
    local c
    c=$(ask "选择操作" "0")
    case "$c" in
      1)
        svc_action restart "$XRAY_SVC" "Xray 已重启" "重启 Xray 失败"
        svc_action restart "$HY2_SVC" "Hy2 已重启" "重启 Hy2 失败"
        ;;
      2)
        svc_action stop "$XRAY_SVC" "Xray 已停止" "停止 Xray 失败"
        svc_action stop "$HY2_SVC" "Hy2 已停止" "停止 Hy2 失败"
        ;;
      3)
        svc_exists "$XRAY_SVC" && systemctl --no-pager -l status "$XRAY_SVC" || true
        svc_exists "$HY2_SVC" && systemctl --no-pager -l status "$HY2_SVC" || true
        ;;
      4) svc_action restart "$XRAY_SVC" "Xray 已重启" "重启 Xray 失败" "Xray 未安装，没有可重启的服务" ;;
      5) svc_action restart "$HY2_SVC" "Hy2 已重启" "重启 Hy2 失败" "Hysteria2 未安装，没有可重启的服务" ;;
      6) run_diagnose ;;
      7)
        echo
        [[ -f "${LOG_DIR}/xray-error.log" ]] && { log_info "xray-error.log (尾部 30 行):"; tail -n 30 "${LOG_DIR}/xray-error.log" 2>/dev/null | sed 's/^/    /' || true; }
        journalctl -u "$XRAY_SVC" -u "$HY2_SVC" -n 40 --no-pager 2>/dev/null | sed 's/^/    /' || true
        ;;
      0|q|Q) return 0 ;;
      *) log_warn "请输入 0–7" ;;
    esac
    echo
  done
}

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
  ui_section "安装代理协议" "支持单选、多选（如 13）或 a 全选"
  printf "  ${C_WHITE}[1]${C_RESET}  REALITY-Vision  %b%s\n" "$(status_label xray)" "$(status_extra xray)"
  printf "  ${C_WHITE}[2]${C_RESET}  Hysteria 2      %b%s\n" "$(status_label hy2)" "$(status_extra hy2)"
  printf "  ${C_WHITE}[3]${C_RESET}  VLESS-WS (CF)   %b%s\n" "$(status_label ws)" "$(status_extra ws)"
  hr
  echo -e "  ${C_DIM}输入编号组合（如 123）、a 全选，或 0 返回${C_RESET}"
  echo
  raw=$(ask "安装协议" "")
  [[ -z "$raw" || "$raw" == "0" || "${raw,,}" == "q" ]] && { log_info "已取消"; return 0; }
  if ! picks=$(parse_multi_choice "$raw" "123"); then
    log_warn "请输入 1/2/3，多选如 13 或 a 全选"
    return 0
  fi
  for p in $picks; do
    case "$p" in
      1) names+="REALITY " ;;
      2) names+="Hy2 " ;;
      3) names+="VLESS-WS " ;;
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
    esac
  done
  echo
  log_ok "所选协议安装完成 · 总耗时 $(( $(date +%s) - t0 ))s"
  # 统一按当前状态重写分享文件：跳过重装的协议，其链接也不会从文件里消失
  refresh_share_file
  share_flush_notice
  nekobox_import_tips
}

menu_uninstall() {
  local ids=() labels=() allow="" i=0 names="" raw picks p idx
  ui_section "卸载代理协议" "仅列出当前已安装组件"
  if is_reality_installed; then
    i=$((i + 1)); ids+=("reality"); labels+=("REALITY"); allow+="$i"
    printf "  ${C_WHITE}[%d]${C_RESET}  REALITY-Vision  %b%s\n" "$i" "$(status_label xray)" "$(status_extra xray)"
  fi
  if is_hy2_installed; then
    i=$((i + 1)); ids+=("hy2"); labels+=("Hy2"); allow+="$i"
    printf "  ${C_WHITE}[%d]${C_RESET}  Hysteria 2      %b%s\n" "$i" "$(status_label hy2)" "$(status_extra hy2)"
  fi
  if is_ws_installed; then
    i=$((i + 1)); ids+=("ws"); labels+=("VLESS-WS"); allow+="$i"
    printf "  ${C_WHITE}[%d]${C_RESET}  VLESS-WS (CF)   %b%s\n" "$i" "$(status_label ws)" "$(status_extra ws)"
  fi

  if [[ $i -eq 0 ]]; then
    echo
    log_warn "当前没有已安装的协议"
    if [[ -d "$SANDBOX_ROOT" ]] && confirm "检测到残留目录 ${SANDBOX_ROOT}，是否彻底清理？"; then
      purge_all_script_artifacts
    fi
    return 0
  fi

  hr
  echo -e "  ${C_DIM}多选编号 · 全选 ${C_CYAN}a${C_DIM} · 返回 ${C_CYAN}0${C_RESET}"
  echo
  raw=$(ask "要卸载哪些" "")
  [[ -z "$raw" || "$raw" == "0" || "${raw,,}" == "q" ]] && { log_info "已取消"; return 0; }
  if ! picks=$(parse_multi_choice "$raw" "$allow"); then
    log_warn "只能选择上面已列出的编号"
    return 0
  fi
  for p in $picks; do
    idx=$((p - 1))
    names+="${labels[idx]} "
  done
  if ! confirm "确认卸载 ${C_BOLD}${names}${C_RESET}？"; then
    log_info "已取消"
    return 0
  fi

  for p in $picks; do
    idx=$((p - 1))
    case "${ids[idx]}" in
      reality) uninstall_reality || true ;;
      hy2)     uninstall_hysteria2 || true ;;
      ws)      uninstall_vless_ws || true ;;
    esac
  done

  if ! any_protocol_installed; then
    purge_all_script_artifacts
    log_ok "已全部卸载并清理脚本残留文件"
  else
    refresh_share_file 2>/dev/null || true
    log_ok "卸载完成 · 已刷新分享链接文件"
  fi
}

#-------------------------------------------------------------------------------
#  主菜单与命令行入口
#-------------------------------------------------------------------------------
print_banner() {
  clear 2>/dev/null || true
  echo
  hr
  echo -e "  ${C_BOLD}${C_WHITE}Proxy Manager${C_RESET} ${C_CYAN}v${SCRIPT_VERSION}${C_RESET}  ${C_DIM}· Debian 代理与传输优化管理${C_RESET}"
  hr
  printf "  REALITY   %b%s\n" "$(status_label xray)" "$(status_extra xray)"
  printf "  VLESS-WS  %b%s\n" "$(status_label ws)" "$(status_extra ws)"
  printf "  Hy2       %b%s\n" "$(status_label hy2)" "$(status_extra hy2)"
  hr
  echo -e "  ${C_WHITE}[1]${C_RESET} 安装    ${C_WHITE}[2]${C_RESET} 卸载    ${C_WHITE}[3]${C_RESET} 节点/二维码"
  echo -e "  ${C_WHITE}[4]${C_RESET} 服务    ${C_WHITE}[5]${C_RESET} 诊断    ${C_WHITE}[0]${C_RESET} 退出"
  hr
  echo
}

main_loop() {
  while true; do
    print_banner
    local choice
    choice=$(ask "请选择操作" "")
    echo
    case "$choice" in
      1)  menu_install ;;
      2)  menu_uninstall ;;
      3)  show_all_links ;;
      4)  service_menu ;;
      5)  run_diagnose ;;
      0|q|Q)
        echo
        log_info "已退出 Proxy Manager"
        exit 0
        ;;
      *)
        log_warn "请输入 0–5 之间的数字"
        ;;
    esac
    pause_return
  done
}

usage() {
  cat <<EOF
用法: sudo $0 [选项]

  (无参数)     打开交互式管理菜单
  -h, --help  显示帮助信息
  -v          显示脚本版本
  --status    查看协议状态摘要
  --diagnose  执行连通性与配置诊断
  --links     输出全部节点链接与二维码并写入分享文件
              链接按 NekoBox（PC / 安卓）与 v2rayN 的解析规则生成；
              分享文件可直接「从文件导入」NekoBox，内容也可整体粘贴后「从剪贴板添加」

分享文件位置:
  ${SHARE_LINKS} (权限 600，全部协议卸载后自动清理)
EOF
}

print_status_once() {
  echo "REALITY  : $(status_label xray | sed 's/\x1b\[[0-9;]*m//g')$(status_extra xray)"
  echo "VLESS+WS : $(status_label ws | sed 's/\x1b\[[0-9;]*m//g')$(status_extra ws)"
  echo "Hy2      : $(status_label hy2 | sed 's/\x1b\[[0-9;]*m//g')$(status_extra hy2)"
  echo "TG_ACCEL : $(state_get TG_ACCEL)"
  echo "SHARE    : ${SHARE_LINKS}"
}

main() {
  local do_links=0 do_status=0 do_diag=0
  local a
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
