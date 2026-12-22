#!/bin/sh
# ==============================================================================
# Redis 离线交互式一键安装 / 参数配置 / 卸载脚本 (跨 Linux 发行版, POSIX sh)
# 特点:
#   - 零网络请求，支持本地离线 .rpm / .deb / .apk 依赖包兜底
#   - 兼容各类 Linux (Debian/Ubuntu/CentOS/RHEL/Rocky/openEuler/Kylin/SUSE/Alpine)
#   - 支持交互式菜单：安装（逐步确认参数）、在线改配（备份+自动回滚）、卸载、状态查看
#   - 同时保留命令行参数模式，支持脚本化调用
# ==============================================================================

set -eu

# Defaults
DEFAULT_PORT="6379"
DEFAULT_BIND="0.0.0.0"
DEFAULT_MAXMEMORY_POLICY="noeviction"
DEFAULT_PERSISTENCE="hybrid"

REDIS_USER="redis"
REDIS_GROUP="redis"
PREFIX="/usr/local"
CONF_DIR="/etc/redis"
CONF_FILE="/etc/redis/redis.conf"
DATA_DIR="/var/lib/redis"
LOG_DIR="/var/log/redis"
LOG_FILE="/var/log/redis/redis.log"
INFO_FILE="/etc/redis/redis-install-info.txt"
SYSCTL_FILE="/etc/sysctl.d/99-redis.conf"

# Control characters for safe POSIX validation (zero raw CR bytes in source)
CTRL_CR="$(printf '\r')"
CTRL_TAB="$(printf '\t')"
CTRL_NL='
'

# Runtime state
ACTION=""
EXPLICIT_ACTION="no"
AUTO_YES="no"
HAS_INSTALL_PARAM="no"

PORT="$DEFAULT_PORT"
BIND_ADDR="$DEFAULT_BIND"
PASSWORD=""
PASSWORD_GENERATED="no"
CLI_PASSWORD_SET="no"
MAXMEMORY=""
MAXMEMORY_POLICY="$DEFAULT_MAXMEMORY_POLICY"
PERSISTENCE="$DEFAULT_PERSISTENCE"
TARBALL=""
PKGS_DIR=""

SCRIPT_DIR="$(cd -- "$(dirname -- "$0")" && pwd)"
BUILD_TMP=""
RUN_DIR="/run/redis"
PID_FILE="/run/redis/redis.pid"
INIT_MODE="direct"
ALLOCATOR="jemalloc"
OPT_FLAG=""
MALLOC_FLAG=""
CC_BIN="gcc"
OS_PRETTY="Unknown Linux"
TCP_BACKLOG="511"
PING_HOST="127.0.0.1"
PROMPT_REPLY=""
SVC_START=""
SVC_STOP=""
SVC_RESTART=""
SVC_STATUS=""
FW_HINTS=""

cleanup() {
    if [ -n "$BUILD_TMP" ] && [ -d "$BUILD_TMP" ]; then
        rm -rf "$BUILD_TMP"
    fi
}
trap cleanup EXIT INT TERM

log_info() {
    printf '[INFO] %s\n' "$*"
}

log_warn() {
    printf '[WARN] %s\n' "$*" >&2
}

log_err() {
    printf '[ERROR] %s\n' "$*" >&2
}

die() {
    log_err "$*"
    exit 1
}

usage() {
    cat <<EOF
用法: sudo sh $(basename -- "$0") [操作] [参数]

Redis 离线交互式管理脚本（安装 / 参数配置 / 卸载 / 状态查看）。
全程零网络请求，需要 root 权限运行。不带操作参数时将进入交互式主菜单。

操作选项:
  --install                 直接进入安装流程（未指定 -y 时仍会交互式确认参数）
  --configure               直接进入交互式参数配置菜单
  --uninstall               直接进入交互式卸载流程
  --status                  查看当前 Redis 状态与安装信息

参数选项:
  --port <port>             监听端口（默认: 6379，范围: 1-65535）
  --bind <addr>             绑定地址（默认: 0.0.0.0）
  --password <pass>         访问密码（默认: 自动生成 24 位随机大小写字母+数字）
  --maxmemory <size>        最大内存限制（如 512mb、2gb，默认: 不限制）
  --maxmemory-policy <pol>  内存淘汰策略（默认: noeviction）
  --persistence <mode>      持久化模式: hybrid | rdb | none（默认: hybrid）
  --tarball <path>          Redis 源码包路径（默认: ./redis-stable.tar.gz）
  --pkgs-dir <dir>          离线依赖包目录（.rpm/.deb/.apk；默认检查 ./offline_pkgs ./pkgs ./deps）
  -y, --yes                 非交互确认模式（使用当前默认值或命令行参数）
  -h, --help                显示本帮助信息并退出

示例:
  sudo sh $(basename -- "$0")
  sudo sh $(basename -- "$0") --install
  sudo sh $(basename -- "$0") --install --port 6380 --bind 127.0.0.1 -y
  sudo sh $(basename -- "$0") --configure
  sudo sh $(basename -- "$0") --uninstall
EOF
}

# ==============================================================================
# POSIX-safe interactive prompt helpers
# ==============================================================================

prompt_read() {
    _pr_msg="$1"
    printf '%s' "$_pr_msg"
    if IFS= read -r PROMPT_REPLY; then
        PROMPT_REPLY="$(printf '%s' "$PROMPT_REPLY" | tr -d '\r')"
        return 0
    fi
    printf '\n'
    PROMPT_REPLY=""
    return 1
}

prompt_yes_no() {
    _pyn_msg="$1"
    _pyn_def="$2"
    while :; do
        if ! prompt_read "$_pyn_msg"; then
            # EOF: safe default No
            return 1
        fi
        case "$PROMPT_REPLY" in
            '')
                [ "$_pyn_def" = "y" ] && return 0 || return 1
                ;;
            y|Y|yes|YES|Yes)
                return 0
                ;;
            n|N|no|NO|No)
                return 1
                ;;
            *)
                printf '请输入 y 或 n。\n'
                ;;
        esac
    done
}

pause_enter() {
    if [ -t 0 ]; then
        printf '\n按回车键返回主菜单...'
        IFS= read -r _dummy || true
    fi
}

# ==============================================================================
# Validation helpers
# ==============================================================================

is_valid_port() {
    _vp="$1"
    case "$_vp" in
        ''|*[!0-9]*) return 1 ;;
    esac
    [ "$_vp" -ge 1 ] && [ "$_vp" -le 65535 ]
}

is_valid_bind() {
    _vb="$1"
    [ -n "$_vb" ] || return 1
    case "$_vb" in
        *'"'*|*"'"*|*"$CTRL_NL"*|*"$CTRL_CR"*) return 1 ;;
    esac
    return 0
}

is_valid_password() {
    _vpwd="$1"
    [ -n "$_vpwd" ] || return 1
    case "$_vpwd" in
        *' '*|*"$CTRL_TAB"*|*'"'*|*"'"*|*'\'*|*"$CTRL_NL"*|*"$CTRL_CR"*) return 1 ;;
    esac
    return 0
}

is_valid_maxmemory() {
    _vm="$1"
    [ -z "$_vm" ] && return 0
    case "$_vm" in
        *' '*|*"$CTRL_TAB"*|*'"'*|*"'"*|*'\'*|*"$CTRL_NL"*|*"$CTRL_CR"*) return 1 ;;
    esac
    return 0
}

is_valid_policy() {
    case "$1" in
        noeviction|allkeys-lru|volatile-lru|allkeys-lfu|volatile-lfu|allkeys-random|volatile-random|volatile-ttl)
            return 0
            ;;
        *)
            return 1
            ;;
    esac
}

is_valid_persistence() {
    case "$1" in
        hybrid|rdb|none) return 0 ;;
        *) return 1 ;;
    esac
}

persistence_label() {
    case "$1" in
        hybrid) printf 'RDB + AOF 混合持久化 (hybrid)' ;;
        rdb)    printf '仅 RDB 快照 (rdb)' ;;
        none)   printf '关闭持久化 / 纯缓存 (none)' ;;
        *)      printf '%s' "$1" ;;
    esac
}

# ==============================================================================
# Argument parsing
# ==============================================================================

set_action() {
    _sa="$1"
    if [ "$EXPLICIT_ACTION" = "yes" ] && [ "$ACTION" != "$_sa" ]; then
        die "不能同时指定多个操作选项（已指定 --${ACTION}，又收到 --${_sa}）。"
    fi
    ACTION="$_sa"
    EXPLICIT_ACTION="yes"
}

parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --install)
                set_action "install"
                shift
                ;;
            --configure)
                set_action "configure"
                shift
                ;;
            --uninstall)
                set_action "uninstall"
                shift
                ;;
            --status)
                set_action "status"
                shift
                ;;
            --port)
                [ "$#" -ge 2 ] || die "--port 缺少参数值"
                PORT="$2"
                HAS_INSTALL_PARAM="yes"
                shift 2
                ;;
            --port=*)
                PORT="${1#--port=}"
                HAS_INSTALL_PARAM="yes"
                shift
                ;;
            --bind)
                [ "$#" -ge 2 ] || die "--bind 缺少参数值"
                BIND_ADDR="$2"
                HAS_INSTALL_PARAM="yes"
                shift 2
                ;;
            --bind=*)
                BIND_ADDR="${1#--bind=}"
                HAS_INSTALL_PARAM="yes"
                shift
                ;;
            --password)
                [ "$#" -ge 2 ] || die "--password 缺少参数值"
                PASSWORD="$2"
                CLI_PASSWORD_SET="yes"
                PASSWORD_GENERATED="no"
                HAS_INSTALL_PARAM="yes"
                shift 2
                ;;
            --password=*)
                PASSWORD="${1#--password=}"
                CLI_PASSWORD_SET="yes"
                PASSWORD_GENERATED="no"
                HAS_INSTALL_PARAM="yes"
                shift
                ;;
            --maxmemory)
                [ "$#" -ge 2 ] || die "--maxmemory 缺少参数值"
                MAXMEMORY="$2"
                HAS_INSTALL_PARAM="yes"
                shift 2
                ;;
            --maxmemory=*)
                MAXMEMORY="${1#--maxmemory=}"
                HAS_INSTALL_PARAM="yes"
                shift
                ;;
            --maxmemory-policy)
                [ "$#" -ge 2 ] || die "--maxmemory-policy 缺少参数值"
                MAXMEMORY_POLICY="$2"
                HAS_INSTALL_PARAM="yes"
                shift 2
                ;;
            --maxmemory-policy=*)
                MAXMEMORY_POLICY="${1#--maxmemory-policy=}"
                HAS_INSTALL_PARAM="yes"
                shift
                ;;
            --persistence)
                [ "$#" -ge 2 ] || die "--persistence 缺少参数值"
                PERSISTENCE="$2"
                HAS_INSTALL_PARAM="yes"
                shift 2
                ;;
            --persistence=*)
                PERSISTENCE="${1#--persistence=}"
                HAS_INSTALL_PARAM="yes"
                shift
                ;;
            --tarball)
                [ "$#" -ge 2 ] || die "--tarball 缺少参数值"
                TARBALL="$2"
                HAS_INSTALL_PARAM="yes"
                shift 2
                ;;
            --tarball=*)
                TARBALL="${1#--tarball=}"
                HAS_INSTALL_PARAM="yes"
                shift
                ;;
            --pkgs-dir)
                [ "$#" -ge 2 ] || die "--pkgs-dir 缺少参数值"
                PKGS_DIR="$2"
                HAS_INSTALL_PARAM="yes"
                shift 2
                ;;
            --pkgs-dir=*)
                PKGS_DIR="${1#--pkgs-dir=}"
                HAS_INSTALL_PARAM="yes"
                shift
                ;;
            -y|--yes)
                AUTO_YES="yes"
                HAS_INSTALL_PARAM="yes"
                shift
                ;;
            -h|--help)
                usage
                exit 0
                ;;
            *)
                die "未知参数: $1（使用 --help 查看用法）"
                ;;
        esac
    done

    if [ -z "$ACTION" ]; then
        if [ "$HAS_INSTALL_PARAM" = "yes" ] && { [ "$AUTO_YES" = "yes" ] || [ ! -t 0 ]; }; then
            ACTION="install"
        else
            ACTION="menu"
        fi
    fi
}

