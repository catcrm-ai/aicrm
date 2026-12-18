#!/usr/bin/env bash
# 在 Linux 宿主机安装 Caddy，将 80/443 反代到指定上游，自动申请并续签 HTTPS 证书。
# 用法：sudo ./https.sh --domain example.com --upstream 127.0.0.1:8080
#
# 安装策略（兼顾国内镜像速度与跨发行版一致性）：
#   1. 已存在可用 caddy 时直接复用
#   2. 优先尝试系统仓库（国内已配镜像时秒装）→ 降级官方静态二进制
#
# 退出码：0 成功 | 1 参数错误 | 2 环境不支持 | 3 安装失败 | 4 配置校验失败 | 5 启动或证书未就绪 | 6 端口冲突

# 兼容 `sh https.sh` 启动：先用纯 POSIX 语法自举切换到 bash
case "${BASH_VERSION:+bash}:${SHELLOPTS:-}" in
    bash:*posix*|:*)
        command -v bash >/dev/null 2>&1 || { echo "[ERROR] 未检测到 bash 环境，请先安装 bash 后重试" >&2; exit 2; }
        [ -f "$0" ] || { echo "[ERROR] 不支持使用 sh 通过管道执行，请改用 bash 执行" >&2; exit 2; }
        unset POSIXLY_CORRECT
        exec bash "$0" "$@"
        ;;
esac

set -euo pipefail

###############################################################################
# 1. 常量与状态
###############################################################################

readonly MARK="https.sh"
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

RAW_DOMAINS=() DOMAINS=()
DOMAINS_TEXT="" OPT_UPSTREAM="" OPT_REMOVE="" SITE_FILE="" TMP_DIR="" CADDY_BIN=""
OPT_STAGING=0 OPT_NO_FIREWALL=0 OPT_LIST=0 OPT_UNINSTALL=0
UPSTREAM_INSECURE=0 DNS_ALL_READY=1 CONFIG_CHANGED=0 UNIT_CHANGED=0 BINARY_UPDATED=0
OS_NAME="未知发行版" PKG_MGR="none" STEP_NL=""

###############################################################################
# 2. 基础工具函数
###############################################################################

if [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then
    readonly C_BOLD=$'\033[1m' C_INFO=$'\033[1;34m' C_OK=$'\033[1;32m' C_WARN=$'\033[1;33m' C_ERR=$'\033[1;31m' C_RESET=$'\033[0m'
else
    readonly C_BOLD="" C_INFO="" C_OK="" C_WARN="" C_ERR="" C_RESET=""
fi

step() { printf '%s%s==> [%s] %s%s\n' "${STEP_NL}" "${C_BOLD}" "$1" "$2" "${C_RESET}"; STEP_NL=$'\n'; }
log()  { printf '%s[INFO]%s  %s\n' "${C_INFO}" "${C_RESET}" "$*"; }
ok()   { printf '%s[OK]%s    %s\n' "${C_OK}" "${C_RESET}" "$*"; }
warn() { printf '%s[WARN]%s  %s\n' "${C_WARN}" "${C_RESET}" "$*" >&2; }
die()  { local code="$1"; shift; printf '%s[ERROR]%s %s\n' "${C_ERR}" "${C_RESET}" "$*" >&2; exit "${code}"; }

cleanup() { if [ -n "${TMP_DIR}" ] && [ -d "${TMP_DIR}" ]; then rm -rf "${TMP_DIR}"; fi; }
to_lower() { printf '%s' "$1" | tr '[:upper:]' '[:lower:]'; }
is_elf() { [ "$(head -c 4 "$1" 2>/dev/null | od -An -tx1 | tr -d ' \n')" = "7f454c46" ]; }
caddy_ver() { "$1" version 2>/dev/null | awk 'NR==1{print $1}' || true; }

confirm() {
    local prompt="$1" reply=""
    [ -t 0 ] || die "${EXIT_USAGE}" "当前为非交互式终端，无法完成操作确认，请在交互式终端中执行"
    printf '%s[WARN]%s  %s [y/N]: ' "${C_WARN}" "${C_RESET}" "${prompt}" >&2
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
    log "未检测到 curl，正在通过包管理器自动安装..."
    case "${PKG_MGR}" in
        apt)
            DEBIAN_FRONTEND=noninteractive pkg_run apt-get update -qq \
                -o Acquire::http::Timeout=15 -o Acquire::https::Timeout=15 -o Acquire::Retries=1 || true
            DEBIAN_FRONTEND=noninteractive pkg_run apt-get install -y -qq \
                -o Acquire::http::Timeout=15 -o Acquire::https::Timeout=15 -o Acquire::Retries=1 curl || true
            ;;
        dnf|yum) pkg_run "${PKG_MGR}" install -y --setopt=timeout=15 --setopt=retries=1 curl || true ;;
    esac
    command -v curl >/dev/null 2>&1 || die "${EXIT_INSTALL}" "未检测到 curl 且自动安装失败，请手动安装 curl 后重试"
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
用法:
  sudo ./https.sh --domain <域名>[,<域名>...] --upstream <host:port> [选项]
  sudo ./https.sh --list | --remove <域名> | --uninstall

说明:
  自动安装并配置 Caddy 反向代理，默认启用 HTTPS 证书自动签发、续期与 HTTP 跳转。
  支持单机多站点并存（/etc/caddy/conf.d/<主域名>.caddy），重复指定相同主域名将更新对应站点。

