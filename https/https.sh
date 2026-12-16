#!/usr/bin/env bash
# 在 Linux 宿主机安装 Caddy，将 80/443 反代到指定上游，自动申请并续签 HTTPS 证书。
# 用法：sudo ./https.sh --domain example.com --upstream 127.0.0.1:8080
# 通用独立脚本，零项目耦合，拷到任意带 systemd 的 Linux 主机即可运行。
#
# 安装策略（包管理器优先，逐级降级，每级实测 caddy version）：
#   apt      系统 apt 源 → Caddy 官方 Cloudsmith 源 → 官方静态二进制
#   dnf/yum  系统仓库   → Caddy 官方 COPR 源       → 官方静态二进制
#   其他     直接下载官方静态二进制
#
# 退出码：0 成功 | 1 参数错误 | 2 环境不支持 | 3 安装失败 | 4 配置校验失败 | 5 启动或证书未就绪 | 6 端口冲突

# 兼容 `sh https.sh` 启动：在进入 bash 专有语法前用纯 POSIX 语法自举切换到 bash
case "${BASH_VERSION:+bash}:${SHELLOPTS:-}" in
    bash:*posix*|:*)
        if ! command -v bash >/dev/null 2>&1; then
            echo "[https] 需要 bash，请先安装：apt install bash / dnf install bash" >&2
            exit 2
        fi
        if [ ! -f "$0" ]; then
            echo "[https] 通过管道执行时请用 bash 而非 sh，例如：curl -fsSL <url> | sudo bash -s -- ..." >&2
            exit 2
        fi
        unset POSIXLY_CORRECT
        exec bash "$0" "$@"
        ;;
esac

set -euo pipefail

###############################################################################
# 1. 常量与全局状态
###############################################################################

readonly SCRIPT_NAME="https"
readonly MARK="https.sh"

readonly EXIT_USAGE=1
readonly EXIT_ENV=2
readonly EXIT_INSTALL=3
readonly EXIT_CONFIG=4
readonly EXIT_SERVICE=5
readonly EXIT_PORT=6

readonly CADDYFILE="/etc/caddy/Caddyfile"
readonly CONF_DIR="/etc/caddy/conf.d"
readonly BACKUP_DIR="/etc/caddy/backup"
readonly UNIT_FILE="/etc/systemd/system/caddy.service"
readonly CADDY_HOME="/var/lib/caddy"
readonly PKG_BIN="/usr/bin/caddy"
readonly LOCAL_BIN="/usr/local/bin/caddy"

readonly APT_LIST_FILE="/etc/apt/sources.list.d/caddy-stable.list"
readonly APT_KEYRING="/usr/share/keyrings/caddy-stable-archive-keyring.gpg"
readonly YUM_REPO_FILE="/etc/yum.repos.d/caddy-stable.repo"

readonly CLOUDSMITH_URL="https://dl.cloudsmith.io/public/caddy/stable"
readonly COPR_URL="https://download.copr.fedorainfracloud.org/results/@caddy/caddy"
readonly DOWNLOAD_API="https://caddyserver.com/api/download"
readonly STAGING_CA="https://acme-staging-v02.api.letsencrypt.org/directory"

WAIT_TIMEOUT="${WAIT_TIMEOUT:-90}"
readonly IP_PROBES=(
    "https://4.ipw.cn"
    "https://ip.3322.net"
    "https://api.ipify.org"
)

readonly DOMAIN_RE='^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+([a-z]{2,63}|xn--[a-z0-9-]{2,59})$'
readonly IPV4_RE='^([0-9]{1,3}\.){3}[0-9]{1,3}$'
readonly UPSTREAM_V6_RE='^\[([0-9A-Fa-f:.]+)\]:([0-9]{1,5})$'
readonly UPSTREAM_HOST_RE='^([A-Za-z0-9._-]+):([0-9]{1,5})$'

# 命令行选项
RAW_DOMAINS=()
DOMAINS=()
DOMAINS_TEXT=""
OPT_UPSTREAM=""
OPT_SELF_SIGNED=0
OPT_STAGING=0
OPT_NO_FIREWALL=0
OPT_FORCE=0
OPT_LIST=0
OPT_REMOVE=""
OPT_UNINSTALL=0

# 解析派生与运行期上下文
SITE_FILE=""
UPSTREAM_INSECURE=0
OS_NAME="未知发行版"
PKG_MGR="none"
TMP_DIR=""
CADDY_BIN=""
DNS_ALL_READY=1
APT_UPDATED=0
CONFIG_CHANGED=0
UNIT_CHANGED=0
BINARY_UPDATED=0

###############################################################################
# 2. 基础工具函数（日志、网络、校验）
###############################################################################

