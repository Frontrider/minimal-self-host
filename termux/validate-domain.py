#!/usr/bin/env python3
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
