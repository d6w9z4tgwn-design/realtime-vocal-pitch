"""Streaming windowing for the TorchAudio Hybrid Demucs model."""

import os
from pathlib import Path

import numpy as np


class VocalSeparator:
    def __init__(self, block_size, sample_rate, hop_seconds, device):
        import torch
        from torchaudio.pipelines import HDEMUCS_HIGH_MUSDB_PLUS

        if not os.environ.get("TORCH_HOME"):
            torch.hub.set_dir(str(Path(__file__).resolve().parent / ".cache" / "torch" / "hub"))
        torch.set_num_threads(4)
        self.torch = torch
        self.device = torch.device(device)
        bundle = HDEMUCS_HIGH_MUSDB_PLUS
        if sample_rate != bundle.sample_rate:
            raise ValueError(f"分離モデルには {bundle.sample_rate} Hz の入力が必要です。")
        self.model = bundle.get_model().to(self.device).eval()
        self.vocal_index = self.model.sources.index("vocals")
        self.hop_blocks = max(1, round(sample_rate * hop_seconds / block_size))
        self.hop = self.hop_blocks * block_size
        self.lookahead = 2 * self.hop

        fade = min(sample_rate // 20, self.hop // 4)
        self.fade_in = (
            (1 - np.cos(np.linspace(0, np.pi, fade, dtype=np.float32))) / 2
        )[:, None]
        self.window = np.zeros((3 * self.hop, 2), dtype=np.float32)
        # Start with one hop of left context. Infer after two hops arrive.
        self.offset = self.hop
        self.previous_tail = None

    def infer(self, window):
        with self.torch.inference_mode():
            audio = self.torch.from_numpy(window.T.copy()).unsqueeze(0).to(self.device)
            vocal = self.model(audio)[0, self.vocal_index]
            return vocal.T.cpu().numpy()

    def push(self, block):
        end = self.offset + len(block)
        self.window[self.offset:end] = block
        self.offset = end
        if end < len(self.window):
            return None

        fade = len(self.fade_in)
        center = self.infer(self.window)[self.hop:2 * self.hop + fade]
        result = center[:self.hop].copy()
        if self.previous_tail is not None:
            result[:fade] = self.previous_tail * (1 - self.fade_in) + result[:fade] * self.fade_in
        self.previous_tail = center[self.hop:].copy()
        self.window[:2 * self.hop] = self.window[self.hop:].copy()
        self.offset = 2 * self.hop
        return result
