# Released service binaries, downloaded from GitHub releases.
ARG LLDAP_VERSION=v0.6.3
ARG AWL_VERSION=v0.20.0
ARG NOIP_DUC_VERSION=3.3.0
ARG CLOUDFLARED_VERSION=latest
ARG ANUBIS_VERSION=v1.28.2

# Build stage: fetches the s6-overlay runtime, copied into the image below.
FROM alpine:3.22 AS base-build
ARG S6_OVERLAY_VERSION=3.2.3.2
ARG TARGETARCH=amd64

RUN apk add --no-cache curl xz

RUN set -eux; \
    mkdir -p /s6root; \
    curl -fsSL "https://github.com/just-containers/s6-overlay/releases/download/v${S6_OVERLAY_VERSION}/s6-overlay-noarch.tar.xz" \
        -o /tmp/s6-overlay-noarch.tar.xz; \
    tar -C /s6root -Jxpf /tmp/s6-overlay-noarch.tar.xz; \
    case "$TARGETARCH" in \
        amd64) s6_arch=x86_64 ;; \
        arm64) s6_arch=aarch64 ;; \
        *) echo "Unsupported s6 architecture: $TARGETARCH" >&2; exit 1 ;; \
    esac; \
    curl -fsSL "https://github.com/just-containers/s6-overlay/releases/download/v${S6_OVERLAY_VERSION}/s6-overlay-${s6_arch}.tar.xz" \
        -o /tmp/s6-overlay-arch.tar.xz; \
    tar -C /s6root -Jxpf /tmp/s6-overlay-arch.tar.xz; \
    rm /tmp/s6-overlay-arch.tar.xz /tmp/s6-overlay-noarch.tar.xz

# Build stage: xcaddy compiles Caddy with the plugins, then only the binary is copied out.
FROM caddy:2-builder-alpine AS build

RUN xcaddy build --output /bin/caddy \
    --with github.com/lucaslorentz/caddy-docker-proxy/v2 \
    --with github.com/ueffel/caddy-imagefilter/v2/smartcrop \
    --with github.com/mholt/caddy-l4 \
    --with github.com/caddyserver/replace-response

# Build stage: downloads the released LLDAP binaries for the target architecture.
FROM alpine:3.22 AS auth-build
ARG LLDAP_VERSION
ARG TARGETARCH=amd64

RUN set -eux; \
    apk add --no-cache curl tar; \
    case "$TARGETARCH" in \
        amd64) lldap_arch=amd64 ;; \
        arm64) lldap_arch=aarch64 ;; \
        *) echo "Unsupported architecture: $TARGETARCH" >&2; exit 1 ;; \
    esac; \
    mkdir -p /authroot/opt; \
    curl -fsSL "https://github.com/lldap/lldap/releases/download/${LLDAP_VERSION}/${lldap_arch}-lldap.tar.gz" \
        | tar -C /authroot/opt -xz; \
    mv "/authroot/opt/${lldap_arch}-lldap" /authroot/opt/lldap; \
    chmod +x /authroot/opt/lldap/lldap /authroot/opt/lldap/lldap_set_password

FROM alpine:3.22 AS awl-build
ARG AWL_VERSION
ARG TARGETARCH=amd64

RUN set -eux; \
    apk add --no-cache ca-certificates curl tar; \
    case "$TARGETARCH" in \
        amd64) awl_arch=amd64 ;; \
        arm64) awl_arch=arm64 ;; \
        *) echo "Unsupported AWL architecture: $TARGETARCH" >&2; exit 1 ;; \
    esac; \
    mkdir -p /awlroot; \
    curl --retry 5 --retry-all-errors -fsSL \
        "https://github.com/anywherelan/awl/releases/download/${AWL_VERSION}/awl-linux-${awl_arch}-${AWL_VERSION}.tar.gz" \
        -o /tmp/awl.tar.gz; \
    tar -C /awlroot -xzf /tmp/awl.tar.gz; \
    test -x /awlroot/awl; \
    rm /tmp/awl.tar.gz

# Build stage: extracts No-IP's official prebuilt DUC. amd64 has a musl binary;
# arm64 only ships a glibc package binary, so gcompat is used at runtime.
FROM alpine:3.22 AS noip-duc-build
ARG NOIP_DUC_VERSION
ARG TARGETARCH=amd64

RUN set -eux; \
    apk add --no-cache binutils curl gzip tar xz zstd; \
    curl --retry 5 --retry-all-errors -fsSL \
        "https://dmej8g5cpdyqd.cloudfront.net/downloads/noip-duc_${NOIP_DUC_VERSION}.tar.gz" \
        -o /tmp/noip-duc.tar.gz; \
    tar -xzf /tmp/noip-duc.tar.gz -C /tmp; \
    src="/tmp/noip-duc_${NOIP_DUC_VERSION}"; \
    mkdir -p /noip; \
    case "$TARGETARCH" in \
        amd64) \
            gzip -dc "$src/binaries/noip-duc_${NOIP_DUC_VERSION}_x86_64-musl.gz" \
                > /noip/noip-duc \
            ;; \
        arm64) \
            cd "$src/binaries"; \
            ar x "noip-duc_${NOIP_DUC_VERSION}_arm64.deb"; \
            for data in data.tar.*; do \
                case "$data" in \
                    *.zst) zstd -dc "$data" | tar -xf - -C /noip ;; \
                    *) tar -xf "$data" -C /noip ;; \
                esac; \
            done; \
            bin=/noip/usr/bin/noip-duc; \
            [ -f "$bin" ] || bin="$(find /noip -type f -name noip-duc | head -n 1)"; \
            cp "$bin" /noip/noip-duc \
            ;; \
        *) echo "Unsupported No-IP DUC architecture: $TARGETARCH" >&2; exit 1 ;; \
    esac; \
    chmod +x /noip/noip-duc; \
    test -x /noip/noip-duc

