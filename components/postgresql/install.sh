#!/bin/sh
# ==============================================================================
# PostgreSQL 离线交互式一键安装 / 参数配置 / 卸载脚本 (跨 Linux 发行版, POSIX sh)
# 特点:
#   - 零网络请求，固定扫描脚本同级 packages/ 目录下的源码包并供用户选择
#   - 支持本地离线 .rpm / .deb / .apk 依赖包兜底
#   - 自动生成 24 位随机 postgres 超管密码并写入 0600 信息文件
#   - 自动配置 postgresql.conf（内存参数调优）与 pg_hba.conf（远程访问）
#   - 支持在线改配（备份+健康检查失败自动回滚）、安全卸载（默认保留数据与用户）、状态查看
# ==============================================================================

set -eu

# Defaults
DEFAULT_PORT="5432"
DEFAULT_LISTEN="*"
DEFAULT_REMOTE_CIDR="0.0.0.0/0"
DEFAULT_MAX_CONNECTIONS="200"
DEFAULT_AUTH_METHOD="scram-sha-256"

PG_USER="postgres"
PG_GROUP="postgres"
PREFIX="/usr/local/pgsql"
DATA_DIR="/var/lib/postgresql/data"
LOG_DIR="/var/log/postgresql"
LOG_FILE="/var/log/postgresql/postgresql.log"
INFO_DIR="/etc/postgresql"
INFO_FILE="/etc/postgresql/postgresql-install-info.txt"

# Control characters for safe POSIX validation (zero raw CR bytes in source)
CTRL_CR="$(printf '\r')"
CTRL_TAB="$(printf '\t')"
CTRL_NL='
'

# Runtime state
ACTION=""
EXPLICIT_ACTION="no"
AUTO_YES="no"

SCRIPT_DIR="$(cd -- "$(dirname -- "$0")" && pwd)"
DEFAULT_SCAN_DIR="${SCRIPT_DIR}/packages"
SCAN_DIR="$DEFAULT_SCAN_DIR"
EXPLICIT_FILE=""
PKGS_DIR=""

PORT="$DEFAULT_PORT"
LISTEN_ADDR="$DEFAULT_LISTEN"
PASSWORD=""
PASSWORD_GENERATED="no"
CLI_PASSWORD_SET="no"
REMOTE_CIDR="$DEFAULT_REMOTE_CIDR"
MAX_CONNECTIONS="$DEFAULT_MAX_CONNECTIONS"
SHARED_BUFFERS=""
EFFECTIVE_CACHE_SIZE=""
WORK_MEM="4MB"
MAINTENANCE_WORK_MEM="64MB"
AUTH_METHOD="$DEFAULT_AUTH_METHOD"

SELECTED_ARCHIVE=""
BUILD_TMP=""
INIT_MODE="direct"
OS_PRETTY="Unknown Linux"
PROMPT_REPLY=""
SVC_START=""
SVC_STOP=""
SVC_RESTART=""
SVC_STATUS=""
FW_HINTS=""

PG_CONF_START="# --- Managed by java-stack-offline-installer ---"
PG_CONF_END="# --- End managed by java-stack-offline-installer ---"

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

PostgreSQL 离线交互式管理脚本（安装 / 参数配置 / 卸载 / 状态查看）。
全程零网络请求。不带操作参数时将进入交互式主菜单。

操作选项:
  --install                      扫描 packages/ 选择安装包并交互式安装
  --configure                    修改已安装实例参数（备份 + 失败自动回滚）
  --uninstall                    卸载 PostgreSQL（默认保留数据、日志与用户）
  --status                       查看当前 PostgreSQL 状态与安装信息

参数选项:
  --dir <dir>                    固定扫描目录（默认: 脚本同级 packages/ 目录）
  --file <path>                  直接指定 PostgreSQL 源码包路径（跳过扫描）
  --pkgs-dir <dir>               离线依赖包目录（.rpm/.deb/.apk）
  --prefix <dir>                 安装前缀目录（默认: /usr/local/pgsql）
  --data-dir <dir>               数据目录（默认: /var/lib/postgresql/data）
  --port <port>                  监听端口（默认: 5432，范围: 1-65535）
  --listen <addr>                listen_addresses（默认: *）
  --password <pass>              postgres 超级用户密码（默认: 自动生成 24 位随机密码）
  --remote-cidr <cidr>           pg_hba.conf 远程放行网段（默认: 0.0.0.0/0，填 none 关闭远程）
  --auth-method <method>         认证方式: scram-sha-256 | md5（默认: 自动适配版本）
  --max-connections <n>          最大连接数（默认: 200）
  --shared-buffers <size>        shared_buffers（默认: 按内存 25% 自动推荐）
  --effective-cache-size <size>  effective_cache_size（默认: 按内存 50% 自动推荐）
  --work-mem <size>              work_mem（默认: 4MB）
  --maintenance-work-mem <size>  maintenance_work_mem（默认: 64MB）
  -y, --yes                      非交互确认模式
  -h, --help                     显示本帮助信息并退出

示例:
  sudo sh $(basename -- "$0")
  sudo sh $(basename -- "$0") --install --port 5432 --remote-cidr 10.0.0.0/8 -y
  sudo sh $(basename -- "$0") --configure
  sudo sh $(basename -- "$0") --status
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
# Validators & helpers
# ==============================================================================

is_valid_port() {
    _vp="$1"
    case "$_vp" in
        ''|*[!0-9]*) return 1 ;;
    esac
    [ "$_vp" -ge 1 ] && [ "$_vp" -le 65535 ]
}

is_positive_int() {
    case "$1" in
        ''|*[!0-9]*) return 1 ;;
    esac
    [ "$1" -ge 1 ]
}

is_valid_password() {
    _vpwd="$1"
    [ -n "$_vpwd" ] || return 1
    case "$_vpwd" in
        *"$CTRL_NL"*|*"$CTRL_CR"*|*"$CTRL_TAB"*|*' '*|*'"'*|*"'"*|*'\'*) return 1 ;;
    esac
    return 0
}

is_valid_pg_size() {
    _vps="$1"
    [ -n "$_vps" ] || return 1
    case "$_vps" in
        *[!0-9A-Za-z]*) return 1 ;;
    esac
    printf '%s' "$_vps" | grep -Eq '^[0-9]+(kB|MB|GB|TB|B|kb|mb|gb|tb|b)?$'
}

