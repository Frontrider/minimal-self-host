#!/data/data/com.termux/files/usr/bin/bash
set -u

CORE_HOME="${CORE_HOME:-$(cd -- "$(dirname -- "$0")" >/dev/null 2>&1 && pwd -P)}"
. "$CORE_HOME/core.env"

export PATH="$PREFIX/bin:$PATH"

mkdir -p "$LLDAP_STATE_DIR"
chmod 700 "$CORE_HOME" "$LLDAP_STATE_DIR" 2>/dev/null || true

admin_password="$(cat "$LLDAP_ADMIN_PASSWORD_FILE" 2>/dev/null || true)"
if [ -z "$admin_password" ]; then
    echo "core: missing LLDAP admin password file: $LLDAP_ADMIN_PASSWORD_FILE" >&2
    exit 1
fi

[ -s "$LLDAP_STATE_DIR/jwt_secret" ] \
    || python3 -c 'import secrets; print(secrets.token_hex(32))' > "$LLDAP_STATE_DIR/jwt_secret"
[ -s "$LLDAP_STATE_DIR/key_seed" ] \
    || python3 -c 'import secrets; print(secrets.token_hex(32))' > "$LLDAP_STATE_DIR/key_seed"

export LLDAP_JWT_SECRET="$(cat "$LLDAP_STATE_DIR/jwt_secret")"
export LLDAP_KEY_SEED="$(cat "$LLDAP_STATE_DIR/key_seed")"
export LLDAP_DATABASE_URL="sqlite://$LLDAP_STATE_DIR/users.db?mode=rwc"
export LLDAP_LDAP_BASE_DN="dc=example,dc=com"
export LLDAP_LDAP_HOST="127.0.0.1"
export LLDAP_LDAP_PORT="$LLDAP_LDAP_PORT"
export LLDAP_HTTP_HOST="127.0.0.1"
export LLDAP_HTTP_PORT="$LLDAP_HTTP_PORT"
export LLDAP_LDAP_USER_PASS="$admin_password"

"$LLDAP_BIN" run &
lldap_pid=$!

LDAP_HOST=127.0.0.1 CORE_INTERNAL_IP=127.0.0.1 \
    "$AUTH_PYTHON" "$AUTH_SCRIPT" &
auth_pid=$!

"$CADDY_BIN" run --config "$CADDY_CONFIG" --adapter caddyfile &
caddy_pid=$!

LLDAP_HTTP_URL="$LLDAP_HTTP_URL" \
LLDAP_ADMIN_PASSWORD="$admin_password" \
LLDAP_SERVICE_PASSWORD_FILE="$LLDAP_SERVICE_PASSWORD_FILE" \
LLDAP_SET_PASSWORD_BIN="$LLDAP_SET_PASSWORD_BIN" \
    sh "$LLDAP_PROVISION" &
provision_pid=$!

cleanup() {
    kill "$lldap_pid" "$auth_pid" "$caddy_pid" "$provision_pid" 2>/dev/null || true
    wait "$lldap_pid" "$auth_pid" "$caddy_pid" "$provision_pid" 2>/dev/null || true
}
trap cleanup EXIT
trap 'exit 0' TERM INT

while kill -0 "$lldap_pid" 2>/dev/null \
    && kill -0 "$auth_pid" 2>/dev/null \
    && kill -0 "$caddy_pid" 2>/dev/null; do
    sleep 2
done

exit 1
