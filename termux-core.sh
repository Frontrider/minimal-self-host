#!/data/data/com.termux/files/usr/bin/bash
#
# termux-core.sh - set up the core services on Termux without the core image.
#
# This runs natively on Termux:
#   * LLDAP from the official release binary
#   * the repo's basic-forward-auth service
#   * Termux's Caddy package with the static termux/Caddyfile
#
# Caddy is the public front door. app-manager stays on loopback behind it.
# app-manager writes route snippets into CADDY_CONFIG_PATH; the static
# Caddyfile imports that directory.
#
# app-manager's termux-setup.sh is run automatically as the final step.
#
set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd -P)"
TERMUX_DIR="$SCRIPT_DIR/termux"

if [ -t 1 ]; then
    C_BLUE=$'\033[1;34m'
    C_GREEN=$'\033[1;32m'
    C_YELLOW=$'\033[1;33m'
    C_RED=$'\033[1;31m'
    C_RESET=$'\033[0m'
else
    C_BLUE=""
    C_GREEN=""
    C_YELLOW=""
    C_RED=""
    C_RESET=""
fi

log()  { printf '%s[core]%s %s\n' "$C_BLUE" "$C_RESET" "$*"; }
ok()   { printf '%s[core]%s %s\n' "$C_GREEN" "$C_RESET" "$*"; }
warn() { printf '%s[core]%s %s\n' "$C_YELLOW" "$C_RESET" "$*" >&2; }
die()  { printf '%s[core]%s %s\n' "$C_RED" "$C_RESET" "$*" >&2; exit 1; }

usage() {
    sed -n '2,/^set -Eeuo pipefail$/p' "${BASH_SOURCE[0]}" | sed '$d' | sed 's/^# \{0,1\}//'
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        -h|--help)
            usage
            exit 0
            ;;
        *)
            die "Unknown argument: $1 (use --help)"
            ;;
    esac
done

# ---------------------------------------------------------------------------
# Termux checks and configuration
# ---------------------------------------------------------------------------

if [ -z "${PREFIX:-}" ] || [ ! -x "${PREFIX}/bin/pkg" ]; then
    die "This script must be run inside Termux (PREFIX/pkg not found)."
fi

TERMUX_PREFIX="$PREFIX"
export PATH="$TERMUX_PREFIX/bin:$PATH"

if command -v termux-wake-lock >/dev/null 2>&1; then
    termux-wake-lock 2>/dev/null || true
fi

APP_MANAGER_DATA="${APP_MANAGER_DATA:-$HOME/.local/share/app-manager}"
APP_MANAGER_PORT="${APP_MANAGER_PORT:-8081}"
APP_MANAGER_SERVICE="${APP_MANAGER_SERVICE:-app-manager}"
APP_MANAGER_HOME="${APP_MANAGER_HOME:-$HOME/app-manager}"
APP_MANAGER_REF="${APP_MANAGER_REF:-master}"
APP_MANAGER_ARCHIVE_URL="${APP_MANAGER_ARCHIVE_URL:-https://github.com/Frontrider/app-manager/archive/refs/heads/$APP_MANAGER_REF.tar.gz}"
APP_MANAGER_SETUP="${APP_MANAGER_SETUP:-}"
TZ="${TZ:-UTC}"

DOMAIN_OVERRIDE="${DOMAIN:-}"
HTTPS_OVERRIDE="${HTTPS:-}"
LLDAP_PASSWORD_OVERRIDE="${LLDAP_LDAP_USER_PASS:-}"

LLDAP_VERSION="${LLDAP_VERSION:-v0.6.3}"
CORE_HOME="$APP_MANAGER_DATA/core"
LLDAP_DIR="$CORE_HOME/lldap"
LLDAP_STATE_DIR="$CORE_HOME/lldap-data"
LLDAP_ADMIN_PASSWORD_FILE="$CORE_HOME/admin_password"
AUTH_VENV="$CORE_HOME/auth-venv"
CADDY_DIR="$CORE_HOME/caddy"
CADDY_CONFIG="$CADDY_DIR/Caddyfile"
CADDY_CONFIG_PATH="$APP_MANAGER_DATA/caddy.d"
CORE_LOG_DIR="$CORE_HOME/logs/runit"
CORE_SERVICE="core"
CORE_SERVICE_DIR="$TERMUX_PREFIX/var/service/$CORE_SERVICE"
CORE_ENV_FILE="$CORE_HOME/core.env"
GLOBAL_ENV_DIR="$APP_MANAGER_DATA/external/global-env"