is_valid_cidr() {
    _vc="$1"
    if [ "$_vc" = "none" ] || [ "$_vc" = "all" ] || [ "$_vc" = "samenet" ] || [ "$_vc" = "samehost" ]; then
        return 0
    fi
    printf '%s' "$_vc" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+(/[0-9]+)?$' || \
    printf '%s' "$_vc" | grep -Eq '^[0-9A-Fa-f:]+(/[0-9]+)?$'
}

is_valid_auth_method() {
    case "$1" in
        scram-sha-256|md5) return 0 ;;
        *) return 1 ;;
    esac
}

is_safe_path() {
    _sp="$1"
    [ -n "$_sp" ] || return 1
    case "$_sp" in
        *"$CTRL_NL"*|*"$CTRL_CR"*|*"$CTRL_TAB"*) return 1 ;;
    esac
    return 0
}

is_valid_listen() {
    _vl="$1"
    [ -n "$_vl" ] || return 1
    case "$_vl" in
        *"$CTRL_NL"*|*"$CTRL_CR"*|*"'"*|*'"'*) return 1 ;;
    esac
    return 0
}

generate_random_password() {
    _gp=""
    if [ -r /dev/urandom ]; then
        _gp="$(LC_ALL=C tr -dc 'A-Za-z0-9' < /dev/urandom 2>/dev/null | dd bs=1 count=24 2>/dev/null || true)"
    fi
    if [ "${#_gp}" -ne 24 ]; then
        _gp="$(awk 'BEGIN{srand(); s="ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789"; out=""; for(i=0;i<24;i++){out=out substr(s,int(rand()*length(s))+1,1)}; print out}')"
    fi
    printf '%s' "$_gp"
}

detect_os() {
    if [ -r /etc/os-release ]; then
        _name="$(sed -n 's/^PRETTY_NAME=//p' /etc/os-release | head -n 1 | sed 's/^"//; s/"$//')"
        if [ -n "$_name" ]; then
            OS_PRETTY="$_name"
            return 0
        fi
    fi
    OS_PRETTY="$(uname -s 2>/dev/null || printf 'Linux') $(uname -m 2>/dev/null || printf '')"
}

detect_init_mode() {
    if command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ]; then
        INIT_MODE="systemd"
    elif command -v rc-service >/dev/null 2>&1 && [ -d /etc/init.d ]; then
        INIT_MODE="openrc"
    elif [ -d /etc/init.d ]; then
        INIT_MODE="sysvinit"
    else
        INIT_MODE="direct"
    fi
}

detect_cpu_jobs() {
    _jobs="$(nproc 2>/dev/null || getconf _NPROCESSORS_ONLN 2>/dev/null || printf '1')"
    case "$_jobs" in
        ''|*[!0-9]*) printf '1' ;;
        *) printf '%s' "$_jobs" ;;
    esac
}

# Returns host RAM in MB (fallback 1024 if unreadable)
detect_mem_mb() {
    if [ -r /proc/meminfo ]; then
        _kb="$(awk '/^MemTotal:/ {print $2; exit}' /proc/meminfo 2>/dev/null || printf '')"
        case "$_kb" in
            ''|*[!0-9]*) printf '1024' ;;
            *) printf '%s' "$((_kb / 1024))" ;;
        esac
    else
        printf '1024'
    fi
}

recommend_shared_buffers() {
    _rsb_mb="$1"
    case "$_rsb_mb" in
        ''|*[!0-9]*) _rsb_mb=1024 ;;
    esac
    _rsb_val=$((_rsb_mb / 4))
    if [ "$_rsb_val" -lt 128 ]; then
        _rsb_val=128
    elif [ "$_rsb_val" -gt 16384 ]; then
        _rsb_val=16384
    fi
    printf '%sMB' "$_rsb_val"
}

recommend_effective_cache_size() {
    _rec_mb="$1"
    case "$_rec_mb" in
        ''|*[!0-9]*) _rec_mb=1024 ;;
    esac
    _rec_val=$((_rec_mb / 2))
    if [ "$_rec_val" -lt 256 ]; then
        _rec_val=256
    fi
    printf '%sMB' "$_rec_val"
}

format_file_size() {
    _ffs_bytes="$(wc -c < "$1" 2>/dev/null | tr -d ' \t\r\n' || printf '0')"
    case "$_ffs_bytes" in
        ''|*[!0-9]*) printf '未知大小' ;;
        *)
            if [ "$_ffs_bytes" -ge 1048576 ]; then
                printf '%s MB' "$((_ffs_bytes / 1048576))"
            elif [ "$_ffs_bytes" -ge 1024 ]; then
                printf '%s KB' "$((_ffs_bytes / 1024))"
            else
                printf '%s B' "$_ffs_bytes"
            fi
            ;;
    esac
}

get_line_at() {
    printf '%s\n' "$1" | sed -n "${2}p"
}

require_root() {
    if [ "$(id -u)" -ne 0 ]; then
        die "此操作需要 root 权限，请使用 sudo 运行。"
    fi
}

# ==============================================================================
# CLI parsing
# ==============================================================================

set_action() {
    if [ "$EXPLICIT_ACTION" = "yes" ] && [ "$ACTION" != "$1" ]; then
        die "一次只能指定一个操作选项（已指定 --${ACTION}，冲突选项 --${1}）。"
    fi
    ACTION="$1"
    EXPLICIT_ACTION="yes"
}

parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --install) set_action "install"; shift ;;
            --configure) set_action "configure"; shift ;;
            --uninstall) set_action "uninstall"; shift ;;
            --status) set_action "status"; shift ;;
            --dir)
                [ "$#" -ge 2 ] || die "选项 --dir 需要一个目录参数。"
                SCAN_DIR="$2"; shift 2 ;;
            --file)
                [ "$#" -ge 2 ] || die "选项 --file 需要一个文件路径参数。"
                EXPLICIT_FILE="$2"; shift 2 ;;
            --pkgs-dir)
                [ "$#" -ge 2 ] || die "选项 --pkgs-dir 需要一个目录参数。"
                PKGS_DIR="$2"; shift 2 ;;
            --prefix)
                [ "$#" -ge 2 ] || die "选项 --prefix 需要一个目录参数。"
                PREFIX="$2"; shift 2 ;;
            --data-dir)
                [ "$#" -ge 2 ] || die "选项 --data-dir 需要一个目录参数。"
                DATA_DIR="$2"; shift 2 ;;
            --port)
                [ "$#" -ge 2 ] || die "选项 --port 需要一个端口参数。"
                PORT="$2"; shift 2 ;;
            --listen)
                [ "$#" -ge 2 ] || die "选项 --listen 需要一个地址参数。"
                LISTEN_ADDR="$2"; shift 2 ;;
            --password)
                [ "$#" -ge 2 ] || die "选项 --password 需要一个密码参数。"
                PASSWORD="$2"; CLI_PASSWORD_SET="yes"; shift 2 ;;
            --remote-cidr)
                [ "$#" -ge 2 ] || die "选项 --remote-cidr 需要一个网段参数。"
                REMOTE_CIDR="$2"; shift 2 ;;
            --auth-method)
                [ "$#" -ge 2 ] || die "选项 --auth-method 需要一个认证方式参数。"
                AUTH_METHOD="$2"; shift 2 ;;
            --max-connections)
                [ "$#" -ge 2 ] || die "选项 --max-connections 需要一个正整数。"
                MAX_CONNECTIONS="$2"; shift 2 ;;
            --shared-buffers)
                [ "$#" -ge 2 ] || die "选项 --shared-buffers 需要一个大小参数。"
                SHARED_BUFFERS="$2"; shift 2 ;;
            --effective-cache-size)
                [ "$#" -ge 2 ] || die "选项 --effective-cache-size 需要一个大小参数。"
                EFFECTIVE_CACHE_SIZE="$2"; shift 2 ;;
            --work-mem)
                [ "$#" -ge 2 ] || die "选项 --work-mem 需要一个大小参数。"
                WORK_MEM="$2"; shift 2 ;;
            --maintenance-work-mem)
                [ "$#" -ge 2 ] || die "选项 --maintenance-work-mem 需要一个大小参数。"
                MAINTENANCE_WORK_MEM="$2"; shift 2 ;;
            -y|--yes) AUTO_YES="yes"; shift ;;
            -h|--help) usage; exit 0 ;;
            *) die "未知参数: $1（使用 --help 查看用法）" ;;
        esac
    done
    [ -n "$ACTION" ] || ACTION="menu"
}

validate_cli_values() {
    is_safe_path "$SCAN_DIR" || die "非法的扫描目录: $SCAN_DIR"
    is_safe_path "$PREFIX" || die "非法的安装目录: $PREFIX"
    is_safe_path "$DATA_DIR" || die "非法的数据目录: $DATA_DIR"
    is_valid_port "$PORT" || die "非法端口号: $PORT（需为 1-65535）"
    is_valid_listen "$LISTEN_ADDR" || die "非法的 listen_addresses: $LISTEN_ADDR"
    if [ "$CLI_PASSWORD_SET" = "yes" ]; then
        is_valid_password "$PASSWORD" || die "密码不能包含空格、引号、反斜杠或控制字符。"
    fi
    is_valid_cidr "$REMOTE_CIDR" || die "非法的远程网段: $REMOTE_CIDR（示例: 0.0.0.0/0、10.0.0.0/8 或 none）"
    is_valid_auth_method "$AUTH_METHOD" || die "非法的认证方式: $AUTH_METHOD（支持 scram-sha-256 | md5）"
    is_positive_int "$MAX_CONNECTIONS" || die "非法的 max_connections: $MAX_CONNECTIONS"
    if [ -n "$SHARED_BUFFERS" ]; then
        is_valid_pg_size "$SHARED_BUFFERS" || die "非法的 shared_buffers: $SHARED_BUFFERS"
    fi
    if [ -n "$EFFECTIVE_CACHE_SIZE" ]; then
        is_valid_pg_size "$EFFECTIVE_CACHE_SIZE" || die "非法的 effective_cache_size: $EFFECTIVE_CACHE_SIZE"
    fi
    is_valid_pg_size "$WORK_MEM" || die "非法的 work_mem: $WORK_MEM"
    is_valid_pg_size "$MAINTENANCE_WORK_MEM" || die "非法的 maintenance_work_mem: $MAINTENANCE_WORK_MEM"
}

# ==============================================================================
# Archive scanning (fixed directory only)
# ==============================================================================

is_pg_archive_name() {
    _ipa_base="$(basename -- "$1" | tr '[:upper:]' '[:lower:]')"
    case "$_ipa_base" in
        *.tar.gz|*.tgz|*.tar.bz2|*.tar.xz) ;;
        *) return 1 ;;
    esac
    case "$_ipa_base" in
        *postgres*|*postgresql*) return 0 ;;
        *) return 1 ;;
    esac
}

