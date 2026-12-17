#!/usr/bin/env bash
# --- POSIX sh guard (keep this block before any bash-only syntax) ---
if [ -z "${BASH_VERSION:-}" ]; then
  echo "[-] This script needs bash. Run (as root):" >&2
  [ -f /etc/alpine-release ] && echo "    apk add bash curl" >&2
  echo "    bash <(curl -fsSL https://raw.githubusercontent.com/K4NAgod/tproxy-server/master/tproxy-server.sh)" >&2
  exit 1
fi
set -euo pipefail

# tproxy-server.sh
# Interactive installer / manager for the K4NAgod/tproxy-server fork (Telegram WEB
# proxy relay) without Caddy. It installs the prebuilt linux-amd64 / linux-arm64
# release binary (sha256 verified) instead of building from source.
#
# Supported systems:
#   Debian 11+ / Ubuntu 20.04+                     apt  + systemd
#   CentOS Stream / RHEL / Rocky / Alma 8+ (7)      dnf/yum + systemd
#   Alpine 3.16+                                    apk  + OpenRC
# The MTProxy backend ships prebuilt in the same release archive: a static (musl)
# linux-amd64 / linux-arm64 build of teleproxy, the maintained successor of the
# official TelegramMessenger/MTProxy with the same command line, so it runs on
# every system above. An MTProxy you already run can be used instead.
#
# TLS is NOT terminated here: your own front end (nginx / haproxy / Xray fallback ...)
# terminates TLS for the hostname and reverse-proxies every path to the relay. The
# relay may listen on any IP and port, so that front end can run on this host
# (loopback) or elsewhere (list its address in trusted_proxies). The admin API
# (healthz / readyz / metrics) always stays on loopback.
#
# Usage:
#   bash <(curl -fsSL https://raw.githubusercontent.com/K4NAgod/tproxy-server/master/tproxy-server.sh)
#   sudo bash tproxy-server.sh [1|2|3|4|5]
#     1 install / reinstall   2 update relay binary   3 change transport mode
#     4 show connection info  5 uninstall
#
# Layout after install:
#   Internet :443 -> [your TLS front end] -> <listen ip>:8080 tproxy-server -> site
#                                                       \-> 127.0.0.1:2398 MTProxy backend

# ----------------------------------------------------------------------------
# Environment overrides (any of these set => that prompt is skipped)
# ----------------------------------------------------------------------------
TP_REPO="${TP_REPO:-K4NAgod/tproxy-server}"
TP_VERSION="${TP_VERSION:-latest}"               # release tag, e.g. v0.1.0, or latest
TP_HOSTNAME="${TP_HOSTNAME:-}"
TP_SECRET="${TP_SECRET:-}"                       # 32 hex, optional dd prefix; empty = prompt/generate
TP_BASE_PATH="${TP_BASE_PATH:-}"                 # slug | none | random
TP_MODE="${TP_MODE:-}"                           # https | https-lanes | websocket | websocket-lanes
TP_SITE_DIR="${TP_SITE_DIR:-}"
TP_SITE_UPSTREAM="${TP_SITE_UPSTREAM:-}"         # http://127.0.0.1:3000
TP_LISTEN_HOST="${TP_LISTEN_HOST:-}"             # relay listen IP: 127.0.0.1 | 0.0.0.0 | :: | any IP
TP_LISTEN_PORT="${TP_LISTEN_PORT:-}"             # relay listen port (default 8080)
TP_TRUSTED_PROXIES="${TP_TRUSTED_PROXIES:-}"     # comma list of front-end IP/CIDR; "none" = loopback only
TP_ADMIN_PORT="${TP_ADMIN_PORT:-}"               # admin loopback port (default 8081)
TP_BACKEND="${TP_BACKEND:-}"                     # official | 127.0.0.1:<port> of an existing MTProxy
TP_STATIC_ROUTES="${TP_STATIC_ROUTES:-exact}"
TP_MTPROXY_WORKERS="${TP_MTPROXY_WORKERS:-}"
TP_MTPROXY_MAX_CONNECTIONS="${TP_MTPROXY_MAX_CONNECTIONS:-4096}"
TP_ASSUME_YES="${TP_ASSUME_YES:-0}"              # 1 = no final confirmation
TP_MENU_CHOICE="${TP_MENU_CHOICE:-}"

ETC_DIR=/etc/tproxy-server
STATE_FILE="${ETC_DIR}/install.env"
CONFIG_FILE="${ETC_DIR}/config.json"
PROFILES_FILE="${ETC_DIR}/profiles.json"
NGINX_EXAMPLE="${ETC_DIR}/nginx-tproxy.conf.example"
BIN=/usr/local/bin/tproxy-server
SITE_ROOT=/srv/tproxy-site
SYSTEMD_DIR=/etc/systemd/system
OFFICIAL_BACKEND="127.0.0.1:2398"

ARCH=""
PM=""            # apt | dnf | yum | apk
INIT=""          # systemd | openrc
OS_NAME=""
PKG_DIR=""
PKG_VERSION=""
WORK_DIR=""

log()  { echo -e "\033[1;32m[+]\033[0m $*" >&2; }
warn() { echo -e "\033[1;33m[!]\033[0m $*" >&2; }
err()  { echo -e "\033[1;31m[-]\033[0m $*" >&2; }
die()  { err "$*"; exit 1; }
have_cmd() { command -v "$1" >/dev/null 2>&1; }

cleanup() { [[ -z "${WORK_DIR}" ]] || rm -rf -- "${WORK_DIR}"; }
trap cleanup EXIT

usage() {
  cat <<'EOF'
用法:
  bash <(curl -fsSL https://raw.githubusercontent.com/K4NAgod/tproxy-server/master/tproxy-server.sh)
  sudo bash tproxy-server.sh [1|2|3|4|5]

菜单:
  1) 安装 / 重装（下载预编译二进制，无 Caddy，TLS 由你自己的前置终止）
  2) 更新 relay 程序（下载新版本，校验、替换，失败自动回滚）
  3) 切换传输模式 (carrier_mode)
  4) 查看连接信息 / 分享链接 / 前置配置示例
  5) 卸载

环境变量（设置后跳过对应的交互提问）:
  TP_VERSION=latest|v0.1.0            安装 / 更新的 Release 版本
  TP_HOSTNAME=proxy.example.com       对外域名
  TP_SECRET=<32 hex>                  MTProxy 密钥（留空则询问，可自动生成）
  TP_BASE_PATH=random|none|<slug>     路径前缀（默认 random）
  TP_MODE=https|https-lanes|websocket|websocket-lanes
  TP_SITE_DIR=/path/to/site           静态伪装站目录（需含 index.html）
  TP_SITE_UPSTREAM=http://127.0.0.1:3000  或：回环上已运行的站点
  TP_LISTEN_HOST=0.0.0.0              relay 监听 IP（127.0.0.1 / 0.0.0.0 / :: / 任意本机 IP）
  TP_LISTEN_PORT=8080                 relay 监听端口（< 1024 会自动授予 CAP_NET_BIND_SERVICE）
  TP_TRUSTED_PROXIES=10.0.0.2,10.1.0.0/16  可信前置（只信任它们的 X-Forwarded-For；none=仅本机）
  TP_ADMIN_PORT=8081                  管理接口端口（固定监听 127.0.0.1）
  TP_BACKEND=official|127.0.0.1:2398  MTProxy 后端：安装 Release 自带的预编译版，或使用已有后端
  TP_MTPROXY_WORKERS=1 TP_MTPROXY_MAX_CONNECTIONS=4096
  TP_ASSUME_YES=1                     跳过最终确认
  TP_MENU_CHOICE=1..5                 跳过菜单

支持系统: Debian / Ubuntu (apt+systemd)，CentOS / RHEL / Rocky / Alma (dnf|yum+systemd)，
          Alpine (apk+OpenRC)；架构 amd64 / arm64
EOF
}

# ----------------------------------------------------------------------------
# TTY prompt helpers (work under `bash <(curl ...)` and `curl | bash` via /dev/tty)
# ----------------------------------------------------------------------------
can_prompt_on_tty() { { : </dev/tty >/dev/tty; } 2>/dev/null; }

# ask VAR "prompt" "default"
ask() {
  local __var="$1" __prompt="$2" __default="${3:-}" __in=""
  can_prompt_on_tty || die "没有可交互的终端，且未通过环境变量提供: ${__prompt}"
  if [[ -n "${__default}" ]]; then
    printf '%s [默认: %s]: ' "${__prompt}" "${__default}" >/dev/tty
  else
    printf '%s: ' "${__prompt}" >/dev/tty
  fi
  IFS= read -r __in </dev/tty || die "无法从终端读取输入。"
  __in="${__in#"${__in%%[![:space:]]*}"}"
  __in="${__in%"${__in##*[![:space:]]}"}"
  [[ -n "${__in}" ]] || __in="${__default}"
  printf -v "${__var}" '%s' "${__in}"
}

ask_secret() {
  local __var="$1" __prompt="$2" __in=""
  can_prompt_on_tty || die "没有可交互的终端，且未提供 TP_SECRET。"
  printf '%s: ' "${__prompt}" >/dev/tty
  IFS= read -r -s __in </dev/tty || die "无法从终端读取输入。"
  printf '\n' >/dev/tty
  printf -v "${__var}" '%s' "${__in}"
}

confirm() {
  local __cprompt="$1" __cdefault="${2:-y}" __yn=""
  [[ "${TP_ASSUME_YES}" == "1" ]] && return 0
  can_prompt_on_tty || return 1
  ask __yn "${__cprompt} (y/n)" "${__cdefault}"
  [[ "${__yn}" =~ ^[Yy]([Ee][Ss])?$ ]]
}

# ----------------------------------------------------------------------------
# Preflight
# ----------------------------------------------------------------------------
need_root() {
  [[ "${EUID}" -eq 0 ]] || die "请以 root 运行（sudo -i / su - 后再执行）。"
}

detect_os() {
  OS_NAME="$(. /etc/os-release 2>/dev/null && printf '%s' "${PRETTY_NAME:-${NAME:-}}")"
  [[ -n "${OS_NAME}" ]] || OS_NAME="$(uname -s)"
  if have_cmd apk; then PM=apk
  elif have_cmd apt-get; then PM=apt
  elif have_cmd dnf; then PM=dnf
  elif have_cmd yum; then PM=yum
  else die "不支持的系统 ${OS_NAME}：需要 apt / dnf / yum / apk 之一。"
  fi
  if have_cmd systemctl && [[ -d /run/systemd/system ]]; then INIT=systemd
  elif have_cmd openrc-run || have_cmd rc-service; then INIT=openrc
  else die "不支持的 init 系统：需要 systemd 或 OpenRC（${OS_NAME}）。"
  fi
}

detect_arch() {
  case "$(uname -m)" in
    x86_64|amd64)  ARCH=amd64 ;;
    aarch64|arm64) ARCH=arm64 ;;
    *) die "不支持的架构: $(uname -m)（仅提供 linux-amd64 / linux-arm64）。" ;;
  esac
}

