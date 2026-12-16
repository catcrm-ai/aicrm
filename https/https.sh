#!/usr/bin/env bash
# 在 Linux 宿主机安装 Caddy，将 80/443 反代到指定上游，自动申请并续签 HTTPS 证书。
# 用法：sudo ./https.sh --domain example.com --upstream 127.0.0.1:8080
#
# 安装策略（兼顾国内镜像速度与跨发行版一致性）：
#   1. 已存在可用 caddy 时直接复用（--force 时重装）
#   2. 若设置 CADDY_DOWNLOAD_URL（推荐国内自建 OSS/COS 镜像），直接下载二进制或 .tar.gz
#   3. 否则优先尝试系统仓库（国内已配镜像时秒装）→ 降级官方静态二进制
#
# 退出码：0 成功 | 1 参数错误 | 2 环境不支持 | 3 安装失败 | 4 配置校验失败 | 5 启动或证书未就绪 | 6 端口冲突

# 兼容 `sh https.sh` 启动：先用纯 POSIX 语法自举切换到 bash
case "${BASH_VERSION:+bash}:${SHELLOPTS:-}" in
    bash:*posix*|:*)
        command -v bash >/dev/null 2>&1 || { echo "[https] 需要 bash，请先安装" >&2; exit 2; }
        [ -f "$0" ] || { echo "[https] 通过管道执行时请用 bash 而非 sh" >&2; exit 2; }
        unset POSIXLY_CORRECT
        exec bash "$0" "$@"
        ;;
esac

set -euo pipefail

###############################################################################
# 1. 常量与状态
###############################################################################

readonly SCRIPT_NAME="https" MARK="https.sh"
readonly EXIT_USAGE=1 EXIT_ENV=2 EXIT_INSTALL=3 EXIT_CONFIG=4 EXIT_SERVICE=5 EXIT_PORT=6
readonly CADDYFILE="/etc/caddy/Caddyfile" CONF_DIR="/etc/caddy/conf.d" BACKUP_DIR="/etc/caddy/backup"
readonly UNIT_FILE="/etc/systemd/system/caddy.service" CADDY_HOME="/var/lib/caddy"
readonly PKG_BIN="/usr/bin/caddy" LOCAL_BIN="/usr/local/bin/caddy"
readonly DOWNLOAD_API="https://caddyserver.com/api/download"
readonly STAGING_CA="https://acme-staging-v02.api.letsencrypt.org/directory"
readonly IP_PROBES=("https://4.ipw.cn" "http://ip.3322.net" "https://ip.sb")

readonly DOMAIN_RE='^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+([a-z]{2,63}|xn--[a-z0-9-]{2,59})$'
readonly IPV4_RE='^([0-9]{1,3}\.){3}[0-9]{1,3}$'
readonly UPSTREAM_V6_RE='^\[([0-9A-Fa-f:.]+)\]:([0-9]{1,5})$'
readonly UPSTREAM_HOST_RE='^([A-Za-z0-9._-]+):([0-9]{1,5})$'

WAIT_TIMEOUT="${WAIT_TIMEOUT:-90}"
CADDY_DOWNLOAD_URL="${CADDY_DOWNLOAD_URL:-}"
CADDY_SHA256="${CADDY_SHA256:-}"

RAW_DOMAINS=() DOMAINS=()
DOMAINS_TEXT="" OPT_UPSTREAM="" OPT_REMOVE="" SITE_FILE="" TMP_DIR="" CADDY_BIN=""
OPT_STAGING=0 OPT_NO_FIREWALL=0 OPT_FORCE=0 OPT_LIST=0 OPT_UNINSTALL=0
UPSTREAM_INSECURE=0 DNS_ALL_READY=1 CONFIG_CHANGED=0 UNIT_CHANGED=0 BINARY_UPDATED=0
OS_NAME="未知发行版" PKG_MGR="none"

###############################################################################
# 2. 基础工具函数
###############################################################################

if [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then
    readonly C_INFO=$'\033[1;34m' C_OK=$'\033[1;32m' C_WARN=$'\033[1;33m' C_ERR=$'\033[1;31m' C_RESET=$'\033[0m'
else
    readonly C_INFO="" C_OK="" C_WARN="" C_ERR="" C_RESET=""
fi

log()  { printf '%s>>>%s %s\n' "${C_INFO}" "${C_RESET}" "$*"; }
ok()   { printf '%s[OK]%s %s\n' "${C_OK}" "${C_RESET}" "$*"; }
warn() { printf '%s[警告]%s %s\n' "${C_WARN}" "${C_RESET}" "$*" >&2; }
die()  { local code="$1"; shift; printf '%s[%s]%s %s\n' "${C_ERR}" "${SCRIPT_NAME}" "${C_RESET}" "$*" >&2; exit "${code}"; }

cleanup() { if [ -n "${TMP_DIR}" ] && [ -d "${TMP_DIR}" ]; then rm -rf "${TMP_DIR}"; fi; }
to_lower() { printf '%s' "$1" | tr '[:upper:]' '[:lower:]'; }
file_magic_hex() { head -c "$2" "$1" 2>/dev/null | od -An -tx1 | tr -d ' \n'; }
is_elf() { [ "$(file_magic_hex "$1" 4)" = "7f454c46" ]; }

confirm() {
    local prompt="$1" reply=""
    if [ "${OPT_FORCE}" = "1" ]; then return 0; fi
    [ -t 0 ] || die "${EXIT_USAGE}" "非交互环境下执行危险操作需附加 --force 确认"
    printf '%s [y/N] ' "${prompt}" >&2
    read -r reply || true
    case "${reply}" in [yY]|[yY][eE][sS]) return 0 ;; *) log "已取消操作"; exit 0 ;; esac
}

is_ipv4() {
    local ip="$1" o1 o2 o3 o4 o
    [[ "${ip}" =~ ${IPV4_RE} ]] || return 1
    IFS=. read -r o1 o2 o3 o4 <<< "${ip}"
    for o in "${o1}" "${o2}" "${o3}" "${o4}"; do [ "$((10#${o}))" -le 255 ] || return 1; done
}

pkg_run() {
    local rc=0 log_file="${TMP_DIR}/pkg.log"
    if [ -t 2 ]; then "$@" || rc=$?; return "${rc}"; fi
    "$@" >"${log_file}" 2>&1 || rc=$?
    if [ "${rc}" -ne 0 ] && [ -f "${log_file}" ]; then tail -n 8 "${log_file}" | sed 's/^/    /' >&2; fi
    return "${rc}"
}

ensure_curl() {
    if command -v curl >/dev/null 2>&1; then return 0; fi
    log "未找到 curl，尝试通过包管理器安装"
    case "${PKG_MGR}" in
        apt)
            DEBIAN_FRONTEND=noninteractive pkg_run apt-get update -qq \
                -o Acquire::http::Timeout=15 -o Acquire::https::Timeout=15 -o Acquire::Retries=1 || true
            DEBIAN_FRONTEND=noninteractive pkg_run apt-get install -y -qq \
                -o Acquire::http::Timeout=15 -o Acquire::https::Timeout=15 -o Acquire::Retries=1 curl || true
            ;;
        dnf|yum) pkg_run "${PKG_MGR}" install -y --setopt=timeout=15 --setopt=retries=1 curl || true ;;
    esac
    command -v curl >/dev/null 2>&1 || die "${EXIT_INSTALL}" "系统未安装 curl 且自动安装失败，请先手动安装 curl"
}

