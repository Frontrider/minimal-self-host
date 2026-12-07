#!/bin/sh
set -eu

if [ "${1:-}" != "--inside" ] && [ "${1:-}" != "--inside-awl" ] && [ "${1:-}" != "--inside-auth" ] && [ "${1:-}" != "--inside-app" ]; then
    root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
    image=${1:-minimal-self-host-core}
    for mode in false true; do
        docker run --rm --network none --entrypoint /bin/sh \
            -e CADDY_HTTPS_MODE_ENABLED="$mode" \
            -v "$root:/source:ro" \
            -v "$root/rootfs/etc/s6-overlay/s6-rc.d/anywherelan-enabled:/etc/s6-overlay/s6-rc.d/anywherelan-enabled:ro" \
            -v "$root/rootfs/etc/s6-overlay/s6-rc.d/domain-file:/etc/s6-overlay/s6-rc.d/domain-file:ro" \
            -v "$root/rootfs/etc/s6-overlay/s6-rc.d/noip-enabled:/etc/s6-overlay/s6-rc.d/noip-enabled:ro" \
            -v "$root/rootfs/etc/s6-overlay/s6-rc.d/cloudflare-enabled:/etc/s6-overlay/s6-rc.d/cloudflare-enabled:ro" \
            -v "$root/rootfs/etc/s6-overlay/noip-mode.sh:/etc/s6-overlay/noip-mode.sh:ro" \
            "$image" /source/tests/network-mode.sh --inside
    done
    docker run --rm --network none --cap-add NET_ADMIN --device /dev/net/tun \
        --entrypoint /bin/sh -e AWL_DATA_DIR=/tmp/awl \
        -v "$root:/source:ro" "$image" /source/tests/network-mode.sh --inside-awl
    docker run --rm --entrypoint /bin/sh -v "$root:/source:ro" "$image" -ec \
        'apk add --no-cache -q py3-ldap3 && exec /bin/sh /source/tests/network-mode.sh --inside-auth'
    for mode in off on; do
        docker run --rm --network none --entrypoint /bin/sh -e TEST_MODE="$mode" \
            -v "$root:/source:ro" -v /var/run/docker.sock:/var/run/docker.sock:ro \
            ghcr.io/frontrider/app-manager:0.0.15 /source/tests/network-mode.sh --inside-app
    done
    exit
fi

PATH="/command:$PATH"
export PATH
if [ "$1" = "--inside-app" ]; then
    domain=${TEST_DOMAIN:-local-host.awl}
    mkdir -p /var/environment/global-env
    printf '%s' "$TEST_MODE" > /var/environment/global-env/HTTPS_ENABLED
    printf '%s' "$domain" > /var/environment/global-env/DOMAIN
    export DOMAIN_DIRECTORY=/var/environment/global-env APP_SCHEME=https cookie_secure=true
    export CADDY_PROXY_HOST=127.0.0.1 app_indexPage=
    app-manager-entrypoint php-fpm >/tmp/app.log 2>&1 &
    unset APP_SCHEME cookie_secure
    tries=0
    until SCRIPT_NAME=/index.php SCRIPT_FILENAME=/var/www/html/public/index.php REQUEST_METHOD=GET \
        REQUEST_URI=/ SERVER_NAME="$domain" SERVER_PORT=80 HTTP_HOST="$domain" \
        HTTPS="$TEST_MODE" cgi-fcgi -bind -connect 127.0.0.1:9000 > /tmp/response 2>/dev/null; do
        tries=$((tries + 1))
        if [ "$tries" -ge 30 ]; then
            cat /tmp/app.log >&2
            exit 1
        fi
        sleep 1
    done
    if [ "$TEST_MODE" = off ]; then
        if ! grep -qi "^Location: http://$domain/login" /tmp/response; then
            cat /tmp/response >&2
            exit 1
        fi
        if grep -qi '^Set-Cookie:.*; secure' /tmp/response; then
            echo "HTTP session cookie is marked secure" >&2
            exit 1
        fi
    else
        if ! grep -qi "^Location: https://$domain/login" /tmp/response; then
            cat /tmp/response >&2
            exit 1
        fi
        grep -qi '^Set-Cookie:.*; secure' /tmp/response
    fi
    echo "App-manager mode $TEST_MODE ($domain) passed"
    exit