validate_cli_values() {
    if [ "$(id -u)" -ne 0 ]; then
        die "本脚本必须以 root 权限运行（例如: sudo sh $0）。"
    fi

    is_valid_port "$PORT" || die "无效的 --port '$PORT'：必须是 1-65535 之间的整数。"
    is_valid_bind "$BIND_ADDR" || die "无效的 --bind：不能为空，且不能包含引号或换行符。"
    if [ "$CLI_PASSWORD_SET" = "yes" ]; then
        is_valid_password "$PASSWORD" || die "无效的 --password：不能为空，且不能包含空格、制表符、引号、反斜杠或换行符。"
    fi
    is_valid_maxmemory "$MAXMEMORY" || die "无效的 --maxmemory：不能包含空格、制表符、引号、反斜杠或换行符。"
    is_valid_policy "$MAXMEMORY_POLICY" || die "无效的 --maxmemory-policy '$MAXMEMORY_POLICY'。"
    is_valid_persistence "$PERSISTENCE" || die "无效的 --persistence '$PERSISTENCE'：可选值为 hybrid | rdb | none。"
    if [ -n "$PKGS_DIR" ] && [ ! -d "$PKGS_DIR" ]; then
        die "指定的 --pkgs-dir 不存在或不是目录: $PKGS_DIR"
    fi
}

# ==============================================================================
# Environment detection helpers
# ==============================================================================

detect_os() {
    if [ -r /etc/os-release ]; then
        _name="$(sed -n 's/^PRETTY_NAME=//p' /etc/os-release | head -n 1 | sed 's/^"//; s/"$//')"
        if [ -n "$_name" ]; then
            OS_PRETTY="$_name"
            return
        fi
    fi
    if [ -r /etc/redhat-release ]; then
        OS_PRETTY="$(cat /etc/redhat-release)"
    elif [ -r /etc/alpine-release ]; then
        OS_PRETTY="Alpine Linux $(cat /etc/alpine-release)"
    else
        OS_PRETTY="$(uname -sr 2>/dev/null || printf 'Unknown Linux')"
    fi
}

detect_run_dir() {
    if [ -d /run ]; then
        RUN_DIR="/run/redis"
    else
        RUN_DIR="/var/run/redis"
    fi
    PID_FILE="${RUN_DIR}/redis.pid"
}

detect_init_mode() {
    if command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ]; then
        INIT_MODE="systemd"
        return
    fi

    if command -v rc-service >/dev/null 2>&1 && command -v rc-update >/dev/null 2>&1 && [ -d /run/openrc ]; then
        INIT_MODE="openrc"
        return
    fi

    if [ -d /etc/init.d ]; then
        _in_container=0
        if [ -f /.dockerenv ] || [ -f /run/.containerenv ]; then
            _in_container=1
        fi
        _pid1="$(cat /proc/1/comm 2>/dev/null || true)"
        if [ "$_in_container" -eq 0 ] || [ "$_pid1" = "init" ] || [ "$_pid1" = "systemd" ] || [ "$_pid1" = "openrc-init" ]; then
            INIT_MODE="sysvinit"
            return
        fi
    fi

    INIT_MODE="direct"
}

resolve_default_tarball() {
    if [ -n "$TARBALL" ]; then
        return 0
    fi
    if [ -f "${SCRIPT_DIR}/redis-stable.tar.gz" ]; then
        TARBALL="${SCRIPT_DIR}/redis-stable.tar.gz"
        return 0
    fi
    for _cand in "${SCRIPT_DIR}"/redis-*.tar.gz; do
        if [ -f "$_cand" ]; then
            TARBALL="$_cand"
            return 0
        fi
    done
    return 1
}

check_port_in_use() {
    _port="$1"
    if command -v ss >/dev/null 2>&1; then
        if ss -lnt 2>/dev/null | awk -v p=":$_port" '
            NR == 1 {
                for (i = 1; i <= NF; i++) {
                    if ($i ~ /^Local/) { col = i; break }
                }
                if (!col) col = 4
                next
            }
            {
                addr = $col
                if (length(addr) >= length(p) && substr(addr, length(addr) - length(p) + 1) == p) {
                    found = 1
                }
            }
            END { exit !found }
        '; then
            return 0
        fi
        return 1
    fi

    if command -v netstat >/dev/null 2>&1; then
        if netstat -lnt 2>/dev/null | awk -v p=":$_port" '
            NR > 2 {
                addr = $4
                if (length(addr) >= length(p) && substr(addr, length(addr) - length(p) + 1) == p) {
                    found = 1
                }
            }
            END { exit !found }
        '; then
            return 0
        fi
        return 1
    fi

    _hex_port="$(printf '%04X' "$_port")"
    for _proc_tcp in /proc/net/tcp /proc/net/tcp6; do
        if [ -r "$_proc_tcp" ]; then
            if awk -v hp=":$_hex_port" '
                NR > 1 {
                    addr = $2
                    state = $4
                    if (state == "0A" && length(addr) >= length(hp) && substr(addr, length(addr) - length(hp) + 1) == hp) {
                        found = 1
                    }
                }
                END { exit !found }
            ' "$_proc_tcp"; then
                return 0
            fi
        fi
    done

    return 1
}

is_redis_installed() {
    [ -x "${PREFIX}/bin/redis-server" ] || [ -f "$CONF_FILE" ]
}

is_redis_running() {
    case "$INIT_MODE" in
        systemd)
            if [ -f /etc/systemd/system/redis.service ] && systemctl is-active --quiet redis.service 2>/dev/null; then
                return 0
            fi
            ;;
        openrc)
            if [ -f /etc/init.d/redis ] && rc-service redis status >/dev/null 2>&1; then
                return 0
            fi
            ;;
        sysvinit)
            if [ -x /etc/init.d/redis ] && /etc/init.d/redis status >/dev/null 2>&1; then
                return 0
            fi
            ;;
    esac
    if [ -f "$PID_FILE" ]; then
        _rpid="$(cat "$PID_FILE" 2>/dev/null || true)"
        case "$_rpid" in
            ''|*[!0-9]*) return 1 ;;
        esac
        kill -0 "$_rpid" 2>/dev/null && return 0
    fi
    return 1
}

check_install_artifacts() {
    _conflict=0
    if [ -x "${PREFIX}/bin/redis-server" ]; then
        log_err "检测到已安装的 Redis 二进制文件: ${PREFIX}/bin/redis-server"
        _conflict=1
    elif command -v redis-server >/dev/null 2>&1; then
        log_err "检测到 PATH 中已存在 redis-server: $(command -v redis-server)"
        _conflict=1
    fi

    if [ -f "$CONF_FILE" ]; then
        log_err "检测到已存在的配置文件: $CONF_FILE"
        _conflict=1
    fi

    for _svc in \
        /etc/systemd/system/redis.service \
        /etc/systemd/system/redis-server.service \
        /usr/lib/systemd/system/redis.service \
        /lib/systemd/system/redis-server.service \
        /etc/init.d/redis \
        /etc/init.d/redis-server; do
        if [ -e "$_svc" ] || [ -L "$_svc" ]; then
            log_err "检测到已存在的 Redis 服务文件: $_svc"
            _conflict=1
        fi
    done

    return "$_conflict"
}

# ==============================================================================
# Password generation
# ==============================================================================

generate_random_password() {
    _buf=""
    if [ -r /dev/urandom ]; then
        _tries=0
        while [ "${#_buf}" -lt 24 ] && [ "$_tries" -lt 40 ]; do
            _chunk="$(dd if=/dev/urandom bs=128 count=1 2>/dev/null | LC_ALL=C tr -dc 'A-Za-z0-9' || true)"
            _buf="${_buf}${_chunk}"
            _tries=$((_tries + 1))
        done
    fi

    if [ "${#_buf}" -lt 24 ] && command -v openssl >/dev/null 2>&1; then
        _raw="$(openssl rand -base64 64 2>/dev/null || true)"
        if [ -n "$_raw" ]; then
            _chunk="$(printf '%s' "$_raw" | LC_ALL=C tr -dc 'A-Za-z0-9' || true)"
            _buf="${_buf}${_chunk}"
        fi
    fi

    [ "${#_buf}" -ge 24 ] || return 1
    printf '%s' "$_buf" | cut -c1-24
    return 0
}

# ==============================================================================
# Offline dependency installation
# ==============================================================================

list_missing_tools() {
    _missing=""
    for _tool in tar gzip make awk sed ar; do
        if ! command -v "$_tool" >/dev/null 2>&1; then
            _missing="${_missing}${_missing:+ }$_tool"
        fi
    done
    if ! command -v gcc >/dev/null 2>&1 && ! command -v cc >/dev/null 2>&1; then
        _missing="${_missing}${_missing:+ }gcc"
    fi
    printf '%s' "$_missing"
}

find_offline_pkgs_dir() {
    if [ -n "$PKGS_DIR" ] && [ -d "$PKGS_DIR" ]; then
        printf '%s' "$PKGS_DIR"
        return 0
    fi
    for _d in "${SCRIPT_DIR}/offline_pkgs" "${SCRIPT_DIR}/pkgs" "${SCRIPT_DIR}/deps"; do
        if [ -d "$_d" ]; then
            printf '%s' "$_d"
            return 0
        fi
    done
    return 1
}

count_matching_pkgs() {
    _dir="$1"
    _pat="$2"
    find "$_dir" -maxdepth 2 -type f -name "$_pat" 2>/dev/null | wc -l | tr -d ' \t\r\n'
}

