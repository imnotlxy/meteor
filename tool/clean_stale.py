#!/usr/bin/env python3
"""Deletes the build output of this checkout that no build has used lately.

Cargo keeps every variant of every crate it ever built, and Flutter every
build configuration, so a checkout that builds many branches grows without
bound. What counts as used is what a build read or wrote in the last
--keep-days days:

- a cargo unit (one crate built one way) by its fingerprint, which cargo reads
  on every build that has the unit in its graph. The kernel records that read
  for every caller, so no build needs a wrapper; this stops on a file system
  that does not record reads (`noatime`). With `relatime` the record lags by
  up to a day, hence at least 2 days;
- rustc's incremental directories and Flutter's `.dart_tool/flutter_build`
  configurations by what was read or written in them;
- end-to-end run output and Flutter driver logs by their age.

Only this checkout is touched: a directory reached through a symbolic link,
or one that leads out of the checkout, makes this stop. A build running here
makes it leave that build's output alone: cargo's locks are held while its
directories are cleaned, end-to-end runs hold the lock on the checkout, and
as Flutter holds no lock, Flutter configurations are only deleted when no
process but this one's ancestors is in the checkout, both before and after
they are moved aside.
"""

import argparse
import fcntl
import os
import re
import shutil
import sys
import time
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
UNIT = re.compile(r'^(?P<name>.+)-(?P<hash>[0-9a-f]{16})$')
ARTIFACT_HASH = re.compile(r'-([0-9a-f]{16})(?:\.[^/]*)?$')
TRASH = '.clean-stale-trash'


def directory(path: Path) -> Path | None:
    """path if it is a directory of this checkout reached without links."""
    if not os.path.lexists(path):
        return None
    if os.path.realpath(path) != str(path) or not path.is_dir():
        sys.exit(f'{path} is a link or leads out of {REPO}; not cleaning')
    return path


def entries(parent: Path) -> list[Path]:
    """What is in parent, without following any link in it."""
    with os.scandir(parent) as found:
        return [parent / entry.name for entry in found]


def subdirectories(parent: Path) -> list[Path]:
    return [directory(path) for path in entries(parent) if path.is_dir()]


def last_used(path: Path) -> float:
    """The latest access or modification time of path and the files in it.

    Of directories only the modification counts, as listing them, which this
    does too, records an access."""
    stat = path.lstat()
    if path.is_symlink() or not path.is_dir():
        return max(stat.st_atime, stat.st_mtime)
    newest = stat.st_mtime
    for root, _, files in os.walk(path):
        for name in files:
            try:
                stat = os.lstat(os.path.join(root, name))
            except FileNotFoundError:
                continue
            newest = max(newest, stat.st_atime, stat.st_mtime)
    return newest


def size(path: Path) -> int:
    if path.is_symlink() or not path.is_dir():
        return path.lstat().st_size
    total = 0
    for root, _, files in os.walk(path):
        for name in files:
            try:
                total += os.lstat(os.path.join(root, name)).st_size
            except FileNotFoundError:
                pass
    return total


def remove(path: Path) -> None:
    if path.is_dir() and not path.is_symlink():
        shutil.rmtree(path)
    else:
        path.unlink()


def require_read_times(parent: Path) -> None:
    """Stops unless reading a file in parent records the read in its atime."""
    probe = parent / '.clean-stale-atime-probe'
    long_ago = time.time() - 3 * 86400
    try:
        probe.write_bytes(b'probe')
        os.utime(probe, (long_ago, long_ago))
        probe.read_bytes()
        recorded = probe.stat().st_atime > long_ago
    finally:
        probe.unlink(missing_ok=True)
    if not recorded:
        sys.exit(f'{parent} does not record reads (mounted noatime?), so '
                 'what builds use cannot be told apart; not cleaning')


def ancestors() -> set[int]:
    pids = set()
    pid = os.getpid()
    while pid > 0 and pid not in pids:
        pids.add(pid)
        try:
            status = Path(f'/proc/{pid}/status').read_text()
        except FileNotFoundError:
            break
        pid = int(re.search(r'^PPid:\s+(\d+)', status, re.M)[1])
    return pids


def processes_in_checkout() -> list[str]:
    """Processes other than this one's ancestors with their working directory
    or an open file in the checkout.

    Flutter, Dart and the native tool chain run as the user's own processes
    and can be inspected; those that cannot, other users' or the ones that
    made themselves undumpable, such as systemd or agents, are not builds.
    """
    found = []
    mine = ancestors()
    inside = str(REPO) + os.sep
    for proc in Path('/proc').iterdir():
        if not proc.name.isdigit() or int(proc.name) in mine:
            continue
        try:
            if proc.stat().st_uid != os.getuid():
                continue
            paths = [os.readlink(proc / 'cwd')]
            for descriptor in (proc / 'fd').iterdir():
                try:
                    paths.append(os.readlink(descriptor))
                except FileNotFoundError:
                    pass
            command = (proc / 'cmdline').read_bytes().replace(b'\0', b' ')
        except (FileNotFoundError, ProcessLookupError, PermissionError):
            continue
        if any(path == str(REPO) or path.startswith(inside) for path in paths):
            found.append(f'{proc.name} {command.decode(errors="replace")}')
    return found