scan_pg_archives() {
    [ -d "$SCAN_DIR" ] || return 0
    _spa_dir="$(cd -- "$SCAN_DIR" && pwd)"
    _spa_list=""
    for _spa_f in "$_spa_dir"/*; do
        [ -f "$_spa_f" ] || continue
        if is_pg_archive_name "$_spa_f"; then
            if [ -z "$_spa_list" ]; then
                _spa_list="$_spa_f"
            else
                _spa_list="${_spa_list}${CTRL_NL}${_spa_f}"
            fi
        fi
    done
    if [ -n "$_spa_list" ]; then
        printf '%s\n' "$_spa_list" | sort
    fi
}

select_pg_archive() {
    SELECTED_ARCHIVE=""
    if [ -n "$EXPLICIT_FILE" ]; then
        [ -r "$EXPLICIT_FILE" ] || die "PostgreSQL 安装包不存在或不可读: $EXPLICIT_FILE"
        SELECTED_ARCHIVE="$EXPLICIT_FILE"
        return 0
    fi

    if [ ! -d "$SCAN_DIR" ]; then
        if mkdir -p "$SCAN_DIR" 2>/dev/null; then
            log_info "已创建固定扫描目录: $SCAN_DIR"
        fi
        log_err "在目录 ${SCAN_DIR} 中未检测到任何 PostgreSQL 安装文件。"
        log_err "请将 PostgreSQL 源码包（postgresql-*.tar.gz / .tar.bz2 / .tar.xz）上传到该目录后重新运行。"
        return 1
    fi

    _sel_list="$(scan_pg_archives)"
    if [ -z "$_sel_list" ]; then
        log_err "在目录 ${SCAN_DIR} 中未检测到任何 PostgreSQL 安装文件。"
        log_err "请将 PostgreSQL 源码包（postgresql-*.tar.gz / .tar.bz2 / .tar.xz）上传到该目录后重新运行。"
        return 1
    fi

    _sel_count="$(printf '%s\n' "$_sel_list" | wc -l | tr -d ' \t\r\n')"
    printf '\n扫描到以下 %s 个 PostgreSQL 安装包：\n' "$_sel_count"
    _sel_i=1
    while [ "$_sel_i" -le "$_sel_count" ]; do
        _sel_path="$(get_line_at "$_sel_list" "$_sel_i")"
        printf '  %s) %s  (%s)\n' "$_sel_i" "$(basename -- "$_sel_path")" "$(format_file_size "$_sel_path")"
        _sel_i=$((_sel_i + 1))
    done

    if [ "$AUTO_YES" = "yes" ]; then
        if [ "$_sel_count" -eq 1 ]; then
            SELECTED_ARCHIVE="$(get_line_at "$_sel_list" 1)"
            log_info "非交互模式：自动选择唯一的 PostgreSQL 安装包: $(basename -- "$SELECTED_ARCHIVE")"
            return 0
        fi
        die "非交互模式（-y）下扫描到 ${_sel_count} 个 PostgreSQL 安装包，请使用 --file 指定具体文件。"
    fi

    while :; do
        if ! prompt_read "请选择要安装的 PostgreSQL 编号 [1-${_sel_count}] (默认 1，输入 q 取消): "; then
            return 1
        fi
        case "$PROMPT_REPLY" in
            '') SELECTED_ARCHIVE="$(get_line_at "$_sel_list" 1)"; return 0 ;;
            q|Q|0) log_info "已取消安装。"; return 1 ;;
            *)
                if is_positive_int "$PROMPT_REPLY" && [ "$PROMPT_REPLY" -le "$_sel_count" ]; then
                    SELECTED_ARCHIVE="$(get_line_at "$_sel_list" "$PROMPT_REPLY")"
                    return 0
                fi
                printf '请输入 1 到 %s 之间的编号，或输入 q 取消。\n' "$_sel_count"
                ;;
        esac
    done
}

# ==============================================================================
# Offline dependencies & source build
# ==============================================================================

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

ensure_build_deps() {
    _missing=""
    for _t in gcc make tar; do
        if ! command -v "$_t" >/dev/null 2>&1; then
            _missing="${_missing} ${_t}"
        fi
    done
    [ -z "$_missing" ] && return 0

    _pkg_dir="$(find_offline_pkgs_dir || true)"
    if [ -n "$_pkg_dir" ]; then
        log_warn "缺少编译工具:${_missing}，尝试从本地离线包目录安装: $_pkg_dir"
        if command -v rpm >/dev/null 2>&1 && ls "$_pkg_dir"/*.rpm >/dev/null 2>&1; then
            rpm -Uvh --nodeps --replacepkgs "$_pkg_dir"/*.rpm || true
        elif command -v dpkg >/dev/null 2>&1 && ls "$_pkg_dir"/*.deb >/dev/null 2>&1; then
            dpkg -i "$_pkg_dir"/*.deb || true
        elif command -v apk >/dev/null 2>&1 && ls "$_pkg_dir"/*.apk >/dev/null 2>&1; then
            apk add --allow-untrusted "$_pkg_dir"/*.apk || true
        fi
    fi

    _still_missing=""
    for _t in gcc make tar; do
        if ! command -v "$_t" >/dev/null 2>&1; then
            _still_missing="${_still_missing} ${_t}"
        fi
    done
    if [ -n "$_still_missing" ]; then
        die "缺少必要编译工具:${_still_missing}（离线环境请将对应 .rpm/.deb/.apk 放入 offline_pkgs/ 目录）。"
    fi
}

has_header() {
    _hh="$1"
    for _inc in /usr/include /usr/local/include; do
        if [ -r "${_inc}/${_hh}" ]; then
            return 0
        fi
    done
    return 1
}

build_and_install_pg() {
    ensure_build_deps
    BUILD_TMP="$(mktemp -d)"
    _extract_dir="${BUILD_TMP}/src"
    mkdir -p "$_extract_dir"

    log_info "解压源码包: $SELECTED_ARCHIVE"
    _lower="$(printf '%s' "$SELECTED_ARCHIVE" | tr '[:upper:]' '[:lower:]')"
    case "$_lower" in
        *.tar.gz|*.tgz) tar -xzf "$SELECTED_ARCHIVE" -C "$_extract_dir" ;;
        *.tar.bz2) tar -xjf "$SELECTED_ARCHIVE" -C "$_extract_dir" ;;
        *.tar.xz) tar -xJf "$SELECTED_ARCHIVE" -C "$_extract_dir" ;;
        *) die "不支持的源码包格式: $SELECTED_ARCHIVE" ;;
    esac

    _src_root="$(find "$_extract_dir" -maxdepth 2 -type f -name configure 2>/dev/null | head -n 1 | xargs -r dirname 2>/dev/null || true)"
    if [ -z "$_src_root" ]; then
        _cfg="$(find "$_extract_dir" -maxdepth 2 -type f -name configure 2>/dev/null | head -n 1 || true)"
        [ -n "$_cfg" ] || die "解压后未找到 configure 脚本，请确认这是 PostgreSQL 源码包。"
        _src_root="$(dirname -- "$_cfg")"
    fi

    _cfg_opts="--prefix=${PREFIX}"
    if ! has_header "readline/readline.h" && ! has_header "editline/readline.h"; then
        log_warn "未检测到 readline 开发头文件，使用 --without-readline 编译。"
        _cfg_opts="${_cfg_opts} --without-readline"
    fi
    if ! has_header "zlib.h"; then
        log_warn "未检测到 zlib 开发头文件，使用 --without-zlib 编译。"
        _cfg_opts="${_cfg_opts} --without-zlib"
    fi
    if ! has_header "unicode/ucnv.h"; then
        # PG 16+ defaults to ICU enabled; gracefully disable if missing offline
        if grep -q 'without-icu' "${_src_root}/configure" 2>/dev/null; then
            log_warn "未检测到 ICU 开发头文件，使用 --without-icu 编译。"
            _cfg_opts="${_cfg_opts} --without-icu"
        fi
    fi

    _jobs="$(detect_cpu_jobs)"
    log_info "开始编译 PostgreSQL (prefix=${PREFIX}, jobs=${_jobs})..."
    # shellcheck disable=SC2086
    (cd -- "$_src_root" && ./configure $_cfg_opts && make -j"$_jobs" && make install)

    rm -rf "$BUILD_TMP"
    BUILD_TMP=""
}

# ==============================================================================
# Configuration management (idempotent managed blocks)
# ==============================================================================

pg_major_version() {
    if [ -x "${PREFIX}/bin/postgres" ]; then
        _pv="$("${PREFIX}/bin/postgres" --version 2>/dev/null | sed 's/[^0-9.]//g' | cut -d. -f1 || printf '16')"
        case "$_pv" in
            ''|*[!0-9]*) printf '16' ;;
            *) printf '%s' "$_pv" ;;
        esac
    else
        printf '16'
    fi
}

read_pg_conf_value() {
    _rpc_file="$1"
    _rpc_key="$2"
    [ -r "$_rpc_file" ] || return 0
    sed -n "s/^[[:space:]]*${_rpc_key}[[:space:]]*=[[:space:]]*//p" "$_rpc_file" | tail -n 1 | sed "s/[[:space:]]*#.*$//; s/^'//; s/'$//; s/[[:space:]]*$//"
}

