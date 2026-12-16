#!/usr/bin/env python3
"""Fetches what building libwebrtc for Linux needs, as pinned in sources.json.

Stands in for depot_tools and gclient: every git source is one shallow fetch of
a pinned commit, of which the large Chromium trees only check out the listed
directories. Fetching again skips what is already at its pinned commit. The
compiler is not fetched: it comes with the Flatpak SDK (build.py).
"""

import argparse
import hashlib
import json
import subprocess
import sys
from pathlib import Path

TOOL_DIR = Path(__file__).resolve().parent
SOURCES = json.loads((TOOL_DIR / 'sources.json').read_text())
CHUNK = 1 << 20


def git(directory, *args, capture=False):
    result = subprocess.run(
        ['git', '-C', str(directory), *args],
        check=True, text=True, stdout=subprocess.PIPE if capture else None)
    return result.stdout.strip() if capture else None


def head_of(directory):
    if not (directory / '.git').exists():
        return None
    found = subprocess.run(
        ['git', '-C', str(directory), 'rev-parse', '--verify', '--quiet', 'HEAD'],
        text=True, stdout=subprocess.PIPE)
    return found.stdout.strip() or None


def sparse_patterns(directories):
    """Top-level files, the GN files of the whole tree, and `directories` in full.

    GN loads build files far beyond what the library is made of, so those come
    along from everywhere, while sources only come from the listed directories.
    """
    return ['/*', '!/*/', '*.gn', '*.gni', '*.pydeps', *(f'/{name}/' for name in directories)]


def sparse_of(directory):
    enabled = subprocess.run(
        ['git', '-C', str(directory), 'config', '--get', 'core.sparseCheckout'],
        text=True, stdout=subprocess.PIPE).stdout.strip()
    if enabled != 'true':
        return None
    return git(directory, 'sparse-checkout', 'list', capture=True).split('\n')


def fetch_git(directory, url, commit, sparse=None):
    """Leaves `directory` at exactly `commit`, which git verifies by its hash."""
    patterns = None if sparse is None else sparse_patterns(sparse)
    if head_of(directory) == commit and sparse_of(directory) == patterns:
        return
    print(f'fetch {commit[:12]} of {url}', flush=True)
    directory.mkdir(parents=True, exist_ok=True)
    if not (directory / '.git').exists():
        git(directory, 'init', '--quiet')
    git(directory, 'config', 'transfer.fsckObjects', 'true')
    git(directory, 'config', 'remote.origin.url', url)
    fetch = ['fetch', '--quiet', '--depth', '1', '--no-tags']
    if patterns:
        git(directory, 'config', 'remote.origin.promisor', 'true')
        git(directory, 'config', 'remote.origin.partialclonefilter', 'blob:none')
        git(directory, 'sparse-checkout', 'set', '--no-cone', *patterns)
        fetch.append('--filter=blob:none')
    git(directory, *fetch, 'origin', commit)
    git(directory, 'checkout', '--quiet', '--force', '--detach', commit)
    if head_of(directory) != commit:
        sys.exit(f'{directory} is not at {commit} after fetching it')


def sha256_of(path):
    digest = hashlib.sha256()
    with open(path, 'rb') as archive:
        while chunk := archive.read(CHUNK):
            digest.update(chunk)
    return digest.hexdigest()


def fetch_all(work):
    fetch_git(work / 'gn', SOURCES['gn']['url'], SOURCES['gn']['commit'])
    fetch_git(work / 'wrapper', SOURCES['wrapper']['url'], SOURCES['wrapper']['commit'])
    fetch_git(work / 'src', SOURCES['webrtc']['url'], SOURCES['webrtc']['commit'])
    for dep in SOURCES['deps']:
        fetch_git(work / 'src' / dep['path'], dep['url'], dep['commit'], dep.get('sparse'))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('work', type=Path, help='directory the sources go into')
    fetch_all(parser.parse_args().work.resolve())


if __name__ == '__main__':
    main()