preflight() {
  need_root
  detect_arch
  detect_os
}

APT_UPDATED=0
pm_install() {
  [[ $# -gt 0 ]] || return 0
  log "安装依赖: $*"
  case "${PM}" in
    apt)
      export DEBIAN_FRONTEND=noninteractive
      if (( ! APT_UPDATED )); then apt-get update -qq; APT_UPDATED=1; fi
      apt-get install -y -qq --no-install-recommends "$@" >/dev/null ;;
    dnf) dnf -y -q install "$@" >/dev/null ;;
    yum) yum -y -q install "$@" >/dev/null ;;
    apk) apk add --no-cache -q "$@" >/dev/null ;;
  esac
}

pm_has() {
  case "${PM}" in
    apt) dpkg-query -W -f='${Status}' "$1" 2>/dev/null | grep -q 'install ok installed' ;;
    dnf|yum) rpm -q "$1" >/dev/null 2>&1 ;;
    apk) apk info -e "$1" >/dev/null 2>&1 ;;
  esac
}

install_base_packages() {
  local missing=() pair cmd pkg
  if [[ "${PM}" == "apk" ]]; then
    # Prefer GNU tar / coreutils / findutils over the busybox applets.
    for pkg in bash ca-certificates curl tar gzip coreutils findutils iproute2; do
      pm_has "${pkg}" || missing+=("${pkg}")
    done
  else
    # Check commands, not package names: RHEL ships curl-minimal and
    # coreutils-single, which conflict with the full packages of the same tools.
    local iproute=iproute2
    [[ "${PM}" == "apt" ]] || iproute=iproute
    for pair in curl:curl tar:tar gzip:gzip base32:coreutils ss:"${iproute}" ip:"${iproute}" nft:nftables; do
      cmd="${pair%%:*}"; pkg="${pair#*:}"
      have_cmd "${cmd}" || [[ " ${missing[*]-} " == *" ${pkg} "* ]] || missing+=("${pkg}")
    done
    [[ -s /etc/ssl/certs/ca-certificates.crt || -s /etc/pki/tls/certs/ca-bundle.crt ]] || missing+=(ca-certificates)
  fi
  pm_install ${missing[@]+"${missing[@]}"}
}

# ----------------------------------------------------------------------------
# Users and services (systemd / OpenRC)
# ----------------------------------------------------------------------------
create_system_user() {
  local name="$1" nologin
  id "${name}" >/dev/null 2>&1 && return 0
  nologin="$(command -v nologin 2>/dev/null || echo /sbin/nologin)"
  if have_cmd useradd; then
    useradd --system --no-create-home --home-dir /nonexistent --shell "${nologin}" --user-group "${name}"
  else
    addgroup -S "${name}" 2>/dev/null || true
    adduser -S -D -H -h /nonexistent -s "${nologin}" -G "${name}" "${name}"
  fi
}

delete_system_user() {
  local name="$1"
  id "${name}" >/dev/null 2>&1 || return 0
  if have_cmd userdel; then
    userdel "${name}" >/dev/null 2>&1 || true
    if have_cmd groupdel; then groupdel "${name}" >/dev/null 2>&1 || true; fi
  else
    deluser "${name}" >/dev/null 2>&1 || true
    delgroup "${name}" >/dev/null 2>&1 || true
  fi
}

svc_reload() { [[ "${INIT}" != "systemd" ]] || systemctl daemon-reload; }

svc_enable_start() {
  if [[ "${INIT}" == "systemd" ]]; then
    systemctl enable --now "$1"
  else
    rc-update add "${1%.service}" default >/dev/null
    rc-service "${1%.service}" start >/dev/null
  fi
}

svc_restart() {
  if [[ "${INIT}" == "systemd" ]]; then systemctl restart "$1"; else rc-service "${1%.service}" restart >/dev/null; fi
}

svc_active() {
  if [[ "${INIT}" == "systemd" ]]; then
    systemctl is-active --quiet "$1" 2>/dev/null
  else
    rc-service "${1%.service}" status >/dev/null 2>&1
  fi
}

svc_disable_stop() {
  if [[ "${INIT}" == "systemd" ]]; then
    systemctl disable --now "$1" >/dev/null 2>&1 || true
  else
    rc-service "${1%.service}" stop >/dev/null 2>&1 || true
    rc-update del "${1%.service}" default >/dev/null 2>&1 || true
  fi
}

log_hint() {
  if [[ "${INIT}" == "systemd" ]]; then
    printf 'journalctl -u %s -n 100 --no-pager' "$1"
  else
    printf 'tail -n 100 /var/log/%s.log' "$1"
  fi
}

curl_https() {
  curl --fail --silent --show-error --location --proto '=https' --proto-redir '=https' --tlsv1.2 "$@"
}

