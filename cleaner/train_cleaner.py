#!/usr/bin/env python3
"""
Fine-tunes microsoft/mdeberta-v3-base for RU/EN/mixed dictation cleanup
(Token Classification: 0=KEEP, 1=DELETE) with overlapping chunking for long texts.

Optimized for local Apple Silicon (MPS), NVIDIA CUDA, or CPU.
"""

import argparse
import json
import os
from typing import Dict, List, Tuple

import numpy as np
import torch
import torch.nn as nn
from torch.utils.data import DataLoader, Dataset
from tqdm import tqdm
from transformers import (
    AutoModelForTokenClassification,
    AutoTokenizer,
    get_cosine_schedule_with_warmup,
)

PAUSE_TOKEN = "[P]"


def load_jsonl(path: str, limit: int = 0) -> List[dict]:
    rows = []
    with open(path, "r", encoding="utf-8") as f:
        for line in f:
            line = line.strip()
            if not line:
                continue
            rows.append(json.loads(line))
            if limit > 0 and len(rows) >= limit:
                break
    return rows


class ChunkedDisfluencyDataset(Dataset):
    """
    Tokenizes word-level examples explicitly (works with both fast and SentencePiece slow
    DebertaV2 tokenizers) and splits long sequences into overlapping subword chunks
    (`max_length`, `stride`) so arbitrarily long texts are trained without losing boundary context.
    """

    def __init__(
        self,
        rows: List[dict],
        tokenizer,
        max_length: int = 256,
        stride: int = 64,
    ):
        self.samples: List[Dict[str, List[int]]] = []
        cls_id = tokenizer.cls_token_id
        sep_id = tokenizer.sep_token_id
        body_max = max(16, max_length - 2)
        step = max(1, body_max - stride)

        for row in rows:
            words: List[str] = row["tokens"]
            word_labels: List[int] = row["labels"]

            all_ids: List[int] = []
            all_labels: List[int] = []
            for word, label in zip(words, word_labels):
                piece_ids = tokenizer.encode(word, add_special_tokens=False)
                if not piece_ids:
                    continue
                all_ids.extend(piece_ids)
                # Supervise first subword of each word; ignore continuation pieces
                all_labels.append(label)
                if len(piece_ids) > 1:
                    all_labels.extend([-100] * (len(piece_ids) - 1))

            if not all_ids:
                continue

            if len(all_ids) <= body_max:
                self.samples.append(
                    {
                        "input_ids": [cls_id] + all_ids + [sep_id],
                        "attention_mask": [1] * (len(all_ids) + 2),
                        "labels": [-100] + all_labels + [-100],
                    }
                )
            else:
                start = 0
                while start < len(all_ids):
                    end = min(len(all_ids), start + body_max)
                    chunk_ids = all_ids[start:end]
                    chunk_labels = all_labels[start:end]
                    self.samples.append(
                        {
                            "input_ids": [cls_id] + chunk_ids + [sep_id],
                            "attention_mask": [1] * (len(chunk_ids) + 2),
                            "labels": [-100] + chunk_labels + [-100],
                        }
                    )
                    if end == len(all_ids):
                        break
                    start += step

    def __len__(self) -> int:
        return len(self.samples)

    def __getitem__(self, idx: int) -> Dict[str, List[int]]:
        return self.samples[idx]


def make_collate_fn(pad_id: int):
    def collate(batch: List[Dict[str, List[int]]]) -> Dict[str, torch.Tensor]:
        max_len = max(len(x["input_ids"]) for x in batch)
        input_ids, attention_mask, labels = [], [], []
        for x in batch:
            pad_n = max_len - len(x["input_ids"])
            input_ids.append(x["input_ids"] + [pad_id] * pad_n)
            attention_mask.append(x["attention_mask"] + [0] * pad_n)
            labels.append(x["labels"] + [-100] * pad_n)
        return {
            "input_ids": torch.tensor(input_ids, dtype=torch.long),
            "attention_mask": torch.tensor(attention_mask, dtype=torch.long),
            "labels": torch.tensor(labels, dtype=torch.long),
        }

    return collate


def select_device(requested: str) -> torch.device:
    if requested != "auto":
        return torch.device(requested)
    if torch.backends.mps.is_available():
        return torch.device("mps")
    if torch.cuda.is_available():
        return torch.device("cuda")
    return torch.device("cpu")