# Updates managed block in postgresql.conf idempotently
update_pg_conf_managed() {
    _upc_file="$1"
    _upc_listen="$2"
    _upc_port="$3"
    _upc_max_conn="$4"
    _upc_shared_buf="$5"
    _upc_eff_cache="$6"
    _upc_work_mem="$7"
    _upc_maint_mem="$8"
    _upc_log_dir="$9"

    _upc_tmp="${_upc_file}.tmp.$$"
    if [ -r "$_upc_file" ]; then
        awk -v s="$PG_CONF_START" -v e="$PG_CONF_END" '
            $0 == s { skip = 1; next }
            $0 == e { skip = 0; next }
            !skip { print }
        ' "$_upc_file" > "$_upc_tmp"
    else
        : > "$_upc_tmp"
    fi

    {
        printf '\n%s\n' "$PG_CONF_START"
        printf "listen_addresses = '%s'\n" "$_upc_listen"
        printf 'port = %s\n' "$_upc_port"
        printf 'max_connections = %s\n' "$_upc_max_conn"
        printf "shared_buffers = '%s'\n" "$_upc_shared_buf"
        printf "effective_cache_size = '%s'\n" "$_upc_eff_cache"
        printf "work_mem = '%s'\n" "$_upc_work_mem"
        printf "maintenance_work_mem = '%s'\n" "$_upc_maint_mem"
        printf 'logging_collector = on\n'
        printf "log_directory = '%s'\n" "$_upc_log_dir"
        printf "log_filename = 'postgresql-%%Y-%%m-%%d.log'\n"
        printf 'log_rotation_age = 1d\n'
        printf 'log_rotation_size = 100MB\n'
        printf '%s\n' "$PG_CONF_END"
    } >> "$_upc_tmp"

    mv -f "$_upc_tmp" "$_upc_file"
}

# Updates managed block in pg_hba.conf idempotently
update_pg_hba_managed() {
    _uph_file="$1"
    _uph_cidr="$2"
    _uph_method="$3"

    _uph_tmp="${_uph_file}.tmp.$$"
    if [ -r "$_uph_file" ]; then
        awk -v s="$PG_CONF_START" -v e="$PG_CONF_END" '
            $0 == s { skip = 1; next }
            $0 == e { skip = 0; next }
            !skip { print }
        ' "$_uph_file" > "$_uph_tmp"
    else
        : > "$_uph_tmp"
    fi

    {
        printf '\n%s\n' "$PG_CONF_START"
        if [ "$_uph_cidr" != "none" ]; then
            printf 'host    all             all             %-23s %s\n' "$_uph_cidr" "$_uph_method"
        fi
        printf '%s\n' "$PG_CONF_END"
    } >> "$_uph_tmp"

    mv -f "$_uph_tmp" "$_uph_file"
}

# ==============================================================================
# System user, initdb & service management
# ==============================================================================

setup_user_and_dirs() {
    if ! id "$PG_USER" >/dev/null 2>&1; then
        if command -v useradd >/dev/null 2>&1; then
            useradd -r -m -d /var/lib/postgresql -s /bin/sh "$PG_USER" 2>/dev/null || useradd -r -s /bin/sh "$PG_USER"
        elif command -v adduser >/dev/null 2>&1; then
            adduser -S -D -h /var/lib/postgresql "$PG_USER" 2>/dev/null || adduser -D "$PG_USER"
        else
            die "无法创建系统用户 ${PG_USER}（未找到 useradd/adduser）。"
        fi
    fi

    mkdir -p "$DATA_DIR" "$LOG_DIR" "$INFO_DIR"
    chown -R "${PG_USER}:${PG_GROUP}" "$DATA_DIR" "$LOG_DIR" 2>/dev/null || chown -R "$PG_USER" "$DATA_DIR" "$LOG_DIR"
    chmod 0700 "$DATA_DIR"
    chmod 0750 "$LOG_DIR"
}

run_as_pg() {
    if command -v su >/dev/null 2>&1; then
        su -s /bin/sh "$PG_USER" -c "$1"
    else
        sh -c "$1"
    fi
}

check_port_in_use() {
    _cp="$1"
    if command -v ss >/dev/null 2>&1; then
        ss -lnt 2>/dev/null | grep -q ":${_cp}[[:space:]]"
    elif command -v netstat >/dev/null 2>&1; then
        netstat -lnt 2>/dev/null | grep -q ":${_cp}[[:space:]]"
    else
        return 1
    fi
}

is_pg_installed() {
    [ -x "${PREFIX}/bin/postgres" ] && [ -x "${PREFIX}/bin/pg_ctl" ]
}

is_pg_running() {
    [ -r "${DATA_DIR}/postmaster.pid" ] || return 1
    _pid="$(head -n 1 "${DATA_DIR}/postmaster.pid" 2>/dev/null || printf '')"
    [ -n "$_pid" ] && kill -0 "$_pid" 2>/dev/null
}

setup_service_and_start() {
    detect_init_mode
    case "$INIT_MODE" in
        systemd)
            cat > /etc/systemd/system/postgresql.service <<EOF
[Unit]
Description=PostgreSQL database server
After=network.target

[Service]
Type=forking
User=${PG_USER}
Group=${PG_GROUP}
Environment=PGDATA=${DATA_DIR}
PIDFile=${DATA_DIR}/postmaster.pid
ExecStart=${PREFIX}/bin/pg_ctl start -D ${DATA_DIR} -l ${LOG_FILE} -s -o "-p ${PORT}"
ExecStop=${PREFIX}/bin/pg_ctl stop -D ${DATA_DIR} -s -m fast
ExecReload=${PREFIX}/bin/pg_ctl reload -D ${DATA_DIR} -s
TimeoutSec=300
Restart=on-failure

