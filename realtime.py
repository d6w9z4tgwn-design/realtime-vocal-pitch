"""Live vocal extraction and pitch control for Core Audio / PortAudio devices."""

import argparse
import json
import math
import queue
import sys
import threading
import time

import numpy as np
import sounddevice as sd

from pitch import PitchShifter


SAMPLE_RATE = 44_100
CENTS_LIMIT = 1200


def bounded_number(text, minimum, maximum):
    value = float(text)
    if not math.isfinite(value) or not minimum <= value <= maximum:
        raise argparse.ArgumentTypeError(f"{minimum}〜{maximum} の数値を指定してください。")
    return value


def parse_cents(text):
    return bounded_number(text, -CENTS_LIMIT, CENTS_LIMIT)


def audio_device(text):
    return int(text) if text.isdecimal() else text


def read_controls(changes, stop):
    for line in sys.stdin:
        entry = line.strip()
        if entry.lower() in {"q", "quit"}:
            stop.set()
            return
        try:
            changes.put(parse_cents(entry))
        except (ValueError, argparse.ArgumentTypeError):
            print("−1200〜1200 のセント値、または q を入力してください。", file=sys.stderr)


def live(args, shifter, separator):
    block_size = shifter.block_size
    input_channels = args.input_channels or min(2, sd.query_devices(args.input, "input")["max_input_channels"])
    if input_channels < 1:
        raise RuntimeError("入力デバイスが見つかりません。--list-devices で確認してください。")
    sd.check_input_settings(device=args.input, channels=input_channels, samplerate=SAMPLE_RATE, dtype="float32")
    sd.check_output_settings(device=args.output, channels=2, samplerate=SAMPLE_RATE, dtype="float32")

    guard_blocks = math.ceil(0.12 * SAMPLE_RATE / block_size) if separator else 2
    hop_blocks = separator.hop_blocks if separator else 1
    capacity = 3 * hop_blocks + guard_blocks + math.ceil(SAMPLE_RATE / block_size)
    incoming = queue.Queue(maxsize=capacity)
    outgoing = queue.Queue(maxsize=capacity)
    changes = queue.SimpleQueue()
    stop = threading.Event()
    overflow = threading.Event()
    waiting = guard_blocks
    playing = False
    underruns = 0
    device_errors = 0

    def callback(indata, outdata, frames, timing, status):
        nonlocal waiting, playing, underruns, device_errors
        outdata.fill(0)
        if frames != block_size:
            overflow.set()
            return
        if status:
            device_errors += 1
        try:
            incoming.put_nowait(indata.copy())
        except queue.Full:
            overflow.set()
            return
        if not playing:
            if outgoing.empty():
                return
            if waiting > 0:
                waiting -= 1
                return
            playing = True
        try:
            outdata[:] = outgoing.get_nowait()
        except queue.Empty:
            playing = False
            waiting = guard_blocks
            underruns += 1

    if args.control_stdin or sys.stdin.isatty():
        threading.Thread(target=read_controls, args=(changes, stop), daemon=True).start()
    if not args.control_stdin:
        message = "セント値を入力して Enter。終了は q または Ctrl+C。" if sys.stdin.isatty() else "終了は Ctrl+C。"
        print(message, flush=True)

    with sd.Stream(
        device=(args.input, args.output), samplerate=SAMPLE_RATE, channels=(input_channels, 2),
        blocksize=block_size, dtype="float32", latency=0.05 if separator else "low", callback=callback,
    ) as stream:
        if args.control_stdin:
            print("READY", flush=True)
        last_report = time.monotonic()
        while not stop.is_set():
            if overflow.is_set() or not stream.active:
                raise RuntimeError("音声入力が途切れました。デバイス設定と処理速度を確認してください。")
            try:
                block = incoming.get(timeout=0.1)
            except queue.Empty:
                continue
            if input_channels == 1:
                block = np.repeat(block, 2, axis=1)
            audio = separator.push(block) if separator else block
            if audio is None:
                continue
            cents = None
            while not changes.empty():
                cents = changes.get_nowait()
            if cents is not None:
                shifter.set_cents(cents)
                print(f"ピッチ {cents:+g} セント", flush=True)
            try:
                for start in range(0, len(audio), block_size):
                    shifted = shifter.process(audio[start:start + block_size])
                    np.clip(shifted, -1, 1, out=shifted)
                    outgoing.put_nowait(shifted)
            except queue.Full as error:
                raise RuntimeError("出力バッファが上限に達しました。音声デバイスを確認してください。") from error
            if (underruns or device_errors) and time.monotonic() - last_report >= 5:
                print(f"音切れの累計: 処理 {underruns} / デバイス {device_errors}", file=sys.stderr)
                last_report = time.monotonic()


