use std::ffi::{CStr, CString};
use std::fs;
use std::os::raw::{c_char, c_int};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};

const SAMPLE_RATE: u32 = 16_000;
static NEXT_TEMP_FILE: AtomicU64 = AtomicU64::new(0);

#[repr(C)]
struct AppleSpeechResponse {
    transcription: *mut c_char,
    success: c_int,
    error_message: *mut c_char,
}

extern "C" {
    fn is_apple_speech_available(locale_identifier: *const c_char) -> c_int;
    fn transcribe_audio_file_with_apple(
        audio_path: *const c_char,
        locale_identifier: *const c_char,
    ) -> *mut AppleSpeechResponse;
    fn free_apple_speech_response(response: *mut AppleSpeechResponse);
}

struct TempAudioFile(PathBuf);

impl Drop for TempAudioFile {
    fn drop(&mut self) {
        let _ = fs::remove_file(&self.0);
    }
}

/// Returns whether the current Mac supports Apple's on-device transcriber for `locale`.
pub(crate) fn is_available(locale: &str) -> bool {
    let Ok(locale) = CString::new(locale) else {
        return false;
    };
    // SAFETY: `locale` is a live, NUL-terminated CString for the duration of the call.
    unsafe { is_apple_speech_available(locale.as_ptr()) == 1 }
}

/// Transcribes mono 16 kHz samples with Apple's system-managed speech model.
pub(crate) fn transcribe(samples: &[f32], locale: &str) -> Result<String, String> {
    let audio_file = write_temp_wav(samples)?;
    transcribe_file(&audio_file.0, locale)
}

fn transcribe_file(path: &Path, locale: &str) -> Result<String, String> {
    let path = CString::new(path.to_string_lossy().as_bytes())
        .map_err(|error| format!("Invalid Apple Speech audio path: {error}"))?;
    let locale =
        CString::new(locale).map_err(|error| format!("Invalid Apple Speech locale: {error}"))?;
    // SAFETY: both pointers come from live CStrings and the Swift bridge returns
    // either a heap-allocated response owned by us or null.
    let response = unsafe { transcribe_audio_file_with_apple(path.as_ptr(), locale.as_ptr()) };
    if response.is_null() {
        return Err("Apple Speech returned a null response".to_string());
    }

    // SAFETY: the non-null response is owned by this function until it is freed
    // below; the bridge guarantees any non-null strings are NUL-terminated.
    let result = unsafe {
        let response_ref = &*response;
        if response_ref.success == 1 && !response_ref.transcription.is_null() {
            Ok(CStr::from_ptr(response_ref.transcription)
                .to_string_lossy()
                .into_owned())
        } else if !response_ref.error_message.is_null() {
            Err(CStr::from_ptr(response_ref.error_message)
                .to_string_lossy()
                .into_owned())
        } else {
            Err("Apple Speech failed without an error message".to_string())
        }
    };
    // SAFETY: `response` came from the bridge and has not been freed yet.
    unsafe { free_apple_speech_response(response) };
    result
}

fn write_temp_wav(samples: &[f32]) -> Result<TempAudioFile, String> {
    let sequence = NEXT_TEMP_FILE.fetch_add(1, Ordering::Relaxed);
    let path = std::env::temp_dir().join(format!(
        "handy-apple-speech-{}-{sequence}.wav",
        std::process::id()
    ));
    let audio_file = TempAudioFile(path);
    let spec = hound::WavSpec {
        channels: 1,
        sample_rate: SAMPLE_RATE,
        bits_per_sample: 32,
        sample_format: hound::SampleFormat::Float,
    };
    let mut writer = hound::WavWriter::create(&audio_file.0, spec)
        .map_err(|error| format!("Could not create Apple Speech audio file: {error}"))?;
    for sample in samples {
        writer
            .write_sample(*sample)
            .map_err(|error| format!("Could not write Apple Speech audio: {error}"))?;
    }
    writer
        .finalize()
        .map_err(|error| format!("Could not finalize Apple Speech audio: {error}"))?;
    Ok(audio_file)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn temporary_audio_is_mono_16khz_and_removed_on_drop() {
        let audio_file = write_temp_wav(&[0.0, 0.25, -0.25]).unwrap();
        let path = audio_file.0.clone();
        let reader = hound::WavReader::open(&path).unwrap();
        let spec = reader.spec();

        assert_eq!(spec.channels, 1);
        assert_eq!(spec.sample_rate, SAMPLE_RATE);
        assert_eq!(spec.bits_per_sample, 32);
        assert_eq!(spec.sample_format, hound::SampleFormat::Float);

        drop(reader);
        drop(audio_file);
        assert!(!path.exists());
    }
}
