"""Memory and processor use of other processes, from macOS libproc."""
import ctypes as C
import threading, time

FIELDS = ['user', 'system', 'pkg_wake', 'interrupt_wake', 'pageins', 'wired', 'rss', 'footprint', 'start', 'exit', 'child_user', 'child_system', 'child_pkg', 'child_interrupt',
          'child_pageins', 'child_elapsed', 'disk_read', 'disk_write', 'qos_default', 'qos_maintenance', 'qos_background', 'qos_utility', 'qos_legacy', 'qos_initiated',
          'qos_interactive', 'billed_system', 'serviced_system', 'logical_write', 'peak_footprint', 'instructions', 'cycles', 'billed_energy', 'serviced_energy', 'interval_peak', 'runnable']


class Usage(C.Structure):
    _fields_ = [('uuid', C.c_ubyte * 16)] + [(name, C.c_uint64) for name in FIELDS]


class Timebase(C.Structure):
    _fields_ = [('numer', C.c_uint32), ('denom', C.c_uint32)]


timebase = Timebase()
C.CDLL('/usr/lib/libSystem.B.dylib').mach_timebase_info(C.byref(timebase))
lib = C.CDLL('/usr/lib/libproc.dylib')
lib.proc_pid_rusage.argtypes = [C.c_int, C.c_int, C.c_void_p]


def usage(pid):
    now = Usage()
    if lib.proc_pid_rusage(pid, 4, C.byref(now)):
        raise ProcessLookupError(pid)
    return dict(rss=now.rss, footprint=now.footprint, peak_footprint=now.peak_footprint, cpu_ns=int((now.user + now.system) * timebase.numer / timebase.denom))


class Sample:
    """Samples one process every 20 ms in the background."""
    def __init__(self, pid):
        self.pid, self.rows, self.phase, self.done = pid, [], 'startup', False
        self.thread = threading.Thread(target=self.work, daemon=True)
        self.thread.start()

    def work(self):
        while not self.done:
            try:
                self.rows.append(dict(t=time.monotonic(), phase=self.phase, **usage(self.pid)))
            except ProcessLookupError:
                break
            time.sleep(.02)

    def stage(self, name, operation):
        self.phase, before, start = name, usage(self.pid), time.monotonic()
        value = operation()
        elapsed, after = time.monotonic() - start, usage(self.pid)
        cpu = (after['cpu_ns'] - before['cpu_ns']) / 1e9
        return dict(wall_s=elapsed, cpu_s=cpu, cpu_percent=cpu / elapsed * 100, **after), value

    def finish(self):
        self.done = True
        self.thread.join()
