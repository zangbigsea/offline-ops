#!/bin/sh
# ==============================================================================
# JDK 离线交互式一键安装 / 多版本切换 / 环境变量配置 / 卸载脚本 (POSIX sh)
# 特点:
#   - 零网络请求，自动扫描指定/当前目录下的 JDK 压缩包并供用户选择
#   - 支持 .tar.gz / .tgz / .tar.xz / .tar.bz2 / .zip / .rpm 格式
#   - 自动识别主机与安装包架构（x64 / aarch64），过滤 Windows .exe 等非 Linux 包
#   - 自动识别 JDK 根目录、安装至统一目录并维护 current 软链
#   - 自动配置 JAVA_HOME / PATH（幂等，兼容 JDK 8 的 JRE_HOME）
#   - 可选联动 update-alternatives / alternatives（如系统支持）
#   - 支持多版本共存、切换、状态查看与安全卸载
# ==============================================================================

set -eu

# Defaults
DEFAULT_INSTALL_DIR="/usr/local/java"
DEFAULT_PROFILE_FILE="/etc/profile.d/java.sh"
DEFAULT_CURRENT_LINK_NAME="current"

# Control characters for safe POSIX validation (zero raw CR bytes in source)
CTRL_CR="$(printf '\r')"
CTRL_TAB="$(printf '\t')"
CTRL_NL='
'

# Runtime state
ACTION=""
EXPLICIT_ACTION="no"
AUTO_YES="no"

SCAN_DIR=""
EXPLICIT_DIR="no"
EXPLICIT_FILE=""
INSTALL_DIR="$DEFAULT_INSTALL_DIR"
PROFILE_FILE="$DEFAULT_PROFILE_FILE"
SETUP_ENV="yes"
SETUP_ALTERNATIVES="yes"

SCRIPT_DIR="$(cd -- "$(dirname -- "$0")" && pwd)"
DEFAULT_SCAN_DIR="${SCRIPT_DIR}/packages"
SCAN_DIR="$DEFAULT_SCAN_DIR"
WORK_TMP=""
PROMPT_REPLY=""
OS_PRETTY="Unknown Linux"

cleanup() {
    if [ -n "$WORK_TMP" ] && [ -d "$WORK_TMP" ]; then
        rm -rf "$WORK_TMP"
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

JDK 离线交互式管理脚本（扫描选择安装 / 多版本切换 / 环境变量配置 / 卸载 / 状态查看）。
全程零网络请求。不带操作参数时将进入交互式主菜单。

操作选项:
  --install                 扫描目录下 JDK 压缩包并选择安装
  --switch                  切换已安装的默认 JDK 版本
  --status                  查看已安装 JDK 与环境变量状态
  --uninstall               卸载已安装的 JDK 版本

参数选项:
  --dir <dir>               指定固定扫描目录（默认: 脚本同级 packages/ 目录）
  --file <path>             直接指定要安装的 JDK 压缩包路径（跳过扫描选择）
  --install-dir <dir>       JDK 安装根目录（默认: /usr/local/java）
  --profile <path>          环境变量配置文件路径（默认: /etc/profile.d/java.sh）
  --no-env                  跳过环境变量配置文件写入
  --no-alternatives         跳过 update-alternatives / alternatives 注册
  -y, --yes                 非交互确认模式（仅扫描到 1 个包或指定 --file 时自动安装）
  -h, --help                显示本帮助信息并退出

示例:
  sudo sh $(basename -- "$0")
  sudo sh $(basename -- "$0") --install
  sudo sh $(basename -- "$0") --install --dir /opt/packages
  sudo sh $(basename -- "$0") --install --file ./OpenJDK17U-jdk_x64_linux.tar.gz -y
  sudo sh $(basename -- "$0") --switch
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
# Validation & utility helpers
# ==============================================================================

is_safe_path() {
    _sp="$1"
    [ -n "$_sp" ] || return 1
    case "$_sp" in
        *"$CTRL_NL"*|*"$CTRL_CR"*|*"$CTRL_TAB"*) return 1 ;;
    esac
    return 0
}

is_positive_int() {
    case "$1" in
        ''|*[!0-9]*) return 1 ;;
    esac
    [ "$1" -ge 1 ]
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