install_offline_packages() {
    _search_dir="$1"
    log_info "正在从本地目录离线安装依赖包: $_search_dir"

    _rpm_count="$(count_matching_pkgs "$_search_dir" '*.rpm')"
    _deb_count="$(count_matching_pkgs "$_search_dir" '*.deb')"
    _apk_count="$(count_matching_pkgs "$_search_dir" '*.apk')"

    if [ "$_rpm_count" -gt 0 ]; then
        log_info "发现 $_rpm_count 个 .rpm 包。"
        if command -v dnf >/dev/null 2>&1; then
            find "$_search_dir" -maxdepth 2 -type f -name '*.rpm' -exec dnf --disablerepo='*' localinstall -y {} + || \
                log_warn "dnf localinstall 返回非零，将重新检测依赖。"
        elif command -v yum >/dev/null 2>&1; then
            find "$_search_dir" -maxdepth 2 -type f -name '*.rpm' -exec yum --disablerepo='*' localinstall -y {} + || \
                log_warn "yum localinstall 返回非零，将重新检测依赖。"
        elif command -v zypper >/dev/null 2>&1; then
            find "$_search_dir" -maxdepth 2 -type f -name '*.rpm' -exec zypper --no-refresh --non-interactive install --allow-unsigned-rpm {} + || \
                log_warn "zypper 离线安装返回非零，将重新检测依赖。"
        elif command -v rpm >/dev/null 2>&1; then
            if ! find "$_search_dir" -maxdepth 2 -type f -name '*.rpm' -exec rpm -Uvh --replacepkgs {} +; then
                log_warn "rpm 安装存在依赖错误，尝试 --nodeps 重试..."
                find "$_search_dir" -maxdepth 2 -type f -name '*.rpm' -exec rpm -Uvh --replacepkgs --nodeps {} + || \
                    log_warn "rpm --nodeps 返回非零，将重新检测依赖。"
            fi
        else
            log_warn "检测到 .rpm 包，但系统缺少 rpm/yum/dnf/zypper 工具。"
        fi
    fi

    if [ "$_deb_count" -gt 0 ]; then
        log_info "发现 $_deb_count 个 .deb 包。"
        if command -v dpkg >/dev/null 2>&1; then
            find "$_search_dir" -maxdepth 2 -type f -name '*.deb' -exec dpkg -i {} + || \
                log_warn "dpkg -i 返回非零，执行 dpkg --configure -a..."
            dpkg --configure -a || true
        else
            log_warn "检测到 .deb 包，但系统缺少 dpkg 工具。"
        fi
    fi

    if [ "$_apk_count" -gt 0 ]; then
        log_info "发现 $_apk_count 个 .apk 包。"
        if command -v apk >/dev/null 2>&1; then
            find "$_search_dir" -maxdepth 2 -type f -name '*.apk' -exec apk add --no-network --allow-untrusted {} + || \
                log_warn "apk --no-network 返回非零，将重新检测依赖。"
        else
            log_warn "检测到 .apk 包，但系统缺少 apk 工具。"
        fi
    fi

    if [ "$_rpm_count" -eq 0 ] && [ "$_deb_count" -eq 0 ] && [ "$_apk_count" -eq 0 ]; then
        log_warn "在 $_search_dir（最大深度 2）中未找到任何 .rpm / .deb / .apk 文件。"
    fi
}

ensure_build_deps() {
    log_info "正在检查编译依赖..."
    _missing="$(list_missing_tools)"

    if [ -n "$_missing" ]; then
        log_warn "缺少必要工具: $_missing"
        if _found_dir="$(find_offline_pkgs_dir)"; then
            install_offline_packages "$_found_dir"
            _missing="$(list_missing_tools)"
        elif [ "$AUTO_YES" != "yes" ] && [ -t 0 ]; then
            log_warn "未自动检测到离线包目录（已检查 ./offline_pkgs、./pkgs、./deps）。"
            while [ -n "$_missing" ]; do
                if ! prompt_read "请输入本地离线包目录路径（直接回车取消安装）: "; then
                    break
                fi
                if [ -z "$PROMPT_REPLY" ]; then
                    break
                fi
                if [ -d "$PROMPT_REPLY" ]; then
                    install_offline_packages "$PROMPT_REPLY"
                    _missing="$(list_missing_tools)"
                else
                    log_warn "目录不存在: $PROMPT_REPLY"
                fi
            done
        else
            log_warn "未自动检测到离线包目录（已检查 ./offline_pkgs、./pkgs、./deps）。"
        fi
    fi

    if [ -n "$_missing" ]; then
        log_err "仍缺少必要编译工具: $_missing"
        log_err "本脚本全程离线运行，请将对应的 .rpm / .deb / .apk 离线包放入:"
        log_err "  ${SCRIPT_DIR}/offline_pkgs/"
        log_err "或使用 --pkgs-dir <目录> 指定后重试。"
        return 1
    fi

    if command -v gcc >/dev/null 2>&1; then
        CC_BIN="gcc"
    else
        CC_BIN="cc"
    fi
    log_info "编译依赖已满足（编译器: $CC_BIN）。"
    return 0
}

# ==============================================================================
# Build & install core Redis
# ==============================================================================

detect_cpu_jobs() {
    if command -v nproc >/dev/null 2>&1; then
        _j="$(nproc 2>/dev/null || printf '1')"
    elif command -v getconf >/dev/null 2>&1; then
        _j="$(getconf _NPROCESSORS_ONLN 2>/dev/null || printf '1')"
    else
        _j="1"
    fi
    case "$_j" in
        ''|*[!0-9]*|0) _j="1" ;;
    esac
    printf '%s' "$_j"
}

detect_lto_flag() {
    _test_c="${BUILD_TMP}/lto_test.c"
    _test_o="${BUILD_TMP}/lto_test.out"
    printf 'int main(void){return 0;}\n' > "$_test_c"
    if "$CC_BIN" -O3 -flto=auto -ffat-lto-objects "$_test_c" -o "$_test_o" >/dev/null 2>&1; then
        OPT_FLAG=""
        log_info "编译器支持 -O3 -flto=auto，使用 Redis 默认优化级别。"
    else
        OPT_FLAG="OPTIMIZATION=-O2"
        log_info "编译器不支持 -flto=auto（可能为旧版 GCC），自动切换为 OPTIMIZATION=-O2。"
    fi
    rm -f "$_test_c" "$_test_o"
}