[Install]
WantedBy=multi-user.target
EOF
            systemctl daemon-reload
            systemctl enable postgresql.service >/dev/null 2>&1 || true
            systemctl restart postgresql.service
            SVC_START="systemctl start postgresql.service"
            SVC_STOP="systemctl stop postgresql.service"
            SVC_RESTART="systemctl restart postgresql.service"
            SVC_STATUS="systemctl status postgresql.service"
            ;;
        *)
            if is_pg_running; then
                run_as_pg "${PREFIX}/bin/pg_ctl -D '${DATA_DIR}' -m fast stop" >/dev/null 2>&1 || true
            fi
            run_as_pg "${PREFIX}/bin/pg_ctl -D '${DATA_DIR}' -l '${LOG_FILE}' start"
            SVC_START="su - ${PG_USER} -c \"${PREFIX}/bin/pg_ctl -D ${DATA_DIR} -l ${LOG_FILE} start\""
            SVC_STOP="su - ${PG_USER} -c \"${PREFIX}/bin/pg_ctl -D ${DATA_DIR} -m fast stop\""
            SVC_RESTART="su - ${PG_USER} -c \"${PREFIX}/bin/pg_ctl -D ${DATA_DIR} -l ${LOG_FILE} restart\""
            SVC_STATUS="su - ${PG_USER} -c \"${PREFIX}/bin/pg_ctl -D ${DATA_DIR} status\""
            ;;
    esac
}

restart_pg_service() {
    detect_init_mode
    if [ "$INIT_MODE" = "systemd" ] && [ -r /etc/systemd/system/postgresql.service ]; then
        systemctl restart postgresql.service
    else
        if is_pg_running; then
            run_as_pg "${PREFIX}/bin/pg_ctl -D '${DATA_DIR}' -m fast stop" >/dev/null 2>&1 || true
        fi
        run_as_pg "${PREFIX}/bin/pg_ctl -D '${DATA_DIR}' -l '${LOG_FILE}' start"
    fi
}

verify_health() {
    _vh_port="$1"
    _vh_i=0
    while [ "$_vh_i" -lt 15 ]; do
        if [ -x "${PREFIX}/bin/pg_isready" ]; then
            if "${PREFIX}/bin/pg_isready" -h 127.0.0.1 -p "$_vh_port" >/dev/null 2>&1; then
                return 0
            fi
        elif is_pg_running; then
            return 0
        fi
        sleep 1
        _vh_i=$((_vh_i + 1))
    done
    return 1
}

build_firewall_hints() {
    FW_HINTS=""
    if command -v firewall-cmd >/dev/null 2>&1; then
        FW_HINTS="sudo firewall-cmd --permanent --add-port=${PORT}/tcp && sudo firewall-cmd --reload"
    elif command -v ufw >/dev/null 2>&1; then
        FW_HINTS="sudo ufw allow ${PORT}/tcp"
    else
        FW_HINTS="sudo iptables -I INPUT -p tcp --dport ${PORT} -j ACCEPT"
    fi
}

write_install_info() {
    mkdir -p "$INFO_DIR"
    _old_umask="$(umask)"
    umask 077
    cat > "$INFO_FILE" <<EOF
PostgreSQL 安装/配置汇总 ($(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null || printf 'unknown'))
安装目录         : ${PREFIX}
数据目录         : ${DATA_DIR}
日志目录         : ${LOG_DIR}
监听地址         : ${LISTEN_ADDR}
监听端口         : ${PORT}
超级用户         : ${PG_USER}
超级用户密码     : ${PASSWORD:-<未变更>}
远程放行网段     : ${REMOTE_CIDR} (${AUTH_METHOD})
max_connections  : ${MAX_CONNECTIONS}
shared_buffers   : ${SHARED_BUFFERS}
effective_cache  : ${EFFECTIVE_CACHE_SIZE}
work_mem         : ${WORK_MEM}
maintenance_mem  : ${MAINTENANCE_WORK_MEM}
启动命令         : ${SVC_START}
停止命令         : ${SVC_STOP}
重启命令         : ${SVC_RESTART}
状态命令         : ${SVC_STATUS}
防火墙放行参考   : ${FW_HINTS}
EOF
    umask "$_old_umask"
    chmod 0600 "$INFO_FILE"
}

# ==============================================================================
# Core actions
# ==============================================================================

init_recommended_mem() {
    _mem_mb="$(detect_mem_mb)"
    [ -n "$SHARED_BUFFERS" ] || SHARED_BUFFERS="$(recommend_shared_buffers "$_mem_mb")"
    [ -n "$EFFECTIVE_CACHE_SIZE" ] || EFFECTIVE_CACHE_SIZE="$(recommend_effective_cache_size "$_mem_mb")"
}

