#!/usr/bin/env python3
"""Fetches what building libwebrtc for Linux needs, as pinned in sources.json.

Stands in for depot_tools and gclient: every git source is one shallow fetch of
a pinned commit, of which the large Chromium trees only check out the listed
directories, and the compiler is the LLVM release archive checked against its
SHA-256. Fetching again skips what is already at its pinned commit.
"""

import argparse
import hashlib
import json
import platform
import shutil
import subprocess
import sys
import urllib.request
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


def download(url, sha256, destination):
    if destination.exists() and sha256_of(destination) == sha256:
        return
    print(f'download {url}', flush=True)
    destination.parent.mkdir(parents=True, exist_ok=True)
    partial = destination.with_name(destination.name + '.part')
    with urllib.request.urlopen(url) as response, open(partial, 'wb') as out:
        shutil.copyfileobj(response, out, CHUNK)
    found = sha256_of(partial)
    if found != sha256:
        partial.unlink()
        sys.exit(f'{url} has SHA-256 {found}, expected {sha256}')
    partial.rename(destination)


def unpack(archive, members, destination):
    """Extracts `members`, given relative to the archive's only top directory."""
    destination.mkdir(parents=True, exist_ok=True)
    if archive.suffix == '.xz':
        decompress = ['xz', '--decompress', '--stdout']
    else:
        # The releases are compressed with a window larger than zstd accepts by default.
        decompress = ['zstd', '--decompress', '--long=31', '--stdout']
    zstd = subprocess.Popen([*decompress, str(archive)], stdout=subprocess.PIPE)
    tar = subprocess.run(
        ['tar', '--extract', '--file', '-', '--directory', str(destination),
         '--strip-components', '1', '--wildcards', *(f'*/{member}' for member in members)],
        stdin=zstd.stdout)
    zstd.stdout.close()
    if zstd.wait() != 0 or tar.returncode != 0:
        sys.exit(f'could not unpack {archive}')


def fetch_llvm(work, downloads, target_cpus):
    """Unpacks the host's compiler, and the runtime libraries of other targets."""
    llvm = SOURCES['llvm']
    destination = work / 'llvm'
    stamp = destination / '.meteor-llvm'
    host = platform.machine()
    wanted = ' '.join([llvm['version'], host, *sorted(target_cpus), *llvm['tools']])
    if stamp.exists() and stamp.read_text() == wanted:
        return
    shutil.rmtree(destination, ignore_errors=True)
    for cpu in [host, *sorted(set(target_cpus) - {host})]:
        archive_source = llvm['archives'][cpu]
        archive = downloads / archive_source['url'].rsplit('/', 1)[1]
        download(archive_source['url'], archive_source['sha256'], archive)
        if cpu == host:
            unpack(archive, llvm['tools'], destination)
        else:
            unpack(archive, [f"{llvm['runtime']}/{cpu}-unknown-linux-gnu"], destination)
    stamp.write_text(wanted)


def fetch_all(work, downloads, target_cpus):
    fetch_llvm(work, downloads, target_cpus)
    fetch_git(work / 'gn', SOURCES['gn']['url'], SOURCES['gn']['commit'])
    fetch_git(work / 'wrapper', SOURCES['wrapper']['url'], SOURCES['wrapper']['commit'])
    fetch_git(work / 'src', SOURCES['webrtc']['url'], SOURCES['webrtc']['commit'])
    for dep in SOURCES['deps']:
        fetch_git(work / 'src' / dep['path'], dep['url'], dep['commit'], dep.get('sparse'))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('work', type=Path, help='directory the sources go into')
    parser.add_argument('--cpu', action='append', choices=sorted(SOURCES['llvm']['archives']),
                        help='target architecture, repeatable; defaults to the host')
    parser.add_argument('--downloads', type=Path,
                        help='where archives are kept; defaults to <work>/downloads')
    args = parser.parse_args()
    work = args.work.resolve()
    fetch_all(work, (args.downloads or work / 'downloads').resolve(),
              args.cpu or [platform.machine()])


if __name__ == '__main__':
    main()