CADDY_PUBLIC_PORT="${CADDY_PUBLIC_PORT:-8080}"
CADDY_SITE_PORT="${CADDY_SITE_PORT:-18090}"
CADDY_ADMIN_PORT="${CADDY_ADMIN_PORT:-12019}"
CADDY_LLDAP_PORT="${CADDY_LLDAP_PORT:-8443}"
AUTH_PORT=9091
LLDAP_HTTP_PORT=17180
LLDAP_LDAP_PORT=3890
UDOCKER_EXEC_MODE="${UDOCKER_EXEC_MODE:-P1}"
CADDY_NETWORK="${CADDY_NETWORK:-localhost_internal}"

case "$APP_MANAGER_DATA" in
    "~") APP_MANAGER_DATA="$HOME" ;;
    "~/"*) APP_MANAGER_DATA="$HOME/${APP_MANAGER_DATA#\~/}" ;;
esac
case "$APP_MANAGER_DATA" in
    /*) ;;
    *) APP_MANAGER_DATA="$PWD/$APP_MANAGER_DATA" ;;
esac

case "$APP_MANAGER_HOME" in
    "~") APP_MANAGER_HOME="$HOME" ;;
    "~/"*) APP_MANAGER_HOME="$HOME/${APP_MANAGER_HOME#\~/}" ;;
esac
case "$APP_MANAGER_HOME" in
    /*) ;;
    *) APP_MANAGER_HOME="$PWD/$APP_MANAGER_HOME" ;;
esac

for port in "$APP_MANAGER_PORT" "$CADDY_PUBLIC_PORT" "$CADDY_SITE_PORT" "$CADDY_ADMIN_PORT" "$CADDY_LLDAP_PORT"; do
    case "$port" in
        ''|*[!0-9]*) die "Port values must be numeric: $port" ;;
    esac
    if [ "$port" -lt 1024 ] || [ "$port" -gt 65535 ]; then
        die "Port values must be between 1024 and 65535 on unrooted Termux: $port"
    fi
done

if [ "$CADDY_PUBLIC_PORT" = "$APP_MANAGER_PORT" ] \
    || [ "$CADDY_SITE_PORT" = "$APP_MANAGER_PORT" ] \
    || [ "$CADDY_LLDAP_PORT" = "$APP_MANAGER_PORT" ] \
    || [ "$CADDY_ADMIN_PORT" = "$APP_MANAGER_PORT" ] \
    || [ "$AUTH_PORT" = "$APP_MANAGER_PORT" ] \
    || [ "$LLDAP_HTTP_PORT" = "$APP_MANAGER_PORT" ] \
    || [ "$LLDAP_LDAP_PORT" = "$APP_MANAGER_PORT" ]; then
    die "Caddy, LLDAP, auth and app-manager cannot share port $APP_MANAGER_PORT."
fi

case "$UDOCKER_EXEC_MODE" in
    P1|P2) ;;
    *) warn "UDOCKER_EXEC_MODE=$UDOCKER_EXEC_MODE may isolate catalog containers from LLDAP; use P1 or P2." ;;
esac

# ---------------------------------------------------------------------------
# Packages
# ---------------------------------------------------------------------------

log "Updating Termux package lists"
pkg update -y >/dev/null 2>&1 || warn "pkg update failed; continuing with the current package lists."

log "Installing packages"
if ! pkg install -y \
    ca-certificates caddy curl jq python python-pip tar termux-services; then
    die "Could not install the required Termux packages. Run 'pkg update' and try again."
fi

for command in caddy curl jq python3 sv svlogd service-daemon; do
    command -v "$command" >/dev/null 2>&1 \
        || die "$command is missing after package installation."
done

CADDY_BIN="$(command -v caddy)"

for file in "$TERMUX_DIR/Caddyfile" "$TERMUX_DIR/core-supervisor.sh" \
    "$TERMUX_DIR/validate-domain.py" \
    "$SCRIPT_DIR/rootfs/etc/basic-forward-auth/server.py" \
    "$SCRIPT_DIR/rootfs/etc/lldap/provision-service-account.sh"; do
    [ -f "$file" ] || die "Required source file is missing: $file"
done

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

detect_lan_ip() {
    if command -v ip >/dev/null 2>&1; then
        ip -4 route get 1.1.1.1 2>/dev/null \
            | sed -n 's/.* src \([0-9][0-9.]*\).*/\1/p' \
            | head -n 1
    fi
}