curl_download() {
    local url="$1" out="$2" max_time="${3:-300}" rc=0
    local args=(-fL --retry 2 --connect-timeout 15 --speed-limit 4096 --speed-time 45 --max-time "${max_time}")
    rm -f "${out}"
    if [ -t 2 ]; then curl --progress-bar "${args[@]}" -o "${out}" "${url}" || rc=$?
    else curl -sS "${args[@]}" -o "${out}" "${url}" || rc=$?; fi
    if [ "${rc}" -ne 0 ]; then rm -f "${out}"; fi
    return "${rc}"
}

###############################################################################
# 3. 参数解析与校验
###############################################################################

usage() {
    cat <<'EOF'
用法: sudo ./https.sh --domain <域名>[,<域名>...] --upstream <host:port> [选项]

支持同机多站点并存（/etc/caddy/conf.d/<主域名>.caddy），重复执行已有域名会更新该站点。

必填（添加/更新站点时）:
  --domain <列表>        域名（空格或中/英文逗号分隔，可多次传入，自动规范化并去重）
  --upstream <地址>      反代目标 host:port（支持 IPv4 / [IPv6] / 主机名，可带 http(s)://）

管理与选项:
  --list                 查看当前已配置的所有站点
  --remove <域名>        删除指定域名对应的站点配置（不影响其他站点）
  --staging              使用 Let's Encrypt 测试 CA（仅当前站点，调试用，浏览器不信任）
  --no-firewall          跳过 firewalld / ufw 端口放行
  --force                强制重装/重启、接管非托管 Caddyfile，或跳过卸载/多域名删除确认
  --uninstall            彻底卸载：停止服务并移除程序、配置、证书与 caddy 用户
  -h, --help             显示本帮助信息

可选环境变量（国内镜像/内网推荐）:
  CADDY_DOWNLOAD_URL     自定义 Caddy 二进制或 .tar.gz 下载地址（如国内 OSS/COS 镜像）
  CADDY_SHA256           校验自定义下载文件的 SHA256
  WAIT_TIMEOUT           证书就绪等待超时秒数（默认 90）
EOF
}

require_opt_val() { [ "$#" -ge 2 ] && [ -n "$2" ] || die "${EXIT_USAGE}" "$1 缺少参数值"; }
valid_site_name() { [ "${#1}" -le 253 ] && [[ "$1" =~ ${DOMAIN_RE} ]]; }

normalize_domain() {
    local name
    name="$(to_lower "$1")"
    case "${name}" in https://*) name="${name#https://}" ;; http://*) name="${name#http://}" ;; esac
    while [[ "${name}" == */ ]]; do name="${name%/}"; done
    if [[ "${name}" == *. ]] && [[ "${name%.}" =~ ${DOMAIN_RE} ]]; then name="${name%.}"; fi
    printf '%s' "${name}"
}

parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --domain)      require_opt_val "$1" "${2:-}"; RAW_DOMAINS+=("$2"); shift 2 ;;
            --domain=*)    require_opt_val "--domain" "${1#*=}"; RAW_DOMAINS+=("${1#*=}"); shift ;;
            --upstream)    require_opt_val "$1" "${2:-}"; OPT_UPSTREAM="$2"; shift 2 ;;
            --upstream=*)  require_opt_val "--upstream" "${1#*=}"; OPT_UPSTREAM="${1#*=}"; shift ;;
            --remove)      require_opt_val "$1" "${2:-}"; OPT_REMOVE="$2"; shift 2 ;;
            --remove=*)    require_opt_val "--remove" "${1#*=}"; OPT_REMOVE="${1#*=}"; shift ;;
            --staging)     OPT_STAGING=1; shift ;;
            --no-firewall) OPT_NO_FIREWALL=1; shift ;;
            --force)       OPT_FORCE=1; shift ;;
            --list)        OPT_LIST=1; shift ;;
            --uninstall)   OPT_UNINSTALL=1; shift ;;
            -h|--help)     usage; exit 0 ;;
            *)             usage >&2; die "${EXIT_USAGE}" "未知参数：$1" ;;
        esac
    done
}

expand_domains() {
    local IFS=' ' raw clean part norm seen=" " invalid=""
    set -f
    for raw in "${RAW_DOMAINS[@]+"${RAW_DOMAINS[@]}"}"; do
        clean="${raw//，/ }"
        for part in $(printf '%s' "${clean}" | tr '[:space:],' ' '); do
            norm="$(normalize_domain "${part}")"
            if [ "${norm}" != "$(to_lower "${part}")" ]; then log "已自动规范化域名：${part} → ${norm}"; fi
            if ! valid_site_name "${norm}"; then invalid="${part}"; break 2; fi
            case "${seen}" in *" ${norm} "*) continue ;; esac
            seen="${seen}${norm} "
            DOMAINS+=("${norm}")
        done
    done
    set +f
    [ -z "${invalid}" ] || die "${EXIT_USAGE}" "域名格式不正确：${invalid}（只需填域名，不能带路径或端口；中文域名请先转为 punycode）"
}

