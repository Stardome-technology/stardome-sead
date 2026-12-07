#!/usr/bin/env python3
"""Rewrite the SEAD image pins in the compose files to a released version.

Resolves each image's multi-arch index digest from ghcr.io and rewrites
`<repo>/<name>:<old>@sha256:<old>` to `<repo>/<name>:<new>@sha256:<new>`.

Usage:
    pin_images.py --version 1.4.0 [--dry-run]

Requires a ghcr token with pull access. Reads it from the GHCR_TOKEN env var,
falling back to the CI token file used on this workstation.
"""
import argparse
import json
import os
import re
import subprocess
import sys

REPO_ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
COMPOSE_FILES = ['compose.production.yaml', 'compose.relay.yaml']

# Images published by stardome-sead-private's CI (SERVICES + EXTRA_IMAGES).
# The gateway is a separate repo on a Debian base and is NOT rebuilt by the
# Alpine bump, so it is deliberately absent here.
SEAD_IMAGES = [
    'sead-core',
    'edge-service',
    'pin-service',
    'source-data-service',
    'gossip-node',
]

IMAGE_BASE = 'ghcr.io/stardome-technology/stardome-sead'


def token():
    t = os.environ.get('GHCR_TOKEN')
    if t:
        return t
    path = '/tmp/ghcr_tok.txt'
    if os.path.exists(path):
        return open(path).read().strip()
    sys.exit('no GHCR_TOKEN in env and no /tmp/ghcr_tok.txt')


def registry_token(tok, repo):
    url = (f'https://ghcr.io/token?service=ghcr.io'
           f'&scope=repository:{repo}:pull')
    out = subprocess.run(
        ['curl', '-s', '-m', '30', '-u', f'nicola-bd:{tok}', url],
        capture_output=True, text=True).stdout
    return json.loads(out)['token']


def index_digest(tok, repo, tag):
    """Return the multi-arch index digest for repo:tag, or None."""
    rt = registry_token(tok, repo)
    out = subprocess.run(
        ['curl', '-s', '-m', '30', '-o', '/dev/null', '-w', '%{http_code}',
         '-I',
         '-H', f'Authorization: Bearer {rt}',
         '-H', 'Accept: application/vnd.oci.image.index.v1+json',
         '-H', 'Accept: application/vnd.docker.distribution.manifest.list.v2+json',
         f'https://ghcr.io/v2/{repo}/manifests/{tag}'],
        capture_output=True, text=True).stdout.strip()
    if out != '200':
        return None
    out = subprocess.run(
        ['curl', '-s', '-m', '30', '-I',
         '-H', f'Authorization: Bearer {rt}',
         '-H', 'Accept: application/vnd.oci.image.index.v1+json',
         '-H', 'Accept: application/vnd.docker.distribution.manifest.list.v2+json',
         f'https://ghcr.io/v2/{repo}/manifests/{tag}'],
        capture_output=True, text=True).stdout
    m = re.search(r'docker-content-digest:\s*(sha256:[0-9a-f]+)', out, re.I)
    return m.group(1) if m else None


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--version', required=True,
                    help='release version without the leading v, e.g. 1.4.0')
    ap.add_argument('--dry-run', action='store_true')
    args = ap.parse_args()

    tok = token()
    digests = {}
    missing = []
    for name in SEAD_IMAGES:
        repo = f'stardome-technology/stardome-sead/{name}'
        d = index_digest(tok, repo, args.version)
        if d:
            digests[name] = d
            print(f'  {name:<22} {args.version}@{d}')
        else:
            missing.append(name)
            print(f'  {name:<22} MISSING (no :{args.version} on ghcr.io)')

    if missing:
        sys.exit(f'\nrefusing to rewrite: missing {", ".join(missing)}')

    changed = 0
    for fname in COMPOSE_FILES:
        path = os.path.join(REPO_ROOT, fname)
        if not os.path.exists(path):
            continue
        src = open(path).read()
        out = src
        for name, digest in digests.items():
            pat = re.compile(
                rf'({re.escape(IMAGE_BASE)}/{re.escape(name)}):[^\s@]+@sha256:[0-9a-f]+')
            out = pat.sub(rf'\g<1>:{args.version}@{digest}', out)
        if out != src:
            n = sum(1 for a, b in zip(src.splitlines(), out.splitlines()) if a != b)
            changed += n
            print(f'  {fname}: {n} line(s)')
            if not args.dry_run:
                open(path, 'w').write(out)
        else:
            print(f'  {fname}: unchanged')

    if args.dry_run:
        print('\n(dry run — nothing written)')
    else:
        print(f'\n{changed} line(s) rewritten')


if __name__ == '__main__':
    main()
