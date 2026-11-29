"""External-UID VPN acceptance companion and controlled TCP/UDP/SOCKS fixtures.

Run alongside android_vpn_test.dart. Never clears Floway's data. Only the
temporary probe APK and files/android-vpn-*.json coordination files are used.
"""
import argparse
import json
import os
from pathlib import Path
import re
import socket
import socketserver
import struct
import subprocess
import threading
import time
import xml.etree.ElementTree as ET
import zipfile

ROOT = Path(__file__).resolve().parent.parent
OUT = ROOT / '.artifacts/android-vpn-probe'
SOURCE = ROOT / 'tools/android-vpn-probe'
PACKAGE = 'io.flvpcore.app'
PROBE = 'io.flvpcore.vpnprobe'
parser = argparse.ArgumentParser()
parser.add_argument('--serial', default='127.0.0.1:5555')
parser.add_argument('--build-only', action='store_true')
args = parser.parse_args()

def adb(*command, check=True, data=None, timeout=30):
    return subprocess.run(['adb', '-s', args.serial, *command], input=data,
                          capture_output=True, check=check, timeout=timeout).stdout

def run(*command):
    subprocess.run([str(c) for c in command], check=True, capture_output=True)

def build():
    OUT.mkdir(parents=True, exist_ok=True)
    sdk = Path(os.environ['LOCALAPPDATA']) / 'Android/sdk'
    bt = sdk / 'build-tools/35.0.0'
    android = sdk / 'platforms/android-35/android.jar'
    classes = OUT / 'classes'
    classes.mkdir(exist_ok=True)
    run('javac', '-source', '8', '-target', '8', '-cp', android, '-d', classes, SOURCE / 'ProbeActivity.java')
    with zipfile.ZipFile(OUT / 'classes.jar', 'w') as archive:
        for entry in classes.rglob('*.class'):
            archive.write(entry, entry.relative_to(classes))
    run(bt / 'd8.bat', '--lib', android, '--min-api', '26', '--output', OUT, OUT / 'classes.jar')
    run(bt / 'aapt2.exe', 'link', '-o', OUT / 'base.apk', '--manifest', SOURCE / 'AndroidManifest.xml', '-I', android)
    with zipfile.ZipFile(OUT / 'base.apk', 'a') as archive:
        archive.write(OUT / 'classes.dex', 'classes.dex')
    run(bt / 'zipalign.exe', '-f', '4', OUT / 'base.apk', OUT / 'probe.apk')
    run(bt / 'apksigner.bat', 'sign', '--ks', Path.home() / '.android/debug.keystore',
        '--ks-pass', 'pass:android', '--key-pass', 'pass:android', OUT / 'probe.apk')
    return OUT / 'probe.apk'

def recv(sock, n):
    result = b''
    while len(result) < n:
        part = sock.recv(n - len(result))
        if not part: raise EOFError()
        result += part
    return result

events = []
OUTLETS = {18082: (18084, b''), 18085: (18086, b'_B'), 18087: (18088, b'_C')}
class Tcp(socketserver.BaseRequestHandler):
    def handle(self):
        try:
            self.request.settimeout(6)
            outlet = OUTLETS.get(self.server.server_address[1])
            if outlet:
                _, count = recv(self.request, 2)
                recv(self.request, count)
                self.request.sendall(b'\x05\x00')
                _, cmd, _, kind = recv(self.request, 4)
                if kind == 1: host = socket.inet_ntoa(recv(self.request, 4))
                elif kind == 3: host = recv(self.request, recv(self.request, 1)[0]).decode()
                else: host = socket.inet_ntop(socket.AF_INET6, recv(self.request, 16))
                port = struct.unpack('!H', recv(self.request, 2))[0]
                events.append({'command': cmd, 'host': host, 'port': port, 'outlet': self.server.server_address[1]})
                self.request.sendall(b'\x05\x00\x00\x01' + socket.inet_aton('10.0.2.2') + struct.pack('!H', outlet[0]))
                if cmd == 3:
                    self.request.settimeout(90)
                    while self.request.recv(1024): pass
                    return
                marker = b'FLOWAY_TCP_VIA_SOCKS' + outlet[1]
                if port == 18089:
                    self.request.settimeout(45)
                    with self.request.makefile('rb') as stream:
                        while stream.readline():
                            self.request.sendall(marker + b'\n')
                    return
            else: marker = b'FLOWAY_TCP_DIRECT'
            data = b''
            while b'\r\n\r\n' not in data:
                data += recv(self.request, 1)
            self.request.sendall(b'HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Length: ' +
                                 str(len(marker)).encode() + b'\r\n\r\n' + marker)
        except (OSError, EOFError): pass

class Udp(socketserver.BaseRequestHandler):
    def handle(self):
        data, sock = self.request
        outlet = next((v for v in OUTLETS.values() if v[0] == self.server.server_address[1]), None)
        if outlet:
            kind = data[3]
            offset = 10 if kind == 1 else 22 if kind == 4 else 7 + data[4]
            events.append({'command': 'udp', 'bytes': len(data)})
            sock.sendto(data[:offset] + b'FLOWAY_UDP_VIA_SOCKS' + outlet[1], self.client_address)
        else: sock.sendto(b'FLOWAY_UDP_DIRECT', self.client_address)