if [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then
    readonly C_INFO=$'\033[1;34m' C_OK=$'\033[1;32m' C_WARN=$'\033[1;33m' C_ERR=$'\033[1;31m' C_RESET=$'\033[0m'
else
    readonly C_INFO="" C_OK="" C_WARN="" C_ERR="" C_RESET=""
fi

log()  { printf '%s>>>%s %s\n' "${C_INFO}" "${C_RESET}" "$*"; }
ok()   { printf '%s[OK]%s %s\n' "${C_OK}" "${C_RESET}" "$*"; }
warn() { printf '%s[警告]%s %s\n' "${C_WARN}" "${C_RESET}" "$*" >&2; }

die() {
    local code="$1"
    shift
    printf '%s[%s]%s %s\n' "${C_ERR}" "${SCRIPT_NAME}" "${C_RESET}" "$*" >&2
    exit "${code}"
}

cleanup() {
    if [ -n "${TMP_DIR}" ] && [ -d "${TMP_DIR}" ]; then
        rm -rf "${TMP_DIR}"
    fi
}

to_lower() {
    printf '%s' "$1" | tr '[:upper:]' '[:lower:]'
}

is_ipv4() {
    local ip="$1" o1 o2 o3 o4 octet
    [[ "${ip}" =~ ${IPV4_RE} ]] || return 1
    IFS=. read -r o1 o2 o3 o4 <<< "${ip}"
    for octet in "${o1}" "${o2}" "${o3}" "${o4}"; do
        [ "$((10#${octet}))" -le 255 ] || return 1
    done
}

# 执行包管理器命令：交互式终端直接展示实时输出，避免刷新仓库元数据时像卡死；
# 非交互式环境静默记录到日志，失败时摘取末尾错误行。
pkg_run() {
    local rc=0 log_file="${TMP_DIR}/pkg.log"
    if [ -t 2 ]; then
        "$@" || rc=$?
        return "${rc}"
    fi
    "$@" >"${log_file}" 2>&1 || rc=$?
    if [ "${rc}" -ne 0 ] && [ -f "${log_file}" ]; then
        tail -n 8 "${log_file}" | sed 's/^/    /' >&2
    fi
    return "${rc}"
}

has_http_client() {
    command -v curl >/dev/null 2>&1 || command -v wget >/dev/null 2>&1
}

# 获取文本响应到 stdout（兼容 curl 与 wget）
http_get() {
    local url="$1" timeout="${2:-8}" ipv4_only="${3:-0}"
    if command -v curl >/dev/null 2>&1; then
        local args=(-fsSL --retry 2 --connect-timeout "${timeout}" -m "$((timeout * 2))")
        [ "${ipv4_only}" = "1" ] && args=(-4 "${args[@]}")
        curl "${args[@]}" "${url}" 2>/dev/null
    elif command -v wget >/dev/null 2>&1; then
        local args=(-qO- --tries=2 -T "${timeout}")
        [ "${ipv4_only}" = "1" ] && args=(-4 "${args[@]}")
        wget "${args[@]}" "${url}" 2>/dev/null
    else
        return 127
    fi
}

# 下载文件到指定路径，失败自动清理半截文件；progress=1 且处于终端时显示进度条，max_time 限制单次总耗时
http_download() {
    local url="$1" out="$2" progress="${3:-0}" max_time="${4:-300}" rc=0
    rm -f "${out}"
    if command -v curl >/dev/null 2>&1; then
        local args=(-fL --retry 2 --connect-timeout 10 --speed-limit 10240 --speed-time 30 --max-time "${max_time}")
        if [ "${progress}" = "1" ] && [ -t 2 ]; then
            curl --progress-bar "${args[@]}" -o "${out}" "${url}" || rc=$?
        else
            curl -sS "${args[@]}" -o "${out}" "${url}" || rc=$?
        fi
    elif command -v wget >/dev/null 2>&1; then
        if [ "${progress}" = "1" ] && [ -t 2 ]; then
            wget --progress=bar:force:noscroll --tries=2 -T 30 -O "${out}" "${url}" || rc=$?
        else
            wget -q --tries=2 -T 30 -O "${out}" "${url}" || rc=$?
        fi
    else
        return 127
    fi
    [ "${rc}" -eq 0 ] || rm -f "${out}"
    return "${rc}"
}

is_elf() {
    [ "$(head -c 4 "$1" 2>/dev/null | od -An -tx1 | tr -d ' \n')" = "7f454c46" ]
}

###############################################################################
# 3. 帮助与参数解析校验
###############################################################################

usage() {
    cat <<'EOF'
用法: sudo ./https.sh --domain <域名>[,<域名>...] --upstream <host:port> [选项]

支持同机多站点并存：每个站点独立保存在 /etc/caddy/conf.d/<主域名>.caddy，
再次添加新域名不会覆盖已有站点；重复执行已有域名则会更新该站点配置。

必填（添加/更新站点时）:
  --domain <列表>        域名（空格或逗号分隔，可多次传入，自动转小写并去重）
  --upstream <地址>      反代目标 host:port（支持 IPv4 / [IPv6] / 主机名，可带 http:// 或 https://）

站点管理:
  --list                 查看当前已配置的所有站点
  --remove <域名>        删除指定域名对应的站点配置（不影响其他站点）

选项:
  --self-signed          使用 Caddy 内部 CA 自签证书（适用于内网域名、localhost 或 IPv4）
  --staging              使用 Let's Encrypt 测试 CA（仅作用于当前站点，调试用，浏览器不信任）
  --no-firewall          跳过 firewalld / ufw 端口放行
  --force                即使已安装 Caddy 也重新执行安装，配置未变也强制 reload
  --uninstall            彻底卸载：停止服务并移除软件包/二进制、配置、证书、软件源与 caddy 用户
  -h, --help             显示本帮助信息

示例:
  sudo ./https.sh --domain crm.example.com --upstream 127.0.0.1:8080
  sudo ./https.sh --domain api.example.com --upstream 127.0.0.1:9000
  sudo ./https.sh --domain "example.com,www.example.com" --upstream 127.0.0.1:8080
  sudo ./https.sh --domain 192.168.1.100 --upstream 127.0.0.1:8080 --self-signed
  sudo ./https.sh --list
  sudo ./https.sh --remove api.example.com
  sudo ./https.sh --uninstall
EOF
}

require_opt_val() {
    [ "$#" -ge 2 ] && [ -n "$2" ] || die "${EXIT_USAGE}" "$1 缺少参数值"
}

parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --domain)       require_opt_val "$1" "${2:-}"; RAW_DOMAINS+=("$2"); shift 2 ;;
            --domain=*)     require_opt_val "--domain" "${1#*=}"; RAW_DOMAINS+=("${1#*=}"); shift ;;
            --upstream)     require_opt_val "$1" "${2:-}"; OPT_UPSTREAM="$2"; shift 2 ;;
            --upstream=*)   require_opt_val "--upstream" "${1#*=}"; OPT_UPSTREAM="${1#*=}"; shift ;;
            --self-signed)  OPT_SELF_SIGNED=1; shift ;;
            --staging)      OPT_STAGING=1; shift ;;
            --no-firewall)  OPT_NO_FIREWALL=1; shift ;;
            --force)        OPT_FORCE=1; shift ;;
            --list)         OPT_LIST=1; shift ;;
            --remove)       require_opt_val "$1" "${2:-}"; OPT_REMOVE="$2"; shift 2 ;;
            --remove=*)     require_opt_val "--remove" "${1#*=}"; OPT_REMOVE="${1#*=}"; shift ;;
            --uninstall)    OPT_UNINSTALL=1; shift ;;
            -h|--help)      usage; exit 0 ;;
            *)              usage >&2; die "${EXIT_USAGE}" "未知参数：$1" ;;
        esac
    done
}

valid_site_name() {
    local name="$1"
    [ "${#name}" -le 253 ] || return 1
    if [[ "${name}" =~ ${DOMAIN_RE} ]]; then
        return 0
    fi
    if [ "${OPT_SELF_SIGNED}" = "1" ]; then
        [ "${name}" = "localhost" ] || is_ipv4 "${name}"
        return $?
    fi
    return 1
}

# 展开逗号/空白分隔的域名列表，统一转小写、兼容 http(s):// 前缀与尾随斜杠/点并去重
expand_domains() {
    local IFS=' ' raw part normalized stripped seen=" " invalid=""
    set -f
    for raw in "${RAW_DOMAINS[@]+"${RAW_DOMAINS[@]}"}"; do
        for part in $(printf '%s' "${raw}" | tr '[:space:],' ' '); do
            normalized="$(to_lower "${part}")"
            stripped="${normalized}"
            case "${stripped}" in
                https://*) stripped="${stripped#https://}" ;;
                http://*)  stripped="${stripped#http://}" ;;
            esac
            stripped="${stripped%/}"
            if [ "${stripped}" != "${normalized}" ]; then
                log "已自动规范化域名：${part} → ${stripped}"
                normalized="${stripped}"
            fi
            if [[ "${normalized}" == *. ]] && [[ "${normalized%.}" =~ ${DOMAIN_RE} ]]; then
                normalized="${normalized%.}"
            fi
            if ! valid_site_name "${normalized}"; then
                invalid="${part}"
                break 2
            fi
            case "${seen}" in
                *" ${normalized} "*) continue ;;
            esac
            seen="${seen}${normalized} "
            DOMAINS+=("${normalized}")
        done
    done
    set +f

    if [ -n "${invalid}" ]; then
        die "${EXIT_USAGE}" "域名格式不正确：${invalid}（只需填域名，不能带路径或端口；中文域名请先转为 punycode；自签模式支持 localhost 或 IPv4）"
    fi
}

