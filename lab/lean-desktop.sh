#!/bin/bash
# lean-desktop.sh, for dom0: keeps dom0's memory from filling up again
#   qvm-run -p work 'cat /tmp/lean-desktop.sh' > ~/lq-trial/lean-desktop.sh ; bash ~/lq-trial/lean-desktop.sh
#   bash ~/lq-trial/lean-desktop.sh back       everything as it was
# 1. Qubes' own app menu no longer starts with the desktop, for this user only. It stays installed, and its button still opens it.
# 2. The CDE panel gets the version of four files that keeps its menus' icons small, and starts anew. An unknown panel is left alone.
# 3. The permission service (polkitd), which never frees about 2 kB per question, starts anew once a day.
# 4. For one day a small helper counts who asks it: names of programs and numbers only. It ends by itself.
# No package is installed or removed, no qube and no window of a qube is touched.
# What it says goes to lean-desktop.txt beside it, and to work's /tmp/lean-desktop.txt; the count to who-asks-polkit.txt in both.
set -uo pipefail
export LC_ALL=C.UTF-8
SRC=${SRC:-work} COUNT=${COUNT:-86400} EVERY=${EVERY:-3600} FRESH=${FRESH:-1d}
ME=$(id -un) DIR=$HOME/lq-trial ; OUT=$DIR/lean-desktop.txt WHO=$DIR/who-asks-polkit.txt
MENU=$HOME/.config/autostart/qubes-app-menu.desktop SYSMENU=/etc/xdg/autostart/qubes-app-menu.desktop
THEME=$HOME/.themes/cdetheme KEEP=$HOME/.local/share/cde-qubes/before-lean-desktop
DROP=/etc/systemd/system/polkit.service.d/50-fresh-every-day.conf COUNTER=who-asks-polkit
MARK='# made by lean-desktop.sh; its "back" removes it'
say() { echo "== $*"; }
bad() { echo "  BAD: $*"; FAILED=1; }
FAILED=0
mem() { awk '/^(MemAvailable|SwapFree):/ {printf "%s %d MB  ", $1, $2 / 1024} END {print ""}' /proc/meminfo; }
menu_pids() { pgrep -u "$(id -u)" -x qubes-app-menu; }
panel_pid() { pgrep -u "$(id -u)" -f "^[^ ]*python3[^ ]* $THEME/scripts/cdepanel\.py" | head -1; }
wait_gone() { for _ in $(seq "$1"); do "${@:2}" > /dev/null || return 0; sleep 1; done; return 1; }

menu_off() {
    say "Qubes' own app menu"
    if [ ! -e "$SYSMENU" ]; then echo "  nothing starts it with the desktop here, left alone"; return; fi
    if [ -e "$MENU" ] && ! grep -qxF "$MARK" "$MENU"; then echo "  there is already a file of your own, $MENU, left alone"; return; fi
    mkdir -p "${MENU%/*}"
    printf '%s\n' '[Desktop Entry]' "$MARK" 'Type=Application' 'Name=Qubes Application Menu' 'Hidden=true' > "$MENU"
    systemctl --user stop qubes-app-menu.service 2>/dev/null
    menu_pids > /dev/null && { kill $(menu_pids); wait_gone 10 menu_pids || kill -9 $(menu_pids); wait_gone 5 menu_pids; }
    if menu_pids > /dev/null; then bad "it is still running"; else echo "  stopped, and it stays away after the next login. Its button or Menu Settings still work"; fi
}
menu_back() {
    say "Qubes' own app menu"
    if grep -qsxF "$MARK" "$MENU"; then rm -- "$MENU"; else echo "  nothing of ours there"; return; fi
    menu_pids > /dev/null || systemctl --user start qubes-app-menu.service; sleep 3
    if menu_pids > /dev/null; then echo "  runs again, and starts with the desktop"; else bad "it did not start; it comes back at the next login"; fi
}

