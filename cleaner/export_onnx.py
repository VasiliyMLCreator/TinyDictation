#!/usr/bin/env python3
"""
Exports the fine-tuned mDeBERTa-v3-base dictation cleaner to FP16 ONNX (~550 MB)
with FP32 I/O and LayerNorm kept in full precision for 1-to-1 PyTorch parity.
"""

import argparse
import os
import shutil

import numpy as np
import onnx
import onnxruntime as ort
import torch
from onnxruntime.transformers.float16 import convert_float_to_float16
from transformers import AutoModelForTokenClassification, AutoTokenizer


def main() -> None:
    parser = argparse.ArgumentParser(description="Export mDeBERTa cleaner to FP16 ONNX")
    parser.add_argument("--checkpoint", default="cleaner/checkpoints/mdeberta-cleaner")
    parser.add_argument("--out-dir", default="cleaner/exported")
    parser.add_argument("--opset", type=int, default=17)
    parser.add_argument("--keep-fp32", action="store_true", help="Keep intermediate FP32 ONNX file")
    args = parser.parse_args()

    os.makedirs(args.out_dir, exist_ok=True)
    fp32_path = os.path.join(args.out_dir, "cleaner_fp32.onnx")
    fp16_path = os.path.join(args.out_dir, "cleaner_fp16.onnx")

    print(f"Loading checkpoint from {args.checkpoint}...")
    tokenizer = AutoTokenizer.from_pretrained(args.checkpoint, use_fast=True)
    model = AutoModelForTokenClassification.from_pretrained(args.checkpoint, dtype=torch.float32)
    model.eval()
    model.cpu()

    sample_text = "Um, like, can you send the report to John, I mean, Michael by Tuesday?"
    sample_ids = [tokenizer.cls_token_id] + tokenizer.encode(sample_text, add_special_tokens=False) + [tokenizer.sep_token_id]
    sample = {
        "input_ids": torch.tensor([sample_ids], dtype=torch.long),
        "attention_mask": torch.ones((1, len(sample_ids)), dtype=torch.long),
    }

    print(f"Exporting FP32 ONNX -> {fp32_path}...")
    with torch.no_grad():
        torch.onnx.export(
            model,
            (sample["input_ids"], sample["attention_mask"]),
            fp32_path,
            input_names=["input_ids", "attention_mask"],
            output_names=["logits"],
            dynamic_axes={
                "input_ids": {0: "batch", 1: "seq"},
                "attention_mask": {0: "batch", 1: "seq"},
                "logits": {0: "batch", 1: "seq"},
            },
            opset_version=args.opset,
            do_constant_folding=True,
            dynamo=False,
        )

    print(f"Converting to FP16 ONNX (keeping I/O & LayerNorm in FP32) -> {fp16_path}...")
    fp32_model = onnx.load(fp32_path)
    fp16_model = convert_float_to_float16(
        fp32_model,
        keep_io_types=True,
        op_block_list=[
            "LayerNormalization",
            "SkipLayerNormalization",
            "Softmax",
            "ReduceMean",
            "Pow",
            "Sqrt",
            "Div",
        ],
    )
    onnx.save(fp16_model, fp16_path)

    # Copy tokenizer and cleaner config alongside ONNX model
    for fname in ["spm.model", "tokenizer.json", "tokenizer_config.json", "special_tokens_map.json", "cleaner_config.json"]:
        src = os.path.join(args.checkpoint, fname)
        if os.path.exists(src):
            shutil.copy2(src, os.path.join(args.out_dir, fname))

    # Remove old INT8 artifact if present
    old_int8 = os.path.join(args.out_dir, "cleaner_int8.onnx")
    if os.path.exists(old_int8):
        os.remove(old_int8)

    # Parity check: PyTorch vs FP16 ONNX
    with torch.no_grad():
        pt_probs = torch.softmax(model(sample["input_ids"], sample["attention_mask"]).logits, dim=-1)[..., 1].numpy()

    sess = ort.InferenceSession(fp16_path, providers=["CPUExecutionProvider"])
    ort_logits = sess.run(
        ["logits"],
        {
            "input_ids": sample["input_ids"].numpy().astype(np.int64),
            "attention_mask": sample["attention_mask"].numpy().astype(np.int64),
        },
    )[0]
    exp_l = np.exp(ort_logits - np.max(ort_logits, axis=-1, keepdims=True))
    ort_probs = (exp_l / np.sum(exp_l, axis=-1, keepdims=True))[..., 1]

    max_diff = float(np.max(np.abs(pt_probs - ort_probs)))
    size_mb = os.path.getsize(fp16_path) / (1024 * 1024)
    print(f"Exported FP16 ONNX: {fp16_path} ({size_mb:.1f} MB) | max prob diff vs PyTorch: {max_diff:.5f}")

    if not args.keep_fp32 and os.path.exists(fp32_path):
        os.remove(fp32_path)


if __name__ == "__main__":
    main()