# Resolve "latest" to a concrete tag through the release redirect (no API rate limit).
resolve_version() {
  local wanted="$1" url
  if [[ "${wanted}" != "latest" ]]; then
    printf '%s' "${wanted}"; return 0
  fi
  url="$(curl --fail --silent --show-error --location --proto '=https' --proto-redir '=https' \
    --output /dev/null --write-out '%{url_effective}' "https://github.com/${TP_REPO}/releases/latest")" \
    || die "无法获取 ${TP_REPO} 的最新 Release。"
  [[ "${url}" == */releases/tag/* ]] || die "${TP_REPO} 还没有发布任何 Release。"
  printf '%s' "${url##*/}"
}

# Download, verify and unpack the release archive for this architecture into PKG_DIR.
fetch_release() {
  local version asset base sums expected actual
  [[ -n "${WORK_DIR}" ]] || { WORK_DIR="$(mktemp -d /tmp/tproxy-release.XXXXXX)"; chmod 0711 "${WORK_DIR}"; }
  version="$(resolve_version "${TP_VERSION}")"
  asset="tproxy-server-linux-${ARCH}.tar.gz"
  base="https://github.com/${TP_REPO}/releases/download/${version}"
  log "下载 ${TP_REPO} ${version} (${asset}) ..."
  curl_https --output "${WORK_DIR}/${asset}" "${base}/${asset}"
  curl_https --output "${WORK_DIR}/SHA256SUMS" "${base}/SHA256SUMS"
  sums="${WORK_DIR}/SHA256SUMS"
  expected="$(awk -v f="${asset}" '$2 == f || $2 == "*" f {print $1}' "${sums}" | head -n1)"
  [[ "${expected}" =~ ^[0-9a-f]{64}$ ]] || die "SHA256SUMS 中没有 ${asset}。"
  actual="$(sha256sum "${WORK_DIR}/${asset}" | awk '{print $1}')"
  [[ "${actual}" == "${expected}" ]] || die "${asset} 校验失败（期望 ${expected}，实际 ${actual}）。"
  log "sha256 校验通过。"
  PKG_DIR="${WORK_DIR}/pkg"
  rm -rf "${PKG_DIR}"; mkdir -p "${PKG_DIR}"
  tar -C "${PKG_DIR}" --strip-components=1 -xzf "${WORK_DIR}/${asset}"
  [[ -x "${PKG_DIR}/tproxy-server" && -f "${PKG_DIR}/deploy/tproxy-server.service" ]] \
    || die "Release 包结构不符合预期。"
  PKG_VERSION="${version}"
}

# ----------------------------------------------------------------------------
# Validation helpers
# ----------------------------------------------------------------------------
valid_hostname()  { [[ "$1" =~ ^[a-z0-9]([a-z0-9.-]*[a-z0-9])?$ && "$1" == *.* ]]; }
valid_secret()    { [[ "$1" =~ ^([0-9a-f]{32}|dd[0-9a-f]{32})$ ]]; }
valid_base_path() { [[ -z "$1" ]] || { [[ "$1" =~ ^[A-Za-z0-9][A-Za-z0-9_-]*(/[A-Za-z0-9][A-Za-z0-9_-]*)*$ ]] && (( ${#1} <= 128 )); }; }
valid_port()      { [[ "$1" =~ ^[1-9][0-9]{0,4}$ ]] && (( $1 <= 65535 )); }
valid_upstream()  { [[ "$1" =~ ^http://(127\.[0-9]+\.[0-9]+\.[0-9]+|\[::1\]):[1-9][0-9]{0,4}$ ]]; }
valid_backend()   { [[ "$1" =~ ^(127\.[0-9]+\.[0-9]+\.[0-9]+|\[::1\]):[1-9][0-9]{0,4}$ ]]; }
valid_mode()      { [[ "$1" =~ ^(https|https-lanes|websocket|websocket-lanes)$ ]]; }
valid_ip() {
  [[ "$1" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] && return 0
  [[ "$1" == *:* && "$1" =~ ^[0-9A-Fa-f:.]+$ ]]
}
valid_cidr() {
  local ip="${1%/*}"
  if [[ "$1" == */* ]]; then [[ "${1##*/}" =~ ^[0-9]{1,3}$ ]] || return 1; fi
  valid_ip "${ip}"
}
is_loopback_ip()  { [[ "$1" =~ ^127\. || "$1" == "::1" ]]; }
is_wildcard_ip()  { [[ "$1" == "0.0.0.0" || "$1" == "::" ]]; }
join_hostport()   { if [[ "$1" == *:* ]]; then printf '[%s]:%s' "$1" "$2"; else printf '%s:%s' "$1" "$2"; fi; }
# The address local tools (and a same-host front end) use to reach the relay.
relay_local_target() {
  if is_wildcard_ip "$1"; then printf '127.0.0.1:%s' "$2"; else join_hostport "$1" "$2"; fi
}
trusted_json() {
  local list="$1" item out="" IFS=','
  for item in ${list}; do
    item="${item//[[:space:]]/}"
    [[ -n "${item}" ]] || continue
    out+="${out:+, }\"${item}\""
  done
  printf '[%s]' "${out}"
}

gen_secret()    { head -c 16 /dev/urandom | od -An -tx1 | tr -d ' \n'; }
gen_base_path() { head -c 10 /dev/urandom | base32 | tr 'A-Z' 'a-z'; }

port_in_use() { ss -Hltn "sport = :$1" 2>/dev/null | grep -q .; }

# ----------------------------------------------------------------------------
# State
# ----------------------------------------------------------------------------
load_state() {
  [[ -f "${STATE_FILE}" ]] || return 1
  # shellcheck disable=SC1090
  source "${STATE_FILE}"
  S_LISTEN_HOST="${S_LISTEN_HOST:-127.0.0.1}"
  S_TRUSTED_PROXIES="${S_TRUSTED_PROXIES:-}"
  S_BACKEND="${S_BACKEND:-${OFFICIAL_BACKEND}}"
  S_BACKEND_KIND="${S_BACKEND_KIND:-official}"
  S_VERSION="${S_VERSION:-unknown}"
}

save_state() {
  install -d -m 0750 -o root -g tproxy "${ETC_DIR}"
  {
    printf 'S_VERSION=%q\n' "${VERSION_V}"
    printf 'S_HOSTNAME=%q\n' "${HOSTNAME_V}"
    printf 'S_BASE_PATH=%q\n' "${BASE_PATH_V}"
    printf 'S_MODE=%q\n' "${MODE_V}"
    printf 'S_LISTEN_HOST=%q\n' "${LISTEN_HOST_V}"
    printf 'S_LISTEN_PORT=%q\n' "${LISTEN_PORT_V}"
    printf 'S_TRUSTED_PROXIES=%q\n' "${TRUSTED_PROXIES_V}"
    printf 'S_ADMIN_PORT=%q\n' "${ADMIN_PORT_V}"
    printf 'S_SITE_UPSTREAM=%q\n' "${SITE_UPSTREAM_V}"
    printf 'S_BACKEND=%q\n' "${BACKEND_V}"
    printf 'S_BACKEND_KIND=%q\n' "${BACKEND_KIND_V}"
  } > "${STATE_FILE}.tmp"
  chmod 0600 "${STATE_FILE}.tmp"
  mv -f "${STATE_FILE}.tmp" "${STATE_FILE}"
}

# Re-save the loaded state with selected fields changed: save_state_from_loaded VAR_V=value ...
save_state_from_loaded() {
  local VERSION_V="${S_VERSION}" HOSTNAME_V="${S_HOSTNAME}" BASE_PATH_V="${S_BASE_PATH}" MODE_V="${S_MODE:-}" \
    LISTEN_HOST_V="${S_LISTEN_HOST}" LISTEN_PORT_V="${S_LISTEN_PORT}" TRUSTED_PROXIES_V="${S_TRUSTED_PROXIES}" \
    ADMIN_PORT_V="${S_ADMIN_PORT}" SITE_UPSTREAM_V="${S_SITE_UPSTREAM}" BACKEND_V="${S_BACKEND}" \
    BACKEND_KIND_V="${S_BACKEND_KIND}" kv
  for kv in "$@"; do printf -v "${kv%%=*}" '%s' "${kv#*=}"; done
  save_state
}

profile_secret() {
  [[ -f "${PROFILES_FILE}" ]] || return 1
  sed -n 's/.*"secret"[[:space:]]*:[[:space:]]*"\([0-9a-f]*\)".*/\1/p' "${PROFILES_FILE}" | head -n1
}

profile_mode() {
  local m
  m="$(sed -n 's/.*"carrier_mode"[[:space:]]*:[[:space:]]*"\([a-z-]*\)".*/\1/p' "${PROFILES_FILE}" 2>/dev/null | head -n1)"
  printf '%s' "${m:-https}"
}

write_profiles() {
  local secret="$1" mode="$2" backend="$3" tmp
  tmp="$(mktemp "${ETC_DIR}/profiles.json.XXXXXX")"
  printf '{"profiles":[{"name":"default","secret":"%s","backend":"%s","carrier_mode":"%s"}]}\n' \
    "${secret}" "${backend}" "${mode}" > "${tmp}"
  # systemd hands the file to the relay through LoadCredential (read as root);
  # under OpenRC the relay reads it directly, and it must stay mode 0400.
  if [[ "${INIT}" == "openrc" ]]; then chown tproxy:tproxy "${tmp}"; else chown root:tproxy "${tmp}"; fi
  chmod 0400 "${tmp}"
  mv -f "${tmp}" "${PROFILES_FILE}"
}

# ----------------------------------------------------------------------------
# Interactive input
# ----------------------------------------------------------------------------
print_mode_menu() {
  cat >/dev/tty <<'EOF'

选择传输模式 (carrier_mode):
  1) https            单条串行 POST + 长轮询        保守基线，兼容性最好；单方向吞吐约 2MiB/RTT
  2) https-lanes      每个逻辑流独立 POST + 长轮询  延迟隔离，依赖前置开启 HTTP/2
  3) websocket        单条 WebSocket 复用所有流     去掉 HTTP 停等，吞吐高；所有流共享一条 TCP
  4) websocket-lanes  每个逻辑流一条 WebSocket      媒体与交互互不阻塞；握手多，macOS WebKit 可能偏慢
EOF
}

select_mode() {
  local __var="$1" default="${2:-websocket}" __pick="" default_num
  if [[ -n "${TP_MODE}" ]]; then
    valid_mode "${TP_MODE}" || die "TP_MODE 无效: ${TP_MODE}"
    printf -v "${__var}" '%s' "${TP_MODE}"; return 0
  fi
  case "${default}" in https) default_num=1;; https-lanes) default_num=2;; websocket) default_num=3;; *) default_num=4;; esac
  while true; do
    print_mode_menu
    ask __pick "请输入 [1-4]" "${default_num}"
    case "${__pick}" in
      1|https) __pick=https ;;
      2|https-lanes) __pick=https-lanes ;;
      3|websocket|ws) __pick=websocket ;;
      4|websocket-lanes|ws-lanes) __pick=websocket-lanes ;;
      *) err "无效选择: ${__pick}"; continue ;;
    esac
    printf -v "${__var}" '%s' "${__pick}"; return 0
  done
}

collect_backend() {
  local answer="" pick="${TP_BACKEND}"
  if [[ -z "${pick}" ]]; then
    local default=1
    [[ "${S_BACKEND_KIND:-official}" == "external" ]] && default=2
    cat >/dev/tty <<'EOF'

MTProxy 后端（relay 把每条流转发到这里）:
  1) 安装预编译 MTProxy（随 Release 发布，127.0.0.1:2398，含每日配置刷新）
  2) 使用本机已运行的 MTProxy 后端（回环地址，密钥必须与该后端一致）
EOF
    ask answer "请输入 [1-2]" "${default}"
    case "${answer}" in 1) pick=official ;; 2) pick=external ;; *) die "无效选择: ${answer}" ;; esac
  fi
  if [[ "${pick}" == "official" ]]; then
    BACKEND_KIND_V=official
    BACKEND_V="${OFFICIAL_BACKEND}"
    return 0
  fi
  BACKEND_KIND_V=external
  BACKEND_V="${pick}"
  if [[ "${BACKEND_V}" == "external" ]]; then
    local prev=""
    [[ "${S_BACKEND_KIND:-}" == "external" ]] && prev="${S_BACKEND}"
    ask BACKEND_V "MTProxy 后端地址" "${prev:-127.0.0.1:2398}"
  fi
  valid_backend "${BACKEND_V}" || die "后端必须是 <数字回环地址>:<端口>，如 127.0.0.1:2398"
  warn "请确认后端 ${BACKEND_V} 使用与下一步相同的 MTProxy 密钥。"
}