wait_for_port() {
    local host="$1"
    local port="$2"
    local attempts="${3:-60}"
    local index
    for ((index = 1; index <= attempts; index++)); do
        if (exec 3<>"/dev/tcp/$host/$port") 2>/dev/null; then
            exec 3>&- 3<&-
            return 0
        fi
        sleep 2
    done
    return 1
}

wait_for_url() {
    local url="$1"
    local attempts="${2:-30}"
    local index
    for ((index = 1; index <= attempts; index++)); do
        if curl -fsS --max-time 3 "$url" >/dev/null 2>&1; then
            return 0
        fi
        sleep 2
    done
    return 1
}

append_env_var() {
    printf '\nexport %s=%q\n' "$1" "$2" >> "$APP_MANAGER_DATA/app-manager.env"
}

write_env_var() {
    printf 'export %s=%q\n' "$1" "$2" >> "$CORE_ENV_FILE"
}

ensure_service_daemon() {
    if ! "$TERMUX_PREFIX/bin/sv" status "$CORE_SERVICE" >/dev/null 2>&1; then
        ( "$TERMUX_PREFIX/bin/service-daemon" start >/dev/null 2>&1 & ) || true
        sleep 2
    fi
}

# ---------------------------------------------------------------------------
# Prompt for the public URL and HTTPS mode
# ---------------------------------------------------------------------------

current_domain=""
if [ -s "$GLOBAL_ENV_DIR/DOMAIN" ]; then
    current_domain="$(tr -d '\r\n' < "$GLOBAL_ENV_DIR/DOMAIN")"
fi
if [ -z "$current_domain" ]; then
    detected_ip="$(detect_lan_ip || true)"
    [ -n "$detected_ip" ] || detected_ip="127.0.0.1"
    current_domain="${detected_ip}:${CADDY_PUBLIC_PORT}"
fi

if [ -n "$DOMAIN_OVERRIDE" ]; then
    domain="$DOMAIN_OVERRIDE"
else
    printf 'Public domain used by Caddy (host or host:port)\n'
    printf '  [%s]: ' "$current_domain"
    read -r domain
    domain="${domain:-$current_domain}"
fi
domain="$(printf '%s' "$domain" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
domain="${domain%/}"
python3 "$TERMUX_DIR/validate-domain.py" "$domain" \
    || die "Invalid domain '$domain'. Use a hostname, IPv4 address, or [IPv6] address, optionally followed by :port. Do not include a scheme or path."

domain_host="$domain"
domain_port=""
case "$domain" in
    \[*\]:*) domain_port="${domain##*:}"; domain_host="${domain%:*}" ;;
    \[*\]) domain_host="$domain" ;;
    *:*) domain_host="${domain%%:*}"; domain_port="${domain##*:}" ;;
esac

case "$domain_host" in
    *.*|*:*|localhost|[0-9]*) ;;
    *)
        warn "The single-label domain '$domain_host' will not resolve on Android unless"
        warn "you add it to /etc/hosts, which requires root. Use a LAN IP or a DNS name."
        ;;
esac

current_https="off"
if [ -s "$GLOBAL_ENV_DIR/HTTPS_ENABLED" ]; then
    current_https="$(tr -d '[:space:]' < "$GLOBAL_ENV_DIR/HTTPS_ENABLED")"
fi
default_https_answer="n"
[ "$current_https" = "on" ] && default_https_answer="y"

if [ -n "$HTTPS_OVERRIDE" ]; then
    https_answer="$HTTPS_OVERRIDE"
else
    printf '\n'
    printf 'Serve the public URL over HTTPS?\n'
    printf 'TLS must be terminated by a reverse proxy in front of Caddy.\n'
    printf '  [y/N]: '
    read -r https_answer
    https_answer="${https_answer:-$default_https_answer}"
fi

