"""A stand-in for qubesd: enough of the Admin API and its events to run
dom0/gvpool-manager and the installers with the real qubesadmin library.

Start and stop send the events of qubes/vm/qubesvm.py in the same order.
"""
import asyncio
import threading


class Fault(Exception):
    """what a QubesException becomes on the wire"""


# properties a qube can have, with their type and default
DEFAULTS = {
    "label": ("label", "red"), "template": ("vm", ""), "netvm": ("vm", "sys-firewall"), "audiovm": ("vm", "dom0"), "guivm": ("vm", "dom0"),
    "memory": ("int", 400), "maxmem": ("int", 4000), "vcpus": ("int", 2), "virt_mode": ("str", "pvh"),
    "kernel": ("str", "6.12.47-1.fc41"), "kernelopts": ("str", "swiotlb=2048"), "debug": ("bool", False),
    "template_for_dispvms": ("bool", False), "include_in_backups": ("bool", True), "autostart": ("bool", False), "provides_network": ("bool", False),
}


class Qubesd:
    def __init__(self, path, log):
        self.path, self.log = path, log
        self.vms, self.listeners, self.next_xid = {}, set(), 10
        self.boot_time, self.fail_start = 0.05, set()
        self.kernels = lambda: ["6.12.47-1.fc41"]
        self.defaults = dict(DEFAULTS)
        self.server, self.answering = None, 0
        self.add("dom0", klass="AdminVM", state="Running", xid=0)

    def add(self, name, klass="StandaloneVM", state="Halted", xid=-1, tags=(), **features):
        self.vms[name] = {"class": klass, "state": state, "xid": xid, "tags": list(tags), "props": {},
                          "features": {k.replace("_", "-"): v for k, v in features.items()}}

    # qubesadmin blocks while it waits for an answer, so this needs a thread
    # of its own. The three methods below are for other threads.

    def serve(self):
        self.loop = asyncio.new_event_loop()
        self.thread = threading.Thread(target=self.loop.run_forever)
        self.thread.start()
        self.run(self._serve())

    def stop_serving(self):
        self.run(self._stop_serving())
        self.loop.call_soon_threadsafe(self.loop.stop)
        self.thread.join()
        self.loop.close()

    def stop(self, *names):
        """these qubes end by themselves"""
        self.run(self._stop(names))

    def run(self, coroutine):
        asyncio.run_coroutine_threadsafe(coroutine, self.loop).result()

    async def _serve(self):
        self.server = await asyncio.start_unix_server(self.handle, self.path)

    async def _stop_serving(self):
        self.server.close()
        for w in list(self.listeners):
            w.close()
        self.listeners.clear()
        while self.answering:
            await asyncio.sleep(0.01)

    def event(self, vm, event, /, **kwargs):
        fields = ["1", vm, event]
        for k, v in kwargs.items():
            fields += [k, str(v)]
        data = "\0".join(fields).encode() + b"\0\0"
        for w in self.listeners:
            w.write(data)

    async def start(self, name):
        vm = self.vms[name]
        if vm["state"] != "Halted":
            return
        vm["state"] = "Transient"
        self.event(name, "domain-pre-start")
        if name in self.fail_start:
            vm["state"] = "Halted"
            self.event(name, "domain-start-failed", reason="not enough memory")
            raise Fault("not enough memory")
        vm["xid"], self.next_xid = self.next_xid, self.next_xid + 1
        self.event(name, "property-reset:xid", name="xid")
        self.event(name, "domain-spawn")
        await asyncio.sleep(self.boot_time)
        vm["state"] = "Running"
        self.event(name, "domain-start", start_guid=True)

    async def _stop(self, names):
        for name in names:
            vm = self.vms[name]
            vm["state"], vm["xid"] = "Halted", -1
            self.event(name, "domain-stopped")
            self.event(name, "property-reset:xid", name="xid")
            self.event(name, "domain-shutdown")
            if name.startswith("disp"):
                del self.vms[name]

    def property(self, name, prop):
        """(is default, type, value)"""
        vm = self.vms[name]
        fixed = {"xid": ("int", vm["xid"]), "klass": ("str", vm["class"]), "name": ("str", name), "is_preload": ("bool", bool(vm.get("preload")))}
        if prop in fixed:
            return False, *fixed[prop]
        if prop not in self.defaults or (prop == "template" and prop not in vm["props"]):
            raise Fault("no such property: " + prop)
        kind, default = self.defaults[prop]
        return prop not in vm["props"], kind, vm["props"].get(prop, default)

    def answer_property(self, name, prop):
        is_default, kind, value = self.property(name, prop)
        return f"default={is_default} type={kind} {value}"

    def properties(self, name):
        return [p for p in ("xid", "klass", "name", "is_preload", *self.defaults) if p != "template" or p in self.vms[name]["props"]]

    async def call(self, method, arg, dest, payload):
        vm = self.vms.get(dest)
        if not vm:
            raise Fault("no such domain: " + dest)
        text = payload.decode()
        if method == "admin.vm.List":
            return "".join(f"{n} class={v['class']} state={v['state']}\n" for n, v in self.vms.items() if dest in ("dom0", n))
        if method == "admin.vm.CurrentState":
            return f"mem=0 mem_static_max=0 cputime=0 power_state={vm['state']}"
        if method == "admin.vm.Start":
            await self.start(dest)
            return ""
        if method == "admin.vm.Kill":
            if vm["state"] == "Halted":
                raise Fault("not running")
            await self._stop([dest])
            return ""
        if method.startswith("admin.vm.Create."):
            made = dict(f.split("=", 1) for f in text.split())
            if made["name"] in self.vms:
                raise Fault("exists: " + made["name"])
            self.add(made["name"], klass=method.rpartition(".")[2])
            self.vms[made["name"]]["props"] = {"label": made["label"], **({"template": arg} if arg else {})}
            return ""
        if method == "admin.vm.Remove":
            if vm["state"] != "Halted" or any(v["props"].get("template") == dest for v in self.vms.values()):
                raise Fault("in use: " + dest)
            del self.vms[dest]
            return ""
        if method == "admin.vm.property.List":
            return "".join(p + "\n" for p in self.properties(dest))
        if method == "admin.vm.property.Get":
            return self.answer_property(dest, arg)
        if method == "admin.vm.property.GetAll":
            return "".join(f"{p} {self.answer_property(dest, p)}\n" for p in self.properties(dest))
        if method == "admin.vm.property.Set":
            if arg not in self.defaults:
                raise Fault("cannot be set: " + arg)
            if arg == "kernel" and text not in self.kernels():
                raise Fault("no such kernel: " + text)
            if arg == "template_for_dispvms" and text == "False" and any(v["props"].get("template") == dest for v in self.vms.values()):
                raise Fault("has disposables: " + dest)
            vm["props"][arg] = text
            return ""
        if method == "admin.vm.property.Reset":
            vm["props"].pop(arg, None)
            return ""
        if method in ("admin.vm.feature.Get", "admin.vm.feature.CheckWithTemplate"):
            if arg not in vm["features"]:
                raise Fault("feature not set: " + arg)
            return vm["features"][arg]
        if method == "admin.vm.feature.List":
            return "".join(f + "\n" for f in vm["features"])
        if method == "admin.vm.feature.Set":
            needed = "qrexec", "supported-rpc.qubes.WaitForRunningSystem"
            if arg == "preload-dispvm-max" and not all(vm["features"].get(f) for f in needed):
                raise Fault("does not support preloading: " + dest)
            vm["features"][arg] = text
            return ""
        if method == "admin.vm.feature.Remove":
            vm["features"].pop(arg, None)
            return ""
        if method == "admin.vm.tag.Get":
            return "1" if arg in vm["tags"] else "0"
        if method == "admin.vm.tag.List":
            return "".join(t + "\n" for t in vm["tags"])
        if method == "admin.vm.tag.Set":
            vm["tags"].append(arg)
            return ""
        if method == "admin.property.Get" and arg == "default_netvm":
            return f"default=False type=vm {self.default_netvm}"
        if method in ("admin.label.Get", "admin.label.Index"):
            return "0xcc0000" if method.endswith("Get") else "1"
        if method == "admin.label.List":
            return "red\n"
        raise Fault(f"not in this stand-in: {method}+{arg} {dest}")

    async def handle(self, reader, writer):
        header, payload = (await reader.read()).split(b"\0", 1)
        meth_arg, _src, _type, dest = header.decode().split(" ")
        method, _, arg = meth_arg.partition("+")
        self.log.append((method, arg, dest))
        if method == "admin.Events":
            self.listeners.add(writer)
            writer.write(b"1\0\0connection-established\0\0")
            return
        self.answering += 1
        try:
            writer.write(b"0\0" + (await self.call(method, arg, dest, payload)).encode())
        except Fault as e:
            kind = "QubesFeatureNotFoundError" if "feature" in str(e) else "QubesException"
            writer.write(f"2\0{kind}\0\0{e}\0".encode())
        finally:
            self.answering -= 1
            writer.close()
