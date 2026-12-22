//! Native Rust chunked mDeBERTa-v3-base FP16 ONNX dictation cleaner for Windows.
//! Loads `cleaner_fp16.onnx`, `tokenizer.json`, and `cleaner_config.json` from the
//! executable directory (or `models/`), inserts `[P]` pause markers from TinyASR word
//! timestamps, scores long texts in overlapping chunks with center weighting, and
//! repairs punctuation/capitalization after deletions.

use ort::environment::Environment;
use ort::session::Session;
use ort::value::Tensor;
use serde::Deserialize;
use std::fs;
use std::path::{Path, PathBuf};
use tinyasr::Word;
use tokenizers::Tokenizer;

const PAUSE_TOKEN: &str = "[P]";
const CHUNK_WORDS: usize = 120;
const OVERLAP_WORDS: usize = 32;
const PAUSE_GAP_SEC: f32 = 0.55;

#[derive(Deserialize)]
struct CleanerConfig {
    #[serde(default = "default_threshold")]
    delete_threshold: f32,
}

fn default_threshold() -> f32 {
    0.60
}

pub struct ChunkedCleaner {
    _env: Environment,
    session: Session,
    tokenizer: Tokenizer,
    cls_id: i64,
    sep_id: i64,
    threshold: f32,
}

impl ChunkedCleaner {
    pub fn try_load() -> Option<Self> {
        let exe_dir = std::env::current_exe()
            .ok()
            .and_then(|p| p.parent().map(|d| d.to_path_buf()))
            .unwrap_or_else(|| PathBuf::from("."));

        let dirs = [exe_dir.clone(), exe_dir.join("models")];
        for dir in dirs {
            if let Some(c) = Self::load_from_dir(&dir) {
                return Some(c);
            }
        }
        None
    }

    fn load_from_dir(dir: &Path) -> Option<Self> {
        let onnx_path = dir.join("cleaner_fp16.onnx");
        let tok_path = dir.join("tokenizer.json");
        if !onnx_path.exists() || !tok_path.exists() {
            return None;
        }

        let cfg_path = dir.join("cleaner_config.json");
        let threshold = fs::read_to_string(&cfg_path)
            .ok()
            .and_then(|s| serde_json::from_str::<CleanerConfig>(&s).ok())
            .map(|c| c.delete_threshold)
            .unwrap_or_else(default_threshold);

        let tokenizer = Tokenizer::from_file(&tok_path).ok()?;
        let cls_id = tokenizer.token_to_id("[CLS]").unwrap_or(1) as i64;
        let sep_id = tokenizer.token_to_id("[SEP]").unwrap_or(2) as i64;

        let env = ort::init().with_name("TinyDictation").build().ok()?;
        let session = Session::builder(&env)
            .ok()?
            .with_intra_threads(4)
            .ok()?
            .commit_from_file(&onnx_path)
            .ok()?;

        Some(Self {
            _env: env,
            session,
            tokenizer,
            cls_id,
            sep_id,
            threshold,
        })
    }

    pub fn clean_asr_words(&mut self, asr_words: &[Word]) -> Option<String> {
        if asr_words.is_empty() {
            return Some(String::new());
        }

        let mut tokens: Vec<String> = Vec::with_capacity(asr_words.len() + 16);
        let mut prev_end: Option<f32> = None;
        for w in asr_words {
            let trimmed = w.text.trim();
            if trimmed.is_empty() {
                continue;
            }
            if let Some(pe) = prev_end {
                if w.start - pe >= PAUSE_GAP_SEC {
                    tokens.push(PAUSE_TOKEN.to_string());
                }
            }
            tokens.push(trimmed.to_string());
            prev_end = Some(w.end);
        }

        if tokens.is_empty() {
            return Some(String::new());
        }

        let probs = self.score_words_chunked(&tokens)?;
        let mut kept: Vec<&str> = Vec::with_capacity(tokens.len());
        for (tok, &p) in tokens.iter().zip(probs.iter()) {
            let is_pause = tok == PAUSE_TOKEN;
            if !is_pause && p < self.threshold {
                kept.push(tok.as_str());
            }
        }

        Some(repair_punctuation(&kept.join(" ")))
    }