case "$(printf '%s' "$https_answer" | tr '[:upper:]' '[:lower:]')" in
    y|yes|1|true|on)
        HTTPS_ENABLED_VALUE="on"
        SCHEME="https"
        ;;
    n|no|0|false|off)
        HTTPS_ENABLED_VALUE="off"
        SCHEME="http"
        ;;
    *)
        die "HTTPS answer must be yes or no."
        ;;
esac

if [ "$SCHEME" = "http" ] && [ -n "$domain_port" ] \
    && [ "$domain_port" -ge 1024 ] && [ "$domain_port" -ne "$APP_MANAGER_PORT" ]; then
    CADDY_PUBLIC_PORT="$domain_port"
fi

if [ -n "$domain_port" ] && [ "$domain_port" = "$APP_MANAGER_PORT" ]; then
    die "The public port $domain_port is app-manager's loopback listener. Use :${CADDY_PUBLIC_PORT} or a reverse proxy."
fi

if [ "$CADDY_PUBLIC_PORT" = "$APP_MANAGER_PORT" ] \
    || [ "$CADDY_PUBLIC_PORT" = "$CADDY_SITE_PORT" ] \
    || [ "$CADDY_PUBLIC_PORT" = "$CADDY_LLDAP_PORT" ] \
    || [ "$CADDY_PUBLIC_PORT" = "$CADDY_ADMIN_PORT" ] \
    || [ "$CADDY_PUBLIC_PORT" = "$AUTH_PORT" ] \
    || [ "$CADDY_PUBLIC_PORT" = "$LLDAP_HTTP_PORT" ] \
    || [ "$CADDY_PUBLIC_PORT" = "$LLDAP_LDAP_PORT" ]; then
    die "CADDY_PUBLIC_PORT=$CADDY_PUBLIC_PORT conflicts with another Caddy, LLDAP, auth or app-manager port."
fi

if [ -z "$domain_port" ] && [ "$SCHEME" = "http" ]; then
    warn "No public port was given. Caddy listens on :${CADDY_PUBLIC_PORT}; put a reverse proxy on port 80."
fi
if [ -z "$domain_port" ] && [ "$SCHEME" = "https" ]; then
    warn "No public port was given. Caddy listens on :${CADDY_PUBLIC_PORT}; put a TLS proxy on port 443."
fi
if [ -n "$domain_port" ] && [ "$domain_port" != "$CADDY_PUBLIC_PORT" ]; then
    warn "The public port $domain_port differs from Caddy's listener port ${CADDY_PUBLIC_PORT}."
    warn "Put a reverse proxy on port $domain_port, or set CADDY_PUBLIC_PORT=$domain_port."
fi
if [ "$SCHEME" = "https" ] && [ -n "$domain_port" ] \
    && [ "$domain_port" = "$CADDY_PUBLIC_PORT" ]; then
    warn "Caddy already listens on ${CADDY_PUBLIC_PORT}; the TLS proxy must use a different address or port."
fi
if [ "$SCHEME" = "https" ]; then
    warn "HTTPS=yes only changes app-manager URLs and secure cookies."
    warn "Terminate TLS in front of Caddy's HTTP listener on :${CADDY_PUBLIC_PORT}."
fi

base_url="${SCHEME}://${domain}/"

# ---------------------------------------------------------------------------
# Prepare directories, LLDAP, auth venv and static files
# ---------------------------------------------------------------------------

mkdir -p "$CORE_HOME" "$LLDAP_STATE_DIR" "$CADDY_DIR" "$CADDY_CONFIG_PATH" \
    "$CORE_LOG_DIR" "$GLOBAL_ENV_DIR"
chmod 700 "$CORE_HOME" "$LLDAP_STATE_DIR" "$CADDY_CONFIG_PATH" "$GLOBAL_ENV_DIR" 2>/dev/null || true

printf '%s\n' "$domain_host" > "$GLOBAL_ENV_DIR/HOST"
printf '%s\n' "$domain" > "$GLOBAL_ENV_DIR/DOMAIN"
printf '%s\n' "$domain" > "$GLOBAL_ENV_DIR/domain"
printf '%s\n' "$HTTPS_ENABLED_VALUE" > "$GLOBAL_ENV_DIR/HTTPS_ENABLED"
printf '%s\n' "$SCHEME" > "$GLOBAL_ENV_DIR/SCHEME"
chmod 600 "$GLOBAL_ENV_DIR/HOST" "$GLOBAL_ENV_DIR/DOMAIN" "$GLOBAL_ENV_DIR/domain" \
    "$GLOBAL_ENV_DIR/HTTPS_ENABLED" "$GLOBAL_ENV_DIR/SCHEME"

