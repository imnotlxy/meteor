#!/usr/bin/env python3
"""Downloads what builds would download, into the caches they look in first.

Everything comes from the pins the repository already has: the pub lock files,
the Flatpak sources, the archives of the libwebrtc build, the GStreamer
installer and the homeserver of the end-to-end tests. Each download is checked
against its SHA-256 before it is put in place, so it may come from any mirror:
the rules of a mirrors.toml say which URL stands in for which. A download that
fails the check is deleted, and nothing is taken from elsewhere in its place.
See docs/mirrors.md.
"""

import argparse
import hashlib
import json
import os
import platform
import re
import shutil
import sys
import tarfile
import tempfile
import threading
import tomllib
import urllib.error
import urllib.parse
import urllib.request
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass
from pathlib import Path, PurePosixPath

REPO = Path(__file__).resolve().parent.parent
CHUNK = 1 << 20
PARTIAL = '.prefetch-'
PUB_DEV = 'https://pub.dev'
PLACEHOLDER = re.compile(r'\{(\w+)\}')
FLATPAK_ARCHES = {'aarch64': 'aarch64', 'arm64': 'aarch64', 'x86_64': 'x86_64', 'amd64': 'x86_64'}
GSTREAMER_ARCHITECTURES = {'aarch64': 'arm64', 'x86_64': 'x64'}


class Problem(Exception):
    """What keeps a pin from being read or fetched, in words for the user."""


@dataclass(frozen=True)
class Pin:
    """A download the repository pins, and where the tool that needs it looks."""

    url: str
    sha256: str
    path: Path
    # The directory of the cache `path` is in: nothing outside it is touched.
    root: Path
    # Set for an archive that is unpacked into `path`: the file that tells
    # which archive the directory came from.
    marker: Path | None = None
    # Where the download is kept until it is checked, on the file system of
    # `path`; its parent unless the tool reads every entry of that.
    staging: Path | None = None
    # A directory an earlier pin provides, without which this one is of no use.
    needs: Path | None = None
    executable: bool = False


@dataclass(frozen=True)
class Host:
    """The machine the caches are filled for."""

    system: str
    arch: str
    home: Path
    env: dict

    @classmethod
    def current(cls):
        machine = platform.machine().lower()
        return cls(platform.system(), FLATPAK_ARCHES.get(machine, machine), Path.home(), dict(os.environ))

    def directory(self, variable, *default):
        value = self.env.get(variable)
        return Path(value) if value else self.home.joinpath(*default)

    @property
    def pub_cache(self):
        """Where pub looks, by its own rules."""
        if self.system != 'Windows' or self.env.get('PUB_CACHE'):
            return self.directory('PUB_CACHE', '.pub-cache')
        if not self.env.get('LOCALAPPDATA'):
            raise Problem('neither PUB_CACHE nor LOCALAPPDATA is set, so pub has no cache')
        return Path(self.env['LOCALAPPDATA'], 'Pub', 'Cache')

    @property
    def cache(self):
        return self.directory('XDG_CACHE_HOME', '.cache')

    @property
    def mirrors(self):
        if self.system == 'Windows':
            return self.directory('APPDATA', 'AppData', 'Roaming') / 'meteor-build' / 'mirrors.toml'
        return self.directory('XDG_CONFIG_HOME', '.config') / 'meteor-build' / 'mirrors.toml'