format_file_size() {
    _ffs_path="$1"
    _ffs_bytes="$(wc -c < "$_ffs_path" 2>/dev/null | tr -d ' \t\r\n' || printf '0')"
    case "$_ffs_bytes" in
        ''|*[!0-9]*)
            printf '未知大小'
            return 0
            ;;
    esac
    if [ "$_ffs_bytes" -ge 1048576 ]; then
        _ffs_mb=$((_ffs_bytes / 1048576))
        printf '%s MB' "$_ffs_mb"
    elif [ "$_ffs_bytes" -ge 1024 ]; then
        _ffs_kb=$((_ffs_bytes / 1024))
        printf '%s KB' "$_ffs_kb"
    else
        printf '%s B' "$_ffs_bytes"
    fi
}

strip_archive_ext() {
    _sae="$1"
    case "$_sae" in
        *.tar.gz) printf '%s' "${_sae%.tar.gz}" ;;
        *.tgz) printf '%s' "${_sae%.tgz}" ;;
        *.tar.xz) printf '%s' "${_sae%.tar.xz}" ;;
        *.tar.bz2) printf '%s' "${_sae%.tar.bz2}" ;;
        *.zip) printf '%s' "${_sae%.zip}" ;;
        *.rpm) printf '%s' "${_sae%.rpm}" ;;
        *) printf '%s' "$_sae" ;;
    esac
}

is_supported_archive() {
    _isa_lower="$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')"
    case "$_isa_lower" in
        *.tar.gz|*.tgz|*.tar.xz|*.tar.bz2|*.zip|*.rpm) return 0 ;;
        *) return 1 ;;
    esac
}

detect_host_arch() {
    _dha_raw="$(uname -m 2>/dev/null || printf 'unknown')"
    case "$_dha_raw" in
        x86_64|amd64) printf 'x64' ;;
        aarch64|arm64) printf 'aarch64' ;;
        i386|i486|i586|i686) printf 'x86' ;;
        *) printf '%s' "$_dha_raw" ;;
    esac
}

detect_file_arch() {
    _dfa_lower="$(basename -- "$1" | tr '[:upper:]' '[:lower:]')"
    case "$_dfa_lower" in
        *x86_64*|*amd64*|*x64*) printf 'x64' ;;
        *aarch64*|*arm64*) printf 'aarch64' ;;
        *i386*|*i586*|*i686*|*x86*) printf 'x86' ;;
        *) printf '' ;;
    esac
}

is_jdk_archive_name() {
    _ija_base="$(basename -- "$1")"
    is_supported_archive "$_ija_base" || return 1
    _ija_lower="$(printf '%s' "$_ija_base" | tr '[:upper:]' '[:lower:]')"
    case "$_ija_lower" in
        *jdk*|*openjdk*|*temurin*|*corretto*|*zulu*|*graalvm*|*dragonwell*|*bisheng*|*semeru*|*bellsoft*|*liberica*|*oracle*|*jbr*|*java*)
            return 0
            ;;
        *)
            return 1
            ;;
    esac
}

check_write_access() {
    _cwa_dir="$1"
    if [ "$(id -u)" -eq 0 ]; then
        return 0
    fi
    if [ -d "$_cwa_dir" ]; then
        if [ -w "$_cwa_dir" ]; then
            return 0
        fi
    else
        _cwa_parent="$(dirname -- "$_cwa_dir")"
        while [ "$_cwa_parent" != "/" ] && [ ! -e "$_cwa_parent" ]; do
            _cwa_parent="$(dirname -- "$_cwa_parent")"
        done
        if [ -w "$_cwa_parent" ]; then
            return 0
        fi
    fi
    die "当前用户无权写入 ${_cwa_dir}。请使用 sudo 运行，或通过 --install-dir / --profile 指定可写路径。"
}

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
            --install)
                set_action "install"
                shift
                ;;
            --switch)
                set_action "switch"
                shift
                ;;
            --status)
                set_action "status"
                shift
                ;;
            --uninstall)
                set_action "uninstall"
                shift
                ;;
            --dir)
                [ "$#" -ge 2 ] || die "选项 --dir 需要一个目录参数。"
                SCAN_DIR="$2"
                EXPLICIT_DIR="yes"
                shift 2
                ;;
            --file)
                [ "$#" -ge 2 ] || die "选项 --file 需要一个文件路径参数。"
                EXPLICIT_FILE="$2"
                shift 2
                ;;
            --install-dir)
                [ "$#" -ge 2 ] || die "选项 --install-dir 需要一个目录参数。"
                INSTALL_DIR="$2"
                shift 2
                ;;
            --profile)
                [ "$#" -ge 2 ] || die "选项 --profile 需要一个文件路径参数。"
                PROFILE_FILE="$2"
                shift 2
                ;;
            --no-env)
                SETUP_ENV="no"
                shift
                ;;
            --no-alternatives)
                SETUP_ALTERNATIVES="no"
                shift
                ;;
            -y|--yes)
                AUTO_YES="yes"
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
        ACTION="menu"
    fi
}

