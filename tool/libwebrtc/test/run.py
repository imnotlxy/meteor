#!/usr/bin/env python3
"""Runs portal_test.cc against a built libwebrtc.so.

    tool/libwebrtc/test/run.py [archive] [check ...]

Takes the zip `just libwebrtc` wrote for this machine's architecture unless
another is named. Compiles and runs inside the GNOME SDK the library was built
in, which has the compiler, GLib and dbus-daemon, and counts as a Flatpak
sandbox, where the library asks the portal for cameras. Every check gets a
process and a session bus of its own.

Exits with 77, and says what is missing, where it cannot run.
"""

import os
import platform
import shutil
import subprocess
import sys
import tempfile
import zipfile
from pathlib import Path

HERE = Path(__file__).resolve().parent
REPOSITORY = HERE.parents[2]
SDK = 'org.gnome.Sdk//51'
ZIP_CPUS = {'aarch64': 'arm64', 'x86_64': 'x64'}
SKIPPED = 77
# A check that waits for an answer the library never gives would wait for
# good. No check passes or fails by how long anything takes.
HANG_SECONDS = 120


def skip(reason):
    print(f'SKIPPED: {reason}')
    sys.exit(SKIPPED)


def default_archive():
    cpu = ZIP_CPUS.get(platform.machine())
    if not cpu:
        skip(f'no libwebrtc is built for {platform.machine()}')
    return REPOSITORY / 'linux' / 'libwebrtc' / f'libwebrtc-linux-{cpu}-release.zip'


def enter_sdk(archive, checks):
    if not archive.exists():
        skip(f'{archive} is missing; build it with `just libwebrtc`')
    if f'linux-{ZIP_CPUS.get(platform.machine())}-release' not in archive.name:
        skip(f'{archive.name} does not run on {platform.machine()}')
    if not shutil.which('flatpak'):
        skip('flatpak is not installed')
    if subprocess.run(['flatpak', 'info', SDK], capture_output=True).returncode != 0:
        skip(f'{SDK} is not installed')
    sys.exit(subprocess.run([
        'flatpak', 'run', f'--filesystem={HERE}:ro', f'--filesystem={archive}:ro',
        '--command=python3', SDK, str(Path(__file__).resolve()), '--in-sdk', str(archive), *checks,
    ]).returncode)


def start_bus(directory):
    bus = subprocess.Popen(
        ['dbus-daemon', '--session', '--nofork', '--nosyslog', '--print-address=1',
         f'--address=unix:path={directory}/bus'],
        stdout=subprocess.PIPE, text=True)
    return bus, bus.stdout.readline().strip()


def run_check(binary, library_directory, name):
    with tempfile.TemporaryDirectory() as directory:
        bus, address = start_bus(directory)
        try:
            result = subprocess.run(
                [binary, name],
                env={
                    **os.environ,
                    'LD_LIBRARY_PATH': str(library_directory),
                    'DBUS_SESSION_BUS_ADDRESS': address,
                    'METEOR_TEST_BUS_PID': str(bus.pid),
                    # Screens are shared through the portal on Wayland only.
                    'XDG_SESSION_TYPE': 'wayland',
                    'WAYLAND_DISPLAY': 'wayland-of-no-compositor',
                    'XDG_RUNTIME_DIR': directory,
                },
                stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, timeout=HANG_SECONDS)
            return result.returncode == 0, result.stdout
        except subprocess.TimeoutExpired as hung:
            # Bytes here, whatever the mode the output was asked for in.
            output = (hung.stdout or b'').decode(errors='replace')
            return False, f'{output}never ended: the last line is how far it got\n'
        finally:
            bus.kill()
            bus.wait()


def in_sdk(archive, checks):
    with tempfile.TemporaryDirectory() as directory:
        directory = Path(directory)
        with zipfile.ZipFile(archive) as packed:
            member = next(name for name in packed.namelist() if name.endswith('/lib/libwebrtc.so'))
            packed.extract(member, directory)
        library = directory / member
        binary = directory / 'portal_test'
        flags = subprocess.run(
            ['pkg-config', '--cflags', '--libs', 'gio-2.0', 'gio-unix-2.0'],
            check=True, capture_output=True, text=True).stdout.split()
        subprocess.run(
            ['g++', '-std=c++17', '-Wall', '-Werror', '-o', binary, HERE / 'portal_test.cc',
             library, '-pthread', *flags],
            check=True)
        environment = {**os.environ, 'LD_LIBRARY_PATH': str(library.parent)}
        every = subprocess.run(
            [binary, '--list'], check=True, capture_output=True, text=True,
            env=environment).stdout.split()
        unknown = sorted(set(checks) - set(every))
        if unknown:
            sys.exit(f'no such check: {", ".join(unknown)}')
        failed = []
        for name in checks or every:
            passed, output = run_check(binary, library.parent, name)
            print(f'{"ok    " if passed else "FAILED"} {name}', flush=True)
            if not passed:
                print(output, flush=True)
                failed.append(name)
        if failed:
            sys.exit(f'{len(failed)} failed: {", ".join(failed)}')
        print(f'all {len(checks or every)} passed')


def main():
    arguments = sys.argv[1:]
    if arguments[:1] == ['--in-sdk']:
        in_sdk(Path(arguments[1]), arguments[2:])
        return
    if arguments and arguments[0].endswith('.zip'):
        enter_sdk(Path(arguments[0]).resolve(), arguments[1:])
    enter_sdk(default_archive(), arguments)


if __name__ == '__main__':
    main()