class Mirrors:
    """The rules that say which URL to download in place of a pinned one."""

    def __init__(self, rules=()):
        self.rules = [self._compile(upstream, mirror) for upstream, mirror in rules]

    @classmethod
    def load(cls, path):
        try:
            with open(path, 'rb') as file:
                rules = tomllib.load(file).get('rewrite', {})
        except tomllib.TOMLDecodeError as error:
            raise Problem(f'{path}: {error}') from None
        if not isinstance(rules, dict) or not all(isinstance(mirror, str) for mirror in rules.values()):
            raise Problem(f'{path}: [rewrite] takes lines of "upstream URL" = "mirror URL"')
        return cls(rules.items())

    @staticmethod
    def _compile(upstream, mirror):
        parts = PLACEHOLDER.split(upstream)
        names = parts[1::2]
        unknown = sorted(set(PLACEHOLDER.findall(mirror)) - set(names))
        if unknown:
            raise Problem(f'"{mirror}" uses {{{unknown[0]}}}, which "{upstream}" does not have')
        pattern = re.escape(parts[0])
        for index, (name, literal) in enumerate(zip(names, parts[2::2])):
            if name in names[:index]:
                pattern += f'(?P={name})'
            else:
                # The shortest text that lets the rest match, but all of the
                # path segment when nothing follows.
                pattern += f'(?P<{name}>[^/]+{"?" if literal else ""})'
            pattern += re.escape(literal)
        return re.compile(pattern), mirror

    def __call__(self, url):
        """The URL of the first rule `url` starts with, or `url` itself."""
        for pattern, mirror in self.rules:
            if found := pattern.match(url):
                return PLACEHOLDER.sub(lambda name: found[name[1]], mirror) + url[found.end():]
        return url


def segment(text, where):
    """`text`, which a pin has for the name of a file, if it is one on every system."""
    if not isinstance(text, str) or text in ('', '.', '..') or re.search(r'[/\\:\0]', text):
        raise Problem(f'{where}: {text!r} is not the name of a file')
    return text


def file_name(url):
    return segment(urllib.parse.unquote(urllib.parse.urlsplit(url).path.rsplit('/', 1)[-1]), url)


def read(path):
    try:
        return path.read_text()
    except FileNotFoundError:
        raise Problem(f'{path} is missing') from None


def substitute(text, variables):
    """`text` of a shell script or of Dart, with its `$variables` filled in."""
    return re.sub(r'\$(\w+)', lambda name: variables[name[1]], text)


def only(pattern, text, where):
    found = re.search(pattern, text, re.MULTILINE)
    if found is None:
        raise Problem(f'{where} no longer has what `just prefetch` reads from it: {pattern}')
    return found


# === The pins, by where the repository keeps them ===

def locked_packages(lock):
    """The packages a pubspec.lock takes from pub.dev."""
    packages = []
    for line in read(lock).splitlines():
        if re.fullmatch(r'  \S+:', line):
            packages.append({})
        elif packages and (field := re.fullmatch(r' {4,}(name|sha256|url|source|version): "?([^"]*)"?', line)):
            packages[-1][field[1]] = field[2]
    hosted = [package for package in packages if package.get('source') == 'hosted']
    for package in hosted:
        if missing := {'name', 'sha256', 'url', 'version'} - package.keys():
            raise Problem(f'{lock}: a hosted package has no {sorted(missing)[0]}')
        if package['url'] != PUB_DEV:
            # What PUB_HOSTED_URL leaves behind; such a lock file would not
            # resolve for anyone without that mirror.
            raise Problem(f"{lock} takes {package['name']} from {package['url']}, not from {PUB_DEV}")
    return hosted


def pub_pins(host, lock):
    for package in locked_packages(lock):
        name = segment(f"{package['name']}-{package['version']}", lock)
        yield Pin(
            url=f'{PUB_DEV}/api/archives/{name}.tar.gz',
            sha256=package['sha256'],
            path=host.pub_cache / 'hosted' / 'pub.dev' / name,
            root=host.pub_cache,
            marker=host.pub_cache / 'hosted-hashes' / 'pub.dev' / f'{name}.sha256',
            # pub takes every directory next to the packages for a package.
            staging=host.pub_cache / '_temp',
        )


def app_packages(host):
    """What `flutter pub get` takes from pub.dev, with and without `just fcm`."""
    yield from pub_pins(host, REPO / 'pubspec.lock')
    yield from pub_pins(host, REPO / 'packages' / 'meteor_fcm' / 'app.pubspec.lock')


def flutter_tool_packages(host):
    """What the Flutter SDK on PATH builds its tool from when it first runs."""
    flutter = shutil.which('flutter', path=host.env.get('PATH'))
    if flutter is None:
        raise Problem('flutter is not on PATH')
    yield from pub_pins(host, Path(flutter).resolve().parent.parent / 'pubspec.lock')


def generated_sources(name):
    sources = json.loads(read(REPO / 'flatpak' / 'generated-sources' / name))
    return sources['sources'] if isinstance(sources, dict) else sources