admin_password_created=0
if [ -n "$LLDAP_PASSWORD_OVERRIDE" ]; then
    admin_password="$LLDAP_PASSWORD_OVERRIDE"
    printf '%s' "$admin_password" > "$LLDAP_ADMIN_PASSWORD_FILE"
elif [ -s "$LLDAP_ADMIN_PASSWORD_FILE" ]; then
    admin_password="$(cat "$LLDAP_ADMIN_PASSWORD_FILE")"
else
    admin_password="$(python3 -c 'import secrets; print(secrets.token_urlsafe(24))')"
    printf '%s' "$admin_password" > "$LLDAP_ADMIN_PASSWORD_FILE"
    admin_password_created=1
fi
chmod 600 "$LLDAP_ADMIN_PASSWORD_FILE"

case "$(uname -m)" in
    aarch64|arm64) lldap_arch=aarch64 ;;
    x86_64|amd64) lldap_arch=amd64 ;;
    *) die "Unsupported architecture for the LLDAP release: $(uname -m)" ;;
esac

log "Downloading LLDAP $LLDAP_VERSION for $lldap_arch"
mkdir -p "$LLDAP_DIR"
if ! curl -fsSL \
    "https://github.com/lldap/lldap/releases/download/${LLDAP_VERSION}/${lldap_arch}-lldap.tar.gz" \
    -o "$CORE_HOME/lldap.tar.gz"; then
    die "Could not download the LLDAP release."
fi
tar -xzf "$CORE_HOME/lldap.tar.gz" -C "$LLDAP_DIR"
rm -f "$CORE_HOME/lldap.tar.gz"

LLDAP_BIN="$(find "$LLDAP_DIR" -type f -name lldap | head -n 1)"
LLDAP_SET_PASSWORD_BIN="$(find "$LLDAP_DIR" -type f -name lldap_set_password | head -n 1)"
[ -n "$LLDAP_BIN" ] && [ -n "$LLDAP_SET_PASSWORD_BIN" ] \
    || die "The LLDAP release did not contain the expected binaries."
chmod 755 "$LLDAP_BIN" "$LLDAP_SET_PASSWORD_BIN"
"$LLDAP_BIN" --help >/dev/null 2>&1 \
    || die "The LLDAP binary cannot run on this device."

log "Creating the auth environment"
if [ ! -x "$AUTH_VENV/bin/python" ]; then
    vm_venv_dir="$AUTH_VENV"
    python3 -m venv "$vm_venv_dir" \
        || die "Could not create the auth virtual environment."
fi
"$AUTH_VENV/bin/pip" install --no-cache-dir --upgrade pip setuptools wheel >/dev/null
"$AUTH_VENV/bin/pip" install --no-cache-dir 'ldap3>=2.9' \
    || die "Could not install ldap3 for the forward-auth service."
"$AUTH_VENV/bin/python" -c 'import ldap3' \
    || die "ldap3 is not importable in the auth environment."

cp "$TERMUX_DIR/Caddyfile" "$CADDY_CONFIG"
cp "$TERMUX_DIR/core-supervisor.sh" "$CORE_HOME/core-supervisor.sh"
cp "$SCRIPT_DIR/rootfs/etc/basic-forward-auth/server.py" "$CORE_HOME/basic-forward-auth.py"
cp "$SCRIPT_DIR/rootfs/etc/lldap/provision-service-account.sh" "$CORE_HOME/lldap-provision.sh"
chmod 755 "$CORE_HOME/core-supervisor.sh" "$CORE_HOME/lldap-provision.sh"
printf '# app-manager route snippets are imported from this directory\n' \
    > "$CADDY_CONFIG_PATH/00-placeholder.caddy"
chmod 600 "$CADDY_CONFIG_PATH/00-placeholder.caddy"

# ---------------------------------------------------------------------------
# Caddy environment
# ---------------------------------------------------------------------------

export CADDY_PUBLIC_PORT CADDY_SITE_PORT CADDY_ADMIN_PORT CADDY_LLDAP_PORT
export APP_MANAGER_PORT AUTH_PORT LLDAP_HTTP_PORT LLDAP_LDAP_PORT
export CADDY_CONFIG_PATH

