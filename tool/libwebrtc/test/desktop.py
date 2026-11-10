#!/usr/bin/env python3
"""Runs desktop_test.cc: a built libwebrtc.so against a real desktop.

    tool/libwebrtc/test/desktop.py [archive] [check ...]

Takes the zip `just libwebrtc` wrote for this machine's architecture unless
another is named. Every check gets a desktop of its own, which nothing of the
user's session is part of: a session bus, a headless sway with a green
background, PipeWire with WirePlumber, and xdg-desktop-portal with its wlr and
GTK backends and a permission store that allows cameras. The check runs in the
sandbox of the GNOME SDK, like the app in its Flatpak, and the cameras are
test pictures GStreamer in the same SDK gives to PipeWire.

Exits with 77, and says what is missing, where it cannot run.
"""

import os
import platform
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import zipfile
from pathlib import Path

HERE = Path(__file__).resolve().parent
REPOSITORY = HERE.parents[2]
SDK = 'org.gnome.Sdk//51'
SDK_APP_ID = 'org.gnome.Sdk'
ZIP_CPUS = {'aarch64': 'arm64', 'x86_64': 'x64'}
SKIPPED = 77
# A check that waits for something the library never does would wait for
# good. No check passes or fails by how long anything takes.
HANG_SECONDS = 120
PROGRAMS = [
    'flatpak', 'dbus-daemon', 'gdbus', 'sway', 'swaymsg', 'swaybg', 'pipewire', 'pw-cli',
    'wireplumber', 'xdg-desktop-portal', 'xdg-desktop-portal-wlr', 'xdg-desktop-portal-gtk',
    'xdg-permission-store',
]
# Where distributions keep the portal programs, which are not on the PATH.
PROGRAM_DIRECTORIES = ['/usr/libexec', '/usr/lib', '/usr/lib/xdg-desktop-portal']
SHARED_OUTPUT = 'HEADLESS-2'
PIPEWIRE_SOCKET = 'pipewire-0'

BUS_CONFIGURATION = '''<!DOCTYPE busconfig PUBLIC "-//freedesktop//DTD D-Bus Bus Configuration 1.0//EN"
 "http://www.freedesktop.org/standards/dbus/1.0/busconfig.dtd">
<busconfig>
  <type>session</type>
  <listen>unix:path={socket}</listen>
  <policy context="default">
    <allow send_destination="*" eavesdrop="true"/>
    <allow eavesdrop="true"/>
    <allow own="*"/>
  </policy>
</busconfig>
'''
# No services to start on demand: what answers is what this file started.

WIREPLUMBER_CONFIGURATION = '''wireplumber.profiles = {
  main = {
    monitor.v4l2 = disabled
    monitor.libcamera = disabled
    monitor.alsa = disabled
    monitor.alsa-midi = disabled
    monitor.bluez = disabled
    monitor.bluez-midi = disabled
  }
}
'''
# The machine's own devices stay out of it.

PORTALS = {
    'wlr': 'org.freedesktop.impl.portal.ScreenCast;',
    'gtk': 'org.freedesktop.impl.portal.Access;org.freedesktop.impl.portal.Lockdown;',
}
PORTALS_CONFIGURATION = '''[preferred]
default=gtk
org.freedesktop.impl.portal.ScreenCast=wlr
'''


def skip(reason):
    print(f'SKIPPED: {reason}')
    sys.exit(SKIPPED)


def find_program(name):
    return shutil.which(name) or shutil.which(name, path=os.pathsep.join(PROGRAM_DIRECTORIES))


class Failed(Exception):
    pass


def end(process):
    """Ends a program this file started and what it started in turn.

    `flatpak run` leaves the sandbox it started behind when it alone is ended,
    so each program leads a process group. Nothing here has anything to save,
    and xdg-desktop-portal does not always listen when asked to end.
    """
    try:
        os.killpg(process.pid, signal.SIGKILL)
    except ProcessLookupError:
        pass
    process.wait()


