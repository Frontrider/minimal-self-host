#!/data/data/com.termux/files/usr/bin/bash
#
# termux-core.sh - set up Termux end to end.
#
# The full core image cannot run as-is under unrooted udocker. What does work,
# and what app-manager needs, is run from the core image with udocker host
# networking:
#
#   * LLDAP
#   * the basic-forward-auth service used by Caddy
#   * Caddy, serving app-manager and the catalog under one public URL
#
# Caddy runs from the core image but with a static configuration generated on
# the host. It does not use caddy-docker-proxy or the Docker socket. Catalog
# HTTP labels are translated into static Caddy routes at setup time; the
# app-manager setup is then run as the final step.
#
# The domain and HTTPS prompts are authoritative. They replace the automatic
# domain/HTTPS detection that the full core stack normally gets from No-IP,
# Anywherelan, Tailscale or Cloudflare. None of those work unrooted.
#
# Usage:
#   bash termux-core.sh
#
# Useful environment variables:
#   APP_MANAGER_DATA       app-manager state directory. Default:
#                          $HOME/.local/share/app-manager
#   APP_MANAGER_PORT       app-manager's loopback listener. Default: 8081
#   APP_MANAGER_HOME       app-manager checkout. Default: $HOME/app-manager
#   APP_MANAGER_REPO       Default: https://github.com/Frontrider/app-manager.git
#   APP_MANAGER_REF        Default: master
#   APP_MANAGER_SETUP      Optional path to an existing termux-setup.sh.
#   DOMAIN                 Skip the domain prompt.
#   HTTPS                  yes|no. Skip the HTTPS prompt.
#   CORE_IMAGE             Default: frontrider1/localhost:latest
#   CORE_EXEC_MODE         udocker execution mode. Default: P1.
#   CORE_RECREATE          Set to 1 to delete and re-extract the core container.
#   CADDY_PUBLIC_PORT      Public Caddy HTTP listener. Default: 8080.
#   CADDY_SITE_PORT        Internal Caddy route listener. Default: 18090.
#   CADDY_ADMIN_PORT       Caddy admin listener. Default: 12019.
#   CADDY_LLDAP_PORT       LLDAP web UI listener behind Caddy. Default: 8443.
#   LLDAP_LDAP_USER_PASS   Initial LLDAP admin password.
#
set -Eeuo pipefail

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
APP_MANAGER_REPO="${APP_MANAGER_REPO:-https://github.com/Frontrider/app-manager.git}"
APP_MANAGER_REF="${APP_MANAGER_REF:-master}"
APP_MANAGER_SETUP="${APP_MANAGER_SETUP:-}"
TZ="${TZ:-UTC}"

DOMAIN_OVERRIDE="${DOMAIN:-}"
HTTPS_OVERRIDE="${HTTPS:-}"
LLDAP_PASSWORD_OVERRIDE="${LLDAP_LDAP_USER_PASS:-}"

CORE_IMAGE="${CORE_IMAGE:-frontrider1/localhost:latest}"
CORE_EXEC_MODE="${CORE_EXEC_MODE:-P1}"
UDOCKER_EXEC_MODE="${UDOCKER_EXEC_MODE:-P1}"
CORE_HOME="$APP_MANAGER_DATA/core"
CORE_STATE_DIR="$CORE_HOME/state"
CORE_LOG_DIR="$CORE_HOME/logs/runit"
CORE_CADDY_DIR="$CORE_HOME/caddy"
CORE_ADMIN_PASSWORD_FILE="$CORE_HOME/admin_password"
CORE_SERVICE="core"
CORE_SERVICE_DIR="$TERMUX_PREFIX/var/service/$CORE_SERVICE"
GLOBAL_ENV_DIR="$APP_MANAGER_DATA/external/global-env"

CADDY_PUBLIC_PORT_OVERRIDE="${CADDY_PUBLIC_PORT:-}"
CADDY_PUBLIC_PORT="${CADDY_PUBLIC_PORT:-8080}"
CADDY_SITE_PORT="${CADDY_SITE_PORT:-18090}"
CADDY_ADMIN_PORT="${CADDY_ADMIN_PORT:-12019}"
CADDY_LLDAP_PORT="${CADDY_LLDAP_PORT:-8443}"
AUTH_PORT=9091
LLDAP_HTTP_PORT=17180
LLDAP_LDAP_PORT=3890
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
    die "Caddy, LLDAP, auth and app-manager cannot share port $APP_MANAGER_PORT. Set APP_MANAGER_PORT to a different loopback port."
fi

case "$CORE_EXEC_MODE" in
    P1|P2) ;;
    *) warn "CORE_EXEC_MODE=$CORE_EXEC_MODE may not share the host network; use P1 or P2 so LLDAP is reachable at 127.0.0.1." ;;
esac
case "$UDOCKER_EXEC_MODE" in
    P1|P2) ;;
    *) warn "UDOCKER_EXEC_MODE=$UDOCKER_EXEC_MODE may isolate catalog containers from LLDAP; use P1 or P2." ;;
esac

# ---------------------------------------------------------------------------
# Packages
# ---------------------------------------------------------------------------

log "Updating Termux package lists"
pkg update -y >/dev/null 2>&1 || warn "pkg update failed; continuing with the current package lists."

log "Installing packages needed by the core service"
if ! pkg install -y \
    ca-certificates coreutils curl git procps python termux-services udocker; then
    die "Could not install the required Termux packages. Run 'pkg update' and try again."
fi

for command in python3 udocker sv svlogd service-daemon; do
    command -v "$command" >/dev/null 2>&1 \
        || die "$command is missing after package installation."
done

log "Initialising udocker"
udocker install >/dev/null 2>&1 || warn "udocker install reported a problem; continuing."
udocker version >/dev/null 2>&1 || die "udocker is not usable."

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