build_and_install_redis() {
    BUILD_TMP="$(mktemp -d "${TMPDIR:-/tmp}/redis-build.XXXXXX")" || {
        log_err "创建临时编译目录失败。"
        return 1
    }
    log_info "正在解压源码包: $TARBALL"
    tar -xzf "$TARBALL" -C "$BUILD_TMP" || {
        log_err "解压源码包失败: $TARBALL"
        return 1
    }

    SRC_DIR=""
    for _d in "$BUILD_TMP"/*; do
        if [ -d "$_d" ] && [ -f "$_d/src/Makefile" ]; then
            SRC_DIR="$_d"
            break
        fi
    done
    if [ -z "$SRC_DIR" ]; then
        log_err "未找到包含 src/Makefile 的 Redis 源码目录。"
        return 1
    fi

    JOBS="$(detect_cpu_jobs)"
    detect_lto_flag

    log_info "开始编译 Redis 核心（并行数: $JOBS，USE_SYSTEMD=no，跳过内置模块）..."
    ALLOCATOR="jemalloc"
    MALLOC_FLAG=""
    # shellcheck disable=SC2086
    if ! make -C "$SRC_DIR/src" -j"$JOBS" CC="$CC_BIN" USE_SYSTEMD=no $OPT_FLAG all; then
        log_warn "默认内存分配器 (jemalloc) 编译失败，清理后回退至 MALLOC=libc 重试..."
        make -C "$SRC_DIR/src" distclean >/dev/null 2>&1 || true
        ALLOCATOR="libc"
        MALLOC_FLAG="MALLOC=libc"
        # shellcheck disable=SC2086
        make -C "$SRC_DIR/src" -j"$JOBS" CC="$CC_BIN" USE_SYSTEMD=no $OPT_FLAG $MALLOC_FLAG all || {
            log_err "使用 MALLOC=libc 编译 Redis 核心仍失败。"
            return 1
        }
    fi

    log_info "正在安装二进制文件至 ${PREFIX}/bin..."
    # shellcheck disable=SC2086
    make -C "$SRC_DIR/src" PREFIX="$PREFIX" CC="$CC_BIN" USE_SYSTEMD=no $OPT_FLAG $MALLOC_FLAG install || {
        log_err "执行 make install 失败。"
        return 1
    }

    if [ ! -x "${PREFIX}/bin/redis-server" ] || [ ! -x "${PREFIX}/bin/redis-cli" ]; then
        log_err "安装后未找到预期的二进制文件 (${PREFIX}/bin/redis-server 或 redis-cli)。"
        return 1
    fi

    rm -rf "$BUILD_TMP"
    BUILD_TMP=""
    return 0
}

# ==============================================================================
# User, directories, kernel tuning
# ==============================================================================

setup_user_and_dirs() {
    log_info "正在创建专用系统用户 '$REDIS_USER' 与标准目录..."
    if [ -x /usr/sbin/nologin ]; then
        NOLOGIN="/usr/sbin/nologin"
    elif [ -x /sbin/nologin ]; then
        NOLOGIN="/sbin/nologin"
    else
        NOLOGIN="/bin/false"
    fi

    _has_group=0
    if command -v getent >/dev/null 2>&1; then
        getent group "$REDIS_GROUP" >/dev/null 2>&1 && _has_group=1
    elif grep -q "^${REDIS_GROUP}:" /etc/group 2>/dev/null; then
        _has_group=1
    fi
    if [ "$_has_group" -eq 0 ]; then
        if command -v groupadd >/dev/null 2>&1; then
            groupadd -r "$REDIS_GROUP"
        elif command -v addgroup >/dev/null 2>&1; then
            addgroup -S "$REDIS_GROUP"
        else
            log_err "无法创建用户组 '$REDIS_GROUP'：缺少 groupadd/addgroup。"
            return 1
        fi
    fi

    if ! id "$REDIS_USER" >/dev/null 2>&1; then
        if command -v useradd >/dev/null 2>&1; then
            useradd -r -g "$REDIS_GROUP" -s "$NOLOGIN" -d "$DATA_DIR" -M "$REDIS_USER"
        elif command -v adduser >/dev/null 2>&1; then
            adduser -S -G "$REDIS_GROUP" -s "$NOLOGIN" -h "$DATA_DIR" -H "$REDIS_USER"
        else
            log_err "无法创建用户 '$REDIS_USER'：缺少 useradd/adduser。"
            return 1
        fi
    fi

    detect_run_dir
    mkdir -p "$CONF_DIR" "$DATA_DIR" "$LOG_DIR" "$RUN_DIR"
    chown "root:${REDIS_GROUP}" "$CONF_DIR"
    chmod 0750 "$CONF_DIR"
    chown "${REDIS_USER}:${REDIS_GROUP}" "$DATA_DIR" "$LOG_DIR"
    chmod 0750 "$DATA_DIR" "$LOG_DIR"
    chown "${REDIS_USER}:${REDIS_GROUP}" "$RUN_DIR"
    chmod 0755 "$RUN_DIR"
    return 0
}

apply_kernel_tuning() {
    log_info "正在应用安全的 Linux 内核参数调优（受限容器自动跳过）..."
    SYSCTL_PERSIST=""

    if command -v sysctl >/dev/null 2>&1; then
        if sysctl -w vm.overcommit_memory=1 >/dev/null 2>&1; then
            SYSCTL_PERSIST="vm.overcommit_memory = 1"
        else
            log_warn "跳过 vm.overcommit_memory=1（受限内核或容器）。"
        fi
    fi

    _cur_somax=""
    if [ -r /proc/sys/net/core/somaxconn ]; then
        _cur_somax="$(cat /proc/sys/net/core/somaxconn 2>/dev/null || true)"
    fi
    case "$_cur_somax" in
        ''|*[!0-9]*) _cur_somax="" ;;
    esac

    if [ -n "$_cur_somax" ] && [ "$_cur_somax" -lt 65535 ]; then
        if command -v sysctl >/dev/null 2>&1 && sysctl -w net.core.somaxconn=65535 >/dev/null 2>&1; then
            if [ -n "$SYSCTL_PERSIST" ]; then
                SYSCTL_PERSIST="${SYSCTL_PERSIST}${CTRL_NL}net.core.somaxconn = 65535"
            else
                SYSCTL_PERSIST="net.core.somaxconn = 65535"
            fi
        else
            log_warn "跳过 net.core.somaxconn=65535（受限内核或容器，当前=$_cur_somax）。"
        fi
    fi

    if [ -n "$SYSCTL_PERSIST" ] && [ -d /etc/sysctl.d ] && [ -w /etc/sysctl.d ]; then
        printf '# Added by Redis offline installer\n%s\n' "$SYSCTL_PERSIST" > "$SYSCTL_FILE" || true
    fi

    for _thp in /sys/kernel/mm/transparent_hugepage/enabled /sys/kernel/mm/transparent_hugepage/defrag; do
        if [ -f "$_thp" ] && [ -w "$_thp" ]; then
            (printf 'never' > "$_thp") >/dev/null 2>&1 || true
        fi
    done

    _final_somax="511"
    if [ -r /proc/sys/net/core/somaxconn ]; then
        _tmp_somax="$(cat /proc/sys/net/core/somaxconn 2>/dev/null || printf '511')"
        case "$_tmp_somax" in
            ''|*[!0-9]*|0) _final_somax="511" ;;
            *) _final_somax="$_tmp_somax" ;;
        esac
    fi
    if [ "$_final_somax" -lt 511 ]; then
        TCP_BACKLOG="$_final_somax"
    else
        TCP_BACKLOG="511"
    fi
}

# ==============================================================================
# Redis config read / write / update helpers
# ==============================================================================

write_redis_conf() {
    log_info "正在写入 Redis 配置文件: $CONF_FILE"
    if [ "$INIT_MODE" = "systemd" ]; then
        _daemonize="no"
    else
        _daemonize="yes"
    fi

    cat > "$CONF_FILE" <<EOF
# Redis configuration generated by offline interactive installer

# General
daemonize ${_daemonize}
supervised no
pidfile ${PID_FILE}
loglevel notice
logfile ${LOG_FILE}
databases 16
timeout 0
tcp-keepalive 300
tcp-backlog ${TCP_BACKLOG}
protected-mode yes

# Persistence base settings
stop-writes-on-bgsave-error yes
rdbcompression yes
rdbchecksum yes
dbfilename dump.rdb
dir ${DATA_DIR}
appendfilename "appendonly.aof"
appenddirname "appendonlydir"
appendfsync everysec
no-appendfsync-on-rewrite no
auto-aof-rewrite-percentage 100
auto-aof-rewrite-min-size 64mb
aof-load-truncated yes
aof-use-rdb-preamble yes

# --- Managed parameters (updated by install_redis.sh) ---
bind ${BIND_ADDR}
port ${PORT}
EOF

    if [ -n "$PASSWORD" ]; then
        printf 'requirepass "%s"\n' "$PASSWORD" >> "$CONF_FILE"
    fi

    case "$PERSISTENCE" in
        hybrid)
            printf 'save 3600 1 300 100 60 10000\nappendonly yes\n' >> "$CONF_FILE"
            ;;
        rdb)
            printf 'save 3600 1 300 100 60 10000\nappendonly no\n' >> "$CONF_FILE"
            ;;
        none)
            printf 'save ""\nappendonly no\n' >> "$CONF_FILE"
            ;;
    esac

    if [ -n "$MAXMEMORY" ]; then
        printf 'maxmemory %s\nmaxmemory-policy %s\n' "$MAXMEMORY" "$MAXMEMORY_POLICY" >> "$CONF_FILE"
    fi

    chown "${REDIS_USER}:${REDIS_GROUP}" "$CONF_FILE"
    chmod 0640 "$CONF_FILE"
}

read_conf_value() {
    _rcv_key="$1"
    if [ ! -r "$CONF_FILE" ]; then
        return 0
    fi
    awk -v key="$_rcv_key" '
        {
            line = $0
            sub(/\r$/, "", line)
            sub(/^[ \t]+/, "", line)
            if (line == "" || substr(line, 1, 1) == "#") next
            sp = match(line, /[ \t]+/)
            if (sp == 0) next
            k = substr(line, 1, sp - 1)
            if (k == key) {
                v = substr(line, sp)
                sub(/^[ \t]+/, "", v)
                sub(/[ \t]+$/, "", v)
                val = v
                found = 1
            }
        }
        END {
            if (found) {
                if (key == "requirepass" && length(val) >= 2) {
                    fc = substr(val, 1, 1)
                    lc = substr(val, length(val), 1)
                    if ((fc == "\"" && lc == "\"") || (fc == "\047" && lc == "\047")) {
                        val = substr(val, 2, length(val) - 2)
                    }
                }
                print val
            }
        }
    ' "$CONF_FILE"
}

read_conf_save_enabled() {
    if [ ! -r "$CONF_FILE" ]; then
        printf 'disabled'
        return
    fi
    awk '
        {
            line = $0
            sub(/\r$/, "", line)
            sub(/^[ \t]+/, "", line)
            if (line == "" || substr(line, 1, 1) == "#") next
            sp = match(line, /[ \t]+/)
            if (sp == 0) next
            k = substr(line, 1, sp - 1)
            if (k == "save") {
                v = substr(line, sp)
                sub(/^[ \t]+/, "", v)
                sub(/[ \t]+$/, "", v)
                if (v == "\"\"" || v == "\047\047" || v == "") {
                    has_save = 0
                } else {
                    has_save = 1
                }
            }
        }
        END {
            print (has_save ? "enabled" : "disabled")
        }
    ' "$CONF_FILE"
}

update_redis_conf_managed() {
    _u_bind="$1"
    _u_port="$2"
    _u_pass="$3"
    _u_maxmem="$4"
    _u_policy="$5"
    _u_persist="$6"

    _tmp_conf="${CONF_FILE}.tmp.$$"

    # Pass values via environment to avoid awk -v backslash escaping pitfalls
    U_BIND="$_u_bind" \
    U_PORT="$_u_port" \
    U_PASS="$_u_pass" \
    U_MAXMEM="$_u_maxmem" \
    U_POLICY="$_u_policy" \
    U_PERSIST="$_u_persist" \
    awk '
        {
            raw = $0
            sub(/\r$/, "", raw)
            if (raw == "# --- Managed parameters (updated by install_redis.sh) ---") next
            trimmed = raw
            sub(/^[ \t]+/, "", trimmed)
            if (trimmed != "" && substr(trimmed, 1, 1) != "#") {
                sp = match(trimmed, /[ \t]+/)
                if (sp > 0) {
                    k = substr(trimmed, 1, sp - 1)
                    if (k == "bind" || k == "port" || k == "requirepass" ||
                        k == "maxmemory" || k == "maxmemory-policy" ||
                        k == "appendonly" || k == "save") {
                        next
                    }
                }
            }
            print raw
        }
        END {
            print "# --- Managed parameters (updated by install_redis.sh) ---"
            print "bind " ENVIRON["U_BIND"]
            print "port " ENVIRON["U_PORT"]
            if (ENVIRON["U_PASS"] != "") {
                print "requirepass \"" ENVIRON["U_PASS"] "\""
            }
            if (ENVIRON["U_PERSIST"] == "hybrid") {
                print "save 3600 1 300 100 60 10000"
                print "appendonly yes"
            } else if (ENVIRON["U_PERSIST"] == "rdb") {
                print "save 3600 1 300 100 60 10000"
                print "appendonly no"
            } else {
                print "save \"\""
                print "appendonly no"
            }
            if (ENVIRON["U_MAXMEM"] != "") {
                print "maxmemory " ENVIRON["U_MAXMEM"]
                print "maxmemory-policy " ENVIRON["U_POLICY"]
            }
        }
    ' "$CONF_FILE" > "$_tmp_conf" || {
        rm -f "$_tmp_conf"
        return 1
    }

    chown "${REDIS_USER}:${REDIS_GROUP}" "$_tmp_conf" 2>/dev/null || true
    chmod 0640 "$_tmp_conf"
    mv -f "$_tmp_conf" "$CONF_FILE"
    return 0
}

# ==============================================================================
# Service management
# ==============================================================================

run_as_redis_daemon() {
    if command -v runuser >/dev/null 2>&1; then
        runuser -u "$REDIS_USER" -- "${PREFIX}/bin/redis-server" "$CONF_FILE" --daemonize yes
    elif command -v su >/dev/null 2>&1; then
        su -s /bin/sh "$REDIS_USER" -c "'${PREFIX}/bin/redis-server' '${CONF_FILE}' --daemonize yes"
    elif command -v setpriv >/dev/null 2>&1; then
        setpriv --reuid="$(id -u "$REDIS_USER")" --regid="$(id -g "$REDIS_GROUP")" --init-groups \
            "${PREFIX}/bin/redis-server" "$CONF_FILE" --daemonize yes
    else
        log_warn "未找到 runuser/su/setpriv，直接启动 redis-server。"
        "${PREFIX}/bin/redis-server" "$CONF_FILE" --daemonize yes
    fi
}

compute_ping_host() {
    _cph_bind="$1"
    case "$_cph_bind" in
        *0.0.0.0*|*\**|*127.0.0.1*)
            printf '127.0.0.1'
            ;;
        *)
            printf '%s' "$_cph_bind" | awk '{print $1}'
            ;;
    esac
}

stop_redis_by_pid_or_cli() {
    _s_bind="$1"
    _s_port="$2"
    _s_pass="$3"

    if [ -f "$PID_FILE" ]; then
        _spid="$(cat "$PID_FILE" 2>/dev/null || true)"
        case "$_spid" in
            ''|*[!0-9]*) _spid="" ;;
        esac
        if [ -n "$_spid" ] && kill -0 "$_spid" 2>/dev/null; then
            _comm=""
            if [ -r "/proc/${_spid}/comm" ]; then
                _comm="$(cat "/proc/${_spid}/comm" 2>/dev/null || true)"
            fi
            if [ -z "$_comm" ] || [ "$_comm" = "redis-server" ]; then
                kill -TERM "$_spid" 2>/dev/null || true
                _si=0
                while kill -0 "$_spid" 2>/dev/null && [ "$_si" -lt 15 ]; do
                    sleep 1
                    _si=$((_si + 1))
                done
                if kill -0 "$_spid" 2>/dev/null; then
                    log_warn "PID $_spid 未在 15 秒内退出，尝试发送 SIGKILL..."
                    kill -KILL "$_spid" 2>/dev/null || true
                    sleep 1
                fi
                rm -f "$PID_FILE"
                return 0
            fi
        fi
    fi

    if [ -x "${PREFIX}/bin/redis-cli" ]; then
        _shost="$(compute_ping_host "$_s_bind")"
        if [ -n "$_s_pass" ]; then
            "${PREFIX}/bin/redis-cli" -h "$_shost" -p "$_s_port" --no-auth-warning -a "$_s_pass" SHUTDOWN >/dev/null 2>&1 || true
        else
            "${PREFIX}/bin/redis-cli" -h "$_shost" -p "$_s_port" SHUTDOWN >/dev/null 2>&1 || true
        fi
        sleep 1
    fi
    return 0
}

setup_and_start_service() {
    log_info "正在配置并启动 Redis 服务（init 模式: $INIT_MODE）..."
    case "$INIT_MODE" in
        systemd)
            _kill_bin=""
            if [ -x /bin/kill ]; then
                _kill_bin="/bin/kill"
            elif [ -x /usr/bin/kill ]; then
                _kill_bin="/usr/bin/kill"
            fi

            cat > /etc/systemd/system/redis.service <<EOF
[Unit]
Description=Redis In-Memory Data Store
After=network.target

[Service]
Type=simple
User=${REDIS_USER}
Group=${REDIS_GROUP}
RuntimeDirectory=redis
RuntimeDirectoryMode=0755
ExecStart=${PREFIX}/bin/redis-server ${CONF_FILE} --daemonize no
EOF
            if [ -n "$_kill_bin" ]; then
                printf 'ExecStop=%s -TERM $MAINPID\n' "$_kill_bin" >> /etc/systemd/system/redis.service
            fi
            cat >> /etc/systemd/system/redis.service <<EOF
LimitNOFILE=65535
Restart=on-failure
RestartSec=3

[Install]
WantedBy=multi-user.target
EOF
            systemctl daemon-reload
            systemctl enable redis.service
            systemctl start redis.service
            ;;

        openrc)
            cat > /etc/init.d/redis <<EOF
#!/sbin/openrc-run

name="redis"
description="Redis In-Memory Data Store"
command="${PREFIX}/bin/redis-server"
command_args="${CONF_FILE} --daemonize yes"
command_user="${REDIS_USER}:${REDIS_GROUP}"
pidfile="${PID_FILE}"

depend() {
    need net
    use logger
}

start_pre() {
    checkpath --directory --owner ${REDIS_USER}:${REDIS_GROUP} --mode 0755 ${RUN_DIR}
}
EOF
            chmod 0755 /etc/init.d/redis
            rc-update add redis default || true
            rc-service redis start
            ;;

        sysvinit)
            cat > /etc/init.d/redis <<EOF
#!/bin/sh
### BEGIN INIT INFO
# Provides:          redis
# Required-Start:    \$network \$local_fs \$remote_fs
# Required-Stop:     \$network \$local_fs \$remote_fs
# Default-Start:     2 3 4 5
# Default-Stop:      0 1 6
# Short-Description: Redis In-Memory Data Store
### END INIT INFO

NAME=redis
DAEMON="${PREFIX}/bin/redis-server"
CONF="${CONF_FILE}"
PIDFILE="${PID_FILE}"
RUNDIR="${RUN_DIR}"
USER="${REDIS_USER}"
GROUP="${REDIS_GROUP}"

start_redis() {
    mkdir -p "\$RUNDIR"
    chown "\$USER:\$GROUP" "\$RUNDIR"
    chmod 0755 "\$RUNDIR"
    if [ -f "\$PIDFILE" ] && kill -0 "\$(cat "\$PIDFILE" 2>/dev/null)" 2>/dev/null; then
        echo "\$NAME is already running."
        return 0
    fi
    if command -v runuser >/dev/null 2>&1; then
        runuser -u "\$USER" -- "\$DAEMON" "\$CONF" --daemonize yes
    else
        su -s /bin/sh "\$USER" -c "'\$DAEMON' '\$CONF' --daemonize yes"
    fi
}

stop_redis() {
    if [ -f "\$PIDFILE" ]; then
        _pid="\$(cat "\$PIDFILE" 2>/dev/null || true)"
        if [ -n "\$_pid" ] && kill -0 "\$_pid" 2>/dev/null; then
            kill -TERM "\$_pid"
            _i=0
            while kill -0 "\$_pid" 2>/dev/null && [ "\$_i" -lt 15 ]; do
                sleep 1
                _i=\$((_i + 1))
            done
        fi
        rm -f "\$PIDFILE"
    else
        echo "\$NAME PID file not found."
    fi
}

status_redis() {
    if [ -f "\$PIDFILE" ] && kill -0 "\$(cat "\$PIDFILE" 2>/dev/null)" 2>/dev/null; then
        echo "\$NAME is running (PID \$(cat "\$PIDFILE"))."
        return 0
    fi
    echo "\$NAME is not running."
    return 3
}

case "\$1" in
    start)
        start_redis
        ;;
    stop)
        stop_redis
        ;;
    restart)
        stop_redis
        start_redis
        ;;
    status)
        status_redis
        ;;
    *)
        echo "Usage: \$0 {start|stop|restart|status}"
        exit 1
        ;;
esac
EOF
            chmod 0755 /etc/init.d/redis
            if command -v chkconfig >/dev/null 2>&1; then
                chkconfig --add redis >/dev/null 2>&1 || true
                chkconfig redis on >/dev/null 2>&1 || true
            elif command -v update-rc.d >/dev/null 2>&1; then
                update-rc.d redis defaults >/dev/null 2>&1 || true
            fi
            /etc/init.d/redis start
            ;;

        direct)
            mkdir -p "$RUN_DIR"
            chown "${REDIS_USER}:${REDIS_GROUP}" "$RUN_DIR"
            chmod 0755 "$RUN_DIR"
            run_as_redis_daemon
            ;;
    esac
}

restart_redis_service() {
    _old_bind="$1"
    _old_port="$2"
    _old_pass="$3"

    log_info "正在重启 Redis 服务（init 模式: $INIT_MODE）..."
    case "$INIT_MODE" in
        systemd)
            if [ -f /etc/systemd/system/redis.service ]; then
                systemctl restart redis.service
                return $?
            fi
            ;;
        openrc)
            if [ -f /etc/init.d/redis ]; then
                rc-service redis restart
                return $?
            fi
            ;;
        sysvinit)
            if [ -x /etc/init.d/redis ]; then
                /etc/init.d/redis restart
                return $?
            fi
            ;;
    esac

    # Direct fallback (or service file absent)
    stop_redis_by_pid_or_cli "$_old_bind" "$_old_port" "$_old_pass"
    mkdir -p "$RUN_DIR"
    chown "${REDIS_USER}:${REDIS_GROUP}" "$RUN_DIR"
    chmod 0755 "$RUN_DIR"
    run_as_redis_daemon
}

verify_health() {
    _vh_bind="$1"
    _vh_port="$2"
    _vh_pass="$3"
    PING_HOST="$(compute_ping_host "$_vh_bind")"

    log_info "正在等待 Redis 响应 PING (${PING_HOST}:${_vh_port})..."
    _attempt=0
    while [ "$_attempt" -lt 20 ]; do
        if [ -n "$_vh_pass" ]; then
            _pong="$("${PREFIX}/bin/redis-cli" -h "$PING_HOST" -p "$_vh_port" --no-auth-warning -a "$_vh_pass" PING 2>/dev/null || true)"
        else
            _pong="$("${PREFIX}/bin/redis-cli" -h "$PING_HOST" -p "$_vh_port" PING 2>/dev/null || true)"
        fi
        if [ "$_pong" = "PONG" ]; then
            log_info "Redis 健康检查通过 (PONG)。"
            return 0
        fi
        _attempt=$((_attempt + 1))
        sleep 1
    done

    log_err "Redis 未在 20 秒内响应 PONG。"
    if [ -r "$LOG_FILE" ]; then
        log_err "$LOG_FILE 最近 30 行日志:"
        tail -n 30 "$LOG_FILE" >&2 || true
    fi
    if [ "$INIT_MODE" = "systemd" ] && [ -f /etc/systemd/system/redis.service ]; then
        log_err "systemd 状态:"
        systemctl status --no-pager redis.service >&2 || true
    fi
    return 1
}

# ==============================================================================
# Reporting helpers
# ==============================================================================

detect_primary_ip() {
    _ip=""
    if command -v ip >/dev/null 2>&1; then
        _ip="$(ip -4 -o addr show scope global 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -n 1 || true)"
    fi
    if [ -z "$_ip" ] && command -v hostname >/dev/null 2>&1; then
        _ip="$(hostname -I 2>/dev/null | awk '{print $1}' || true)"
    fi
    if [ -z "$_ip" ] && command -v ifconfig >/dev/null 2>&1; then
        _ip="$(ifconfig 2>/dev/null | awk '/inet /{print $2}' | sed 's/^addr://' | awk '$1 != "127.0.0.1" {print; exit}' || true)"
    fi
    if [ -z "$_ip" ]; then
        _ip="127.0.0.1"
    fi
    printf '%s' "$_ip"
}

build_service_hints() {
    case "$INIT_MODE" in
        systemd)
            SVC_STATUS="systemctl status redis.service"
            SVC_RESTART="systemctl restart redis.service"
            SVC_STOP="systemctl stop redis.service"
            SVC_START="systemctl start redis.service"
            ;;
        openrc)
            SVC_STATUS="rc-service redis status"
            SVC_RESTART="rc-service redis restart"
            SVC_STOP="rc-service redis stop"
            SVC_START="rc-service redis start"
            ;;
        sysvinit)
            SVC_STATUS="/etc/init.d/redis status"
            SVC_RESTART="/etc/init.d/redis restart"
            SVC_STOP="/etc/init.d/redis stop"
            SVC_START="/etc/init.d/redis start"
            ;;
        direct)
            SVC_STATUS="cat ${PID_FILE} && ps -p \$(cat ${PID_FILE})"
            SVC_RESTART="kill -TERM \$(cat ${PID_FILE}) && ${PREFIX}/bin/redis-server ${CONF_FILE} --daemonize yes"
            if [ -n "$PASSWORD" ]; then
                SVC_STOP="${PREFIX}/bin/redis-cli -h ${PING_HOST} -p ${PORT} -a '${PASSWORD}' SHUTDOWN"
            else
                SVC_STOP="${PREFIX}/bin/redis-cli -h ${PING_HOST} -p ${PORT} SHUTDOWN"
            fi
            SVC_START="${PREFIX}/bin/redis-server ${CONF_FILE} --daemonize yes"
            ;;
    esac
}

build_firewall_hints() {
    FW_HINTS=""
    if command -v firewall-cmd >/dev/null 2>&1; then
        FW_HINTS="  firewall-cmd --permanent --add-port=${PORT}/tcp && firewall-cmd --reload"
    fi
    if command -v ufw >/dev/null 2>&1; then
        if [ -n "$FW_HINTS" ]; then
            FW_HINTS="${FW_HINTS}${CTRL_NL}  ufw allow ${PORT}/tcp"
        else
            FW_HINTS="  ufw allow ${PORT}/tcp"
        fi
    fi
    if [ -z "$FW_HINTS" ] && command -v iptables >/dev/null 2>&1; then
        FW_HINTS="  iptables -I INPUT -p tcp --dport ${PORT} -j ACCEPT"
    fi
    if [ -z "$FW_HINTS" ]; then
        FW_HINTS="  （未检测到防火墙命令行工具；如有防火墙或安全组，请放行 TCP ${PORT} 端口。）"
    fi
}

write_and_print_summary() {
    _summary_title="$1"
    REDIS_VER="$("${PREFIX}/bin/redis-server" --version 2>/dev/null | sed 's/  */ /g' || printf 'Redis (version unknown)')"
    HOST_IP="$(detect_primary_ip)"
    PING_HOST="$(compute_ping_host "$BIND_ADDR")"
    build_service_hints
    build_firewall_hints

    if [ -z "$PASSWORD" ]; then
        _pwd_line="（未设置）"
        _cli_line="${PREFIX}/bin/redis-cli -h ${HOST_IP} -p ${PORT} ping"
        _uri_line="redis://${HOST_IP}:${PORT}/0"
    else
        if [ "$PASSWORD_GENERATED" = "yes" ]; then
            _pwd_line="${PASSWORD} (自动生成, 24 位)"
        else
            _pwd_line="${PASSWORD} (自定义)"
        fi
        _cli_line="${PREFIX}/bin/redis-cli -h ${HOST_IP} -p ${PORT} -a '${PASSWORD}' ping"
        _uri_line="redis://:${PASSWORD}@${HOST_IP}:${PORT}/0"
    fi

    if [ -n "$MAXMEMORY" ]; then
        _mem_line="${MAXMEMORY} (策略: ${MAXMEMORY_POLICY})"
    else
        _mem_line="不限制"
    fi

    _persist_line="$(persistence_label "$PERSISTENCE")"

    REPORT="$(cat <<EOF
================================================================================
${_summary_title}
================================================================================
Redis 版本      : ${REDIS_VER}
操作系统        : ${OS_PRETTY}
内存分配器      : ${ALLOCATOR}
Init 系统       : ${INIT_MODE}
主机 IP         : ${HOST_IP}
绑定地址        : ${BIND_ADDR}
监听端口        : ${PORT}
访问密码        : ${_pwd_line}
最大内存        : ${_mem_line}
持久化模式      : ${_persist_line}
TCP Backlog     : ${TCP_BACKLOG}

快速测试与连接串:
  测试命令      : ${_cli_line}
  连接 URI      : ${_uri_line}

关键路径:
  二进制文件    : ${PREFIX}/bin/redis-server, ${PREFIX}/bin/redis-cli
  配置文件      : ${CONF_FILE}
  数据目录      : ${DATA_DIR}
  日志文件      : ${LOG_FILE}
  PID 文件      : ${PID_FILE}
  信息记录文件  : ${INFO_FILE} (chmod 600, root:root)

服务管理:
  启动          : ${SVC_START}
  停止          : ${SVC_STOP}
  重启          : ${SVC_RESTART}
  状态          : ${SVC_STATUS}

防火墙放行提示（脚本未自动修改防火墙）:
${FW_HINTS}
================================================================================
EOF
)"

    if [ -d "$CONF_DIR" ]; then
        _old_umask="$(umask)"
        umask 077
        printf '%s\n' "$REPORT" > "$INFO_FILE"
        chown root:root "$INFO_FILE" 2>/dev/null || true
        chmod 0600 "$INFO_FILE"
        umask "$_old_umask"
    fi

    printf '\n%s\n' "$REPORT"
}