@torch.no_grad()
def evaluate(
    model: nn.Module,
    loader: DataLoader,
    device: torch.device,
) -> Tuple[np.ndarray, np.ndarray]:
    model.eval()
    all_probs = []
    all_labels = []
    for batch in loader:
        input_ids = batch["input_ids"].to(device)
        attention_mask = batch["attention_mask"].to(device)
        labels = batch["labels"].numpy()

        logits = model(input_ids=input_ids, attention_mask=attention_mask).logits
        probs_del = torch.softmax(logits, dim=-1)[..., 1].cpu().numpy()

        mask = labels != -100
        all_probs.append(probs_del[mask])
        all_labels.append(labels[mask])

    return np.concatenate(all_probs), np.concatenate(all_labels)


def metrics_at_threshold(probs: np.ndarray, labels: np.ndarray, thr: float) -> Dict[str, float]:
    preds = (probs >= thr).astype(np.int64)
    tp = int(((preds == 1) & (labels == 1)).sum())
    fp = int(((preds == 1) & (labels == 0)).sum())
    fn = int(((preds == 0) & (labels == 1)).sum())
    tn = int(((preds == 0) & (labels == 0)).sum())

    precision = tp / max(1, tp + fp)
    recall = tp / max(1, tp + fn)
    f1 = 2 * precision * recall / max(1e-9, precision + recall)
    false_del_rate = fp / max(1, fp + tn)
    return {
        "threshold": thr,
        "precision": precision,
        "recall": recall,
        "f1": f1,
        "false_delete_rate": false_del_rate,
    }


def calibrate_threshold(probs: np.ndarray, labels: np.ndarray, min_precision: float = 0.96) -> Dict[str, float]:
    best = None
    for thr in np.linspace(0.50, 0.92, 22):
        m = metrics_at_threshold(probs, labels, float(thr))
        if m["precision"] >= min_precision:
            if best is None or m["f1"] > best["f1"]:
                best = m
    if best is None:
        # Fallback: pick threshold with best F1
        candidates = [metrics_at_threshold(probs, labels, float(t)) for t in np.linspace(0.50, 0.92, 22)]
        best = max(candidates, key=lambda x: x["f1"])
    return best


