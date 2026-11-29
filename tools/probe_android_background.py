"""Companion to android_runtime_test.dart's FLOWAY_BACKGROUND_PROBE mode.

Only the selected test app is backgrounded. Uses an allocated ADB forward,
removes it afterwards, and restores the app to the foreground.
"""
import argparse
import json
from pathlib import Path
import socket
import subprocess
import time

parser = argparse.ArgumentParser()
parser.add_argument('--serial', required=True)
args = parser.parse_args()
package = 'io.flvpcore.app'

def adb(*arguments, check=True):
    return subprocess.run(['adb', '-s', args.serial, *arguments], capture_output=True,
                          check=check, timeout=15).stdout.decode('utf-8', errors='replace').strip()

deadline = time.monotonic() + 120
data = None
while time.monotonic() < deadline:
    raw = adb('exec-out', 'run-as', package, 'cat', 'files/android-background-ready.json', check=False)
    if raw.startswith('{'):
        data = json.loads(raw)
        break
    time.sleep(0.5)
if data is None:
    raise SystemExit('No integration test background marker appeared')

forward = None
backgrounded = False
try:
    forward = int(adb('forward', 'tcp:0', f'tcp:{int(data["port"])}'))
    adb('shell', 'input', 'keyevent', 'KEYCODE_HOME')
    backgrounded = True
    time.sleep(2)
    services = adb('shell', 'dumpsys', 'activity', 'services', package)
    assert 'isForeground=true' in services, 'Foreground proxy service is not active'
    with socket.create_connection(('127.0.0.1', forward), timeout=6) as stream:
        authority = f'127.0.0.1:{int(data["originPort"])}'
        stream.sendall(f'GET http://{authority}/background HTTP/1.1\r\nHost: {authority}\r\nConnection: close\r\n\r\n'.encode())
        chunks = []
        while block := stream.recv(65536):
            chunks.append(block)
    assert b'FLOWAY_ANDROID_DIRECT_OK' in b''.join(chunks), 'Background forwarding failed'
    result = {'serial': args.serial, 'foregroundService': True, 'forwardingWhileBackgrounded': True}
    output = Path('.artifacts/android-background-probe.json')
    output.parent.mkdir(exist_ok=True)
    output.write_text(json.dumps(result, indent=2), encoding='utf-8')
    adb('shell', 'am', 'start', '-n', f'{package}/.MainActivity')
    adb('shell', 'run-as', package, 'touch', 'files/android-background-done')
    print(json.dumps(result), flush=True)
finally:
    if forward is not None:
        adb('forward', '--remove', f'tcp:{forward}', check=False)
    if backgrounded:
        adb('shell', 'am', 'start', '-n', f'{package}/.MainActivity', check=False)
