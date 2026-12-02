#!/bin/bash

set -eu

install -d -o root -g root -m 0700 /etc/nginx/quic

cd /etc/nginx/quic

if [[ ! -e host.key ]]; then
    tmp=$(mktemp .host.key.XXXXXXXX)
    trap 'rm -f -- "$tmp"' EXIT

    head -c 32 /dev/urandom > "$tmp"

    ln -T -- "$tmp" host.key
fi

test "$(stat -c '%u:%a:%s' host.key)" = '0:600:32'
