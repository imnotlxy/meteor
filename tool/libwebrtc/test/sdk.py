#!/usr/bin/env python3
"""Checks which Flatpak SDK and LLVM extension build.py takes, what it records
of them, and which targets it builds for.

    tool/libwebrtc/test/sdk.py

Needs neither Flatpak nor a built libwebrtc: a file made here stands for the
sandbox's /.flatpak-info, and directories for the extensions it has.
"""

import argparse
import contextlib
import io
import json
import platform
import sys
import tempfile
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent))
sys.dont_write_bytecode = True
import build  # noqa: E402

SDK = build.SOURCES['sdks']['build']
LLVM = build.SOURCES['sdks']['llvm']
HOST = platform.machine()
OTHER = next(cpu for cpu in sorted(build.GN_CPUS) if cpu != HOST)
# No commit that a checkout could name: the SDK is taken at any.
COMMITS = ['1' * 64, '2' * 64]


def ref_of(cpu, sdk_id=SDK['id'], branch=SDK['branch']):
    return f'runtime/{sdk_id}/{cpu}/{branch}'


def sandbox(directory, ref, commit, extensions=''):
    info = directory / f'flatpak-info-{len(list(directory.iterdir()))}'
    info.write_text(f'[Runtime]\nruntime={ref}\n\n[Instance]\nruntime-commit={commit}\n'
                    f'runtime-extensions={extensions}\n')
    return info


def extensions(directory, branch=LLVM['branch'], clang=('23',)):
    """A directory like the SDK's /usr/lib/sdk, with the LLVM extension of `branch`."""
    root = directory / f'extensions-{len(list(directory.iterdir()))}'
    extension = build.llvm_directory(root)
    extension.mkdir(parents=True)
    if branch:
        (extension / 'manifest.json').write_text(
            json.dumps({'id': LLVM['id'], 'branch': branch}))
    for version in clang:
        (extension / 'lib' / 'clang' / version).mkdir(parents=True)
    return root


def outcome(check):
    """What `check` returned, or what it ended the build with."""
    told = io.StringIO()
    try:
        with contextlib.redirect_stderr(told):
            return check(), None
    except SystemExit as ended:
        return None, f'{ended.code}{told.getvalue()}'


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

        def mounted(commit):
            return sandbox(scratch, ref_of(HOST), COMMITS[0],
                           f'org.gnome.Sdk.Locale={COMMITS[0]};{LLVM["id"]}={commit}')

        llvm_ref = build.runtime_ref(LLVM, HOST)
        for commit in COMMITS:
            takes(f'compiles_with_the_extension_at_commit_{commit[0]}',
                  lambda: build.llvm_extension(mounted(commit), extensions(scratch)),
                  llvm_ref, commit)
        refuses('does_not_compile_without_the_extension',
                lambda: build.llvm_extension(sandbox(scratch, ref_of(HOST), COMMITS[0]),
                                             extensions(scratch)),
                f'no {llvm_ref}', 'just flatpak-deps')
        refuses('does_not_compile_with_an_extension_that_is_not_there',
                lambda: build.llvm_extension(mounted(COMMITS[0]), extensions(scratch, branch=None)),
                f'no {llvm_ref}')
        refuses('does_not_compile_with_another_branch_of_the_extension',
                lambda: build.llvm_extension(mounted(COMMITS[0]), extensions(scratch, branch='0')),
                f'names {llvm_ref},', f"{LLVM['id']}/{HOST}/0.")

        def version_of(*clang):
            return lambda: build.clang_version(
                build.llvm_directory(extensions(scratch, clang=clang)))

        for version in ('23', '24'):
            found, refusal = outcome(version_of(version))
            name = f'takes_clang_{version}_from_what_the_extension_has'
            if found == version:
                print(f'ok     {name}')
            else:
                print(f'FAILED {name}: got {found}, refused with {refusal}')
                failures.append(name)
        refuses('does_not_choose_among_versions_of_clang', version_of('23', '24'),
                'one version was expected')

        def target(target_os, cpu):
            return lambda: build.require_host(argparse.ArgumentParser(), target_os, cpu)

        for target_os, cpus in {'linux': (HOST, OTHER),
                                'windows': (build.GN_CPUS[HOST], build.GN_CPUS[OTHER])}.items():
            found, refusal = outcome(target(target_os, cpus[0]))
            name = f'builds_for_{target_os}_on_this_architecture'
            if refusal is None:
                print(f'ok     {name}')
            else:
                print(f'FAILED {name}: refused with {refusal}')
                failures.append(name)
            refuses(f'does_not_build_for_{target_os}_on_another_architecture',
                    target(target_os, cpus[1]),
                    f'compiles for {cpus[0]} only', f'build for {cpus[1]} on a machine')

    if failures:
        sys.exit(f'{len(failures)} failed: {", ".join(failures)}')
    print('all passed')


if __name__ == '__main__':
    main()