# ==============================================================================
# Interactive selection helpers (policy & persistence)
# ==============================================================================

prompt_maxmemory_policy() {
    _cur_pol="$1"
    printf '\n请选择内存淘汰策略（当前默认: %s）:\n' "$_cur_pol"
    printf '  1) noeviction       内存满时拒绝写入（默认，安全）\n'
    printf '  2) allkeys-lru      所有键中淘汰最近最少使用\n'
    printf '  3) volatile-lru     设置了过期时间的键中淘汰 LRU\n'
    printf '  4) allkeys-lfu      所有键中淘汰最不经常使用\n'
    printf '  5) volatile-lfu     设置了过期时间的键中淘汰 LFU\n'
    printf '  6) allkeys-random   所有键中随机淘汰\n'
    printf '  7) volatile-random  设置了过期时间的键中随机淘汰\n'
    printf '  8) volatile-ttl     优先淘汰即将过期的键\n'
    while :; do
        if ! prompt_read "请选择编号 1-8 [直接回车保持 ${_cur_pol}]: "; then
            return 1
        fi
        case "$PROMPT_REPLY" in
            '')               SELECTED_POLICY="$_cur_pol"; return 0 ;;
            1|noeviction)     SELECTED_POLICY="noeviction"; return 0 ;;
            2|allkeys-lru)    SELECTED_POLICY="allkeys-lru"; return 0 ;;
            3|volatile-lru)   SELECTED_POLICY="volatile-lru"; return 0 ;;
            4|allkeys-lfu)    SELECTED_POLICY="allkeys-lfu"; return 0 ;;
            5|volatile-lfu)   SELECTED_POLICY="volatile-lfu"; return 0 ;;
            6|allkeys-random) SELECTED_POLICY="allkeys-random"; return 0 ;;
            7|volatile-random) SELECTED_POLICY="volatile-random"; return 0 ;;
            8|volatile-ttl)   SELECTED_POLICY="volatile-ttl"; return 0 ;;
            *)                printf '无效选择，请输入 1-8 或策略名称。\n' ;;
        esac
    done
}