def downloads_of(sources, host):
    for source in sources:
        if source['type'] in ('archive', 'file') and 'url' in source \
                and host.arch in source.get('only-arches', [host.arch]):
            yield source


def flatpak_sources(host):
    """The archives of the Flatpak manifest, where flatpak-builder keeps downloads."""
    manifest = read(REPO / 'flatpak' / 'cc.lxy.meteor.yml')
    downloads = REPO / '.flatpak-builder' / 'downloads'
    for name in re.findall(r'^\s*- generated-sources/(\S+\.json)$', manifest, re.MULTILINE):
        for source in downloads_of(generated_sources(name), host):
            yield Pin(
                url=source['url'],
                sha256=source['sha256'],
                path=downloads / segment(source['sha256'], name) / file_name(source['url']),
                root=downloads,
            )


def prebuilt_libwebrtc(host):
    """The library flutter_webrtc's CMake downloads unless its package has it."""
    name = {'Linux': 'libwebrtc.json', 'Windows': 'libwebrtc-windows.json'}.get(host.system)
    if name is None:
        return
    for source in downloads_of(generated_sources(name), host):
        # Where the Flatpak build has it, whose pub cache is `.pub-cache`.
        dest = PurePosixPath(source['dest'])
        if not dest.is_relative_to('.pub-cache/hosted/pub.dev'):
            raise Problem(f"{name}: {source['dest']} is not in a package of the pub cache")
        downloads = host.pub_cache.joinpath(*dest.parts[1:])
        yield Pin(
            url=source['url'],
            sha256=source['sha256'],
            path=downloads / file_name(source['url']),
            root=host.pub_cache / 'hosted' / 'pub.dev',
            needs=downloads.parent,
        )


def gstreamer_installer(host):
    """The installer the hook of meteor_gstreamer runs on Windows."""
    if host.system != 'Windows':
        return
    where = REPO / 'packages' / 'meteor_gstreamer' / 'hook' / 'src' / 'windows_gstreamer.dart'
    hook = read(where)
    architecture = GSTREAMER_ARCHITECTURES.get(host.arch)
    release = re.search(
        rf"Architecture\.{architecture} => \(\s*'(\w+)',\s*'([0-9a-f]{{64}})',\s*\)", hook)
    if release is None:
        raise Problem(f'{where} pins no GStreamer for {host.arch}')
    variables = {'name': release[1], '_version': only(r"_version = '([^']+)'", hook, where)[1]}
    variables['installer'] = substitute(only(r"installer = '([^']+)'", hook, where)[1], variables)
    download = only(r"Uri\.https\(\s*'([^']+)',\s*'([^']+)',\s*\)", hook, where)
    cache = host.directory('USERPROFILE').joinpath(
        *only(r"resolve\('(AppData/[^']+)'\)", hook, where)[1].split('/'))
    yield Pin(
        url=f'https://{download[1]}{substitute(download[2], variables)}',
        sha256=release[2],
        path=cache / segment(variables['installer'], where),
        root=cache,
    )


def libwebrtc_sources():
    return json.loads(read(REPO / 'tool' / 'libwebrtc' / 'sources.json'))


def libwebrtc_download(host, archive):
    downloads = host.cache / 'meteor-libwebrtc' / 'downloads'
    return Pin(
        url=archive['url'],
        sha256=archive['sha256'],
        path=downloads / file_name(archive['url']),
        root=downloads,
    )


def llvm(host):
    """The compiler `just libwebrtc-windows` builds with."""
    archives = libwebrtc_sources()['llvm']['archives']
    if host.arch not in archives:
        raise Problem(f'tool/libwebrtc/sources.json pins no LLVM for {host.arch}')
    yield libwebrtc_download(host, archives[host.arch])


def llvm_of_every_target(host):
    """What `just libwebrtc` builds with: the compiler is in the LLVM of this
    machine, and the runtime libraries of another target in that target's."""
    for archive in libwebrtc_sources()['llvm']['archives'].values():
        yield libwebrtc_download(host, archive)