validate_upstream() {
    local rest="${OPT_UPSTREAM}" scheme="" host="" port_str="" port_num
    case "$(to_lower "${rest}")" in
        https://*) scheme="https"; rest="${rest:8}" ;;
        http://*)  scheme="http";  rest="${rest:7}" ;;
    esac
    while [[ "${rest}" == */ ]]; do rest="${rest%/}"; done
    [[ "${rest}" != */* ]] || die "${EXIT_USAGE}" "--upstream 不能包含路径后缀（${OPT_UPSTREAM}），只需填 host:port"

    if [[ "${rest}" =~ ${UPSTREAM_V6_RE} ]]; then
        host="[${BASH_REMATCH[1]}]"; port_str="${BASH_REMATCH[2]}"
    elif [[ "${rest}" =~ ${UPSTREAM_HOST_RE} ]]; then
        host="${BASH_REMATCH[1]}"; port_str="${BASH_REMATCH[2]}"
    else
        die "${EXIT_USAGE}" "--upstream 需为 host:port（或 [ipv6]:port），可带 http(s)://，例如 127.0.0.1:8080"
    fi

    port_num=$((10#${port_str}))
    if [ "${port_num}" -lt 1 ] || [ "${port_num}" -gt 65535 ]; then
        die "${EXIT_USAGE}" "上游端口超出有效范围（1-65535）：${port_num}"
    fi
    OPT_UPSTREAM="${scheme:+${scheme}://}${host}:${port_num}"
    if [ "${scheme}" = "https" ] && { [ "$(to_lower "${host}")" = "localhost" ] || is_ipv4 "${host}" || [[ "${host}" == \[*\] ]]; }; then
        UPSTREAM_INSECURE=1
    fi
}

validate_args() {
    local mode_count=0
    [[ "${WAIT_TIMEOUT}" =~ ^[1-9][0-9]*$ ]] || die "${EXIT_USAGE}" "WAIT_TIMEOUT 必须为正整数：${WAIT_TIMEOUT}"
    if [ "${OPT_UNINSTALL}" = "1" ]; then mode_count=$((mode_count + 1)); fi
    if [ "${OPT_LIST}" = "1" ]; then mode_count=$((mode_count + 1)); fi
    if [ -n "${OPT_REMOVE}" ]; then mode_count=$((mode_count + 1)); fi
    [ "${mode_count}" -le 1 ] || die "${EXIT_USAGE}" "--uninstall、--list、--remove 不能同时使用"

    if [ "${mode_count}" -eq 1 ]; then
        if [ "${#RAW_DOMAINS[@]}" -gt 0 ] || [ -n "${OPT_UPSTREAM}" ]; then
            die "${EXIT_USAGE}" "--uninstall、--list、--remove 不能与 --domain / --upstream 同时使用"
        fi
        if [ -n "${OPT_REMOVE}" ]; then
            OPT_REMOVE="$(normalize_domain "${OPT_REMOVE}")"
            valid_site_name "${OPT_REMOVE}" || die "${EXIT_USAGE}" "--remove 域名格式不正确：${OPT_REMOVE}"
        fi
        return 0
    fi

    if [ "${#RAW_DOMAINS[@]}" -eq 0 ]; then usage >&2; die "${EXIT_USAGE}" "缺少必填参数 --domain"; fi
    if [ -z "${OPT_UPSTREAM}" ]; then usage >&2; die "${EXIT_USAGE}" "缺少必填参数 --upstream"; fi

    expand_domains
    [ "${#DOMAINS[@]}" -gt 0 ] || die "${EXIT_USAGE}" "未提供有效的 --domain"
    DOMAINS_TEXT="$(printf '%s, ' "${DOMAINS[@]}")"
    DOMAINS_TEXT="${DOMAINS_TEXT%, }"
    SITE_FILE="${CONF_DIR}/${DOMAINS[0]}.caddy"
    validate_upstream
}

###############################################################################
# 4. 环境检测与运行前预检
###############################################################################

is_container() {
    (command -v systemd-detect-virt >/dev/null 2>&1 && systemd-detect-virt -cq 2>/dev/null) \
        || [ -f /.dockerenv ] || [ -f /run/.containerenv ] \
        || grep -qaE '(docker|lxc|kubepods|containerd)' /proc/1/cgroup 2>/dev/null
}

check_environment() {
    local f
    [ "$(uname -s)" = "Linux" ] || die "${EXIT_ENV}" "本脚本仅支持在 Linux 上执行，当前系统：$(uname -s)"
    [ "$(id -u)" -eq 0 ] || die "${EXIT_ENV}" "需要 root 权限，请使用 sudo 执行本脚本"
    if [ ! -d /run/systemd/system ] || ! command -v systemctl >/dev/null 2>&1; then
        if is_container; then die "${EXIT_ENV}" "当前处于无 systemd 的容器环境，请在 Linux 宿主机上运行本脚本"; fi
        die "${EXIT_ENV}" "未检测到运行中的 systemd（/run/systemd/system 不存在）"
    fi
    if is_container; then warn "检测到系统容器环境（如 LXC/PVE），请确认宿主机已将 80/443 端口路由至本容器"; fi

    for f in /etc/os-release /usr/lib/os-release; do
        if [ -r "${f}" ]; then
            OS_NAME="$(awk -F= '/^PRETTY_NAME=/{sub(/^[^=]*=/,""); gsub(/["'\'']/,""); print; exit}' "${f}" || true)"
            break
        fi
    done
    [ -n "${OS_NAME}" ] || OS_NAME="未知发行版"
    if command -v apt-get >/dev/null 2>&1; then PKG_MGR="apt"
    elif command -v dnf >/dev/null 2>&1; then PKG_MGR="dnf"
    elif command -v yum >/dev/null 2>&1; then PKG_MGR="yum"
    else PKG_MGR="none"; fi
}

check_ports() {
    local port lines procs proc
    if ! command -v ss >/dev/null 2>&1; then warn "未找到 ss 命令，跳过 80/443 端口占用检测"; return 0; fi

    for port in 80 443; do
        lines="$(ss -lntp 2>/dev/null | awk -v p=":${port}\$" '$4 ~ p || $3 ~ p' || true)"
        [ -n "${lines}" ] || continue
        procs="$(printf '%s\n' "${lines}" | grep -oE '"[^"]+"' | tr -d '"' | sort -u || true)"
        if [ -z "${procs}" ]; then warn "TCP ${port} 端口已被监听但无法识别进程名，若为 nginx/apache 请先停用"; continue; fi
        if [ "${procs}" = "caddy" ]; then log "TCP ${port} 端口当前由 caddy 监听，属正常情况"; continue; fi
        proc="$(printf '%s\n' "${procs}" | awk '$0 != "caddy" { print; exit }')"
        case "${proc}" in
            systemd)
                if systemctl is-active --quiet caddy.socket 2>/dev/null; then log "TCP ${port} 端口由 caddy.socket 托管，属正常情况"
                else die "${EXIT_PORT}" "TCP ${port} 端口被 systemd socket 占用，请用 ss -lntp 排查并停用对应 .socket 服务"; fi ;;
            docker-proxy|rootlesskit|containerd-shim*)
                die "${EXIT_PORT}" "TCP ${port} 端口已被容器占用（${proc}），请用 docker ps 检查并释放宿主机 ${port} 端口" ;;
            *)
                die "${EXIT_PORT}" "TCP ${port} 端口被 ${proc} 占用，请先停止该进程（如 systemctl disable --now ${proc} 或停用对应面板/服务）" ;;
        esac
    done

    lines="$(ss -lnup 2>/dev/null | awk '$4 ~ /:443$/ || $3 ~ /:443$/' || true)"
    if [ -n "${lines}" ]; then
        procs="$(printf '%s\n' "${lines}" | grep -oE '"[^"]+"' | tr -d '"' | sort -u || true)"
        if [ -n "${procs}" ] && [ "${procs}" != "caddy" ]; then
            warn "UDP 443 端口已被 $(printf '%s' "${procs}" | tr '\n' '/') 占用，HTTP/3 (QUIC) 可能无法启用，TCP HTTPS 不受影响"
        fi
    fi
}

check_upstream() {
    local url="${OPT_UPSTREAM}" code args=(-g -sS -m 3 -o /dev/null -w '%{http_code}')
    case "${url}" in http://*|https://*) ;; *) url="http://${url}" ;; esac
    if ! command -v curl >/dev/null 2>&1; then warn "未找到 curl，跳过上游连通性检测"; return 0; fi
    if [[ "${url}" == https://* ]]; then args+=(-k); fi
    code="$(curl "${args[@]}" "${url}" 2>/dev/null || true)"
    if [ -n "${code}" ] && [ "${code}" != "000" ]; then ok "上游 ${OPT_UPSTREAM} 响应正常（HTTP ${code}）"
    else warn "上游 ${OPT_UPSTREAM} 当前未响应，安装仍将继续，请确认后端服务随后启动"; fi
}

check_dns() {
    local public_v4="" local_v4="" has_v6=0 probe addr v4 v6 domain ips matched
    if ! command -v getent >/dev/null 2>&1; then warn "未找到 getent，跳过域名解析检查"; return 0; fi

    if command -v curl >/dev/null 2>&1; then
        for probe in "${IP_PROBES[@]}"; do
            addr="$(curl -4 -fsSL --retry 0 --connect-timeout 3 -m 4 "${probe}" 2>/dev/null | tr -d '[:space:]' || true)"
            if is_ipv4 "${addr}"; then public_v4="${addr}"; break; fi
        done
    fi
    if [ -z "${public_v4}" ]; then warn "无法探测本机公网 IPv4，仅输出域名解析结果供核对"; fi
    if command -v ip >/dev/null 2>&1; then
        local_v4="$(ip -4 -o addr show scope global 2>/dev/null | awk '{split($4,a,"/"); print a[1]}' || true)"
        if [ -n "$(ip -6 -o addr show scope global 2>/dev/null || true)" ]; then has_v6=1; fi
    elif command -v hostname >/dev/null 2>&1; then
        local_v4="$(hostname -I 2>/dev/null | tr ' ' '\n' || true)"
    fi

    for domain in "${DOMAINS[@]}"; do
        v4="$(getent ahostsv4 "${domain}" 2>/dev/null | awk '{print $1}' | sort -u || true)"
        v6="$(getent ahostsv6 "${domain}" 2>/dev/null | awk '$1 !~ /^::ffff:/ {print $1}' | sort -u || true)"
        if [ -z "${v4}" ] && [ -z "${v6}" ]; then
            DNS_ALL_READY=0
            warn "域名 ${domain} 当前无法解析；若刚配置 DNS，Caddy 启动后会在后台自动重试签发"
            continue
        fi
        if [ -n "${v6}" ] && [ "${has_v6}" = "0" ]; then
            warn "域名 ${domain} 存在 AAAA (IPv6) 记录但本机无全局 IPv6，ACME 校验可能失败，建议删除 AAAA 记录"
        fi
        if [ -z "${v4}" ]; then log "域名 ${domain} 仅解析到 IPv6（$(printf '%s' "${v6}" | tr '\n' ' ')）"; continue; fi

        ips="$(printf '%s' "${v4}" | tr '\n' ' ' | sed 's/[[:space:]]*$//')"
        matched=0
        while IFS= read -r addr; do
            if [ -n "${addr}" ] && printf '%s\n' "${local_v4}" | grep -Fqx "${addr}"; then matched=1; break; fi
        done <<< "${v4}"

        if ! printf '%s\n' "${v4}" | grep -qvE '^127\.'; then
            warn "域名 ${domain} 在本机解析为回环地址（${ips}），请检查 /etc/hosts 并确认公网 DNS 已指向本机"
        elif [ "${matched}" = "1" ]; then
            ok "域名 ${domain} 已解析到本机网卡 IP（${ips}）"
        elif [ -n "${public_v4}" ] && printf '%s\n' "${v4}" | grep -Fqx "${public_v4}"; then
            ok "域名 ${domain} 已解析到本机公网 IP（${public_v4}）"
        elif [ -n "${public_v4}" ]; then
            DNS_ALL_READY=0
            warn "域名 ${domain} 解析为 ${ips}，与本机公网 IP ${public_v4} 不一致（若经 CDN 或准备切流请留意）"
        else
            log "域名 ${domain} 当前解析为 ${ips}（请确认与服务器公网 IP 一致）"
        fi
    done
    log "提示：中国大陆服务器请确认域名已完成 ICP 备案，且云安全组已放行 TCP 80/443（及 UDP 443）"
}

###############################################################################
# 5. Caddy 安装（系统仓库优先 → 自定义镜像/官方静态二进制兜底）
###############################################################################

find_working_caddy() {
    local c unit_bin="" path_bin=""
    if command -v systemctl >/dev/null 2>&1; then
        unit_bin="$(systemctl show -p ExecStart caddy 2>/dev/null | sed -n 's/.*path=\([^ ;]*\).*/\1/p' | awk 'NR==1{print; exit}' || true)"
    fi
    if command -v caddy >/dev/null 2>&1; then path_bin="$(command -v caddy)"; fi
    for c in "${unit_bin}" "${PKG_BIN}" "${LOCAL_BIN}" "${path_bin}"; do
        if [ -n "${c}" ] && [ -x "${c}" ] && "${c}" version >/dev/null 2>&1; then printf '%s\n' "${c}"; return 0; fi
    done
    return 1
}

install_pkg_system() {
    log "尝试通过系统 ${PKG_MGR} 仓库安装 Caddy"
    case "${PKG_MGR}" in
        apt)
            DEBIAN_FRONTEND=noninteractive pkg_run apt-get update -qq \
                -o Acquire::http::Timeout=15 -o Acquire::https::Timeout=15 -o Acquire::Retries=1 \
                || warn "apt-get update 存在部分源告警，继续尝试安装"
            apt-cache show caddy >/dev/null 2>&1 || { log "系统 apt 源未收录 caddy"; return 1; }
            DEBIAN_FRONTEND=noninteractive pkg_run apt-get install -y -qq \
                -o Acquire::http::Timeout=15 -o Acquire::https::Timeout=15 -o Acquire::Retries=1 \
                -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold caddy || return 1
            ;;
        dnf|yum) pkg_run "${PKG_MGR}" install -y --setopt=timeout=15 --setopt=retries=1 caddy || return 1 ;;
        *) return 1 ;;
    esac
    if [ -x "${PKG_BIN}" ] && "${PKG_BIN}" version >/dev/null 2>&1; then
        CADDY_BIN="${PKG_BIN}"; hash -r || true; ok "Caddy 安装就绪（$("${CADDY_BIN}" version)）"; return 0
    fi
    warn "系统仓库安装后的 caddy 无法执行，尝试静态二进制方案"
    return 1
}