prompt_persistence_mode() {
    _cur_pm="$1"
    printf '\n请选择持久化模式（当前默认: %s）:\n' "$_cur_pm"
    printf '  1) RDB + AOF 混合持久化（推荐，默认）\n'
    printf '  2) 仅 RDB 快照\n'
    printf '  3) 关闭持久化（纯缓存）\n'
    while :; do
        if ! prompt_read "请选择编号 1-3 [直接回车保持 ${_cur_pm}]: "; then
            return 1
        fi
        case "$PROMPT_REPLY" in
            '')       SELECTED_PERSIST="$_cur_pm"; return 0 ;;
            1|hybrid) SELECTED_PERSIST="hybrid"; return 0 ;;
            2|rdb)    SELECTED_PERSIST="rdb"; return 0 ;;
            3|none)   SELECTED_PERSIST="none"; return 0 ;;
            *)        printf '无效选择，请输入 1、2 或 3。\n' ;;
        esac
    done
}

# ==============================================================================
# Action 1: Install (interactive wizard + offline build)
# ==============================================================================

prompt_install_params() {
    while :; do
        printf '\n--------------------------------------------------------------------------------\n'
        printf 'Redis 安装参数配置（直接回车即可接受括号中的默认值）\n'
        printf '--------------------------------------------------------------------------------\n'

        # 1. Tarball path
        resolve_default_tarball || true
        while :; do
            if [ -n "$TARBALL" ]; then
                _tb_prompt="1) 源码包路径 [${TARBALL}]: "
            else
                _tb_prompt="1) 源码包路径（未自动检测到 redis-stable.tar.gz）: "
            fi
            if ! prompt_read "$_tb_prompt"; then
                return 1
            fi
            if [ -n "$PROMPT_REPLY" ]; then
                TARBALL="$PROMPT_REPLY"
            fi
            if [ -n "$TARBALL" ] && [ -r "$TARBALL" ]; then
                break
            fi
            log_warn "源码包不存在或不可读: ${TARBALL:-（空）}"
            TARBALL=""
        done

        # 2. Port (with live conflict check)
        while :; do
            if ! prompt_read "2) 监听端口 [${PORT}]: "; then
                return 1
            fi
            _in_port="${PROMPT_REPLY:-$PORT}"
            if ! is_valid_port "$_in_port"; then
                log_warn "端口必须是 1-65535 之间的整数。"
                continue
            fi
            if check_port_in_use "$_in_port"; then
                log_warn "端口 ${_in_port} 已被占用，请更换其他端口。"
                continue
            fi
            PORT="$_in_port"
            break
        done

        # 3. Bind address
        while :; do
            if ! prompt_read "3) 绑定地址（仅本机访问可填 127.0.0.1） [${BIND_ADDR}]: "; then
                return 1
            fi
            _in_bind="${PROMPT_REPLY:-$BIND_ADDR}"
            if ! is_valid_bind "$_in_bind"; then
                log_warn "绑定地址不能为空，且不能包含引号或换行符。"
                continue
            fi
            BIND_ADDR="$_in_bind"
            break
        done

        # 4. Password
        while :; do
            if [ "$CLI_PASSWORD_SET" = "yes" ] && [ -n "$PASSWORD" ]; then
                if ! prompt_read "4) 访问密码 [当前已指定，回车保留 / 输入新密码 / 输入 r 随机生成]: "; then
                    return 1
                fi
                case "$PROMPT_REPLY" in
                    '')
                        break
                        ;;
                    r|R|random)
                        PASSWORD="$(generate_random_password)" || die "生成随机密码失败。"
                        PASSWORD_GENERATED="yes"
                        CLI_PASSWORD_SET="no"
                        break
                        ;;
                    *)
                        if ! is_valid_password "$PROMPT_REPLY"; then
                            log_warn "密码不能包含空格、制表符、引号、反斜杠或换行符。"
                            continue
                        fi
                        PASSWORD="$PROMPT_REPLY"
                        PASSWORD_GENERATED="no"
                        CLI_PASSWORD_SET="yes"
                        break
                        ;;
                esac
            else
                if ! prompt_read "4) 访问密码 [直接回车自动生成 24 位随机密码]: "; then
                    return 1
                fi
                if [ -z "$PROMPT_REPLY" ]; then
                    PASSWORD="$(generate_random_password)" || die "生成随机密码失败。"
                    PASSWORD_GENERATED="yes"
                    break
                fi
                if ! is_valid_password "$PROMPT_REPLY"; then
                    log_warn "密码不能包含空格、制表符、引号、反斜杠或换行符。"
                    continue
                fi
                PASSWORD="$PROMPT_REPLY"
                PASSWORD_GENERATED="no"
                CLI_PASSWORD_SET="yes"
                break
            fi
        done

        # 5. Maxmemory & policy
        while :; do
            _mm_def="${MAXMEMORY:-不限制}"
            if ! prompt_read "5) 最大内存限制（如 512mb、2gb；填 none 取消限制） [${_mm_def}]: "; then
                return 1
            fi
            if [ -z "$PROMPT_REPLY" ]; then
                break
            fi
            case "$PROMPT_REPLY" in
                none|NONE|0|unlimited)
                    MAXMEMORY=""
                    break
                    ;;
                *)
                    if ! is_valid_maxmemory "$PROMPT_REPLY"; then
                        log_warn "最大内存不能包含空格、引号或特殊符号。"
                        continue
                    fi
                    MAXMEMORY="$PROMPT_REPLY"
                    break
                    ;;
            esac
        done

        if [ -n "$MAXMEMORY" ]; then
            if ! prompt_maxmemory_policy "$MAXMEMORY_POLICY"; then
                return 1
            fi
            MAXMEMORY_POLICY="$SELECTED_POLICY"
        fi

        # 6. Persistence
        if ! prompt_persistence_mode "$PERSISTENCE"; then
            return 1
        fi
        PERSISTENCE="$SELECTED_PERSIST"

        # Confirmation summary
        if [ "$PASSWORD_GENERATED" = "yes" ]; then
            _cf_pwd="${PASSWORD} (自动生成 24 位)"
        else
            _cf_pwd="${PASSWORD} (自定义)"
        fi
        if [ -n "$MAXMEMORY" ]; then
            _cf_mem="${MAXMEMORY} (策略: ${MAXMEMORY_POLICY})"
        else
            _cf_mem="不限制"
        fi

        printf '\n================================================================================\n'
        printf '请确认以下安装参数\n'
        printf '================================================================================\n'
        printf '源码包路径      : %s\n' "$TARBALL"
        printf '监听端口        : %s\n' "$PORT"
        printf '绑定地址        : %s\n' "$BIND_ADDR"
        printf '访问密码        : %s\n' "$_cf_pwd"
        printf '最大内存        : %s\n' "$_cf_mem"
        printf '持久化模式      : %s\n' "$(persistence_label "$PERSISTENCE")"
        printf '安装目录        : %s/bin, %s, %s, %s\n' "$PREFIX" "$CONF_DIR" "$DATA_DIR" "$LOG_DIR"
        printf '运行用户        : %s:%s\n' "$REDIS_USER" "$REDIS_GROUP"
        printf 'Init 模式       : %s\n' "$INIT_MODE"
        printf '离线依赖目录    : %s\n' "${PKGS_DIR:-自动检测 (./offline_pkgs ./pkgs ./deps)}"
        printf '================================================================================\n'

        if prompt_yes_no "确认以上参数并开始编译安装？[Y/n]: " "y"; then
            return 0
        fi
        if ! prompt_yes_no "是否重新输入参数？（选 n 取消本次安装）[Y/n]: " "y"; then
            log_info "已取消安装。"
            return 1
        fi
        # Reset auto-generated password so user can keep or re-generate cleanly
        if [ "$PASSWORD_GENERATED" = "yes" ]; then
            PASSWORD=""
        fi
    done
}