if ! caddy validate --config "$CADDY_CONFIG" --adapter caddyfile; then
    die "The static Caddy configuration failed validation."
fi

# ---------------------------------------------------------------------------
# core.env consumed by the supervisor
# ---------------------------------------------------------------------------

: > "$CORE_ENV_FILE"
chmod 600 "$CORE_ENV_FILE"
write_env_var CORE_HOME "$CORE_HOME"
write_env_var LLDAP_BIN "$LLDAP_BIN"
write_env_var LLDAP_SET_PASSWORD_BIN "$LLDAP_SET_PASSWORD_BIN"
write_env_var LLDAP_STATE_DIR "$LLDAP_STATE_DIR"
write_env_var LLDAP_ADMIN_PASSWORD_FILE "$LLDAP_ADMIN_PASSWORD_FILE"
write_env_var LLDAP_HTTP_URL "http://127.0.0.1:$LLDAP_HTTP_PORT"
write_env_var LLDAP_SERVICE_PASSWORD_FILE "$GLOBAL_ENV_DIR/lldap_service_password"
write_env_var AUTH_PYTHON "$AUTH_VENV/bin/python"
write_env_var AUTH_SCRIPT "$CORE_HOME/basic-forward-auth.py"
write_env_var CADDY_BIN "$CADDY_BIN"
write_env_var CADDY_CONFIG "$CADDY_CONFIG"
write_env_var CADDY_CONFIG_PATH "$CADDY_CONFIG_PATH"
write_env_var CADDY_PUBLIC_PORT "$CADDY_PUBLIC_PORT"
write_env_var CADDY_SITE_PORT "$CADDY_SITE_PORT"
write_env_var CADDY_ADMIN_PORT "$CADDY_ADMIN_PORT"
write_env_var CADDY_LLDAP_PORT "$CADDY_LLDAP_PORT"
write_env_var APP_MANAGER_PORT "$APP_MANAGER_PORT"
write_env_var AUTH_PORT "$AUTH_PORT"
write_env_var LLDAP_HTTP_PORT "$LLDAP_HTTP_PORT"
write_env_var LLDAP_LDAP_PORT "$LLDAP_LDAP_PORT"
write_env_var LLDAP_PROVISION "$CORE_HOME/lldap-provision.sh"
write_env_var GLOBAL_ENV_DIR "$GLOBAL_ENV_DIR"
write_env_var TZ "$TZ"

# ---------------------------------------------------------------------------
# runit service
# ---------------------------------------------------------------------------

mkdir -p "$CORE_SERVICE_DIR/log"

cat > "$CORE_SERVICE_DIR/run" <<EOF
#!$TERMUX_PREFIX/bin/bash
set -eu
. "$CORE_ENV_FILE"
exec "$CORE_HOME/core-supervisor.sh"
EOF
chmod 755 "$CORE_SERVICE_DIR/run"

cat > "$CORE_SERVICE_DIR/log/run" <<EOF
#!$TERMUX_PREFIX/bin/bash
set -eu
exec $TERMUX_PREFIX/bin/svlogd -tt "$CORE_LOG_DIR"
EOF
chmod 755 "$CORE_SERVICE_DIR/log/run"

ensure_service_daemon
"$TERMUX_PREFIX/bin/sv-enable" "$CORE_SERVICE" >/dev/null 2>&1 || true
"$TERMUX_PREFIX/bin/sv" restart "$CORE_SERVICE" >/dev/null 2>&1 \
    || "$TERMUX_PREFIX/bin/sv" up "$CORE_SERVICE" >/dev/null 2>&1 \
    || true

log "Waiting for LLDAP on 127.0.0.1:$LLDAP_LDAP_PORT"
if ! wait_for_port "127.0.0.1" "$LLDAP_LDAP_PORT" 60; then
    warn "LLDAP did not answer. Check: $CORE_LOG_DIR/current"
    die "LLDAP did not become ready; app-manager setup was not run."
fi
ok "LLDAP is answering on 127.0.0.1:$LLDAP_LDAP_PORT"

log "Waiting for Caddy on 127.0.0.1:$CADDY_PUBLIC_PORT"
if ! wait_for_url "http://127.0.0.1:${CADDY_PUBLIC_PORT}/__health" 60; then
    warn "Caddy did not answer. Check: $CORE_LOG_DIR/current"
    die "Caddy did not become ready; app-manager setup was not run."
