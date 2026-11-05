#!/usr/bin/env python3
"""Generates flatpak/generated-sources from the lock files and the Flutter SDK.

The generators come from flatpak-flutter, pinned below, and run in a virtual
environment under .dart_tool. `--check` regenerates into a temporary directory
and fails if the result differs from what is committed.
"""

import argparse
import asyncio
import filecmp
import json
import os
import shutil
import subprocess
import sys
import tempfile
import venv
from pathlib import Path

FLATPAK_FLUTTER_URL = 'https://github.com/TheAppgineer/flatpak-flutter.git'
FLATPAK_FLUTTER_TAG = '0.15.0'
FLATPAK_FLUTTER_COMMIT = 'e59a96fcb0fcf48fcd46e8134cae64c26fdc3290'

REPO = Path(__file__).resolve().parent.parent
GENERATED = REPO / 'flatpak' / 'generated-sources'
TOOL_DIR = REPO / '.dart_tool' / f'flatpak-flutter-{FLATPAK_FLUTTER_TAG}'
CHECKOUT = TOOL_DIR / 'src'
VENV_PYTHON = TOOL_DIR / 'venv' / 'bin' / 'python'


def bootstrap():
    """Re-executes this script in the virtual environment, creating it first."""
    if not (CHECKOUT / '.git').is_dir():
        shutil.rmtree(TOOL_DIR, ignore_errors=True)
        subprocess.run(
            ['git', 'clone', '--quiet', '--depth', '1', '--branch', FLATPAK_FLUTTER_TAG,
             '-c', 'advice.detachedHead=false', FLATPAK_FLUTTER_URL, str(CHECKOUT)],
            check=True,
        )
    head = subprocess.run(
        ['git', '-C', str(CHECKOUT), 'rev-parse', 'HEAD'],
        check=True, capture_output=True, text=True,
    ).stdout.strip()
    if head != FLATPAK_FLUTTER_COMMIT:
        sys.exit(f'flatpak-flutter {FLATPAK_FLUTTER_TAG} is at {head}, expected {FLATPAK_FLUTTER_COMMIT}')
    if not VENV_PYTHON.exists():
        venv.create(TOOL_DIR / 'venv', with_pip=True)
        subprocess.run(
            [str(VENV_PYTHON), '-m', 'pip', 'install', '--quiet', '-r', str(CHECKOUT / 'requirements.txt')],
            check=True,
        )
    if Path(sys.prefix).resolve() != (TOOL_DIR / 'venv').resolve():
        os.execv(str(VENV_PYTHON), [str(VENV_PYTHON), __file__, *sys.argv[1:]])
    sys.path.insert(0, str(CHECKOUT))


def flutter_sdk():
    """Returns the path, version and commit of the Flutter SDK on PATH."""
    flutter = shutil.which('flutter')
    if flutter is None:
        sys.exit('flutter not found on PATH')
    sdk = Path(flutter).resolve().parent.parent
    version = json.loads((sdk / 'bin' / 'cache' / 'flutter.version.json').read_text())
    return sdk, version['frameworkVersion'], version['frameworkRevision']


def write_json(path, value):
    with open(path, 'w') as out:
        json.dump(value, out, indent=4, sort_keys=False)
        out.write('\n')


def committed_sdk_commit():
    try:
        module = json.loads((GENERATED / 'flutter-sdk.json').read_text())
    except FileNotFoundError:
        return None
    return next(source['commit'] for source in module['sources'] if source['type'] == 'git')


def generate_flutter_sdk(out_dir, sdk, tag, commit):
    # An SDK commit pins its engine, so the committed module stays valid. Hashing
    # the artifacts again would download about 1 GB for every check.
    if committed_sdk_commit() == commit:
        shutil.copy(GENERATED / 'flutter-sdk.json', out_dir / 'flutter-sdk.json')
        return

    from flutter_sdk_generator.flutter_sdk_generator import generate_sdk

    module = generate_sdk(str(sdk), tag, '../patches')
    # flatpak-builder's shallow clone has no tags, so Flutter would report its
    # version as 0.0.0-unknown and fail SDK constraints.
    module['build-commands'].insert(0, f'git -C flutter tag -f {tag}')
    write_json(out_dir / 'flutter-sdk.json', module)


def generate_pub(out_dir, sdk):
    from pubspec_generator.pubspec_generator import generate_sources

    # Flutter's own lock file is the workspace's at the SDK root, not one next
    # to flutter_tools, which is what the upstream command line assumes.
    sources, _ = generate_sources([str(REPO / 'pubspec.lock'), str(sdk / 'pubspec.lock')])
    write_json(out_dir / 'pub.json', sources)


def generate_cargo(out_dir):
    from cargo_generator.cargo_generator import generate_sources

    sources, _ = asyncio.run(generate_sources([str(REPO / 'Cargo.lock')], 'config.toml'))
    write_json(out_dir / 'cargo.json', sources)


def generate(out_dir):
    sdk, tag, commit = flutter_sdk()
    generate_flutter_sdk(out_dir, sdk, tag, commit)
    generate_pub(out_dir, sdk)
    generate_cargo(out_dir)


def check(out_dir):
    names = sorted(path.name for path in out_dir.iterdir())
    _, stale, missing = filecmp.cmpfiles(out_dir, GENERATED, names, shallow=False)
    if stale or missing:
        sys.exit(f'Stale Flatpak sources: {", ".join(stale + missing)}. Run `just flatpak-sources`.')
    print('Flatpak sources are up to date')


def update(out_dir):
    GENERATED.mkdir(exist_ok=True)
    for path in out_dir.iterdir():
        shutil.copy(path, GENERATED / path.name)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--check', action='store_true', help='fail if the committed sources are stale')
    args = parser.parse_args()

    bootstrap()
    # Generating aside leaves the committed sources intact if a generator fails.
    with tempfile.TemporaryDirectory(dir=TOOL_DIR) as temp:
        out_dir = Path(temp)
        generate(out_dir)
        if args.check:
            check(out_dir)
        else:
            update(out_dir)


if __name__ == '__main__':
    main()
