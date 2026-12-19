"""Read Windows performance counters and publish them over the local network."""

import argparse
import ctypes as ct
from ctypes import wintypes as win
from http.server import BaseHTTPRequestHandler, HTTPServer
from ipaddress import IPv4Address, IPv4Network
import json
import math
import re
import socket
import sys
import threading
import time

from capture import CaptureControls


DEFAULT_PORT = 8765
LOCAL_NETWORKS = tuple(map(IPv4Network, (
    "10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16",
    "169.254.0.0/16", "127.0.0.0/8",
)))
ENGINE = re.compile(r"^pid_\d+_(luid_0x[0-9a-f]+_0x[0-9a-f]+_phys_\d+_eng_\d+)_", re.I)
PDH_MORE_DATA = 0x800007D2
PDH_FMT_DOUBLE = 0x00000200
PDH_VALID_DATA = (0, 1)


def local_ipv4(address):
    address = IPv4Address(address)
    return any(address in network for network in LOCAL_NETWORKS)


def bind_function(library, name, result, *arguments):
    function = getattr(library, name)
    function.argtypes = arguments
    function.restype = result
    return function


class MemoryStatus(ct.Structure):
    _fields_ = [
        ("length", win.DWORD), ("load", win.DWORD),
        ("total_physical", ct.c_uint64), ("available_physical", ct.c_uint64),
        ("total_page_file", ct.c_uint64), ("available_page_file", ct.c_uint64),
        ("total_virtual", ct.c_uint64), ("available_virtual", ct.c_uint64),
        ("available_extended_virtual", ct.c_uint64),
    ]


class SystemCounters:
    def __init__(self):
        kernel = ct.WinDLL("kernel32", use_last_error=True)
        filetime_pointer = ct.POINTER(win.FILETIME)
        self.system_times = bind_function(
            kernel, "GetSystemTimes", win.BOOL, *([filetime_pointer] * 3)
        )
        self.memory_status = bind_function(
            kernel, "GlobalMemoryStatusEx", win.BOOL, ct.POINTER(MemoryStatus)
        )
        self.previous_cpu = None

    def cpu_percent(self):
        durations = [win.FILETIME() for _ in range(3)]
        if not self.system_times(*(ct.byref(value) for value in durations)):
            self.previous_cpu = None
            return None

        current = tuple(
            (value.dwHighDateTime << 32) | value.dwLowDateTime for value in durations
        )
        previous, self.previous_cpu = self.previous_cpu, current
        if previous is None:
            return None
        idle, kernel, user = (new - old for new, old in zip(current, previous))
        total = kernel + user  # The kernel time includes idle time.
        return round(100 * (1 - idle / total), 1) if total > 0 and 0 <= idle <= total else None

    def memory(self):
        status = MemoryStatus()
        status.length = ct.sizeof(status)
        if not self.memory_status(ct.byref(status)):
            return None
        if status.total_physical == 0 or status.available_physical > status.total_physical:
            return None
        return {
            "used_bytes": status.total_physical - status.available_physical,
            "total_bytes": status.total_physical,
        }


class CounterInfoHeader(ct.Structure):
    # Prefix of PDH_COUNTER_INFO_W, through the localized counter path.
    _fields_ = [
        ("length", win.DWORD), ("type", win.DWORD), ("version", win.DWORD),
        ("status", win.DWORD), ("scale", win.LONG), ("default_scale", win.LONG),
        ("user_data", ct.c_size_t), ("query_user_data", ct.c_size_t),
        ("full_path", win.LPWSTR),
    ]


class CounterValue(ct.Structure):
    # The PDH value union is read as a double because we request PDH_FMT_DOUBLE.
    _fields_ = [("status", win.DWORD), ("value", ct.c_double)]


class CounterItem(ct.Structure):
    _fields_ = [("name", win.LPWSTR), ("counter", CounterValue)]