action_install() {
    detect_os
    detect_run_dir
    detect_init_mode

    log_info "正在检测现有 Redis 安装..."
    if ! check_install_artifacts; then
        log_err "已中止安装，未对系统做任何修改。如需卸载或改配，请使用对应菜单选项。"
        return 1
    fi

    if [ "$AUTO_YES" = "yes" ]; then
        resolve_default_tarball || {
            log_err "未找到 Redis 源码包，请将 redis-stable.tar.gz 放在脚本同目录或使用 --tarball 指定。"
            return 1
        }
        if [ ! -r "$TARBALL" ]; then
            log_err "源码包不可读: $TARBALL"
            return 1
        fi
        if check_port_in_use "$PORT"; then
            log_err "端口 $PORT 已被占用，请使用 --port 指定其他端口。"
            return 1
        fi
        if [ -z "$PASSWORD" ]; then
            PASSWORD="$(generate_random_password)" || {
                log_err "生成随机密码失败（请检查 /dev/urandom 或 openssl）。"
                return 1
            }
            PASSWORD_GENERATED="yes"
        fi
    else
        if [ ! -t 0 ]; then
            log_err "当前 stdin 不是交互式终端，请使用 -y / --yes 参数执行非交互安装。"
            return 1
        fi
        if ! prompt_install_params; then
            return 1
        fi
    fi

    ensure_build_deps || return 1
    build_and_install_redis || return 1
    setup_user_and_dirs || return 1
    apply_kernel_tuning
    write_redis_conf
    setup_and_start_service || {
        log_err "启动 Redis 服务失败。"
        return 1
    }
    if ! verify_health "$BIND_ADDR" "$PORT" "$PASSWORD"; then
        return 1
    fi
    write_and_print_summary "Redis 离线安装完成"
    return 0
}

# ==============================================================================
# Action 2: Configure (live modification + backup + auto-rollback)
# ==============================================================================

action_configure() {
    detect_os
    detect_run_dir
    detect_init_mode

    if [ ! -f "$CONF_FILE" ] || [ ! -x "${PREFIX}/bin/redis-server" ]; then
        log_err "未检测到已安装的 Redis（缺少 $CONF_FILE 或 ${PREFIX}/bin/redis-server），请先执行安装。"
        return 1
    fi

    OLD_PORT="$(read_conf_value port)"
    [ -n "$OLD_PORT" ] || OLD_PORT="$DEFAULT_PORT"
    OLD_BIND="$(read_conf_value bind)"
    [ -n "$OLD_BIND" ] || OLD_BIND="$DEFAULT_BIND"
    OLD_PASS="$(read_conf_value requirepass)"
    OLD_MAXMEM="$(read_conf_value maxmemory)"
    OLD_POLICY="$(read_conf_value maxmemory-policy)"
    [ -n "$OLD_POLICY" ] || OLD_POLICY="$DEFAULT_MAXMEMORY_POLICY"

    _old_aof="$(read_conf_value appendonly)"
    _old_save="$(read_conf_save_enabled)"
    if [ "$_old_aof" = "yes" ]; then
        OLD_PERSIST="hybrid"
    elif [ "$_old_save" = "enabled" ]; then
        OLD_PERSIST="rdb"
    else
        OLD_PERSIST="none"
    fi

    NEW_PORT="$OLD_PORT"
    NEW_BIND="$OLD_BIND"
    NEW_PASS="$OLD_PASS"
    NEW_PASS_GEN="no"
    NEW_MAXMEM="$OLD_MAXMEM"
    NEW_POLICY="$OLD_POLICY"
    NEW_PERSIST="$OLD_PERSIST"
    CHANGED="no"

    while :; do
        if [ -n "$NEW_PASS" ]; then
            if [ "$NEW_PASS_GEN" = "yes" ]; then
                _disp_pass="${NEW_PASS} (待生效: 新随机密码)"
            else
                _disp_pass="已设置（长度 ${#NEW_PASS} 位）"
            fi
        else
            _disp_pass="未设置"
        fi
        if [ -n "$NEW_MAXMEM" ]; then
            _disp_mem="${NEW_MAXMEM} (策略: ${NEW_POLICY})"
        else
            _disp_mem="不限制"
        fi

        printf '\n================================================================================\n'
        printf 'Redis 参数配置（修改后选择 6 保存并重启生效，失败将自动回滚）\n'
        printf '================================================================================\n'
        printf '  1) 监听端口       : %s\n' "$NEW_PORT"
        printf '  2) 绑定地址       : %s\n' "$NEW_BIND"
        printf '  3) 访问密码       : %s\n' "$_disp_pass"
        printf '  4) 最大内存/策略  : %s\n' "$_disp_mem"
        printf '  5) 持久化模式     : %s\n' "$(persistence_label "$NEW_PERSIST")"
        printf '  6) 保存配置并重启 Redis 使之生效\n'
        printf '  0) 放弃修改并返回\n'
        printf '================================================================================\n'

        if ! prompt_read "请选择操作 [0-6]: "; then
            log_info "已放弃修改。"
            return 0
        fi

        case "$PROMPT_REPLY" in
            1)
                if prompt_read "输入新的监听端口 [${NEW_PORT}]: "; then
                    _np="${PROMPT_REPLY:-$NEW_PORT}"
                    if ! is_valid_port "$_np"; then
                        log_warn "无效端口：必须是 1-65535 的整数。"
                    elif [ "$_np" != "$OLD_PORT" ] && check_port_in_use "$_np"; then
                        log_warn "端口 $_np 已被其他进程占用。"
                    else
                        if [ "$_np" != "$NEW_PORT" ]; then
                            NEW_PORT="$_np"
                            CHANGED="yes"
                        fi
                    fi
                fi
                ;;
            2)
                if prompt_read "输入新的绑定地址 [${NEW_BIND}]: "; then
                    _nb="${PROMPT_REPLY:-$NEW_BIND}"
                    if ! is_valid_bind "$_nb"; then
                        log_warn "绑定地址不能为空，且不能包含引号或换行符。"
                    else
                        if [ "$_nb" != "$NEW_BIND" ]; then
                            NEW_BIND="$_nb"
                            CHANGED="yes"
                        fi
                    fi
                fi
                ;;
            3)
                printf '\n密码修改方式:\n'
                printf '  1) 输入自定义密码\n'
                printf '  2) 自动生成新的 24 位随机密码\n'
                printf '  0) 取消\n'
                if prompt_read "请选择 [0-2]: "; then
                    case "$PROMPT_REPLY" in
                        1)
                            if prompt_read "输入新密码: "; then
                                if ! is_valid_password "$PROMPT_REPLY"; then
                                    log_warn "密码不能为空，且不能包含空格、制表符、引号、反斜杠或换行符。"
                                else
                                    NEW_PASS="$PROMPT_REPLY"
                                    NEW_PASS_GEN="no"
                                    CHANGED="yes"
                                fi
                            fi
                            ;;
                        2)
                            if _gen="$(generate_random_password)"; then
                                NEW_PASS="$_gen"
                                NEW_PASS_GEN="yes"
                                CHANGED="yes"
                                log_info "已生成新随机密码: $NEW_PASS"
                            else
                                log_err "生成随机密码失败。"
                            fi
                            ;;
                        0|'')
                            ;;
                        *)
                            log_warn "无效选择。"
                            ;;
                    esac
                fi
                ;;
            4)
                if prompt_read "输入最大内存（如 512mb、2gb；填 none 取消限制） [${NEW_MAXMEM:-不限制}]: "; then
                    case "$PROMPT_REPLY" in
                        '')
                            ;;
                        none|NONE|0|unlimited)
                            if [ -n "$NEW_MAXMEM" ]; then
                                NEW_MAXMEM=""
                                CHANGED="yes"
                            fi
                            ;;
                        *)
                            if ! is_valid_maxmemory "$PROMPT_REPLY"; then
                                log_warn "无效的内存值。"
                            else
                                NEW_MAXMEM="$PROMPT_REPLY"
                                CHANGED="yes"
                            fi
                            ;;
                    esac
                    if [ -n "$NEW_MAXMEM" ]; then
                        if prompt_maxmemory_policy "$NEW_POLICY"; then
                            if [ "$SELECTED_POLICY" != "$NEW_POLICY" ]; then
                                NEW_POLICY="$SELECTED_POLICY"
                                CHANGED="yes"
                            fi
                        fi
                    fi
                fi
                ;;
            5)
                if prompt_persistence_mode "$NEW_PERSIST"; then
                    if [ "$SELECTED_PERSIST" != "$NEW_PERSIST" ]; then
                        NEW_PERSIST="$SELECTED_PERSIST"
                        CHANGED="yes"
                    fi
                fi
                ;;
            6)
                if [ "$CHANGED" != "yes" ]; then
                    log_info "未做任何修改，无需重启。"
                    return 0
                fi

                _backup_conf="${CONF_FILE}.bak.$(date +%Y%m%d%H%M%S)"
                cp -p "$CONF_FILE" "$_backup_conf" || {
                    log_err "备份原配置文件失败，已取消修改。"
                    return 1
                }
                log_info "已备份原配置至: $_backup_conf"

                if ! update_redis_conf_managed "$NEW_BIND" "$NEW_PORT" "$NEW_PASS" "$NEW_MAXMEM" "$NEW_POLICY" "$NEW_PERSIST"; then
                    log_err "写入新配置失败，正在恢复备份..."
                    cp -p "$_backup_conf" "$CONF_FILE"
                    chown "${REDIS_USER}:${REDIS_GROUP}" "$CONF_FILE" 2>/dev/null || true
                    chmod 0640 "$CONF_FILE"
                    return 1
                fi

                _apply_ok=0
                if restart_redis_service "$OLD_BIND" "$OLD_PORT" "$OLD_PASS"; then
                    if verify_health "$NEW_BIND" "$NEW_PORT" "$NEW_PASS"; then
                        _apply_ok=1
                    fi
                fi

                if [ "$_apply_ok" -eq 0 ]; then
                    log_err "新配置应用或健康检查失败，正在自动回滚至原配置..."
                    cp -p "$_backup_conf" "$CONF_FILE"
                    chown "${REDIS_USER}:${REDIS_GROUP}" "$CONF_FILE" 2>/dev/null || true
                    chmod 0640 "$CONF_FILE"
                    if restart_redis_service "$NEW_BIND" "$NEW_PORT" "$NEW_PASS" && verify_health "$OLD_BIND" "$OLD_PORT" "$OLD_PASS"; then
                        log_warn "已成功回滚至原配置并恢复 Redis 运行。"
                    else
                        log_err "回滚后 Redis 仍未恢复正常，请手动检查 $LOG_FILE 和 $_backup_conf。"
                    fi
                    return 1
                fi

                # Update global vars and refresh saved install info file
                PORT="$NEW_PORT"
                BIND_ADDR="$NEW_BIND"
                PASSWORD="$NEW_PASS"
                PASSWORD_GENERATED="$NEW_PASS_GEN"
                MAXMEMORY="$NEW_MAXMEM"
                MAXMEMORY_POLICY="$NEW_POLICY"
                PERSISTENCE="$NEW_PERSIST"
                ALLOCATOR="$(read_conf_value allocator)"
                [ -n "$ALLOCATOR" ] || ALLOCATOR="installed"
                _cur_backlog="$(read_conf_value tcp-backlog)"
                [ -n "$_cur_backlog" ] && TCP_BACKLOG="$_cur_backlog"

                write_and_print_summary "Redis 参数更新完成并已生效"
                return 0
                ;;
            0)
                log_info "已放弃修改并返回。"
                return 0
                ;;
            *)
                log_warn "无效选项，请输入 0-6。"
                ;;
        esac
    done
}