collect_inputs() {
  local old_secret="" answer=""
  load_state || true

  # Hostname
  HOSTNAME_V="${TP_HOSTNAME}"
  while ! valid_hostname "${HOSTNAME_V}"; do
    [[ -z "${TP_HOSTNAME}" ]] || die "TP_HOSTNAME 无效: ${TP_HOSTNAME}"
    ask HOSTNAME_V "对外域名（小写 ASCII，如 proxy.example.com）" "${S_HOSTNAME:-}"
    HOSTNAME_V="${HOSTNAME_V,,}"
    valid_hostname "${HOSTNAME_V}" || err "域名格式不正确。"
  done

  # MTProxy backend
  collect_backend

  # Secret
  SECRET_V="${TP_SECRET}"
  old_secret="$(profile_secret 2>/dev/null || true)"
  if [[ -z "${SECRET_V}" ]]; then
    if [[ -n "${old_secret}" ]] && confirm "检测到已有密钥，沿用它（客户端无需更改）?" y; then
      SECRET_V="${old_secret}"
    elif [[ "${BACKEND_KIND_V}" == "external" ]]; then
      ask_secret SECRET_V "已有后端的 MTProxy 密钥（32 位小写 hex，可带 dd 前缀）"
    else
      ask_secret SECRET_V "MTProxy 密钥（32 位小写 hex，可带 dd 前缀；直接回车自动生成）"
      if [[ -z "${SECRET_V}" ]]; then
        SECRET_V="$(gen_secret)"
        log "已生成新密钥。"
      fi
    fi
  fi
  valid_secret "${SECRET_V}" || die "密钥必须是 32 位小写 hex，可选 dd 前缀。"

  # Base path
  local bp="${TP_BASE_PATH}"
  if [[ -z "${bp}" ]]; then
    if [[ -n "${S_BASE_PATH+x}" ]] && confirm "沿用已有路径前缀 '${S_BASE_PATH:-<根路径>}'（改了会让所有旧链接失效）?" y; then
      bp="${S_BASE_PATH:-none}"
    else
      cat >/dev/tty <<'EOF'

路径前缀 (base path):
  1) 随机生成（推荐，载体不在公共根路径上）
  2) 不使用，直接用域名根路径（兼容不支持 base path 的旧客户端）
  3) 自定义
EOF
      ask answer "请输入 [1-3]" 1
      case "${answer}" in
        1) bp=random ;;
        2) bp=none ;;
        3) ask bp "自定义前缀（[A-Za-z0-9_-] 段，以 / 连接）" "" ;;
        *) die "无效选择: ${answer}" ;;
      esac
    fi
  fi
  case "${bp}" in
    random) BASE_PATH_V="$(gen_base_path)" ;;
    none)   BASE_PATH_V="" ;;
    *)      BASE_PATH_V="${bp#/}"; BASE_PATH_V="${BASE_PATH_V%/}" ;;
  esac
  valid_base_path "${BASE_PATH_V}" || die "路径前缀无效: ${BASE_PATH_V}"

  # Transport mode
  local default_mode="websocket"
  if [[ -f "${PROFILES_FILE}" ]]; then default_mode="$(profile_mode)"; fi
  select_mode MODE_V "${default_mode}"

  # Public site
  SITE_DIR_V="${TP_SITE_DIR}"
  SITE_UPSTREAM_V="${TP_SITE_UPSTREAM}"
  if [[ -z "${SITE_DIR_V}" && -z "${SITE_UPSTREAM_V}" ]]; then
    local site_default=1
    cat >/dev/tty <<EOF

伪装站点（没有认证的请求一律看到这个站点）:
  1) 静态目录（需包含 index.html，会复制到 ${SITE_ROOT}）
  2) 回环上已运行的 Web 应用（如 http://127.0.0.1:3000）
EOF
    if [[ -f "${SITE_ROOT}/index.html" ]]; then
      echo "  3) 保留现有 ${SITE_ROOT}" >/dev/tty
      site_default=3
    fi
    if [[ -n "${S_SITE_UPSTREAM:-}" ]]; then site_default=2; fi
    ask answer "请输入" "${site_default}"
    case "${answer}" in
      1) ask SITE_DIR_V "静态站目录路径" "" ;;
      2) ask SITE_UPSTREAM_V "站点上游地址" "${S_SITE_UPSTREAM:-http://127.0.0.1:3000}" ;;
      3) [[ -f "${SITE_ROOT}/index.html" ]] || die "${SITE_ROOT}/index.html 不存在。" ;;
      *) die "无效选择: ${answer}" ;;
    esac
  fi
  [[ -z "${SITE_DIR_V}" || -z "${SITE_UPSTREAM_V}" ]] || die "静态目录与上游地址只能二选一。"
  if [[ -n "${SITE_DIR_V}" ]]; then
    [[ -d "${SITE_DIR_V}" ]] || die "目录不存在: ${SITE_DIR_V}"
    SITE_DIR_V="$(cd "${SITE_DIR_V}" && pwd -P)"
    [[ -f "${SITE_DIR_V}/index.html" && -r "${SITE_DIR_V}/index.html" ]] || die "目录中缺少可读的 index.html"
  elif [[ -n "${SITE_UPSTREAM_V}" ]]; then
    valid_upstream "${SITE_UPSTREAM_V}" || die "上游必须是 http://<数字回环地址>:<端口>"
  elif [[ ! -f "${SITE_ROOT}/index.html" ]]; then
    die "首次安装需要提供静态站目录或回环上游（见 PUBLIC_SITE.md）。"
  fi

  # Relay listener: any IP and port
  LISTEN_HOST_V="${TP_LISTEN_HOST}"
  if [[ -z "${LISTEN_HOST_V}" ]]; then
    local listen_default=1
    case "${S_LISTEN_HOST:-127.0.0.1}" in
      127.0.0.1) listen_default=1 ;; 0.0.0.0) listen_default=2 ;; ::) listen_default=3 ;; *) listen_default=4 ;;
    esac
    cat >/dev/tty <<'EOF'

relay 监听地址（明文 HTTP，TLS 由前置终止）:
  1) 127.0.0.1  仅本机（前置与 relay 在同一台机器）
  2) 0.0.0.0    所有 IPv4 地址
  3) ::         所有 IPv4 + IPv6 地址
  4) 自定义本机 IP（如内网地址，前置在另一台机器）
EOF
    ask answer "请输入 [1-4]" "${listen_default}"
    case "${answer}" in
      1) LISTEN_HOST_V=127.0.0.1 ;;
      2) LISTEN_HOST_V=0.0.0.0 ;;
      3) LISTEN_HOST_V=:: ;;
      4) ask LISTEN_HOST_V "监听 IP" "${S_LISTEN_HOST:-}" ;;
      *) die "无效选择: ${answer}" ;;
    esac
  fi
  LISTEN_HOST_V="${LISTEN_HOST_V#[}"; LISTEN_HOST_V="${LISTEN_HOST_V%]}"
  valid_ip "${LISTEN_HOST_V}" || die "监听 IP 无效: ${LISTEN_HOST_V}"
  if ! is_wildcard_ip "${LISTEN_HOST_V}" && ! is_loopback_ip "${LISTEN_HOST_V}" &&
     ! ip -o addr show 2>/dev/null | grep -qwF "${LISTEN_HOST_V}"; then
    warn "${LISTEN_HOST_V} 不是本机网卡上的地址，relay 可能无法绑定。"
  fi

  LISTEN_PORT_V="${TP_LISTEN_PORT}"
  [[ -n "${LISTEN_PORT_V}" ]] || ask LISTEN_PORT_V "relay 监听端口" "${S_LISTEN_PORT:-8080}"
  valid_port "${LISTEN_PORT_V}" || die "端口无效: ${LISTEN_PORT_V}"

  # Trusted front ends (only meaningful when the relay is reachable off-host)
  TRUSTED_PROXIES_V=""
  if ! is_loopback_ip "${LISTEN_HOST_V}"; then
    local tp="${TP_TRUSTED_PROXIES}"
    if [[ -z "${tp}" ]]; then
      cat >/dev/tty <<'EOF'

可信前置代理：只有来自这些地址的 X-Forwarded-For 会被采信，其他来源一律视为客户端本身。
本机回环始终可信。前置在另一台机器时填它的 IP 或网段（逗号分隔）；留空表示仅信任本机。
EOF
      ask tp "可信前置 IP/CIDR" "${S_TRUSTED_PROXIES:-}"
    fi
    [[ "${tp}" == "none" ]] && tp=""
    tp="${tp//[[:space:]]/}"
    local item ifs_save="${IFS}"
    IFS=','
    for item in ${tp}; do
      [[ -z "${item}" ]] || valid_cidr "${item}" || { IFS="${ifs_save}"; die "可信前置格式无效: ${item}"; }
    done
    IFS="${ifs_save}"
    TRUSTED_PROXIES_V="${tp}"
  fi

  ADMIN_PORT_V="${TP_ADMIN_PORT:-${S_ADMIN_PORT:-8081}}"
  valid_port "${ADMIN_PORT_V}" || die "端口无效: ${ADMIN_PORT_V}"
  [[ "${LISTEN_PORT_V}" != "${ADMIN_PORT_V}" ]] || die "relay 端口与管理端口不能相同。"
  local p backend_port="${BACKEND_V##*:}"
  for p in "${LISTEN_PORT_V}" "${ADMIN_PORT_V}"; do
    if [[ "${p}" == "${backend_port}" || ( "${BACKEND_KIND_V}" == "official" && "${p}" == 8888 ) ]]; then
      die "端口 ${p} 已被 MTProxy 后端使用，换一个。"
    fi
    if port_in_use "${p}" && ! svc_active tproxy-server.service; then
      die "端口 ${p} 已被其他程序占用: $(ss -Hltnp "sport = :${p}" 2>/dev/null | head -n1)"
    fi
  done
  if [[ "${BACKEND_KIND_V}" == "official" ]] && ! svc_active mtproxy.service; then
    for p in 2398 8888; do
      if port_in_use "${p}"; then
        die "预编译 MTProxy 需要端口 ${p}，但它已被占用: $(ss -Hltnp "sport = :${p}" 2>/dev/null | head -n1)；已有 MTProxy 请选择“使用已有后端”。"
      fi
    done
  fi

  # MTProxy workers (official backend only)
  WORKERS_V="${TP_MTPROXY_WORKERS:-1}"
  if [[ "${BACKEND_KIND_V}" == "official" && -z "${TP_MTPROXY_WORKERS}" ]]; then
    ask WORKERS_V "MTProxy worker 数（首次部署建议 1）" 1
  fi
  [[ "${WORKERS_V}" =~ ^[1-9][0-9]*$ ]] && (( WORKERS_V <= 256 )) || die "worker 数必须在 1-256 之间。"
  [[ "${TP_MTPROXY_MAX_CONNECTIONS}" =~ ^[1-9][0-9]*$ ]] || die "TP_MTPROXY_MAX_CONNECTIONS 必须为正整数。"
  [[ "${TP_STATIC_ROUTES}" =~ ^(exact|legacy)$ ]] || die "TP_STATIC_ROUTES 必须是 exact 或 legacy。"
}

