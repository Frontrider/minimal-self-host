#!/bin/sh
# Connectivity modes.
#
# DOMAIN is the public hostname. No-IP credentials and a Cloudflare Tunnel
# token select their modes, so a complete configuration cannot silently fall
# back to Anywherelan.
noip_configured() {
    [ -n "${NOIP_USERNAME:-}" ] && [ -n "${NOIP_PASSWORD:-}" ]
}

cloudflare_configured() {
    [ -n "${CLOUDFLARE_TUNNEL_TOKEN:-}" ]
}

public_domain_valid() {
    case "${DOMAIN:-}" in
        ''|*[!A-Za-z0-9.-]*) return 1 ;;
        *[A-Za-z]*) ;;
        *) return 1 ;;
    esac
    return 0
}