validate_cli_values() {
    is_safe_path "$INSTALL_DIR" || die "非法的安装目录路径: $INSTALL_DIR"
    is_safe_path "$PROFILE_FILE" || die "非法的环境变量文件路径: $PROFILE_FILE"
    if [ "$EXPLICIT_DIR" = "yes" ]; then
        is_safe_path "$SCAN_DIR" || die "非法的扫描目录路径: $SCAN_DIR"
        [ -d "$SCAN_DIR" ] || die "扫描目录不存在: $SCAN_DIR"
    fi
    if [ -n "$EXPLICIT_FILE" ]; then
        is_safe_path "$EXPLICIT_FILE" || die "非法的压缩包路径: $EXPLICIT_FILE"
    fi
    # Trim trailing slash on INSTALL_DIR (unless root "/")
    if [ "$INSTALL_DIR" != "/" ]; then
        INSTALL_DIR="$(printf '%s' "$INSTALL_DIR" | sed 's:/*$::')"
    fi
}

# ==============================================================================
# Archive scanning & selection
# ==============================================================================

# Prints matching JDK archive paths in SCAN_DIR (one per line, sorted)
scan_jdk_archives() {
    [ -d "$SCAN_DIR" ] || return 0
    _sja_dir="$(cd -- "$SCAN_DIR" && pwd)"
    _sja_list=""

    for _sja_f in "$_sja_dir"/*; do
        [ -f "$_sja_f" ] || continue
        if is_jdk_archive_name "$_sja_f"; then
            if [ -z "$_sja_list" ]; then
                _sja_list="$_sja_f"
            else
                _sja_list="${_sja_list}${CTRL_NL}${_sja_f}"
            fi
        fi
    done

    if [ -n "$_sja_list" ]; then
        printf '%s\n' "$_sja_list" | sort
    fi
}

get_line_at() {
    _gla_text="$1"
    _gla_idx="$2"
    printf '%s\n' "$_gla_text" | sed -n "${_gla_idx}p"
}

select_jdk_archive() {
    SELECTED_ARCHIVE=""

    if [ -n "$EXPLICIT_FILE" ]; then
        [ -r "$EXPLICIT_FILE" ] || die "JDK 安装包不存在或不可读: $EXPLICIT_FILE"
        is_supported_archive "$EXPLICIT_FILE" || die "不支持的安装包格式: $EXPLICIT_FILE（支持 .tar.gz / .tgz / .tar.xz / .tar.bz2 / .zip / .rpm）"
        SELECTED_ARCHIVE="$EXPLICIT_FILE"
        return 0
    fi

    if [ ! -d "$SCAN_DIR" ]; then
        if mkdir -p "$SCAN_DIR" 2>/dev/null; then
            log_info "已创建固定扫描目录: $SCAN_DIR"
        fi
        log_err "在目录 ${SCAN_DIR} 中未检测到任何 JDK 安装文件。"
        log_err "请将 Linux JDK 安装文件（.tar.gz / .tgz / .tar.xz / .tar.bz2 / .zip / .rpm）上传到该目录后重新运行。"
        return 1
    fi

    _sel_list="$(scan_jdk_archives)"
    if [ -z "$_sel_list" ]; then
        log_err "在目录 ${SCAN_DIR} 中未检测到任何 JDK 安装文件。"
        log_err "请将 Linux JDK 安装文件（.tar.gz / .tgz / .tar.xz / .tar.bz2 / .zip / .rpm）上传到该目录后重新运行。"
        return 1
    fi

    _sel_host_arch="$(detect_host_arch)"
    _sel_count="$(printf '%s\n' "$_sel_list" | wc -l | tr -d ' \t\r\n')"

    printf '\n当前主机架构: %s | 扫描到以下 %s 个 Linux JDK 安装包：\n' "$_sel_host_arch" "$_sel_count"
    _sel_i=1
    while [ "$_sel_i" -le "$_sel_count" ]; do
        _sel_path="$(get_line_at "$_sel_list" "$_sel_i")"
        _sel_size="$(format_file_size "$_sel_path")"
        _sel_farch="$(detect_file_arch "$_sel_path")"
        _sel_arch_tag=""
        if [ -n "$_sel_farch" ]; then
            if [ "$_sel_farch" = "$_sel_host_arch" ]; then
                _sel_arch_tag=" [${_sel_farch}, 架构匹配]"
            else
                _sel_arch_tag=" [${_sel_farch}, 与当前主机不匹配]"
            fi
        fi
        printf '  %s) %s  (%s)%s\n' "$_sel_i" "$(basename -- "$_sel_path")" "$_sel_size" "$_sel_arch_tag"
        printf '     路径: %s\n' "$_sel_path"
        _sel_i=$((_sel_i + 1))
    done

    if [ "$AUTO_YES" = "yes" ]; then
        if [ "$_sel_count" -eq 1 ]; then
            SELECTED_ARCHIVE="$(get_line_at "$_sel_list" 1)"
            log_info "非交互模式：自动选择唯一的 JDK 安装包: $(basename -- "$SELECTED_ARCHIVE")"
            return 0
        fi
        die "非交互模式（-y）下扫描到 ${_sel_count} 个 JDK 安装包，请使用 --file 指定具体文件。"
    fi

    while :; do
        if ! prompt_read "请选择要安装的 JDK 编号 [1-${_sel_count}] (默认 1，输入 q 取消): "; then
            return 1
        fi
        case "$PROMPT_REPLY" in
            '')
                SELECTED_ARCHIVE="$(get_line_at "$_sel_list" 1)"
                return 0
                ;;
            q|Q|0)
                log_info "已取消安装。"
                return 1
                ;;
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
# Archive extraction & JDK root detection
# ==============================================================================

extract_archive() {
    _ea_file="$1"
    _ea_dest="$2"
    mkdir -p "$_ea_dest"

    _ea_lower="$(printf '%s' "$_ea_file" | tr '[:upper:]' '[:lower:]')"
    case "$_ea_lower" in
        *.tar.gz|*.tgz)
            command -v tar >/dev/null 2>&1 || die "缺少 tar 命令，无法解压 $_ea_file"
            tar -xzf "$_ea_file" -C "$_ea_dest"
            ;;
        *.tar.xz)
            command -v tar >/dev/null 2>&1 || die "缺少 tar 命令，无法解压 $_ea_file"
            tar -xJf "$_ea_file" -C "$_ea_dest"
            ;;
        *.tar.bz2)
            command -v tar >/dev/null 2>&1 || die "缺少 tar 命令，无法解压 $_ea_file"
            tar -xjf "$_ea_file" -C "$_ea_dest"
            ;;
        *.zip)
            command -v unzip >/dev/null 2>&1 || die "缺少 unzip 命令，无法解压 $_ea_file"
            unzip -q "$_ea_file" -d "$_ea_dest"
            ;;
        *.rpm)
            if command -v rpm2cpio >/dev/null 2>&1 && command -v cpio >/dev/null 2>&1; then
                _ea_abs="$(cd -- "$(dirname -- "$_ea_file")" && pwd)/$(basename -- "$_ea_file")"
                (cd -- "$_ea_dest" && rpm2cpio "$_ea_abs" | cpio -idmu --quiet)
            else
                die "解压 .rpm 格式 JDK 需要 rpm2cpio 和 cpio 命令（请先安装，或使用 .tar.gz 包）。"
            fi
            ;;
        *)
            die "不支持的安装包格式: $_ea_file"
            ;;
    esac
}

find_jdk_root() {
    _fjr_dir="$1"
    if [ -x "${_fjr_dir}/bin/java" ]; then
        printf '%s' "$_fjr_dir"
        return 0
    fi
    _fjr_found="$(find "$_fjr_dir" -maxdepth 4 -type f -name java -path '*/bin/java' 2>/dev/null | head -n 1 || true)"
    if [ -n "$_fjr_found" ]; then
        _fjr_bin="$(dirname -- "$_fjr_found")"
        dirname -- "$_fjr_bin"
        return 0
    fi
    return 1
}

