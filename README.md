# system

Common, optimized, opinionated linux system/server configurations.

## Structure

```text
├── build-nginx.sh
├── deprecated/
│   └── etc/
│       ├── dovecot/
│       │   ├── README.md
│       │   ├── users
│       │   └── conf.d/
│       │       └── 99-mailserver.conf
│       ├── opendkim/
│       │   ├── README.md
│       │   ├── InternalHosts
│       │   ├── KeyTable
│       │   ├── SigningTable
│       │   └── TrustedHosts
│       ├── postfix/
│       │   ├── README.md
│       │   ├── main.cf
│       │   ├── master.cf
│       │   ├── sender_login
│       │   └── virtual_mailbox
│       ├── mailname
│       └── opendkim.conf
└── etc/
    ├── letsencrypt/
    │   └── cli.ini
    ├── nginx/
    │   ├── common.conf
    │   ├── mime.types
    │   ├── nginx.conf # for dedicated
    │   ├── nginx.vps.conf # for small VPS
    │   ├── nwall.rules
    │   ├── provision_key.sh
    │   └── snippets/
    │       └── server-headers.conf
    ├── ssh/
    │   └── sshd_config
    ├── unbound/
    │   ├── unbound.conf
    │   └── unbound.conf.d/
    │       ├── dot.conf
    │       ├── remote-control.conf
    │       └── root-auto-trust-anchor-file.conf
    └── update-motd.d/
        ├── 00-welcome
        ├── 10-sysinfo
        ├── 20-updates
        └── 98-reboot-required
```

## Notes

- Nginx is self-compiled with PQ, HTTP/3, Brotli and `headers-more-nginx-module` support; see [build-nginx.sh](build-nginx.sh).
- Nginx uses [nwall](https://github.com/coalaura/nwall) for high-performance bot blocking.
- MOTD scripts must be executable: `chmod +x`.
- Test SSH configuration before restarting: `sshd -t`.
- The OpenDKIM, Postfix, and Dovecot configurations are deprecated and kept in [deprecated/etc/](deprecated/etc/). Use [coalaura/outboxd](https://github.com/coalaura/outboxd) instead.
