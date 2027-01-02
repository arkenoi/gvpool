# bench.py N KIND...: asks polkitd N times in each way and says what it keeps (own memory, kB and bytes per question)
import dbus, os, sys, time, glob
def pid(): return next(int(p.split('/')[2]) for p in glob.glob('/proc/[0-9]*/comm') if open(p).read().strip() == 'polkitd')
P = pid()
def own(): return sum(int(l.split()[1]) for l in open('/proc/%d/status' % P) if l.startswith(('RssAnon', 'VmSwap')))
def auth(b): return dbus.Interface(b.get_object('org.freedesktop.PolicyKit1', '/org/freedesktop/PolicyKit1/Authority', introspect=False), 'org.freedesktop.PolicyKit1.Authority')
def start(p=os.getpid()): return int(open('/proc/%d/stat' % p).read().rsplit(')', 1)[1].split()[19])
V = lambda v, t: {'pid': dbus.UInt32, 'start-time': dbus.UInt64, 'uid': dbus.Int32, 'name': dbus.String}[v](t)
def proc(uid): return ('unix-process', dbus.Dictionary({'pid': dbus.UInt32(os.getpid(), variant_level=1), 'start-time': dbus.UInt64(start(), variant_level=1), 'uid': dbus.Int32(uid, variant_level=1)}, signature='sv'))
N = int(sys.argv[1]); act = 'org.freedesktop.policykit.exec'; no = dbus.Dictionary({}, signature='ss')
b = dbus.SystemBus(); a = auth(b)
def ask(a, s):
    try: return a.CheckAuthorization(s, act, no, dbus.UInt32(0), '', timeout=10)
    except dbus.DBusException as e: return e.get_dbus_name()
for kind in sys.argv[2:]:
    def one():
        if kind == 'process': return ask(a, proc(os.getuid()))
        if kind == 'name': return ask(a, ('system-bus-name', dbus.Dictionary({'name': dbus.String(b.get_unique_name(), variant_level=1)}, signature='sv')))
        if kind == 'newconnection':
            c = dbus.bus.BusConnection(os.environ.get('DBUS_SYSTEM_BUS_ADDRESS', 'unix:path=/run/dbus/system_bus_socket')); r = ask(auth(c), ('system-bus-name', dbus.Dictionary({'name': dbus.String(c.get_unique_name(), variant_level=1)}, signature='sv'))); c.close(); return r
        if kind == 'enumerate': return len(a.EnumerateActions('en'))
        if kind == 'connectonly':
            c = dbus.bus.BusConnection(os.environ.get('DBUS_SYSTEM_BUS_ADDRESS', 'unix:path=/run/dbus/system_bus_socket')); c.close(); return 0
    for _ in range(200): r = one()
    m = [own()]; t = time.time()
    for _ in range(4):
        for _ in range(N // 4): one()
        m.append(own())
    print('%-14s %s kB, %7.1f bytes each, %.0f a second, answer %s' % (kind, m, (m[-1] - m[0]) * 1024 / N, N / (time.time() - t), str(r)[:60]), flush=True)
