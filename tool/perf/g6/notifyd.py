#!/usr/bin/env python3
"""Minimal org.freedesktop.Notifications service so the app's notifications succeed in the headless session."""
from gi.repository import Gio, GLib
XML = """<node><interface name='org.freedesktop.Notifications'>
<method name='Notify'><arg type='s' direction='in'/><arg type='u' direction='in'/><arg type='s' direction='in'/>
<arg type='s' direction='in'/><arg type='s' direction='in'/><arg type='as' direction='in'/><arg type='a{sv}' direction='in'/>
<arg type='i' direction='in'/><arg type='u' direction='out'/></method>
<method name='CloseNotification'><arg type='u' direction='in'/></method>
<method name='GetCapabilities'><arg type='as' direction='out'/></method>
<method name='GetServerInformation'><arg type='s' direction='out'/><arg type='s' direction='out'/><arg type='s' direction='out'/><arg type='s' direction='out'/></method>
<signal name='NotificationClosed'><arg type='u'/><arg type='u'/></signal>
<signal name='ActionInvoked'><arg type='u'/><arg type='s'/></signal>
</interface></node>"""
node = Gio.DBusNodeInfo.new_for_xml(XML)
counter = [0]
def call(conn, sender, path, iface, method, params, inv):
    if method == 'Notify':
        counter[0] += 1; inv.return_value(GLib.Variant('(u)', (counter[0],)))
    elif method == 'GetCapabilities':
        inv.return_value(GLib.Variant('(as)', (['body', 'actions'],)))
    elif method == 'GetServerInformation':
        inv.return_value(GLib.Variant('(ssss)', ('fake', 'mem', '1', '1.2')))
    else:
        inv.return_value(None)
def acquired(conn, name):
    conn.register_object('/org/freedesktop/Notifications', node.interfaces[0], call, None, None)
Gio.bus_own_name(Gio.BusType.SESSION, 'org.freedesktop.Notifications', Gio.BusNameOwnerFlags.NONE, acquired, None, None)
GLib.MainLoop().run()
