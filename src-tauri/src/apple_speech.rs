use std::ffi::{CStr, CString};
use std::fs;
use std::os::raw::{c_char, c_int, c_longlong, c_ulong, c_void};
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

#[repr(C)]
struct AppleSpeechStreamStartResponse {
    stream: *mut c_void,
    success: c_int,
    error_message: *mut c_char,
}

#[repr(C)]
struct AppleSpeechStreamUpdate {
    committed: *mut c_char,
    tentative: *mut c_char,
    revision: c_longlong,
    changed: c_int,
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
    fn start_apple_speech_stream(
        locale_identifier: *const c_char,
    ) -> *mut AppleSpeechStreamStartResponse;
    fn feed_apple_speech_stream(
        stream: *mut c_void,
        samples: *const f32,
        sample_count: c_ulong,
        after_revision: c_longlong,
    ) -> *mut AppleSpeechStreamUpdate;
    fn finish_apple_speech_stream(stream: *mut c_void) -> *mut AppleSpeechStreamUpdate;
    fn cancel_apple_speech_stream(stream: *mut c_void);
    fn free_apple_speech_stream_start_response(response: *mut AppleSpeechStreamStartResponse);
    fn free_apple_speech_stream_update(response: *mut AppleSpeechStreamUpdate);
}

#[derive(Debug, PartialEq, Eq)]
pub(crate) struct ProgressiveText {
    pub(crate) committed: String,
    pub(crate) tentative: String,
    pub(crate) revision: i64,
    pub(crate) changed: bool,
}

pub(crate) struct AppleSpeechStream {
    handle: *mut c_void,
    revision: i64,
}

impl AppleSpeechStream {
    pub(crate) fn start(locale: &str) -> Result<Self, String> {
        let locale = CString::new(locale)
            .map_err(|error| format!("Invalid Apple Speech locale: {error}"))?;
        // SAFETY: `locale` remains alive for the call and Swift returns an owned response.
        let response = unsafe { start_apple_speech_stream(locale.as_ptr()) };
        if response.is_null() {
            return Err("Apple Speech returned a null stream response".to_string());
        }
        // SAFETY: the response remains owned until the matching free call below.
        let result = unsafe {
            let response_ref = &*response;
            if response_ref.success == 1 && !response_ref.stream.is_null() {
                Ok(Self {
                    handle: response_ref.stream,
                    revision: 0,
                })
            } else {
                Err(response_error(
                    response_ref.error_message,
                    "Could not start progressive Apple Speech",
                ))
            }
        };
        // SAFETY: the response came from Swift and has not yet been freed.
        unsafe { free_apple_speech_stream_start_response(response) };
        result
    }

    pub(crate) fn feed(&mut self, samples: &[f32]) -> Result<ProgressiveText, String> {
        // SAFETY: the retained stream handle is live, and the sample slice remains
        // valid for the duration of this synchronous bridge call.
        let response = unsafe {
            feed_apple_speech_stream(
                self.handle,
                samples.as_ptr(),
                samples.len() as c_ulong,
                self.revision,
            )
        };
        let update = parse_stream_update(response)?;
        self.revision = update.revision;
        Ok(update)
    }

    pub(crate) fn finish(&mut self) -> Result<ProgressiveText, String> {
        let handle = std::mem::replace(&mut self.handle, std::ptr::null_mut());
        // SAFETY: ownership of the retained Swift handle transfers to finish,
        // which releases it after the analyzer has finalized.
        let response = unsafe { finish_apple_speech_stream(handle) };
        parse_stream_update(response)
    }
}

impl Drop for AppleSpeechStream {
    fn drop(&mut self) {
        if !self.handle.is_null() {
            // SAFETY: this object uniquely owns the retained Swift handle.
            unsafe { cancel_apple_speech_stream(self.handle) };
            self.handle = std::ptr::null_mut();
        }
    }
}

fn parse_stream_update(response: *mut AppleSpeechStreamUpdate) -> Result<ProgressiveText, String> {
    if response.is_null() {
        return Err("Apple Speech returned a null progressive update".to_string());
    }
    // SAFETY: Swift owns the response until the matching free call. Any non-null
    // character pointers are guaranteed to be NUL-terminated.
    let result = unsafe {
        let response_ref = &*response;
        if response_ref.success == 1 {
            Ok(ProgressiveText {
                committed: response_string(response_ref.committed),
                tentative: response_string(response_ref.tentative),
                revision: response_ref.revision,
                changed: response_ref.changed == 1,
            })
        } else {
            Err(response_error(
                response_ref.error_message,
                "Progressive Apple Speech failed",
            ))
        }
    };
    // SAFETY: this is the response returned above and it has not yet been freed.
    unsafe { free_apple_speech_stream_update(response) };
    result
}

unsafe fn response_string(value: *mut c_char) -> String {
    if value.is_null() {
        String::new()
    } else {
        CStr::from_ptr(value).to_string_lossy().into_owned()
    }
}

unsafe fn response_error(value: *mut c_char, fallback: &str) -> String {
    if value.is_null() {
        fallback.to_string()
    } else {
        CStr::from_ptr(value).to_string_lossy().into_owned()
    }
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

    #[test]
    #[ignore = "requires macOS 26 Apple Speech assets and a spoken-audio fixture"]
    fn progressive_stream_emits_text_before_finalize() {
        let path = std::env::var("HANDY_APPLE_SPEECH_TEST_WAV")
            .expect("set HANDY_APPLE_SPEECH_TEST_WAV to a mono 16 kHz float WAV");
        let mut reader = hound::WavReader::open(path).unwrap();
        assert_eq!(reader.spec().channels, 1);
        assert_eq!(reader.spec().sample_rate, SAMPLE_RATE);
        assert_eq!(reader.spec().sample_format, hound::SampleFormat::Float);
        let samples = reader
            .samples::<f32>()
            .map(Result::unwrap)
            .collect::<Vec<_>>();

        let mut stream = AppleSpeechStream::start("it_IT").unwrap();
        let started = std::time::Instant::now();
        let mut first_progress = None;
        let mut saw_progress = false;
        for chunk in samples.chunks((SAMPLE_RATE / 10) as usize) {
            let update = stream.feed(chunk).unwrap();
            let contains_text = !update.committed.is_empty() || !update.tentative.is_empty();
            if update.changed && contains_text && first_progress.is_none() {
                first_progress = Some(started.elapsed());
            }
            saw_progress |= update.changed && contains_text;
            std::thread::sleep(std::time::Duration::from_millis(100));
        }
        let final_update = stream.finish().unwrap();

        eprintln!(
            "first progressive text after {:?}; final={:?}",
            first_progress,
            format!("{}{}", final_update.committed, final_update.tentative)
        );

        assert!(
            saw_progress,
            "Apple Speech produced no text before finalize"
        );
        assert!(
            !final_update.committed.is_empty() || !final_update.tentative.is_empty(),
            "Apple Speech produced no final text"
        );
    }
}