def busiest_engine(samples):
    totals = {}
    for name, value in samples:
        engine = ENGINE.match(name or "")
        if engine is not None and math.isfinite(value) and value >= 0:
            identifier = engine[1].lower()
            totals[identifier] = totals.get(identifier, 0) + value
    if not totals:
        return None
    return round(min(100, max(totals.values())), 1)


def check_pdh(status):
    if status != 0:
        raise OSError(f"PDH error 0x{status:08X}")


class GPUCounter:
    def __init__(self):
        pdh = ct.WinDLL("pdh")
        handle = win.HANDLE
        open_query = bind_function(
            pdh, "PdhOpenQueryW", win.DWORD, win.LPCWSTR, ct.c_size_t, ct.POINTER(handle)
        )
        counter_arguments = (handle, win.LPCWSTR, ct.c_size_t, ct.POINTER(handle))
        add_english = bind_function(pdh, "PdhAddEnglishCounterW", win.DWORD, *counter_arguments)
        add_localized = bind_function(pdh, "PdhAddCounterW", win.DWORD, *counter_arguments)
        remove_counter = bind_function(pdh, "PdhRemoveCounter", win.DWORD, handle)
        counter_info = bind_function(
            pdh, "PdhGetCounterInfoW", win.DWORD,
            handle, win.BOOL, ct.POINTER(win.DWORD), ct.c_void_p,
        )
        self.close_query = bind_function(pdh, "PdhCloseQuery", win.DWORD, handle)
        self.collect = bind_function(pdh, "PdhCollectQueryData", win.DWORD, handle)
        self.formatted_array = bind_function(
            pdh, "PdhGetFormattedCounterArrayW", win.DWORD, handle, win.DWORD,
            ct.POINTER(win.DWORD), ct.POINTER(win.DWORD), ct.c_void_p,
        )
        self.query, self.counter = handle(), handle()
        check_pdh(open_query(None, 0, ct.byref(self.query)))
        try:
            english_counter = handle()
            check_pdh(add_english(
                self.query, r"\GPU Engine(*)\Utilization Percentage", 0, ct.byref(english_counter)
            ))
            size = win.DWORD()
            status = counter_info(english_counter, False, ct.byref(size), None)
            if status != PDH_MORE_DATA:
                raise OSError(f"Cannot read localized GPU counter path (0x{status:08X})")
            buffer = ct.create_string_buffer(size.value)
            check_pdh(counter_info(english_counter, False, ct.byref(size), buffer))
            path = CounterInfoHeader.from_buffer(buffer).full_path
            remove_counter(english_counter)
            # Keep the wildcard so PDH can track GPU engine instances as processes change.
            check_pdh(add_localized(self.query, path, 0, ct.byref(self.counter)))
        except Exception:
            self.close()
            raise

    def percent(self):
        if self.collect(self.query) != 0:
            return None
        size, count = win.DWORD(), win.DWORD()
        status = self.formatted_array(
            self.counter, PDH_FMT_DOUBLE, ct.byref(size), ct.byref(count), None
        )
        if status != PDH_MORE_DATA or not size.value:
            return None
        buffer = ct.create_string_buffer(size.value)
        status = self.formatted_array(
            self.counter, PDH_FMT_DOUBLE, ct.byref(size), ct.byref(count), buffer
        )
        if status != 0 or count.value * ct.sizeof(CounterItem) > len(buffer):
            return None
        items = (CounterItem * count.value).from_buffer(buffer)
        return busiest_engine(
            (item.name, item.counter.value) for item in items
            if item.counter.status in PDH_VALID_DATA
        )

    def close(self):
        self.close_query(self.query)


class LatestMetrics:
    def __init__(self):
        self.lock = threading.Lock()
        self.sample = None

    def publish(self, metrics):
        body = json.dumps(metrics, ensure_ascii=False, allow_nan=False).encode("utf-8")
        with self.lock:
            self.sample = time.monotonic(), body

    def read(self):
        with self.lock:
            sample = self.sample
        if sample is not None and time.monotonic() - sample[0] < 6:
            return sample[1]
        return None


