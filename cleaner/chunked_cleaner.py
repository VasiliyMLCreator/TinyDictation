#!/usr/bin/env python3
"""
Overlapping-chunk inference engine for the ONNX INT8 mDeBERTa dictation cleaner.

Handles arbitrarily long RU/EN/mixed texts by sliding a word window with overlap,
blending overlapping predictions with center-weighted confidence (so words near a
chunk boundary are scored by the chunk where they have full left+right context),
and repairing punctuation/capitalization after deletions.
"""

import argparse
import json
import os
import re
from typing import List, Optional, Tuple

import numpy as np
import onnxruntime as ort
from transformers import AutoTokenizer

PAUSE_TOKEN = "[P]"


class ChunkedDictationCleaner:
    def __init__(
        self,
        model_dir: str,
        chunk_words: int = 120,
        overlap_words: int = 32,
        threshold: Optional[float] = None,
    ):
        self.chunk_words = chunk_words
        self.overlap_words = overlap_words

        cfg_path = os.path.join(model_dir, "cleaner_config.json")
        cfg = {}
        if os.path.exists(cfg_path):
            with open(cfg_path, "r", encoding="utf-8") as f:
                cfg = json.load(f)

        self.threshold = float(threshold if threshold is not None else cfg.get("delete_threshold", 0.78))
        self.tokenizer = AutoTokenizer.from_pretrained(model_dir, use_fast=True)

        onnx_path = os.path.join(model_dir, "cleaner_fp16.onnx")
        if not os.path.exists(onnx_path):
            onnx_path = os.path.join(model_dir, "cleaner_int8.onnx")
        opts = ort.SessionOptions()
        opts.intra_op_num_threads = 4
        opts.graph_optimization_level = ort.GraphOptimizationLevel.ORT_ENABLE_ALL
        self.session = ort.InferenceSession(onnx_path, sess_options=opts, providers=["CPUExecutionProvider"])

    def _score_chunk(self, words: List[str]) -> np.ndarray:
        cls_id = self.tokenizer.cls_token_id
        sep_id = self.tokenizer.sep_token_id
        body_max = 254

        sub_ids: List[int] = []
        first_piece_index: List[Optional[int]] = []
        for w in words:
            piece_ids = self.tokenizer.encode(w, add_special_tokens=False)
            if not piece_ids or len(sub_ids) + len(piece_ids) > body_max:
                first_piece_index.append(None)
                continue
            first_piece_index.append(len(sub_ids) + 1)  # +1 for CLS
            sub_ids.extend(piece_ids)

        input_ids = np.array([[cls_id] + sub_ids + [sep_id]], dtype=np.int64)
        attention_mask = np.ones_like(input_ids, dtype=np.int64)

        logits = self.session.run(
            ["logits"],
            {
                "input_ids": input_ids,
                "attention_mask": attention_mask,
            },
        )[0][0]

        exp_l = np.exp(logits - np.max(logits, axis=-1, keepdims=True))
        probs_del = (exp_l / np.sum(exp_l, axis=-1, keepdims=True))[:, 1]

        word_probs = np.zeros(len(words), dtype=np.float32)
        for wid, tok_idx in enumerate(first_piece_index):
            if tok_idx is not None and tok_idx < len(probs_del):
                word_probs[wid] = probs_del[tok_idx]
        return word_probs

    def score_words_chunked(self, words: List[str]) -> np.ndarray:
        n = len(words)
        if n == 0:
            return np.array([], dtype=np.float32)
        if n <= self.chunk_words:
            return self._score_chunk(words)

        step = max(1, self.chunk_words - self.overlap_words)
        weighted_sum = np.zeros(n, dtype=np.float64)
        weight_total = np.zeros(n, dtype=np.float64)

        start = 0
        while start < n:
            end = min(n, start + self.chunk_words)
            chunk = words[start:end]
            probs = self._score_chunk(chunk)
            length = len(chunk)

            # Triangular center weighting: interior tokens get higher weight than edge tokens
            for i in range(length):
                dist_edge = min(i + 1, length - i)
                w = float(dist_edge) / float(max(1, length / 2.0))
                w = max(0.15, min(1.0, w))
                weighted_sum[start + i] += probs[i] * w
                weight_total[start + i] += w

            if end == n:
                break
            start += step

        return (weighted_sum / np.maximum(weight_total, 1e-6)).astype(np.float32)

    def clean_words(self, words: List[str]) -> Tuple[str, List[Tuple[str, float, bool]]]:
        if not words:
            return "", []

        probs = self.score_words_chunked(words)
        kept: List[str] = []
        trace: List[Tuple[str, float, bool]] = []

        for w, p in zip(words, probs):
            is_pause = w == PAUSE_TOKEN
            delete = is_pause or (float(p) >= self.threshold)
            trace.append((w, float(p), delete))
            if not delete:
                kept.append(w)

        cleaned = repair_punctuation(" ".join(kept))
        return cleaned, trace

    def clean_from_tinyasr_words(self, asr_words: List[dict], pause_sec: float = 0.55) -> str:
        """
        Accepts TinyASR JSON word objects (`{"text": ..., "start": ..., "end": ...}`)
        and automatically injects `[P]` markers at pauses >= `pause_sec`.
        """
        tokens: List[str] = []
        prev_end: Optional[float] = None
        for item in asr_words:
            text = (item.get("text") or "").strip()
            if not text:
                continue
            start = item.get("start")
            if prev_end is not None and start is not None and (start - prev_end) >= pause_sec:
                tokens.append(PAUSE_TOKEN)
            tokens.append(text)
            prev_end = item.get("end", start)

        cleaned, _ = self.clean_words(tokens)
        return cleaned


def repair_punctuation(text: str) -> str:
    text = text.strip()
    if not text:
        return ""
    # Remove stray leading commas/punctuation left behind by deleted opening fillers
    text = re.sub(r"^[,;:\-–—\s]+", "", text)
    # Collapse duplicate punctuation or spaces before punctuation
    text = re.sub(r"\s+([,.;:!?])", r"\1", text)
    text = re.sub(r"([,;:])\s*[,;:]+", r"\1", text)
    text = re.sub(r"\s{2,}", " ", text)
    # Capitalize the very first letter and letters after sentence-ending punctuation (. ? !)
    if text and text[0].islower():
        text = text[0].upper() + text[1:]
    text = re.sub(r"([.!?]\s+)([a-zа-яё])", lambda m: m.group(1) + m.group(2).upper(), text)
    return text.strip()


def main() -> None:
    parser = argparse.ArgumentParser(description="Test chunked ONNX INT8 dictation cleaner")
    parser.add_argument("--model-dir", default="cleaner/exported")
    parser.add_argument("--text", required=True, help="Input text (use [P] for pauses)")
    parser.add_argument("--threshold", type=float, default=None)
    args = parser.parse_args()

    cleaner = ChunkedDictationCleaner(args.model_dir, threshold=args.threshold)
    words = [w for w in args.text.split() if w]
    cleaned, trace = cleaner.clean_words(words)

    print("Input:  ", args.text)
    print("Cleaned:", cleaned)
    print("\nToken scores:")
    for w, p, deleted in trace:
        tag = "DEL " if deleted else "KEEP"
        print(f"  [{tag}] {p:.3f}  {w}")


if __name__ == "__main__":
    main()