install_binary() {
    local machine arch="" url dl_file="${TMP_DIR}/caddy-dl" bin_file actual_sha
    ensure_curl
    if [ -n "${CADDY_DOWNLOAD_URL}" ]; then
        url="${CADDY_DOWNLOAD_URL}"
        log "从自定义地址下载 Caddy：${url}"
    else
        machine="$(uname -m)"
        case "${machine}" in
            x86_64|amd64)   arch="amd64" ;;
            aarch64|arm64)  arch="arm64" ;;
            armv7l|armv7)   arch="armv7" ;;
            armv6l|armv6)   arch="armv6" ;;
            armv5l|armv5)   arch="armv5" ;;
            ppc64le|s390x|riscv64) arch="${machine}" ;;
            loongarch64|loong64|sw_64|mips64|mips64el)
                die "${EXIT_INSTALL}" "${machine} 架构暂无官方预编译包且系统源未收录，请自行编译放到 ${LOCAL_BIN} 或设置 CADDY_DOWNLOAD_URL" ;;
            *) die "${EXIT_INSTALL}" "不支持的 CPU 架构：${machine}" ;;
        esac
        url="${DOWNLOAD_API}?os=linux&arch=${arch}"
        log "下载官方静态二进制 caddy_linux_${arch}"
    fi

    curl_download "${url}" "${dl_file}" 300 || return 1

    if [ -n "${CADDY_SHA256}" ]; then
        command -v sha256sum >/dev/null 2>&1 || die "${EXIT_INSTALL}" "已指定 CADDY_SHA256 但系统缺少 sha256sum"
        actual_sha="$(sha256sum "${dl_file}" | awk '{print $1}')"
        [ "$(to_lower "${actual_sha}")" = "$(to_lower "${CADDY_SHA256}")" ] \
            || die "${EXIT_INSTALL}" "下载文件 SHA256 校验失败（实际：${actual_sha}）"
    fi

    # 兼容直接提供二进制或 .tar.gz 压缩包
    if [ "$(file_magic_hex "${dl_file}" 2)" = "1f8b" ]; then
        local extract_dir="${TMP_DIR}/extract"
        rm -rf "${extract_dir}" && mkdir -p "${extract_dir}"
        tar -xzf "${dl_file}" -C "${extract_dir}" || { warn "解压 Caddy 压缩包失败"; return 1; }
        bin_file="$(find "${extract_dir}" -type f -name caddy | awk 'NR==1{print; exit}')"
        [ -n "${bin_file}" ] || { warn "压缩包内未找到 caddy 可执行文件"; return 1; }
    else
        bin_file="${dl_file}"
    fi

    is_elf "${bin_file}" || { warn "下载文件不是合法的 ELF 可执行文件，可能被网关或防火墙拦截"; return 1; }

    install -d -m 0755 "$(dirname "${LOCAL_BIN}")" || return 1
    if [ ! -f "${LOCAL_BIN}" ] || ! cmp -s "${bin_file}" "${LOCAL_BIN}"; then
        install -m 0755 "${bin_file}" "${LOCAL_BIN}.new.$$" || return 1
        mv -f "${LOCAL_BIN}.new.$$" "${LOCAL_BIN}" || { rm -f "${LOCAL_BIN}.new.$$"; return 1; }
        BINARY_UPDATED=1
    fi
    if [ -x "${LOCAL_BIN}" ] && "${LOCAL_BIN}" version >/dev/null 2>&1; then
        CADDY_BIN="${LOCAL_BIN}"; hash -r || true; ok "Caddy 安装就绪（$("${CADDY_BIN}" version)）"; return 0
    fi
    warn "下载的 caddy 二进制无法运行"
    return 1
}