站点参数:
  --domain <域名列表>    站点域名（支持多个域名，以英文逗号分隔，也可重复传入该参数）
  --upstream <地址>      反向代理上游地址 host:port（支持 IPv4 / [IPv6] / 主机名，可选 http:// 或 https:// 前缀）

管理与可选项:
  --list                 列出当前已配置的全部 HTTPS 站点
  --remove <域名>        移除指定域名对应的站点配置（不影响其他站点）
  --staging              使用 Let's Encrypt 测试证书（仅用于联调测试，浏览器默认不信任）
  --no-firewall          跳过 firewalld / ufw 防火墙端口自动放行
  --uninstall            停止服务并彻底卸载 Caddy、站点配置、证书数据及系统用户
  -h, --help             显示本帮助信息

环境变量:
  WAIT_TIMEOUT           证书签发就绪等待超时时间，单位：秒（默认: 90）
EOF
}

require_opt_val() { [ "$#" -ge 2 ] && [ -n "$2" ] || die "${EXIT_USAGE}" "参数 $1 缺少取值（请执行 'sudo ./https.sh --help' 查看用法说明）"; }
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
            --list)        OPT_LIST=1; shift ;;
            --uninstall)   OPT_UNINSTALL=1; shift ;;
            -h|--help)     usage; exit 0 ;;
            *)             die "${EXIT_USAGE}" "未知参数: $1（请执行 'sudo ./https.sh --help' 查看用法说明）" ;;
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
            if [ "${norm}" != "$(to_lower "${part}")" ]; then log "已规范化域名格式: ${part} -> ${norm}"; fi
            if ! valid_site_name "${norm}"; then invalid="${part}"; break 2; fi
            case "${seen}" in *" ${norm} "*) continue ;; esac
            seen="${seen}${norm} "
            DOMAINS+=("${norm}")
        done
    done
    set +f
    [ -z "${invalid}" ] || die "${EXIT_USAGE}" "无效的域名格式: ${invalid}（仅支持域名本身，请勿包含协议、端口或路径；国际化域名请先转换为 Punycode 编码）"
}