class Desktop:
    """The programs of one check's desktop, which end with it."""

    def __init__(self, directory, outputs):
        self.directory = directory
        self.runtime = directory / 'run'
        self.runtime.mkdir(mode=0o700)
        self.configuration = directory / 'config'
        self.processes = []
        self.environment = {
            name: value for name, value in os.environ.items()
            if name not in ('WAYLAND_DISPLAY', 'DISPLAY', 'SWAYSOCK', 'PIPEWIRE_REMOTE')
        }
        self.environment.update({
            'XDG_RUNTIME_DIR': str(self.runtime),
            'DBUS_SESSION_BUS_ADDRESS': f'unix:path={self.runtime}/bus',
            'XDG_CURRENT_DESKTOP': 'sway',
            'XDG_SESSION_TYPE': 'wayland',
        })
        self.outputs = outputs
        self.pipewire_directory = self.runtime / 'pipewire'

    def write(self, name, text):
        path = self.directory / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text)
        return path

    def start(self, name, command, pass_fds=(), **environment):
        log = open(self.directory / f'{name}.log', 'ab')
        process = subprocess.Popen(
            [find_program(command[0]) or command[0], *command[1:]],
            env={**self.environment, **environment},
            stdin=subprocess.DEVNULL, stdout=log, stderr=subprocess.STDOUT,
            pass_fds=pass_fds, start_new_session=True)
        log.close()
        self.processes.append((name, process))
        return process

    def stop(self, process):
        self.processes = [entry for entry in self.processes if entry[1] is not process]
        end(process)

    def close(self):
        for _, process in reversed(self.processes):
            end(process)
        self.processes = []

    def wait_for_name(self, name):
        subprocess.run(['gdbus', 'wait', '--session', name], env=self.environment, check=True)

    def start_everything(self):
        # A socket is there from when its server binds it, which is before
        # anyone can connect to it: dbus-daemon writes its address once it
        # listens.
        listens, says = os.pipe()
        self.start('dbus', [
            'dbus-daemon', '--nofork', '--nosyslog', f'--print-address={says}', '--config-file',
            str(self.write('bus.conf', BUS_CONFIGURATION.format(socket=self.runtime / 'bus')))],
            pass_fds=[says])
        os.close(says)
        with open(listens) as address:
            if not address.readline():
                raise Failed('the session bus ended before it listened')

        self.start('permission-store', ['xdg-permission-store'],
                   XDG_DATA_HOME=str(self.directory / 'data'))
        self.wait_for_name('org.freedesktop.impl.portal.PermissionStore')
        subprocess.run(
            ['gdbus', 'call', '--session', '-d', 'org.freedesktop.impl.portal.PermissionStore',
             '-o', '/org/freedesktop/impl/portal/PermissionStore',
             '-m', 'org.freedesktop.impl.portal.PermissionStore.SetPermission',
             'devices', 'true', 'camera', SDK_APP_ID, "['yes']"],
            env=self.environment, check=True, stdout=subprocess.DEVNULL)

        # sway says where it listens once it does.
        started = self.directory / 'sway-started'
        os.mkfifo(started)
        self.start('sway', ['sway', '--config', str(self.write('sway.conf', (
            'output * bg #00ff00 solid_color\n'
            f'exec echo "$WAYLAND_DISPLAY $SWAYSOCK" > {started}\n')))],
            WLR_BACKENDS='headless', WLR_RENDERER='pixman', WLR_LIBINPUT_NO_DEVICES='1')
        with open(started) as line:
            display, socket = line.read().split()
        self.environment.update({'WAYLAND_DISPLAY': display, 'SWAYSOCK': socket})
        for _ in range(1, self.outputs):
            self.sway('create_output')

        self.write('config/wireplumber/wireplumber.conf.d/90-no-devices.conf',
                   WIREPLUMBER_CONFIGURATION)
        self.start_pipewire()

        chosen = SHARED_OUTPUT if self.outputs > 1 else 'HEADLESS-1'
        # A headless output has no refresh rate, of which xdpw makes a range of
        # frame rates no request fits, unless it is told one.
        self.start('portal-wlr', ['xdg-desktop-portal-wlr', '--replace', '--config', str(self.write(
            'xdpw.conf',
            '[screencast]\nmax_fps=30\nchooser_type=simple\n'
            f'chooser_cmd=echo Monitor: {chosen}\n'))])
        self.wait_for_name('org.freedesktop.impl.portal.desktop.wlr')
        self.start('portal-gtk', ['xdg-desktop-portal-gtk', '--replace'], GDK_BACKEND='wayland')
        self.wait_for_name('org.freedesktop.impl.portal.desktop.gtk')
        for name, interfaces in PORTALS.items():
            self.write(f'portals/{name}.portal', (
                f'[portal]\nDBusName=org.freedesktop.impl.portal.desktop.{name}\n'
                f'Interfaces={interfaces}\n'))
        # With this variable xdg-desktop-portal takes its portals.conf from there too.
        self.write('portals/portals.conf', PORTALS_CONFIGURATION)
        # Unloading libpipewire's realtime module keeps xdg-desktop-portal from ever
        # returning once PipeWire goes away: seen with PipeWire 1.6.2 on a bus
        # without RTKit, and nothing a portal needs.
        self.write('config/pipewire/client.conf.d/no-realtime.conf',
                   'context.properties = { module.rt = false }\n')
        self.start('portal', ['xdg-desktop-portal', '--replace'],
                   XDG_CONFIG_HOME=str(self.configuration),
                   XDG_DESKTOP_PORTAL_DIR=str(self.directory / 'portals'))
        self.wait_for_name('org.freedesktop.portal.Desktop')

    def sway(self, *command):
        subprocess.run(['swaymsg', *command], env=self.environment, check=True,
                       stdout=subprocess.DEVNULL)

    def start_pipewire(self):
        """Starts PipeWire, whose socket appears once it answers.

        xdg-desktop-portal connects when pipewire-0 appears and WirePlumber
        when it starts, both once. PipeWire binds its socket before it listens
        on it, and whoever connects in between is refused, so here it serves a
        socket that listens already and that gets its known name afterwards.
        """
        self.pipewire_directory.mkdir()
        served = self.pipewire_directory / PIPEWIRE_SOCKET
        with socket.socket(socket.AF_UNIX) as listening:
            listening.bind(str(served))
            listening.listen()
            # What systemd does for a service it starts on its socket.
            self.pipewire = self.start(
                'pipewire',
                ['sh', '-c', 'exec 3<&"$0" && LISTEN_PID=$$ LISTEN_FDS=1 exec "$@"',
                 str(listening.fileno()), find_program('pipewire')],
                pass_fds=[listening.fileno()], XDG_CONFIG_HOME=str(self.configuration),
                PIPEWIRE_RUNTIME_DIR=str(self.pipewire_directory))
        # With PipeWire alone holding the socket, this ends when PipeWire has
        # answered or has ended, which pw-cli tells apart by what it prints only.
        answered = subprocess.run(
            ['pw-cli', '--remote', str(served), 'info', '0'], env=self.environment,
            stdin=subprocess.DEVNULL, capture_output=True, text=True)
        if 'PipeWire:Interface:Core' not in answered.stdout:
            raise Failed(f'PipeWire does not answer: {answered.stderr}')
        os.link(served, self.runtime / PIPEWIRE_SOCKET)
        self.wireplumber = self.start(
            'wireplumber', ['wireplumber'], XDG_CONFIG_HOME=str(self.configuration))

    def stop_pipewire(self):
        self.stop(self.wireplumber)
        self.stop(self.pipewire)
        (self.runtime / PIPEWIRE_SOCKET).unlink()
        shutil.rmtree(self.pipewire_directory)

    def wait_for_camera_presence(self, present):
        """Waits until the portal says whether there is a camera, as the app hears it."""
        portal = ['--session', '--dest', 'org.freedesktop.portal.Desktop',
                  '--object-path', '/org/freedesktop/portal/desktop']
        wanted = f"IsCameraPresent': <{str(present).lower()}>"
        changes = subprocess.Popen(['gdbus', 'monitor', *portal], env=self.environment,
                                   stdout=subprocess.PIPE, text=True)
        try:
            # Its first line says that it listens, so no change is missed.
            changes.stdout.readline()
            now = subprocess.run(
                ['gdbus', 'call', *portal, '--method', 'org.freedesktop.DBus.Properties.Get',
                 'org.freedesktop.portal.Camera', 'IsCameraPresent'],
                env=self.environment, capture_output=True, text=True)
            if now.returncode != 0:
                raise Failed(f'the portal does not tell of cameras: {now.stderr}')
            if str(present).lower() in now.stdout:
                return
            for line in changes.stdout:
                if wanted in line:
                    return
            raise Failed('the portal went away')
        finally:
            changes.kill()
            changes.wait()

    def start_camera(self, colour):
        """A camera named after its colour, which is all it shows."""
        return self.start(f'camera-{colour}', [
            'flatpak', 'run', f'--filesystem={self.runtime}',
            f'--env=PIPEWIRE_REMOTE={self.runtime}/{PIPEWIRE_SOCKET}',
            '--command=gst-launch-1.0', SDK,
            '-q', 'videotestsrc', 'is-live=true', f'pattern={colour}', '!',
            'video/x-raw,format=I420,width=640,height=480,framerate=30/1', '!',
            'pipewiresink', 'mode=provide',
            'stream-properties=props,media.class=Video/Source,media.role=Camera,'
            f'node.description={colour.capitalize()},node.name=meteor-test-{colour}'])