# 校验并解析 --upstream，支持 host:port、[ipv6]:port 及可选 http(s):// 前缀
validate_upstream() {
    local rest="${OPT_UPSTREAM}" scheme="" host="" port_str="" port_num
    case "${rest}" in
        https://*) scheme="https"; rest="${rest#https://}" ;;
        http://*)  scheme="http";  rest="${rest#http://}" ;;
    esac

    if [[ "${rest}" == */* ]]; then
        die "${EXIT_USAGE}" "--upstream 不能包含路径后缀（${OPT_UPSTREAM}），Caddy reverse_proxy 只需填 host:port"
    fi

    if [[ "${rest}" =~ ${UPSTREAM_V6_RE} ]]; then
        host="[${BASH_REMATCH[1]}]"
        port_str="${BASH_REMATCH[2]}"
    elif [[ "${rest}" =~ ${UPSTREAM_HOST_RE} ]]; then
        host="${BASH_REMATCH[1]}"
        port_str="${BASH_REMATCH[2]}"
    else
        die "${EXIT_USAGE}" "--upstream 需为 host:port（或 [ipv6]:port），可带 http:// 或 https:// 前缀，例如 127.0.0.1:8080"
    fi

    port_num=$((10#${port_str}))
    if [ "${port_num}" -lt 1 ] || [ "${port_num}" -gt 65535 ]; then
        die "${EXIT_USAGE}" "上游端口超出有效范围（1-65535）：${port_num}"
    fi

    # 上游为本机/字面量 IP 的 https 时，证书多为自签或主机名不匹配，自动跳过上游 TLS 校验
    if [ "${scheme}" = "https" ]; then
        if [ "$(to_lower "${host}")" = "localhost" ] || is_ipv4 "${host}" || [[ "${host}" == \[*\] ]]; then
            UPSTREAM_INSECURE=1
        fi
    fi
}

normalize_single_domain() {
    local name
    name="$(to_lower "$1")"
    case "${name}" in
        https://*) name="${name#https://}" ;;
        http://*)  name="${name#http://}" ;;
    esac
    name="${name%/}"
    if [[ "${name}" == *. ]] && [[ "${name%.}" =~ ${DOMAIN_RE} ]]; then
        name="${name%.}"
    fi
    printf '%s' "${name}"
}

validate_args() {
    local mode_count=0
    [ "${OPT_UNINSTALL}" = "1" ] && mode_count=$((mode_count + 1))
    [ "${OPT_LIST}" = "1" ] && mode_count=$((mode_count + 1))
    [ -n "${OPT_REMOVE}" ] && mode_count=$((mode_count + 1))
    if [ "${mode_count}" -gt 1 ]; then
        die "${EXIT_USAGE}" "--uninstall、--list、--remove 不能同时使用"
    fi
    if [ "${OPT_UNINSTALL}" = "1" ] || [ "${OPT_LIST}" = "1" ]; then
        return 0
    fi
    if [ -n "${OPT_REMOVE}" ]; then
        OPT_REMOVE="$(normalize_single_domain "${OPT_REMOVE}")"
        [ -n "${OPT_REMOVE}" ] || die "${EXIT_USAGE}" "--remove 域名不能为空"
        return 0
    fi
    if [ "${OPT_SELF_SIGNED}" = "1" ] && [ "${OPT_STAGING}" = "1" ]; then
        die "${EXIT_USAGE}" "--self-signed 与 --staging 不能同时使用"
    fi
    if [ "${#RAW_DOMAINS[@]}" -eq 0 ]; then
        usage >&2
        die "${EXIT_USAGE}" "缺少必填参数 --domain"
    fi
    if [ -z "${OPT_UPSTREAM}" ]; then
        usage >&2
        die "${EXIT_USAGE}" "缺少必填参数 --upstream"
    fi

    expand_domains
    [ "${#DOMAINS[@]}" -gt 0 ] || die "${EXIT_USAGE}" "未提供有效的 --domain"
    DOMAINS_TEXT="$(printf '%s, ' "${DOMAINS[@]}")"
    DOMAINS_TEXT="${DOMAINS_TEXT%, }"
    SITE_FILE="${CONF_DIR}/${DOMAINS[0]}.caddy"

    validate_upstream
}

###############################################################################
# 4. Caddyfile 与多站点配置渲染
###############################################################################

render_main_caddyfile() {
    local out="$1" import_glob="${2:-${CONF_DIR}/*.caddy}"
    {
        printf '# 由 %s 管理：各站点配置独立存放在 %s/*.caddy\n' "${MARK}" "${CONF_DIR}"
        printf '# 新增或修改站点请运行：sudo ./https.sh --domain <域名> --upstream <地址>\n\n'
        printf 'import %s\n' "${import_glob}"
    } > "${out}"
}

render_site_caddyfile() {
    local out="$1"
    {
        printf '# 由 %s 生成：重新执行同域名命令会更新本文件\n' "${MARK}"
        printf '# 站点: %s\n' "${DOMAINS_TEXT}"
        printf '# 上游: %s\n\n' "${OPT_UPSTREAM}"

        printf '%s {\n' "${DOMAINS_TEXT}"
        printf '\tencode zstd gzip\n\n'
        printf '\treverse_proxy %s {\n' "${OPT_UPSTREAM}"
        printf '\t\t# 传递真实客户端 IP；若上游自身也是反向代理（如容器内 Nginx），需在上游配置受信代理\n'
        printf '\t\theader_up X-Real-IP {remote_host}\n'
        if [ "${UPSTREAM_INSECURE}" = "1" ]; then
            printf '\t\ttransport http {\n'
            printf '\t\t\ttls_insecure_skip_verify\n'
            printf '\t\t}\n'
        fi
        printf '\t}\n\n'
        printf '\tlog {\n'
        printf '\t\toutput stdout\n'
        printf '\t\tformat console\n'
        printf '\t}\n'
        if [ "${OPT_SELF_SIGNED}" = "1" ]; then
            printf '\n\ttls internal\n'
        elif [ "${OPT_STAGING}" = "1" ]; then
            printf '\n\ttls {\n'
            printf '\t\tca %s\n' "${STAGING_CA}"
            printf '\t}\n'
        fi
        printf '}\n'
    } > "${out}"
}

###############################################################################
# 5. 环境检测与运行前预检（端口、上游、DNS）
###############################################################################

is_container() {
    if command -v systemd-detect-virt >/dev/null 2>&1 && systemd-detect-virt -cq 2>/dev/null; then
        return 0
    fi
    [ -f /.dockerenv ] || [ -f /run/.containerenv ] \
        || grep -qaE '(docker|lxc|kubepods|containerd)' /proc/1/cgroup 2>/dev/null
}

check_environment() {
    local release_file
    if [ "$(uname -s)" != "Linux" ]; then
        die "${EXIT_ENV}" "本脚本仅支持在 Linux 上执行，当前系统：$(uname -s)"
    fi
    if [ "$(id -u)" -ne 0 ]; then
        die "${EXIT_ENV}" "需要 root 权限，请使用 sudo 执行本脚本"
    fi
    if [ ! -d /run/systemd/system ] || ! command -v systemctl >/dev/null 2>&1; then
        if is_container; then
            die "${EXIT_ENV}" "当前处于无 systemd 的容器环境，请在 Linux 宿主机上运行本脚本"
        fi
        die "${EXIT_ENV}" "未检测到运行中的 systemd（/run/systemd/system 不存在）"
    fi
    if is_container; then
        warn "检测到系统容器环境（如 LXC/PVE），请确认宿主机已将 80/443 端口路由至本容器"
    fi

    for release_file in /etc/os-release /usr/lib/os-release; do
        if [ -r "${release_file}" ]; then
            OS_NAME="$(sed -n 's/^PRETTY_NAME=//p' "${release_file}" | head -n 1 | tr -d "\"'" || true)"
            break
        fi
    done
    [ -n "${OS_NAME}" ] || OS_NAME="未知发行版"

    if command -v apt-get >/dev/null 2>&1; then
        PKG_MGR="apt"
    elif command -v dnf >/dev/null 2>&1; then
        PKG_MGR="dnf"
    elif command -v yum >/dev/null 2>&1; then
        PKG_MGR="yum"
    else
        PKG_MGR="none"
    fi
}

# 从 ss 输出提取占用进程列表（去重换行分隔）
extract_ss_procs() {
    printf '%s\n' "$1" | grep -oE '"[^"]+"' | tr -d '"' | sort -u || true
}

check_ports() {
    local port lines procs proc
    if ! command -v ss >/dev/null 2>&1; then
        warn "未找到 ss 命令，跳过 80/443 端口占用检测"
        return 0
    fi

    # TCP 80/443 为硬性前提，被非 Caddy 进程占用时直接报错并给出针对性处理建议
    for port in 80 443; do
        lines="$(ss -lntp 2>/dev/null | awk -v p=":${port}\$" '$4 ~ p || $3 ~ p' || true)"
        [ -n "${lines}" ] || continue
        procs="$(extract_ss_procs "${lines}")"
        if [ -z "${procs}" ]; then
            warn "TCP ${port} 端口已被监听但无法识别进程名，若为 nginx/apache 请先停用"
            continue
        fi
        if printf '%s\n' "${procs}" | grep -qx "caddy"; then
            log "TCP ${port} 端口当前由 caddy 监听，属正常情况"
            continue
        fi
        proc="$(printf '%s\n' "${procs}" | head -n 1)"
        case "${proc}" in
            systemd)
                if systemctl is-active --quiet caddy.socket 2>/dev/null; then
                    log "TCP ${port} 端口由 caddy.socket 托管，属正常情况"
                else
                    die "${EXIT_PORT}" "TCP ${port} 端口被 systemd socket 单元占用，请用 ss -lntp 排查并停用对应 .socket 服务"
                fi
                ;;
            docker-proxy|rootlesskit|containerd-shim*)
                die "${EXIT_PORT}" "TCP ${port} 端口已被容器占用（${proc}），请用 docker ps 检查并释放宿主机 ${port} 端口"
                ;;
            *)
                die "${EXIT_PORT}" "TCP ${port} 端口被 ${proc} 占用，请先停用：systemctl disable --now ${proc}"
                ;;
        esac
    done

    # UDP 443 用于 HTTP/3 (QUIC)，被占用不影响 HTTPS (TCP 443) 与证书签发，仅作告警
    lines="$(ss -lnup 2>/dev/null | awk '$4 ~ /:443$/ || $3 ~ /:443$/' || true)"
    if [ -n "${lines}" ]; then
        procs="$(extract_ss_procs "${lines}")"
        if [ -n "${procs}" ] && ! printf '%s\n' "${procs}" | grep -qx "caddy"; then
            warn "UDP 443 端口已被 $(printf '%s' "${procs}" | tr '\n' '/') 占用，HTTP/3 (QUIC) 可能无法启用，TCP HTTPS 不受影响"
        fi
    fi
}

check_upstream() {
    local url="${OPT_UPSTREAM}" code
    case "${url}" in
        http://*|https://*) ;;
        *) url="http://${url}" ;;
    esac

    if command -v curl >/dev/null 2>&1; then
        local args=(-sS -m 3 -o /dev/null -w '%{http_code}')
        [[ "${url}" == https://* ]] && args+=(-k)
        code="$(curl "${args[@]}" "${url}" 2>/dev/null || true)"
        if [ -n "${code}" ] && [ "${code}" != "000" ]; then
            ok "上游 ${OPT_UPSTREAM} 响应正常（HTTP ${code}）"
            return 0
        fi
    elif command -v wget >/dev/null 2>&1; then
        local args=(-q --spider -T 3 --tries=1)
        [[ "${url}" == https://* ]] && args+=(--no-check-certificate)
        if wget "${args[@]}" "${url}" 2>/dev/null; then
            ok "上游 ${OPT_UPSTREAM} 连通正常"
            return 0
        fi
    else
        warn "未找到 curl 或 wget，跳过上游连通性检测"
        return 0
    fi
    warn "上游 ${OPT_UPSTREAM} 当前未响应，安装仍将继续，请确认后端服务随后启动"
}

local_ipv4_addrs() {
    local raw="" addr
    if command -v ip >/dev/null 2>&1; then
        raw="$(ip -4 -o addr show scope global 2>/dev/null | awk '{print $4}' | cut -d/ -f1 || true)"
    elif command -v hostname >/dev/null 2>&1; then
        raw="$(hostname -I 2>/dev/null | tr ' ' '\n' || true)"
    fi
    while IFS= read -r addr; do
        is_ipv4 "${addr}" && printf '%s\n' "${addr}"
    done <<< "${raw}"
}

public_ipv4_addr() {
    local probe addr
    has_http_client || return 1
    for probe in "${IP_PROBES[@]}"; do
        addr="$(http_get "${probe}" 4 1 | tr -d '[:space:]' || true)"
        if is_ipv4 "${addr}"; then
            printf '%s\n' "${addr}"
            return 0
        fi
    done
    return 1
}

has_global_ipv6() {
    command -v ip >/dev/null 2>&1 || return 1
    [ -n "$(ip -6 -o addr show scope global 2>/dev/null || true)" ]
}

addrs_overlap() {
    local addr
    while IFS= read -r addr; do
        [ -n "${addr}" ] || continue
        if printf '%s\n' "$2" | grep -qx "${addr}"; then
            return 0
        fi
    done <<< "$1"
    return 1
}

check_dns() {
    local public_v4="" local_v4 resolved_v4 resolved_v6 domain
    if [ "${OPT_SELF_SIGNED}" = "1" ]; then
        log "自签模式，跳过公网域名解析检查"
        return 0
    fi
    if ! command -v getent >/dev/null 2>&1; then
        warn "未找到 getent，跳过域名解析检查"
        return 0
    fi

    public_v4="$(public_ipv4_addr || true)"
    [ -n "${public_v4}" ] || warn "无法探测本机公网 IPv4，仅校验域名是否可解析"
    local_v4="$(local_ipv4_addrs)"

    for domain in "${DOMAINS[@]}"; do
        resolved_v4="$(getent ahostsv4 "${domain}" 2>/dev/null | awk '{print $1}' | sort -u || true)"
        resolved_v6="$(getent ahostsv6 "${domain}" 2>/dev/null | awk '$1 !~ /^::ffff:/ {print $1}' | sort -u || true)"

        if [ -z "${resolved_v4}" ] && [ -z "${resolved_v6}" ]; then
            DNS_ALL_READY=0
            warn "域名 ${domain} 当前无法解析；若尚未添加 DNS 记录或等待生效，Caddy 启动后会在后台自动重试签发"
            continue
        fi

        if [ -n "${resolved_v6}" ] && ! has_global_ipv6; then
            warn "域名 ${domain} 存在 AAAA (IPv6) 记录但本机无全局 IPv6，ACME 校验可能失败，建议删除 AAAA 记录"
        fi

        if [ -z "${resolved_v4}" ]; then
            log "域名 ${domain} 仅解析到 IPv6（$(printf '%s' "${resolved_v6}" | tr '\n' ' ')）"
        elif ! printf '%s\n' "${resolved_v4}" | grep -qvE '^127\.'; then
            warn "域名 ${domain} 在本机解析为回环地址（$(printf '%s' "${resolved_v4}" | tr '\n' ' ')），请检查 /etc/hosts 是否有本地绑定，并确认公网 DNS 已指向本机"
        elif addrs_overlap "${resolved_v4}" "${local_v4}"; then
            ok "域名 ${domain} 已解析到本机网卡 IP"
        elif [ -n "${public_v4}" ] && printf '%s\n' "${resolved_v4}" | grep -qx "${public_v4}"; then
            ok "域名 ${domain} 已解析到本机公网 IP (${public_v4})"
        elif [ -n "${public_v4}" ]; then
            DNS_ALL_READY=0
            warn "域名 ${domain} 解析为 $(printf '%s' "${resolved_v4}" | tr '\n' ' ')，与本机公网 IP ${public_v4} 不一致（若经过 CDN 或准备切流请留意）"
        fi
    done
    log "提示：云服务器还需在安全组放行 TCP 80/443 与 UDP 443"
}

###############################################################################
# 6. Caddy 安装（系统仓库 → 官方源 → 静态二进制兜底）
###############################################################################

# 优先复用当前 caddy.service 正在使用的二进制，其次包管理器路径，再回退到 /usr/local/bin 与 PATH，避免双二进制共存时反复切换
find_working_caddy() {
    local candidate unit_bin="" path_bin=""
    if command -v systemctl >/dev/null 2>&1; then
        unit_bin="$(systemctl show -p ExecStart --value caddy 2>/dev/null | sed -n 's/.*path=\([^ ;]*\).*/\1/p' | head -n 1 || true)"
    fi
    command -v caddy >/dev/null 2>&1 && path_bin="$(command -v caddy)"
    for candidate in "${unit_bin}" "${PKG_BIN}" "${LOCAL_BIN}" "${path_bin}"; do
        [ -n "${candidate}" ] && [ -x "${candidate}" ] || continue
        if "${candidate}" version >/dev/null 2>&1; then
            printf '%s\n' "${candidate}"
            return 0
        fi
    done
    return 1
}

# 执行单级安装并实测二进制可运行（避免架构或 glibc 不兼容的半成品通过）
try_install_step() {
    local label="$1" expected_bin="$2" step_fn="$3"
    log "尝试通过 ${label} 安装 Caddy"
    if ! "${step_fn}"; then
        return 1
    fi
    if [ ! -x "${expected_bin}" ] || ! "${expected_bin}" version >/dev/null 2>&1; then
        warn "${label} 安装后的 caddy 无法正常执行，尝试下一级方案"
        return 1
    fi
    CADDY_BIN="${expected_bin}"
    hash -r || true
    ok "Caddy 安装就绪（$("${CADDY_BIN}" version)）"
    return 0
}

ensure_http_client() {
    has_http_client && return 0
    log "未找到 curl 或 wget，尝试通过包管理器安装 curl"
    case "${PKG_MGR}" in
        apt)     apt_update_once; apt_install curl || true ;;
        dnf|yum) rpm_install curl || true ;;
    esac
    has_http_client || die "${EXIT_INSTALL}" "系统未安装 curl 或 wget，且自动安装失败，请先手动安装其一"
}

