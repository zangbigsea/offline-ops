#!/bin/sh
set -eu

SCRIPT="${1:-components/postgresql/install.sh}"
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

# 5. Validators
is_valid_port 5432 || fail "valid port 5432 rejected"
is_valid_port 70000 && fail "invalid port 70000 accepted"
is_valid_cidr "0.0.0.0/0" || fail "valid cidr 0.0.0.0/0 rejected"
is_valid_cidr "10.0.0.0/8" || fail "valid cidr 10.0.0.0/8 rejected"
is_valid_cidr "none" || fail "valid cidr none rejected"
is_valid_cidr "not-a-cidr" && fail "invalid cidr accepted"
is_valid_auth_method "scram-sha-256" || fail "scram-sha-256 rejected"
is_valid_auth_method "md5" || fail "md5 rejected"
is_valid_auth_method "trust" && fail "trust should be rejected"
is_valid_pg_size "256MB" || fail "256MB rejected"
is_valid_pg_size "bad size" && fail "invalid pg size accepted"
is_valid_password "StrongPass123" || fail "valid password rejected"
is_valid_password "bad pass" && fail "password with space accepted"
printf '[PASS] all validators\n'

# 6. Memory recommendations
assert_eq "shared_buffers for 4096MB" "1024MB" "$(recommend_shared_buffers 4096)"
assert_eq "shared_buffers floor for 256MB" "128MB" "$(recommend_shared_buffers 256)"
assert_eq "effective_cache_size for 4096MB" "2048MB" "$(recommend_effective_cache_size 4096)"

# 7. Password generator
GEN="$(generate_random_password)"
assert_eq "generated password length" "24" "${#GEN}"
if printf '%s' "$GEN" | grep -Eq '^[A-Za-z0-9]{24}$'; then
    printf '[PASS] generated password charset\n'
else
    fail "generated password charset invalid: $GEN"
fi

# 8. Fixed scan dir filtering
SCAN_BOX="$TMP/scan"
mkdir -p "$SCAN_BOX"
: > "$SCAN_BOX/postgresql-16.8.tar.gz"
: > "$SCAN_BOX/postgresql-15.10.tar.bz2"
: > "$SCAN_BOX/redis-stable.tar.gz"
: > "$SCAN_BOX/jdk-8u511-linux-x64.rpm"
SCAN_DIR="$SCAN_BOX"
SCANNED="$(scan_pg_archives)"
SCAN_COUNT="$(printf '%s\n' "$SCANNED" | grep -c '.' | tr -d ' \t\r\n')"
assert_eq "scan finds exactly 2 postgresql archives" "2" "$SCAN_COUNT"

# 9. Managed postgresql.conf idempotency
PG_CONF="$TMP/postgresql.conf"
printf '# original comment\nmax_wal_size = 1GB\n' > "$PG_CONF"
update_pg_conf_managed "$PG_CONF" "*" "5432" "200" "1024MB" "2048MB" "4MB" "64MB" "/var/log/postgresql"
update_pg_conf_managed "$PG_CONF" "0.0.0.0" "5433" "300" "512MB" "1024MB" "8MB" "128MB" "/var/log/postgresql"
assert_eq "pg conf port updated" "5433" "$(read_pg_conf_value "$PG_CONF" "port")"
assert_eq "pg conf listen updated" "0.0.0.0" "$(read_pg_conf_value "$PG_CONF" "listen_addresses")"
assert_eq "pg conf max_connections updated" "300" "$(read_pg_conf_value "$PG_CONF" "max_connections")"
assert_eq "pg conf shared_buffers updated" "512MB" "$(read_pg_conf_value "$PG_CONF" "shared_buffers")"
assert_eq "pg conf single managed start marker" "1" "$(grep -c '^# --- Managed by java-stack-offline-installer ---$' "$PG_CONF" | tr -d ' \t\r\n')"
assert_eq "pg conf preserves original setting" "1GB" "$(read_pg_conf_value "$PG_CONF" "max_wal_size")"

# 10. Managed pg_hba.conf idempotency
HBA_CONF="$TMP/pg_hba.conf"
printf 'local   all             all                                     peer\n' > "$HBA_CONF"
update_pg_hba_managed "$HBA_CONF" "0.0.0.0/0" "scram-sha-256"
update_pg_hba_managed "$HBA_CONF" "10.0.0.0/8" "scram-sha-256"
assert_eq "hba single managed start marker" "1" "$(grep -c '^# --- Managed by java-stack-offline-installer ---$' "$HBA_CONF" | tr -d ' \t\r\n')"
assert_eq "hba has updated cidr" "1" "$(grep -c '10\.0\.0\.0/8' "$HBA_CONF" | tr -d ' \t\r\n')"
assert_eq "hba removed old cidr" "0" "$(grep -c '0\.0\.0\.0/0' "$HBA_CONF" | tr -d ' \t\r\n')"

printf 'ALL TESTS PASSED\n'