def sample_windows(latest, stop):
    system = SystemCounters()
    try:
        gpu = GPUCounter()
    except OSError as error:
        print(f"GPU counter unavailable: {error}", file=sys.stderr)
        gpu = None
    try:
        computer_name = socket.gethostname()
        system.cpu_percent()
        if gpu is not None:
            gpu.percent()
        while not stop.wait(1):
            latest.publish({
                "computer_name": computer_name,
                "capture_available": True,
                "cpu_percent": system.cpu_percent(),
                "gpu_percent": gpu.percent() if gpu is not None else None,
                "memory": system.memory(),
            })
    finally:
        if gpu is not None:
            gpu.close()


class MetricsHandler(BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path != "/metrics":
            self.send_json(404, b'{"error":"not_found"}')
            return
        body = self.server.latest.read()
        if body is None:
            self.send_json(503, b'{"error":"no_recent_sample"}')
            return
        self.send_json(200, body)

    def do_POST(self):
        if self.headers.get("Content-Length", "0") != "0" or self.headers.get("Transfer-Encoding"):
            self.send_json(400, b'{"error":"unexpected_body"}')
            return
        status, error = self.server.capture.submit(self.path, self.headers)
        if status == 204:
            self.send_response(204)
            self.send_header("Cache-Control", "no-store")
            self.end_headers()
        else:
            self.send_json(status, json.dumps({"error": error}).encode("utf-8"))

    def send_json(self, status, body):
        self.send_response(status)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, format, *args):
        # Polls are frequent, so keep the console available for startup diagnostics.
        pass


class MonitorServer(HTTPServer):
    allow_reuse_address = sys.platform != "win32"

    def __init__(self, address, latest):
        self.latest = latest
        self.capture = CaptureControls()
        super().__init__(address, MetricsHandler)

    def get_request(self):
        connection, address = super().get_request()
        connection.settimeout(2)
        return connection, address

    def verify_request(self, request, address):
        return local_ipv4(address[0])

    def handle_error(self, request, address):
        error = sys.exc_info()[1]
        if not isinstance(error, (ConnectionError, TimeoutError)):
            super().handle_error(request, address)


def available_addresses():
    try:
        addresses = {result[4][0] for result in socket.getaddrinfo(
            socket.gethostname(), None, socket.AF_INET, socket.SOCK_STREAM
        )}
    except OSError:
        return []
    return sorted(
        address for address in addresses
        if local_ipv4(address) and not IPv4Address(address).is_loopback
    )


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--port", type=int, default=DEFAULT_PORT)
    args = parser.parse_args()
    if not 1 <= args.port <= 65535:
        parser.error("--port must be between 1 and 65535")
    if sys.platform != "win32":
        parser.error("The monitoring agent requires Windows.")

    latest = LatestMetrics()
    stop = threading.Event()
    try:
        server = MonitorServer(("0.0.0.0", args.port), latest)
    except OSError as error:
        parser.exit(1, f"Cannot start on TCP port {args.port}: {error}\n")

    sampler = threading.Thread(target=sample_windows, args=(latest, stop), daemon=True)
    sampler.start()
    try:
        with server:
            print(f"PC Monitor is listening on TCP port {args.port}.")
            for address in available_addresses():
                print(f"  iPhone address: {address}:{args.port}")
            print(f"Capture code: {server.capture.display_code}")
            print("Use ipconfig to find the IPv4 address of your Wi-Fi or Ethernet adapter.")
            print(f"Check on this PC: http://127.0.0.1:{args.port}/metrics")
            print("Keep this window open. Press Ctrl+C to stop.", flush=True)
            server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        stop.set()
        sampler.join(timeout=3)


if __name__ == "__main__":
    main()