fi
ok "Caddy is answering on 127.0.0.1:$CADDY_PUBLIC_PORT"

# ---------------------------------------------------------------------------
# app-manager
# ---------------------------------------------------------------------------

prepare_app_manager() {
    APP_MANAGER_SETUP_SCRIPT=""

    if [ -n "$APP_MANAGER_SETUP" ]; then
        [ -f "$APP_MANAGER_SETUP" ] \
            || die "APP_MANAGER_SETUP does not point to a file: $APP_MANAGER_SETUP"
        if [ ! -d "$APP_MANAGER_HOME" ]; then
            die "APP_MANAGER_SETUP requires an extracted app-manager checkout at APP_MANAGER_HOME=$APP_MANAGER_HOME."
        fi
    fi

    if [ -f "$APP_MANAGER_HOME/termux-setup.sh" ] \
        && [ -f "$APP_MANAGER_HOME/composer.json" ] \
        && [ -f "$APP_MANAGER_HOME/spark" ]; then
        APP_MANAGER_SETUP_SCRIPT="$APP_MANAGER_HOME/termux-setup.sh"
    else
        if [ -e "$APP_MANAGER_HOME" ]; then
            die "$APP_MANAGER_HOME exists but is not a complete app-manager checkout."
        fi

        log "Downloading app-manager"
        mkdir -p "$CORE_HOME/downloads"
        if ! curl -fsSL "$APP_MANAGER_ARCHIVE_URL" \
            -o "$CORE_HOME/downloads/app-manager.tar.gz"; then
            die "Could not download app-manager."
        fi
        rm -rf "$CORE_HOME/downloads/app-manager-src"
        mkdir -p "$CORE_HOME/downloads/app-manager-src"
        tar -xzf "$CORE_HOME/downloads/app-manager.tar.gz" \
            -C "$CORE_HOME/downloads/app-manager-src"
        top="$(find "$CORE_HOME/downloads/app-manager-src" -mindepth 1 -maxdepth 1 -type d | head -n 1)"
        [ -n "$top" ] || die "The app-manager archive was empty."
        mkdir -p "$(dirname "$APP_MANAGER_HOME")"
        mv "$top" "$APP_MANAGER_HOME"
        APP_MANAGER_SETUP_SCRIPT="$APP_MANAGER_HOME/termux-setup.sh"
    fi

    # app-manager's setup only uses .git as a "this is a checkout" marker.
    # The archive has no .git and git is deliberately not installed.
    if [ ! -d "$APP_MANAGER_HOME/.git" ]; then
        mkdir -p "$APP_MANAGER_HOME/.git"
    fi

    # Remove git from app-manager's package list. The setup has a checkout, so
    # its clone fallback is never needed.
    cp "$APP_MANAGER_SETUP_SCRIPT" "$CORE_HOME/app-manager-termux-setup.sh"
    sed -i '/pkg install -y \\/,/; then/ s/ git / /' \
        "$CORE_HOME/app-manager-termux-setup.sh"
    sed -i 's/curl git nginx/curl nginx/' \
        "$CORE_HOME/app-manager-termux-setup.sh"
    if grep -q 'curl git nginx' "$CORE_HOME/app-manager-termux-setup.sh"; then
        warn "Could not remove git from app-manager's package list; its setup may install git/openssh."
    fi
    APP_MANAGER_SETUP_SCRIPT="$CORE_HOME/app-manager-termux-setup.sh"
}

prepare_app_manager

export APP_MANAGER_DATA
export APP_MANAGER_PORT
export APP_MANAGER_SERVICE
export APP_MANAGER_HOME
export APP_MANAGER_BIND="127.0.0.1"
export APP_MANAGER_URL="$base_url"
export APP_MANAGER_DOMAIN="$domain"
export CADDY_CONFIG_PATH
export CADDY_NETWORK
export LDAP_URI="ldap://127.0.0.1:$LLDAP_LDAP_PORT"
export LDAP_HOST="127.0.0.1"
export LDAP_PORT="$LLDAP_LDAP_PORT"
export LLDAP_URL="http://127.0.0.1:$LLDAP_HTTP_PORT"
export LDAP_USER_BASE_DN="ou=people,dc=example,dc=com"
export LDAP_GROUP_BASE_DN="ou=groups,dc=example,dc=com"
export LDAP_USER_ATTRIBUTE="uid"
export LDAP_ADMIN_GROUP="lldap_admin"
export LDAP_START_TLS="false"
export UDOCKER_EXEC_MODE
export TZ

