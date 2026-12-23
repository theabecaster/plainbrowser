#!/usr/bin/env python3
"""Prints the free space of the phone wired to this Mac, in whole MB: scripts/lib/phone-free.py <device id>

devicectl gives a phone's size, not its free space, so this asks Apple's MobileDevice library, as
Finder does. It only reads. Exit 1 and no number when the phone does not answer within 10 s."""
import ctypes
import os
import sys

cf = ctypes.CDLL("/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation")
P = ctypes.c_void_p


def function(library, name, result, *arguments):
    f = getattr(library, name)
    f.restype, f.argtypes = result, arguments
    return f


text = function(cf, "CFStringCreateWithCString", P, P, ctypes.c_char_p, ctypes.c_uint32)
read_text = function(cf, "CFStringGetCString", ctypes.c_bool, P, ctypes.c_char_p, ctypes.c_long, ctypes.c_uint32)
type_of = function(cf, "CFGetTypeID", ctypes.c_ulong, P)
number_type = function(cf, "CFNumberGetTypeID", ctypes.c_ulong)
read_number = function(cf, "CFNumberGetValue", ctypes.c_bool, P, ctypes.c_long, P)
run = function(cf, "CFRunLoopRunInMode", ctypes.c_int32, P, ctypes.c_double, ctypes.c_bool)
UTF8, SINT64 = 0x08000100, 4


class Event(ctypes.Structure):
    _fields_ = [("device", P), ("kind", ctypes.c_uint32)]


Callback = ctypes.CFUNCTYPE(None, ctypes.POINTER(Event), P)


def main():
    if len(sys.argv) != 2:
        sys.exit("usage: scripts/lib/phone-free.py <device id>")
    md = ctypes.CDLL("/System/Library/PrivateFrameworks/MobileDevice.framework/MobileDevice")
    name = function(md, "AMDeviceCopyDeviceIdentifier", P, P)
    connect, paired, validate, start = (
        function(md, "AMDevice" + n, ctypes.c_int, P) for n in ("Connect", "IsPaired", "ValidatePairing", "StartSession"))
    value = function(md, "AMDeviceCopyValue", P, P, P, P)

    def came(event, _):
        device, kind = event.contents.device, event.contents.kind
        buffer = ctypes.create_string_buffer(128)
        if kind != 1 or not read_text(name(device), buffer, 128, UTF8) or buffer.value.decode() != sys.argv[1]:
            return
        if connect(device) or not paired(device) or validate(device) or start(device):
            return
        free = value(device, text(None, b"com.apple.disk_usage", UTF8), text(None, b"AmountDataAvailable", UTF8))
        size = ctypes.c_int64()
        if free and type_of(free) == number_type() and read_number(free, SINT64, ctypes.byref(size)):
            print(size.value // 1_000_000, flush=True)
            os._exit(0)  # The session ends with the process.

    callback, token = Callback(came), P()
    subscribe = function(md, "AMDeviceNotificationSubscribe", ctypes.c_int, Callback, ctypes.c_uint, ctypes.c_uint, P, P)
    subscribe(callback, 0, 0, None, ctypes.byref(token))
    run(P.in_dll(cf, "kCFRunLoopDefaultMode"), 10, False)
    sys.exit(1)


main()
