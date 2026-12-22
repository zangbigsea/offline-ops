#!/bin/sh
set -eu

SCRIPT="${1:-components/redis/install.sh}"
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

CONF_FILE="$TMP/redis.conf"
REDIS_USER="$(id -un)"
REDIS_GROUP="$(id -gn)"

cat > "$CONF_FILE" <<'EOF'
# custom header
maxclients 10000
bind 127.0.0.1
port 6379
requirepass "Abc123!@#"
save 3600 1 300 100
appendonly yes
EOF

assert_eq "init port" "6379" "$(read_conf_value port)"
assert_eq "init bind" "127.0.0.1" "$(read_conf_value bind)"
assert_eq "init requirepass" "Abc123!@#" "$(read_conf_value requirepass)"
assert_eq "init save" "enabled" "$(read_conf_save_enabled)"
assert_eq "init appendonly" "yes" "$(read_conf_value appendonly)"

# Transition 1: rdb
update_redis_conf_managed "0.0.0.0" "6380" "NewPass999" "2gb" "allkeys-lru" "rdb"
assert_eq "rdb port" "6380" "$(read_conf_value port)"
assert_eq "rdb save" "enabled" "$(read_conf_save_enabled)"
assert_eq "rdb appendonly" "no" "$(read_conf_value appendonly)"
assert_eq "rdb maxmemory" "2gb" "$(read_conf_value maxmemory)"
assert_eq "rdb maxmemory-policy" "allkeys-lru" "$(read_conf_value maxmemory-policy)"

# Transition 2: none
update_redis_conf_managed "0.0.0.0" "6381" "FinalPass123" "1gb" "volatile-lru" "none"
assert_eq "none port" "6381" "$(read_conf_value port)"
assert_eq "none bind" "0.0.0.0" "$(read_conf_value bind)"
assert_eq "none requirepass" "FinalPass123" "$(read_conf_value requirepass)"
assert_eq "none save" "disabled" "$(read_conf_save_enabled)"
assert_eq "none appendonly" "no" "$(read_conf_value appendonly)"
assert_eq "custom directive preserved" "10000" "$(read_conf_value maxclients)"

# Transition 3: hybrid without password or maxmemory
update_redis_conf_managed "127.0.0.1" "6382" "" "" "noeviction" "hybrid"
assert_eq "hybrid port" "6382" "$(read_conf_value port)"
assert_eq "hybrid bind" "127.0.0.1" "$(read_conf_value bind)"
assert_eq "hybrid empty requirepass" "" "$(read_conf_value requirepass)"
assert_eq "hybrid empty maxmemory" "" "$(read_conf_value maxmemory)"
assert_eq "hybrid save" "enabled" "$(read_conf_save_enabled)"
assert_eq "hybrid appendonly" "yes" "$(read_conf_value appendonly)"

assert_eq "single managed marker" "1" "$(grep -c 'Managed parameters' "$CONF_FILE" | tr -d ' \t\r\n')"
assert_eq "single port line" "1" "$(grep -c '^port ' "$CONF_FILE" | tr -d ' \t\r\n')"

# Validators
is_valid_port 6379 || fail "valid port 6379 rejected"
is_valid_port 70000 && fail "invalid port 70000 accepted"
is_valid_bind "0.0.0.0" || fail "valid bind rejected"
is_valid_bind 'bad"bind' && fail "invalid bind with quote accepted"
is_valid_password "StrongPass123" || fail "valid password rejected"
is_valid_password "abc def" && fail "invalid password with space accepted"
is_valid_password 'abc\def' && fail "invalid password with backslash accepted"
is_valid_policy allkeys-lru || fail "valid policy rejected"
is_valid_policy bogus-policy && fail "invalid policy accepted"
is_valid_persistence hybrid || fail "valid persistence rejected"
is_valid_persistence bogus && fail "invalid persistence accepted"
printf '[PASS] all validators\n'

# Password generator
GEN="$(generate_random_password)"
assert_eq "generated password length" "24" "${#GEN}"
if printf '%s' "$GEN" | grep -Eq '^[A-Za-z0-9]{24}$'; then
    printf '[PASS] generated password charset\n'
else
    fail "generated password charset invalid: $GEN"
fi

printf 'ALL TESTS PASSED\n'