action_install() {
    require_root
    detect_os
    init_recommended_mem

    if ! select_pg_archive; then
        return 1
    fi

    if [ "$AUTO_YES" != "yes" ]; then
        prompt_read "监听端口 [${PORT}]: " && [ -n "$PROMPT_REPLY" ] && PORT="$PROMPT_REPLY"
        is_valid_port "$PORT" || die "非法端口号: $PORT"
        prompt_read "监听地址 listen_addresses [${LISTEN_ADDR}]: " && [ -n "$PROMPT_REPLY" ] && LISTEN_ADDR="$PROMPT_REPLY"
        prompt_read "远程访问网段 pg_hba.conf [${REMOTE_CIDR}，填 none 关闭]: " && [ -n "$PROMPT_REPLY" ] && REMOTE_CIDR="$PROMPT_REPLY"
        is_valid_cidr "$REMOTE_CIDR" || die "非法的远程网段: $REMOTE_CIDR"
        prompt_read "最大连接数 [${MAX_CONNECTIONS}]: " && [ -n "$PROMPT_REPLY" ] && MAX_CONNECTIONS="$PROMPT_REPLY"
        is_positive_int "$MAX_CONNECTIONS" || die "非法的 max_connections: $MAX_CONNECTIONS"
        prompt_read "shared_buffers [${SHARED_BUFFERS}]: " && [ -n "$PROMPT_REPLY" ] && SHARED_BUFFERS="$PROMPT_REPLY"
        prompt_read "effective_cache_size [${EFFECTIVE_CACHE_SIZE}]: " && [ -n "$PROMPT_REPLY" ] && EFFECTIVE_CACHE_SIZE="$PROMPT_REPLY"
        if [ "$CLI_PASSWORD_SET" != "yes" ]; then
            prompt_read "postgres 超管密码 [留空自动生成 24 位随机密码]: "
            if [ -n "$PROMPT_REPLY" ]; then
                is_valid_password "$PROMPT_REPLY" || die "密码不能包含空格、引号、反斜杠或控制字符。"
                PASSWORD="$PROMPT_REPLY"
            fi
        fi
    fi

    if check_port_in_use "$PORT"; then
        log_warn "检测到端口 ${PORT} 已被占用，请确认是否继续。"
        if [ "$AUTO_YES" != "yes" ] && ! prompt_yes_no "仍要继续安装吗? [y/N]: " "n"; then
            return 0
        fi
    fi

    if [ -z "$PASSWORD" ]; then
        PASSWORD="$(generate_random_password)"
        PASSWORD_GENERATED="yes"
    fi

    build_and_install_pg
    setup_user_and_dirs

    _major="$(pg_major_version)"
    if [ "$_major" -lt 10 ] 2>/dev/null; then
        AUTH_METHOD="md5"
    fi

    if [ ! -f "${DATA_DIR}/PG_VERSION" ]; then
        _pwfile="$(mktemp)"
        chmod 0600 "$_pwfile"
        printf '%s' "$PASSWORD" > "$_pwfile"
        chown "$PG_USER" "$_pwfile" 2>/dev/null || true
        log_info "初始化数据库集群 (data=${DATA_DIR}, auth=${AUTH_METHOD})..."
        run_as_pg "${PREFIX}/bin/initdb -D '${DATA_DIR}' -E UTF8 --username='${PG_USER}' --pwfile='${_pwfile}' --auth-local=peer --auth-host='${AUTH_METHOD}'"
        rm -f "$_pwfile"
    else
        log_warn "数据目录已包含 PG_VERSION，跳过 initdb。"
    fi

    update_pg_conf_managed "${DATA_DIR}/postgresql.conf" "$LISTEN_ADDR" "$PORT" "$MAX_CONNECTIONS" "$SHARED_BUFFERS" "$EFFECTIVE_CACHE_SIZE" "$WORK_MEM" "$MAINTENANCE_WORK_MEM" "$LOG_DIR"
    update_pg_hba_managed "${DATA_DIR}/pg_hba.conf" "$REMOTE_CIDR" "$AUTH_METHOD"
    chown "${PG_USER}:${PG_GROUP}" "${DATA_DIR}/postgresql.conf" "${DATA_DIR}/pg_hba.conf" 2>/dev/null || true

    setup_service_and_start
    if ! verify_health "$PORT"; then
        die "PostgreSQL 启动后健康检查失败，请检查日志: ${LOG_FILE}"
    fi

    build_firewall_hints
    write_install_info

    printf '\n================================================================================\n'
    printf 'PostgreSQL 安装成功\n'
    printf '================================================================================\n'
    printf '版本信息     : %s\n' "$("${PREFIX}/bin/postgres" --version 2>/dev/null || printf '未知')"
    printf '监听地址端口 : %s:%s\n' "$LISTEN_ADDR" "$PORT"
    printf '超级用户     : %s\n' "$PG_USER"
    if [ "$PASSWORD_GENERATED" = "yes" ]; then
        printf '随机密码     : %s (已保存至 %s)\n' "$PASSWORD" "$INFO_FILE"
    fi
    printf '远程网段     : %s (%s)\n' "$REMOTE_CIDR" "$AUTH_METHOD"
    printf '防火墙提示   : %s\n' "$FW_HINTS"
    printf '================================================================================\n'
}

action_configure() {
    require_root
    is_pg_installed || die "未检测到已安装的 PostgreSQL (${PREFIX})。"
    [ -r "${DATA_DIR}/postgresql.conf" ] || die "未找到配置文件: ${DATA_DIR}/postgresql.conf"

    init_recommended_mem
    _cur_port="$(read_pg_conf_value "${DATA_DIR}/postgresql.conf" "port")"
    _cur_listen="$(read_pg_conf_value "${DATA_DIR}/postgresql.conf" "listen_addresses")"
    _cur_max="$(read_pg_conf_value "${DATA_DIR}/postgresql.conf" "max_connections")"
    _cur_sb="$(read_pg_conf_value "${DATA_DIR}/postgresql.conf" "shared_buffers")"
    _cur_ec="$(read_pg_conf_value "${DATA_DIR}/postgresql.conf" "effective_cache_size")"

    PORT="${_cur_port:-$PORT}"
    LISTEN_ADDR="${_cur_listen:-$LISTEN_ADDR}"
    MAX_CONNECTIONS="${_cur_max:-$MAX_CONNECTIONS}"
    SHARED_BUFFERS="${_cur_sb:-$SHARED_BUFFERS}"
    EFFECTIVE_CACHE_SIZE="${_cur_ec:-$EFFECTIVE_CACHE_SIZE}"

    if [ "$AUTO_YES" != "yes" ]; then
        prompt_read "监听端口 [${PORT}]: " && [ -n "$PROMPT_REPLY" ] && PORT="$PROMPT_REPLY"
        is_valid_port "$PORT" || die "非法端口号: $PORT"
        prompt_read "listen_addresses [${LISTEN_ADDR}]: " && [ -n "$PROMPT_REPLY" ] && LISTEN_ADDR="$PROMPT_REPLY"
        prompt_read "远程访问网段 [${REMOTE_CIDR}，填 none 关闭]: " && [ -n "$PROMPT_REPLY" ] && REMOTE_CIDR="$PROMPT_REPLY"
        is_valid_cidr "$REMOTE_CIDR" || die "非法的远程网段: $REMOTE_CIDR"
        prompt_read "max_connections [${MAX_CONNECTIONS}]: " && [ -n "$PROMPT_REPLY" ] && MAX_CONNECTIONS="$PROMPT_REPLY"
        is_positive_int "$MAX_CONNECTIONS" || die "非法的 max_connections: $MAX_CONNECTIONS"
        prompt_read "shared_buffers [${SHARED_BUFFERS}]: " && [ -n "$PROMPT_REPLY" ] && SHARED_BUFFERS="$PROMPT_REPLY"
        prompt_read "effective_cache_size [${EFFECTIVE_CACHE_SIZE}]: " && [ -n "$PROMPT_REPLY" ] && EFFECTIVE_CACHE_SIZE="$PROMPT_REPLY"
    fi

    _ts="$(date '+%Y%m%d%H%M%S' 2>/dev/null || printf 'bak')"
    _pg_bak="${DATA_DIR}/postgresql.conf.bak.${_ts}"
    _hba_bak="${DATA_DIR}/pg_hba.conf.bak.${_ts}"
    cp -p "${DATA_DIR}/postgresql.conf" "$_pg_bak"
    cp -p "${DATA_DIR}/pg_hba.conf" "$_hba_bak"
    log_info "已备份配置: $_pg_bak , $_hba_bak"

    update_pg_conf_managed "${DATA_DIR}/postgresql.conf" "$LISTEN_ADDR" "$PORT" "$MAX_CONNECTIONS" "$SHARED_BUFFERS" "$EFFECTIVE_CACHE_SIZE" "$WORK_MEM" "$MAINTENANCE_WORK_MEM" "$LOG_DIR"
    update_pg_hba_managed "${DATA_DIR}/pg_hba.conf" "$REMOTE_CIDR" "$AUTH_METHOD"

    if ! restart_pg_service || ! verify_health "$PORT"; then
        log_err "改配后启动或健康检查失败，正在自动回滚配置..."
        cp -p "$_pg_bak" "${DATA_DIR}/postgresql.conf"
        cp -p "$_hba_bak" "${DATA_DIR}/pg_hba.conf"
        restart_pg_service || true
        die "已回滚至原配置，请检查日志: ${LOG_FILE}"
    fi

    build_firewall_hints
    write_install_info
    log_info "PostgreSQL 参数配置已更新并重启生效 (${LISTEN_ADDR}:${PORT})。"
}

