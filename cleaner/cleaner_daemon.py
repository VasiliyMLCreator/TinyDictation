#!/usr/bin/env python3
"""
Persistent JSONL stdio daemon for TinyDictation's chunked mDeBERTa FP16 ONNX cleaner.
Loads cleaner_fp16.onnx once at startup and serves cleanup requests in ~20-35 ms.

Protocol (one JSON object per line):
  Input : {"id": 1, "words": [{"text": "Ну", "start": 0.1, "end": 0.2}, ...], "pause_sec": 0.55}
       or {"id": 1, "text": "raw string"}
  Output: {"id": 1, "text": "Cleaned string."}
"""

import argparse
import json
import os
import sys

# Ensure sibling import works regardless of working directory
SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
if SCRIPT_DIR not in sys.path:
    sys.path.insert(0, SCRIPT_DIR)

from chunked_cleaner import ChunkedDictationCleaner


def main() -> None:
    parser = argparse.ArgumentParser(description="Persistent stdio cleaner daemon")
    parser.add_argument("--model-dir", default=os.path.join(SCRIPT_DIR, "exported"))
    parser.add_argument("--chunk-words", type=int, default=120)
    parser.add_argument("--overlap-words", type=int, default=32)
    args = parser.parse_args()

    cleaner = ChunkedDictationCleaner(
        model_dir=args.model_dir,
        chunk_words=args.chunk_words,
        overlap_words=args.overlap_words,
    )

    # Signal readiness to parent app
    sys.stdout.write(json.dumps({"ready": True}, ensure_ascii=False) + "\n")
    sys.stdout.flush()

    for line in sys.stdin:
        line = line.strip()
        if not line:
            continue
        req_id = 0
        try:
            req = json.loads(line)
            req_id = req.get("id", 0)
            pause_sec = float(req.get("pause_sec", 0.55))
            if "words" in req and isinstance(req["words"], list):
                cleaned = cleaner.clean_from_tinyasr_words(req["words"], pause_sec=pause_sec)
            else:
                raw_text = str(req.get("text", ""))
                cleaned, _ = cleaner.clean_words([w for w in raw_text.split() if w])
            resp = {"id": req_id, "text": cleaned}
        except Exception as exc:
            resp = {"id": req_id, "error": str(exc)}

        sys.stdout.write(json.dumps(resp, ensure_ascii=False) + "\n")
        sys.stdout.flush()


if __name__ == "__main__":
    main()