validate_upstream() {
    local rest="${OPT_UPSTREAM}" scheme="" host="" port_str="" port_num
    case "$(to_lower "${rest}")" in
        https://*) scheme="https"; rest="${rest:8}" ;;
        http://*)  scheme="http";  rest="${rest:7}" ;;
    esac
    while [[ "${rest}" == */ ]]; do rest="${rest%/}"; done
    [[ "${rest}" != */* ]] || die "${EXIT_USAGE}" "无效的上游地址: ${OPT_UPSTREAM}（请勿包含路径后缀，格式示例: 127.0.0.1:8080）"

    if [[ "${rest}" =~ ${UPSTREAM_V6_RE} ]]; then
        host="[${BASH_REMATCH[1]}]"; port_str="${BASH_REMATCH[2]}"
    elif [[ "${rest}" =~ ${UPSTREAM_HOST_RE} ]]; then
        host="${BASH_REMATCH[1]}"; port_str="${BASH_REMATCH[2]}"
    else
        die "${EXIT_USAGE}" "无效的上游地址: ${OPT_UPSTREAM}（正确格式为 host:port 或 [IPv6]:port，可选 http:// 或 https:// 前缀）"
    fi

    port_num=$((10#${port_str}))
    if [ "${port_num}" -lt 1 ] || [ "${port_num}" -gt 65535 ]; then
        die "${EXIT_USAGE}" "无效的上游端口: ${port_num}（有效范围: 1-65535）"
    fi
    OPT_UPSTREAM="${scheme:+${scheme}://}${host}:${port_num}"
    if [ "${scheme}" = "https" ] && { [ "$(to_lower "${host}")" = "localhost" ] || is_ipv4 "${host}" || [[ "${host}" == \[*\] ]]; }; then
        UPSTREAM_INSECURE=1
    fi
}

validate_args() {
    local mode_count=0
    [[ "${WAIT_TIMEOUT}" =~ ^[1-9][0-9]*$ ]] || die "${EXIT_USAGE}" "无效的环境变量 WAIT_TIMEOUT: ${WAIT_TIMEOUT}（必须为正整数，单位: 秒）"
    if [ "${OPT_UNINSTALL}" = "1" ]; then mode_count=$((mode_count + 1)); fi
    if [ "${OPT_LIST}" = "1" ]; then mode_count=$((mode_count + 1)); fi
    if [ -n "${OPT_REMOVE}" ]; then mode_count=$((mode_count + 1)); fi
    [ "${mode_count}" -le 1 ] || die "${EXIT_USAGE}" "参数冲突: --list、--remove、--uninstall 不能同时指定"

    if [ "${mode_count}" -eq 1 ]; then
        if [ "${#RAW_DOMAINS[@]}" -gt 0 ] || [ -n "${OPT_UPSTREAM}" ]; then
            die "${EXIT_USAGE}" "参数冲突: --list、--remove、--uninstall 不能与 --domain 或 --upstream 同时指定"
        fi
        if [ -n "${OPT_REMOVE}" ]; then
            OPT_REMOVE="$(normalize_domain "${OPT_REMOVE}")"
            valid_site_name "${OPT_REMOVE}" || die "${EXIT_USAGE}" "无效的域名格式: ${OPT_REMOVE}"
        fi
        return 0
    fi

    [ "${#RAW_DOMAINS[@]}" -gt 0 ] || die "${EXIT_USAGE}" "缺少必填参数: --domain（请执行 'sudo ./https.sh --help' 查看用法说明）"
    [ -n "${OPT_UPSTREAM}" ] || die "${EXIT_USAGE}" "缺少必填参数: --upstream（请执行 'sudo ./https.sh --help' 查看用法说明）"

    expand_domains
    [ "${#DOMAINS[@]}" -gt 0 ] || die "${EXIT_USAGE}" "未解析到有效域名，请检查 --domain 参数取值"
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
    [ "$(uname -s)" = "Linux" ] || die "${EXIT_ENV}" "不支持的操作系统: $(uname -s)（本脚本仅支持 Linux 系统）"
    [ "$(id -u)" -eq 0 ] || die "${EXIT_ENV}" "权限不足: 请使用 root 用户或通过 sudo 执行本脚本"
    if [ ! -d /run/systemd/system ] || ! command -v systemctl >/dev/null 2>&1; then
        if is_container; then die "${EXIT_ENV}" "当前处于无 systemd 的容器环境，请在宿主机 Linux 系统中执行本脚本"; fi
        die "${EXIT_ENV}" "未检测到运行中的 systemd 服务管理器（/run/systemd/system 不存在）"
    fi
    if is_container; then warn "检测到系统容器环境（如 LXC），请确认宿主机已将 TCP 80/443 端口转发至当前容器"; fi

    for f in /etc/os-release /usr/lib/os-release; do
        if [ -r "${f}" ]; then
            OS_NAME="$(awk -F= '/^PRETTY_NAME=/{sub(/^[^=]*=/,""); gsub(/["'\'']/,""); print; exit}' "${f}" || true)"
            break
        fi
    done
    [ -n "${OS_NAME}" ] || OS_NAME="未知 Linux 发行版"
    if command -v apt-get >/dev/null 2>&1; then PKG_MGR="apt"
    elif command -v dnf >/dev/null 2>&1; then PKG_MGR="dnf"
    elif command -v yum >/dev/null 2>&1; then PKG_MGR="yum"
    else PKG_MGR="none"; fi
}

check_ports() {
    local port lines procs proc caddy_bound=0 has_unknown=0 udp_procs
    if ! command -v ss >/dev/null 2>&1; then warn "未检测到 ss 命令，已跳过 80/443 端口占用检查"; return 0; fi

    for port in 80 443; do
        lines="$(ss -lntp 2>/dev/null | awk -v p=":${port}\$" '$4 ~ p || $3 ~ p' || true)"
        [ -n "${lines}" ] || continue
        procs="$(printf '%s\n' "${lines}" | grep -oE '"[^"]+"' | tr -d '"' | sort -u || true)"
        if [ -z "${procs}" ]; then
            has_unknown=1
            warn "端口 TCP ${port} 已被监听但无法识别进程名称，请确认未被 Nginx 或 Apache 占用"
            continue
        fi
        if [ "${procs}" = "caddy" ]; then caddy_bound=1; continue; fi
        proc="$(printf '%s\n' "${procs}" | awk '$0 != "caddy" { print; exit }')"
        case "${proc}" in
            systemd)
                if systemctl is-active --quiet caddy.socket 2>/dev/null; then caddy_bound=1
                else die "${EXIT_PORT}" "端口冲突: TCP ${port} 已被其他 systemd socket 占用，请执行 'ss -lntp' 排查并停用对应服务"; fi ;;
            docker-proxy|rootlesskit|containerd-shim*)
                die "${EXIT_PORT}" "端口冲突: TCP ${port} 已被容器进程（${proc}）占用，请执行 'docker ps' 检查并释放该端口" ;;
            *)
                die "${EXIT_PORT}" "端口冲突: TCP ${port} 已被进程 ${proc} 占用，请先停止对应服务（例如执行 'sudo systemctl disable --now ${proc}'）" ;;
        esac
    done

    if [ "${has_unknown}" = "0" ]; then
        if [ "${caddy_bound}" = "1" ]; then ok "端口检查通过: TCP 80/443 当前已由 Caddy 监听"
        else ok "端口检查通过: TCP 80/443 未被其他服务占用"; fi
    fi

    lines="$(ss -lnup 2>/dev/null | awk '$4 ~ /:443$/ || $3 ~ /:443$/' || true)"
    if [ -n "${lines}" ]; then
        procs="$(printf '%s\n' "${lines}" | grep -oE '"[^"]+"' | tr -d '"' | sort -u || true)"
        if [ -n "${procs}" ] && [ "${procs}" != "caddy" ]; then
            udp_procs="$(printf '%s' "${procs}" | tr '\n' '/' | sed 's|/$||')"
            warn "端口 UDP 443 已被进程 ${udp_procs} 占用，HTTP/3 (QUIC) 可能受限，标准 HTTPS 访问不受影响"
        fi
    fi
}

check_upstream() {
    local url="${OPT_UPSTREAM}" code args=(-g -sS -m 3 -o /dev/null -w '%{http_code}')
    case "${url}" in http://*|https://*) ;; *) url="http://${url}" ;; esac
    if ! command -v curl >/dev/null 2>&1; then warn "未检测到 curl 命令，已跳过上游服务连通性检查"; return 0; fi
    if [[ "${url}" == https://* ]]; then args+=(-k); fi
    code="$(curl "${args[@]}" "${url}" 2>/dev/null || true)"
    if [ -n "${code}" ] && [ "${code}" != "000" ]; then ok "上游服务响应正常: ${OPT_UPSTREAM} (HTTP ${code})"
    else warn "上游服务暂未响应: ${OPT_UPSTREAM}（将继续配置 HTTPS，请确保后端服务随后正常启动）"; fi
}

check_dns() {
    local public_v4="" local_v4="" has_v6=0 probe addr v4 v6 v6_ips domain ips matched
    if ! command -v getent >/dev/null 2>&1; then warn "未检测到 getent 命令，已跳过域名 DNS 解析检查"; return 0; fi

    if command -v curl >/dev/null 2>&1; then
        for probe in "${IP_PROBES[@]}"; do
            addr="$(curl -4 -fsSL --retry 0 --connect-timeout 3 -m 4 "${probe}" 2>/dev/null | tr -d '[:space:]' || true)"
            if is_ipv4 "${addr}"; then public_v4="${addr}"; break; fi
        done
    fi
    if [ -z "${public_v4}" ]; then warn "未能自动获取本机公网 IPv4 地址，请人工核对下列域名解析结果"; fi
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
            warn "域名 ${domain} 暂未解析到任何 IP 地址；若刚修改 DNS 记录，Caddy 启动后将在后台自动重试证书签发"
            continue
        fi
        if [ -n "${v6}" ] && [ "${has_v6}" = "0" ]; then
            warn "域名 ${domain} 存在 AAAA (IPv6) 记录，但本机未配置全局 IPv6 地址，可能导致证书签发失败，建议移除 AAAA 记录"
        fi
        if [ -z "${v4}" ]; then
            v6_ips="$(printf '%s' "${v6}" | tr '\n' ' ' | sed 's/[[:space:]]*$//')"
            log "域名解析结果: ${domain} -> ${v6_ips} (仅 IPv6)"
            continue
        fi

        ips="$(printf '%s' "${v4}" | tr '\n' ' ' | sed 's/[[:space:]]*$//')"
        matched=0
        while IFS= read -r addr; do
            if [ -n "${addr}" ] && printf '%s\n' "${local_v4}" | grep -Fqx "${addr}"; then matched=1; break; fi
        done <<< "${v4}"

        if ! printf '%s\n' "${v4}" | grep -qvE '^127\.'; then
            warn "域名 ${domain} 在本机解析为回环地址（${ips}），请检查 /etc/hosts 配置并确认公网 DNS 已指向本机"
        elif [ "${matched}" = "1" ] || { [ -n "${public_v4}" ] && printf '%s\n' "${v4}" | grep -Fqx "${public_v4}"; }; then
            ok "域名解析校验通过: ${domain} -> ${ips}"
        elif [ -n "${public_v4}" ]; then
            DNS_ALL_READY=0
            warn "域名 ${domain} 解析地址（${ips}）与本机公网 IP（${public_v4}）不一致，请确认未开启 CDN 代理且 DNS 记录已指向本机"
        else
            log "域名解析结果: ${domain} -> ${ips}（请确认与当前服务器公网 IP 一致）"
        fi
    done
}

###############################################################################
# 5. Caddy 安装（系统仓库优先 → 官方静态二进制兜底）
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
    log "正在通过系统 ${PKG_MGR} 软件源安装 Caddy..."
    case "${PKG_MGR}" in
        apt)
            DEBIAN_FRONTEND=noninteractive pkg_run apt-get update -qq \
                -o Acquire::http::Timeout=15 -o Acquire::https::Timeout=15 -o Acquire::Retries=1 \
                || warn "软件源索引更新存在部分告警，继续尝试安装 Caddy"
            apt-cache show caddy >/dev/null 2>&1 || { log "系统 apt 软件源未收录 Caddy，切换为官方二进制安装"; return 1; }
            DEBIAN_FRONTEND=noninteractive pkg_run apt-get install -y -qq \
                -o Acquire::http::Timeout=15 -o Acquire::https::Timeout=15 -o Acquire::Retries=1 \
                -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold caddy || return 1
            ;;
        dnf|yum) pkg_run "${PKG_MGR}" install -y --setopt=timeout=15 --setopt=retries=1 caddy || return 1 ;;
        *) return 1 ;;
    esac
    if [ -x "${PKG_BIN}" ] && "${PKG_BIN}" version >/dev/null 2>&1; then
        CADDY_BIN="${PKG_BIN}"; hash -r || true; ok "Caddy 安装完成: $(caddy_ver "${CADDY_BIN}") (${CADDY_BIN})"; return 0
    fi
    warn "系统软件源安装的 Caddy 无法正常运行，切换为官方二进制安装"
    return 1
}

install_binary() {
    local machine arch="" url dl_file="${TMP_DIR}/caddy-dl"
    ensure_curl
    machine="$(uname -m)"
    case "${machine}" in
        x86_64|amd64)   arch="amd64" ;;
        aarch64|arm64)  arch="arm64" ;;
        armv7l|armv7)   arch="armv7" ;;
        armv6l|armv6)   arch="armv6" ;;
        armv5l|armv5)   arch="armv5" ;;
        ppc64le|s390x|riscv64) arch="${machine}" ;;
        loongarch64|loong64|sw_64|mips64|mips64el)
            die "${EXIT_INSTALL}" "当前 CPU 架构（${machine}）暂无官方预编译程序且系统软件源未收录，请自行编译后放置于 ${LOCAL_BIN}" ;;
        *) die "${EXIT_INSTALL}" "不支持的 CPU 架构: ${machine}" ;;
    esac
    url="${DOWNLOAD_API}?os=linux&arch=${arch}"
    log "正在下载 Caddy 官方静态二进制程序（linux/${arch}）..."

    curl_download "${url}" "${dl_file}" 300 || return 1
    is_elf "${dl_file}" || { warn "下载的文件不是有效的 Linux 可执行程序，可能被网络网关拦截"; return 1; }

    install -d -m 0755 "$(dirname "${LOCAL_BIN}")" || return 1
    if [ ! -f "${LOCAL_BIN}" ] || ! cmp -s "${dl_file}" "${LOCAL_BIN}"; then
        install -m 0755 "${dl_file}" "${LOCAL_BIN}.new.$$" || return 1
        mv -f "${LOCAL_BIN}.new.$$" "${LOCAL_BIN}" || { rm -f "${LOCAL_BIN}.new.$$"; return 1; }
        BINARY_UPDATED=1
    fi
    if [ -x "${LOCAL_BIN}" ] && "${LOCAL_BIN}" version >/dev/null 2>&1; then
        CADDY_BIN="${LOCAL_BIN}"; hash -r || true; ok "Caddy 安装完成: $(caddy_ver "${CADDY_BIN}") (${CADDY_BIN})"; return 0
    fi
    warn "下载的 Caddy 程序无法正常运行"
    return 1
}

install_caddy() {
    if CADDY_BIN="$(find_working_caddy)"; then
        ok "检测到已安装 Caddy $(caddy_ver "${CADDY_BIN}") (${CADDY_BIN})，跳过安装"; return 0
    fi
    if [ "${PKG_MGR}" != "none" ] && install_pkg_system; then return 0; fi
    if install_binary; then return 0; fi
    die "${EXIT_INSTALL}" "Caddy 安装失败: 系统软件源与官方下载均不可用，请在可联网环境下载对应架构的 Caddy 可执行文件并放置于 ${LOCAL_BIN} 后重试"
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
    log "原配置文件已备份至: ${dst}"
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
                    die "${EXIT_CONFIG}" "域名配置冲突: ${d} 已存在于站点文件 ${file}（包含域名: ${existing[*]}）；请直接更新原站点，或先执行 'sudo ./https.sh --remove ${existing[0]}' 移除后再添加"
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
        warn "检测到现有 ${CADDYFILE} 非本脚本生成，继续执行将覆盖该文件（原文件将备份至 ${BACKUP_DIR}/Caddyfile.orig）"
        confirm "确认备份并接管现有 ${CADDYFILE}？"
    fi

    check_site_conflicts
    render_site_caddyfile "${rendered_site}"
    render_main_caddyfile "${rendered_main}" "${CONF_DIR}/*.caddy"

    if [ ! -f "${SITE_FILE}" ] || ! cmp -s "${rendered_site}" "${SITE_FILE}"; then site_changed=1; fi
    if [ ! -f "${CADDYFILE}" ] || ! cmp -s "${rendered_main}" "${CADDYFILE}"; then main_changed=1; fi
    if [ "${site_changed}" = "0" ] && [ "${main_changed}" = "0" ]; then
        ok "站点配置与主配置均无变更，跳过写入 (${SITE_FILE})"; return 0
    fi

    validate_staged_conf "${CADDY_BIN}" "${rendered_site}" "$(basename "${SITE_FILE}")" \
        || die "${EXIT_CONFIG}" "Caddy 配置语法校验未通过，未对现有配置作任何修改"

    install -d -m 0755 /etc/caddy "${CONF_DIR}"
    install -d -m 0700 "${BACKUP_DIR}"
    if [ "${site_changed}" = "1" ]; then
        backup_file "${SITE_FILE}"; install -m 0644 "${rendered_site}" "${SITE_FILE}"; ok "已写入站点配置: ${SITE_FILE}"
    fi
    if [ "${main_changed}" = "1" ]; then
        backup_file "${CADDYFILE}"; install -m 0644 "${rendered_main}" "${CADDYFILE}"; ok "已更新主配置文件: ${CADDYFILE}"
    fi
    CONFIG_CHANGED=1
}

setup_service_and_user() {
    local shell_path="/bin/false" c rendered="${TMP_DIR}/caddy.service" sd_ver
    for c in /usr/sbin/nologin /sbin/nologin /bin/false; do
        if [ -x "${c}" ]; then shell_path="${c}"; break; fi
    done
    if ! getent group caddy >/dev/null 2>&1; then
        groupadd --system caddy 2>/dev/null || groupadd -r caddy || die "${EXIT_SERVICE}" "创建 caddy 系统用户组失败"
    fi
    if ! id caddy >/dev/null 2>&1; then
        useradd --system --gid caddy --home-dir "${CADDY_HOME}" --create-home \
            --shell "${shell_path}" --comment "Caddy web server" caddy 2>/dev/null \
            || useradd -r -g caddy -d "${CADDY_HOME}" -m -s "${shell_path}" -c "Caddy web server" caddy \
            || die "${EXIT_SERVICE}" "创建 caddy 系统用户失败"
    fi
    install -d -o caddy -g caddy -m 0750 "${CADDY_HOME}"

    if [ "${CADDY_BIN}" = "${PKG_BIN}" ] && { [ -f /usr/lib/systemd/system/caddy.service ] || [ -f /lib/systemd/system/caddy.service ]; }; then
        if unit_is_managed; then rm -f "${UNIT_FILE}"; UNIT_CHANGED=1; log "已移除自定义服务单元，切换为软件包内置 caddy.service"; fi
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
            || warn "当前 systemd 版本（${sd_ver}）不支持 AmbientCapabilities，且执行 setcap 赋权失败，Caddy 可能无法绑定 80/443 端口"
    fi
    if [ ! -f "${UNIT_FILE}" ] || ! cmp -s "${rendered}" "${UNIT_FILE}"; then
        install -m 0644 "${rendered}" "${UNIT_FILE}"; UNIT_CHANGED=1; log "已写入 systemd 服务单元: ${UNIT_FILE}"
    fi
}

open_firewall() {
    if [ "${OPT_NO_FIREWALL}" = "1" ]; then log "已指定 --no-firewall，跳过系统防火墙配置"; return 0; fi
    if command -v firewall-cmd >/dev/null 2>&1 && systemctl is-active --quiet firewalld 2>/dev/null; then
        if firewall-cmd --permanent --add-service=http >/dev/null 2>&1 \
            && firewall-cmd --permanent --add-service=https >/dev/null 2>&1 \
            && firewall-cmd --permanent --add-port=443/udp >/dev/null 2>&1 \
            && firewall-cmd --reload >/dev/null 2>&1; then
            ok "firewalld 已放行端口: TCP 80/443, UDP 443"
        else
            warn "firewalld 自动放行端口失败，请手动检查防火墙规则（需放行 TCP 80/443）"
        fi
        return 0
    fi
    if command -v ufw >/dev/null 2>&1 && LC_ALL=C ufw status 2>/dev/null | grep -Fq 'Status: active'; then
        if ufw allow 80/tcp >/dev/null 2>&1 && ufw allow 443/tcp >/dev/null 2>&1 && ufw allow 443/udp >/dev/null 2>&1; then
            ok "ufw 已放行端口: TCP 80/443, UDP 443"
        else
            warn "ufw 自动放行端口失败，请手动检查防火墙规则（需放行 TCP 80/443）"
        fi
        return 0
    fi
    log "未检测到运行中的 firewalld 或 ufw，请确认服务器防火墙与云安全组已放行 TCP 80/443"
}

configure_selinux() {
    local mode
    command -v getenforce >/dev/null 2>&1 || return 0
    mode="$(LC_ALL=C getenforce 2>/dev/null || true)"
    if [ -z "${mode}" ] || [ "${mode}" = "Disabled" ]; then return 0; fi
    if command -v restorecon >/dev/null 2>&1; then restorecon -R /etc/caddy "${CADDY_HOME}" >/dev/null 2>&1 || true; fi
    if [ "${mode}" = "Enforcing" ] && command -v getsebool >/dev/null 2>&1 && command -v setsebool >/dev/null 2>&1; then
        if LC_ALL=C getsebool httpd_can_network_connect 2>/dev/null | grep -q 'off$'; then
            log "检测到 SELinux 处于 Enforcing 模式，正在开启 httpd_can_network_connect 权限..."
            setsebool -P httpd_can_network_connect 1 >/dev/null 2>&1 \
                || warn "开启 SELinux httpd_can_network_connect 失败；若访问出现 502 错误，请手动执行: setsebool -P httpd_can_network_connect 1"
        fi
    fi
}

start_or_reload_service() {
    systemctl daemon-reload
    systemctl enable caddy >/dev/null 2>&1 || warn "设置 Caddy 开机自启失败，系统重启后可能无法自动启动服务"

    if ! systemctl is-active --quiet caddy; then
        systemctl restart caddy || die "${EXIT_SERVICE}" "启动 Caddy 服务失败，请执行 'sudo journalctl -u caddy -n 50 --no-pager' 查看错误日志"
        ok "Caddy 服务已启动并设为开机自启"
    elif [ "${UNIT_CHANGED}" = "1" ] || [ "${BINARY_UPDATED}" = "1" ]; then
        systemctl restart caddy || die "${EXIT_SERVICE}" "重启 Caddy 服务失败，请执行 'sudo journalctl -u caddy -n 50 --no-pager' 查看错误日志"
        ok "Caddy 服务已重启"
    elif [ "${CONFIG_CHANGED}" = "1" ]; then
        systemctl reload caddy || die "${EXIT_SERVICE}" "重载 Caddy 配置失败，请执行 'sudo journalctl -u caddy -n 50 --no-pager' 查看错误日志"
        ok "Caddy 服务配置已重载生效"
    else
        ok "Caddy 服务运行正常（配置无变更）"
    fi
    if [ -x "${PKG_BIN}" ] && [ -x "${LOCAL_BIN}" ]; then
        warn "检测到系统同时存在 ${PKG_BIN} 与 ${LOCAL_BIN}，当前服务使用: ${CADDY_BIN}"
    fi
}

###############################################################################
# 7. 验证、站点管理与彻底卸载
###############################################################################

verify_sites() {
    local domain code redirect deadline timeout_sec all_ok=1 args end_date err_lines t_cmd=()
    if ! systemctl is-active --quiet caddy; then
        journalctl -u caddy -n 30 --no-pager 2>/dev/null || true
        die "${EXIT_SERVICE}" "Caddy 服务未处于运行状态，请执行 'sudo journalctl -u caddy -n 50 --no-pager' 查看错误日志"
    fi
    if ! command -v curl >/dev/null 2>&1; then warn "未检测到 curl 命令，已跳过本地 HTTPS 访问与跳转验证"; return 0; fi
    if command -v timeout >/dev/null 2>&1; then t_cmd=(timeout 5); fi

    timeout_sec="${WAIT_TIMEOUT}"
    if [ "${DNS_ALL_READY}" = "0" ] && [ "${timeout_sec}" -gt 15 ]; then
        timeout_sec=15
        log "部分域名解析尚未就绪，证书状态探测等待时间调整为 ${timeout_sec} 秒..."
    else
        log "正在等待证书签发并验证 HTTPS 访问（最长等待 ${timeout_sec} 秒）..."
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
            end_date=""
            if command -v openssl >/dev/null 2>&1; then
                end_date="$(echo | "${t_cmd[@]+"${t_cmd[@]}"}" openssl s_client -connect 127.0.0.1:443 -servername "${domain}" 2>/dev/null \
                    | openssl x509 -noout -enddate 2>/dev/null | sed -n 's/^notAfter=//p' || true)"
            fi
            if [ -n "${end_date}" ]; then
                ok "HTTPS 访问正常: https://${domain} (HTTP ${code}，证书有效期至: ${end_date})"
            else
                ok "HTTPS 访问正常: https://${domain} (HTTP ${code})"
            fi
        else
            all_ok=0
            err_lines="$(journalctl -u caddy -n 200 --no-pager 2>/dev/null \
                | grep -E '"level":"error"|[[:space:]]ERROR[[:space:]]|acme|obtain' | tail -n 6 || true)"
            if [ -n "${err_lines}" ]; then
                warn "域名 https://${domain} 证书暂未签发完成，近期错误日志如下："
                printf '%s\n' "${err_lines}" | sed 's/^/        /' >&2
            else
                warn "域名 https://${domain} 证书暂未签发完成（可执行 'sudo journalctl -u caddy -f' 持续查看签发进度）"
            fi
        fi

        redirect="$(curl -sS -m 5 -o /dev/null -w '%{http_code}' --resolve "${domain}:80:127.0.0.1" "http://${domain}/" 2>/dev/null || true)"
        case "${redirect}" in
            301|308) ok "HTTP 自动跳转正常: http://${domain} -> HTTPS (HTTP ${redirect})" ;;
            *)       warn "HTTP 自动跳转异常: http://${domain} 未返回 301/308 重定向（实际状态: ${redirect:-无响应}）" ;;
        esac
    done
    [ "${all_ok}" -eq 1 ]
}

print_summary() {
    local status="${1:-ok}" title="HTTPS 部署摘要" urls="" domain ver
    local line="------------------------------------------------------------"
    local data_dir="${CADDY_HOME}/.local/share/caddy"
    if systemctl cat caddy 2>/dev/null | grep -Fq 'XDG_DATA_HOME=/var/lib'; then
        data_dir="${CADDY_HOME}"
    elif [ ! -d "${data_dir}" ] && { [ -d "${CADDY_HOME}/certificates" ] || [ -d "${CADDY_HOME}/pki" ]; }; then
        data_dir="${CADDY_HOME}"
    fi
    if [ "${status}" != "ok" ]; then title="HTTPS 部署摘要（服务已启动，等待证书签发）"; fi
    for domain in "${DOMAINS[@]}"; do urls="${urls:+${urls}, }https://${domain}"; done
    ver="$(caddy_ver "${CADDY_BIN}")"

    printf '\n%s\n%s%s%s\n' "${line}" "${C_BOLD}" "${title}" "${C_RESET}"
    printf '  访问地址   : %s\n' "${urls}"
    printf '  反向代理   : %s\n' "${OPT_UPSTREAM}"
    printf '  站点配置   : %s\n' "${SITE_FILE}"
    printf '  主配置文件 : %s\n' "${CADDYFILE}"
    printf '  运行程序   : %s%s\n' "${CADDY_BIN}" "${ver:+ (${ver})}"
    printf '  数据目录   : %s\n' "${data_dir}"
    printf '  站点管理   : sudo ./https.sh --list | --remove <域名> | --uninstall\n'
    printf '  服务日志   : sudo journalctl -u caddy -n 50 --no-pager\n'
    printf '%s\n' "${line}"
    if [ "${OPT_STAGING}" = "1" ]; then
        warn "当前使用 Let's Encrypt 测试证书，浏览器默认不信任；联调通过后请去掉 --staging 重新执行以切换正式证书"
    fi
}

do_list_sites() {
    local file sites upstream mode count=0 rows=() row
    if [ ! -d "${CONF_DIR}" ]; then log "当前尚未配置任何 HTTPS 站点"; return 0; fi
    [ -r "${CONF_DIR}" ] || die "${EXIT_ENV}" "权限不足: 无法读取 ${CONF_DIR}，请使用 'sudo ./https.sh --list' 执行"

    shopt -s nullglob
    for file in "${CONF_DIR}"/*.caddy; do
        count=$((count + 1))
        sites="$(extract_site_domains "${file}" | awk '{printf "%s%s", (NR>1?", ":""), $0}')"
        upstream="$(awk '/^[[:space:]]*reverse_proxy[[:space:]]+/{print $2; exit}' "${file}" || true)"
        if [ -z "${upstream}" ]; then upstream="$(awk '/^# 上游:/{sub(/^# 上游:[[:space:]]*/,""); print; exit}' "${file}" || true)"; fi
        if grep -Fq "${STAGING_CA}" "${file}"; then mode="测试证书"; else mode="正式证书"; fi
        rows+=("$(printf '  [%d] %s  ->  %s  (%s, %s)' "${count}" "${sites:-未知域名}" "${upstream:-未知上游}" "${mode}" "$(basename "${file}")")")
    done
    shopt -u nullglob

    if [ "${count}" -eq 0 ]; then
        log "当前尚未配置任何 HTTPS 站点"
        return 0
    fi
    printf '%s已配置的 HTTPS 站点（共 %d 个，配置目录: %s）：%s\n' "${C_BOLD}" "${count}" "${CONF_DIR}" "${C_RESET}"
    for row in "${rows[@]}"; do printf '%s\n' "${row}"; done
}