action_uninstall() {
    require_root
    if [ "$AUTO_YES" != "yes" ]; then
        if ! prompt_yes_no "确认卸载 PostgreSQL（数据目录 ${DATA_DIR}、日志目录 ${LOG_DIR} 和用户 ${PG_USER} 将保留）? [y/N]: " "n"; then
            log_info "已取消卸载。"
            return 0
        fi
    fi

    if command -v systemctl >/dev/null 2>&1 && [ -r /etc/systemd/system/postgresql.service ]; then
        systemctl stop postgresql.service >/dev/null 2>&1 || true
        systemctl disable postgresql.service >/dev/null 2>&1 || true
        rm -f /etc/systemd/system/postgresql.service
        systemctl daemon-reload >/dev/null 2>&1 || true
    elif is_pg_running; then
        run_as_pg "${PREFIX}/bin/pg_ctl -D '${DATA_DIR}' -m fast stop" >/dev/null 2>&1 || true
    fi

    if [ -d "$PREFIX" ]; then
        rm -rf "$PREFIX"
        log_info "已删除程序目录: $PREFIX"
    fi
    log_info "卸载完成。已保留数据目录 (${DATA_DIR})、日志目录 (${LOG_DIR}) 与系统用户 (${PG_USER})。"
}

action_status() {
    detect_os
    detect_init_mode
    printf '\n================================================================================\n'
    printf 'PostgreSQL 当前状态与配置信息\n'
    printf '================================================================================\n'
    printf '操作系统        : %s\n' "$OS_PRETTY"
    printf 'Init 系统       : %s\n' "$INIT_MODE"
    if is_pg_installed; then
        printf '安装状态        : 已安装 (%s)\n' "$("${PREFIX}/bin/postgres" --version 2>/dev/null || printf '未知')"
    else
        printf '安装状态        : 未安装\n'
    fi
    if is_pg_running; then
        printf '运行状态        : 运行中\n'
    else
        printf '运行状态        : 未运行\n'
    fi
    if [ -r "${DATA_DIR}/postgresql.conf" ]; then
        printf '监听地址        : %s\n' "$(read_pg_conf_value "${DATA_DIR}/postgresql.conf" "listen_addresses")"
        printf '监听端口        : %s\n' "$(read_pg_conf_value "${DATA_DIR}/postgresql.conf" "port")"
        printf 'max_connections : %s\n' "$(read_pg_conf_value "${DATA_DIR}/postgresql.conf" "max_connections")"
        printf 'shared_buffers  : %s\n' "$(read_pg_conf_value "${DATA_DIR}/postgresql.conf" "shared_buffers")"
    fi
    printf '================================================================================\n'
    if [ -r "$INFO_FILE" ]; then
        printf '\n已保存的安装/配置记录 (%s):\n' "$INFO_FILE"
        cat "$INFO_FILE"
    fi
}

show_main_menu() {
    detect_os
    detect_init_mode
    while :; do
        if is_pg_installed; then
            if is_pg_running; then
                _state="已安装（运行中）"
            else
                _state="已安装（未运行）"
            fi
        else
            _state="未安装"
        fi
        printf '\n================================================================================\n'
        printf 'PostgreSQL 离线管理脚本（跨 Linux 发行版）\n'
        printf '系统: %s | Init: %s | 状态: %s\n' "$OS_PRETTY" "$INIT_MODE" "$_state"
        printf '================================================================================\n'
        printf '  1) 安装 PostgreSQL（扫描 packages/ 选择源码包并交互确认参数）\n'
        printf '  2) 修改 PostgreSQL 参数配置（端口 / 监听 / 远程网段 / 内存）\n'
        printf '  3) 卸载 PostgreSQL\n'
        printf '  4) 查看当前 PostgreSQL 状态与安装信息\n'
        printf '  0) 退出\n'
        printf '================================================================================\n'

        if ! prompt_read "请选择操作 [0-4]: "; then
            printf '\n'
            exit 0
        fi
        case "$PROMPT_REPLY" in
            1) action_install || true; pause_enter ;;
            2) action_configure || true; pause_enter ;;
            3) action_uninstall || true; pause_enter ;;
            4) action_status || true; pause_enter ;;
            0|q|Q|exit) log_info "已退出。"; exit 0 ;;
            *) log_warn "无效选项，请输入 0-4。" ;;
        esac
    done
}

main() {
    parse_args "$@"
    validate_cli_values
    case "$ACTION" in
        menu) show_main_menu ;;
        install) action_install ;;
        configure) action_configure ;;
        uninstall) action_uninstall ;;
        status) action_status ;;
    esac
}

main "$@"