install_caddy() {
    if [ "${OPT_FORCE}" = "0" ] && [ -z "${CADDY_DOWNLOAD_URL}" ] && CADDY_BIN="$(find_working_caddy)"; then
        ok "检测到可用 Caddy（$("${CADDY_BIN}" version)），跳过安装"; return 0
    fi
    if [ -n "${CADDY_DOWNLOAD_URL}" ]; then
        install_binary && return 0
        die "${EXIT_INSTALL}" "从 CADDY_DOWNLOAD_URL 安装 Caddy 失败，请检查下载地址与网络连通性"
    fi
    if [ "${PKG_MGR}" != "none" ] && install_pkg_system; then return 0; fi
    if install_binary; then return 0; fi
    die "${EXIT_INSTALL}" "Caddy 安装失败：系统仓库与官方下载均不可达。可在有网机器下载二进制放到 ${LOCAL_BIN}，或通过 CADDY_DOWNLOAD_URL 指定国内镜像地址后重试"
}

###############################################################################
# 6. 配置生成、服务单元、防火墙与 SELinux
###############################################################################

render_main_caddyfile() {
    cat > "$1" <<EOF
# 由 ${MARK} 管理：各站点配置独立存放在 ${CONF_DIR}/*.caddy
# 新增或修改站点请运行：sudo ./https.sh --domain <域名> --upstream <地址>

import ${2:-${CONF_DIR}/*.caddy}
EOF
}

render_site_caddyfile() {
    {
        printf '# 由 %s 生成：重新执行同域名命令会更新本文件\n# 站点: %s\n# 上游: %s\n\n' "${MARK}" "${DOMAINS_TEXT}" "${OPT_UPSTREAM}"
        printf '%s {\n\tencode zstd gzip\n\n\treverse_proxy %s {\n\t\theader_up X-Real-IP {remote_host}\n' "${DOMAINS_TEXT}" "${OPT_UPSTREAM}"
        if [ "${UPSTREAM_INSECURE}" = "1" ]; then
            printf '\t\ttransport http {\n\t\t\ttls_insecure_skip_verify\n\t\t}\n'
        fi
        printf '\t}\n'
        if [ "${OPT_STAGING}" = "1" ]; then printf '\n\ttls {\n\t\tca %s\n\t}\n' "${STAGING_CA}"; fi
        printf '}\n'
    } > "$1"
}

is_managed_file() { [ -f "$1" ] && grep -Fq "${MARK}" "$1"; }
is_default_pkg_caddyfile() {
    [ -f "$1" ] && { grep -Fq "The Caddyfile is an easy way to configure" "$1" || ! grep -qE '^[[:space:]]*[^#[:space:]]' "$1"; }
}
unit_is_managed() { [ -f "${UNIT_FILE}" ] && awk 'NR==1{print; exit}' "${UNIT_FILE}" | grep -Fq "${MARK}"; }

backup_file() {
    local src="$1" base dst
    [ -f "${src}" ] || return 0
    base="$(basename "${src}")"
    if ! is_managed_file "${src}" && [ ! -f "${BACKUP_DIR}/${base}.orig" ]; then
        dst="${BACKUP_DIR}/${base}.orig"
    else
        dst="${BACKUP_DIR}/${base}.bak"
    fi
    cp -p "${src}" "${dst}"
    log "已备份原配置至 ${dst}"
}

# 解析 .caddy 文件顶层站点块声明的全部域名（忽略注释、全局块与 snippet）
extract_site_domains() {
    local raw_heads token
    raw_heads="$(awk '{
        line = $0; sub(/#.*/, "", line)
        if (depth == 0 && line ~ /\{/) {
            head = line; sub(/\{.*/, "", head); gsub(/^[[:space:]]+|[[:space:]]+$/, "", head)
            if (head != "" && head !~ /^\(/) print head
        }
        depth += gsub(/\{/, "{", line) - gsub(/\}/, "}", line)
        if (depth < 0) depth = 0
    }' "$1" 2>/dev/null || true)"
    while IFS= read -r token; do
        if [ -n "${token}" ]; then normalize_domain "${token}"; printf '\n'; fi
    done < <(printf '%s\n' "${raw_heads}" | tr '[:space:],' '\n')
}

check_site_conflicts() {
    local file existing=() d nd
    [ -d "${CONF_DIR}" ] || return 0
    shopt -s nullglob
    for file in "${CONF_DIR}"/*.caddy; do
        [ "${file}" = "${SITE_FILE}" ] && continue
        existing=()
        while IFS= read -r d; do if [ -n "${d}" ]; then existing+=("${d}"); fi; done < <(extract_site_domains "${file}")
        for d in "${existing[@]+"${existing[@]}"}"; do
            for nd in "${DOMAINS[@]}"; do
                if [ "${d}" = "${nd}" ]; then
                    die "${EXIT_CONFIG}" "域名 ${d} 已在 ${file}（包含：${existing[*]}）中配置；请直接更新原站点，或先执行 sudo ./https.sh --remove ${existing[0]} 移除原站点后再添加"
                fi
            done
        done
    done
    shopt -u nullglob
}

# 在临时目录拼装完整 conf.d 并通过 caddy validate 校验，避免破坏线上配置
validate_staged_conf() {
    local caddy_bin="$1" new_src="${2:-}" new_name="${3:-}" skip_file="${4:-}"
    local stage_dir="${TMP_DIR}/stage" stage_conf="${TMP_DIR}/stage/conf.d" file
    rm -rf "${stage_dir}" && mkdir -p "${stage_conf}"
    if [ -d "${CONF_DIR}" ]; then
        shopt -s nullglob
        for file in "${CONF_DIR}"/*.caddy; do
            if [ "${file}" != "${skip_file}" ]; then cp -p "${file}" "${stage_conf}/"; fi
        done
        shopt -u nullglob
    fi
    if [ -n "${new_src}" ]; then cp -p "${new_src}" "${stage_conf}/${new_name}"; fi
    render_main_caddyfile "${stage_dir}/Caddyfile" "${stage_conf}/*.caddy"
    "${caddy_bin}" validate --config "${stage_dir}/Caddyfile" --adapter caddyfile
}

apply_caddyfile() {
    local rendered_site="${TMP_DIR}/site.caddy" rendered_main="${TMP_DIR}/Caddyfile.real"
    local site_changed=0 main_changed=0

    if [ -f "${CADDYFILE}" ] && ! is_managed_file "${CADDYFILE}" && ! is_default_pkg_caddyfile "${CADDYFILE}"; then
        if [ "${OPT_FORCE}" != "1" ]; then
            die "${EXIT_CONFIG}" "检测到非本脚本管理的 ${CADDYFILE}，直接覆盖会导致原有站点下线；如确认替换请附加 --force（原文件会备份为 .orig）"
        fi
        warn "已指定 --force，将备份并接管原有 ${CADDYFILE}"
    fi

    check_site_conflicts
    render_site_caddyfile "${rendered_site}"
    render_main_caddyfile "${rendered_main}" "${CONF_DIR}/*.caddy"

    if [ ! -f "${SITE_FILE}" ] || ! cmp -s "${rendered_site}" "${SITE_FILE}"; then site_changed=1; fi
    if [ ! -f "${CADDYFILE}" ] || ! cmp -s "${rendered_main}" "${CADDYFILE}"; then main_changed=1; fi
    if [ "${site_changed}" = "0" ] && [ "${main_changed}" = "0" ]; then
        log "站点配置与主配置均无变化，跳过写入"; return 0
    fi

    validate_staged_conf "${CADDY_BIN}" "${rendered_site}" "$(basename "${SITE_FILE}")" \
        || die "${EXIT_CONFIG}" "Caddyfile 语法校验失败，原配置未作修改"

    install -d -m 0755 /etc/caddy "${CONF_DIR}"
    install -d -m 0700 "${BACKUP_DIR}"
    if [ "${site_changed}" = "1" ]; then
        backup_file "${SITE_FILE}"; install -m 0644 "${rendered_site}" "${SITE_FILE}"; ok "已写入站点配置 ${SITE_FILE}"
    fi
    if [ "${main_changed}" = "1" ]; then
        backup_file "${CADDYFILE}"; install -m 0644 "${rendered_main}" "${CADDYFILE}"; ok "已更新主配置 ${CADDYFILE}"
    fi
    CONFIG_CHANGED=1
}

setup_service_and_user() {
    local shell_path="/bin/false" c rendered="${TMP_DIR}/caddy.service" sd_ver
    for c in /usr/sbin/nologin /sbin/nologin /bin/false; do
        if [ -x "${c}" ]; then shell_path="${c}"; break; fi
    done
    if ! getent group caddy >/dev/null 2>&1; then
        groupadd --system caddy 2>/dev/null || groupadd -r caddy || die "${EXIT_SERVICE}" "创建 caddy 系统组失败"
    fi
    if ! id caddy >/dev/null 2>&1; then
        useradd --system --gid caddy --home-dir "${CADDY_HOME}" --create-home \
            --shell "${shell_path}" --comment "Caddy web server" caddy 2>/dev/null \
            || useradd -r -g caddy -d "${CADDY_HOME}" -m -s "${shell_path}" -c "Caddy web server" caddy \
            || die "${EXIT_SERVICE}" "创建 caddy 系统用户失败"
    fi
    install -d -o caddy -g caddy -m 0750 "${CADDY_HOME}"

    if [ "${CADDY_BIN}" = "${PKG_BIN}" ] && { [ -f /usr/lib/systemd/system/caddy.service ] || [ -f /lib/systemd/system/caddy.service ]; }; then
        if unit_is_managed; then rm -f "${UNIT_FILE}"; UNIT_CHANGED=1; log "已移除自建服务单元，改用软件包自带 caddy.service"; fi
        return 0
    fi

    cat > "${rendered}" <<EOF
# Managed by ${MARK}：手工修改会在重新执行脚本时被覆盖
[Unit]
Description=Caddy web server
Documentation=https://caddyserver.com/docs/
After=network.target network-online.target
Wants=network-online.target

[Service]
Type=notify
User=caddy
Group=caddy
Environment=HOME=${CADDY_HOME}
WorkingDirectory=${CADDY_HOME}
ExecStartPre=${CADDY_BIN} validate --config ${CADDYFILE} --adapter caddyfile
ExecStart=${CADDY_BIN} run --environ --config ${CADDYFILE}
ExecReload=${CADDY_BIN} reload --config ${CADDYFILE} --adapter caddyfile
Restart=on-failure
RestartSec=5s
TimeoutStopSec=5s
LimitNOFILE=1048576
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=full
AmbientCapabilities=CAP_NET_ADMIN CAP_NET_BIND_SERVICE
CapabilityBoundingSet=CAP_NET_ADMIN CAP_NET_BIND_SERVICE

[Install]
WantedBy=multi-user.target
EOF

    # 兼容老旧 systemd (< 229，如 CentOS 7) 不识别 AmbientCapabilities 的场景
    sd_ver="$(systemctl --version 2>/dev/null | awk 'NR==1{print $2; exit}' || true)"
    if [[ "${sd_ver}" =~ ^[0-9]+$ ]] && [ "${sd_ver}" -lt 229 ] && command -v setcap >/dev/null 2>&1; then
        setcap cap_net_bind_service=+ep "${CADDY_BIN}" 2>/dev/null \
            || warn "systemd ${sd_ver} 不支持 AmbientCapabilities 且 setcap 失败，可能无法绑定 80/443"
    fi
    if [ ! -f "${UNIT_FILE}" ] || ! cmp -s "${rendered}" "${UNIT_FILE}"; then
        install -m 0644 "${rendered}" "${UNIT_FILE}"; UNIT_CHANGED=1; log "已写入服务单元 ${UNIT_FILE}"
    fi
}

open_firewall() {
    if [ "${OPT_NO_FIREWALL}" = "1" ]; then log "已指定 --no-firewall，跳过防火墙配置"; return 0; fi
    if command -v firewall-cmd >/dev/null 2>&1 && systemctl is-active --quiet firewalld 2>/dev/null; then
        if firewall-cmd --permanent --add-service=http >/dev/null 2>&1 \
            && firewall-cmd --permanent --add-service=https >/dev/null 2>&1 \
            && firewall-cmd --permanent --add-port=443/udp >/dev/null 2>&1 \
            && firewall-cmd --reload >/dev/null 2>&1; then
            ok "firewalld 已放行 TCP 80/443 与 UDP 443 (HTTP/3)"
        else
            warn "firewalld 放行 80/443 失败，请手动检查防火墙规则"
        fi
        return 0
    fi
    if command -v ufw >/dev/null 2>&1 && LC_ALL=C ufw status 2>/dev/null | grep -Fq 'Status: active'; then
        if ufw allow 80/tcp >/dev/null 2>&1 && ufw allow 443/tcp >/dev/null 2>&1 && ufw allow 443/udp >/dev/null 2>&1; then
            ok "ufw 已放行 TCP 80/443 与 UDP 443 (HTTP/3)"
        else
            warn "ufw 放行 80/443 失败，请手动检查防火墙规则"
        fi
        return 0
    fi
    log "未检测到启用中的 firewalld / ufw（若有 iptables/nftables、宝塔/1Panel 防火墙或云安全组，请确保放行 80/443）"
}

configure_selinux() {
    local mode
    command -v getenforce >/dev/null 2>&1 || return 0
    mode="$(LC_ALL=C getenforce 2>/dev/null || true)"
    if [ -z "${mode}" ] || [ "${mode}" = "Disabled" ]; then return 0; fi
    if command -v restorecon >/dev/null 2>&1; then restorecon -R /etc/caddy "${CADDY_HOME}" >/dev/null 2>&1 || true; fi
    if [ "${mode}" = "Enforcing" ] && command -v getsebool >/dev/null 2>&1 && command -v setsebool >/dev/null 2>&1; then
        if LC_ALL=C getsebool httpd_can_network_connect 2>/dev/null | grep -q 'off$'; then
            log "SELinux 处于 Enforcing，正在开启 httpd_can_network_connect 以允许反代连接上游"
            setsebool -P httpd_can_network_connect 1 >/dev/null 2>&1 \
                || warn "开启 httpd_can_network_connect 失败，若出现 502 请手动执行：setsebool -P httpd_can_network_connect 1"
        fi
    fi
}

start_or_reload_service() {
    systemctl daemon-reload
    systemctl enable caddy >/dev/null 2>&1 || warn "systemctl enable caddy 失败，系统重启后可能不会自动拉起"

    if ! systemctl is-active --quiet caddy; then
        systemctl restart caddy || die "${EXIT_SERVICE}" "Caddy 启动失败，请排查：journalctl -u caddy -n 50"
        ok "Caddy 服务已启动"
    elif [ "${UNIT_CHANGED}" = "1" ] || [ "${BINARY_UPDATED}" = "1" ] || [ "${OPT_FORCE}" = "1" ]; then
        systemctl restart caddy || die "${EXIT_SERVICE}" "Caddy 重启失败，请排查：journalctl -u caddy -n 50"
        ok "Caddy 服务已重启"
    elif [ "${CONFIG_CHANGED}" = "1" ]; then
        systemctl reload caddy || die "${EXIT_SERVICE}" "Caddy reload 失败，请排查：journalctl -u caddy -n 50"
        ok "Caddy 配置已热加载 (reload)"
    else
        ok "配置与服务单元均未变化，Caddy 保持运行"
    fi
    if [ -x "${PKG_BIN}" ] && [ -x "${LOCAL_BIN}" ]; then
        warn "系统同时存在 ${PKG_BIN} 与 ${LOCAL_BIN}，当前服务使用 ${CADDY_BIN}"
    fi
}

###############################################################################
# 7. 验证、站点管理与彻底卸载
###############################################################################

verify_sites() {
    local domain code redirect deadline timeout_sec all_ok=1 args info t_cmd=()
    if ! systemctl is-active --quiet caddy; then
        journalctl -u caddy -n 30 --no-pager 2>/dev/null || true
        die "${EXIT_SERVICE}" "caddy 服务未处于运行状态"
    fi
    if ! command -v curl >/dev/null 2>&1; then warn "未找到 curl，跳过本地 HTTPS 握手与跳转验证"; return 0; fi
    if command -v timeout >/dev/null 2>&1; then t_cmd=(timeout 5); fi

    timeout_sec="${WAIT_TIMEOUT}"
    if [ "${DNS_ALL_READY}" = "0" ] && [ "${timeout_sec}" -gt 15 ]; then
        timeout_sec=15
        log "部分域名解析尚未指向本机，证书探测等待缩短为 ${timeout_sec} 秒"
    else
        log "等待证书就绪并验证 HTTPS 访问（总计最多等待 ${timeout_sec} 秒）"
    fi
    deadline=$((SECONDS + timeout_sec))

    for domain in "${DOMAINS[@]}"; do
        args=(-sS -m 5 -o /dev/null -w '%{http_code}' --resolve "${domain}:443:127.0.0.1")
        if [ "${OPT_STAGING}" = "1" ]; then args+=(-k); fi
        code=""
        while :; do
            code="$(curl "${args[@]}" "https://${domain}/" 2>/dev/null || true)"
            if [ -n "${code}" ] && [ "${code}" != "000" ]; then break; fi
            code=""
            if [ "${SECONDS}" -ge "${deadline}" ]; then break; fi
            sleep 3
        done

        if [ -n "${code}" ]; then
            ok "https://${domain}/ → HTTP ${code}"
            if command -v openssl >/dev/null 2>&1; then
                info="$(echo | "${t_cmd[@]+"${t_cmd[@]}"}" openssl s_client -connect 127.0.0.1:443 -servername "${domain}" 2>/dev/null \
                    | openssl x509 -noout -issuer -dates 2>/dev/null || true)"
                if [ -n "${info}" ]; then printf '%s\n' "${info}" | sed 's/^/    /'; fi
            fi
        else
            all_ok=0
            warn "https://${domain}/ 证书尚未就绪，最近相关日志（可用 journalctl -u caddy -f 持续观察）："
            journalctl -u caddy -n 200 --no-pager 2>/dev/null \
                | grep -E '"level":"error"|[[:space:]]ERROR[[:space:]]|acme|obtain' | tail -n 6 | sed 's/^/    /' || true
        fi

        redirect="$(curl -sS -m 5 -o /dev/null -w '%{http_code}' --resolve "${domain}:80:127.0.0.1" "http://${domain}/" 2>/dev/null || true)"
        case "${redirect}" in
            301|308) ok "http://${domain}/ → HTTP ${redirect}（自动跳转 HTTPS）" ;;
            *)       warn "http://${domain}/ 未返回 301/308 跳转（实际：${redirect:-无响应}）" ;;
        esac
    done
    [ "${all_ok}" -eq 1 ]
}

print_summary() {
    local domain data_dir="${CADDY_HOME}/.local/share/caddy"
    if systemctl cat caddy 2>/dev/null | grep -Fq 'XDG_DATA_HOME=/var/lib'; then
        data_dir="${CADDY_HOME}"
    elif [ ! -d "${data_dir}" ] && { [ -d "${CADDY_HOME}/certificates" ] || [ -d "${CADDY_HOME}/pki" ]; }; then
        data_dir="${CADDY_HOME}"
    fi
    echo
    log "部署摘要"
    for domain in "${DOMAINS[@]}"; do echo "    访问地址：https://${domain}"; done
    echo "    站点配置：${SITE_FILE}（主配置 ${CADDYFILE}）"
    echo "    运行程序：${CADDY_BIN}（$("${CADDY_BIN}" version | awk '{print $1}')）| 数据目录：${data_dir}"
    echo "    常用命令：sudo ./https.sh --list | --remove <域名> | journalctl -u caddy -f"
    if [ "${OPT_STAGING}" = "1" ]; then
        echo "    注意：当前使用测试 CA，浏览器不信任；确认正常后去掉 --staging 重跑即可切换正式证书"
    fi
}

do_list_sites() {
    local file sites upstream mode count=0
    if [ ! -d "${CONF_DIR}" ]; then log "当前尚未配置任何站点（${CONF_DIR} 不存在）"; return 0; fi
    [ -r "${CONF_DIR}" ] || die "${EXIT_ENV}" "无权读取 ${CONF_DIR}，请使用 sudo ./https.sh --list"

    shopt -s nullglob
    for file in "${CONF_DIR}"/*.caddy; do
        count=$((count + 1))
        sites="$(extract_site_domains "${file}" | awk '{printf "%s%s", (NR>1?", ":""), $0}')"
        upstream="$(awk '/^[[:space:]]*reverse_proxy[[:space:]]+/{print $2; exit}' "${file}" || true)"
        if [ -z "${upstream}" ]; then upstream="$(awk '/^# 上游:/{sub(/^# 上游:[[:space:]]*/,""); print; exit}' "${file}" || true)"; fi
        if grep -Fq "${STAGING_CA}" "${file}"; then mode="测试CA"; else mode="正式HTTPS"; fi
        printf '  %d. %s  →  %s  [%s]  (%s)\n' "${count}" "${sites:-未知}" "${upstream:-未知}" "${mode}" "$(basename "${file}")"
    done
    shopt -u nullglob
    if [ "${count}" -eq 0 ]; then log "当前尚未配置任何站点"; else log "共 ${count} 个站点（配置目录：${CONF_DIR}）"; fi
}

