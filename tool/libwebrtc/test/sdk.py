#!/usr/bin/env python3
"""Checks which Flatpak SDKs build.py takes, and what it records of them.

    tool/libwebrtc/test/sdk.py

Needs neither Flatpak nor a built libwebrtc: a file made here stands for the
sandbox's /.flatpak-info, and directories for Flatpak's deployments.
"""

import platform
import sys
import tempfile
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent))
sys.dont_write_bytecode = True
import build  # noqa: E402

SDK = build.SOURCES['sdks']['build']
HOST = platform.machine()
OTHER = next(cpu for cpu in sorted(build.GN_CPUS) if cpu != HOST)
# No commit that a checkout could name: the SDK is taken at any.
COMMITS = ['1' * 64, '2' * 64]


def ref_of(cpu, sdk_id=SDK['id'], branch=SDK['branch']):
    return f'runtime/{sdk_id}/{cpu}/{branch}'


def sandbox(directory, ref, commit):
    info = directory / f'flatpak-info-{len(list(directory.iterdir()))}'
    info.write_text(f'[Runtime]\nruntime={ref}\n\n[Instance]\nruntime-commit={commit}\n')
    return info


def deployment(directory, ref, commit, files=True):
    deployed = directory / f'installation-{len(list(directory.iterdir()))}' / ref / commit
    (deployed / 'files' if files else deployed).mkdir(parents=True)
    return deployed


def outcome(check):
    """What `check` returned, or what it ended the build with."""
    try:
        return check(), None
    except SystemExit as ended:
        return None, str(ended.code)


def main():
    failures = []

    def takes(name, check, ref, commit):
        found, refusal = outcome(check)
        if found == {'ref': ref, 'commit': commit}:
            print(f'ok     {name}')
        else:
            print(f'FAILED {name}: expected {ref} at {commit}, got {found}, refused with {refusal}')
            failures.append(name)

    def refuses(name, check, *told):
        found, refusal = outcome(check)
        if refusal is not None and all(part in refusal for part in told):
            print(f'ok     {name}')
        else:
            print(f'FAILED {name}: expected a refusal telling {list(told)}, got {found}, '
                  f'refused with {refusal}')
            failures.append(name)

    with tempfile.TemporaryDirectory() as scratch:
        scratch = Path(scratch)

        for commit in COMMITS:
            takes(f'builds_in_the_sdk_at_commit_{commit[0]}',
                  lambda: build.build_sdk(sandbox(scratch, ref_of(HOST), commit)),
                  ref_of(HOST), commit)
        refuses('does_not_build_outside_a_sandbox',
                lambda: build.build_sdk(scratch / 'no-flatpak-info'), ref_of(HOST))
        for name, ref in {
            'another_branch': ref_of(HOST, branch='0'),
            'another_runtime': ref_of(HOST, sdk_id='org.gnome.Platform'),
            'another_architecture': ref_of(OTHER),
        }.items():
            refuses(f'does_not_build_in_{name}',
                    lambda: build.build_sdk(sandbox(scratch, ref, COMMITS[0])),
                    f'names {ref_of(HOST)},', f'{ref}.')

        for commit in COMMITS:
            takes(f'links_against_the_sdk_at_commit_{commit[0]}',
                  lambda: build.sysroot_sdk(OTHER, deployment(scratch, ref_of(OTHER), commit)),
                  ref_of(OTHER), commit)
        for name, ref in {
            'another_branch': ref_of(OTHER, branch='0'),
            'another_runtime': ref_of(OTHER, sdk_id='org.gnome.Platform'),
            'another_architecture': ref_of(HOST),
        }.items():
            refuses(f'does_not_link_against_{name}',
                    lambda: build.sysroot_sdk(OTHER, deployment(scratch, ref, COMMITS[0])),
                    f'names {ref_of(OTHER)},', f'{ref}.')
        refuses('does_not_link_against_the_files_of_a_deployment',
                lambda: build.sysroot_sdk(
                    OTHER, deployment(scratch, ref_of(OTHER), COMMITS[0]) / 'files'),
                'is not where Flatpak has a runtime', ref_of(OTHER))
        refuses('does_not_link_against_a_deployment_without_files',
                lambda: build.sysroot_sdk(
                    OTHER, deployment(scratch, ref_of(OTHER), COMMITS[0], files=False)),
                'is not where Flatpak has a runtime')
        refuses('does_not_link_against_a_directory_of_no_commit',
                lambda: build.sysroot_sdk(OTHER, deployment(scratch, ref_of(OTHER), 'active')),
                'is not where Flatpak has a runtime')
        refuses('does_not_link_against_the_root', lambda: build.sysroot_sdk(OTHER, Path('/')),
                'is not where Flatpak has a runtime')

    if failures:
        sys.exit(f'{len(failures)} failed: {", ".join(failures)}')
    print('all passed')


if __name__ == '__main__':
    main()
