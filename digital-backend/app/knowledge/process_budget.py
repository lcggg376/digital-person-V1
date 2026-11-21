"""Set the parser's OS memory budget before reading untrusted files."""

import ctypes as c
import os
from ctypes import wintypes as w

_handles = []


class _BasicLimitInformation(c.Structure):
    _fields_ = [
        ("ProcessTime", c.c_int64),
        ("JobTime", c.c_int64),
        ("Flags", w.DWORD),
        ("MinWorkingSet", c.c_size_t),
        ("MaxWorkingSet", c.c_size_t),
        ("ActiveProcesses", w.DWORD),
        ("Affinity", c.c_size_t),
        ("Priority", w.DWORD),
        ("Scheduling", w.DWORD),
    ]


class _ExtendedLimitInformation(c.Structure):
    _fields_ = [
        ("Basic", _BasicLimitInformation),
        ("IO", c.c_uint64 * 6),
        ("ProcessMemory", c.c_size_t),
        ("JobMemory", c.c_size_t),
        ("PeakProcessMemory", c.c_size_t),
        ("PeakJobMemory", c.c_size_t),
    ]


def _job_kernel():
    kernel = c.WinDLL("kernel32", use_last_error=True)
    kernel.CreateJobObjectW.restype = w.HANDLE
    kernel.GetCurrentProcess.restype = w.HANDLE
    kernel.SetInformationJobObject.argtypes = [w.HANDLE, c.c_int, c.c_void_p, w.DWORD]
    kernel.AssignProcessToJobObject.argtypes = [w.HANDLE, w.HANDLE]
    kernel.CloseHandle.argtypes = [w.HANDLE]
    return kernel


def terminate_with_parent(process):
    """Windows closes this non-inherited handle on Worker exit, killing its child."""
    if os.name != "nt":
        return lambda: None
    kernel = _job_kernel()
    handle = kernel.CreateJobObjectW(None, None)
    limits = _ExtendedLimitInformation()
    limits.Basic.Flags = 0x2000  # JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE
    if (
        not handle
        or not kernel.SetInformationJobObject(handle, 9, c.byref(limits), c.sizeof(limits))
        or not kernel.AssignProcessToJobObject(handle, int(process._handle))
    ):
        if handle:
            kernel.CloseHandle(handle)
        process.kill()
        process.wait(timeout=5)
        raise OSError("Unable to bind child lifetime to Worker")
    return lambda: kernel.CloseHandle(handle)


def limit_memory(size: int):
    if os.name != "nt":
        import resource

        resource.setrlimit(resource.RLIMIT_AS, (size, size))
        return
    kernel = _job_kernel()
    job = kernel.CreateJobObjectW(None, None)
    limits = _ExtendedLimitInformation()
    limits.Basic.Flags = 0x100  # JOB_OBJECT_LIMIT_PROCESS_MEMORY
    limits.ProcessMemory = size
    if (
        not job
        or not kernel.SetInformationJobObject(job, 9, c.byref(limits), c.sizeof(limits))
        or not kernel.AssignProcessToJobObject(job, kernel.GetCurrentProcess())
    ):
        if job:
            kernel.CloseHandle(job)
        raise OSError("Unable to enforce parser memory budget")
    _handles.append(job)
