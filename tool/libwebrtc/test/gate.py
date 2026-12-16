#!/usr/bin/env python3
"""Checks that verify.cmake takes the archive build.py describes, and no other.

    tool/libwebrtc/test/gate.py

Needs no built libwebrtc: a library of empty functions stands for it, and a
directory made here for flutter_webrtc's. The manifest's digests come from build.py, so this also holds the two to
computing them alike.

Exits with 77, and says what is missing, where it cannot run.
"""

import json
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

HERE = Path(__file__).resolve().parent
TOOL_DIR = HERE.parent
sys.path.insert(0, str(TOOL_DIR))
sys.dont_write_bytecode = True
import build  # noqa: E402
import fetch  # noqa: E402

SKIPPED = 77
RELEASE = build.SOURCES['wrapper']['tag']


def compile_library(path, exports):
    path.parent.mkdir(parents=True, exist_ok=True)
    source = path.with_suffix('.c')
    source.write_text(''.join(f'void {name}(void) {{}}\n' for name in exports))
    subprocess.run(['cc', '-shared', '-fPIC', '-o', path, source], check=True)


def make_plugin(directory):
    include = directory / 'libwebrtc' / 'include'
    (include / 'base').mkdir(parents=True)
    (include / 'rtc_types.h').write_text('struct A;\n')
    (include / 'base' / 'refcount.h').write_text('struct B;\n')
    (directory / 'libwebrtc_version.ini').write_text(f'[libwebrtc]\nbinary_version = {RELEASE}\n')
    return directory


def make_archive(directory, plugin, exports=build.EXPORTS, change=None):
    library = directory / 'lib' / 'libwebrtc.so'
    compile_library(library, exports)
    sources = build.SOURCES
    manifest = {
        'cpu': 'arm64',
        'wrapper': {'tag': RELEASE, 'commit': sources['wrapper']['commit']},
        'webrtc': {'commit': sources['webrtc']['commit']},
        'inputs': build.inputs_digest(),
        'interface': build.interface_digest(plugin / 'libwebrtc' / 'include'),
        'library': {'sha256': fetch.sha256_of(library)},
        'sdks': {name: {'ref': build.runtime_ref(sdk, 'aarch64'), 'commit': '1' * 64}
                 for name, sdk in sources['sdks'].items()},
    }
    if change:
        change(manifest)
    (directory / 'manifest.json').write_text(json.dumps(manifest))
    return directory


def verify(archive, plugin, cpu='arm64', tool=TOOL_DIR):
    result = subprocess.run(
        ['cmake', f'-DUNPACKED={archive}', f'-DTARGET_CPU={cpu}',
         f'-DPLUGIN_THIRD_PARTY={plugin}', '-DNM=nm', '-P', tool / 'verify.cmake'],
        capture_output=True, text=True)
    return [line.removeprefix('error: libwebrtc archive: ')
            for line in result.stderr.splitlines() if line.startswith('error: ')], result


# A project that bundles the archive as the app's CMakeLists.txt does.
BUNDLING_PROJECT = '''cmake_minimum_required(VERSION 3.19)
project(bundling C)
include("{tool}/bundle.cmake")
bundle_patched_libwebrtc(LIBRARY arm64 "{archive}" linux-arm64-release "{plugin}")
add_custom_target(app ALL)
add_dependencies(app patched_libwebrtc)
'''


def bundling(scratch, plugin):
    """Builds of a project bundling an archive made for `plugin`, which say
    whether verify.cmake passed: each a (refusals, result, verified) like
    verify's, verified telling whether it ran at all."""
    unpacked = make_archive(scratch / 'bundled' / 'linux-arm64-release', plugin)
    archive = scratch / 'bundled.zip'
    shutil.make_archive(archive.with_suffix(''), 'zip', unpacked.parent)
    project = scratch / 'bundling'
    project.mkdir()
    (project / 'CMakeLists.txt').write_text(
        BUNDLING_PROJECT.format(tool=TOOL_DIR, archive=archive, plugin=plugin))
    build = scratch / 'bundling-build'
    generator = ['-G', 'Ninja'] if shutil.which('ninja') else []
    subprocess.run(['cmake', *generator, '-S', project, '-B', build],
                   check=True, capture_output=True)
    library = build / 'patched_libwebrtc' / 'libwebrtc.so'

    def run():
        before = library.stat().st_mtime_ns if library.exists() else None
        result = subprocess.run(['cmake', '--build', build], capture_output=True, text=True)
        output = result.stdout + result.stderr
        refusals = [line.removeprefix('error: libwebrtc archive: ')
                    for line in output.splitlines() if line.startswith('error: ')]
        after = library.stat().st_mtime_ns if library.exists() else None
        verified = 'Generating patched_libwebrtc/libwebrtc.so' in output or before != after
        return refusals, result, verified
    return run


def edit_manifest(archive, change):
    path = archive / 'manifest.json'
    manifest = json.loads(path.read_text())
    change(manifest)
    path.write_text(json.dumps(manifest))