validate_domain() {
    python3 - "$1" <<'PY_VALIDATE_DOMAIN'
import ipaddress
import re
import sys

value = sys.argv[1]
if not value or re.search(r'[\s/\\?#@]', value):
    sys.exit(1)

host = value
port = None
if value.startswith('['):
    match = re.fullmatch(r'\[([0-9a-fA-F:.]+)\](?::(\d{1,5}))?', value)
    if not match:
        sys.exit(1)
    host = match.group(1)
    port = match.group(2)
    try:
        if not isinstance(ipaddress.ip_address(host), ipaddress.IPv6Address):
            sys.exit(1)
    except ValueError:
        sys.exit(1)
elif value.count(':') == 1:
    host, port = value.split(':', 1)
    if not port.isdigit():
        sys.exit(1)
elif value.count(':') > 1:
    # Bare IPv6 is ambiguous in a URL; require the [address] form.
    sys.exit(1)

if port is not None and not (1 <= int(port) <= 65535):
    sys.exit(1)
bare = host.strip('[]')
try:
    ipaddress.ip_address(bare)
except ValueError:
    if len(bare) > 253 or not re.fullmatch(
        r'(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?)(?:\.(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?))*',
        bare,
        re.IGNORECASE,
    ):
        sys.exit(1)
PY_VALIDATE_DOMAIN
}