# ---- Debian / Ubuntu / 国产 deb 系 ----

apt_update_once() {
    [ "${APT_UPDATED}" = "1" ] && return 0
    export DEBIAN_FRONTEND=noninteractive
    pkg_run apt-get update -qq || warn "apt-get update 存在部分源告警，继续尝试安装"
    APT_UPDATED=1
}

apt_install() {
    DEBIAN_FRONTEND=noninteractive pkg_run apt-get install -y -qq \
        -o Dpkg::Options::=--force-confdef \
        -o Dpkg::Options::=--force-confold "$@"
}

install_apt_system() {
    apt_update_once
    if ! apt-cache show caddy >/dev/null 2>&1; then
        log "系统 apt 源未收录 caddy"
        return 1
    fi
    apt_install caddy
}

remove_apt_official_repo() {
    rm -f "${APT_LIST_FILE}" "${APT_KEYRING}"
    APT_UPDATED=0
}

install_apt_official() {
    local list_body
    apt_update_once
    apt_install ca-certificates gnupg || return 1
    # 老版本 Debian/Ubuntu/UOS 需要 apt-transport-https 才能拉取 https 软件源，新版本内置则忽略
    apt_install apt-transport-https || true
    ensure_http_client

    list_body="$(http_get "${CLOUDSMITH_URL}/debian.deb.txt" 10)" || return 1
    if ! printf '%s\n' "${list_body}" | grep -qE '^[[:space:]]*deb[[:space:]]'; then
        warn "获取到的官方 apt 源内容格式异常，跳过"
        return 1
    fi
    http_download "${CLOUDSMITH_URL}/gpg.key" "${TMP_DIR}/caddy.gpg.key" 0 30 || return 1
    if ! gpg --dearmor --yes -o "${APT_KEYRING}" "${TMP_DIR}/caddy.gpg.key" \
        || ! printf '# Managed by %s\n%s\n' "${MARK}" "${list_body}" > "${APT_LIST_FILE}" \
        || ! chmod 0644 "${APT_KEYRING}" "${APT_LIST_FILE}"; then
        remove_apt_official_repo
        return 1
    fi

    APT_UPDATED=0
    apt_update_once
    if ! apt_install caddy; then
        remove_apt_official_repo
        return 1
    fi
}

