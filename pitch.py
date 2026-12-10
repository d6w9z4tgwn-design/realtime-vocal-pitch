"""Fixed-block, formant-preserving streaming pitch shift using Rubber Band 4."""

import ctypes as ct
from ctypes.util import find_library
import os
from pathlib import Path

import numpy as np


FLOAT_POINTER = ct.POINTER(ct.c_float)
CHANNEL_POINTERS = FLOAT_POINTER * 2
FORMANT_PRESERVED = 0x01000000
CHANNELS_TOGETHER = 0x10000000


def load_library():
    override = os.environ.get("RUBBERBAND_LIBRARY")
    candidates = [override] if override else [
        "/opt/homebrew/opt/rubberband/lib/librubberband.dylib",
        "/usr/local/opt/rubberband/lib/librubberband.dylib",
        find_library("rubberband"),
    ]
    for path in filter(None, candidates):
        try:
            library = ct.CDLL(path)
            library.rubberband_live_new
        except (OSError, AttributeError):
            continue
        return library
    detail = f" 指定されたライブラリ: {Path(override)}" if override else ""
    raise RuntimeError(f"Rubber Band 4 が必要です。brew install rubberband を実行してください。{detail}")


class PitchShifter:
    def __init__(self, sample_rate, cents):
        library = load_library()

        def bind(name, result, *arguments):
            function = getattr(library, f"rubberband_live_{name}")
            function.restype = result
            function.argtypes = arguments
            return function

        state_type = ct.c_void_p
        create = bind("new", state_type, ct.c_uint, ct.c_uint, ct.c_int)
        self._delete = bind("delete", None, state_type)
        self._set_scale = bind("set_pitch_scale", None, state_type, ct.c_double)
        self._shift = bind("shift", None, state_type, CHANNEL_POINTERS, CHANNEL_POINTERS)
        get_block_size = bind("get_block_size", ct.c_uint, state_type)
        get_delay = bind("get_start_delay", ct.c_uint, state_type)

        self._state = create(sample_rate, 2, FORMANT_PRESERVED | CHANNELS_TOGETHER)
        if not self._state:
            raise RuntimeError("Rubber Band の初期化に失敗しました。")
        try:
            self.set_cents(cents)
            self.block_size = get_block_size(self._state)
            self.delay = get_delay(self._state)
            self._input = np.empty((2, self.block_size), dtype=np.float32)
            self._output = np.empty_like(self._input)
            self._input_ptr = CHANNEL_POINTERS(*(row.ctypes.data_as(FLOAT_POINTER) for row in self._input))
            self._output_ptr = CHANNEL_POINTERS(*(row.ctypes.data_as(FLOAT_POINTER) for row in self._output))
        except BaseException:
            self.close()
            raise

    def set_cents(self, cents):
        self._set_scale(self._state, 2 ** (cents / 1200))

    def process(self, block):
        self._input[:] = block.T
        self._shift(self._state, self._input_ptr, self._output_ptr)
        return self._output.T.copy()

    def close(self):
        if self._state:
            self._delete(self._state)
            self._state = None

    def __enter__(self):
        return self

    def __exit__(self, *_):
        self.close()