def windows_runtimes(host):
    """The runtime libraries `just libwebrtc-windows` links, for either architecture."""
    for archive in libwebrtc_sources()['windows']['runtimes'].values():
        yield libwebrtc_download(host, archive)


def continuwuity(host):
    """The homeserver `just e2e` runs."""
    where = REPO / 'tool' / 'e2e' / 'homeservers' / 'continuwuity.sh'
    script = read(where)
    release = re.search(rf'^  {host.arch}\)\n\s*arch=(\S+)\n\s*sha256=([0-9a-f]{{64}})$', script, re.MULTILINE)
    if release is None:
        raise Problem(f'{where} pins no continuwuity for {host.arch}')
    variables = {
        'HOME': str(host.home),
        'version': only(r'^version=(\S+)$', script, where)[1],
        'arch': release[1],
    }
    variables['cache'] = substitute(only(r'^cache=(\S+)$', script, where)[1], variables)
    yield Pin(
        url=substitute(only(r'"(https?://\S+)"', script, where)[1], variables),
        sha256=release[2],
        path=Path(substitute(only(r'^binary=(\S+)$', script, where)[1], variables)),
        root=Path(variables['cache']),
        executable=True,
    )


GROUPS = {
    'app': (app_packages, prebuilt_libwebrtc, gstreamer_installer),
    'flutter': (flutter_tool_packages,),
    'flatpak': (flatpak_sources,),
    'libwebrtc': (llvm_of_every_target,),
    'libwebrtc-windows': (llvm, windows_runtimes),
    'e2e': (continuwuity,),
}


# === Download, check, put in place ===

def sha256_of(path):
    with open(path, 'rb') as file:
        return hashlib.file_digest(file, 'sha256').hexdigest()


def in_place(pin):
    if pin.marker is not None:
        return pin.path.is_dir() and pin.marker.is_file() and pin.marker.read_text().strip() == pin.sha256
    return pin.path.is_file() and sha256_of(pin.path) == pin.sha256


def download(url, sha256, staging, stopped):
    """A file in `staging` that holds what `url` gave and has the pinned checksum."""
    staging.mkdir(parents=True, exist_ok=True)
    descriptor, name = tempfile.mkstemp(dir=staging, prefix=PARTIAL)
    partial = Path(name)
    try:
        digest = hashlib.sha256()
        request = urllib.request.Request(url, headers={'User-Agent': 'meteor-prefetch'})
        with os.fdopen(descriptor, 'wb') as out, urllib.request.urlopen(request) as response:
            while not stopped.is_set() and (chunk := response.read(CHUNK)):
                digest.update(chunk)
                out.write(chunk)
        if stopped.is_set():
            raise Problem(f'{url}: stopped')
        if digest.hexdigest() != sha256:
            raise Problem(f'{url} has SHA-256 {digest.hexdigest()}, expected {sha256}')
    except BaseException as error:
        partial.unlink(missing_ok=True)
        if isinstance(error, (OSError, urllib.error.URLError)):
            raise Problem(f'{url}: {error}') from None
        raise
    return partial


def write_atomically(path, text, staging):
    descriptor, name = tempfile.mkstemp(dir=staging, prefix=PARTIAL)
    with os.fdopen(descriptor, 'w') as out:
        out.write(text)
    os.chmod(name, 0o644)
    path.parent.mkdir(parents=True, exist_ok=True)
    os.replace(name, path)


def unpack(archive, pin, staging):
    """Replaces the directory of `pin` by what `archive` holds."""
    unpacked = Path(tempfile.mkdtemp(dir=staging, prefix=PARTIAL))
    try:
        with tarfile.open(archive) as tar:
            tar.extractall(unpacked, filter='data')
        unpacked.chmod(0o755)
        # The marker only ever tells of a directory that is whole: it goes
        # before the directory does and comes back after it.
        pin.marker.unlink(missing_ok=True)
        if pin.path.exists():
            shutil.rmtree(pin.path)
        pin.path.parent.mkdir(parents=True, exist_ok=True)
        unpacked.rename(pin.path)
    except tarfile.TarError as error:
        raise Problem(f'{pin.url}: {error}') from None
    finally:
        shutil.rmtree(unpacked, ignore_errors=True)
    write_atomically(pin.marker, pin.sha256, staging)