fi
if [ "$1" = "--inside-auth" ]; then
    export LLDAP_LDAP_HOST=127.0.0.1 LLDAP_HTTP_HOST=127.0.0.1
    export LLDAP_LDAP_USER_PASS=test-password LLDAP_JWT_SECRET=test-jwt-secret
    export LLDAP_KEY_SEED=test-key-seed LLDAP_DATABASE_URL=sqlite:///tmp/lldap.db?mode=rwc
    (cd /opt/lldap && exec ./lldap run) >/tmp/lldap.log 2>&1 &
    ldap_pid=$!
    LDAP_HOST=127.0.0.1 python3 /source/rootfs/etc/basic-forward-auth/server.py >/tmp/auth.log 2>&1 &
    tries=0
    until [ "$(curl -sS -o /dev/null -w '%{http_code}' -u admin:test-password \
        http://127.0.0.1:9091/auth/api/authz/forward-auth 2>/dev/null)" = 200 ]; do
        tries=$((tries + 1))
        if [ "$tries" -ge 30 ]; then
            cat /tmp/lldap.log /tmp/auth.log >&2
            exit 1
        fi
        sleep 1
    done
    curl -fsS -D /tmp/headers -o /dev/null -u admin:test-password \
        http://127.0.0.1:9091/auth/api/authz/forward-auth
    for pattern in '^Remote-User: admin' '^Remote-Groups: .*lldap_admin' '^Remote-Name:' '^Remote-Email:'; do
        if ! grep -qi "$pattern" /tmp/headers; then
            echo "Missing expected header: $pattern" >&2
            cat /tmp/headers >&2
            exit 1
        fi
    done
    status=$(curl -sS -o /dev/null -w '%{http_code}' -u admin:wrong \
        http://127.0.0.1:9091/auth/api/authz/forward-auth)
    if [ "$status" != 401 ]; then
        echo "Invalid credentials returned $status instead of 401" >&2
        cat /tmp/auth.log >&2
        exit 1
    fi
    [ "$(curl -sS -o /dev/null -w '%{http_code}' \
        http://127.0.0.1:9091/auth/api/authz/forward-auth)" = 401 ]
    /bin/caddy run --config /source/tests/forward-auth.Caddyfile --adapter caddyfile >/tmp/caddy-auth.log 2>&1 &
    tries=0
    until [ "$(curl -sS -o /dev/null -w '%{http_code}' http://127.0.0.1:18888/ 2>/dev/null)" = 401 ]; do
        tries=$((tries + 1))
        if [ "$tries" -ge 30 ]; then
            cat /tmp/caddy-auth.log >&2
            exit 1
        fi
        sleep 1
    done
    result=$(curl -fsS -u admin:test-password -H 'Remote-User: forged' http://127.0.0.1:18888/)
    case "$result" in
        admin\|*lldap_admin*\|*\|*) ;;
        *) echo "Unexpected forwarded identity: $result" >&2; exit 1 ;;
    esac
    kill "$ldap_pid"
    wait "$ldap_pid" || true
    [ "$(curl -sS -o /dev/null -w '%{http_code}' -u admin:test-password \
        http://127.0.0.1:9091/auth/api/authz/forward-auth)" = 503 ]
    echo "LDAP forward authentication passed"
    exit
