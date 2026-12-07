#!/bin/sh
set -eu

live=/etc/letsencrypt/live/app
out=/var/environment/certs
group="${CERT_EXPORT_GROUP:-root}"

mkdir -p "$out"

cp "$live/fullchain.pem" "$out/fullchain.pem.tmp"
chmod 0644 "$out/fullchain.pem.tmp"
mv "$out/fullchain.pem.tmp" "$out/fullchain.pem"

cp "$live/privkey.pem" "$out/privkey.pem.tmp"
chmod 0640 "$out/privkey.pem.tmp"
chgrp "$group" "$out/privkey.pem.tmp" 2>/dev/null || true
mv "$out/privkey.pem.tmp" "$out/privkey.pem"

printf '%s' "${DOMAIN:-}" > "$out/DOMAIN"

# Restart nginx so it switches from the HTTP bootstrap to the TLS config and
# picks up a renewed certificate.
if [ -f /run/nginx.pid ]; then
    kill -QUIT "$(cat /run/nginx.pid)" 2>/dev/null || true
fi