def ui_nodes():
    adb('shell', 'uiautomator', 'dump', '/sdcard/floway-vpn-ui.xml', check=False)
    raw = adb('shell', 'cat', '/sdcard/floway-vpn-ui.xml', check=False)
    try: return list(ET.fromstring(raw).iter('node'))
    except ET.ParseError: return []

def click(node):
    x1, y1, x2, y2 = map(int, re.findall(r'\d+', node.attrib['bounds']))
    adb('shell', 'input', 'tap', str((x1+x2)//2), str((y1+y2)//2))

def permission(action):
    deadline = time.monotonic() + 25
    while time.monotonic() < deadline:
        nodes = ui_nodes()
        candidates = [n for n in nodes if 'vpndialogs' in n.attrib.get('package', '')]
        if candidates:
            if action == 'permission-visible': return {'visible': True}
            button = next((n for n in candidates if n.attrib.get('resource-id') ==
                          ('android:id/button1' if action == 'allow' else 'android:id/button2')), None)
            if button is not None:
                click(button); return {'clicked': action}
        time.sleep(.2)
    raise TimeoutError('VPN permission dialog not found: ' + action)

def probe(request):
    adb('shell', 'am', 'force-stop', PROBE)
    adb('shell', 'am', 'start', '-n', PROBE + '/.ProbeActivity', '--es', 'id', request['id'],
        '--ez', 'connected', 'true' if request['action'] == 'connected' else 'false',
        '--ez', 'quick', 'true' if request.get('quick') else 'false',
        '--es', 'host', request.get('host', 'vpn-proof.invalid'))
    deadline = time.monotonic() + 40
    while time.monotonic() < deadline:
        try:
            result = json.loads(adb('shell', 'run-as', PROBE, 'cat', 'files/result.json', check=False))
            if result['id'] == request['id']:
                result['events'] = list(events)
                return result
        except (ValueError, KeyError): pass
        time.sleep(.3)
    raise TimeoutError('Companion timed out')

def wait_held(identifier, phase):
    deadline = time.monotonic() + 30
    while time.monotonic() < deadline:
        try:
            result = json.loads(adb('shell', 'run-as', PROBE, 'cat', 'files/result.json', check=False))
            if result.get('id') == identifier and (result.get('phase') == phase or 'error' in result):
                return {k:v for k,v in result.items() if k != 'id'}
        except ValueError: pass
        time.sleep(.1)
    raise TimeoutError('Persistent connection phase ' + phase)

def reply(request, result):
    value = json.dumps({'id': request['id'], **result}).encode()
    adb('shell', 'run-as', PACKAGE, 'sh', '-c', "'cat > files/android-vpn-result.json'", data=value)

apk = build()
print('Probe built:', apk, flush=True)
if args.build_only: raise SystemExit(0)
adb('install', '-r', str(apk))
servers = []
for port, handler, server_class in [(18081,Tcp,socketserver.ThreadingTCPServer), (18082,Tcp,socketserver.ThreadingTCPServer),
                                    (18083,Udp,socketserver.ThreadingUDPServer), (18084,Udp,socketserver.ThreadingUDPServer),
                                    (18085,Tcp,socketserver.ThreadingTCPServer), (18086,Udp,socketserver.ThreadingUDPServer),
                                    (18087,Tcp,socketserver.ThreadingTCPServer), (18088,Udp,socketserver.ThreadingUDPServer)]:
    server_class.allow_reuse_address = True
    server_class.daemon_threads = True
    server = server_class(('127.0.0.1', port), handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    servers.append(server)
seen = set()
held_id = None
restore_wifi = None
try:
    deadline = time.monotonic() + 900
    while time.monotonic() < deadline:
        try: request = json.loads(adb('shell', 'run-as', PACKAGE, 'cat', 'files/android-vpn-command.json', check=False))
        except ValueError:
            time.sleep(.3); continue
        if request['id'] in seen:
            time.sleep(.2); continue
        seen.add(request['id'])
        action = request['action']
        print('Action:', action, flush=True)
        try:
            if action in ('allow', 'deny', 'permission-visible'): result = permission(action)
            elif action in ('connected', 'disconnected'): result = probe(request)
            elif action in ('hold-udp', 'hold-tcp'):
                held_id = request['id']
                adb('shell', 'am', 'force-stop', PROBE)
                adb('shell', 'run-as', PROBE, 'rm', '-f', 'files/release.txt')
                adb('shell', 'am', 'start', '-n', PROBE + '/.ProbeActivity', '--es', 'id', held_id,
                    '--ez', 'holdUdp' if action == 'hold-udp' else 'holdTcp', 'true')
                result = wait_held(held_id, 'ready')
            elif action in ('release-udp', 'release-tcp'):
                adb('shell', 'run-as', PROBE, 'touch', 'files/release.txt')
                result = wait_held(held_id, 'done')
            elif action == 'network-cycle':
                if restore_wifi is None:
                    restore_wifi = adb('shell', 'settings', 'get', 'global', 'wifi_on').strip() == b'1'
                if not restore_wifi:
                    raise RuntimeError('Network acceptance requires Wi-Fi initially enabled')
                # MuMu routes ADB through its emulated Wi-Fi. Schedule both
                # transitions on-device, acknowledge first, then leave ADB
                # alone until the device has restored its own control channel.
                script = b'sleep 2\nsvc wifi disable\nsleep 8\nsvc wifi enable\n'
                path = '/data/local/tmp/floway-network-cycle.sh'
                adb('shell', 'sh', '-c', "'cat > " + path + "'", data=script)
                reply(request, {'scheduled': True})
                adb('shell', 'sh', '-c', "'nohup sh " + path + " >/dev/null 2>&1 </dev/null &'", timeout=5)
                time.sleep(14)
                adb('connect', args.serial, check=False, timeout=8)
                continue
            elif action == 'revoke':
                # Changing app-ops affects the next prepare() but does not
                # reliably invoke onRevoke for an already running VPN.
                adb('shell', 'am', 'start', '-a', 'android.settings.VPN_SETTINGS')
                limit = time.monotonic() + 25
                while time.monotonic() < limit:
                    nodes = ui_nodes()
                    disconnect = next((n for n in nodes if n.attrib.get('text') in ('断开连接', '断开', 'Disconnect', 'DISCONNECT')), None)
                    if disconnect is not None: click(disconnect); break
                    floway = next((n for n in nodes if n.attrib.get('text') == 'Floway'), None)
                    if floway is not None: click(floway)
                else:
                    (OUT / 'revoke-ui.json').write_text(json.dumps([n.attrib for n in nodes], ensure_ascii=False), encoding='utf-8')
                    raise TimeoutError('System VPN disconnect control not found')
                adb('shell', 'am', 'start', '-n', PACKAGE + '/.MainActivity')
                result = {'revokedFromSystemSettings': True}
            elif action == 'reset-permission':
                adb('shell', 'cmd', 'appops', 'set', PACKAGE, 'ACTIVATE_VPN', 'deny')
                time.sleep(.8)  # netd/app-ops revocation is asynchronous
                adb('shell', 'cmd', 'appops', 'set', PACKAGE, 'ACTIVATE_VPN', 'default')
                time.sleep(.4)
                result = {'reset': True}
            elif action == 'notification-stop':
                adb('shell', 'cmd', 'statusbar', 'expand-notifications')
                limit = time.monotonic() + 25
                clicked = False
                while time.monotonic() < limit:
                    nodes = ui_nodes()
                    stop = next((n for n in nodes if n.attrib.get('text') == '停止'), None)
                    if stop is not None: click(stop); clicked = True; break
                    # A manual click may beat automation; verify the actual
                    # service termination and record it separately.
                    if 'ProxyService' not in adb('shell', 'dumpsys', 'activity', 'services', PACKAGE).decode(): break
                    if not any('systemui' in n.attrib.get('package', '') for n in nodes):
                        adb('shell', 'cmd', 'statusbar', 'expand-notifications')
                    else:
                        row = next((n for n in nodes if 'expandableNotificationRow' in n.attrib.get('resource-id', '') and
                                    any('Floway' in c.attrib.get('text', '') for c in n.iter('node'))), None)
                        if row is not None:
                            expand = next((n for n in row.iter('node') if n.attrib.get('resource-id', '').endswith('/expand_button')), None)
                            if expand is not None: click(expand)
                else: raise TimeoutError('Stop notification action not found')
                adb('shell', 'cmd', 'statusbar', 'collapse')
                result = {'notificationButtonClicked': clicked, 'stoppedExternally': not clicked}
            elif action == 'inspect':
                pid = adb('shell', 'pidof', PACKAGE).decode().strip()
                fd = adb('shell', 'run-as', PACKAGE, 'ls', '-l', '/proc/' + pid + '/fd', check=False).decode()
                result = {'tunFds': fd.count('/dev/tun'), 'fdCount': len(fd.splitlines()),
                          'service': 'ProxyService' in adb('shell', 'dumpsys', 'activity', 'services', PACKAGE).decode()}
            elif action == 'done': reply(request, {'done': True}); break
            else: raise ValueError(action)
            (OUT / (request['id'] + '.json')).write_text(json.dumps(result, indent=2), encoding='utf-8')
            reply(request, result)
        except Exception as error:
            print(repr(error), flush=True)
            reply(request, {'error': str(error)})
finally:
    if restore_wifi is not None:
        adb('shell', 'svc', 'wifi', 'enable' if restore_wifi else 'disable', check=False)
        adb('shell', 'rm', '-f', '/data/local/tmp/floway-network-cycle.sh', check=False)
    for server in servers: server.shutdown(); server.server_close()
    adb('shell', 'am', 'force-stop', PROBE, check=False)
    adb('shell', 'rm', '-f', '/sdcard/floway-vpn-ui.xml', check=False)
