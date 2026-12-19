"""Send NVIDIA's three configured capture shortcuts in the Windows desktop session."""

import ctypes as ct
from ctypes import wintypes as win
import hmac
import re
import secrets
import time


HOTKEYS = {
    "/capture/record": 0x78,       # F9
    "/capture/screenshot": 0x70,   # F1
    "/capture/replay": 0x79,       # F10
}
LEFT_ALT = 0xA4
MODIFIERS = (0x10, 0x11, 0x12, 0x5B, 0x5C)  # Shift, Ctrl, Alt, left/right Windows
KEY_UP = 0x0002
MAX_AGE = 60


class KeyboardInput(ct.Structure):
    _fields_ = [
        ("key", ct.c_uint16), ("scan", ct.c_uint16), ("flags", ct.c_uint32),
        ("time", ct.c_uint32), ("extra", ct.c_size_t),
    ]


class MouseInput(ct.Structure):
    # The mouse member determines the native union size, even for a keyboard event.
    _fields_ = [
        ("dx", ct.c_int32), ("dy", ct.c_int32), ("data", ct.c_uint32),
        ("flags", ct.c_uint32), ("time", ct.c_uint32), ("extra", ct.c_size_t),
    ]


class InputData(ct.Union):
    _fields_ = [("keyboard", KeyboardInput), ("mouse", MouseInput)]


class Input(ct.Structure):
    _fields_ = [("type", ct.c_uint32), ("data", InputData)]


class KeysHeld(Exception):
    pass


def send_nvidia_hotkey(path):
    user32 = ct.WinDLL("user32", use_last_error=True)
    key_state = user32.GetAsyncKeyState
    key_state.argtypes = [ct.c_int]
    key_state.restype = ct.c_short
    send_input = user32.SendInput
    send_input.argtypes = [win.UINT, ct.POINTER(Input), ct.c_int]
    send_input.restype = win.UINT
    key = HOTKEYS[path]
    if any(key_state(value) & 0x8000 for value in (*MODIFIERS, key)):
        raise KeysHeld

    def send(events):
        inputs = (Input * len(events))(
            *(Input(1, InputData(keyboard=KeyboardInput(virtual_key, 0, flags, 0, 0)))
              for virtual_key, flags in events)
        )
        ct.set_last_error(0)
        count = send_input(len(inputs), inputs, ct.sizeof(Input))
        return count, ct.get_last_error()

    events = [(LEFT_ALT, 0), (key, 0), (key, KEY_UP), (LEFT_ALT, KEY_UP)]
    count, error = send(events)
    if count != len(events):
        if count:
            releases = [(key, KEY_UP), (LEFT_ALT, KEY_UP)] if count == 2 else [(LEFT_ALT, KEY_UP)]
            send(releases)
        raise OSError(f"Windows inserted {count}/{len(events)} key events (error {error})")


class CaptureControls:
    def __init__(self, send_hotkey=send_nvidia_hotkey):
        self.code = secrets.token_hex(8).upper()
        self.used_nonces = {}
        self.send_hotkey = send_hotkey

    @property
    def display_code(self):
        return "-".join(self.code[index:index + 4] for index in range(0, len(self.code), 4))

    def submit(self, path, headers):
        if path not in HOTKEYS:
            return 404, "not_found"

        timestamp = headers.get("X-PC-Monitor-Time", "")
        nonce = headers.get("X-PC-Monitor-Nonce", "")
        signature = headers.get("X-PC-Monitor-Signature", "")
        if not (re.fullmatch(r"[0-9]{1,12}", timestamp)
                and re.fullmatch(r"[a-f0-9]{32}", nonce)
                and re.fullmatch(r"[a-f0-9]{64}", signature)):
            return 401, "invalid_signature"

        message = f"{timestamp}\n{nonce}\n{path}".encode("ascii")
        expected = hmac.digest(self.code.encode("ascii"), message, "sha256").hex()
        if not hmac.compare_digest(expected, signature):
            return 401, "invalid_signature"

        now, signed_at = int(time.time()), int(timestamp)
        if abs(now - signed_at) > MAX_AGE:
            return 409, "clock_mismatch"
        self.used_nonces = {
            item: expiry for item, expiry in self.used_nonces.items() if expiry >= now
        }
        if nonce in self.used_nonces:
            return 409, "already_sent"

        # Mark the request before injecting input. A retry must never toggle recording twice.
        self.used_nonces[nonce] = signed_at + MAX_AGE
        try:
            self.send_hotkey(path)
        except KeysHeld:
            return 409, "keys_held"
        except OSError as error:
            print(f"Capture shortcut failed: {error}", flush=True)
            return 503, "input_failed"
        return 204, None