class Cleaner:
    def __init__(self, cutoff: float, dry_run: bool) -> None:
        self.cutoff = cutoff
        self.dry_run = dry_run
        self.freed = 0

    def delete(self, paths: list[Path], what: str) -> None:
        if not paths:
            return
        freed = sum(size(path) for path in paths)
        print(f'{what}: {len(paths)} entries, {freed / 2**30:.1f} GiB')
        if not self.dry_run:
            for path in paths:
                remove(path)
        self.freed += freed

    def stale(self, paths) -> list[Path]:
        return [path for path in paths if last_used(path) < self.cutoff]

    def cargo_build_directory(self, build: Path) -> None:
        """One profile's directory, such as target/debug."""
        require_read_times(build)
        fingerprints = directory(build / '.fingerprint')
        units = [(unit, match['hash']) for unit in entries(fingerprints)
                 if (match := UNIT.match(unit.name))]
        stale_units = {unit_hash for unit, unit_hash in units
                       if last_used(unit) < self.cutoff}
        doomed = [unit for unit, unit_hash in units
                  if unit_hash in stale_units]
        for name in ('deps', 'build', 'examples'):
            if artifacts := directory(build / name):
                doomed += [entry for entry in entries(artifacts)
                           if (match := ARTIFACT_HASH.search(entry.name))
                           and match[1] in stale_units]
        self.delete(doomed, f'{build.relative_to(REPO)}: unused units')
        if incremental := directory(build / 'incremental'):
            self.delete(self.stale(entries(incremental)),
                        f'{incremental.relative_to(REPO)}: unused crates')

    def cargo(self) -> None:
        target = directory(REPO / 'target')
        if not target:
            return
        # target/<profile> and target/<triple>/<profile>.
        candidates = subdirectories(target)
        candidates += [nested for candidate in candidates
                       for nested in subdirectories(candidate)]
        builds = sorted(candidate for candidate in candidates
                        if os.path.lexists(candidate / '.fingerprint'))
        locks = []
        try:
            for build in builds:
                for lock in entries(build):
                    if not re.fullmatch(r'\.cargo.*lock', lock.name):
                        continue
                    handle = open(lock, 'a')
                    locks.append(handle)
                    try:
                        fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
                    except BlockingIOError:
                        sys.exit(f'cargo is building in {build}; '
                                 'try again when it is done')
            for build in builds:
                self.cargo_build_directory(build)
        finally:
            for handle in locks:
                handle.close()

    def flutter_configurations(self) -> None:
        configurations = directory(REPO / '.dart_tool' / 'flutter_build')
        if not configurations:
            return
        require_read_times(configurations)
        stale = self.stale(path for path in subdirectories(configurations)
                           if path.name != TRASH)
        if not stale:
            return
        if users := processes_in_checkout():
            print('.dart_tool/flutter_build: kept, as these may be '
                  'building:\n  ' + '\n  '.join(users))
            return
        if self.dry_run:
            self.delete(stale, '.dart_tool/flutter_build: unused configurations')
            return
        # Moved aside first, so that a Flutter build that started meanwhile
        # either finds a configuration whole or builds it anew.
        trash = configurations / TRASH
        trash.mkdir(exist_ok=True)
        for path in stale:
            path.rename(trash / path.name)
        if users := processes_in_checkout():
            for path in stale:
                if not os.path.lexists(path):
                    (trash / path.name).rename(path)
            print('.dart_tool/flutter_build: kept, as these started '
                  'building:\n  ' + '\n  '.join(users))
        self.delete(entries(trash),
                    '.dart_tool/flutter_build: unused configurations')
        trash.rmdir()

    def flutter(self) -> None:
        self.flutter_configurations()
        build = directory(REPO / 'build')
        if not build:
            return
        if e2e := directory(build / 'e2e'):
            self.delete(self.stale(subdirectories(e2e)), 'build/e2e: old runs')
        self.delete(self.stale(
            path for path in entries(build)
            if re.fullmatch(r'flutter_driver_commands_\d+\.log', path.name)),
            'build: old Flutter driver logs')


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__.split('\n')[0])
    parser.add_argument('--keep-days', type=float, default=2,
                        help='keep what was used this many days back '
                        '(at least 2, default 2)')
    parser.add_argument('--dry-run', action='store_true',
                        help='only tell what would be deleted')
    arguments = parser.parse_args()
    if arguments.keep_days < 2:
        parser.error('--keep-days must be at least 2, as access times '
                     'only change once a day')

    # tool/e2e/run.sh holds this lock for a whole run.
    checkout = os.open(REPO, os.O_RDONLY)
    try:
        fcntl.flock(checkout, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        sys.exit(f'an end-to-end run is using {REPO}')

    cleaner = Cleaner(time.time() - arguments.keep_days * 86400,
                      arguments.dry_run)
    cleaner.cargo()
    cleaner.flutter()
    verb = 'would free' if arguments.dry_run else 'freed'
    print(f'{verb} {cleaner.freed / 2**30:.1f} GiB')


if __name__ == '__main__':
    main()
