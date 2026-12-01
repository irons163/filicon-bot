#!/usr/bin/env python3
"""Validate a credential-free HTTPS release URL received on standard input."""
import ipaddress
import re
import sys
from urllib.parse import urlsplit


def valid_url(value):
    if (not value.startswith("https://") or re.search(r"%(?![0-9A-Fa-f]{2})", value)
            or any(c.isspace() or ord(c) < 32 or ord(c) == 127 or c in "\\@?#" for c in value)):
        return False
    try:
        parts = urlsplit(value)
        host = parts.hostname
        port = parts.port
        if (parts.scheme != "https" or not parts.netloc or not host or parts.username is not None
                or parts.password is not None or parts.query or parts.fragment
                or parts.netloc.endswith(":")):
            return False
        if port is not None and not 1 <= port <= 65535:
            return False
        if parts.netloc.startswith("["):
            suffix = parts.netloc[parts.netloc.find("]") + 1:]
            if suffix and not suffix.startswith(":"):
                return False
            ipaddress.IPv6Address(host)
        else:
            ascii_host = host.encode("idna").decode("ascii").rstrip(".")
            if not ascii_host or len(ascii_host) > 253:
                return False
            for label in ascii_host.split("."):
                if not re.fullmatch(r"[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?", label):
                    return False
    except (ValueError, UnicodeError):
        return False
    return True


def main():
    data = sys.stdin.buffer.read(8193)
    if len(data) > 8192:
        return 1
    try:
        return 0 if valid_url(data.decode("utf-8")) else 1
    except UnicodeError:
        return 1


if __name__ == "__main__":
    sys.exit(main())