panel_files() {   # look: 0 = would fit, 3 = is corrected already, 4 = unknown. put, back.
    python3 -I - "$1" "$THEME/scripts" "$KEEP" <<'PY'
import hashlib, os, re, shutil, sys
what, d, keep = sys.argv[1:]
DIFF = r'''
--- a/scripts/Drawer.py
+++ b/scripts/Drawer.py
@@ -775,8 +775,13 @@ class DrawerEntry1(DrawerEntryBase):
     def _qmenus(self):
         if self._qmenu is None: return []
         return [self._qmenu]+self._qmenu.findChildren(QtWidgets.QMenu)
+    def _dropMenu(self):
+        # the last menu is made anew at every opening: free it first, not after the next one is built
+        old,self._qmenu=self._qmenu,None
+        if old is not None: old.deleteLater()
     def openQubesMenu(self):
         if self._qmenu is not None and self._qmenu.isVisible(): return
+        self._dropMenu()
         import QubesMenu as QM
         try:
             apps=QM.load_desktop_files()
@@ -832,6 +837,7 @@ class DrawerEntry1(DrawerEntryBase):
         except Exception as ex:
             print('window list: '+repr(ex)); return
         if not wins: return
+        self._dropMenu()
         import QubesMenu as QM
         menu=QM.DragMenu()
         for w in wins: WT.add_window_action(menu,w,e.vm if e is not None else None)
--- a/scripts/PanelStrip.py
+++ b/scripts/PanelStrip.py
@@ -127,15 +127,18 @@ class PanelStrip(QtWidgets.QWidget):
         """Reserve the strip (not the bump) at the bottom of the screen."""
         try:
             from Xlib import display, Xatom
-            d = display.Display()
+            # one connection for good: a new one each time the panel folds grew its memory
+            d = self._xd = getattr(self, '_xd', None) or display.Display()
             w = d.create_resource_object('window', int(self.winId()))
             g = self.geometry()
             w.change_property(d.intern_atom('_NET_WM_STRUT_PARTIAL'), Xatom.CARDINAL, 32,
                               [0, 0, 0, self.STRIP, 0, 0, 0, 0, 0, 0, g.x(), g.x() + g.width() - 1])
             w.change_property(d.intern_atom('_NET_WM_STRUT'), Xatom.CARDINAL, 32, [0, 0, 0, self.STRIP])
-            d.flush()
-            d.close()
+            d.sync()
+            while d.pending_events():       # nothing stays queued on it
+                d.next_event()
         except Exception as e:
+            self._xd = None
             print('panel strip: strut: ' + repr(e))
 
     def leftButton(self):
--- a/scripts/QubesMenu.py
+++ b/scripts/QubesMenu.py
@@ -286,10 +286,43 @@ def icon(name, desktop=None):
     if not name:
         return QtGui.QIcon()
     if os.path.isabs(name):
-        return QtGui.QIcon(name)
+        return file_icon(name)
     return QtGui.QIcon.fromTheme(name)
 
 
+_file_icons = {}        # path -> ((the file's time and size, menu icon sizes), QIcon)
+
+
+def menu_icon_sizes():
+    """The sizes in screen pixels at which menus draw icons (ours have the Windows style)."""
+    app = QtWidgets.QApplication.instance()
+    styles = [s for s in (QtWidgets.QStyleFactory.create("Windows"), app.style()) if s is not None]
+    return sorted({max(1, round(s.pixelMetric(QtWidgets.QStyle.PM_SmallIconSize) * app.devicePixelRatio())) for s in styles})
+
+
+def file_icon(path):
+    """The icon in this file, kept only as large as a menu draws it. A QIcon made from the
+    file's name keeps the whole picture: a qube's program icons are 128x128 (64 kB each),
+    and a Qubes menu has one for each program of each qube. Loaded once per file."""
+    try:
+        st = os.stat(path)
+    except OSError:
+        return QtGui.QIcon()
+    sizes = menu_icon_sizes()
+    key = (st.st_mtime_ns, st.st_size, sizes)
+    if path not in _file_icons or _file_icons[path][0] != key:
+        img = QtGui.QImage(path)
+        if img.isNull() or path.lower().endswith((".svg", ".svgz")):
+            return QtGui.QIcon(path)        # drawn at any size, nothing to gain
+        ic = QtGui.QIcon()
+        for s in sizes:
+            small = img if max(img.width(), img.height()) <= s else \
+                img.scaled(s, s, QtCore.Qt.KeepAspectRatio, QtCore.Qt.SmoothTransformation)
+            ic.addPixmap(QtGui.QPixmap.fromImage(small))
+        _file_icons[path] = (key, ic)
+    return _file_icons[path][1]
+
+
 DRAWERS = os.path.expanduser("~/.config/CdePanel/drawers")
 
 
--- a/scripts/cdepanel.py
+++ b/scripts/cdepanel.py
@@ -1252,6 +1252,7 @@ class CdePanel(QtWidgets.QWidget):
             done()
         anim.finished.connect(fin)
         self._foldanim=anim
+        anim.finished.connect(anim.deleteLater)     # else every fold leaves its animation behind
         anim.start()
 
     def _finishFold(self):
'''
KNOWN = '''
0af1f7a75cf800985f16167eb65cb96629cd10a3dbf2a6a567cb5da5e66ffeca PanelStrip.py
0b721f0664443bc18f512a11755700e4d4db3cb34c079f8e9b1859e743059dec Drawer.py
0d0bfeb9170cb677be0d1022c6acf01d7112b860a53160362a635af081b9dd6d QubesMenu.py
20308a00696e224433f08a4c13aaf15f6ccdf598f01f7bdbb03a0e4833b99db0 Drawer.py
278eaee338a90db1cd515736d8cb50afd3cb2ca7d8a073cb049f6717fd5429d4 cdepanel.py
28dd449c125dcaed9e1d870adf0f16ea073e118c7f92fe32f58722f5f2ccee63 Drawer.py
336dadbc5908a6ccfffd454fec9882ca8ce59d09fba7b31640bc44efbc736729 cdepanel.py
3e619c1dfa73eab97f1963917439ab743e490a30ce11477c2b5d9c4b92ff2f4d cdepanel.py
42d81d4e5cf587a314853974dc3f93978538af4eae3b4d8b6e2f19b14a71d654 QubesMenu.py
52a89504052e1ae24eb676d7635f30654fbb92f57aee191e1a755cab8754b379 QubesMenu.py
732432562b74fed44f33e535ae35ccd2643d1ee38b55803135643dfebe4854b0 cdepanel.py
77ffec5d96d2340ce35ccf5564d3fac4c5a1d0794fc8a82ecb7e345cf5d633e7 Drawer.py
8cde337384be26f2eb929a49abc5c3eb37d5cd577ab0c0f7521c47c8e1f0d638 cdepanel.py
8d69e0bd3eec7d5154a35af3c2717b36c2efc58e4fb685a0d431dec07a3c7f00 Drawer.py
94e74e8ee8ba9aaa25c055a2cea345c8230a51e8fcb93da05e195e2d1b2f153f cdepanel.py
9f9ccf6f830527f5bff2a60c3ab75bd38776a8655b2119a73d547224541fae28 PanelStrip.py
a568686ba3645fc09d5f648f17f460c58af3ca0fc65d5b610b17ce17f2bb9487 cdepanel.py
b9e24436e1e954553a5cc8dd86dc40319a912ca65d2cdbd8148ed2a80914b619 cdepanel.py
c31e7906eb0fc59bceb7426596dada99f3b3fb1bc6c6f9746fd85abc3e090306 cdepanel.py
c6eb3281d65190a933c4c52c9208261d1ba73da497ae500baf3bd54e217861b1 QubesMenu.py
d78df64ad2abbe37ee81ea6871584ba0f47a486b47b842d25ea48565db5c63fe cdepanel.py
dce84d3ee5a259ca1fbd9972975212a6bfa1fe33db4c610f6bf2d58846887923 QubesMenu.py
eef300c5eab7a22f673936ba187e450301c919431322ce40e9aa5251358b6149 Drawer.py
'''
known = dict(l.split() for l in KNOWN.split('\n') if l)      # sum of a corrected file -> its name
sha = lambda b: hashlib.sha256(b).hexdigest()
files = {}
for part in re.split(r'^--- a/scripts/.*\n', DIFF, flags=re.M)[1:]:
    head, rest = part.split('\n', 1)
    hunks = [[l for l in h.split('\n') if l] for h in re.split(r'^@@ .*\n', rest, flags=re.M)[1:]]
    files[head[len('+++ b/scripts/'):]] = [tuple(''.join(l[1:] + '\n' for l in h if l[0] in s) for s in (' -', ' +')) for h in hunks]
def write(path, data):
    with open(path + '.new', 'wb') as f: f.write(data)
    shutil.copymode(path, path + '.new'); os.replace(path + '.new', path)
now = {}
for n in files:
    try:
        with open(os.path.join(d, n), 'rb') as f: now[n] = f.read()
    except OSError: print('  no %s in it' % n); sys.exit(4)
if what == 'back':
    for n in files:
        if known.get(sha(now[n])) != n: print('  %s has changed since, left alone' % n); continue
        with open(os.path.join(keep, n), 'rb') as f: write(os.path.join(d, n), f.read())
    sys.exit(0)
if all(known.get(sha(now[n])) == n for n in files): sys.exit(3)
new = {}
for n, hunks in files.items():
    t = now[n].decode(); crlf = '\r\n' in t
    for a, b in hunks:
        if crlf: a, b = a.replace('\n', '\r\n'), b.replace('\n', '\r\n')
        if t.count(a) != 1: print('  %s isn\'t a version that I know (%s)' % (n, sha(now[n])[:12])); sys.exit(4)
        t = t.replace(a, b)
    new[n] = t.encode()
    if known.get(sha(new[n])) != n: print('  %s isn\'t a version that I know (%s)' % (n, sha(now[n])[:12])); sys.exit(4)
if what == 'put':
    os.makedirs(keep, exist_ok=True)
    for n in files:
        with open(os.path.join(keep, n), 'wb') as f: f.write(now[n])
    for n in files: write(os.path.join(d, n), new[n])
PY
}
panel_anew() {   # stops the panel and starts it as its installer does
    local p
    pkill -u "$(id -u)" -f "$THEME/scripts/cdepanel\.py"; wait_gone 10 panel_pid || pkill -9 -u "$(id -u)" -f "$THEME/scripts/cdepanel\.py"
    setsid -f sh -c "exec '$THEME/startpanel' > '$HOME/.local/share/cde-qubes/cdepanel.log' 2>&1" < /dev/null
    for _ in $(seq 15); do sleep 1; p=$(panel_pid) && [ -n "$p" ] && break; done; sleep 8
    [ -n "$p" ] && [ "$(panel_pid)" = "$p" ] && ! grep -q Traceback "$HOME/.local/share/cde-qubes/cdepanel.log"
}
panel_new() {
    say "The CDE panel"
    [ -d "$THEME/scripts" ] && [ -x "$THEME/startpanel" ] && [ -d "$HOME/.local/share/cde-qubes" ] || { echo "  isn't installed here"; return; }
    local r was; panel_files look; r=$?; was=$(panel_pid)
    case $r in
        3) echo "  has the correction already"; return ;;
        0) ;;
        *) echo "  left as it is"; return ;;
    esac
    panel_files put || { bad "the files could not be written"; return; }
    [ -n "$was" ] || { echo "  corrected; it wasn't running"; return; }
    if panel_anew; then echo "  corrected and started anew"
    else echo "  did not start well with the correction:"; tail -5 "$HOME/.local/share/cde-qubes/cdepanel.log"; panel_files back; panel_anew; bad "the panel has its files from before again, and $( [ -n "$(panel_pid)" ] && echo runs || echo "doesn't run: $THEME/startpanel")"; fi
}
panel_back() {
    say "The CDE panel"
    [ -d "$KEEP" ] || { echo "  nothing of ours there"; return; }
    local r was; panel_files look > /dev/null; r=$?; was=$(panel_pid)
    [ $r = 3 ] || { echo "  has changed since, left alone"; return; }
    panel_files back || { bad "the files could not be put back; they are in $KEEP"; return; }
    [ -z "$was" ] || panel_anew || bad "the panel did not start: $THEME/startpanel"
    rm -r -- "$KEEP"; echo "  has its files from before"
}

