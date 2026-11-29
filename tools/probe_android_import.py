"""Drive only the subscription acceptance test's Android document picker."""
import argparse
import json
import re
import subprocess
import time
import xml.etree.ElementTree as ET
from pathlib import Path

parser = argparse.ArgumentParser()
parser.add_argument('--serial', default='127.0.0.1:5555')
args = parser.parse_args()
package = 'io.flvpcore.app'
marker = 'files/android-import-picker.json'
artifacts = Path(__file__).resolve().parent.parent / '.artifacts'
artifacts.mkdir(exist_ok=True)
remote = '/sdcard/Download/floway-acceptance-fixture.yaml'
local = artifacts / 'android-import-fixture.yaml'

def adb(*command, check=True):
    return subprocess.run(['adb', '-s', args.serial, *command], capture_output=True, check=check).stdout

def nodes():
    adb('shell', 'uiautomator', 'dump', '/sdcard/floway-import-ui.xml', check=False)
    raw = adb('shell', 'cat', '/sdcard/floway-import-ui.xml', check=False)
    try:
        return list(ET.fromstring(raw).iter('node')), raw
    except ET.ParseError:
        return [], raw

def tap(node):
    bounds = list(map(int, re.findall(r'\d+', node.attrib['bounds'])))
    adb('shell', 'input', 'tap', str((bounds[0] + bounds[2]) // 2), str((bounds[1] + bounds[3]) // 2))

completed = []
try:
    deadline = time.monotonic() + 240
    while len(completed) < 2 and time.monotonic() < deadline:
        raw = adb('shell', 'run-as', package, 'cat', marker, check=False)
        try:
            action = json.loads(raw)['action']
        except (ValueError, KeyError):
            time.sleep(.5)
            continue
        if action not in ('cancel', 'select'):
            raise RuntimeError('Unknown test picker action')
        if action == 'select':
            local.write_bytes(adb('shell', 'run-as', package, 'cat', 'files/android-import-fixture.yaml'))
            adb('push', str(local), remote)
        picker_deadline = time.monotonic() + 20
        while time.monotonic() < picker_deadline:
            items, raw_ui = nodes()
            if not any('documentsui' in n.attrib.get('package', '') for n in items):
                time.sleep(.25)
                continue
            (artifacts / f'android-picker-{action}.xml').write_bytes(raw_ui)
            if action == 'cancel':
                adb('shell', 'input', 'keyevent', 'KEYCODE_BACK')
                break
            file = next((n for n in items if n.attrib.get('text') == 'floway-acceptance-fixture.yaml'), None)
            if file is not None:
                tap(file)
                break
            downloads = next((n for n in items if n.attrib.get('text') in ('Downloads', '下载')), None)
            if downloads is not None:
                tap(downloads)
                continue
            menu = next((n for n in items if n.attrib.get('content-desc') in ('Show roots', '显示根目录', '显示根文件夹')), None)
            if menu is not None:
                tap(menu)
                continue
            raise RuntimeError('Cannot locate test file or Downloads in Android document picker')
        else:
            raise TimeoutError('Android document picker did not open')
        adb('shell', 'run-as', package, 'rm', marker)
        completed.append(action)
        print(f'Android picker {action}: completed', flush=True)
    if len(completed) != 2:
        raise TimeoutError('Test did not request both document picker operations')
finally:
    adb('shell', 'rm', '-f', remote, '/sdcard/floway-import-ui.xml', check=False)
    local.unlink(missing_ok=True)
    (artifacts / 'android-picker-result.json').write_text(json.dumps(completed), encoding='utf-8')