do_remove_site() {
    local file target="" d site_domains=()
    [ -d "${CONF_DIR}" ] || die "${EXIT_USAGE}" "未找到站点配置目录（${CONF_DIR}），当前无可移除的站点"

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
    [ -n "${target}" ] || die "${EXIT_USAGE}" "未找到域名 ${OPT_REMOVE} 对应的站点配置（可执行 'sudo ./https.sh --list' 查看现有站点）"

    while IFS= read -r d; do if [ -n "${d}" ]; then site_domains+=("${d}"); fi; done < <(extract_site_domains "${target}")
    if [ "${#site_domains[@]}" -gt 1 ]; then
        warn "站点配置文件 ${target} 同时包含多个域名（${site_domains[*]}），移除后上述域名均将停止服务"
        confirm "确认移除站点配置文件 ${target}？"
    fi

    if CADDY_BIN="$(find_working_caddy)"; then
        validate_staged_conf "${CADDY_BIN}" "" "" "${target}" || die "${EXIT_CONFIG}" "移除站点后的 Caddy 配置校验未通过，未对现有配置作任何修改"
    fi

    install -d -m 0700 "${BACKUP_DIR}"
    backup_file "${target}"
    rm -f "${target}"
    ok "已移除站点配置: ${target}"

    if systemctl is-active --quiet caddy 2>/dev/null; then
        systemctl reload caddy || die "${EXIT_SERVICE}" "重载 Caddy 配置失败，请执行 'sudo journalctl -u caddy -n 50 --no-pager' 查看错误日志"
        ok "Caddy 服务配置已重载生效"
    fi
}