read_java_version_short() {
    _rjvs_home="$1"
    if [ ! -x "${_rjvs_home}/bin/java" ]; then
        printf '不可执行'
        return 0
    fi
    _rjvs_out="$("${_rjvs_home}/bin/java" -version 2>&1 | head -n 1 || true)"
    if [ -n "$_rjvs_out" ]; then
        printf '%s' "$_rjvs_out"
    else
        printf '未知版本'
    fi
}

# ==============================================================================
# Environment profile & alternatives configuration
# ==============================================================================

current_link_path() {
    printf '%s/%s' "$INSTALL_DIR" "$DEFAULT_CURRENT_LINK_NAME"
}

write_env_profile() {
    _wep_home="$1"
    _wep_dir="$(dirname -- "$PROFILE_FILE")"
    mkdir -p "$_wep_dir"

    _wep_tmp="${PROFILE_FILE}.tmp.$$"
    {
        printf '# Managed by java-stack-offline-installer (components/jdk/install.sh)\n'
        printf '# Do not edit manually; re-run install.sh --switch to change active JDK.\n'
        printf 'export JAVA_HOME="%s"\n' "$_wep_home"
        if [ -d "${_wep_home}/jre" ]; then
            printf 'export JRE_HOME="%s/jre"\n' "$_wep_home"
        fi
        printf 'case ":${PATH}:" in\n'
        printf '    *:"${JAVA_HOME}/bin":*) ;;\n'
        printf '    *) export PATH="${JAVA_HOME}/bin:${PATH}" ;;\n'
        printf 'esac\n'
    } > "$_wep_tmp"
    chmod 0644 "$_wep_tmp"
    mv -f "$_wep_tmp" "$PROFILE_FILE"
    log_info "已写入环境变量配置: $PROFILE_FILE"
}

