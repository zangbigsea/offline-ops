#!/bin/sh
set -eu

SCRIPT="${1:-components/jdk/install.sh}"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

fail() {
    printf '[FAIL] %s\n' "$*" >&2
    exit 1
}

assert_eq() {
    _name="$1"
    _expected="$2"
    _actual="$3"
    if [ "$_expected" != "$_actual" ]; then
        fail "${_name}: expected=[${_expected}] actual=[${_actual}]"
    fi
    printf '[PASS] %s\n' "$_name"
}

[ -r "$SCRIPT" ] || fail "Script not readable: $SCRIPT"

# 1. Verify zero CR bytes (pure LF)
CR_COUNT="$(tr -cd '\r' < "$SCRIPT" | wc -c | tr -d ' \t\r\n')"
assert_eq "zero CR bytes in $SCRIPT" "0" "$CR_COUNT"

# 2. POSIX syntax check
sh -n "$SCRIPT" || fail "sh -n failed for $SCRIPT"
printf '[PASS] sh -n %s\n' "$SCRIPT"

# 3. --help exits cleanly
sh "$SCRIPT" --help >/dev/null || fail "--help failed for $SCRIPT"
printf '[PASS] --help exits 0\n'

# 4. Source library functions without calling main "$@"
sed '$d' "$SCRIPT" > "$TMP/lib.sh"
# shellcheck disable=SC1091
. "$TMP/lib.sh"

# 5. Archive filtering & arch detection
is_jdk_archive_name "jdk-8u202-linux-x64.rpm" || fail "jdk rpm rejected"
is_jdk_archive_name "jdk-8u511-linux-aarch64.rpm" || fail "jdk aarch64 rpm rejected"
is_jdk_archive_name "OpenJDK17U-jdk_x64_linux_hotspot_17.0.10_7.tar.gz" || fail "openjdk tar.gz rejected"
is_jdk_archive_name "jdk-8u162-windows-x64.exe" && fail "windows exe should be rejected"
is_jdk_archive_name "redis-stable.tar.gz" && fail "redis tarball should be rejected"
assert_eq "arch detect x64" "x64" "$(detect_file_arch "jdk-8u511-linux-x64.rpm")"
assert_eq "arch detect aarch64" "aarch64" "$(detect_file_arch "jdk-8u511-linux-aarch64.rpm")"
assert_eq "strip rpm ext" "jdk-8u202-linux-x64" "$(strip_archive_ext "jdk-8u202-linux-x64.rpm")"
assert_eq "strip tar.gz ext" "jdk-17" "$(strip_archive_ext "jdk-17.tar.gz")"
printf '[PASS] archive filters and arch detection\n'

# 6. Directory scanning
SCAN_BOX="$TMP/scan"
mkdir -p "$SCAN_BOX"
: > "$SCAN_BOX/jdk-8u162-windows-x64.exe"
: > "$SCAN_BOX/jdk-8u202-linux-x64.rpm"
: > "$SCAN_BOX/jdk-8u511-linux-aarch64.rpm"
: > "$SCAN_BOX/jdk-8u511-linux-x64.rpm"
: > "$SCAN_BOX/redis-stable.tar.gz"

SCAN_DIR="$SCAN_BOX"
EXPLICIT_DIR="yes"
SCANNED="$(scan_jdk_archives)"
SCAN_COUNT="$(printf '%s\n' "$SCANNED" | grep -c '.' | tr -d ' \t\r\n')"
assert_eq "scan finds exactly 3 linux jdk files" "3" "$SCAN_COUNT"

# 6b. Empty scan dir reports missing files cleanly
EMPTY_BOX="$TMP/empty-scan"
mkdir -p "$EMPTY_BOX"
if sh "$SCRIPT" --install --dir "$EMPTY_BOX" -y >/dev/null 2>"$TMP/empty.err"; then
    fail "empty scan dir should return non-zero"
fi
grep -q "未检测到任何 JDK 安装文件" "$TMP/empty.err" || fail "missing empty-dir upload prompt"
grep -q "上传到该目录" "$TMP/empty.err" || fail "missing upload guidance text"
printf '[PASS] empty scan dir prompts user to upload files\n'

# 7. End-to-end install with synthetic mock JDK tar.gz
MOCK_SRC="$TMP/mock-src/jdk-17.0.10"
mkdir -p "$MOCK_SRC/bin"
cat > "$MOCK_SRC/bin/java" <<'EOF'
#!/bin/sh
echo 'openjdk version "17.0.10" 2024-01-16' >&2
EOF
chmod +x "$MOCK_SRC/bin/java"
tar -czf "$TMP/OpenJDK17U-jdk_x64_linux.tar.gz" -C "$TMP/mock-src" "jdk-17.0.10"

INSTALL_BOX="$TMP/install-dir"
PROFILE_BOX="$TMP/profile.d/java.sh"
sh "$SCRIPT" --install \
    --file "$TMP/OpenJDK17U-jdk_x64_linux.tar.gz" \
    --install-dir "$INSTALL_BOX" \
    --profile "$PROFILE_BOX" \
    --no-alternatives \
    -y >/dev/null

[ -x "$INSTALL_BOX/jdk-17.0.10/bin/java" ] || fail "installed java binary missing"
[ -x "$INSTALL_BOX/current/bin/java" ] || fail "current JDK link/dir missing"
case "$(uname -s 2>/dev/null || printf '')" in
    MINGW*|MSYS*|CYGWIN*) ;;
    *) [ -L "$INSTALL_BOX/current" ] || fail "current symlink missing" ;;
esac
[ -r "$PROFILE_BOX" ] || fail "profile file missing"
grep -q "export JAVA_HOME=\"$INSTALL_BOX/current\"" "$PROFILE_BOX" || fail "JAVA_HOME missing in profile"

# Source profile twice and verify PATH idempotency
OLD_PATH="$PATH"
PATH="/usr/bin:/bin"
# shellcheck disable=SC1090
. "$PROFILE_BOX"
PATH_ONCE="$PATH"
# shellcheck disable=SC1090
. "$PROFILE_BOX"
assert_eq "profile PATH idempotent" "$PATH_ONCE" "$PATH"
PATH="$OLD_PATH"

printf '[PASS] end-to-end mock JDK install and profile idempotency\n'

# 8. Status command works
sh "$SCRIPT" --status --install-dir "$INSTALL_BOX" --profile "$PROFILE_BOX" >/dev/null || fail "--status failed"
printf '[PASS] --status exits 0\n'

printf 'ALL TESTS PASSED\n'