# ---- RHEL / Rocky / openEuler / 麒麟等 rpm 系 ----

rpm_install() {
    pkg_run "${PKG_MGR}" install -y --setopt=timeout=20 --setopt=retries=2 "$@"
}

install_rpm_system() {
    rpm_install caddy
}

# 根据系统 glibc 版本选择 COPR 构建目标，避免直接依赖国产系统非标准的 $releasever（如 V10 / 20），
# 同时让 glibc >= 2.34 的现代 EL9/EL10 系统使用 SHA-256 签名的 epel-9 仓库。
detect_copr_chroot() {
    local ver major minor
    ver="$(ldd --version 2>/dev/null | head -n 1 | grep -oE '[0-9]+\.[0-9]+$' || true)"
    if [ -n "${ver}" ]; then
        major="${ver%%.*}"
        minor="${ver#*.}"
        if [ "${major}" -gt 2 ] || { [ "${major}" -eq 2 ] && [ "${minor}" -ge 34 ]; }; then
            echo "epel-9"
            return 0
        fi
    fi
    echo "epel-8"
}

install_rpm_official() {
    local chroot
    chroot="$(detect_copr_chroot)"
    log "选用 COPR ${chroot} 软件源"
    cat > "${YUM_REPO_FILE}" <<EOF || return 1
# Managed by ${MARK}
[caddy-stable]
name=Caddy (COPR @caddy/caddy, ${chroot} build)
baseurl=${COPR_URL}/${chroot}-\$basearch/
type=rpm-md
skip_if_unavailable=True
gpgcheck=1
repo_gpgcheck=0
enabled=1
gpgkey=${COPR_URL}/pubkey.gpg
EOF
    if ! rpm_install caddy; then
        rm -f "${YUM_REPO_FILE}"
        return 1
    fi
}

# ---- 官方静态二进制兜底 ----

# 返回码约定：0=支持并输出架构名；2=国产非主流架构无官方预编译包；1=未知架构
map_binary_arch() {
    case "$1" in
        x86_64|amd64)   echo "amd64" ;;
        aarch64|arm64)  echo "arm64" ;;
        armv7l|armv7)   echo "armv7" ;;
        armv6l|armv6)   echo "armv6" ;;
        armv5l|armv5)   echo "armv5" ;;
        ppc64le)        echo "ppc64le" ;;
        s390x)          echo "s390x" ;;
        riscv64)        echo "riscv64" ;;
        loongarch64|loong64|sw_64|mips64|mips64el) return 2 ;;
        *)              return 1 ;;
    esac
}

install_binary() {
    local machine arch rc=0
    machine="$(uname -m)"
    arch="$(map_binary_arch "${machine}")" || rc=$?
    if [ "${rc}" -eq 2 ]; then
        die "${EXIT_INSTALL}" "${machine} 架构暂无 Caddy 官方预编译包且系统源未收录，请使用 xcaddy 编译放到 ${LOCAL_BIN}：https://caddyserver.com/docs/build"
    elif [ "${rc}" -ne 0 ]; then
        die "${EXIT_INSTALL}" "不支持的 CPU 架构：${machine}"
    fi

    ensure_http_client
    log "下载官方静态二进制 caddy_linux_${arch}"
    http_download "${DOWNLOAD_API}?os=linux&arch=${arch}" "${TMP_DIR}/caddy-bin" 1 300 || return 1
    if ! is_elf "${TMP_DIR}/caddy-bin"; then
        warn "下载文件不是合法的 ELF 可执行文件，可能被网关或防火墙拦截"
        return 1
    fi
    install -d -m 0755 "$(dirname "${LOCAL_BIN}")" || return 1
    if [ ! -f "${LOCAL_BIN}" ] || ! cmp -s "${TMP_DIR}/caddy-bin" "${LOCAL_BIN}"; then
        install -m 0755 "${TMP_DIR}/caddy-bin" "${LOCAL_BIN}.new.$$" || return 1
        mv -f "${LOCAL_BIN}.new.$$" "${LOCAL_BIN}" || { rm -f "${LOCAL_BIN}.new.$$"; return 1; }
        BINARY_UPDATED=1
    fi
}

install_caddy() {
    if [ "${OPT_FORCE}" = "0" ] && CADDY_BIN="$(find_working_caddy)"; then
        ok "检测到可用 Caddy（$("${CADDY_BIN}" version)），跳过安装"
        return 0
    fi

    case "${PKG_MGR}" in
        apt)
            try_install_step "系统 apt 源" "${PKG_BIN}" install_apt_system && return 0
            try_install_step "Caddy 官方 apt 源" "${PKG_BIN}" install_apt_official && return 0
            ;;
        dnf|yum)
            try_install_step "系统 ${PKG_MGR} 仓库" "${PKG_BIN}" install_rpm_system && return 0
            try_install_step "Caddy 官方 COPR 源" "${PKG_BIN}" install_rpm_official && return 0
            ;;
        *)
            log "未检测到 apt / dnf / yum，直接使用静态二进制安装"
            ;;
    esac

    try_install_step "官方下载服务" "${LOCAL_BIN}" install_binary && return 0
    die "${EXIT_INSTALL}" "Caddy 安装失败：软件源与官方下载服务均不可达。可在有网机器下载对应架构二进制放到 ${LOCAL_BIN} 后重试"
}

###############################################################################
# 7. 系统用户、systemd 服务单元、Caddyfile、防火墙与 SELinux
###############################################################################

nologin_shell() {
    local candidate
    for candidate in /usr/sbin/nologin /sbin/nologin /bin/false; do
        if [ -x "${candidate}" ]; then
            echo "${candidate}"
            return 0
        fi
    done
    echo "/bin/false"
}

ensure_state_dir() {
    local shell_path
    if ! getent group caddy >/dev/null 2>&1; then
        groupadd --system caddy 2>/dev/null || groupadd -r caddy \
            || die "${EXIT_SERVICE}" "创建 caddy 系统组失败"
    fi
    if ! id caddy >/dev/null 2>&1; then
        shell_path="$(nologin_shell)"
        useradd --system --gid caddy --home-dir "${CADDY_HOME}" --create-home \
            --shell "${shell_path}" --comment "Caddy web server" caddy 2>/dev/null \
            || useradd -r -g caddy -d "${CADDY_HOME}" -m -s "${shell_path}" -c "Caddy web server" caddy \
            || die "${EXIT_SERVICE}" "创建 caddy 系统用户失败"
    fi
    install -d -o caddy -g caddy -m 0750 "${CADDY_HOME}"
}

is_managed_file() {
    [ -f "$1" ] && grep -Fq "${MARK}" "$1"
}

unit_is_managed() {
    [ -f "${UNIT_FILE}" ] && head -n 1 "${UNIT_FILE}" | grep -Fq "${MARK}"
}

has_package_unit() {
    [ -f /usr/lib/systemd/system/caddy.service ] || [ -f /lib/systemd/system/caddy.service ]
}

write_service_unit() {
    local rendered="${TMP_DIR}/caddy.service"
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
ExecReload=${CADDY_BIN} reload --config ${CADDYFILE} --force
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
    if [ -f "${UNIT_FILE}" ] && cmp -s "${rendered}" "${UNIT_FILE}"; then
        return 0
    fi
    install -m 0644 "${rendered}" "${UNIT_FILE}"
    UNIT_CHANGED=1
    log "已写入服务单元 ${UNIT_FILE}"
}