def main():
    for program in ('cmake', 'cc', 'nm'):
        if not shutil.which(program):
            print(f'SKIPPED: {program} is not installed')
            sys.exit(SKIPPED)
    failures = []

    def case(name, refusals, result, *expected):
        """Passes when each refusal has its part of `expected`, and there are no others."""
        told = len(refusals) == len(expected) and all(
            part in refusal for part, refusal in zip(expected, refusals))
        if told and (result.returncode == 0) == (not expected):
            print(f'ok     {name}')
        else:
            print(f'FAILED {name}: expected {list(expected)}, got exit {result.returncode}\n'
                  f'{result.stderr}')
            failures.append(name)

    with tempfile.TemporaryDirectory() as scratch:
        scratch = Path(scratch)
        plugin = make_plugin(scratch / 'plugin')

        def archive(name, **options):
            return make_archive(scratch / name, plugin, **options)

        case('takes_what_build_describes', *verify(archive('good'), plugin))
        case('refuses_another_architecture', *verify(archive('cpu'), plugin, cpu='x64'),
             'the architecture')

        bare = archive('bare')
        (bare / 'manifest.json').unlink()
        case('refuses_an_archive_without_manifest', *verify(bare, plugin), 'no manifest.json')

        other_release = make_plugin(scratch / 'other-release')
        (other_release / 'libwebrtc_version.ini').write_text(
            '[libwebrtc]\nbinary_version = libwebrtc.m0.0.0\n')
        case('refuses_another_release_of_the_plugin', *verify(archive('release'), other_release),
             'the release')

        other_headers = make_plugin(scratch / 'other-headers')
        (other_headers / 'libwebrtc' / 'include' / 'base' / 'refcount.h').write_text('struct C;\n')
        case('refuses_other_headers', *verify(archive('headers'), other_headers), 'the headers')

        renamed_header = make_plugin(scratch / 'renamed-header')
        include = renamed_header / 'libwebrtc' / 'include'
        (include / 'rtc_types.h').rename(include / 'rtc_kinds.h')
        case('refuses_a_renamed_header', *verify(archive('renamed'), renamed_header), 'the headers')

        other_tool = scratch / 'tool'
        shutil.copytree(TOOL_DIR, other_tool, ignore=shutil.ignore_patterns('test', '__pycache__'))
        patch = sorted((other_tool / 'patches').glob('*.patch'))[-1]
        patch.write_text(patch.read_text() + '\n')
        case('refuses_what_other_patches_built', *verify(archive('patched'), plugin, tool=other_tool),
             'the sources and patches')

        swapped = archive('swapped')
        compile_library(swapped / 'lib' / 'libwebrtc.so', [*build.EXPORTS, 'another'])
        case('refuses_a_library_put_in_place', *verify(swapped, plugin), "the library's SHA-256")

        missing = archive('missing', exports=build.EXPORTS[1:])
        case('refuses_a_library_without_an_export', *verify(missing, plugin),
             f'does not export {build.EXPORTS[0]}')

        # What the download of flutter_webrtc is, under a manifest written for it.
        official = archive('official', exports=['unrelated'])
        case('refuses_a_library_without_any_export', *verify(official, plugin),
             *(f'does not export {name}' for name in build.EXPORTS))

        case('refuses_another_wrapper_commit', *verify(archive(
            'wrapper-commit', change=lambda manifest: manifest['wrapper'].update(
                {'commit': '0' * 40})), plugin), "the wrapper's commit")
        case('refuses_another_webrtc_commit', *verify(archive(
            'webrtc-commit', change=lambda manifest: manifest['webrtc'].update(
                {'commit': '0' * 40})), plugin), "WebRTC's commit")

        # Flatpak updates the SDK and its LLVM extension in place.
        def updated(manifest):
            for sdk in manifest['sdks'].values():
                sdk['commit'] = '2' * 64
        case('takes_a_library_built_with_updated_sdks', *verify(
            archive('updated-sdks', change=updated), plugin))

    # An app built before only checks the archive again when what verify.cmake
    # reads changed, the plugin's headers among them.
    with tempfile.TemporaryDirectory() as scratch:
        scratch = Path(scratch)
        plugin = make_plugin(scratch / 'plugin')
        include = plugin / 'libwebrtc' / 'include'
        build_app = bundling(scratch, plugin)

        def rebuild(name, *expected, verified=True):
            refusals, result, ran = build_app()
            if ran != verified:
                print(f'FAILED {name}: verify.cmake {"did not run" if verified else "ran"}\n'
                      f'{result.stdout}{result.stderr}')
                failures.append(name)
                return
            case(name, refusals, result, *expected)

        rebuild('bundles_the_archive')
        rebuild('leaves_a_bundled_archive_be', verified=False)
        header = include / 'base' / 'refcount.h'
        header.write_text('struct C;\n')
        rebuild('checks_again_when_a_header_changed', 'the headers')
        header.write_text('struct B;\n')
        rebuild('bundles_again_once_the_header_is_back')
        (include / 'added.h').write_text('struct D;\n')
        rebuild('checks_again_when_a_header_came', 'the headers')
        (include / 'added.h').unlink()
        rebuild('bundles_again_once_the_header_is_gone_again')
        header.unlink()
        rebuild('checks_again_when_a_header_went', 'the headers')

    if failures:
        sys.exit(f'{len(failures)} failed: {", ".join(failures)}')
    print('all passed')


if __name__ == '__main__':
    main()
