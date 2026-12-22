//! WASAPI microphone capture via `cpal` with mono downmix, 16 kHz resampling,
//! and real-time RMS audio level reporting.

use cpal::traits::{DeviceTrait, HostTrait, StreamTrait};
use std::sync::mpsc::Sender;
use tinyasr::SAMPLE_RATE;

pub struct MicStream {
    _stream: cpal::Stream,
}

impl MicStream {
    pub fn start(
        sample_tx: Sender<Vec<f32>>,
        level_cb: impl Fn(f32) + Send + 'static,
    ) -> Result<Self, String> {
        let host = cpal::default_host();
        let device = host
            .default_input_device()
            .ok_or_else(|| "Не найден микрофон по умолчанию.".to_string())?;
        let supported = device
            .default_input_config()
            .map_err(|e| format!("Не удалось получить конфигурацию микрофона: {e}"))?;

        let channels = supported.channels() as usize;
        let in_rate = supported.sample_rate().0;
        let sample_format = supported.sample_format();
        let config: cpal::StreamConfig = supported.into();

        let err_fn = |err| {
            eprintln!("Audio input error: {err}");
        };

        let process_mono = move |mono: &[f32]| {
            if mono.is_empty() {
                return;
            }
            let sum_sq: f32 = mono.iter().map(|s| s * s).sum();
            let rms = (sum_sq / mono.len() as f32).sqrt();
            level_cb((rms * 8.5).min(1.0));

            let resampled = resample_linear(mono, in_rate, SAMPLE_RATE);
            if !resampled.is_empty() {
                let _ = sample_tx.send(resampled);
            }
        };

        let stream = match sample_format {
            cpal::SampleFormat::F32 => device.build_input_stream(
                &config,
                move |data: &[f32], _| {
                    let mono = downmix_f32(data, channels);
                    process_mono(&mono);
                },
                err_fn,
                None,
            ),
            cpal::SampleFormat::I16 => device.build_input_stream(
                &config,
                move |data: &[i16], _| {
                    let mono = downmix_i16(data, channels);
                    process_mono(&mono);
                },
                err_fn,
                None,
            ),
            cpal::SampleFormat::U16 => device.build_input_stream(
                &config,
                move |data: &[u16], _| {
                    let mono = downmix_u16(data, channels);
                    process_mono(&mono);
                },
                err_fn,
                None,
            ),
            other => {
                return Err(format!("Неподдерживаемый формат аудио: {other:?}"));
            }
        }
        .map_err(|e| format!("Не удалось запустить поток записи: {e}"))?;

        stream
            .play()
            .map_err(|e| format!("Не удалось начать запись с микрофона: {e}"))?;

        Ok(Self { _stream: stream })
    }
}

fn downmix_f32(data: &[f32], channels: usize) -> Vec<f32> {
    if channels <= 1 {
        return data.to_vec();
    }
    data.chunks_exact(channels)
        .map(|frame| frame.iter().sum::<f32>() / channels as f32)
        .collect()
}

fn downmix_i16(data: &[i16], channels: usize) -> Vec<f32> {
    if channels <= 1 {
        return data.iter().map(|&s| s as f32 / 32768.0).collect();
    }
    data.chunks_exact(channels)
        .map(|frame| frame.iter().map(|&s| s as f32 / 32768.0).sum::<f32>() / channels as f32)
        .collect()
}

fn downmix_u16(data: &[u16], channels: usize) -> Vec<f32> {
    if channels <= 1 {
        return data
            .iter()
            .map(|&s| (s as f32 - 32768.0) / 32768.0)
            .collect();
    }
    data.chunks_exact(channels)
        .map(|frame| {
            frame
                .iter()
                .map(|&s| (s as f32 - 32768.0) / 32768.0)
                .sum::<f32>()
                / channels as f32
        })
        .collect()
}

fn resample_linear(input: &[f32], in_rate: u32, out_rate: u32) -> Vec<f32> {
    if in_rate == out_rate || input.len() < 2 {
        return input.to_vec();
    }
    let ratio = out_rate as f64 / in_rate as f64;
    let out_len = ((input.len() as f64) * ratio).floor() as usize;
    if out_len == 0 {
        return Vec::new();
    }
    let mut out = Vec::with_capacity(out_len);

    if in_rate > out_rate {
        // Area-averaging (boxcar low-pass) downsampling prevents high-frequency aliasing on 48kHz/44.1kHz WASAPI mics.
        let step = in_rate as f64 / out_rate as f64;
        for i in 0..out_len {
            let start = (i as f64) * step;
            let end = ((i + 1) as f64) * step;
            let idx0 = (start.floor() as usize).min(input.len() - 1);
            let idx1 = (end.ceil() as usize).min(input.len());
            let mut sum = 0.0f32;
            let mut count = 0u32;
            for j in idx0..idx1 {
                sum += input[j];
                count += 1;
            }
            out.push(if count > 0 { sum / count as f32 } else { input[idx0] });
        }
    } else {
        for i in 0..out_len {
            let src_pos = (i as f64) / ratio;
            let idx = (src_pos.floor() as usize).min(input.len() - 1);
            let next = (idx + 1).min(input.len() - 1);
            let frac = (src_pos - idx as f64) as f32;
            out.push(input[idx] * (1.0 - frac) + input[next] * frac);
        }
    }
    out
}