# 当使用包管理器安装的 /usr/bin/caddy 且系统自带官方 unit 时，清理脚本自建 unit 避免遮蔽；
# 其余情况（/usr/local/bin/caddy 或手工放置的无包二进制）均由脚本生成服务单元。
sync_service_unit() {
    if [ "${CADDY_BIN}" = "${PKG_BIN}" ] && has_package_unit; then
        if unit_is_managed; then
            rm -f "${UNIT_FILE}"
            UNIT_CHANGED=1
            log "已移除自建服务单元，改用软件包自带的 caddy.service"
        fi
    else
        write_service_unit
    fi
}

backup_file() {
    local src="$1" base stamp dst backups=() count i
    [ -f "${src}" ] || return 0
    base="$(basename "${src}")"
    stamp="$(date +%Y%m%d%H%M%S)"
    dst="${BACKUP_DIR}/${base}.${stamp}"
    if [ -e "${dst}" ]; then
        dst="${dst}.$$"
    fi
    cp -p "${src}" "${dst}"
    if ! head -n 1 "${src}" | grep -Fq "${MARK}"; then
        warn "检测到原有非本脚本生成的 ${src}，已备份至 ${dst}"
    else
        log "已备份原配置至 ${dst}"
    fi

    # 同名配置按时间升序仅保留最近 5 份备份
    shopt -s nullglob
    backups=("${BACKUP_DIR}/${base}".*)
    shopt -u nullglob
    count="${#backups[@]}"
    if [ "${count}" -gt 5 ]; then
        for ((i = 0; i < count - 5; i++)); do
            rm -f "${backups[i]}"
        done
    fi
}

# 读取站点配置文件中声明的域名列表（逐行输出）
extract_site_domains() {
    local file="$1" header
    header="$(sed -n 's/^# 站点:[[:space:]]*//p' "${file}" | head -n 1 || true)"
    if [ -z "${header}" ]; then
        header="$(awk '/^[[:space:]]*[^#[:space:]].*\{[[:space:]]*$/ { sub(/\{.*/, ""); print; exit }' "${file}" 2>/dev/null || true)"
    fi
    printf '%s' "${header}" | tr '[:space:],' '\n' | sed '/^$/d'
}