fi
if [ "$1" = "--inside-awl" ]; then
    mkdir -p /var/environment/global-env
    rm -f /var/environment/global-env/DOMAIN
    /bin/sh /source/rootfs/etc/s6-overlay/s6-rc.d/anywherelan/run >/tmp/awl.log 2>&1 &
    awl_pid=$!
    await_domain() {
        expected=$1
        domain_tries=0
        until [ "$(cat /var/environment/global-env/DOMAIN 2>/dev/null)" = "$expected" ]; do
            domain_tries=$((domain_tries + 1))
            if [ "$domain_tries" -ge 30 ]; then
                echo "DOMAIN did not become $expected" >&2
                cat /var/environment/global-env/DOMAIN >&2 || true
                exit 1
            fi
            sleep 1
        done
    }
    tries=0
    until curl -fsS -o /dev/null http://127.0.0.1:8639/ 2>/dev/null; do
        tries=$((tries + 1))
        if [ "$tries" -ge 30 ] || ! kill -0 "$awl_pid" 2>/dev/null; then
            cat /tmp/awl.log >&2
            exit 1
        fi
        sleep 1
    done
    jq -e '.httpListenAddress == "127.0.0.1:8639" and .httpListenOnAdminHost == false and .p2pNode.name == "local-host" and (.p2pNode.peerId | length > 0)' \
        /tmp/awl/config_awl.json >/dev/null
    await_domain local-host.awl
    if curl -sS -o /dev/null --max-time 1 http://127.0.0.66:80/ 2>/dev/null; then
        echo "Anywherelan unexpectedly bound port 80" >&2
        exit 1
    fi
    peer_id=$(jq -r '.p2pNode.peerId' /tmp/awl/config_awl.json)
    kill "$awl_pid"
    wait "$awl_pid"
    jq '.p2pNode.name = "custom-name"' /tmp/awl/config_awl.json > /tmp/awl/config.new
    mv /tmp/awl/config.new /tmp/awl/config_awl.json
    /bin/sh /source/rootfs/etc/s6-overlay/s6-rc.d/anywherelan/run >/tmp/awl.log 2>&1 &
    awl_pid=$!
    tries=0
    until curl -fsS -o /dev/null http://127.0.0.1:8639/ 2>/dev/null; do
        tries=$((tries + 1))
        if [ "$tries" -ge 30 ] || ! kill -0 "$awl_pid" 2>/dev/null; then
            cat /tmp/awl.log >&2
            exit 1
        fi
        sleep 1
    done
    jq -e --arg peer_id "$peer_id" '.p2pNode.name == "custom-name" and .p2pNode.peerId == $peer_id' \
        /tmp/awl/config_awl.json >/dev/null
    await_domain custom-name.awl
    rm -f /var/environment/global-env/DOMAIN
    await_domain custom-name.awl
    echo "Anywherelan admin listener, peer name, and domain publishing passed"
    exit
fi

mkdir -p /var/environment/global-env /run/s6/container_environment
printf '%s' test.example > /var/environment/global-env/DOMAIN

fixture='main https://test.example/login http&#x3A;&#x2F;&#x2F;test.example&#x2F;login'
/bin/caddy respond --listen 127.0.0.1:90 \
    --header 'Content-Type: text/html; charset=utf-8' \
    --header 'Location: https://test.example/login' \
    --header 'Set-Cookie: ci_session=test; path=/; secure; HttpOnly' \
    --body "$fixture" >/dev/null 2>&1 &
/bin/caddy respond --listen 127.0.0.1:8639 --body admin >/dev/null 2>&1 &
mkdir -p /tmp/caddy/sites
cp /source/rootfs/etc/caddy/Caddyfile /tmp/caddy/Caddyfile
cp /source/rootfs/etc/caddy/sites-available/http.caddy /tmp/caddy/sites/http.caddy
/bin/caddy run --config /tmp/caddy/Caddyfile --adapter caddyfile >/dev/null 2>&1 &

tries=0
until curl -sS -o /dev/null http://127.0.0.1:8080/ 2>/dev/null; do
    tries=$((tries + 1))
    if [ "$tries" -ge 30 ]; then
        echo "Caddy did not start" >&2
        exit 1
    fi
    sleep 1
done

[ "$(curl -fsS http://127.0.0.1:8080/)" = admin ]
[ "$(curl -sS -o /dev/null -w '%{http_code}' http://127.0.0.1/__health)" = 200 ]
curl -sS -D /tmp/localhost-headers -o /tmp/localhost-body http://127.0.0.1:8082/
grep -qi '^Location: /login' /tmp/localhost-headers
if grep -qi '^Set-Cookie:.*; *secure' /tmp/localhost-headers; then
    echo "Localhost admin cookie is still marked secure" >&2
    cat /tmp/localhost-headers >&2
    exit 1
fi
if [ "$(cat /tmp/localhost-body)" != 'main /login /login' ]; then
    echo "Localhost admin body was not rewritten" >&2
    cat /tmp/localhost-body >&2
    exit 1
fi
if [ "$CADDY_HTTPS_MODE_ENABLED" = true ]; then
    [ "$(curl -sS -o /dev/null -w '%{http_code} %{redirect_url}' http://127.0.0.1/path)" = \
        "301 https://test.example/path" ]
else
    [ "$(curl -fsS http://127.0.0.1/)" = "$fixture" ]
fi

# A domain from the environment replaces the connectivity services.
printf '%s' stale.example > /var/environment/global-env/domain
printf '%s' direct.example:90 > /run/s6/container_environment/DOMAIN
/command/execlineb -c "$(cat /source/rootfs/etc/s6-overlay/s6-rc.d/domain-file/up)"
[ "$(cat /var/environment/global-env/DOMAIN)" = direct.example:90 ]
[ ! -e /var/environment/global-env/domain ]
printf '%s' 127.0.0.1:90 > /run/s6/container_environment/DOMAIN
/command/execlineb -c "$(cat /source/rootfs/etc/s6-overlay/s6-rc.d/domain-file/up)"
[ "$(cat /var/environment/global-env/DOMAIN)" = 127.0.0.1:90 ]
if /command/execlineb -c "$(cat /source/rootfs/etc/s6-overlay/s6-rc.d/anywherelan-enabled/up)"; then
    echo "Anywherelan started with DOMAIN configured" >&2
    exit 1