# Build stage: official cloudflared static binary.
FROM alpine:3.22 AS cloudflared-build
ARG CLOUDFLARED_VERSION
ARG TARGETARCH=amd64

RUN set -eux; \
    apk add --no-cache curl; \
    case "$TARGETARCH" in \
        amd64) cf_arch=amd64 ;; \
        arm64) cf_arch=arm64 ;; \
        *) echo "Unsupported cloudflared architecture: $TARGETARCH" >&2; exit 1 ;; \
    esac; \
    if [ "$CLOUDFLARED_VERSION" = "latest" ]; then \
        url="https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-${cf_arch}"; \
    else \
        url="https://github.com/cloudflare/cloudflared/releases/download/${CLOUDFLARED_VERSION}/cloudflared-linux-${cf_arch}"; \
    fi; \
    curl --retry 5 --retry-all-errors -fsSL "$url" -o /cloudflared; \
    chmod +x /cloudflared; \
    test -x /cloudflared

# Build stage: official Anubis static binary. Releases publish it inside a
# versioned tarball (anubis-<version>-linux-<arch>.tar.gz), not as a bare file.
FROM alpine:3.22 AS anubis-build
ARG ANUBIS_VERSION
ARG TARGETARCH=amd64

RUN set -eux; \
    apk add --no-cache curl tar; \
    case "$TARGETARCH" in \
        amd64) anubis_arch=amd64 ;; \
        arm64) anubis_arch=arm64 ;; \
        *) echo "Unsupported Anubis architecture: $TARGETARCH" >&2; exit 1 ;; \
    esac; \
    if [ "$ANUBIS_VERSION" = "latest" ]; then \
        tag="$(curl --retry 5 --retry-all-errors -fsSL -o /dev/null -w '%{url_effective}' \
            "https://github.com/TecharoHQ/anubis/releases/latest" | sed 's#.*/tag/##; s#/$##')"; \
    else \
        case "$ANUBIS_VERSION" in \
            v*) tag="$ANUBIS_VERSION" ;; \
            *) tag="v${ANUBIS_VERSION}" ;; \
        esac; \
    fi; \
    version="${tag#v}"; \
    curl --retry 5 --retry-all-errors -fsSL \
        "https://github.com/TecharoHQ/anubis/releases/download/${tag}/anubis-${version}-linux-${anubis_arch}.tar.gz" \
        -o /tmp/anubis.tar.gz; \
    mkdir -p /tmp/anubis; \
    tar -C /tmp/anubis -xzf /tmp/anubis.tar.gz; \
    install -D -m 0755 "/tmp/anubis/anubis-${version}-linux-${anubis_arch}/bin/anubis" /anubis; \
    rm -rf /tmp/anubis /tmp/anubis.tar.gz; \
    test -x /anubis

FROM alpine:3.22 AS core
LABEL authors="frontrider"
ARG TARGETARCH=amd64
# Mode selection happens before s6-rc compiles the service database.
ENV S6_RUNTIME_BUNDLEDIR=/run/localhost/s6-bundles \
    S6_STAGE2_HOOK="/command/with-contenv /bin/sh /usr/local/lib/localhost/resolve-mode" \
    S6_BEHAVIOUR_IF_STAGE2_FAILS=2
RUN apk add --no-cache ca-certificates certbot cyrus-sasl curl fail2ban inotify-tools iptables jq libgcc logrotate nginx openssl py3-ldap3 rsyslog tailscale tzdata unzip \
    && if [ "$TARGETARCH" = "arm64" ]; then apk add --no-cache gcompat libc6-compat || exit 1; fi
RUN addgroup -S -g 1000 files && adduser -S -u 1000 -G files -h /data files
COPY --from=base-build /s6root/ /

COPY --from=build /bin/caddy /bin/caddy
COPY --from=auth-build /authroot/ /
COPY --from=awl-build /awlroot/awl /usr/local/bin/awl
COPY --from=noip-duc-build /noip/noip-duc /usr/local/bin/noip-duc
COPY --from=cloudflared-build /cloudflared /usr/local/bin/cloudflared
COPY --from=anubis-build /anubis /usr/local/bin/anubis
COPY rootfs/ /
# Remove leftovers that are not part of the s6 service tree.
RUN rm -f /etc/s6-overlay/s6-rc.d/*/dependencies.d/*-enabled \
    && rm -rf /etc/s6-overlay/s6-rc.d/user-bundles.d \
    && rm -f /etc/s6-overlay/s6-rc.d/noip/up
RUN chmod +x /etc/s6-overlay/s6-rc.d/*/run \
        /usr/local/lib/localhost/deploy-cert.sh \
        /usr/local/lib/localhost/resolve-mode \
    && mkdir -p /config /var/environment/global-env /var/environment/certs /var/www/certbot
EXPOSE 80 90 443 8080 8082 8443
ENTRYPOINT ["/init"]