# 检查目标域名是否已在其他站点文件中声明；完全重排则记入 SUPERSEDED_FILES，部分重叠则报错避免冲突
check_site_conflicts() {
    local file existing_domains=() d nd overlap_domains=() unmatched=0
    SUPERSEDED_FILES=()
    [ -d "${CONF_DIR}" ] || return 0

    shopt -s nullglob
    for file in "${CONF_DIR}"/*.caddy; do
        [ "${file}" = "${SITE_FILE}" ] && continue
        existing_domains=()
        while IFS= read -r d; do
            [ -n "${d}" ] && existing_domains+=("$(to_lower "${d}")")
        done < <(extract_site_domains "${file}")
        [ "${#existing_domains[@]}" -gt 0 ] || continue

        overlap_domains=()
        unmatched=0
        for d in "${existing_domains[@]}"; do
            local found=0
            for nd in "${DOMAINS[@]}"; do
                if [ "${d}" = "${nd}" ]; then
                    found=1
                    break
                fi
            done
            if [ "${found}" = "1" ]; then
                overlap_domains+=("${d}")
            else
                unmatched=1
            fi
        done

        if [ "${#overlap_domains[@]}" -gt 0 ]; then
            if [ "${unmatched}" -eq 0 ]; then
                SUPERSEDED_FILES+=("${file}")
            else
                die "${EXIT_CONFIG}" "域名 ${overlap_domains[*]} 已存在于 ${file}（该文件还包含其他域名）；请先更新原站点或执行 sudo ./https.sh --remove ${overlap_domains[0]} 后再添加"
            fi
        fi
    done
    shopt -u nullglob
}

apply_caddyfile() {
    local rendered_site="${TMP_DIR}/site.caddy" rendered_main="${TMP_DIR}/Caddyfile.real"
    local stage_dir="${TMP_DIR}/stage" stage_conf="${TMP_DIR}/stage/conf.d"
    local site_changed=0 main_changed=0 file skip sup

    check_site_conflicts
    render_main_caddyfile "${rendered_main}" "${CONF_DIR}/*.caddy"

    if [ ! -f "${SITE_FILE}" ] || ! cmp -s "${rendered_site}" "${SITE_FILE}"; then
        site_changed=1
    fi
    if [ ! -f "${CADDYFILE}" ] || ! cmp -s "${rendered_main}" "${CADDYFILE}"; then
        main_changed=1
    fi
    if [ "${site_changed}" = "0" ] && [ "${main_changed}" = "0" ] && [ "${#SUPERSEDED_FILES[@]}" -eq 0 ]; then
        log "站点配置与主配置均无变化，跳过写入"
        return 0
    fi

    # 在临时目录拼装完整多站点配置并通过 caddy validate 校验，失败时不改动线上 /etc/caddy
    rm -rf "${stage_dir}"
    mkdir -p "${stage_conf}"
    if [ -d "${CONF_DIR}" ]; then
        shopt -s nullglob
        for file in "${CONF_DIR}"/*.caddy; do
            skip=0
            for sup in "${SUPERSEDED_FILES[@]+"${SUPERSEDED_FILES[@]}"}"; do
                [ "${file}" = "${sup}" ] && skip=1 && break
            done
            [ "${skip}" = "1" ] || cp -p "${file}" "${stage_conf}/"
        done
        shopt -u nullglob
    fi
    cp -p "${rendered_site}" "${stage_conf}/$(basename "${SITE_FILE}")"
    render_main_caddyfile "${stage_dir}/Caddyfile" "${stage_conf}/*.caddy"

    if ! "${CADDY_BIN}" validate --config "${stage_dir}/Caddyfile" --adapter caddyfile; then
        die "${EXIT_CONFIG}" "Caddyfile 语法校验失败，原配置未作修改"
    fi

    install -d -m 0755 /etc/caddy "${CONF_DIR}"
    install -d -m 0700 "${BACKUP_DIR}"

    for sup in "${SUPERSEDED_FILES[@]+"${SUPERSEDED_FILES[@]}"}"; do
        backup_file "${sup}"
        rm -f "${sup}"
        log "已合并并移除旧站点文件 ${sup}"
    done
    if [ "${site_changed}" = "1" ]; then
        backup_file "${SITE_FILE}"
        install -m 0644 "${rendered_site}" "${SITE_FILE}"
        ok "已写入站点配置 ${SITE_FILE}"
    fi
    if [ "${main_changed}" = "1" ]; then
        backup_file "${CADDYFILE}"
        install -m 0644 "${rendered_main}" "${CADDYFILE}"
        ok "已更新主配置 ${CADDYFILE}"
    fi
    CONFIG_CHANGED=1
}

open_firewall() {
    if [ "${OPT_NO_FIREWALL}" = "1" ]; then
        log "已指定 --no-firewall，跳过防火墙配置"
        return 0
    fi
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
    if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q 'Status: active'; then
        if ufw allow 80/tcp >/dev/null 2>&1 \
            && ufw allow 443/tcp >/dev/null 2>&1 \
            && ufw allow 443/udp >/dev/null 2>&1; then
            ok "ufw 已放行 TCP 80/443 与 UDP 443 (HTTP/3)"
        else
            warn "ufw 放行 80/443 失败，请手动检查防火墙规则"
        fi
        return 0
    fi
    log "未检测到启用中的 firewalld / ufw（若有自建 iptables/nftables 或云安全组，请确保放行 80/443）"
}

# 修复 SELinux 文件上下文，并确保 httpd_t 域被允许连接本地上游端口（否则 RHEL 系 RPM 包反代会报 502）
configure_selinux() {
    local mode
    command -v getenforce >/dev/null 2>&1 || return 0
    mode="$(getenforce 2>/dev/null || true)"
    [ -n "${mode}" ] && [ "${mode}" != "Disabled" ] || return 0

    if command -v restorecon >/dev/null 2>&1; then
        restorecon -R /etc/caddy "${CADDY_HOME}" >/dev/null 2>&1 || true
    fi
    if [ "${mode}" = "Enforcing" ] && command -v getsebool >/dev/null 2>&1 && command -v setsebool >/dev/null 2>&1; then
        if getsebool httpd_can_network_connect 2>/dev/null | grep -q 'off$'; then
            log "SELinux 处于 Enforcing，正在开启 httpd_can_network_connect 以允许反代连接上游"
            setsebool -P httpd_can_network_connect 1 >/dev/null 2>&1 \
                || warn "开启 httpd_can_network_connect 失败，若访问出现 502 请手动执行：setsebool -P httpd_can_network_connect 1"
        fi
    fi
}

start_or_reload_service() {
    systemctl daemon-reload
    if ! systemctl enable caddy >/dev/null 2>&1; then
        warn "systemctl enable caddy 失败，系统重启后可能不会自动拉起"
    fi

    if ! systemctl is-active --quiet caddy; then
        systemctl restart caddy || die "${EXIT_SERVICE}" "Caddy 启动失败，请执行排查：journalctl -u caddy -n 50"
        ok "Caddy 服务已启动"
    elif [ "${UNIT_CHANGED}" = "1" ] || [ "${BINARY_UPDATED}" = "1" ]; then
        systemctl restart caddy || die "${EXIT_SERVICE}" "Caddy 重启失败，请执行排查：journalctl -u caddy -n 50"
        ok "服务单元或程序二进制已更新，Caddy 已重启"
    elif [ "${CONFIG_CHANGED}" = "1" ] || [ "${OPT_FORCE}" = "1" ]; then
        systemctl reload caddy || die "${EXIT_SERVICE}" "Caddy reload 失败，请执行排查：journalctl -u caddy -n 50"
        ok "Caddy 配置已热加载 (reload)"
    else
        ok "配置与服务单元均未变化，Caddy 保持运行"
    fi

    if [ -x "${PKG_BIN}" ] && [ -x "${LOCAL_BIN}" ]; then
        warn "系统同时存在 ${PKG_BIN} 与 ${LOCAL_BIN}，当前服务使用 ${CADDY_BIN}"
    fi
}

###############################################################################
# 8. 证书验证与结果汇总
###############################################################################

# 动态定位实际生效的 Caddy 数据目录（系统包可能设 XDG_DATA_HOME=/var/lib，自建/Cloudsmith 默认在 .local/share/caddy）
detect_caddy_data_dir() {
    if systemctl cat caddy 2>/dev/null | grep -q 'XDG_DATA_HOME=/var/lib'; then
        echo "${CADDY_HOME}"
    elif [ -d "${CADDY_HOME}/certificates" ] || [ -d "${CADDY_HOME}/pki" ]; then
        if [ ! -d "${CADDY_HOME}/.local/share/caddy" ]; then
            echo "${CADDY_HOME}"
            return 0
        fi
        echo "${CADDY_HOME}/.local/share/caddy"
    else
        echo "${CADDY_HOME}/.local/share/caddy"
    fi
}

probe_https_code() {
    local host="$1" timeout="${2:-5}"
    local args=(-sS -m "${timeout}" -o /dev/null -w '%{http_code}')
    if is_ipv4 "${host}"; then
        args+=(--connect-to "${host}:443:127.0.0.1:443")
    else
        args+=(--resolve "${host}:443:127.0.0.1")
    fi
    if [ "${OPT_SELF_SIGNED}" = "1" ] || [ "${OPT_STAGING}" = "1" ]; then
        args+=(-k)
    fi
    curl "${args[@]}" "https://${host}/" 2>/dev/null || true
}

probe_http_code() {
    local host="$1"
    local args=(-sS -m 5 -o /dev/null -w '%{http_code}')
    if is_ipv4 "${host}"; then
        args+=(--connect-to "${host}:80:127.0.0.1:80")
    else
        args+=(--resolve "${host}:80:127.0.0.1")
    fi
    curl "${args[@]}" "http://${host}/" 2>/dev/null || true
}

wait_https_until() {
    local host="$1" deadline="$2" code
    while :; do
        code="$(probe_https_code "${host}" 5)"
        if [ -n "${code}" ] && [ "${code}" != "000" ]; then
            printf '%s\n' "${code}"
            return 0
        fi
        [ "${SECONDS}" -lt "${deadline}" ] || return 1
        sleep 3
    done
}

show_cert_summary() {
    local host="$1" info
    command -v openssl >/dev/null 2>&1 || return 0
    local sni_args=()
    if is_ipv4 "${host}"; then
        sni_args=(-connect "${host}:443")
    else
        sni_args=(-connect 127.0.0.1:443 -servername "${host}")
    fi
    info="$(echo | openssl s_client "${sni_args[@]}" 2>/dev/null \
        | openssl x509 -noout -issuer -dates 2>/dev/null || true)"
    if [ -z "${info}" ] && is_ipv4 "${host}"; then
        info="$(echo | openssl s_client -connect 127.0.0.1:443 2>/dev/null \
            | openssl x509 -noout -issuer -dates 2>/dev/null || true)"
    fi
    [ -n "${info}" ] && printf '%s\n' "${info}" | sed 's/^/    /'
}

show_recent_errors() {
    journalctl -u caddy -n 200 --no-pager 2>/dev/null \
        | grep -E '"level":"error"|[[:space:]]ERROR[[:space:]]|acme|obtain' \
        | tail -n 6 | sed 's/^/    /' || true
}

# 验证所有站点 HTTPS 握手与 HTTP 跳转；返回 0 表示全部就绪，非 0 表示仍有证书未签出
verify_sites() {
    local domain code redirect deadline timeout_sec all_ok=1
    if ! systemctl is-active --quiet caddy; then
        journalctl -u caddy -n 30 --no-pager 2>/dev/null || true
        die "${EXIT_SERVICE}" "caddy 服务未处于运行状态"
    fi
    if ! command -v curl >/dev/null 2>&1; then
        warn "未找到 curl，跳过本地 HTTPS 握手与跳转验证"
        return 0
    fi

    # 所有域名共享总超时上限（避免多域名在网络不通时 N 倍累加等待）；DNS 未就绪时缩短探测时间
    timeout_sec="${WAIT_TIMEOUT}"
    if [ "${OPT_SELF_SIGNED}" = "0" ] && [ "${DNS_ALL_READY}" = "0" ] && [ "${timeout_sec}" -gt 15 ]; then
        timeout_sec=15
        log "由于部分域名解析尚未指向本机，证书探测等待缩短为 ${timeout_sec} 秒"
    else
        log "等待证书就绪并验证 HTTPS 访问（总计最多等待 ${timeout_sec} 秒）"
    fi
    deadline=$((SECONDS + timeout_sec))

    for domain in "${DOMAINS[@]}"; do
        code="$(wait_https_until "${domain}" "${deadline}" || true)"
        if [ -n "${code}" ]; then
            ok "https://${domain}/ → HTTP ${code}"
        else
            all_ok=0
            warn "https://${domain}/ 证书尚未就绪，最近的相关日志如下（可用 journalctl -u caddy -f 持续观察）："
            show_recent_errors
        fi

        redirect="$(probe_http_code "${domain}")"
        case "${redirect}" in
            301|308) ok "http://${domain}/ → HTTP ${redirect}（自动跳转 HTTPS）" ;;
            *)       warn "http://${domain}/ 未返回 301/308 跳转（实际：${redirect:-无响应}）" ;;
        esac
        show_cert_summary "${domain}"
    done

    [ "${all_ok}" -eq 1 ]
}

print_summary() {
    local domain data_dir
    data_dir="$(detect_caddy_data_dir)"
    echo
    log "部署摘要"
    echo "    访问地址："
    for domain in "${DOMAINS[@]}"; do
        echo "      https://${domain}"
    done
    echo "    站点配置：${SITE_FILE}"
    echo "    主配置：  ${CADDYFILE}（已自动引入 ${CONF_DIR}/*.caddy）"
    echo "    运行程序：${CADDY_BIN}（$("${CADDY_BIN}" version | awk '{print $1}')）"
    echo "    数据目录：${data_dir}"
    echo "    站点管理：sudo ./https.sh --list / sudo ./https.sh --remove <域名>"
    echo "    服务管理：systemctl status caddy / systemctl reload caddy"
    echo "    实时日志：journalctl -u caddy -f"
    if [ "${OPT_SELF_SIGNED}" = "1" ]; then
        echo "    自签根证书：${data_dir}/pki/authorities/local/root.crt"
        echo "    提示：客户端导入上述 root.crt 并设为信任后即可消除浏览器告警"
    fi
    if [ "${OPT_STAGING}" = "1" ]; then
        echo "    注意：当前站点使用 Let's Encrypt 测试 CA，浏览器不会信任；确认链路正常后去掉 --staging 重跑即可切换正式证书"
    fi
}

do_list_sites() {
    local file sites_line upstream_line mode count=0
    if [ ! -d "${CONF_DIR}" ]; then
        log "当前尚未配置任何站点（${CONF_DIR} 不存在）"
        return 0
    fi
    shopt -s nullglob
    for file in "${CONF_DIR}"/*.caddy; do
        count=$((count + 1))
        sites_line="$(sed -n 's/^# 站点:[[:space:]]*//p' "${file}" | head -n 1 || true)"
        [ -n "${sites_line}" ] || sites_line="$(extract_site_domains "${file}" | tr '\n' ' ')"
        upstream_line="$(sed -n 's/^# 上游:[[:space:]]*//p' "${file}" | head -n 1 || true)"
        if grep -q 'tls internal' "${file}"; then
            mode="自签"
        elif grep -q "${STAGING_CA}" "${file}"; then
            mode="测试CA"
        else
            mode="正式HTTPS"
        fi
        printf '  %d. %s  →  %s  [%s]  (%s)\n' "${count}" "${sites_line}" "${upstream_line:-未知}" "${mode}" "$(basename "${file}")"
    done
    shopt -u nullglob
    if [ "${count}" -eq 0 ]; then
        log "当前尚未配置任何站点"
    else
        log "共 ${count} 个站点（配置目录：${CONF_DIR}）"
    fi
}