log "Running app-manager's termux-setup.sh"
if bash "$APP_MANAGER_SETUP_SCRIPT"; then
    app_manager_setup_status=0
else
    app_manager_setup_status=$?
fi

if [ "$app_manager_setup_status" = "0" ] && [ -f "$APP_MANAGER_DATA/app-manager.env" ]; then
    append_env_var CADDY_PROXY_HOST "127.0.0.1"
    append_env_var CADDY_CONFIG_PATH "$CADDY_CONFIG_PATH"
    "$TERMUX_PREFIX/bin/sv" restart "$APP_MANAGER_SERVICE" >/dev/null 2>&1 || true
    if ! wait_for_url "http://127.0.0.1:${APP_MANAGER_PORT}/login" 30; then
        warn "app-manager did not come back after the environment update."
        app_manager_setup_status=1
    fi
fi

# app-manager may have written route snippets during setup. Validate the full
# static Caddyfile (including the imported snippets) before restarting Caddy.
if [ "$app_manager_setup_status" = "0" ]; then
    if "$CADDY_BIN" validate --config "$CADDY_CONFIG" --adapter caddyfile; then
        "$TERMUX_PREFIX/bin/sv" restart "$CORE_SERVICE" >/dev/null 2>&1 || true
        wait_for_port "127.0.0.1" "$LLDAP_LDAP_PORT" 60 || true
        wait_for_url "http://127.0.0.1:${CADDY_PUBLIC_PORT}/__health" 60 || true
    else
        warn "Caddy snippets in $CADDY_CONFIG_PATH are invalid; leaving the previous Caddy process running."
    fi
fi

# ---------------------------------------------------------------------------
# Summary
# ---------------------------------------------------------------------------

echo
ok "Termux setup complete."
echo "  Public URL:     $base_url"
echo "  Caddy HTTP:     0.0.0.0:${CADDY_PUBLIC_PORT}"
echo "  App-manager:    http://127.0.0.1:${APP_MANAGER_PORT} (loopback, behind Caddy)"
echo "  Core LLDAP:     ldap://127.0.0.1:${LLDAP_LDAP_PORT}"
echo "  LLDAP UI:       http://127.0.0.1:${LLDAP_HTTP_PORT}"
echo "  Forward auth:   127.0.0.1:${AUTH_PORT}"
echo "  LDAP base DN:   dc=example,dc=com"
echo "  LDAP admin:     admin"
if [ "$admin_password_created" = "1" ]; then
    echo "  Admin password: $admin_password"
    echo "                  (saved in $LLDAP_ADMIN_PASSWORD_FILE)"
else
    echo "  Admin password: $LLDAP_ADMIN_PASSWORD_FILE"
fi
echo
echo "  Caddy config:   $CADDY_CONFIG"
echo "  Caddy snippets: $CADDY_CONFIG_PATH"
echo "  Core logs:      $CORE_LOG_DIR/current"
echo "  Core service:   sv status $CORE_SERVICE"
echo "  App service:    sv status $APP_MANAGER_SERVICE"
echo
if [ "$app_manager_setup_status" = "0" ]; then
    echo "  app-manager setup: completed."
else
    echo "  app-manager setup: FAILED with status $app_manager_setup_status."
    echo "  The core services are still running; inspect the app-manager output above."
fi
echo
if [ "$SCHEME" = "https" ]; then
    echo "  HTTPS is enabled for public URLs, but Caddy itself listens on plain HTTP"
    echo "  at 0.0.0.0:${CADDY_PUBLIC_PORT}. Put a TLS-terminating reverse proxy in front."
else
    echo "  HTTPS is disabled. Caddy serves plain HTTP on 0.0.0.0:${CADDY_PUBLIC_PORT}."
fi
echo
echo "  app-manager writes Caddy route snippets to CADDY_CONFIG_PATH."
echo "  The static Caddyfile imports that directory."
echo

if [ "$app_manager_setup_status" != "0" ]; then
    exit "$app_manager_setup_status"
fi