class Scenario:
    """What a check's desktop has, and what changes at the points it stops at."""

    outputs = 1
    cameras = []

    def __init__(self, desktop):
        self.desktop = desktop
        self.running = {colour: desktop.start_camera(colour) for colour in self.cameras}
        if self.cameras:
            desktop.wait_for_camera_presence(True)

    def at(self, point):
        raise Failed(f'nothing is to be done at "{point}"')


class OneCamera(Scenario):
    cameras = ['red']


class CamerasComeAndGo(Scenario):
    cameras = ['red']

    def at(self, point):
        action, colour = point.split()
        if action == 'add':
            self.running[colour] = self.desktop.start_camera(colour)
        else:
            self.desktop.stop(self.running.pop(colour))


class PipeWireRestarts(Scenario):
    cameras = ['red']

    def at(self, point):
        self.desktop.stop_pipewire()
        self.desktop.stop(self.running.pop('red'))
        self.desktop.start_pipewire()
        self.running['blue'] = self.desktop.start_camera('blue')
        self.desktop.wait_for_camera_presence(True)


class OutputGoes(Scenario):
    outputs = 2

    def at(self, point):
        self.desktop.sway('output', SHARED_OUTPUT, 'unplug')


SCENARIOS = {
    'camera_gives_its_picture': OneCamera,
    'cameras_come_and_go': CamerasComeAndGo,
    'camera_after_pipewire_restarts': PipeWireRestarts,
    'screen_gives_its_picture': Scenario,
    'screen_share_ends_with_its_output': OutputGoes,
}


