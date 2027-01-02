#!/usr/bin/python3
"""Stand-in for qubesd with enough for Qubes' own app menu: dom0 alone, without features, events that never come."""
import os, socketserver, time
LABELS = {'red': '0xcc0000', 'orange': '0xf57900', 'yellow': '0xedd400', 'green': '0x73d216', 'gray': '0x555753', 'blue': '0x3465a4', 'purple': '0x75507b', 'black': '0x000000'}
PROPS = {'keyboard_layout': 'type=str us++', 'label': 'type=label black', 'icon': 'type=str adminvm-black', 'default_template': 'type=vm ', 'management_dispvm': 'type=vm ', 'default_dispvm': 'type=vm ', 'updatevm': 'type=vm ', 'clockvm': 'type=vm '}
class Call(socketserver.StreamRequestHandler):
    def handle(self):
        head, _, payload = self.rfile.read().partition(b'\0')
        words = head.decode().split(' '); method, _, arg = next((w for w in words if w.startswith('admin.')), '').partition('+')
        out, exc = None, 'QubesException'
        if method == 'admin.Events':
            self.wfile.write(b'1\0\0connection-established\0\0'); self.wfile.flush(); time.sleep(36000); return
        if method == 'admin.vm.List': out = 'dom0 class=AdminVM state=Running\n'
        elif method == 'admin.label.List': out = ''.join(x + '\n' for x in LABELS)
        elif method == 'admin.label.Get' and arg in LABELS: out = LABELS[arg]
        elif method == 'admin.label.Index' and arg in LABELS: out = str(list(LABELS).index(arg) + 1)
        elif method in ('admin.vm.property.Get', 'admin.property.Get') and arg in PROPS: out = 'default=False ' + PROPS[arg]
        elif method == 'admin.vm.feature.List': out = ''
        elif method.startswith('admin.vm.feature.'): exc = 'QubesFeatureNotFoundError'
        elif method.startswith(('admin.vm.property.', 'admin.property.')): exc = 'QubesNoSuchPropertyError'
        if out is None:
            with open('/run/qubesd-unknown', 'a') as f: f.write(head.decode() + '\n')
        self.wfile.write(b'0\0' + out.encode() if out is not None else b'2\0' + exc.encode() + b'\0\0not in the stand-in\0')
path = '/run/qubesd.sock'
if os.path.exists(path): os.unlink(path)
with socketserver.ThreadingUnixStreamServer(path, Call) as s:
    os.chmod(path, 0o666); s.serve_forever()