register_alternatives() {
    _ra_home="$1"
    [ "$SETUP_ALTERNATIVES" = "yes" ] || return 0
    if [ "$(id -u)" -ne 0 ]; then
        log_info "当前为非 root 用户，跳过 alternatives 注册。"
        return 0
    fi

    _ra_cmd=""
    if command -v update-alternatives >/dev/null 2>&1; then
        _ra_cmd="update-alternatives"
    elif command -v alternatives >/dev/null 2>&1; then
        _ra_cmd="alternatives"
    else
        log_info "未检测到 update-alternatives/alternatives，仅通过 ${PROFILE_FILE} 配置环境变量。"
        return 0
    fi

    for _ra_tool in java javac jar keytool; do
        _ra_bin="${_ra_home}/bin/${_ra_tool}"
        if [ -x "$_ra_bin" ]; then
            "$_ra_cmd" --install "/usr/bin/${_ra_tool}" "$_ra_tool" "$_ra_bin" 2000 >/dev/null 2>&1 || true
            "$_ra_cmd" --set "$_ra_tool" "$_ra_bin" >/dev/null 2>&1 || true
        fi
    done
    log_info "已通过 ${_ra_cmd} 更新默认 Java 命令。"
}

set_active_jdk() {
    _saj_target="$1"
    [ -d "$_saj_target" ] || die "JDK 目录不存在: $_saj_target"
    [ -x "${_saj_target}/bin/java" ] || die "无效的 JDK 目录（未找到可执行 bin/java）: $_saj_target"

    _saj_link="$(current_link_path)"
    rm -f "$_saj_link"
    ln -s "$_saj_target" "$_saj_link"
    log_info "已更新默认软链: ${_saj_link} -> ${_saj_target}"

    if [ "$SETUP_ENV" = "yes" ]; then
        write_env_profile "$_saj_link"
    fi
    register_alternatives "$_saj_target"
}

