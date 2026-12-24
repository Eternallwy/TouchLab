#!/usr/bin/env python3
"""Offline generation of one TLS leaf for the private IP-based pilot API."""
import argparse
import ipaddress
import os
from pathlib import Path
import subprocess

if __package__:
    from .headscale import cert_pin
else:
    from headscale import cert_pin


def create(directory, ip):
    ip = ipaddress.IPv4Address(ip)
    directory.mkdir(mode=0o700)
    config = '[req]\nprompt=no\ndistinguished_name=dn\nx509_extensions=ext\n' \
             f'[dn]\nCN={ip}\n[ext]\nsubjectAltName=IP:{ip}\n' \
             'basicConstraints=critical,CA:FALSE\nkeyUsage=critical,digitalSignature,keyEncipherment\n' \
             'extendedKeyUsage=serverAuth\n'
    (directory/'openssl.cnf').write_text(config)
    subprocess.run(['/usr/bin/openssl', 'req', '-x509', '-sha256', '-newkey', 'rsa:3072',
                    '-nodes', '-days', '90', '-config', 'openssl.cnf', '-keyout', 'server.key',
                    '-out', 'server.crt'], cwd=directory, check=True, capture_output=True, timeout=20)
    (directory/'server.key').chmod(0o600)
    return cert_pin(directory)


if __name__ == '__main__':
    os.umask(0o077)
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('ip', type=ipaddress.IPv4Address)
    parser.add_argument('directory', type=Path)
    args = parser.parse_args()
    if not args.ip.is_global or args.ip.is_multicast:
        parser.error('public IPv4 required')
    print('SHA256', create(args.directory, args.ip))