    fn score_words_chunked(&mut self, words: &[String]) -> Option<Vec<f32>> {
        let n = words.len();
        if n == 0 {
            return Some(Vec::new());
        }
        if n <= CHUNK_WORDS {
            return self.score_chunk(words);
        }

        let step = (CHUNK_WORDS - OVERLAP_WORDS).max(1);
        let mut weighted_sum = vec![0.0f64; n];
        let mut weight_total = vec![0.0f64; n];

        let mut start = 0usize;
        while start < n {
            let end = (start + CHUNK_WORDS).min(n);
            let chunk = &words[start..end];
            let probs = self.score_chunk(chunk)?;
            let len = chunk.len();

            for i in 0..len {
                let dist_edge = (i + 1).min(len - i) as f64;
                let w = (dist_edge / (len as f64 * 0.5).max(1.0)).clamp(0.15, 1.0);
                weighted_sum[start + i] += probs[i] as f64 * w;
                weight_total[start + i] += w;
            }

            if end == n {
                break;
            }
            start += step;
        }

        Some(
            weighted_sum
                .iter()
                .zip(weight_total.iter())
                .map(|(&s, &w)| (s / w.max(1e-6)) as f32)
                .collect(),
        )
    }

    fn score_chunk(&mut self, words: &[String]) -> Option<Vec<f32>> {
        const BODY_MAX: usize = 254;
        let mut sub_ids: Vec<i64> = Vec::with_capacity(words.len() * 2 + 2);
        let mut first_piece_index: Vec<Option<usize>> = Vec::with_capacity(words.len());

        sub_ids.push(self.cls_id);
        for w in words {
            let enc = self.tokenizer.encode(w.as_str(), false).ok()?;
            let ids = enc.get_ids();
            if ids.is_empty() || (sub_ids.len() - 1) + ids.len() > BODY_MAX {
                first_piece_index.push(None);
                continue;
            }
            first_piece_index.push(Some(sub_ids.len()));
            for &id in ids {
                sub_ids.push(id as i64);
            }
        }
        sub_ids.push(self.sep_id);

        let seq_len = sub_ids.len();
        let mask: Vec<i64> = vec![1; seq_len];

        let ids_tensor = Tensor::from_array(([1usize, seq_len], sub_ids)).ok()?;
        let mask_tensor = Tensor::from_array(([1usize, seq_len], mask)).ok()?;

        let outputs = self
            .session
            .run(ort::inputs!["input_ids" => ids_tensor, "attention_mask" => mask_tensor])
            .ok()?;

        let (_shape, logits) = outputs["logits"].try_extract_tensor::<f32>().ok()?;
        let mut word_probs = vec![0.0f32; words.len()];

        for (wid, opt_idx) in first_piece_index.iter().enumerate() {
            if let Some(tok_idx) = *opt_idx {
                let base = tok_idx * 2;
                if base + 1 < logits.len() {
                    let l0 = logits[base];
                    let l1 = logits[base + 1];
                    let m = l0.max(l1);
                    let e0 = (l0 - m).exp();
                    let e1 = (l1 - m).exp();
                    word_probs[wid] = e1 / (e0 + e1);
                }
            }
        }
        Some(word_probs)
    }
}

fn repair_punctuation(input: &str) -> String {
    let mut s = input.trim().trim_start_matches(|c: char| {
        matches!(c, ',' | ';' | ':' | '-' | '–' | '—') || c.is_whitespace()
    }).to_string();

    if s.is_empty() {
        return s;
    }

    // Remove spaces before punctuation and collapse double spaces.
    let mut cleaned = String::with_capacity(s.len());
    let chars: Vec<char> = s.chars().collect();
    for i in 0..chars.len() {
        let ch = chars[i];
        if ch.is_whitespace() {
            if let Some(&next) = chars.get(i + 1) {
                if matches!(next, ',' | '.' | ';' | ':' | '!' | '?') || next.is_whitespace() {
                    continue;
                }
            }
            if !cleaned.is_empty() && !cleaned.ends_with(' ') {
                cleaned.push(' ');
            }
        } else {
            cleaned.push(ch);
        }
    }

    // Capitalize first letter and any letter right after sentence-ending punctuation (. ? !).
    s.clear();
    let mut cap_next = true;
    for ch in cleaned.chars() {
        if cap_next && ch.is_alphabetic() {
            for up in ch.to_uppercase() {
                s.push(up);
            }
            cap_next = false;
        } else {
            s.push(ch);
            if matches!(ch, '.' | '!' | '?') {
                cap_next = true;
            } else if !ch.is_whitespace() {
                cap_next = false;
            }
        }
    }

    s.trim().to_string()
}