def give_up(signal_number, frame):
    raise Failed('never ended: the last line is how far it got')


def run_check(name, binary, library_directory, keep):
    # A short name: Flatpak puts sockets with long names of its own below it.
    directory = Path(tempfile.mkdtemp(prefix='mdt-'))
    desktop = Desktop(directory, SCENARIOS[name].outputs)
    said = []
    signal.signal(signal.SIGALRM, give_up)
    signal.alarm(HANG_SECONDS)
    try:
        desktop.start_everything()
        scenario = SCENARIOS[name](desktop)
        check = subprocess.Popen(
            ['flatpak', 'run', f'--filesystem={binary.parent}:ro', '--socket=wayland',
             f'--env=LD_LIBRARY_PATH={library_directory}', '--env=XDG_SESSION_TYPE=wayland',
             f'--command={binary}', SDK, name],
            env=desktop.environment, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
            stderr=open(directory / 'check.log', 'wb'), text=True, start_new_session=True)
        desktop.processes.append(('check', check))
        for line in check.stdout:
            said.append(line.strip())
            if line.startswith('at '):
                scenario.at(line[3:].strip())
                check.stdin.write('\n')
                check.stdin.flush()
        passed = check.wait() == 0 and said[-1:] == ['passed']
        output = '' if passed else f'ended with {check.returncode}\n'
    except (Failed, subprocess.CalledProcessError, OSError) as failure:
        passed, output = False, f'{failure}\n'
    finally:
        signal.alarm(0)
        desktop.close()
    if not passed:
        output = '\n'.join(said + [(directory / 'check.log').read_text(errors='replace')
                                   if (directory / 'check.log').exists() else '', output])
    if passed or not keep:
        shutil.rmtree(directory)
    else:
        output += f'the logs of its desktop are in {directory}\n'
    return passed, output