print_summary() {
  local backend_desc="${BACKEND_V}（已有后端）"
  [[ "${BACKEND_KIND_V}" == "official" ]] && backend_desc="${BACKEND_V}（预编译 MTProxy，workers=${WORKERS_V}）"
  cat >&2 <<EOF

==================== 安装确认 ====================
  系统          : ${OS_NAME} (${PM} + ${INIT})
  版本          : ${TP_REPO} ${TP_VERSION} (linux-${ARCH})
  域名          : ${HOSTNAME_V}
  路径前缀      : ${BASE_PATH_V:-<根路径>}
  传输模式      : ${MODE_V}
  伪装站点      : ${SITE_UPSTREAM_V:-${SITE_DIR_V:-保留 ${SITE_ROOT}}}
  relay 监听    : $(join_hostport "${LISTEN_HOST_V}" "${LISTEN_PORT_V}")
  可信前置      : 本机回环${TRUSTED_PROXIES_V:+, ${TRUSTED_PROXIES_V}}
  管理接口      : 127.0.0.1:${ADMIN_PORT_V}
  MTProxy 后端  : ${backend_desc}
  TLS           : 不安装 Caddy，需要你自己的前置终止 TLS
==================================================
EOF
}

# ----------------------------------------------------------------------------
# Install steps
# ----------------------------------------------------------------------------
detect_nat_args() {
  MTPROXY_NAT_ARGS_V=""
  local local_address public_address="" probe candidate
  local_address="$(ip -4 route get 149.154.175.50 2>/dev/null |
    sed -n 's/.*[[:space:]]src[[:space:]]\+\([0-9.]\+\).*/\1/p' | head -n1)"
  for probe in https://api.ipify.org https://ifconfig.co/ip https://icanhazip.com; do
    candidate="$(curl --fail --silent --location --ipv4 --max-time 15 \
      --proto '=https' --proto-redir '=https' --tlsv1.2 "${probe}" 2>/dev/null | tr -d '[:space:]')" || continue
    if [[ "${candidate}" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
      public_address="${candidate}"; break
    fi
  done
  [[ -n "${public_address}" ]] || public_address="$(getent ahostsv4 "${HOSTNAME_V}" 2>/dev/null | awk 'NR==1{print $1}' || true)"
  if [[ -n "${local_address}" && -n "${public_address}" && "${local_address}" != "${public_address}" ]]; then
    MTPROXY_NAT_ARGS_V="--nat-info ${local_address}:${public_address}"
    log "检测到 NAT (${local_address} -> ${public_address})，MTProxy 使用 ${MTPROXY_NAT_ARGS_V}"
  elif [[ "${local_address}" =~ ^(10\.|127\.|169\.254\.|192\.168\.|172\.(1[6-9]|2[0-9]|3[01])\.) ]]; then
    warn "${local_address} 是内网地址且无法确定公网 IP；请在 /etc/mtproxy/mtproxy.env 中手动设置"
    warn "MTPROXY_NAT_ARGS=--nat-info ${local_address}:<公网IP>，否则 MTProxy 会接受连接但不响应。"
  fi
}

MTPROXY_DIR=/opt/MTProxy
MTPROXY_BIN="${MTPROXY_DIR}/objs/bin/mtproto-proxy"

# Install the prebuilt backend from the release archive. It keeps the path of the
# official build so deploy/mtproxy.service is used unchanged.
install_mtproxy_binary() {
  local pkg="${PKG_DIR}/mtproxy"
  [[ -x "${pkg}/mtproto-proxy" ]] ||
    die "Release ${PKG_VERSION} 不含预编译 MTProxy（需要 v0.2.0 或更新版本），请换用 TP_VERSION=latest。"
  create_system_user mtproxy
  if [[ -f "${MTPROXY_DIR}/.tproxy-commit" ]]; then
    # Source tree compiled by an earlier version of this script.
    rm -rf "${MTPROXY_DIR}"
  elif [[ -e "${MTPROXY_DIR}" && ! -f "${MTPROXY_DIR}/SOURCE" ]]; then
    mv "${MTPROXY_DIR}" "${MTPROXY_DIR}.before-tproxy.$(date +%Y%m%d%H%M%S)"
  fi
  install -d -o root -g root -m 0755 "${MTPROXY_DIR}" "${MTPROXY_DIR}/objs" "${MTPROXY_DIR}/objs/bin"
  install -o root -g root -m 0644 "${pkg}/SOURCE" "${pkg}/GPLv2" "${pkg}/LGPLv2" "${MTPROXY_DIR}/"
  install -o root -g root -m 0755 "${pkg}/mtproto-proxy" "${MTPROXY_BIN}.next"
  mv -f "${MTPROXY_BIN}.next" "${MTPROXY_BIN}"
  log "MTProxy: $(head -n1 "${MTPROXY_DIR}/SOURCE")"
}

fetch_mtproxy_config() {
  install -d -o root -g mtproxy -m 0750 /etc/mtproxy
  local secret_tmp config_tmp
  secret_tmp="$(mktemp /etc/mtproxy/proxy-secret.XXXXXX)"
  config_tmp="$(mktemp /etc/mtproxy/proxy-multi.conf.XXXXXX)"
  curl_https --output "${secret_tmp}" https://core.telegram.org/getProxySecret
  curl_https --output "${config_tmp}" https://core.telegram.org/getProxyConfig
  [[ "$(wc -c < "${secret_tmp}")" -eq 128 ]] && [[ "$(wc -c < "${config_tmp}")" -ge 100 ]] &&
    grep -q '^default ' "${config_tmp}" && grep -q '^proxy_for ' "${config_tmp}" \
    || { rm -f "${secret_tmp}" "${config_tmp}"; die "从 core.telegram.org 下载的 MTProxy 配置无效。"; }
  chown root:mtproxy "${secret_tmp}" "${config_tmp}"
  chmod 0640 "${secret_tmp}" "${config_tmp}"
  mv -f "${secret_tmp}" /etc/mtproxy/proxy-secret
  mv -f "${config_tmp}" /etc/mtproxy/proxy-multi.conf
}

install_official_mtproxy() {
  install_mtproxy_binary
  fetch_mtproxy_config
  local backend_secret="${SECRET_V}"
  if [[ "${backend_secret}" == dd* && ${#backend_secret} -eq 34 ]]; then backend_secret="${backend_secret:2}"; fi
  detect_nat_args
  cat > /etc/mtproxy/mtproxy.env <<EOF
MTPROXY_SECRET=${backend_secret}
MTPROXY_WORKERS=${WORKERS_V}
MTPROXY_MAX_CONNECTIONS=${TP_MTPROXY_MAX_CONNECTIONS}
MTPROXY_NAT_ARGS=${MTPROXY_NAT_ARGS_V}
EOF
  chown root:mtproxy /etc/mtproxy/mtproxy.env
  chmod 0640 /etc/mtproxy/mtproxy.env
  local d="${PKG_DIR}/deploy"
  if [[ "${INIT}" == "systemd" ]]; then
    install -d -m 0755 "${SYSTEMD_DIR}"
    install -m 0644 "${d}/mtproxy.service"                "${SYSTEMD_DIR}/mtproxy.service"
    install -m 0644 "${d}/refresh-mtproxy-config.service" "${SYSTEMD_DIR}/refresh-mtproxy-config.service"
    install -m 0644 "${d}/refresh-mtproxy-config.timer"   "${SYSTEMD_DIR}/refresh-mtproxy-config.timer"
    install -m 0755 "${d}/refresh-mtproxy-config.sh"      /usr/local/sbin/refresh-mtproxy-config
    write_mtproxy_dropin
  else
    install -d -m 0755 /usr/local/sbin
    sed 's/^systemctl try-restart mtproxy.service$/rc-service -s mtproxy restart >\/dev\/null/' \
      "${d}/refresh-mtproxy-config.sh" > /usr/local/sbin/refresh-mtproxy-config
    grep -q '^rc-service -s mtproxy restart' /usr/local/sbin/refresh-mtproxy-config \
      || die "无法生成 OpenRC 版配置刷新脚本。"
    chmod 0755 /usr/local/sbin/refresh-mtproxy-config
    write_openrc_mtproxy
  fi
}

# The bundled backend differs from the official build in two flags: it opens the
# stats port only with --http-stats, and --address keeps both listeners on
# loopback behind the nftables guard as well. A drop-in keeps the shipped unit
# identical to upstream.
write_mtproxy_dropin() {
  local exec
  exec="$(sed -n 's/^ExecStart=//p' "${SYSTEMD_DIR}/mtproxy.service" | head -n1)"
  [[ "${exec}" == *" --aes-pwd "* ]] || die "mtproxy.service 的 ExecStart 格式不符合预期。"
  install -d -m 0755 "${SYSTEMD_DIR}/mtproxy.service.d"
  cat > "${SYSTEMD_DIR}/mtproxy.service.d/tproxy.conf" <<EOF
# Managed by tproxy-server.sh
[Service]
ExecStart=
ExecStart=${exec/ --aes-pwd / --address 127.0.0.1 --http-stats --aes-pwd }
EOF
  chmod 0644 "${SYSTEMD_DIR}/mtproxy.service.d/tproxy.conf"
}

# OpenRC equivalent of mtproxy.service + refresh-mtproxy-config.timer. There is no
# nftables guard here, so both listeners are bound to loopback with --address.
write_openrc_mtproxy() {
  cat > /etc/init.d/mtproxy <<'EOF'
#!/sbin/openrc-run
# Managed by tproxy-server.sh
description="Telegram MTProxy backend for tproxy-server"
_env() { sed -n "s/^$1=//p" /etc/mtproxy/mtproxy.env 2>/dev/null | tail -n 1; }
command=/opt/MTProxy/objs/bin/mtproto-proxy
command_args="-u mtproxy -p 8888 -H 2398 -S $(_env MTPROXY_SECRET) $(_env MTPROXY_NAT_ARGS) --address 127.0.0.1 --http-stats --aes-pwd /etc/mtproxy/proxy-secret /etc/mtproxy/proxy-multi.conf -M $(_env MTPROXY_WORKERS) -C $(_env MTPROXY_MAX_CONNECTIONS)"
command_user="mtproxy:mtproxy"
directory=/opt/MTProxy
supervisor=supervise-daemon
respawn_delay=3
respawn_max=0
output_log=/var/log/mtproxy.log
error_log=/var/log/mtproxy.log
rc_ulimit="-n 65536"

depend() {
	after net
}

start_pre() {
	checkpath -f -m 0640 -o mtproxy:mtproxy /var/log/mtproxy.log
}
EOF
  chmod 0755 /etc/init.d/mtproxy
  # Daily routing refresh, like refresh-mtproxy-config.timer (run by crond).
  install -d -m 0755 /etc/periodic/daily
  printf '#!/bin/sh\nexec /usr/local/sbin/refresh-mtproxy-config\n' > /etc/periodic/daily/refresh-mtproxy-config
  chmod 0755 /etc/periodic/daily/refresh-mtproxy-config
}

install_site() {
  install -d -o root -g root -m 0755 "${SITE_ROOT}"
  [[ -n "${SITE_DIR_V}" ]] || return 0
  if [[ -e "${SITE_ROOT}/index.html" ]]; then
    if [[ "${SITE_DIR_V}" != "$(cd "${SITE_ROOT}" && pwd -P)" ]] && confirm "${SITE_ROOT} 已有站点，用 ${SITE_DIR_V} 覆盖?" n; then
      local backup
      backup="${SITE_ROOT}.bak.$(date +%Y%m%d%H%M%S)"
      mv "${SITE_ROOT}" "${backup}"
      log "旧站点已备份到 ${backup}"
      install -d -o root -g root -m 0755 "${SITE_ROOT}"
    else
      log "保留现有 ${SITE_ROOT}"
      return 0
    fi
  elif [[ -n "$(find "${SITE_ROOT}" -mindepth 1 -maxdepth 1 -print -quit)" ]]; then
    die "${SITE_ROOT} 非空但没有 index.html；请先清理。"
  fi
  cp -a "${SITE_DIR_V}/." "${SITE_ROOT}/"
  chown -R root:root "${SITE_ROOT}"
  chmod -R a+rX "${SITE_ROOT}"
}

write_config() {
  local public_source profiles_path="/run/credentials/tproxy-server.service/profiles.json"
  [[ "${INIT}" == "openrc" ]] && profiles_path="${PROFILES_FILE}"
  if [[ -n "${SITE_UPSTREAM_V}" ]]; then
    public_source="  \"public_upstream\": \"${SITE_UPSTREAM_V}\","
  else
    public_source="  \"public_dir\": \"${SITE_ROOT}\","
  fi
  install -d -o root -g tproxy -m 0750 "${ETC_DIR}"
  bash "${PKG_DIR}/deploy/ensure-token-key.sh"
  cat > "${CONFIG_FILE}" <<EOF
{
  "public_hostname": "${HOSTNAME_V}",
  "base_path": "${BASE_PATH_V}",
  "listen": "$(join_hostport "${LISTEN_HOST_V}" "${LISTEN_PORT_V}")",
  "admin_listen": "127.0.0.1:${ADMIN_PORT_V}",
  "trusted_proxies": $(trusted_json "${TRUSTED_PROXIES_V}"),
${public_source}
  "static_routes": "${TP_STATIC_ROUTES}",
  "profiles_file": "${profiles_path}"
}
EOF
  chown root:tproxy "${CONFIG_FILE}"
  chmod 0640 "${CONFIG_FILE}"
  write_profiles "${SECRET_V}" "${MODE_V}" "${BACKEND_V}"
}

install_relay_units() {
  local d="${PKG_DIR}/deploy"
  install -m 0644 "${d}/firewall.nft" "${ETC_DIR}/firewall.nft"
  if [[ "${INIT}" == "systemd" ]]; then
    install -d -m 0755 "${SYSTEMD_DIR}"
    install -m 0644 "${d}/tproxy-server.service"   "${SYSTEMD_DIR}/tproxy-server.service"
    install -m 0644 "${d}/tproxy-firewall.service" "${SYSTEMD_DIR}/tproxy-firewall.service"
    write_listen_dropin
  else
    write_openrc_services
  fi
}

# OpenRC equivalent of tproxy-server.service. No firewall service is installed:
# it only guards the MTProxy ports, which OpenRC binds to loopback instead.
write_openrc_services() {
  local caps=""
  (( LISTEN_PORT_V < 1024 )) && caps='capabilities="^cap_net_bind_service"'
  cat > /etc/init.d/tproxy-server <<EOF
#!/sbin/openrc-run
# Managed by tproxy-server.sh
description="Telegram WEB proxy relay (tproxy-server)"
command=${BIN}
command_args="-config ${CONFIG_FILE}"
command_user="tproxy:tproxy"
supervisor=supervise-daemon
respawn_delay=3
respawn_max=0
output_log=/var/log/tproxy-server.log
error_log=/var/log/tproxy-server.log
rc_ulimit="-n 65536"
umask=077
${caps}

depend() {
	after net firewall mtproxy
}

start_pre() {
	checkpath -f -m 0640 -o tproxy:tproxy /var/log/tproxy-server.log
}
EOF
  chmod 0755 /etc/init.d/tproxy-server
}

# The stock unit pins the relay to localhost traffic (IPAddressAllow=localhost) and
# drops every capability. Widen exactly what the chosen listener needs, in a
# drop-in so the shipped unit stays identical to upstream.
write_listen_dropin() {
  local dir="${SYSTEMD_DIR}/tproxy-server.service.d" file
  file="${dir}/listen.conf"
  if is_loopback_ip "${LISTEN_HOST_V}" && (( LISTEN_PORT_V >= 1024 )); then
    rm -f "${file}"
    rmdir "${dir}" 2>/dev/null || true
    return 0
  fi
  install -d -m 0755 "${dir}"
  {
    echo "# Managed by tproxy-server.sh"
    echo "[Service]"
    if ! is_loopback_ip "${LISTEN_HOST_V}"; then
      echo "IPAddressAllow=any"
    fi
    if (( LISTEN_PORT_V < 1024 )); then
      echo "AmbientCapabilities=CAP_NET_BIND_SERVICE"
      echo "CapabilityBoundingSet=CAP_NET_BIND_SERVICE"
    fi
  } > "${file}"
  chmod 0644 "${file}"
}

retire_upstream_caddy() {
  # A previous run of the upstream installer leaves Caddy owning :80/:443.
  [[ -f "${SYSTEMD_DIR}/caddy.service.d/tproxy.conf" ]] || return 0
  warn "检测到上游安装脚本部署的 Caddy（占用 80/443）。"
  if confirm "停止并禁用这个 Caddy，好让你的前置接管 443?" y; then
    systemctl disable --now caddy.service >/dev/null 2>&1 || true
    rm -f "${SYSTEMD_DIR}/caddy.service.d/tproxy.conf"
    rmdir "${SYSTEMD_DIR}/caddy.service.d" 2>/dev/null || true
    log "Caddy 已停用（二进制 /usr/local/bin/caddy 与 /etc/caddy 保留，可自行删除）。"
  fi
}

retire_official_mtproxy() {
  # Switching to an external backend: stop the official one this script installed.
  [[ -f "${SYSTEMD_DIR}/mtproxy.service" || -f /etc/init.d/mtproxy ]] || return 0
  if [[ "${INIT}" == "systemd" ]]; then
    svc_disable_stop refresh-mtproxy-config.timer
  else
    rm -f /etc/periodic/daily/refresh-mtproxy-config
  fi
  svc_disable_stop mtproxy.service
  log "已停用之前安装的 MTProxy（文件保留在 /opt/MTProxy 与 /etc/mtproxy）。"
}

write_nginx_example() {
  load_state || true
  local host="${S_HOSTNAME:-${HOSTNAME_V:-proxy.example.com}}" target
  target="$(relay_local_target "${S_LISTEN_HOST:-127.0.0.1}" "${S_LISTEN_PORT:-8080}")"
  cat > "${NGINX_EXAMPLE}" <<EOF
# tproxy-server 前置示例（nginx >= 1.25.1）。证书自备（acme.sh / certbot 等）。
# 要点：整个域名的所有路径都反代到 relay；保留原始 Host；X-Forwarded-For 只能是单个 IP；
#       关闭缓冲；长轮询 25s，读超时须远大于它；WebSocket 模式需要 Upgrade 头；
#       不要记录访问日志（URL 中带有桥接凭证）。
map \$http_upgrade \$tproxy_connection {
    default upgrade;
    ''      '';
}

server {
    listen 443 ssl;
    listen [::]:443 ssl;
    http2 on;
    server_name ${host};

    ssl_certificate     /etc/ssl/${host}/fullchain.pem;
    ssl_certificate_key /etc/ssl/${host}/privkey.pem;
    ssl_protocols TLSv1.2 TLSv1.3;

    access_log off;
    client_max_body_size 3m;
    add_header Strict-Transport-Security "max-age=31536000; includeSubDomains" always;

    location / {
        # 前置在另一台机器时，改成 relay 的可达地址，并把前置 IP 加入 trusted_proxies。
        proxy_pass http://${target};
        proxy_http_version 1.1;
        proxy_set_header Host \$host;
        # 恰好一个 IP。若前面还有 CDN，请先用 real_ip 模块还原真实客户端 IP。
        proxy_set_header X-Forwarded-For \$remote_addr;
        proxy_set_header X-Forwarded-Proto https;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection \$tproxy_connection;
        proxy_buffering off;
        proxy_request_buffering off;
        proxy_read_timeout 300s;
        proxy_send_timeout 300s;
    }
}

server {
    listen 80;
    listen [::]:80;
    server_name ${host};
    access_log off;
    return 301 https://\$host\$request_uri;
}
EOF
  chmod 0644 "${NGINX_EXAMPLE}"
}

wait_for() {
  local url="$1" attempt
  for ((attempt = 0; attempt < 20; attempt++)); do
    curl --fail --silent --output /dev/null "${url}" && return 0
    sleep 1
  done
  return 1
}

do_install() {
  preflight
  log "系统: ${OS_NAME} (${PM} + ${INIT}, ${ARCH})"
  # Needed by the prompts themselves (ss, base32, ip) on minimal / busybox systems.
  install_base_packages
  if svc_active tproxy-server.service; then
    warn "tproxy-server 已在运行，将执行重装（token.key 与站点目录保留）。"
  fi
  collect_inputs
  print_summary
  confirm "确认开始安装?" y || die "已取消。"

  umask 077
  fetch_release
  VERSION_V="${PKG_VERSION}"

  create_system_user tproxy

  if [[ "${BACKEND_KIND_V}" == "official" ]]; then
    install_official_mtproxy
  else
    retire_official_mtproxy
  fi

  install -o root -g root -m 0755 "${PKG_DIR}/tproxy-server" "${BIN}"
  install_site
  write_config
  install_relay_units
  save_state
  write_nginx_example

  "${BIN}" -config "${CONFIG_FILE}" -profiles-file "${PROFILES_FILE}" -check || die "配置校验失败。"

  retire_upstream_caddy

  log "启动服务 ..."
  svc_reload
  [[ "${INIT}" != "systemd" ]] || svc_enable_start tproxy-firewall.service
  if [[ "${BACKEND_KIND_V}" == "official" ]]; then
    svc_enable_start mtproxy.service
    svc_restart mtproxy.service
    if [[ "${INIT}" == "systemd" ]]; then
      svc_enable_start refresh-mtproxy-config.timer
    else
      # The daily refresh needs crond; minimal Alpine images lack its service script.
      if [[ ! -x /etc/init.d/crond && "${PM}" == "apk" ]]; then pm_install busybox-openrc || true; fi
      if [[ -x /etc/init.d/crond ]]; then
        svc_enable_start crond
      else
        warn "未找到 crond，MTProxy 路由配置不会每日自动刷新（/usr/local/sbin/refresh-mtproxy-config）。"
      fi
    fi
  fi
  svc_enable_start tproxy-server.service
  svc_restart tproxy-server.service

  if wait_for "http://127.0.0.1:${ADMIN_PORT_V}/readyz"; then
    log "relay 与 MTProxy 后端均已就绪。"
  else
    warn "relay 20 秒内未就绪，排查: $(log_hint tproxy-server)"
  fi
  show_info
}

# ----------------------------------------------------------------------------
# Menu actions
# ----------------------------------------------------------------------------
require_installed() {
  [[ -f "${CONFIG_FILE}" && -f "${PROFILES_FILE}" && -x "${BIN}" ]] || die "未检测到安装，请先执行选项 1。"
  load_state || die "缺少 ${STATE_FILE}（不是由本脚本安装？请先用选项 1 重装）。"
}

do_update() {
  preflight
  require_installed
  install_base_packages
  local target health ready was_ready=""
  target="$(resolve_version "${TP_VERSION}")"
  if [[ "${target}" == "${S_VERSION}" ]]; then
    log "已是 ${target}。"
    confirm "仍然重新安装 ${target}?" n || return 0
  fi
  TP_VERSION="${target}"
  fetch_release

  health="http://127.0.0.1:${S_ADMIN_PORT}/healthz"
  ready="http://127.0.0.1:${S_ADMIN_PORT}/readyz"
  if curl --fail --silent --output /dev/null "${ready}"; then was_ready=1; fi

  log "用现有配置校验新版本 ..."
  "${PKG_DIR}/tproxy-server" -config "${CONFIG_FILE}" -profiles-file "${PROFILES_FILE}" -check \
    || die "新版本无法通过现有配置校验，未做任何更改。"

  install -o root -g root -m 0755 "${BIN}" "${BIN}.previous"
  install -o root -g root -m 0755 "${PKG_DIR}/tproxy-server" "${BIN}.next"
  mv -f "${BIN}.next" "${BIN}"

  log "重启 tproxy-server ..."
  if ! svc_restart tproxy-server.service || ! wait_for "${health}" ||
     { [[ -n "${was_ready}" ]] && ! wait_for "${ready}"; }; then
    err "新版本未通过健康检查，回滚到 ${S_VERSION} ..."
    install -o root -g root -m 0755 "${BIN}.previous" "${BIN}.next"
    mv -f "${BIN}.next" "${BIN}"
    svc_restart tproxy-server.service || true
    if wait_for "${health}"; then
      warn "已回滚，旧版本运行正常。"
    else
      err "回滚后仍不健康：$(log_hint tproxy-server)"
    fi
    exit 1
  fi
  if [[ "${S_BACKEND_KIND}" == "official" ]]; then
    update_mtproxy_binary "${was_ready}" "${ready}"
  fi
  save_state_from_loaded "VERSION_V=${PKG_VERSION}"
  log "已更新到 ${PKG_VERSION}（旧二进制保留为 ${BIN}.previous）。现有载体会话已失效，客户端会自动重连。"
}

# Swap in the release's MTProxy build; put the old binary back if the relay
# stops being ready.
update_mtproxy_binary() {
  local was_ready="$1" ready="$2" pkg="${PKG_DIR}/mtproxy/mtproto-proxy" previous="${WORK_DIR}/mtproto-proxy.previous"
  if [[ ! -x "${pkg}" ]]; then
    warn "${PKG_VERSION} 不含预编译 MTProxy，后端保持不变。"
    return 0
  fi
  if [[ -x "${MTPROXY_BIN}" ]] && cmp -s "${pkg}" "${MTPROXY_BIN}"; then
    return 0
  fi
  [[ ! -x "${MTPROXY_BIN}" ]] || cp -p "${MTPROXY_BIN}" "${previous}"
  install_mtproxy_binary
  log "重启 MTProxy ..."
  if svc_restart mtproxy.service && { [[ -z "${was_ready}" ]] || wait_for "${ready}"; }; then
    return 0
  fi
  if [[ -f "${previous}" ]]; then
    err "新 MTProxy 未就绪，恢复旧版本 ..."
    install -o root -g root -m 0755 "${previous}" "${MTPROXY_BIN}.next"
    mv -f "${MTPROXY_BIN}.next" "${MTPROXY_BIN}"
    svc_restart mtproxy.service || true
  fi
  warn "MTProxy 后端未就绪，排查: $(log_hint mtproxy)"
}

do_change_mode() {
  preflight
  require_installed
  local secret current new backend
  secret="$(profile_secret)" || die "无法从 ${PROFILES_FILE} 读取密钥。"
  valid_secret "${secret}" || die "${PROFILES_FILE} 中的密钥格式无法识别（手动维护过多个 profile？请直接编辑该文件）。"
  if (( $(grep -o '"secret"' "${PROFILES_FILE}" | wc -l) > 1 )); then
    die "${PROFILES_FILE} 中有多个 profile，请手动编辑 carrier_mode。"
  fi
  backend="$(sed -n 's/.*"backend"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "${PROFILES_FILE}" | head -n1)"
  backend="${backend:-${S_BACKEND}}"
  current="$(profile_mode)"
  log "当前传输模式: ${current}"
  select_mode new "${current}"
  if [[ "${new}" == "${current}" ]]; then
    log "模式未变化。"; return 0
  fi
  cp -a "${PROFILES_FILE}" "${PROFILES_FILE}.bak"
  write_profiles "${secret}" "${new}" "${backend}"
  if ! "${BIN}" -config "${CONFIG_FILE}" -profiles-file "${PROFILES_FILE}" -check; then
    mv -f "${PROFILES_FILE}.bak" "${PROFILES_FILE}"
    die "校验失败，已恢复原配置。"
  fi
  rm -f "${PROFILES_FILE}.bak"
  save_state_from_loaded "MODE_V=${new}"
  svc_restart tproxy-server.service
  if wait_for "http://127.0.0.1:${S_ADMIN_PORT}/readyz"; then
    log "已切换为 ${new} 并重启 relay（客户端会用同一域名和密钥自动重连）。"
  else
    warn "relay 未就绪，查看: $(log_hint tproxy-server)"
  fi
  mode_hint "${new}"
}

mode_hint() {
  case "$1" in
    https-lanes) warn "https-lanes 依赖前置对客户端开启 HTTP/2（nginx: http2 on;）。" ;;
    websocket|websocket-lanes) warn "WebSocket 模式需要前置透传 Upgrade/Connection 头，且读超时足够长。" ;;
  esac
}

listen_hint() {
  local host="$1" port="$2" trusted="$3"
  is_loopback_ip "${host}" && return 0
  warn "relay 在 $(join_hostport "${host}" "${port}") 上以明文 HTTP 对外监听；Telegram 客户端只走 HTTPS:443，"
  warn "所以仍需前置终止 TLS。请在主机/云防火墙上只对前置开放 ${port}/tcp，不要对公网直接开放。"
  if have_cmd firewall-cmd && firewall-cmd --state >/dev/null 2>&1; then
    warn "firewalld 正在运行，前置在另一台机器时需放行，例如: firewall-cmd --permanent --add-rich-rule='rule family=ipv4 source address=<前置IP> port port=${port} protocol=tcp accept' && firewall-cmd --reload"
  fi
  if [[ -z "${trusted}" ]]; then
    warn "未配置可信前置：异机前置转发来的请求会以前置自身 IP 计入限流（max_*_per_ip 默认关闭，影响不大）。"
  fi
}

# Client-facing secret: plain hex at the root; under a base path it is unpadded
# base64url of 0x70 || raw secret (see README section 6).
web_proxy_secret() {
  local secret="$1" base_path="$2"
  if [[ -z "${base_path}" ]]; then
    printf %s "${secret}"; return
  fi
  { printf '\x70'; printf "$(printf %s "${secret}" | sed 's/../\\x&/g')"; } \
    | base64 | tr '+/' '-_' | tr -d '=\n'
}

show_info() {
  preflight
  require_installed
  local secret mode address link_secret target svc st units
  secret="$(profile_secret)"
  mode="$(profile_mode)"
  target="$(relay_local_target "${S_LISTEN_HOST}" "${S_LISTEN_PORT}")"
  address="${S_HOSTNAME}"
  [[ -z "${S_BASE_PATH}" ]] || address="${S_HOSTNAME}/${S_BASE_PATH}"
  link_secret="$(web_proxy_secret "${secret}" "${S_BASE_PATH}")"
  [[ -f "${NGINX_EXAMPLE}" ]] || write_nginx_example

  units="tproxy-firewall tproxy-server"
  [[ "${INIT}" == "openrc" ]] && units="tproxy-server"
  if [[ "${S_BACKEND_KIND}" == "official" ]]; then
    units="tproxy-firewall mtproxy tproxy-server refresh-mtproxy-config.timer"
    [[ "${INIT}" == "openrc" ]] && units="mtproxy tproxy-server"
  fi
  local status_cmd="systemctl --no-pager status ${units}"
  if [[ "${INIT}" == "openrc" ]]; then
    status_cmd="rc-status; tail -n 50 /var/log/tproxy-server.log"
    [[ "${S_BACKEND_KIND}" != "official" ]] || status_cmd+="; tail -n 50 /var/log/mtproxy.log"
  fi
  echo >&2
  echo "==================== 服务状态 ====================" >&2
  printf '  %-30s %s\n' "system" "${OS_NAME} (${INIT})" >&2
  printf '  %-30s %s\n' "version" "${S_VERSION}" >&2
  for svc in ${units}; do
    if svc_active "${svc}"; then st=active; else st=inactive; fi
    printf '  %-30s %s\n' "${svc}" "${st}" >&2
  done
  if curl --fail --silent --output /dev/null "http://127.0.0.1:${S_ADMIN_PORT}/readyz"; then
    echo "  readyz                         ok" >&2
  else
    echo "  readyz                         未就绪（MTProxy 后端或 relay 异常）" >&2
  fi
  cat <<EOF

==================== 连接信息 ====================
  传输模式        : ${mode}
  MTProxy 后端    : ${S_BACKEND}（${S_BACKEND_KIND}）
  MTProxy 内部密钥: ${secret}
  Proxy server    : ${address}
  Proxy secret    : ${link_secret}
  分享链接        : https://t.me/webproxy?server=${address//\//%2F}&secret=${link_secret}

==================== TLS 前置 ====================
  relay 监听      : $(join_hostport "${S_LISTEN_HOST}" "${S_LISTEN_PORT}")（明文 HTTP）
  可信前置        : 本机回环${S_TRUSTED_PROXIES:+, ${S_TRUSTED_PROXIES}}
  本脚本不终止 TLS。请让前置在 443 上为 ${S_HOSTNAME} 终止 TLS，
  并把该域名的【所有路径】反代到 relay（同机前置用 http://${target}）
  nginx 示例: ${NGINX_EXAMPLE}
  要求: 保留原始 Host；X-Forwarded-For 只能是单个 IP；关闭缓冲；读超时 >= 60s；
        WebSocket 模式需透传 Upgrade；https-lanes 需对客户端开 HTTP/2；不记访问日志。

==================== 自检命令 ====================
  ${status_cmd}
  curl --fail http://127.0.0.1:${S_ADMIN_PORT}/readyz
  curl --fail -H 'Host: ${S_HOSTNAME}' http://${target}/
  curl --fail https://${S_HOSTNAME}/         # 前置配置好之后
EOF
  if [[ "${S_BACKEND_KIND}" == "official" ]]; then
    echo "  curl -s http://127.0.0.1:8888/stats | grep total_ready_targets   # 应大于 0"
  fi
  mode_hint "${mode}"
  listen_hint "${S_LISTEN_HOST}" "${S_LISTEN_PORT}" "${S_TRUSTED_PROXIES}"
}

do_uninstall() {
  preflight
  local answer="" official=1
  if load_state && [[ "${S_BACKEND_KIND}" == "external" ]]; then official=0; fi
  if (( official )); then
    warn "将删除: tproxy-server / MTProxy / 防火墙表 / 刷新定时器 的服务与程序，${ETC_DIR}（含 token.key），/etc/mtproxy，/opt/MTProxy。"
  else
    warn "将删除: tproxy-server 的服务与程序，${ETC_DIR}（含 token.key）。你自己的 MTProxy 后端不受影响。"
  fi
  can_prompt_on_tty || die "卸载需要交互确认。"
  ask answer "输入 UNINSTALL 确认" ""
  [[ "${answer}" == "UNINSTALL" ]] || die "已取消。"

  local u units="tproxy-server.service tproxy-firewall.service"
  if (( official )); then
    units="refresh-mtproxy-config.timer refresh-mtproxy-config.service tproxy-server.service mtproxy.service tproxy-firewall.service"
  fi
  if [[ "${INIT}" == "openrc" ]]; then
    units="tproxy-server.service"
    (( ! official )) || units+=" mtproxy.service"
  fi
  for u in ${units}; do
    svc_disable_stop "${u}"
    rm -f "${SYSTEMD_DIR}/${u}" "/etc/init.d/${u%.service}"
  done
  rm -rf "${SYSTEMD_DIR}/tproxy-server.service.d" "${SYSTEMD_DIR}/mtproxy.service.d"
  rm -f /var/log/tproxy-server.log /var/log/mtproxy.log /etc/periodic/daily/refresh-mtproxy-config
  svc_reload
  if have_cmd nft; then nft delete table inet tproxy_backend >/dev/null 2>&1 || true; fi
  rm -f "${BIN}" "${BIN}.previous"
  rm -rf "${ETC_DIR}"
  if (( official )); then
    rm -f /usr/local/sbin/refresh-mtproxy-config
    rm -rf /etc/mtproxy /opt/MTProxy
    delete_system_user mtproxy
  fi
  if [[ -d "${SITE_ROOT}" ]] && confirm "同时删除伪装站目录 ${SITE_ROOT}?" n; then
    rm -rf "${SITE_ROOT}"
  fi
  delete_system_user tproxy
  log "卸载完成（你的 TLS 前置未动）。"
}

# ----------------------------------------------------------------------------
# Main
# ----------------------------------------------------------------------------
print_menu() {
  cat >/dev/tty <<'EOF'

 tproxy-server 管理脚本（预编译二进制 / 无 Caddy）
 ———————————————————————————————
  1) 安装 / 重装
  2) 更新 relay
  3) 切换传输模式
  4) 查看连接信息
  5) 卸载
  0) 退出
EOF
}

main() {
  local choice="${TP_MENU_CHOICE}"
  if [[ $# -gt 0 ]]; then choice="$1"; fi
  case "${choice}" in -h|--help|help) usage; exit 0 ;; esac

  if [[ -z "${choice}" ]]; then
    can_prompt_on_tty || { usage; die "没有可交互的终端，请传入菜单编号，如: bash tproxy-server.sh 4"; }
    print_menu
    ask choice "请输入 [0-5]" ""
  fi

  case "${choice}" in
    1|install)   do_install ;;
    2|update)    do_update ;;
    3|mode)      do_change_mode ;;
    4|info)      show_info ;;
    5|uninstall) do_uninstall ;;
    0|q|exit)    exit 0 ;;
    *) err "无效选择: ${choice}"; usage; exit 1 ;;
  esac
}

if [[ "${BASH_SOURCE[0]:-$0}" == "$0" ]]; then
  main "$@"
fi