# ==============================================================================
# Action 3: Uninstall
# ==============================================================================

action_uninstall() {
    detect_run_dir
    detect_init_mode

    _any_found=0
    for _check in \
        "${PREFIX}/bin/redis-server" \
        "$CONF_FILE" \
        /etc/systemd/system/redis.service \
        /etc/init.d/redis \
        "$SYSCTL_FILE"; do
        if [ -e "$_check" ] || [ -L "$_check" ]; then
            _any_found=1
            break
        fi
    done

    if [ "$_any_found" -eq 0 ]; then
        log_info "未检测到本脚本安装的 Redis 组件，无需卸载。"
        return 0
    fi

    printf '\n================================================================================\n'
    printf '将要移除以下 Redis 组件:\n'
    printf '  - 服务文件（/etc/systemd/system/redis.service 或 /etc/init.d/redis）\n'
    printf '  - 二进制文件（%s/bin/redis-{server,cli,benchmark,check-rdb,check-aof,sentinel}）\n' "$PREFIX"
    printf '  - 配置文件与备份（%s/redis.conf*、%s）\n' "$CONF_DIR" "$INFO_FILE"
    printf '  - 内核参数文件（%s）及运行目录（%s）\n' "$SYSCTL_FILE" "$RUN_DIR"
    printf '================================================================================\n'

    if [ "$AUTO_YES" != "yes" ]; then
        if ! prompt_yes_no "确认要卸载 Redis 吗？[y/N]: " "n"; then
            log_info "已取消卸载。"
            return 0
        fi
    fi

    _rm_data="no"
    _rm_log="no"
    _rm_user="no"
    if [ "$AUTO_YES" != "yes" ]; then
        if [ -d "$DATA_DIR" ] && prompt_yes_no "是否同时删除数据目录 ${DATA_DIR}？（将丢失持久化数据）[y/N]: " "n"; then
            _rm_data="yes"
        fi
        if [ -d "$LOG_DIR" ] && prompt_yes_no "是否同时删除日志目录 ${LOG_DIR}？[y/N]: " "n"; then
            _rm_log="yes"
        fi
        if id "$REDIS_USER" >/dev/null 2>&1 && prompt_yes_no "是否同时删除系统用户和用户组 ${REDIS_USER}？[y/N]: " "n"; then
            _rm_user="yes"
        fi
    fi

    _u_bind="$(read_conf_value bind)"
    _u_port="$(read_conf_value port)"
    _u_pass="$(read_conf_value requirepass)"
    [ -n "$_u_bind" ] || _u_bind="127.0.0.1"
    [ -n "$_u_port" ] || _u_port="$DEFAULT_PORT"

    log_info "正在停止并移除 Redis 服务..."
    if [ -f /etc/systemd/system/redis.service ] && command -v systemctl >/dev/null 2>&1; then
        systemctl stop redis.service >/dev/null 2>&1 || true
        systemctl disable redis.service >/dev/null 2>&1 || true
        rm -f /etc/systemd/system/redis.service
        systemctl daemon-reload >/dev/null 2>&1 || true
    fi
    if [ -f /etc/init.d/redis ]; then
        if command -v rc-service >/dev/null 2>&1 && [ -d /run/openrc ]; then
            rc-service redis stop >/dev/null 2>&1 || true
            rc-update del redis default >/dev/null 2>&1 || true
        else
            /etc/init.d/redis stop >/dev/null 2>&1 || true
            if command -v chkconfig >/dev/null 2>&1; then
                chkconfig redis off >/dev/null 2>&1 || true
                chkconfig --del redis >/dev/null 2>&1 || true
            elif command -v update-rc.d >/dev/null 2>&1; then
                update-rc.d -f redis remove >/dev/null 2>&1 || true
            fi
        fi
        rm -f /etc/init.d/redis
    fi

    stop_redis_by_pid_or_cli "$_u_bind" "$_u_port" "$_u_pass"

    log_info "正在移除 Redis 二进制文件..."
    for _bin in redis-server redis-cli redis-benchmark redis-check-rdb redis-check-aof redis-sentinel; do
        rm -f "${PREFIX}/bin/${_bin}"
    done

    log_info "正在移除配置与运行时文件..."
    rm -f "$CONF_FILE" "$INFO_FILE"
    rm -f "${CONF_DIR}"/redis.conf.bak.*
    if [ -d "$CONF_DIR" ]; then
        rmdir "$CONF_DIR" 2>/dev/null || true
    fi
    rm -f "$SYSCTL_FILE"
    rm -rf "$RUN_DIR"

    if [ "$_rm_data" = "yes" ]; then
        rm -rf "$DATA_DIR"
        _data_status="已删除"
    else
        _data_status="已保留 (${DATA_DIR})"
    fi

    if [ "$_rm_log" = "yes" ]; then
        rm -rf "$LOG_DIR"
        _log_status="已删除"
    else
        _log_status="已保留 (${LOG_DIR})"
    fi

    if [ "$_rm_user" = "yes" ]; then
        if command -v userdel >/dev/null 2>&1; then
            userdel "$REDIS_USER" >/dev/null 2>&1 || true
        elif command -v deluser >/dev/null 2>&1; then
            deluser "$REDIS_USER" >/dev/null 2>&1 || true
        fi
        if command -v groupdel >/dev/null 2>&1; then
            groupdel "$REDIS_GROUP" >/dev/null 2>&1 || true
        elif command -v delgroup >/dev/null 2>&1; then
            delgroup "$REDIS_GROUP" >/dev/null 2>&1 || true
        fi
        _user_status="已删除"
    else
        _user_status="已保留 (${REDIS_USER})"
    fi

    printf '\n================================================================================\n'
    printf 'Redis 卸载完成\n'
    printf '================================================================================\n'
    printf '服务 / 程序 / 配置 : 已移除\n'
    printf '数据目录           : %s\n' "$_data_status"
    printf '日志目录           : %s\n' "$_log_status"
    printf '系统用户           : %s\n' "$_user_status"
    printf '================================================================================\n'
    return 0
}

# ==============================================================================
# Action 4: Status & info view
# ==============================================================================

action_status() {
    detect_os
    detect_run_dir
    detect_init_mode

    printf '\n================================================================================\n'
    printf 'Redis 当前状态与配置信息\n'
    printf '================================================================================\n'
    printf '操作系统        : %s\n' "$OS_PRETTY"
    printf 'Init 系统       : %s\n' "$INIT_MODE"

    if [ -x "${PREFIX}/bin/redis-server" ]; then
        _ver="$("${PREFIX}/bin/redis-server" --version 2>/dev/null | sed 's/  */ /g' || printf '未知')"
        printf '安装状态        : 已安装 (%s)\n' "$_ver"
    else
        printf '安装状态        : 未安装\n'
    fi

    if is_redis_running; then
        printf '运行状态        : 运行中\n'
    else
        printf '运行状态        : 未运行\n'
    fi

    if [ -r "$CONF_FILE" ]; then
        _st_port="$(read_conf_value port)"
        _st_bind="$(read_conf_value bind)"
        _st_pass="$(read_conf_value requirepass)"
        _st_mem="$(read_conf_value maxmemory)"
        _st_pol="$(read_conf_value maxmemory-policy)"
        _st_aof="$(read_conf_value appendonly)"
        _st_save="$(read_conf_save_enabled)"
        if [ "$_st_aof" = "yes" ]; then
            _st_pm="hybrid"
        elif [ "$_st_save" = "enabled" ]; then
            _st_pm="rdb"
        else
            _st_pm="none"
        fi
        printf '监听端口        : %s\n' "${_st_port:-未知}"
        printf '绑定地址        : %s\n' "${_st_bind:-未知}"
        if [ -n "$_st_pass" ]; then
            printf '访问密码        : 已设置（长度 %s 位）\n' "${#_st_pass}"
        else
            printf '访问密码        : 未设置\n'
        fi
        if [ -n "$_st_mem" ]; then
            printf '最大内存        : %s (策略: %s)\n' "$_st_mem" "${_st_pol:-noeviction}"
        else
            printf '最大内存        : 不限制\n'
        fi
        printf '持久化模式      : %s\n' "$(persistence_label "$_st_pm")"
    fi

    printf '================================================================================\n'

    if [ -r "$INFO_FILE" ]; then
        printf '\n已保存的安装/配置记录 (%s):\n' "$INFO_FILE"
        cat "$INFO_FILE"
    fi
}

# ==============================================================================
# Interactive main menu
# ==============================================================================

show_main_menu() {
    detect_os
    detect_run_dir
    detect_init_mode

    while :; do
        if is_redis_installed; then
            if is_redis_running; then
                _menu_state="已安装（运行中）"
            else
                _menu_state="已安装（未运行）"
            fi
        else
            _menu_state="未安装"
        fi

        printf '\n================================================================================\n'
        printf 'Redis 离线管理脚本（跨 Linux 发行版）\n'
        printf '系统: %s | Init: %s | 状态: %s\n' "$OS_PRETTY" "$INIT_MODE" "$_menu_state"
        printf '================================================================================\n'
        printf '  1) 安装 Redis（离线源码编译安装，交互式确认参数）\n'
        printf '  2) 修改 Redis 参数配置（端口 / 绑定地址 / 密码 / 内存 / 持久化）\n'
        printf '  3) 卸载 Redis\n'
        printf '  4) 查看当前 Redis 状态与安装信息\n'
        printf '  0) 退出\n'
        printf '================================================================================\n'

        if ! prompt_read "请选择操作 [0-4]: "; then
            printf '\n'
            exit 0
        fi

        case "$PROMPT_REPLY" in
            1)
                action_install || true
                pause_enter
                ;;
            2)
                action_configure || true
                pause_enter
                ;;
            3)
                action_uninstall || true
                pause_enter
                ;;
            4)
                action_status || true
                pause_enter
                ;;
            0|q|Q|exit)
                log_info "已退出。"
                exit 0
                ;;
            *)
                log_warn "无效选项，请输入 0-4。"
                ;;
        esac
    done
}

# ==============================================================================
# Entrypoint
# ==============================================================================

main() {
    parse_args "$@"
    validate_cli_values

    case "$ACTION" in
        menu)
            show_main_menu
            ;;
        install)
            action_install
            ;;
        configure)
            action_configure
            ;;
        uninstall)
            action_uninstall
            ;;
        status)
            action_status
            ;;
    esac
}

main "$@"