do_uninstall() {
    if [ -f "${CADDYFILE}" ] && ! is_managed_file "${CADDYFILE}"; then
        warn "检测到 ${CADDYFILE} 非本脚本生成，继续卸载将清空整个 /etc/caddy 目录"
    fi
    confirm "确认彻底卸载 Caddy 并永久删除 /etc/caddy 配置与 ${CADDY_HOME} 证书数据？"

    log "正在停止并禁用 Caddy 服务..."
    systemctl disable --now caddy caddy-api caddy.socket >/dev/null 2>&1 || true

    if command -v dpkg >/dev/null 2>&1 && dpkg -s caddy >/dev/null 2>&1; then
        log "正在卸载通过 apt 安装的 Caddy 软件包..."
        DEBIAN_FRONTEND=noninteractive pkg_run apt-get purge -y -qq caddy || warn "卸载 Caddy 软件包失败，请手动执行: apt-get purge caddy"
    elif command -v rpm >/dev/null 2>&1 && rpm -q caddy >/dev/null 2>&1; then
        log "正在卸载通过 rpm 安装的 Caddy 软件包..."
        if [ "${PKG_MGR}" = "dnf" ] || [ "${PKG_MGR}" = "yum" ]; then
            pkg_run "${PKG_MGR}" remove -y caddy || warn "卸载 Caddy 软件包失败，请手动执行: ${PKG_MGR} remove caddy"
        else
            rpm -e caddy || warn "卸载 Caddy 软件包失败，请手动执行: rpm -e caddy"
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

    if id caddy >/dev/null 2>&1; then userdel caddy >/dev/null 2>&1 || warn "删除系统用户 caddy 失败，请手动执行: userdel caddy"; fi
    if getent group caddy >/dev/null 2>&1; then groupdel caddy >/dev/null 2>&1 || true; fi
    hash -r || true

    if command -v caddy >/dev/null 2>&1; then warn "检测到系统 PATH 中仍存在其他位置的 Caddy 程序: $(command -v caddy)"; fi
    ok "Caddy 已彻底卸载（系统防火墙与云安全组已放行的 80/443 端口规则保留未动）"
}