do_remove_site() {
    local file target="" d site_domains=()
    [ -d "${CONF_DIR}" ] || die "${EXIT_USAGE}" "未找到站点配置目录（${CONF_DIR}）"

    if [ -f "${CONF_DIR}/${OPT_REMOVE}.caddy" ]; then
        target="${CONF_DIR}/${OPT_REMOVE}.caddy"
    else
        shopt -s nullglob
        for file in "${CONF_DIR}"/*.caddy; do
            while IFS= read -r d; do
                if [ "${d}" = "${OPT_REMOVE}" ]; then target="${file}"; break 2; fi
            done < <(extract_site_domains "${file}")
        done
        shopt -u nullglob
    fi
    [ -n "${target}" ] || die "${EXIT_USAGE}" "未找到域名 ${OPT_REMOVE} 对应的站点配置（可用 sudo ./https.sh --list 查看）"

    while IFS= read -r d; do if [ -n "${d}" ]; then site_domains+=("${d}"); fi; done < <(extract_site_domains "${target}")
    if [ "${#site_domains[@]}" -gt 1 ]; then
        warn "文件 ${target} 同时包含多个域名：${site_domains[*]}，删除将一并停用这些域名"
        confirm "确认删除整个站点文件 ${target}？"
    fi

    if CADDY_BIN="$(find_working_caddy)"; then
        validate_staged_conf "${CADDY_BIN}" "" "" "${target}" || die "${EXIT_CONFIG}" "移除后的配置校验失败，未做修改"
    fi

    install -d -m 0700 "${BACKUP_DIR}"
    backup_file "${target}"
    rm -f "${target}"
    ok "已删除站点配置 ${target}"

    if systemctl is-active --quiet caddy 2>/dev/null; then
        systemctl reload caddy || die "${EXIT_SERVICE}" "Caddy reload 失败，请排查：journalctl -u caddy -n 50"
        ok "Caddy 配置已热加载"
    fi
}

do_uninstall() {
    if [ -f "${CADDYFILE}" ] && ! is_managed_file "${CADDYFILE}"; then
        warn "检测到非本脚本管理的 ${CADDYFILE}，卸载会清空整个 /etc/caddy 目录！"
    fi
    confirm "确认彻底卸载 Caddy 并永久删除 /etc/caddy 配置与 ${CADDY_HOME} 证书？"

    log "停止并禁用 caddy 相关服务"
    systemctl disable --now caddy caddy-api caddy.socket >/dev/null 2>&1 || true

    if command -v dpkg >/dev/null 2>&1 && dpkg -s caddy >/dev/null 2>&1; then
        log "卸载 apt 安装的 caddy 软件包"
        DEBIAN_FRONTEND=noninteractive pkg_run apt-get purge -y -qq caddy || warn "apt-get purge caddy 失败"
    elif command -v rpm >/dev/null 2>&1 && rpm -q caddy >/dev/null 2>&1; then
        log "卸载 rpm 安装的 caddy 软件包"
        if [ "${PKG_MGR}" = "dnf" ] || [ "${PKG_MGR}" = "yum" ]; then
            pkg_run "${PKG_MGR}" remove -y caddy || warn "${PKG_MGR} remove caddy 失败"
        else
            rpm -e caddy || warn "rpm -e caddy 失败"
        fi
    fi

    if [ -e "${LOCAL_BIN}" ]; then rm -f "${LOCAL_BIN}"; fi
    if unit_is_managed; then rm -f "${UNIT_FILE}"; fi
    rm -rf /etc/systemd/system/caddy.service.d /etc/systemd/system/caddy-api.service.d /etc/caddy "${CADDY_HOME}"
    systemctl daemon-reload
    systemctl reset-failed caddy caddy-api caddy.socket >/dev/null 2>&1 || true

    # 兼容清理旧版脚本可能写入的第三方软件源
    if is_managed_file "/etc/yum.repos.d/caddy-stable.repo"; then rm -f "/etc/yum.repos.d/caddy-stable.repo"; fi
    if is_managed_file "/etc/apt/sources.list.d/caddy-stable.list"; then
        rm -f "/etc/apt/sources.list.d/caddy-stable.list" "/usr/share/keyrings/caddy-stable-archive-keyring.gpg"
    fi

    if id caddy >/dev/null 2>&1; then userdel caddy >/dev/null 2>&1 || warn "删除 caddy 用户失败，请手动执行：userdel caddy"; fi
    if getent group caddy >/dev/null 2>&1; then groupdel caddy >/dev/null 2>&1 || true; fi
    hash -r || true

    if command -v caddy >/dev/null 2>&1; then warn "PATH 中仍存在其他位置的 caddy：$(command -v caddy)"; fi
    ok "卸载完成（防火墙已放行的 80/443 规则与云安全组未作改动，避免影响其他服务）"
}

###############################################################################
# 8. 主入口
###############################################################################

main() {
    parse_args "$@"
    validate_args
    if [ "${OPT_LIST}" = "1" ]; then do_list_sites; return 0; fi

    TMP_DIR="$(mktemp -d)"
    trap cleanup EXIT

    if [ -n "${OPT_REMOVE}" ]; then check_environment; do_remove_site; return 0; fi
    if [ "${OPT_UNINSTALL}" = "1" ]; then check_environment; do_uninstall; return 0; fi

    check_environment
    log "系统：${OS_NAME} | 架构：$(uname -m) | 包管理器：${PKG_MGR}"
    check_ports
    check_upstream
    check_dns

    install_caddy
    apply_caddyfile
    setup_service_and_user
    open_firewall
    configure_selinux
    start_or_reload_service

    if verify_sites; then
        print_summary
    else
        print_summary
        die "${EXIT_SERVICE}" "部分域名证书尚未签发完成，Caddy 已在后台继续自动重试；请检查域名解析、ICP 备案与 80/443 安全组策略"
    fi
}

# 支持被 source 加载以便单独对内部函数做单元测试
if [ "${BASH_SOURCE[0]}" = "$0" ]; then
    main "$@"
fi