fi
rm -f /run/s6/container_environment/DOMAIN
/command/execlineb -c "$(cat /source/rootfs/etc/s6-overlay/s6-rc.d/domain-file/up)"
[ ! -e /var/environment/global-env/domain ]

# No-IP credentials turn DOMAIN into the public hostname and disable Anywherelan.
printf '%s' noip.example > /run/s6/container_environment/DOMAIN
printf '%s' noip-user > /run/s6/container_environment/NOIP_USERNAME
printf '%s' noip-pass > /run/s6/container_environment/NOIP_PASSWORD
/command/execlineb -c "$(cat /source/rootfs/etc/s6-overlay/s6-rc.d/domain-file/up)"
[ "$(cat /var/environment/global-env/DOMAIN)" = noip.example ]
if /command/execlineb -c "$(cat /source/rootfs/etc/s6-overlay/s6-rc.d/anywherelan-enabled/up)"; then
    echo "Anywherelan started with No-IP configured" >&2
    exit 1
fi
if ! /command/execlineb -c "$(cat /source/rootfs/etc/s6-overlay/s6-rc.d/noip-enabled/up)"; then
    echo "No-IP mode did not start" >&2
    exit 1
fi
if ! /usr/local/bin/noip-duc --version >/dev/null 2>&1; then
    echo "The official noip-duc client is not runnable" >&2
    exit 1
fi
if ! /usr/sbin/nginx -v >/dev/null 2>&1; then
    echo "nginx is not runnable" >&2
    exit 1
fi
if [ ! -x /usr/local/bin/anubis ]; then
    echo "anubis is not installed" >&2
    exit 1
fi
if ! /usr/bin/certbot --version >/dev/null 2>&1; then
    echo "certbot is not runnable" >&2
    exit 1
fi
rm -f /run/s6/container_environment/DOMAIN \
    /run/s6/container_environment/NOIP_USERNAME \
    /run/s6/container_environment/NOIP_PASSWORD

# Cloudflare Tunnel uses DOMAIN, disables Anywherelan, and conflicts with No-IP.
printf '%s' cf.example > /run/s6/container_environment/DOMAIN
printf '%s' tunnel-token > /run/s6/container_environment/CLOUDFLARE_TUNNEL_TOKEN
/command/execlineb -c "$(cat /source/rootfs/etc/s6-overlay/s6-rc.d/domain-file/up)"
[ "$(cat /var/environment/global-env/DOMAIN)" = cf.example ]
if /command/execlineb -c "$(cat /source/rootfs/etc/s6-overlay/s6-rc.d/anywherelan-enabled/up)"; then
    echo "Anywherelan started with Cloudflare configured" >&2
    exit 1
fi
if ! /command/execlineb -c "$(cat /source/rootfs/etc/s6-overlay/s6-rc.d/cloudflare-enabled/up)"; then
    echo "Cloudflare mode did not start" >&2
    exit 1
fi
if ! /usr/local/bin/cloudflared --version >/dev/null 2>&1; then
    echo "The official cloudflared client is not runnable" >&2
    exit 1
fi
printf '%s' noip-user > /run/s6/container_environment/NOIP_USERNAME
printf '%s' noip-pass > /run/s6/container_environment/NOIP_PASSWORD
if /command/execlineb -c "$(cat /source/rootfs/etc/s6-overlay/s6-rc.d/cloudflare-enabled/up)"; then
    echo "Cloudflare started with No-IP configured" >&2
    exit 1
fi
if /command/execlineb -c "$(cat /source/rootfs/etc/s6-overlay/s6-rc.d/noip-enabled/up)"; then
    echo "No-IP started with Cloudflare configured" >&2
    exit 1
fi
rm -f /run/s6/container_environment/DOMAIN \
    /run/s6/container_environment/CLOUDFLARE_TUNNEL_TOKEN \
    /run/s6/container_environment/NOIP_USERNAME \
    /run/s6/container_environment/NOIP_PASSWORD
echo "Network mode $CADDY_HTTPS_MODE_ENABLED passed"