def benchmark(shifter, separator):
    random = np.random.default_rng(0)
    block_size = shifter.block_size
    hop_blocks = separator.hop_blocks if separator else 1
    first_output = None
    durations = []
    for index in range(hop_blocks * 6 if separator else 64):
        audio = random.normal(0, 0.05, (block_size, 2)).astype(np.float32)
        start = time.perf_counter()
        output = separator.push(audio) if separator else audio
        if output is None:
            continue
        if first_output is None:
            first_output = (index + 1) * block_size / SAMPLE_RATE
        for offset in range(0, len(output), block_size):
            shifter.process(output[offset:offset + block_size])
        durations.append(time.perf_counter() - start)
    period = hop_blocks * block_size / SAMPLE_RATE
    steady = durations[1:]
    print(f"最初の出力に必要な入力: {first_output:.3f} 秒")
    print(f"処理間隔: {period * 1000:.1f} ms")
    print(f"実処理時間: 中央値 {np.median(steady) * 1000:.1f} ms / 最大 {max(steady) * 1000:.1f} ms")
    print(f"ピッチ処理の初期遅延: {shifter.delay / SAMPLE_RATE * 1000:.1f} ms")
    return int(max(steady) >= period)


def main():
    parser = argparse.ArgumentParser(description="44.1 kHz のライブ音声からボーカルを分離し、ピッチを変更します。")
    parser.add_argument("--list-devices", action="store_true", help="音声デバイス一覧を表示")
    parser.add_argument("--list-devices-json", action="store_true", help=argparse.SUPPRESS)
    parser.add_argument("--control-stdin", action="store_true", help=argparse.SUPPRESS)
    parser.add_argument("--input", type=audio_device, help="入力デバイスの番号または名前")
    parser.add_argument("--output", type=audio_device, help="ステレオ出力デバイスの番号または名前")
    parser.add_argument("--input-channels", type=int, choices=(1, 2), help="入力のチャンネル数")
    parser.add_argument("--cents", type=parse_cents, default=0.0, help="初期ピッチ変更量（−1200〜1200 セント）")
    parser.add_argument("--pitch-only", action="store_true", help="分離を省略してピッチのみ変更")
    parser.add_argument("--hop-seconds", type=lambda value: bounded_number(value, 0.5, 3), default=1.0,
                        help="分離の更新間隔（秒、既定は 1.0）")
    parser.add_argument("--device", choices=("cpu", "mps"), default="cpu", help="分離モデルの実行デバイス")
    parser.add_argument("--benchmark", action="store_true", help="マイクやスピーカーを使わず処理時間を計測")
    args = parser.parse_args()
    if args.list_devices or args.list_devices_json:
        devices = sd.query_devices()
        if args.list_devices_json:
            input_device, output_device = sd.default.device
            print(json.dumps({
                "devices": list(devices),
                "default_input": int(input_device),
                "default_output": int(output_device),
            }))
        else:
            print(devices)
        return 0
    try:
        with PitchShifter(SAMPLE_RATE, args.cents) as shifter:
            separator = None
            if not args.pitch_only:
                from separate import VocalSeparator

                print("Hybrid Demucs を読み込んでいます。", flush=True)
                separator = VocalSeparator(shifter.block_size, SAMPLE_RATE, args.hop_seconds, args.device)
            if args.benchmark:
                return benchmark(shifter, separator)
            if separator:
                warm = np.zeros_like(separator.window)
                started = time.perf_counter()
                separator.infer(warm)
                elapsed = time.perf_counter() - started
                print(f"入力の先読み: {separator.lookahead / SAMPLE_RATE:.2f} 秒 / 初回推論: {elapsed:.2f} 秒")
            live(args, shifter, separator)
    except KeyboardInterrupt:
        return 0
    except (RuntimeError, OSError, ValueError, sd.PortAudioError) as error:
        print(f"エラー: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