def fetch(pin, mirrors, stopped):
    """Whether `pin` had to be downloaded to be in place."""
    if in_place(pin):
        if pin.executable:
            pin.path.chmod(0o755)
        return False
    if pin.needs is not None and not pin.needs.is_dir():
        raise Problem(f'{pin.needs} is missing, where {pin.path.name} belongs')
    url = mirrors(pin.url)
    print(f'fetch {url}', flush=True)
    staging = pin.staging or pin.path.parent
    partial = download(url, pin.sha256, staging, stopped)
    try:
        if pin.marker is not None:
            unpack(partial, pin, staging)
        else:
            partial.chmod(0o755 if pin.executable else 0o644)
            os.replace(partial, pin.path)
    finally:
        partial.unlink(missing_ok=True)
    return True


def checked(pin):
    """`pin`, if it has a checksum and nothing of it leaves its cache."""
    if not isinstance(pin.sha256, str) or not re.fullmatch(r'[0-9a-f]{64}', pin.sha256):
        raise Problem(f'{pin.url} is pinned to {pin.sha256!r}, which is not a SHA-256')
    root = pin.root.resolve()
    for path in (pin.path, pin.marker, pin.staging):
        if path is not None and root not in path.resolve().parents:
            raise Problem(f'{pin.url} would go to {path}, outside {pin.root}')
    return pin


def pins_of(source, host):
    """The pins of `source`, each path once."""
    pins = {}
    for pin in map(checked, source(host)):
        if pins.setdefault(pin.path, pin).sha256 != pin.sha256:
            raise Problem(f'{pin.path} is pinned to both {pins[pin.path].sha256} and {pin.sha256}')
    return list(pins.values())


def fetch_all(pins, mirrors, jobs):
    """How many of `pins` were downloaded, and what kept the others from it."""
    stopped = threading.Event()
    fetched, problems = 0, []
    with ThreadPoolExecutor(jobs) as pool:
        futures = [pool.submit(fetch, pin, mirrors, stopped) for pin in pins]
        try:
            for future in futures:
                try:
                    fetched += future.result()
                except Problem as problem:
                    problems.append(str(problem))
        except BaseException:
            stopped.set()
            pool.shutdown(cancel_futures=True)
            raise
    return fetched, problems


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('groups', nargs='*', metavar='group',
                        help=f"what to fetch: {', '.join(GROUPS)}; defaults to app")
    parser.add_argument('--mirrors', type=Path,
                        help='the file of rewrite rules; defaults to meteor-build/mirrors.toml '
                             'in the configuration directory of the user')
    parser.add_argument('--list', action='store_true',
                        help='print each download with its checksum and destination, and fetch nothing')
    parser.add_argument('--jobs', type=int, default=8, help='downloads at a time')
    args = parser.parse_args()
    if unknown := [group for group in args.groups if group not in GROUPS]:
        parser.error(f"there is no group {unknown[0]}; choose from {', '.join(GROUPS)}")

    host = Host.current()
    try:
        if args.mirrors is not None and not args.mirrors.is_file():
            raise Problem(f'{args.mirrors} is missing')
        path = args.mirrors or host.mirrors
        mirrors = Mirrors.load(path) if path.is_file() else Mirrors()
        sources = dict.fromkeys(source for group in args.groups or ['app'] for source in GROUPS[group])
        fetched = in_place_before = 0
        # Every pin is read and checked before the first is fetched. Then in
        # order, as a source may put its files into what an earlier one unpacked.
        for pins in [pins_of(source, host) for source in sources]:
            if args.list:
                for pin in pins:
                    print(mirrors(pin.url), pin.sha256, pin.path, sep='\t')
                continue
            new, problems = fetch_all(pins, mirrors, args.jobs)
            if problems:
                raise Problem('\n'.join(problems))
            fetched += new
            in_place_before += len(pins) - new
        if not args.list:
            print(f'{fetched} fetched, {in_place_before} already in place')
    except Problem as problem:
        sys.exit(f'prefetch: {problem}')
    except KeyboardInterrupt:
        sys.exit(130)


if __name__ == '__main__':
    main()