###############################################################################
# 8. 主入口
###############################################################################

main() {
    local pkg_label
    parse_args "$@"
    validate_args
    if [ "${OPT_LIST}" = "1" ]; then do_list_sites; return 0; fi

    TMP_DIR="$(mktemp -d)"
    trap cleanup EXIT

    if [ -n "${OPT_REMOVE}" ]; then check_environment; do_remove_site; return 0; fi
    if [ "${OPT_UNINSTALL}" = "1" ]; then check_environment; do_uninstall; return 0; fi

    step "1/5" "检查运行环境与网络解析"
    check_environment
    pkg_label="${PKG_MGR}"; if [ "${pkg_label}" = "none" ]; then pkg_label="无"; fi
    log "系统环境: ${OS_NAME} ($(uname -m), 包管理器: ${pkg_label})"
    check_ports
    check_upstream
    check_dns

    step "2/5" "安装 Caddy 服务程序"
    install_caddy

    step "3/5" "生成并校验站点配置"
    apply_caddyfile

    step "4/5" "配置系统服务与防火墙"
    setup_service_and_user
    open_firewall
    configure_selinux
    start_or_reload_service

    step "5/5" "验证 HTTPS 证书与访问状态"
    if verify_sites; then
        print_summary "ok"
    else
        print_summary "pending"
        die "${EXIT_SERVICE}" "部分域名证书暂未签发完成，Caddy 将在后台自动重试；请检查域名 DNS 解析、ICP 备案状态及云服务器 80/443 安全组规则"
    fi
}

# 支持被 source 加载以便单独对内部函数做单元测试
if [ "${BASH_SOURCE[0]}" = "$0" ]; then
    main "$@"
fi