do_remove_site() {
    local file target="" d stage_dir="${TMP_DIR}/stage" stage_conf="${TMP_DIR}/stage/conf.d"
    if [ ! -d "${CONF_DIR}" ]; then
        die "${EXIT_USAGE}" "未找到任何站点配置目录（${CONF_DIR}）"
    fi
    if [ -f "${CONF_DIR}/${OPT_REMOVE}.caddy" ]; then
        target="${CONF_DIR}/${OPT_REMOVE}.caddy"
    else
        shopt -s nullglob
        for file in "${CONF_DIR}"/*.caddy; do
            while IFS= read -r d; do
                if [ "$(to_lower "${d}")" = "${OPT_REMOVE}" ]; then
                    target="${file}"
                    break 2
                fi
            done < <(extract_site_domains "${file}")
        done
        shopt -u nullglob
    fi
    [ -n "${target}" ] || die "${EXIT_USAGE}" "未找到域名 ${OPT_REMOVE} 对应的站点配置（可用 sudo ./https.sh --list 查看）"

    if CADDY_BIN="$(find_working_caddy)"; then
        mkdir -p "${stage_conf}"
        shopt -s nullglob
        for file in "${CONF_DIR}"/*.caddy; do
            [ "${file}" = "${target}" ] || cp -p "${file}" "${stage_conf}/"
        done
        shopt -u nullglob
        render_main_caddyfile "${stage_dir}/Caddyfile" "${stage_conf}/*.caddy"
        if ! "${CADDY_BIN}" validate --config "${stage_dir}/Caddyfile" --adapter caddyfile; then
            die "${EXIT_CONFIG}" "移除后的配置校验失败，未做修改"
        fi
    fi

    install -d -m 0700 "${BACKUP_DIR}"
    backup_file "${target}"
    rm -f "${target}"
    ok "已删除站点配置 ${target}"

    if systemctl is-active --quiet caddy 2>/dev/null; then
        systemctl reload caddy || die "${EXIT_SERVICE}" "Caddy reload 失败，请执行排查：journalctl -u caddy -n 50"
        ok "Caddy 配置已热加载"
    fi
}

###############################################################################
# 9. 彻底卸载
###############################################################################

remove_installed_package() {
    if command -v dpkg >/dev/null 2>&1 && dpkg -s caddy >/dev/null 2>&1; then
        log "卸载 apt 安装的 caddy 软件包"
        DEBIAN_FRONTEND=noninteractive pkg_run apt-get purge -y -qq caddy \
            || warn "apt-get purge caddy 失败，请手动执行：apt purge caddy"
        DEBIAN_FRONTEND=noninteractive pkg_run apt-get autoremove -y -qq || true
        return 0
    fi
    if command -v rpm >/dev/null 2>&1 && rpm -q caddy >/dev/null 2>&1; then
        log "卸载 rpm 安装的 caddy 软件包"
        if [ "${PKG_MGR}" = "dnf" ] || [ "${PKG_MGR}" = "yum" ]; then
            pkg_run "${PKG_MGR}" remove -y caddy \
                || warn "${PKG_MGR} remove caddy 失败，请手动执行：${PKG_MGR} remove caddy"
        else
            rpm -e caddy || warn "rpm -e caddy 失败，请手动执行：rpm -e caddy"
        fi
    fi
}

remove_managed_repos() {
    if is_managed_file "${YUM_REPO_FILE}"; then
        rm -f "${YUM_REPO_FILE}"
        log "已删除软件源 ${YUM_REPO_FILE}"
    fi
    if is_managed_file "${APT_LIST_FILE}"; then
        rm -f "${APT_LIST_FILE}" "${APT_KEYRING}"
        log "已删除软件源 ${APT_LIST_FILE}"
    fi
}

report_leftovers() {
    local path leftover=0
    for path in "${LOCAL_BIN}" "${PKG_BIN}" "${UNIT_FILE}" /etc/caddy "${CADDY_HOME}" \
        "${YUM_REPO_FILE}" "${APT_LIST_FILE}" "${APT_KEYRING}"; do
        if [ -e "${path}" ]; then
            warn "残留路径：${path}"
            leftover=1
        fi
    done
    if id caddy >/dev/null 2>&1; then
        warn "残留系统用户：caddy"
        leftover=1
    fi
    return "${leftover}"
}

do_uninstall() {
    log "停止并禁用 caddy 相关服务"
    systemctl disable --now caddy caddy-api caddy.socket >/dev/null 2>&1 || true

    remove_installed_package

    if [ -e "${LOCAL_BIN}" ]; then
        log "删除静态二进制 ${LOCAL_BIN}"
        rm -f "${LOCAL_BIN}"
    fi
    if unit_is_managed; then
        log "删除自建服务单元 ${UNIT_FILE}"
        rm -f "${UNIT_FILE}"
    fi
    rm -rf /etc/systemd/system/caddy.service.d /etc/systemd/system/caddy-api.service.d
    systemctl daemon-reload
    systemctl reset-failed caddy caddy-api caddy.socket >/dev/null 2>&1 || true

    log "清理配置与证书目录：/etc/caddy、${CADDY_HOME}"
    rm -rf /etc/caddy "${CADDY_HOME}"
    remove_managed_repos

    if id caddy >/dev/null 2>&1; then
        userdel caddy >/dev/null 2>&1 || warn "删除 caddy 用户失败，请手动执行：userdel caddy"
    fi
    if getent group caddy >/dev/null 2>&1; then
        groupdel caddy >/dev/null 2>&1 || true
    fi
    hash -r || true

    if command -v caddy >/dev/null 2>&1; then
        warn "PATH 中仍存在其他位置的 caddy：$(command -v caddy)，请按需手动清理"
    fi
    if report_leftovers; then
        ok "卸载完成，已清理干净"
    else
        warn "卸载结束，但存在上述未清理项"
    fi
    log "说明：防火墙已放行的 80/443 规则与云安全组未作改动，避免影响本机其他服务"
}

###############################################################################
# 10. 主入口
###############################################################################

main() {
    parse_args "$@"
    validate_args

    TMP_DIR="$(mktemp -d)"
    trap cleanup EXIT

    if [ "${OPT_LIST}" = "1" ]; then
        do_list_sites
        return 0
    fi
    if [ -n "${OPT_REMOVE}" ]; then
        check_environment
        do_remove_site
        return 0
    fi
    if [ "${OPT_UNINSTALL}" = "1" ]; then
        check_environment
        do_uninstall
        return 0
    fi

    render_site_caddyfile "${TMP_DIR}/site.caddy"

    check_environment
    log "系统：${OS_NAME} | 架构：$(uname -m) | 包管理器：${PKG_MGR}"

    check_ports
    check_upstream
    check_dns

    install_caddy
    apply_caddyfile
    sync_service_unit
    ensure_state_dir

    # 必须先放行防火墙并配置好 SELinux 权限，再启动/重载服务，否则首次连接与签发会被拦截
    open_firewall
    configure_selinux
    start_or_reload_service

    if verify_sites; then
        print_summary
    else
        print_summary
        die "${EXIT_SERVICE}" "部分域名证书尚未签发完成，Caddy 已在后台继续自动重试；请检查 DNS 解析与 80/443 安全组策略"
    fi
}

# 支持被 source 加载以便单独对内部函数做单元测试
if [ "${BASH_SOURCE[0]}" = "$0" ]; then
    main "$@"
fi