def build(archive, directory):
    with zipfile.ZipFile(archive) as packed:
        top = packed.namelist()[0].split('/')[0]
        packed.extractall(directory)
    unpacked = directory / top
    binary = directory / 'desktop_test'
    subprocess.run(
        ['flatpak', 'run', f'--filesystem={directory}', f'--filesystem={HERE}:ro', '--command=g++',
         SDK, '-std=c++17', '-Wall', '-Werror', '-DRTC_DESKTOP_DEVICE', f'-I{unpacked}/include',
         '-o', str(binary), str(HERE / 'desktop_test.cc'), str(unpacked / 'lib' / 'libwebrtc.so'),
         '-pthread'],
        check=True)
    return binary, unpacked / 'lib'


def main():
    arguments = sys.argv[1:]
    keep = '--keep-logs' in arguments
    arguments = [argument for argument in arguments if argument != '--keep-logs']
    cpu = ZIP_CPUS.get(platform.machine())
    if not cpu:
        skip(f'no libwebrtc is built for {platform.machine()}')
    if arguments and arguments[0].endswith('.zip'):
        archive = Path(arguments.pop(0)).resolve()
    else:
        archive = REPOSITORY / 'linux' / 'libwebrtc' / f'libwebrtc-linux-{cpu}-release.zip'
    unknown = sorted(set(arguments) - set(SCENARIOS))
    if unknown:
        sys.exit(f'no such check: {", ".join(unknown)}')
    if not archive.exists():
        skip(f'{archive} is missing; build it with `just libwebrtc`')
    if f'linux-{cpu}-release' not in archive.name:
        skip(f'{archive.name} does not run on {platform.machine()}')
    missing = [name for name in PROGRAMS if not find_program(name)]
    if missing:
        skip(f'not installed: {", ".join(missing)}')
    if subprocess.run(['flatpak', 'info', SDK], capture_output=True).returncode != 0:
        skip(f'{SDK} is not installed')

    work = Path(tempfile.mkdtemp(prefix='meteor-desktop-test-'))
    try:
        binary, library_directory = build(archive, work)
        failed = []
        for name in arguments or SCENARIOS:
            passed, output = run_check(name, binary, library_directory, keep)
            print(f'{"ok    " if passed else "FAILED"} {name}', flush=True)
            if not passed:
                print(output, flush=True)
                failed.append(name)
    finally:
        shutil.rmtree(work)
    if failed:
        sys.exit(f'{len(failed)} failed: {", ".join(failed)}')
    print(f'all {len(arguments or SCENARIOS)} passed')


if __name__ == '__main__':
    sys.dont_write_bytecode = True
    main()