# Lists installed JDK directories under INSTALL_DIR (excluding the "current" symlink)
list_installed_jdks() {
    [ -d "$INSTALL_DIR" ] || return 0
    _lij_list=""
    for _lij_d in "$INSTALL_DIR"/*; do
        [ -d "$_lij_d" ] || continue
        [ -L "$_lij_d" ] && continue
        if [ -x "${_lij_d}/bin/java" ]; then
            if [ -z "$_lij_list" ]; then
                _lij_list="$_lij_d"
            else
                _lij_list="${_lij_list}${CTRL_NL}${_lij_d}"
            fi
        fi
    done
    if [ -n "$_lij_list" ]; then
        printf '%s\n' "$_lij_list" | sort
    fi
}

get_active_jdk_target() {
    _gaj_link="$(current_link_path)"
    if [ -L "$_gaj_link" ] && [ -d "$_gaj_link" ]; then
        (cd -- "$_gaj_link" && pwd -P) 2>/dev/null || printf ''
    fi
}

print_activation_hint() {
    printf '\n================================================================================\n'
    printf 'JDK 配置完成\n'
    printf '================================================================================\n'
    _pah_active="$(get_active_jdk_target)"
    if [ -n "$_pah_active" ]; then
        printf '当前激活目录 : %s\n' "$_pah_active"
        printf '默认软链     : %s\n' "$(current_link_path)"
        printf 'Java 版本    : %s\n' "$(read_java_version_short "$_pah_active")"
    fi
    if [ "$SETUP_ENV" = "yes" ]; then
        printf '环境变量文件 : %s\n' "$PROFILE_FILE"
        printf '\n提示: 子进程无法直接修改当前终端的环境变量，请执行以下命令立即生效:\n'
        printf '  . %s\n' "$PROFILE_FILE"
        printf '  java -version\n'
    fi
    printf '================================================================================\n'
}

# ==============================================================================
# Core actions
# ==============================================================================

action_install() {
    detect_os
    if ! select_jdk_archive; then
        return 1
    fi

    _inst_host_arch="$(detect_host_arch)"
    _inst_file_arch="$(detect_file_arch "$SELECTED_ARCHIVE")"
    if [ -n "$_inst_file_arch" ] && [ "$_inst_file_arch" != "$_inst_host_arch" ]; then
        log_warn "所选安装包架构 (${_inst_file_arch}) 与当前主机架构 (${_inst_host_arch}) 不一致！"
        if [ "$AUTO_YES" = "yes" ]; then
            log_warn "非交互模式下继续安装（请确保环境兼容）。"
        elif ! prompt_yes_no "架构不一致可能导致 java 无法运行，仍要继续安装吗? [y/N]: " "n"; then
            log_info "已取消安装。"
            return 0
        fi
    fi

    check_write_access "$INSTALL_DIR"
    if [ "$SETUP_ENV" = "yes" ]; then
        check_write_access "$(dirname -- "$PROFILE_FILE")"
    fi

    _inst_archive_base="$(basename -- "$SELECTED_ARCHIVE")"
    _inst_default_name="$(strip_archive_ext "$_inst_archive_base")"
    log_info "准备解压: $SELECTED_ARCHIVE"

    WORK_TMP="$(mktemp -d)"
    _inst_extract_dir="${WORK_TMP}/extract"
    extract_archive "$SELECTED_ARCHIVE" "$_inst_extract_dir"

    _inst_src_root="$(find_jdk_root "$_inst_extract_dir" || true)"
    [ -n "$_inst_src_root" ] || die "解压后未找到 bin/java，请确认这是有效的 JDK 安装包: $_inst_archive_base"

    _inst_dir_name="$(basename -- "$_inst_src_root")"
    if [ "$_inst_dir_name" = "extract" ] || [ -z "$_inst_dir_name" ]; then
        _inst_dir_name="$_inst_default_name"
    fi
    _inst_target="${INSTALL_DIR}/${_inst_dir_name}"

    if [ -e "$_inst_target" ]; then
        if [ "$AUTO_YES" = "yes" ]; then
            log_warn "目标目录已存在，非交互模式下将覆盖: $_inst_target"
            rm -rf "$_inst_target"
        else
            if prompt_yes_no "目标目录已存在 (${_inst_target})，是否覆盖安装? [y/N]: " "n"; then
                rm -rf "$_inst_target"
            else
                log_info "已取消覆盖安装。"
                rm -rf "$WORK_TMP"
                WORK_TMP=""
                return 0
            fi
        fi
    fi

    mkdir -p "$INSTALL_DIR"
    mv "$_inst_src_root" "$_inst_target"
    rm -rf "$WORK_TMP"
    WORK_TMP=""

    # Verify extracted java binary runs
    _inst_ver="$(read_java_version_short "$_inst_target")"
    log_info "已安装到: $_inst_target"
    log_info "版本校验: $_inst_ver"

    _inst_set_default="yes"
    if [ "$AUTO_YES" != "yes" ]; then
        if ! prompt_yes_no "是否将其设为默认 JDK 并配置环境变量 (${PROFILE_FILE})? [Y/n]: " "y"; then
            _inst_set_default="no"
        fi
    fi

    if [ "$_inst_set_default" = "yes" ]; then
        set_active_jdk "$_inst_target"
        print_activation_hint
    else
        log_info "已保留为独立版本，未变更当前默认 JDK。后续可执行 --switch 切换。"
    fi
}

action_switch() {
    _sw_list="$(list_installed_jdks)"
    if [ -z "$_sw_list" ]; then
        log_warn "在 ${INSTALL_DIR} 下未找到任何已安装的 JDK。"
        return 1
    fi
    _sw_active="$(get_active_jdk_target)"
    _sw_count="$(printf '%s\n' "$_sw_list" | wc -l | tr -d ' \t\r\n')"

    printf '\n已安装的 JDK 版本（%s）：\n' "$INSTALL_DIR"
    _sw_i=1
    while [ "$_sw_i" -le "$_sw_count" ]; do
        _sw_path="$(get_line_at "$_sw_list" "$_sw_i")"
        _sw_mark=""
        _sw_real="$(cd -- "$_sw_path" && pwd -P)"
        if [ -n "$_sw_active" ] && [ "$_sw_real" = "$_sw_active" ]; then
            _sw_mark=" [当前默认]"
        fi
        printf '  %s) %s%s\n' "$_sw_i" "$(basename -- "$_sw_path")" "$_sw_mark"
        printf '     版本: %s\n' "$(read_java_version_short "$_sw_path")"
        _sw_i=$((_sw_i + 1))
    done

    if ! prompt_read "请选择要设为默认的 JDK 编号 [1-${_sw_count}] (输入 q 取消): "; then
        return 1
    fi
    case "$PROMPT_REPLY" in
        ''|q|Q|0)
            log_info "已取消切换。"
            return 0
            ;;
    esac
    if ! is_positive_int "$PROMPT_REPLY" || [ "$PROMPT_REPLY" -gt "$_sw_count" ]; then
        log_warn "无效编号: $PROMPT_REPLY"
        return 1
    fi

    _sw_chosen="$(get_line_at "$_sw_list" "$PROMPT_REPLY")"
    check_write_access "$INSTALL_DIR"
    if [ "$SETUP_ENV" = "yes" ]; then
        check_write_access "$(dirname -- "$PROFILE_FILE")"
    fi
    set_active_jdk "$_sw_chosen"
    print_activation_hint
}

action_uninstall() {
    _un_list="$(list_installed_jdks)"
    if [ -z "$_un_list" ]; then
        log_warn "在 ${INSTALL_DIR} 下未找到任何已安装的 JDK。"
        return 1
    fi
    _un_active="$(get_active_jdk_target)"
    _un_count="$(printf '%s\n' "$_un_list" | wc -l | tr -d ' \t\r\n')"

    printf '\n可卸载的 JDK 版本（%s）：\n' "$INSTALL_DIR"
    _un_i=1
    while [ "$_un_i" -le "$_un_count" ]; do
        _un_path="$(get_line_at "$_un_list" "$_un_i")"
        _un_mark=""
        _un_real="$(cd -- "$_un_path" && pwd -P)"
        if [ -n "$_un_active" ] && [ "$_un_real" = "$_un_active" ]; then
            _un_mark=" [当前默认]"
        fi
        printf '  %s) %s%s\n' "$_un_i" "$(basename -- "$_un_path")" "$_un_mark"
        _un_i=$((_un_i + 1))
    done

    if ! prompt_read "请选择要卸载的 JDK 编号 [1-${_un_count}] (输入 q 取消): "; then
        return 1
    fi
    case "$PROMPT_REPLY" in
        ''|q|Q|0)
            log_info "已取消卸载。"
            return 0
            ;;
    esac
    if ! is_positive_int "$PROMPT_REPLY" || [ "$PROMPT_REPLY" -gt "$_un_count" ]; then
        log_warn "无效编号: $PROMPT_REPLY"
        return 1
    fi

    _un_chosen="$(get_line_at "$_un_list" "$PROMPT_REPLY")"
    _un_real="$(cd -- "$_un_chosen" && pwd -P)"
    check_write_access "$INSTALL_DIR"

    if [ "$AUTO_YES" != "yes" ]; then
        if ! prompt_yes_no "确认删除 ${_un_chosen} ? [y/N]: " "n"; then
            log_info "已取消卸载。"
            return 0
        fi
    fi

    rm -rf "$_un_chosen"
    log_info "已删除: $_un_chosen"

    if [ -n "$_un_active" ] && [ "$_un_real" = "$_un_active" ]; then
        rm -f "$(current_link_path)"
        _un_remaining="$(list_installed_jdks)"
        if [ -z "$_un_remaining" ] && [ "$SETUP_ENV" = "yes" ] && [ -f "$PROFILE_FILE" ]; then
            if grep -q 'java-stack-offline-installer' "$PROFILE_FILE" 2>/dev/null; then
                rm -f "$PROFILE_FILE"
                log_info "已移除环境变量配置: $PROFILE_FILE"
            fi
        elif [ -n "$_un_remaining" ]; then
            log_warn "已移除原默认 JDK 软链，请执行 --switch 选择新的默认版本。"
        fi
    fi
}

action_status() {
    detect_os
    printf '\n================================================================================\n'
    printf 'JDK 当前状态与环境变量信息\n'
    printf '================================================================================\n'
    printf '操作系统        : %s\n' "$OS_PRETTY"
    printf '安装根目录      : %s\n' "$INSTALL_DIR"
    printf '默认软链        : %s\n' "$(current_link_path)"

    _st_active="$(get_active_jdk_target)"
    if [ -n "$_st_active" ]; then
        printf '当前激活 JDK    : %s\n' "$_st_active"
        printf '激活 JDK 版本   : %s\n' "$(read_java_version_short "$_st_active")"
    else
        printf '当前激活 JDK    : 未设置\n'
    fi

    printf '环境变量文件    : %s ' "$PROFILE_FILE"
    if [ -r "$PROFILE_FILE" ]; then
        printf '(存在)\n'
    else
        printf '(不存在)\n'
    fi
    printf '当前会话 JAVA_HOME : %s\n' "${JAVA_HOME:-<未设置>}"

    _st_list="$(list_installed_jdks)"
    printf '\n已安装 JDK 列表:\n'
    if [ -z "$_st_list" ]; then
        printf '  (无)\n'
    else
        _st_count="$(printf '%s\n' "$_st_list" | wc -l | tr -d ' \t\r\n')"
        _st_i=1
        while [ "$_st_i" -le "$_st_count" ]; do
            _st_path="$(get_line_at "$_st_list" "$_st_i")"
            _st_mark=""
            _st_real="$(cd -- "$_st_path" && pwd -P)"
            if [ -n "$_st_active" ] && [ "$_st_real" = "$_st_active" ]; then
                _st_mark=" [默认]"
            fi
            printf '  - %s%s (%s)\n' "$_st_path" "$_st_mark" "$(read_java_version_short "$_st_path")"
            _st_i=$((_st_i + 1))
        done
    fi
    printf '================================================================================\n'
}

# ==============================================================================
# Interactive main menu
# ==============================================================================

show_main_menu() {
    detect_os
    while :; do
        _menu_active="$(get_active_jdk_target)"
        if [ -n "$_menu_active" ]; then
            _menu_state="$(basename -- "$_menu_active")"
        else
            _menu_state="未设置默认 JDK"
        fi

        printf '\n================================================================================\n'
        printf 'JDK 离线管理脚本（跨 Linux 发行版）\n'
        printf '系统: %s | 安装目录: %s | 当前默认: %s\n' "$OS_PRETTY" "$INSTALL_DIR" "$_menu_state"
        printf '================================================================================\n'
        printf '  1) 扫描并安装 JDK（选择目录下 JDK 压缩包并配置环境变量）\n'
        printf '  2) 切换默认 JDK 版本\n'
        printf '  3) 查看已安装 JDK 与环境变量状态\n'
        printf '  4) 卸载指定 JDK 版本\n'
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
                action_switch || true
                pause_enter
                ;;
            3)
                action_status || true
                pause_enter
                ;;
            4)
                action_uninstall || true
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
        switch)
            action_switch
            ;;
        status)
            action_status
            ;;
        uninstall)
            action_uninstall
            ;;
    esac
}

main "$@"