def main() -> None:
    parser = argparse.ArgumentParser(description="Train mDeBERTa-v3-base dictation cleaner")
    parser.add_argument("--base-model", default="cleaner/base_model/mdeberta-v3-base")
    parser.add_argument("--train-file", default="cleaner/data/train.jsonl")
    parser.add_argument("--val-file", default="cleaner/data/val.jsonl")
    parser.add_argument("--out-dir", default="cleaner/checkpoints/mdeberta-cleaner")
    parser.add_argument("--epochs", type=int, default=3)
    parser.add_argument("--batch-size", type=int, default=8)
    parser.add_argument("--grad-accum", type=int, default=2)
    parser.add_argument("--lr", type=float, default=2.5e-5)
    parser.add_argument("--max-length", type=int, default=256)
    parser.add_argument("--stride", type=int, default=64)
    parser.add_argument("--keep-weight", type=float, default=1.35, help="Higher weight reduces false deletions")
    parser.add_argument("--freeze-embeddings", action="store_true", default=True, help="Freeze 250k word embeddings for faster training and better generalization")
    parser.add_argument("--max-train-samples", type=int, default=0)
    parser.add_argument("--device", default="auto", choices=["auto", "mps", "cuda", "cpu"])
    args = parser.parse_args()

    device = select_device(args.device)
    print(f"Using device: {device}")

    tokenizer = AutoTokenizer.from_pretrained(args.base_model, use_fast=True)
    added = tokenizer.add_special_tokens({"additional_special_tokens": [PAUSE_TOKEN]})

    train_rows = load_jsonl(args.train_file, limit=args.max_train_samples)
    val_rows = load_jsonl(args.val_file)

    print(f"Building chunked datasets (max_length={args.max_length}, stride={args.stride})...")
    train_ds = ChunkedDisfluencyDataset(train_rows, tokenizer, args.max_length, args.stride)
    val_ds = ChunkedDisfluencyDataset(val_rows, tokenizer, args.max_length, args.stride)
    print(f"Chunks: train={len(train_ds)}, val={len(val_ds)}")

    collate = make_collate_fn(tokenizer.pad_token_id or 0)
    train_loader = DataLoader(train_ds, batch_size=args.batch_size, shuffle=True, collate_fn=collate)
    val_loader = DataLoader(val_ds, batch_size=args.batch_size * 2, shuffle=False, collate_fn=collate)

    model = AutoModelForTokenClassification.from_pretrained(
        args.base_model,
        num_labels=2,
        id2label={0: "KEEP", 1: "DELETE"},
        label2id={"KEEP": 0, "DELETE": 1},
        dtype=torch.float32,
    )
    if added > 0:
        model.resize_token_embeddings(len(tokenizer))
        # Initialize [P] embedding from a clean pretrained separator token ('|') before freezing
        with torch.no_grad():
            pipe_ids = tokenizer.encode("|", add_special_tokens=False)
            pause_id = tokenizer.convert_tokens_to_ids(PAUSE_TOKEN)
            if pipe_ids and pause_id is not None:
                emb = model.get_input_embeddings().weight
                emb[pause_id].copy_(emb[pipe_ids[0]])
    if args.freeze_embeddings:
        model.get_input_embeddings().weight.requires_grad = False
        trainable = sum(p.numel() for p in model.parameters() if p.requires_grad)
        total = sum(p.numel() for p in model.parameters())
        print(f"Frozen word embeddings: training {trainable/1e6:.1f}M / {total/1e6:.1f}M params")
    model.to(device)

    class_weights = torch.tensor([args.keep_weight, 1.0], dtype=torch.float32, device=device)
    loss_fn = nn.CrossEntropyLoss(weight=class_weights, ignore_index=-100)

    trainable_params = [p for p in model.parameters() if p.requires_grad]
    optimizer = torch.optim.AdamW(trainable_params, lr=args.lr, weight_decay=0.01)
    total_steps = max(1, (len(train_loader) // args.grad_accum) * args.epochs)
    scheduler = get_cosine_schedule_with_warmup(
        optimizer,
        num_warmup_steps=int(total_steps * 0.08),
        num_training_steps=total_steps,
    )

    os.makedirs(args.out_dir, exist_ok=True)
    best_f1 = -1.0
    best_meta = None

    for epoch in range(1, args.epochs + 1):
        model.train()
        optimizer.zero_grad()
        running_loss = 0.0
        pbar = tqdm(train_loader, desc=f"Epoch {epoch}/{args.epochs}")
        for step, batch in enumerate(pbar, start=1):
            input_ids = batch["input_ids"].to(device)
            attention_mask = batch["attention_mask"].to(device)
            labels = batch["labels"].to(device)

            logits = model(input_ids=input_ids, attention_mask=attention_mask).logits.float()
            loss = loss_fn(logits.view(-1, 2), labels.view(-1)) / args.grad_accum
            loss.backward()
            running_loss += loss.item() * args.grad_accum

            if step % args.grad_accum == 0 or step == len(train_loader):
                torch.nn.utils.clip_grad_norm_(model.parameters(), 1.0)
                optimizer.step()
                scheduler.step()
                optimizer.zero_grad()

            if step % 50 == 0:
                pbar.set_postfix(loss=f"{running_loss / step:.4f}")

        val_probs, val_labels = evaluate(model, val_loader, device)
        cal = calibrate_threshold(val_probs, val_labels, min_precision=0.96)
        print(
            f"[Epoch {epoch}] val precision={cal['precision']:.4f} | "
            f"recall={cal['recall']:.4f} | F1={cal['f1']:.4f} | "
            f"false_del={cal['false_delete_rate']:.4f} | thr={cal['threshold']:.2f}"
        )

        if cal["f1"] > best_f1:
            best_f1 = cal["f1"]
            best_meta = cal
            model.save_pretrained(args.out_dir)
            tokenizer.save_pretrained(args.out_dir)
            with open(os.path.join(args.out_dir, "cleaner_config.json"), "w", encoding="utf-8") as f:
                json.dump(
                    {
                        "delete_threshold": round(cal["threshold"], 3),
                        "pause_token": PAUSE_TOKEN,
                        "max_length": args.max_length,
                        "stride": args.stride,
                        "val_metrics": cal,
                    },
                    f,
                    indent=2,
                )
            print(f"Saved best checkpoint -> {args.out_dir}")

    print(f"Training complete. Best validation metrics: {best_meta}")


if __name__ == "__main__":
    main()