polkit_on() {
    say "The permission service"
    local what; what="$(printf '%s\n' "$MARK" "# polkit 125 never frees about 2 kB of each question; fixed in later versions" '[Service]' "RuntimeMaxSec=$FRESH" 'Restart=always')"
    if sudo mkdir -p "${DROP%/*}" && sudo tee "$DROP" <<< "$what" > /dev/null && sudo systemctl daemon-reload && sudo systemctl restart polkit && sleep 2 && systemctl is-active -q polkit
    then echo "  starts anew once a day from now on"
    else sudo rm -f -- "$DROP"; sudo systemctl daemon-reload; sudo systemctl restart polkit; bad "it did not start with the new setting; taken out again, now $(systemctl is-active polkit)"; fi
}
polkit_back() {
    say "The permission service"
    sudo systemctl stop "$COUNTER" 2>/dev/null
    if [ -e "$DROP" ]; then sudo rm -- "$DROP"; sudo rmdir "${DROP%/*}" 2>/dev/null; sudo systemctl daemon-reload; sudo systemctl restart polkit; echo "  runs without an end again, nobody counts"
    else echo "  nothing of ours there"; fi
}
count_on() {
    say "Who asks it"
    sudo systemctl stop "$COUNTER" 2>/dev/null
    local prog; prog=$(cat <<'PY'
import collections, json, os, subprocess, sys, time
length, every, out, user, qube = int(sys.argv[1]), int(sys.argv[2]), sys.argv[3], sys.argv[4], sys.argv[5]
c, hours, minute, names, start = collections.Counter(), collections.Counter(), collections.Counter(), {}, time.time()
def prog(pid):
    try:
        with open('/proc/%d/cmdline' % int(pid), 'rb') as f: a = f.read().decode('utf-8', 'replace').split('\0')
        n = os.path.basename(a[0].split(' ')[0]) or open('/proc/%d/comm' % int(pid)).read().strip()
        return n + (' ' + os.path.basename(a[1]) if n.startswith(('python', 'bash', 'sh')) and len(a) > 1 else '')
    except (OSError, ValueError, IndexError): return 'a program that has ended'
def conn(s):
    if s not in names:
        if len(names) > 5000: names.clear()
        r = subprocess.run(['busctl', '--system', '--timeout=5', 'call', 'org.freedesktop.DBus', '/', 'org.freedesktop.DBus', 'GetConnectionUnixProcessID', 's', s], capture_output=True, text=True).stdout.split()
        names[s] = prog(r[1]) if len(r) == 2 else 'a program that has ended'
    return names[s]
def size():
    try:
        p = subprocess.run(['pgrep', '-x', 'polkitd'], capture_output=True, text=True).stdout.split()[0]
        with open('/proc/%s/status' % p) as f: return sum(int(l.split()[1]) for l in f if l.startswith(('RssAnon', 'VmSwap')))
    except (OSError, IndexError): return 0
def tell(end):
    t = ['who asks polkitd, from %s to %s%s' % (time.strftime('%F %T', time.localtime(start)), time.strftime('%F %T'), ', the end' if end else ', goes on'),
         '%d questions; the busiest minute had %d; polkitd holds %d kB' % (sum(hours.values()), max(minute.values(), default=0), size())]
    t += ['%7d  %s' % (n, k) for k, n in c.most_common(25)] + ['per hour: ' + ', '.join('%s: %d' % i for i in sorted(hours.items()))]
    s = '\n'.join(t) + '\n'
    with open(out, 'w') as f: f.write(s)
    try: subprocess.run(['runuser', '-u', user, '--', 'qvm-run', '--no-gui', '--no-autostart', '-q', '-p', qube, 'cat > /tmp/who-asks-polkit.txt'], input=s, text=True, timeout=60, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    except (OSError, subprocess.TimeoutExpired): pass
import selectors
m = subprocess.Popen(['busctl', 'monitor', '--system', '--json=short', 'org.freedesktop.PolicyKit1'], stdout=subprocess.PIPE)
os.set_blocking(m.stdout.fileno(), False); sel = selectors.DefaultSelector(); sel.register(m.stdout, selectors.EVENT_READ)
buf, told = b'', time.time(); tell(False)
while time.time() < start + length and m.poll() is None:
    sel.select(min(30, every))
    buf += m.stdout.read() or b''; lines = buf.split(b'\n'); buf = lines.pop()
    for l in lines:
        try: j = json.loads(l)
        except ValueError: continue
        if j.get('type') != 'method_call' or j.get('interface') != 'org.freedesktop.PolicyKit1.Authority': continue
        k = conn(j.get('sender', '?')) + ': ' + j.get('member', '?')
        if j.get('member') == 'CheckAuthorization':
            try:
                (kind, about), act = j['payload']['data'][:2]; v = {a: b['data'] for a, b in about.items()}
                k += ' %s, for %s (%s)' % (act, conn(v['name']) if 'name' in v else prog(v.get('pid', 0)), kind)
            except (KeyError, ValueError, TypeError, IndexError): pass
        c[k] += 1; hours[time.strftime('%d. %H h')] += 1; minute[int(time.time() // 60)] += 1
        if len(c) > 2000: c = collections.Counter(dict(c.most_common(500)))
        if len(minute) > 200: minute = collections.Counter(dict(minute.most_common(5)))
    if time.time() > told + every: told = time.time(); tell(False)
m.terminate(); tell(True)
PY
)
    sudo rm -f -- "$WHO"
    if sudo systemd-run --quiet --collect --unit="$COUNTER" -p MemoryMax=100M -p Nice=10 python3 -I -c "$prog" "$COUNT" "$EVERY" "$WHO" "$ME" "$SRC" && sleep 4 && [ -s "$WHO" ] && systemctl is-active -q "$COUNTER"
    then echo "  is being counted for $((COUNT / 3600)) hours, in $WHO"
    else bad "the counting did not start"; sudo journalctl -u "$COUNTER" -n 5 --no-pager -o cat; fi
    echo "  polkitd's starts in the last three days, and why:"
    sudo journalctl -q --since -3days --no-pager -o short -u polkit 2>/dev/null | grep -E "Started|Stopped|Main process|Killed|killed|Failed|oom" | tail -8 | sed 's/^/    /'
    # Xfce's power manager asks about ten times whenever anything logs in or out
    echo "  logins in the last day, by service and user:"
    sudo journalctl -q --since -1day --no-pager -o cat -g 'session opened for user' 2>/dev/null | sed -nE 's/^pam_[a-z]+\(([^:)]*):session\): session opened for user ([^( ]*).*/\1 \2/p' | sort | uniq -c | sort -rn | head -12 | sed 's/^/    /'
    echo "  new sessions in the last day: $(sudo journalctl -q --since -1day --no-pager -o cat -u systemd-logind -g '^New session' 2>/dev/null | grep -c .)"
}

go() { echo "  $(mem)"; menu_off; panel_new; polkit_on; count_on; echo "  $(mem)"; }
back() { menu_back; panel_back; polkit_back; }

[ "$(id -u)" != 0 ] || { echo "STOPPED: run this as your normal user"; exit 1; }
[ -n "${DISPLAY:-}" ] && [ -z "${WAYLAND_DISPLAY:-}" ] || { echo "STOPPED: run this in a terminal in Xfce"; exit 1; }
case "${1:-go}" in go|back) ;; *) echo "either nothing, or: back"; exit 2 ;; esac
mkdir -p "$DIR"
{ echo "##### lean-desktop.sh ${1:-}, $(date '+%F %T')"; "${1:-go}"; if [ $FAILED = 0 ]; then echo "DONE"; else echo "NOT ALL of it worked, see BAD above"; fi; } 2>&1 | tee "$OUT"
qvm-run --no-gui --no-autostart -q -p "$SRC" 'cat > /tmp/lean-desktop.txt' < "$OUT" > /dev/null 2>&1 || echo "$SRC didn't take the answer: it is in $OUT"
tail -1 "$OUT" | grep -qx DONE