wait_for_port() {
    local host="$1"
    local port="$2"
    local attempts="${3:-60}"
    local index
    for ((index = 1; index <= attempts; index++)); do
        if python3 - "$host" "$port" <<'PY_WAIT_PORT' 2>/dev/null
import socket
import sys

sock = socket.socket()
sock.settimeout(1)
try:
    sock.connect((sys.argv[1], int(sys.argv[2])))
except OSError:
    raise SystemExit(1)
finally:
    sock.close()
PY_WAIT_PORT
        then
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

subst_file() {
    local file="$1"
    shift
    python3 - "$file" "$@" <<'PY_SUBST'
import sys

path = sys.argv[1]
pairs = sys.argv[2:]
with open(path, 'r', encoding='utf-8') as handle:
    text = handle.read()
for index in range(0, len(pairs), 2):
    text = text.replace(pairs[index], pairs[index + 1])
with open(path, 'w', encoding='utf-8') as handle:
    handle.write(text)
PY_SUBST
}

set_env_var() {
    local file="$1"
    local key="$2"
    local value="$3"
    python3 - "$file" "$key" "$value" <<'PY_SET_ENV'
import shlex
import sys

path, key, value = sys.argv[1:4]
with open(path, 'r', encoding='utf-8') as handle:
    lines = handle.read().splitlines()
output = []
seen = False
for line in lines:
    prefix = ''
    rest = line
    if line.startswith('export '):
        prefix = 'export '
        rest = line[len('export '):]
    name, separator, _value = rest.partition('=')
    if separator and name == key:
        output.append(prefix + key + '=' + shlex.quote(value))
        seen = True
    else:
        output.append(line)
if not seen:
    output.append('export ' + key + '=' + shlex.quote(value))
with open(path, 'w', encoding='utf-8') as handle:
    handle.write('\n'.join(output) + '\n')
PY_SET_ENV
}

ensure_service_daemon() {
    if ! "$TERMUX_PREFIX/bin/sv" status "$CORE_SERVICE" >/dev/null 2>&1; then
        ( "$TERMUX_PREFIX/bin/service-daemon" start >/dev/null 2>&1 & ) || true
        sleep 2
    fi
}

prepare_app_manager_setup() {
    APP_MANAGER_SETUP_SCRIPT=""

    if [ -n "$APP_MANAGER_SETUP" ]; then
        [ -f "$APP_MANAGER_SETUP" ] \
            || die "APP_MANAGER_SETUP does not point to a file: $APP_MANAGER_SETUP"
        APP_MANAGER_SETUP_SCRIPT="$APP_MANAGER_SETUP"
        return 0
    fi

    if [ -f "$APP_MANAGER_HOME/termux-setup.sh" ] \
        && [ -f "$APP_MANAGER_HOME/composer.json" ] \
        && [ -f "$APP_MANAGER_HOME/spark" ]; then
        APP_MANAGER_SETUP_SCRIPT="$APP_MANAGER_HOME/termux-setup.sh"
        return 0
    fi

    if [ -e "$APP_MANAGER_HOME" ]; then
        die "$APP_MANAGER_HOME exists but is not a complete app-manager checkout. Move it, or set APP_MANAGER_HOME or APP_MANAGER_SETUP."
    fi

    log "Cloning app-manager into $APP_MANAGER_HOME"
    git clone --depth 1 --branch "$APP_MANAGER_REF" "$APP_MANAGER_REPO" "$APP_MANAGER_HOME" \
        || die "Could not clone app-manager."
    APP_MANAGER_SETUP_SCRIPT="$APP_MANAGER_HOME/termux-setup.sh"
    [ -f "$APP_MANAGER_SETUP_SCRIPT" ] \
        && [ -f "$APP_MANAGER_HOME/composer.json" ] \
        && [ -f "$APP_MANAGER_HOME/spark" ] \
        || die "The app-manager checkout is incomplete (termux-setup.sh, composer.json or spark is missing)."
}

validate_caddyfile() {
    local file="$1"
    local name
    name="$(basename "$file")"
    udocker run \
        --name="$CORE_SERVICE" \
        --pull=reuse \
        --nometa \
        --entrypoint=/bin/caddy \
        --volume="$CORE_CADDY_DIR:/core-caddy" \
        --volume="$GLOBAL_ENV_DIR:/var/environment/global-env" \
        "$CORE_IMAGE" \
        validate --config "/core-caddy/$name" --adapter caddyfile
}

# ---------------------------------------------------------------------------
# Prompt for the supported settings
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
validate_domain "$domain" \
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
        warn "you add it to /etc/hosts, which requires root. Use a LAN IP or a DNS"
        warn "name for the public URL."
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

if [ -z "$CADDY_PUBLIC_PORT_OVERRIDE" ] \
    && [ "$SCHEME" = "http" ] && [ -n "$domain_port" ] \
    && [ "$domain_port" -ge 1024 ] && [ "$domain_port" -ne "$APP_MANAGER_PORT" ]; then
    CADDY_PUBLIC_PORT="$domain_port"
fi

if [ -n "$domain_port" ] && [ "$domain_port" = "$APP_MANAGER_PORT" ]; then
    die "The public port $domain_port is app-manager's loopback listener, which is hidden behind Caddy. Use :${CADDY_PUBLIC_PORT}, a reverse proxy, or set APP_MANAGER_PORT to a different loopback port."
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
    warn "No public port was given. Caddy listens on :${CADDY_PUBLIC_PORT}; put a"
    warn "reverse proxy on port 80 (or use a domain like host:${CADDY_PUBLIC_PORT})."
fi

if [ -z "$domain_port" ] && [ "$SCHEME" = "https" ]; then
    warn "No public port was given. Caddy listens on :${CADDY_PUBLIC_PORT}; put a"
    warn "TLS-terminating reverse proxy on port 443 in front of it."
fi

if [ -n "$domain_port" ] && [ "$domain_port" != "$CADDY_PUBLIC_PORT" ]; then
    warn "The public port $domain_port differs from Caddy's listener port ${CADDY_PUBLIC_PORT}."
    warn "Put a reverse proxy on port $domain_port, or set CADDY_PUBLIC_PORT=$domain_port."
fi

if [ -n "$domain_port" ] \
    && { [ "$domain_port" = "$CADDY_SITE_PORT" ] \
        || [ "$domain_port" = "$CADDY_ADMIN_PORT" ] \
        || [ "$domain_port" = "$CADDY_LLDAP_PORT" ] \
        || [ "$domain_port" = "$AUTH_PORT" ] \
        || [ "$domain_port" = "$LLDAP_HTTP_PORT" ] \
        || [ "$domain_port" = "$LLDAP_LDAP_PORT" ]; }; then
    warn "The public port $domain_port is already used internally by Caddy, LLDAP or auth."
    warn "Choose a different public port or put a reverse proxy in front of :${CADDY_PUBLIC_PORT}."
fi

if [ "$SCHEME" = "https" ] && [ -n "$domain_port" ] \
    && [ "$domain_port" = "$CADDY_PUBLIC_PORT" ]; then
    warn "Caddy already listens on ${CADDY_PUBLIC_PORT}; the TLS proxy must use a different address or port."
fi

if [ "$SCHEME" = "https" ]; then
    warn "HTTPS=yes only changes app-manager URLs and secure cookies."
    warn "Terminate TLS in front of Caddy's HTTP listener on :${CADDY_PUBLIC_PORT}."
    warn "The /users page is omitted in HTTPS mode because the local LLDAP UI is"
    warn "plain HTTP; use http://127.0.0.1:${LLDAP_HTTP_PORT} on the device."
fi

base_url="${SCHEME}://${domain}/"

# ---------------------------------------------------------------------------
# Prepare directories, LLDAP password and launchers
# ---------------------------------------------------------------------------

mkdir -p "$CORE_HOME" "$CORE_STATE_DIR" "$CORE_LOG_DIR" "$CORE_CADDY_DIR" "$GLOBAL_ENV_DIR"
chmod 700 "$CORE_HOME" "$CORE_STATE_DIR" "$GLOBAL_ENV_DIR" 2>/dev/null || true

admin_password_created=0
if [ -n "$LLDAP_PASSWORD_OVERRIDE" ]; then
    admin_password="$LLDAP_PASSWORD_OVERRIDE"
    if [ -s "$CORE_ADMIN_PASSWORD_FILE" ] \
        && [ "$(cat "$CORE_ADMIN_PASSWORD_FILE")" != "$admin_password" ]; then
        warn "LLDAP already has state. A changed initial admin password only takes"
        warn "effect for a fresh LLDAP database; the existing admin password wins."
    fi
    printf '%s' "$admin_password" > "$CORE_ADMIN_PASSWORD_FILE"
elif [ -s "$CORE_ADMIN_PASSWORD_FILE" ]; then
    admin_password="$(cat "$CORE_ADMIN_PASSWORD_FILE")"
else
    admin_password="$(python3 -c 'import secrets; print(secrets.token_urlsafe(24))')"
    printf '%s' "$admin_password" > "$CORE_ADMIN_PASSWORD_FILE"
    admin_password_created=1
fi
chmod 600 "$CORE_ADMIN_PASSWORD_FILE"

log "Writing the shared global environment"
printf '%s\n' "$domain_host" > "$GLOBAL_ENV_DIR/HOST"
printf '%s\n' "$domain" > "$GLOBAL_ENV_DIR/DOMAIN"
printf '%s\n' "$domain" > "$GLOBAL_ENV_DIR/domain"
printf '%s\n' "$HTTPS_ENABLED_VALUE" > "$GLOBAL_ENV_DIR/HTTPS_ENABLED"
printf '%s\n' "$SCHEME" > "$GLOBAL_ENV_DIR/SCHEME"
chmod 600 "$GLOBAL_ENV_DIR/HOST" "$GLOBAL_ENV_DIR/DOMAIN" "$GLOBAL_ENV_DIR/domain" \
    "$GLOBAL_ENV_DIR/HTTPS_ENABLED" "$GLOBAL_ENV_DIR/SCHEME"

cat > "$CORE_HOME/lldap-launch.sh" <<'LLDAP_LAUNCH_EOF'
#!/bin/sh
# This is the normal LLDAP startup from the core image, without s6.
set -eu
umask 077

: "${LLDAP_LDAP_USER_PASS:?LLDAP_LDAP_USER_PASS must be set}"
: "${CORE_INTERNAL_IP:=127.0.0.1}"

state=/var/lib/localhost/lldap
mkdir -p "$state"

[ -s "$state/jwt_secret" ] || openssl rand -hex 32 > "$state/jwt_secret"
[ -s "$state/key_seed" ] || openssl rand -hex 32 > "$state/key_seed"
export LLDAP_JWT_SECRET="$(cat "$state/jwt_secret")"
export LLDAP_KEY_SEED="$(cat "$state/key_seed")"
export LLDAP_DATABASE_URL="sqlite://$state/users.db?mode=rwc"

export LLDAP_LDAP_BASE_DN="dc=example,dc=com"
export LLDAP_LDAP_HOST="$CORE_INTERNAL_IP"
export LLDAP_LDAP_PORT="${LLDAP_LDAP_PORT:-3890}"

export LLDAP_HTTP_HOST="127.0.0.1"
export LLDAP_HTTP_PORT="${LLDAP_HTTP_PORT:-17180}"

cd /opt/lldap
./lldap run &
server_pid=$!
sh /etc/lldap/provision-service-account.sh &
provision_pid=$!

cleanup() {
    kill "$server_pid" "$provision_pid" 2>/dev/null || true
    wait "$server_pid" "$provision_pid" 2>/dev/null || true
}
trap cleanup EXIT
trap 'exit 0' TERM INT

wait "$server_pid"
LLDAP_LAUNCH_EOF
chmod 755 "$CORE_HOME/lldap-launch.sh"

cat > "$CORE_HOME/core-stack.sh" <<'CORE_STACK_EOF'
#!/bin/sh
set -eu

/core-lldap.sh &
lldap_pid=$!

LDAP_HOST=127.0.0.1 CORE_INTERNAL_IP=127.0.0.1 \
    python3 /etc/basic-forward-auth/server.py &
auth_pid=$!

/bin/caddy run --config /core-caddy/Caddyfile --adapter caddyfile &
caddy_pid=$!

cleanup() {
    kill "$lldap_pid" "$auth_pid" "$caddy_pid" 2>/dev/null || true
    wait "$lldap_pid" "$auth_pid" "$caddy_pid" 2>/dev/null || true
}
trap cleanup EXIT
trap 'exit 0' TERM INT

while kill -0 "$lldap_pid" 2>/dev/null \
    && kill -0 "$auth_pid" 2>/dev/null \
    && kill -0 "$caddy_pid" 2>/dev/null; do
    sleep 2
done
exit 1
CORE_STACK_EOF
chmod 755 "$CORE_HOME/core-stack.sh"

# ---------------------------------------------------------------------------
# Caddy configuration generator
# ---------------------------------------------------------------------------

cat > "$CORE_HOME/generate-caddy.py" <<'CADDY_GENERATOR_EOF'
#!/usr/bin/env python3
import os
import re
import sys

BLOCK_ORDER_DEFAULT = 2 ** 31 - 1
LABEL_RE = re.compile(r'^(?:(.+)\.)?(?:(\d+)_)?([^.]+?)(?:_(\d+))?$')


class Block:
    def __init__(self, order=BLOCK_ORDER_DEFAULT):
        self.order = order
        self.keys = []
        self.children = []

    def merge(self, other):
        for child in other.children:
            match = None
            for existing in self.children:
                if existing.order == child.order and existing.keys == child.keys:
                    match = existing
                    break
            if match is None:
                self.children.append(child)
            else:
                match.merge(child)

    def sort(self):
        for child in self.children:
            child.sort()
        self.children.sort(key=lambda block: (block.order, block.keys))

    def render(self, indent=0):
        line = '\t' * indent + ' '.join(quote_token(key) for key in self.keys)
        if not self.children:
            return line
        lines = [line + ' {']
        for child in self.children:
            lines.append(child.render(indent + 1))
        lines.append('\t' * indent + '}')
        return '\n'.join(lines)


def quote_token(token):
    token = str(token)
    if any(character.isspace() for character in token) or '"' in token:
        if '`' not in token:
            return '`' + token + '`'
        return '"' + token.replace('\\', '\\\\').replace('"', '\\"') + '"'
    return token


def parse_args(text):
    tokens = []
    index = 0
    length = len(text)
    while index < length:
        while index < length and text[index].isspace():
            index += 1
        if index >= length:
            break
        if text[index] == '"':
            index += 1
            buffer = []
            while index < length:
                character = text[index]
                if character == '\\' and index + 1 < length:
                    buffer.append(text[index + 1])
                    index += 2
                    continue
                if character == '"':
                    index += 1
                    break
                buffer.append(character)
                index += 1
            tokens.append(''.join(buffer))
        elif text[index] == '`':
            index += 1
            start = index
            while index < length and text[index] != '`':
                index += 1
            tokens.append(text[start:index])
            if index < length:
                index += 1
        else:
            start = index
            while index < length and not text[index].isspace():
                index += 1
            tokens.append(text[start:index])
    return tokens


def parse_path(path):
    match = LABEL_RE.match(path)
    if not match:
        return '', BLOCK_ORDER_DEFAULT, path
    parent = match.group(1) or ''
    order = int(match.group(2)) if match.group(2) else BLOCK_ORDER_DEFAULT
    name = match.group(3) or path
    return parent, order, name


def get_or_create(container, path, blocks):
    if path in blocks:
        return blocks[path]
    parent_path, order, name = parse_path(path)
    block = Block(order)
    if parent_path:
        parent = get_or_create(container, parent_path, blocks)
        block.keys.append(name)
        parent.children.append(block)
    else:
        container.children.append(block)
    blocks[path] = block
    return block


def labels_to_blocks(labels):
    container = Block()
    blocks = {}
    for label, value in labels.items():
        block = get_or_create(container, label, blocks)
        block.keys.extend(parse_args(value))
    return container


def env_substitute(value, env):
    def replace(match):
        name = match.group(1)
        default = match.group(2)
        if name in env and env[name] != '':
            return env[name]
        return default if default is not None else ''

    return re.sub(r'\$\{([A-Za-z_][A-Za-z0-9_]*)(?::-([^}]*))?\}', replace, value)


def service_ports(service):
    ports = []
    for key in ('expose', 'ports'):
        values = service.get(key) or []
        if not isinstance(values, list):
            continue
        for item in values:
            if isinstance(item, dict):
                target = item.get('target')
                if isinstance(target, int):
                    ports.append(target)
                continue
            if not isinstance(item, str):
                continue
            candidate = item.split('/')[0].split(':')[-1]
            if candidate.isdigit():
                ports.append(int(candidate))
    return sorted(set(ports))


def upstreams_substitute(value, service):
    def replace(match):
        port = match.group(1)
        if port:
            return '127.0.0.1:' + port
        ports = service_ports(service)
        if ports:
            return '127.0.0.1:' + str(ports[0])
        return '127.0.0.1'

    return re.sub(r'\{\{\s*upstreams\s*(\d+)?\s*\}\}', replace, value)


def normalize_labels(labels):
    if isinstance(labels, dict):
        return {str(key): '' if value is None else str(value) for key, value in labels.items()}
    if isinstance(labels, list):
        result = {}
        for item in labels:
            if not isinstance(item, str):
                continue
            if '=' in item:
                key, value = item.split('=', 1)
                result[key] = value
            else:
                result[item] = ''
        return result
    return {}


def iter_compose_files(roots):
    names = {'compose.yaml', 'compose.yml', 'docker-compose.yaml', 'docker-compose.yml'}
    seen = set()
    for root in roots:
        if not root or not os.path.isdir(root):
            continue
        for dirpath, dirnames, filenames in os.walk(root, followlinks=False):
            dirnames[:] = [
                name for name in dirnames
                if not os.path.islink(os.path.join(dirpath, name))
            ]
            for name in filenames:
                if name not in names:
                    continue
                path = os.path.join(dirpath, name)
                if os.path.islink(path) or not os.path.isfile(path):
                    continue
                real = os.path.realpath(path)
                if real in seen:
                    continue
                seen.add(real)
                yield path


def main():
    arguments = sys.argv[1:]
    catalog = '--catalog' in arguments
    arguments = [argument for argument in arguments if argument != '--catalog']
    if not arguments:
        print('usage: generate-caddy.py [--catalog] OUTPUT', file=sys.stderr)
        return 1
    output = arguments[0]

    site_port = int(os.environ['CADDY_SITE_PORT'])
    public_port = int(os.environ['CADDY_PUBLIC_PORT'])
    admin_port = int(os.environ['CADDY_ADMIN_PORT'])
    lldap_ui_port = int(os.environ['CADDY_LLDAP_PORT'])
    app_port = int(os.environ['APP_MANAGER_PORT'])
    lldap_http_port = int(os.environ['LLDAP_HTTP_PORT'])
    auth_port = int(os.environ['AUTH_PORT'])
    scheme = os.environ.get('SCHEME', 'http')

    html = (
        '<html><body style="margin:0"><iframe src="'
        + scheme
        + '://{file./var/environment/global-env/HOST}:'
        + str(lldap_ui_port)
        + '/" style="border:0;width:100vw;height:100vh"></iframe></body></html>'
    )
    respond_value = '"' + html.replace('"', '\\"') + '" 200'

    base_labels = {
        'caddy': f':{site_port}',
        'caddy.0_handle': '/__health',
        'caddy.0_handle.0_respond': '200',
        'caddy.7_replace.match.header': 'Content-Type text/html*',
        'caddy.7_replace': '</body> {file./etc/caddy/menu.html}</body>',
        'caddy.10_handle': '/sidebar*',
        'caddy.10_handle.0_forward_auth': f'127.0.0.1:{auth_port}',
        'caddy.10_handle.0_forward_auth.uri': '/auth/api/authz/forward-auth',
        'caddy.10_handle.0_forward_auth.copy_headers': 'Remote-User Remote-Groups Remote-Name Remote-Email',
        'caddy.10_handle.1_reverse_proxy': f'127.0.0.1:{app_port}',
        'caddy.99_handle': '',
        'caddy.99_handle.1_reverse_proxy': f'127.0.0.1:{app_port}',
    }
    if scheme == 'http':
        base_labels.update({
            'caddy.8_handle': '/users*',
            'caddy.8_handle.0_header': 'Content-Type "text/html; charset=utf-8"',
            'caddy.8_handle.1_respond': respond_value,
        })

    base_container = labels_to_blocks(base_labels)
    site_block = None
    for block in base_container.children:
        if block.keys:
            site_block = block
            break
    if site_block is None:
        print('base caddy labels produced no site block', file=sys.stderr)
        return 1

    if catalog:
        try:
            import yaml
        except ImportError:
            print('PyYAML is not available; skipping catalog routes', file=sys.stderr)
        else:
            env = dict(os.environ)
            home = env.get('APP_MANAGER_HOME', '')
            roots = [
                os.path.join(home, 'apps'),
                os.path.join(home, 'writable', 'catalog'),
                os.path.join(env.get('APP_MANAGER_DATA', ''), 'writable', 'catalog'),
            ]
            for path in iter_compose_files(roots):
                try:
                    with open(path, 'r', encoding='utf-8') as handle:
                        document = yaml.safe_load(handle)
                except Exception as exception:
                    print(f'skipping {path}: {exception}', file=sys.stderr)
                    continue
                if not isinstance(document, dict):
                    continue
                services = document.get('services') or {}
                if not isinstance(services, dict):
                    continue
                for service_name, service in services.items():
                    if not isinstance(service, dict):
                        continue
                    labels = normalize_labels(service.get('labels'))
                    caddy_labels = {}
                    skip_layer4 = False
                    for key, value in labels.items():
                        if key in ('caddy_ingress_network', 'caddy_controlled_server'):
                            continue
                        if key.startswith('caddy_'):
                            if key.startswith('caddy_1'):
                                skip_layer4 = True
                            continue
                        if key == 'caddy' or key.startswith('caddy.'):
                            caddy_labels[key] = env_substitute(value, env)
                    if skip_layer4:
                        print(f'skipping layer4 labels in {path} ({service_name})', file=sys.stderr)
                    if 'caddy' not in caddy_labels:
                        continue
                    address = caddy_labels['caddy'].strip()
                    if address not in (':90', f':{site_port}'):
                        print(f'skipping non-main caddy site {address!r} in {path} ({service_name})', file=sys.stderr)
                        continue
                    caddy_labels['caddy'] = f':{site_port}'
                    for key, value in list(caddy_labels.items()):
                        caddy_labels[key] = upstreams_substitute(value, service)
                        if '{{' in caddy_labels[key]:
                            print(f'skipping unresolved template in {path} ({service_name}): {key}', file=sys.stderr)
                            caddy_labels.pop(key, None)
                    container = labels_to_blocks(caddy_labels)
                    catalog_site = None
                    for block in container.children:
                        if block.keys:
                            catalog_site = block
                            break
                    if catalog_site is not None:
                        site_block.merge(catalog_site)

    site_block.sort()

    lines = [
        '{',
        '\tauto_https off',
        f'\tadmin 127.0.0.1:{admin_port}',
        '\tservers {',
        '\t\ttrusted_proxies static 127.0.0.1/8',
        '\t}',
        '}',
        '',
        f':{lldap_ui_port} {{',
        f'\treverse_proxy 127.0.0.1:{lldap_http_port}',
        '}',
        '',
        f':{public_port} {{',
        f'\treverse_proxy 127.0.0.1:{site_port}',
        '}',
        '',
        f'127.0.0.1:{site_port} {{',
        '\troute {',
    ]
    for child in site_block.children:
        lines.append(child.render(2))
    lines.extend([
        '\t}',
        '}',
        '',
    ])

    with open(output, 'w', encoding='utf-8') as handle:
        handle.write('\n'.join(lines))
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
CADDY_GENERATOR_EOF
chmod 755 "$CORE_HOME/generate-caddy.py"

# ---------------------------------------------------------------------------
# Install and prepare udocker / the core container
# ---------------------------------------------------------------------------

if [ "${CORE_RECREATE:-0}" = "1" ] && udocker inspect "$CORE_SERVICE" >/dev/null 2>&1; then
    log "Removing the existing core container because CORE_RECREATE=1"
    udocker rm -f "$CORE_SERVICE" || warn "Could not remove the existing core container."
fi

log "Pulling $CORE_IMAGE"
if ! udocker pull "$CORE_IMAGE"; then
    die "Could not pull $CORE_IMAGE. Check the network connection and the image tag."
fi

if ! udocker inspect "$CORE_SERVICE" >/dev/null 2>&1; then
    log "Creating the udocker container '$CORE_SERVICE'"
    udocker create --name="$CORE_SERVICE" "$CORE_IMAGE" \
        || die "Could not create the core container."
fi

# PRoot bind mounts are happier when the guest-side mount points exist.
CORE_ROOT="$(udocker inspect -p "$CORE_SERVICE" 2>/dev/null | tr -d '\r\n' || true)"
if [ -n "$CORE_ROOT" ] && [ -d "$CORE_ROOT" ]; then
    mkdir -p "$CORE_ROOT/var/lib/localhost" "$CORE_ROOT/var/environment/global-env" 2>/dev/null || true
    : > "$CORE_ROOT/core-lldap.sh" 2>/dev/null || true
    : > "$CORE_ROOT/core-stack.sh" 2>/dev/null || true
    mkdir -p "$CORE_ROOT/core-caddy" 2>/dev/null || true
fi

log "Selecting udocker execution mode $CORE_EXEC_MODE for core"
udocker setup --execmode="$CORE_EXEC_MODE" "$CORE_SERVICE" >/dev/null 2>&1 \
    || warn "Could not set execution mode $CORE_EXEC_MODE. Try CORE_EXEC_MODE=P2."

# ---------------------------------------------------------------------------
# Generate and validate the initial Caddy configuration
# ---------------------------------------------------------------------------

export CADDY_SITE_PORT CADDY_PUBLIC_PORT CADDY_ADMIN_PORT CADDY_LLDAP_PORT
export APP_MANAGER_PORT APP_MANAGER_DATA APP_MANAGER_HOME
export AUTH_PORT LLDAP_HTTP_PORT LLDAP_LDAP_PORT
export DOMAIN="$domain" DOMAIN_HOST="$domain_host" SCHEME HTTPS_ENABLED="$HTTPS_ENABLED_VALUE"
export CADDY_NETWORK CADDY_SITE=":$CADDY_SITE_PORT"

log "Generating Caddy configuration"
python3 "$CORE_HOME/generate-caddy.py" "$CORE_CADDY_DIR/Caddyfile" \
    || die "Could not generate the base Caddy configuration."
if ! validate_caddyfile "$CORE_CADDY_DIR/Caddyfile"; then
    die "The generated Caddy configuration failed validation."
fi
cp "$CORE_CADDY_DIR/Caddyfile" "$CORE_CADDY_DIR/Caddyfile.base"

# ---------------------------------------------------------------------------
# Supervisor service
# ---------------------------------------------------------------------------

cat > "$CORE_HOME/run-core.sh" <<'RUN_CORE_EOF'
#!@PREFIX@/bin/bash
set -u
export PATH="@PREFIX@/bin:$PATH"

CORE_IMAGE="@CORE_IMAGE@"
CORE_STATE_DIR="@CORE_STATE_DIR@"
GLOBAL_ENV_DIR="@GLOBAL_ENV_DIR@"
CORE_HOME="@CORE_HOME@"
CORE_ADMIN_PASSWORD_FILE="@CORE_ADMIN_PASSWORD_FILE@"
DOMAIN="@DOMAIN@"
TZ_VALUE="@TZ@"

mkdir -p "$CORE_STATE_DIR" "$CORE_HOME/logs"
chmod 700 "$CORE_HOME" 2>/dev/null || true

child=""
stop() {
    trap - TERM INT
    if [ -n "$child" ]; then
        pkill -TERM -P "$child" 2>/dev/null || true
        kill "$child" 2>/dev/null || true
        wait "$child" 2>/dev/null || true
    fi
    exit 0
}
trap stop TERM INT

while :; do
    admin_password="$(cat "$CORE_ADMIN_PASSWORD_FILE" 2>/dev/null || true)"
    if [ -z "$admin_password" ]; then
        echo "core: missing admin password file: $CORE_ADMIN_PASSWORD_FILE" >&2
        sleep 5
        continue
    fi

    echo "core: starting LLDAP, forward-auth and Caddy"
    udocker run \
        --name=core \
        --pull=reuse \
        --nometa \
        --entrypoint=/bin/sh \
        --env="LLDAP_LDAP_USER_PASS=$admin_password" \
        --env="CORE_INTERNAL_IP=127.0.0.1" \
        --env="LLDAP_LDAP_PORT=3890" \
        --env="LLDAP_HTTP_HOST=127.0.0.1" \
        --env="LLDAP_HTTP_PORT=17180" \
        --env="DOMAIN=$DOMAIN" \
        --env="TZ=$TZ_VALUE" \
        --volume="$CORE_STATE_DIR:/var/lib/localhost" \
        --volume="$GLOBAL_ENV_DIR:/var/environment/global-env" \
        --volume="$CORE_HOME/lldap-launch.sh:/core-lldap.sh" \
        --volume="$CORE_HOME/core-stack.sh:/core-stack.sh" \
        --volume="$CORE_HOME/caddy:/core-caddy" \
        "$CORE_IMAGE" \
        /core-stack.sh &
    child=$!
    wait "$child"
    status=$?
    child=""
    echo "core: stack exited with status $status; restarting in 5 seconds" >&2
    sleep 5
done
RUN_CORE_EOF
subst_file "$CORE_HOME/run-core.sh" \
    "@PREFIX@" "$TERMUX_PREFIX" \
    "@CORE_IMAGE@" "$CORE_IMAGE" \
    "@CORE_STATE_DIR@" "$CORE_STATE_DIR" \
    "@GLOBAL_ENV_DIR@" "$GLOBAL_ENV_DIR" \
    "@CORE_HOME@" "$CORE_HOME" \
    "@CORE_ADMIN_PASSWORD_FILE@" "$CORE_ADMIN_PASSWORD_FILE" \
    "@DOMAIN@" "$domain" \
    "@TZ@" "$TZ"
chmod 755 "$CORE_HOME/run-core.sh"

mkdir -p "$CORE_SERVICE_DIR/log"

cat > "$CORE_SERVICE_DIR/run" <<'CORE_SERVICE_RUN_EOF'
#!@PREFIX@/bin/bash
set -eu
exec "@CORE_HOME@/run-core.sh"
CORE_SERVICE_RUN_EOF
subst_file "$CORE_SERVICE_DIR/run" \
    "@PREFIX@" "$TERMUX_PREFIX" \
    "@CORE_HOME@" "$CORE_HOME"
chmod 755 "$CORE_SERVICE_DIR/run"

cat > "$CORE_SERVICE_DIR/log/run" <<'CORE_LOG_RUN_EOF'
#!@PREFIX@/bin/bash
set -eu
exec @PREFIX@/bin/svlogd -tt "@CORE_LOG_DIR@"
CORE_LOG_RUN_EOF
subst_file "$CORE_SERVICE_DIR/log/run" \
    "@PREFIX@" "$TERMUX_PREFIX" \
    "@CORE_LOG_DIR@" "$CORE_LOG_DIR"
chmod 755 "$CORE_SERVICE_DIR/log/run"

# ---------------------------------------------------------------------------
# Start core
# ---------------------------------------------------------------------------

ensure_service_daemon
"$TERMUX_PREFIX/bin/sv-enable" "$CORE_SERVICE" >/dev/null 2>&1 || true
"$TERMUX_PREFIX/bin/sv" restart "$CORE_SERVICE" >/dev/null 2>&1 \
    || "$TERMUX_PREFIX/bin/sv" up "$CORE_SERVICE" >/dev/null 2>&1 \
    || true

log "Waiting for LLDAP on 127.0.0.1:3890"
if ! wait_for_port "127.0.0.1" 3890 60; then
    warn "LLDAP did not answer. Check: $CORE_LOG_DIR/current"
    die "LLDAP did not become ready; app-manager setup was not run."
fi
ok "LLDAP is answering on 127.0.0.1:3890"

log "Waiting for Caddy on 127.0.0.1:${CADDY_PUBLIC_PORT}"
if ! wait_for_url "http://127.0.0.1:${CADDY_PUBLIC_PORT}/__health" 60; then
    warn "Caddy did not answer. Check: $CORE_LOG_DIR/current"
    die "Caddy did not become ready; app-manager setup was not run."
fi
ok "Caddy is answering on 127.0.0.1:${CADDY_PUBLIC_PORT}"

# ---------------------------------------------------------------------------
# Run app-manager's termux-setup.sh as the final step
# ---------------------------------------------------------------------------

prepare_app_manager_setup

# The setup script may live in a checkout other than APP_MANAGER_HOME. Use the
# actual source directory for both app-manager and the Caddy catalog scanner.
APP_MANAGER_PARENT="$(cd -- "$(dirname -- "$APP_MANAGER_SETUP_SCRIPT")" >/dev/null 2>&1 && pwd -P)"
for candidate in "$APP_MANAGER_PARENT" "$APP_MANAGER_PARENT/.."; do
    if [ -f "$candidate/composer.json" ] && [ -f "$candidate/spark" ]; then
        APP_MANAGER_HOME="$(cd -- "$candidate" >/dev/null 2>&1 && pwd -P)"
        break
    fi
done

export APP_MANAGER_DATA
export APP_MANAGER_PORT
export APP_MANAGER_SERVICE
export APP_MANAGER_HOME
export APP_MANAGER_BIND="127.0.0.1"
export APP_MANAGER_URL="$base_url"
export APP_MANAGER_DOMAIN="$domain"
export CADDY_NETWORK
export LDAP_URI="ldap://127.0.0.1:3890"
export LDAP_HOST="127.0.0.1"
export LDAP_PORT="3890"
export LLDAP_URL="http://127.0.0.1:17180"
export LDAP_USER_BASE_DN="ou=people,dc=example,dc=com"
export LDAP_GROUP_BASE_DN="ou=groups,dc=example,dc=com"
export LDAP_USER_ATTRIBUTE="uid"
export LDAP_ADMIN_GROUP="lldap_admin"
export LDAP_START_TLS="false"
export UDOCKER_EXEC_MODE
export TZ

log "Running app-manager's termux-setup.sh as the final step: $APP_MANAGER_SETUP_SCRIPT"
if bash "$APP_MANAGER_SETUP_SCRIPT"; then
    app_manager_setup_status=0
else
    app_manager_setup_status=$?
fi

# app-manager's setup does not write CADDY_PROXY_HOST, but app-manager must
# trust the loopback Caddy proxy for X-Forwarded-* headers.
if [ "$app_manager_setup_status" = "0" ] && [ -f "$APP_MANAGER_DATA/app-manager.env" ]; then
    set_env_var "$APP_MANAGER_DATA/app-manager.env" CADDY_PROXY_HOST "127.0.0.1"
    "$TERMUX_PREFIX/bin/sv" restart "$APP_MANAGER_SERVICE" >/dev/null 2>&1 || true
    if ! wait_for_url "http://127.0.0.1:${APP_MANAGER_PORT}/login" 30; then
        warn "app-manager did not come back after the proxy-trust restart."
        app_manager_setup_status=1
    fi
fi

# ---------------------------------------------------------------------------
# Add catalog routes to Caddy, then reload it
# ---------------------------------------------------------------------------

catalog_caddy_status=0
if [ "$app_manager_setup_status" = "0" ]; then
    CATALOG_PYTHON=""
    if [ -x "$APP_MANAGER_DATA/venv/bin/python" ] \
        && "$APP_MANAGER_DATA/venv/bin/python" -c 'import yaml' >/dev/null 2>&1; then
        CATALOG_PYTHON="$APP_MANAGER_DATA/venv/bin/python"
    fi

    if [ -z "$CATALOG_PYTHON" ]; then
        warn "PyYAML is unavailable; catalog routes were not added to Caddy."
        catalog_caddy_status=1
    else
        log "Generating Caddy catalog routes from app-manager's catalog"
        rm -f "$CORE_CADDY_DIR/Caddyfile.new"
        if "$CATALOG_PYTHON" "$CORE_HOME/generate-caddy.py" --catalog "$CORE_CADDY_DIR/Caddyfile.new"; then
            if validate_caddyfile "$CORE_CADDY_DIR/Caddyfile.new"; then
                cp "$CORE_CADDY_DIR/Caddyfile.new" "$CORE_CADDY_DIR/Caddyfile"
                rm -f "$CORE_CADDY_DIR/Caddyfile.new"
                "$TERMUX_PREFIX/bin/sv" restart "$CORE_SERVICE" >/dev/null 2>&1 || true

                if wait_for_port "127.0.0.1" 3890 60 \
                    && wait_for_url "http://127.0.0.1:${CADDY_PUBLIC_PORT}/__health" 60; then
                    ok "Caddy catalog routes are active"
                else
                    warn "Caddy did not return after applying catalog routes; restoring base routes."
                    cp "$CORE_CADDY_DIR/Caddyfile.base" "$CORE_CADDY_DIR/Caddyfile"
                    "$TERMUX_PREFIX/bin/sv" restart "$CORE_SERVICE" >/dev/null 2>&1 || true
                    catalog_caddy_status=1
                fi
            else
                warn "The generated Caddy catalog configuration failed validation; keeping base routes."
                rm -f "$CORE_CADDY_DIR/Caddyfile.new"
                catalog_caddy_status=1
            fi
        else
            warn "Caddy catalog route generation failed; keeping base routes."
            rm -f "$CORE_CADDY_DIR/Caddyfile.new"
            catalog_caddy_status=1
        fi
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
echo "  Core LLDAP:     ldap://127.0.0.1:3890 (udocker container '$CORE_SERVICE')"
echo "  LLDAP UI:       http://127.0.0.1:${LLDAP_HTTP_PORT} (local)"
echo "                  http://<host>:${CADDY_LLDAP_PORT}/ (via Caddy)"
echo "  Forward auth:   127.0.0.1:${AUTH_PORT}"
echo "  LDAP base DN:   dc=example,dc=com"
echo "  LDAP admin:     admin"
if [ "$admin_password_created" = "1" ]; then
    echo "  Admin password: $admin_password"
    echo "                  (saved in $CORE_ADMIN_PASSWORD_FILE)"
else
    echo "  Admin password: $CORE_ADMIN_PASSWORD_FILE"
fi
echo
echo "  Core logs:      $CORE_LOG_DIR/current"
echo "  Core service:   sv status $CORE_SERVICE"
echo "                  sv restart $CORE_SERVICE"
echo "  App service:    sv status $APP_MANAGER_SERVICE"
echo
if [ "$app_manager_setup_status" = "0" ]; then
    echo "  app-manager setup: completed."
else
    echo "  app-manager setup: FAILED with status $app_manager_setup_status."
    echo "  The core services are still running; inspect the app-manager output above."
fi
if [ "$catalog_caddy_status" = "0" ]; then
    echo "  Caddy catalog routes: active."
else
    echo "  Caddy catalog routes: not applied; base app-manager/LLDAP/auth routes are active."
    echo "  Catalog routes are regenerated on the next run of this script."
fi
echo
echo "  Caddy runs with a static configuration generated from the catalog labels."
echo "  layer4/TCP caddy labels are not translated under udocker."
echo
if [ "$SCHEME" = "https" ]; then
    echo "  HTTPS is enabled for public URLs, but Caddy itself listens on plain HTTP"
    echo "  at 0.0.0.0:${CADDY_PUBLIC_PORT}. Put a TLS-terminating reverse proxy in front."
else
    echo "  HTTPS is disabled. Caddy serves plain HTTP on 0.0.0.0:${CADDY_PUBLIC_PORT}."
fi
echo
echo "  Catalog and Caddy route changes are picked up on the next run of this script."
echo

if [ "$app_manager_setup_status" != "0" ]; then
    exit "$app_manager_setup_status"
fi
