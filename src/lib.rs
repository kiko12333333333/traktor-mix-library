use eframe::egui;
use rand::seq::SliceRandom;
use rodio::{Decoder, OutputStream, OutputStreamHandle, Sink, Source};
use std::fs;
use std::io::{self, Read, Seek, SeekFrom};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU32, Ordering};
use std::sync::mpsc::{self, Receiver};
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::{Duration, Instant};

#[cfg(target_os = "android")]
mod android;

#[cfg(windows)]
use windows::Win32::System::Com::{CoCreateInstance, CoInitializeEx, CoUninitialize};

const RELEASE_API: &str =
    "https://api.github.com/repos/kiko12333333333/traktor-mix-library/releases/tags/v1";
const USER_AGENT: &str = "TraktorMixPlayer";
const MANUAL_DJ_TRANSITION: Duration = Duration::from_secs(8);
const STREAM_CHUNK_SIZE: u64 = 512 * 1024;
const DEFAULT_AUTO_TRANSITION: Duration = Duration::from_secs(8);

#[derive(Clone)]
struct SavedPlayback {
    filename: String,
    position: Duration,
    bass_boost: bool,
    shuffle: bool,
}

fn playback_state_path() -> PathBuf {
    #[cfg(target_os = "android")]
    {
        // Android has no LOCALAPPDATA; the app's private data dir is the only
        // writable path we can count on and it is set once in android_main.
        if let Some(dir) = android::app_data_dir() {
            return dir.join("playback.json");
        }
        return std::env::temp_dir().join("playback.json");
    }
    #[cfg(not(target_os = "android"))]
    {
        let local_app_data = std::env::var_os("LOCALAPPDATA")
            .map(PathBuf::from)
            .unwrap_or_else(std::env::temp_dir);
        local_app_data
            .join("TraktorMixPlayer")
            .join("playback.json")
    }
}

fn load_playback_state() -> Result<Option<SavedPlayback>, String> {
    let path = playback_state_path();
    let contents = match fs::read(&path) {
        Ok(contents) => contents,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(None),
        Err(error) => return Err(format!("Nie mozna odczytac zapisanego stanu: {error}")),
    };
    parse_playback_state(&contents)
}

fn parse_playback_state(contents: &[u8]) -> Result<Option<SavedPlayback>, String> {
    let value: serde_json::Value = serde_json::from_slice(contents)
        .map_err(|error| format!("Nieprawidlowy zapisany stan odtwarzacza: {error}"))?;
    let Some(filename) = value.get("filename").and_then(serde_json::Value::as_str) else {
        return Ok(None);
    };
    Ok(Some(SavedPlayback {
        filename: filename.to_owned(),
        position: Duration::from_millis(
            value
                .get("position_ms")
                .and_then(serde_json::Value::as_u64)
                .unwrap_or_default(),
        ),
        bass_boost: value
            .get("bass_boost")
            .and_then(serde_json::Value::as_bool)
            .unwrap_or(false),
        shuffle: value
            .get("shuffle")
            .and_then(serde_json::Value::as_bool)
            .unwrap_or(false),
    }))
}

fn make_queue(filtered: &[usize], current: Option<usize>, shuffle: bool) -> Vec<usize> {
    let mut queue = filtered.to_vec();
    if shuffle {
        queue.shuffle(&mut rand::thread_rng());
    } else if let Some(current) = current {
        if let Some(position) = queue.iter().position(|&index| index == current) {
            queue.rotate_left(position + 1);
        }
    }
    queue.retain(|&index| Some(index) != current);
    queue
}

enum SyncEvent {
    Complete(Vec<Track>),
    Failed(String),
}

struct RemoteMp3 {
    url: String,
    size: u64,
    position: u64,
    chunk_start: u64,
    chunk: Vec<u8>,
    http: ureq::Agent,
    stream_error: Arc<Mutex<Option<String>>>,
}

impl RemoteMp3 {
    fn new(url: String, size: u64) -> io::Result<Self> {
        if size == 0 {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "Empty remote MP3",
            ));
        }
        Ok(Self {
            url,
            size,
            position: 0,
            chunk_start: u64::MAX,
            chunk: Vec::new(),
            http: ureq::AgentBuilder::new()
                .timeout_connect(Duration::from_secs(15))
                .timeout_read(Duration::from_secs(30))
                .build(),
            stream_error: Arc::new(Mutex::new(None)),
        })
    }

    fn load_chunk(&mut self) -> io::Result<()> {
        let result = self.fetch_chunk();
        if let Err(error) = &result {
            if let Ok(mut stream_error) = self.stream_error.lock() {
                *stream_error = Some(error.to_string());
            }
        }
        result
    }

    fn fetch_chunk(&mut self) -> io::Result<()> {
        let start = (self.position / STREAM_CHUNK_SIZE) * STREAM_CHUNK_SIZE;
        let end = (start + STREAM_CHUNK_SIZE - 1).min(self.size - 1);
        let range = format!("bytes={start}-{end}");
        let response = self
            .http
            .get(&self.url)
            .set("User-Agent", USER_AGENT)
            .set("Range", &range)
            .call()
            .map_err(|error| io::Error::other(format!("GitHub stream request failed: {error}")))?;
        let expected_range = format!("bytes {start}-{end}/{}", self.size);
        if response.status() != 206
            || response.header("Content-Range").as_deref() != Some(expected_range.as_str())
        {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "GitHub asset does not provide the requested byte range",
            ));
        }

        let expected_len = (end - start + 1) as usize;
        let mut bytes = Vec::with_capacity(expected_len);
        response
            .into_reader()
            .take(expected_len as u64 + 1)
            .read_to_end(&mut bytes)?;
        if bytes.len() != expected_len {
            return Err(io::Error::new(
                io::ErrorKind::UnexpectedEof,
                "GitHub returned an incomplete audio stream range",
            ));
        }
        self.chunk_start = start;
        self.chunk = bytes;
        Ok(())
    }
}

impl Read for RemoteMp3 {
    fn read(&mut self, output: &mut [u8]) -> io::Result<usize> {
        if output.is_empty() || self.position >= self.size {
            return Ok(0);
        }
        let mut written = 0;
        while written < output.len() && self.position < self.size {
            let chunk_end = self.chunk_start.saturating_add(self.chunk.len() as u64);
            if self.position < self.chunk_start || self.position >= chunk_end {
                self.load_chunk()?;
            }
            let chunk_offset = (self.position - self.chunk_start) as usize;
            let available = (self.chunk.len() - chunk_offset).min(output.len() - written);
            output[written..written + available]
                .copy_from_slice(&self.chunk[chunk_offset..chunk_offset + available]);
            self.position += available as u64;
            written += available;
        }
        Ok(written)
    }
}

impl Seek for RemoteMp3 {
    fn seek(&mut self, from: SeekFrom) -> io::Result<u64> {
        let position = match from {
            SeekFrom::Start(position) => i128::from(position),
            SeekFrom::Current(offset) => i128::from(self.position) + i128::from(offset),
            SeekFrom::End(offset) => i128::from(self.size) + i128::from(offset),
        };
        if position < 0 || position > i128::from(u64::MAX) {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "Invalid remote seek",
            ));
        }
        self.position = position as u64;
        Ok(self.position)
    }
}

fn app_icon() -> egui::IconData {
    let image = image::load_from_memory(include_bytes!("../assets/images.jpg"))
        .expect("decode application icon image")
        .resize_exact(256, 256, image::imageops::FilterType::Lanczos3)
        .to_rgba8();
    egui::IconData {
        rgba: image.into_raw(),
        width: 256,
        height: 256,
    }
}

fn icon(codepoint: u32, size: f32) -> egui::RichText {
    egui::RichText::new(char::from_u32(codepoint).unwrap_or('?'))
        .family(egui::FontFamily::Name("font-awesome".into()))
        .size(size)
}

fn format_time(time: Duration) -> String {
    let seconds = time.as_secs();
    format!("{}:{:02}", seconds / 60, seconds % 60)
}

fn soft_limit(sample: f32) -> f32 {
    const KNEE: f32 = 0.82;
    const CEILING: f32 = 1.98;
    let magnitude = sample.abs();
    if magnitude <= KNEE {
        sample
    } else {
        sample.signum() * (KNEE + (CEILING - KNEE) * ((magnitude - KNEE) / (CEILING - KNEE)).tanh())
    }
}

#[cfg(windows)]
mod driver_override {
    use super::*;
    use windows::Win32::Media::Audio::Endpoints::IAudioEndpointVolume;
    use windows::Win32::Media::Audio::{
        eMultimedia, eRender, IMMDeviceEnumerator, MMDeviceEnumerator,
    };
    use windows::Win32::System::Com::CLSCTX_ALL;

    pub fn slam_master_to_max() {
        let flags = windows::Win32::System::Com::COINIT_MULTITHREADED;
        let _ = unsafe { CoInitializeEx(None, flags) };
        let enumerator: Result<IMMDeviceEnumerator, _> =
            unsafe { CoCreateInstance(&MMDeviceEnumerator, None, CLSCTX_ALL) };
        if let Ok(enumerator) = enumerator {
            if let Ok(device) = unsafe { enumerator.GetDefaultAudioEndpoint(eRender, eMultimedia) } {
                if let Ok(volume) = unsafe { device.Activate::<IAudioEndpointVolume>(CLSCTX_ALL, None) } {
                    unsafe {
                        let _ = volume.SetMasterVolumeLevelScalar(1.0, std::ptr::null());
                        let _ = volume.SetMute(false, std::ptr::null());
                    }
                }
            }
        }
        unsafe { CoUninitialize() }
    }
}

struct SoftLimiter<S> {
    input: S,
}

struct AutoStereoBalance<S> {
    input: S,
    block: Vec<f32>,
    position: usize,
    quiet_left_blocks: u8,
    quiet_right_blocks: u8,
    repair_channel: Option<usize>,
    healthy_blocks: u8,
}

impl<S> AutoStereoBalance<S>
where
    S: Source<Item = f32>,
{
    fn new(input: S) -> Self {
        Self {
            input,
            block: Vec::new(),
            position: 0,
            quiet_left_blocks: 0,
            quiet_right_blocks: 0,
            repair_channel: None,
            healthy_blocks: 0,
        }
    }

    fn load_block(&mut self) -> bool {
        const FRAMES_PER_BLOCK: usize = 2048;
        const QUIET_RMS: f32 = 0.0005;
        const ACTIVE_RMS: f32 = 0.01;
        const QUIET_BLOCKS_TO_REPAIR: u8 = 5;
        const HEALTHY_BLOCKS_TO_RESTORE_STEREO: u8 = 4;

        self.block.clear();
        self.position = 0;
        if self.input.channels() != 2 {
            self.block
                .extend(self.input.by_ref().take(FRAMES_PER_BLOCK * 2));
            return !self.block.is_empty();
        }
        self.block
            .extend(self.input.by_ref().take(FRAMES_PER_BLOCK * 2));
        if self.block.is_empty() {
            return false;
        }

        let complete_samples = self.block.len() - self.block.len() % 2;
        if complete_samples == 0 {
            return true;
        }
        let frames = complete_samples / 2;
        let left_rms = (self.block[..complete_samples]
            .iter()
            .step_by(2)
            .map(|sample| sample * sample)
            .sum::<f32>()
            / frames as f32)
            .sqrt();
        let right_rms = (self.block[1..complete_samples]
            .iter()
            .step_by(2)
            .map(|sample| sample * sample)
            .sum::<f32>()
            / frames as f32)
            .sqrt();

        if let Some(quiet_channel) = self.repair_channel {
            let (quiet_rms, active_rms) = if quiet_channel == 0 {
                (left_rms, right_rms)
            } else {
                (right_rms, left_rms)
            };
            if quiet_rms > QUIET_RMS.max(active_rms * 0.05) {
                self.healthy_blocks = self.healthy_blocks.saturating_add(1);
                if self.healthy_blocks >= HEALTHY_BLOCKS_TO_RESTORE_STEREO {
                    self.repair_channel = None;
                    self.healthy_blocks = 0;
                }
            } else {
                self.healthy_blocks = 0;
            }
        } else {
            self.quiet_left_blocks = if left_rms < QUIET_RMS && right_rms > ACTIVE_RMS {
                self.quiet_left_blocks.saturating_add(1)
            } else {
                0
            };
            self.quiet_right_blocks = if right_rms < QUIET_RMS && left_rms > ACTIVE_RMS {
                self.quiet_right_blocks.saturating_add(1)
            } else {
                0
            };
            if self.quiet_left_blocks >= QUIET_BLOCKS_TO_REPAIR {
                self.repair_channel = Some(0);
                self.quiet_left_blocks = 0;
            } else if self.quiet_right_blocks >= QUIET_BLOCKS_TO_REPAIR {
                self.repair_channel = Some(1);
                self.quiet_right_blocks = 0;
            }
        }

        if let Some(quiet_channel) = self.repair_channel {
            for frame in self.block[..complete_samples].chunks_exact_mut(2) {
                let active_sample = frame[1 - quiet_channel];
                frame[0] = active_sample;
                frame[1] = active_sample;
            }
        }
        true
    }
}

impl<S> Iterator for AutoStereoBalance<S>
where
    S: Source<Item = f32>,
{
    type Item = f32;

    fn next(&mut self) -> Option<Self::Item> {
        if self.position >= self.block.len() && !self.load_block() {
            return None;
        }
        let sample = self.block[self.position];
        self.position += 1;
        Some(sample)
    }

    fn size_hint(&self) -> (usize, Option<usize>) {
        (0, None)
    }
}

impl<S> Source for AutoStereoBalance<S>
where
    S: Source<Item = f32>,
{
    fn current_frame_len(&self) -> Option<usize> {
        self.input.current_frame_len()
    }

    fn channels(&self) -> u16 {
        self.input.channels()
    }

    fn sample_rate(&self) -> u32 {
        self.input.sample_rate()
    }

    fn total_duration(&self) -> Option<Duration> {
        self.input.total_duration()
    }

    fn try_seek(&mut self, position: Duration) -> Result<(), rodio::source::SeekError> {
        self.block.clear();
        self.position = 0;
        self.quiet_left_blocks = 0;
        self.quiet_right_blocks = 0;
        self.repair_channel = None;
        self.healthy_blocks = 0;
        self.input.try_seek(position)
    }
}

struct AudioLevelMeter<S> {
    input: S,
    level: Arc<AtomicU32>,
    square_sum: f64,
    sample_count: usize,
}

impl<S> Iterator for AudioLevelMeter<S>
where
    S: Source<Item = f32>,
{
    type Item = f32;

    fn next(&mut self) -> Option<Self::Item> {
        const METER_WINDOW_SAMPLES: usize = 4096;
        let sample = self.input.next()?;
        self.square_sum += f64::from(sample) * f64::from(sample);
        self.sample_count += 1;
        if self.sample_count >= METER_WINDOW_SAMPLES {
            let rms = (self.square_sum / self.sample_count as f64).sqrt() as f32;
            self.level.store(rms.to_bits(), Ordering::Relaxed);
            self.square_sum = 0.0;
            self.sample_count = 0;
        }
        Some(sample)
    }

    fn size_hint(&self) -> (usize, Option<usize>) {
        (0, None)
    }
}

impl<S> Source for AudioLevelMeter<S>
where
    S: Source<Item = f32>,
{
    fn current_frame_len(&self) -> Option<usize> {
        self.input.current_frame_len()
    }

    fn channels(&self) -> u16 {
        self.input.channels()
    }

    fn sample_rate(&self) -> u32 {
        self.input.sample_rate()
    }

    fn total_duration(&self) -> Option<Duration> {
        self.input.total_duration()
    }

    fn try_seek(&mut self, position: Duration) -> Result<(), rodio::source::SeekError> {
        self.square_sum = 0.0;
        self.sample_count = 0;
        self.level.store(0.0f32.to_bits(), Ordering::Relaxed);
        self.input.try_seek(position)
    }
}

impl<S> Iterator for SoftLimiter<S>
where
    S: Source<Item = f32>,
{
    type Item = f32;

    fn next(&mut self) -> Option<Self::Item> {
        self.input.next().map(soft_limit)
    }

    fn size_hint(&self) -> (usize, Option<usize>) {
        (0, None)
    }
}

impl<S> Source for SoftLimiter<S>
where
    S: Source<Item = f32>,
{
    fn current_frame_len(&self) -> Option<usize> {
        self.input.current_frame_len()
    }

    fn channels(&self) -> u16 {
        self.input.channels()
    }

    fn sample_rate(&self) -> u32 {
        self.input.sample_rate()
    }

    fn total_duration(&self) -> Option<Duration> {
        self.input.total_duration()
    }

    fn try_seek(&mut self, position: Duration) -> Result<(), rodio::source::SeekError> {
        self.input.try_seek(position)
    }
}

fn bass_boost_source<S>(source: S) -> impl Source<Item = f32>
where
    S: Source<Item = f32> + Send + 'static,
{
    let buffered = source.buffered();
    let bass = buffered.clone().low_pass(320).amplify(4.5);
    let sub = buffered.clone().low_pass(120).amplify(1.6);
    SoftLimiter {
        input: buffered.mix(bass).mix(sub).amplify(1.6),
    }
}

fn append_track_audio<R>(sink: &Sink, source: Decoder<R>, bass_boost: bool) -> Arc<AtomicU32>
where
    R: Read + Seek + Send + Sync + 'static,
{
    let level = Arc::new(AtomicU32::new(0.0f32.to_bits()));
    if bass_boost {
        append_metered_audio(
            sink,
            bass_boost_source(source.convert_samples::<f32>()),
            level.clone(),
        );
    } else {
        append_metered_audio(sink, source.convert_samples::<f32>(), level.clone());
    }
    level
}

fn append_metered_audio<S>(sink: &Sink, source: S, level: Arc<AtomicU32>)
where
    S: Source<Item = f32> + Send + 'static,
{
    sink.append(AudioLevelMeter {
        input: AutoStereoBalance::new(source),
        level,
        square_sum: 0.0,
        sample_count: 0,
    });
}

fn equal_power_transition_gains(progress: f32, outgoing_rms: f32, incoming_rms: f32) -> (f32, f32) {
    let angle = progress.clamp(0.0, 1.0) * std::f32::consts::FRAC_PI_2;
    let outgoing = angle.cos();
    let incoming = angle.sin();
    let level_match = if outgoing_rms > 0.005 && incoming_rms > 0.005 {
        (outgoing_rms / incoming_rms).clamp(0.5, 2.0)
    } else {
        1.0
    };
    let incoming = incoming * level_match;
    let normalization = (outgoing * outgoing + incoming * incoming)
        .sqrt()
        .max(f32::EPSILON);
    (outgoing / normalization, incoming / normalization)
}

fn auto_dj_transition_duration(track_duration: Duration) -> Duration {
    if track_duration < Duration::from_secs(8) {
        return track_duration / 3;
    }
    let preferred =
        (track_duration.as_secs_f32() * 0.04).clamp(4.0, DEFAULT_AUTO_TRANSITION.as_secs_f32());
    Duration::from_secs_f32(preferred).min(track_duration / 3)
}

fn sync_remote_library() -> Result<Vec<Track>, String> {
    let http = ureq::AgentBuilder::new()
        .timeout_connect(Duration::from_secs(15))
        .timeout_read(Duration::from_secs(30))
        .build();
    let response = http
        .get(RELEASE_API)
        .set("User-Agent", USER_AGENT)
        .set("Accept", "application/vnd.github+json")
        .call()
        .map_err(|error| format!("Nie mozna pobrac listy utworow z GitHub: {error}"))?;
    let release = response
        .into_json::<serde_json::Value>()
        .map_err(|error| format!("Nieprawidlowa odpowiedz GitHub: {error}"))?;
    let assets = release["assets"]
        .as_array()
        .ok_or_else(|| "Wydanie GitHub nie zawiera listy assetow".to_owned())?;
    let mut tracks = Vec::new();
    for asset in assets {
        let Some(name) = asset["name"].as_str() else {
            continue;
        };
        if !name.to_ascii_lowercase().ends_with(".mp3") {
            continue;
        }
        let safe_name = Path::new(name)
            .file_name()
            .filter(|file_name| file_name.to_string_lossy() == name)
            .ok_or_else(|| format!("Niebezpieczna nazwa assetu: {name}"))?;
        let url = asset["browser_download_url"]
            .as_str()
            .filter(|url| url.starts_with("https://"))
            .ok_or_else(|| format!("Brak poprawnego adresu assetu {name}"))?;
        let size = asset["size"]
            .as_u64()
            .ok_or_else(|| format!("Brak rozmiaru assetu {name}"))?;
        if let Some(track) = Track::from_asset(safe_name.to_string_lossy().as_ref(), url, size) {
            tracks.push(track);
        }
    }
    if tracks.is_empty() {
        return Err("W wydaniu GitHub nie znaleziono plikow MP3".to_owned());
    }
    tracks.sort_by(|left, right| left.filename.cmp(&right.filename));
    Ok(tracks)
}

#[derive(Clone)]
struct Track {
    title: String,
    artist: String,
    filename: String,
    url: String,
    size: u64,
}

impl Track {
    fn from_asset(name: &str, url: &str, size: u64) -> Option<Self> {
        let filename = Path::new(name).file_name()?.to_string_lossy().into_owned();
        let stem = Path::new(&filename)
            .file_stem()?
            .to_string_lossy()
            .to_string();
        let mut readable = stem
            .trim_start_matches(|character: char| character.is_ascii_digit())
            .to_owned();
        readable = readable
            .trim_start_matches(|character: char| matches!(character, '.' | '-' | '_' | ' '))
            .to_owned();
        readable = readable
            .replace(".-.", " - ")
            .replace('.', " ")
            .replace('_', " ");
        let readable = readable.split_whitespace().collect::<Vec<_>>().join(" ");

        let parts: Vec<_> = readable.split(" - ").map(str::trim).collect();
        let title = if parts.len() >= 3
            && parts[0].eq_ignore_ascii_case("Mix")
            && parts[1].eq_ignore_ascii_case("DJ")
        {
            parts[2..].join(" - ")
        } else if parts.len() >= 2 {
            parts[1..].join(" - ")
        } else {
            readable
        };
        let title = if title.trim().is_empty() {
            "Nieznany utwor".to_owned()
        } else {
            title.trim().to_owned()
        };
        Some(Self {
            title,
            artist: String::new(),
            filename,
            url: url.to_owned(),
            size,
        })
    }
}

struct PlayerApp {
    tracks: Vec<Track>,
    filtered: Vec<usize>,
    selected: Option<usize>,
    current: Option<usize>,
    search: String,
    volume: f32,
    sink: Option<Sink>,
    stream_error: Option<Arc<Mutex<Option<String>>>>,
    _stream: Option<OutputStream>,
    handle: Option<OutputStreamHandle>,
    auto_next: bool,
    shuffle: bool,
    bass_boost: bool,
    status: String,
    queue: Vec<usize>,
    outgoing: Option<Sink>,
    level_meter: Option<Arc<AtomicU32>>,
    outgoing_level_meter: Option<Arc<AtomicU32>>,
    crossfade_started: Option<Instant>,
    crossfade_duration: Duration,
    auto_transition_attempted_for: Option<usize>,
    duration: Option<Duration>,
    saved_position: Duration,
    position_offset: Duration,
    last_state_save: Instant,
    resume_pending: Option<SavedPlayback>,
    sync_events: Receiver<SyncEvent>,
    seek_preview: Option<f32>,
}

impl PlayerApp {
    fn new() -> Self {
        let mut status = "Laczenie z katalogiem utworow GitHub...".to_owned();
        let saved_playback = match load_playback_state() {
            Ok(saved) => saved,
            Err(error) => {
                status = error;
                None
            }
        };
        let tracks = Vec::new();
        let filtered = Vec::new();

        let (stream, handle, audio_status) = match OutputStream::try_default() {
            Ok((stream, handle)) => (Some(stream), Some(handle), None),
            Err(error) => (None, None, Some(format!("Brak urzadzenia audio: {error}"))),
        };
        #[cfg(windows)]
        driver_override::slam_master_to_max();
        if let Some(audio_status) = audio_status {
            status = audio_status;
        }
        let (sync_sender, sync_events) = mpsc::channel();
        thread::spawn(move || match sync_remote_library() {
            Ok(tracks) => {
                let _ = sync_sender.send(SyncEvent::Complete(tracks));
            }
            Err(error) => {
                let _ = sync_sender.send(SyncEvent::Failed(error));
            }
        });

        let mut app = Self {
            tracks,
            filtered,
            selected: None,
            current: None,
            search: String::new(),
            volume: 0.8,
            sink: None,
            stream_error: None,
            _stream: stream,
            handle,
            auto_next: true,
            shuffle: false,
            bass_boost: false,
            status,
            queue: Vec::new(),
            outgoing: None,
            level_meter: None,
            outgoing_level_meter: None,
            crossfade_started: None,
            crossfade_duration: Duration::ZERO,
            auto_transition_attempted_for: None,
            duration: None,
            saved_position: Duration::ZERO,
            position_offset: Duration::ZERO,
            last_state_save: Instant::now(),
            resume_pending: saved_playback.clone(),
            sync_events,
            seek_preview: None,
        };
        if let Some(saved) = saved_playback {
            app.bass_boost = saved.bass_boost;
            app.shuffle = saved.shuffle;
        }
        app
    }

    fn refresh_filter(&mut self) {
        let needle = self.search.to_lowercase();
        self.filtered = self
            .tracks
            .iter()
            .enumerate()
            .filter(|(_, track)| {
                needle.is_empty()
                    || track.title.to_lowercase().contains(&needle)
                    || track.artist.to_lowercase().contains(&needle)
            })
            .map(|(index, _)| index)
            .collect();
    }

    fn play_index(&mut self, index: usize) {
        self.play_index_at(index, Duration::ZERO, false);
        self.rebuild_queue();
    }

    fn play_index_at(&mut self, index: usize, position: Duration, paused: bool) {
        let Some(track) = self.tracks.get(index) else {
            return;
        };
        let title = track.title.clone();
        let url = track.url.clone();
        let size = track.size;
        let remote = match RemoteMp3::new(url, size) {
            Ok(remote) => remote,
            Err(error) => {
                self.status = format!("Nie mozna otworzyc strumienia {title}: {error}");
                return;
            }
        };
        let stream_error = remote.stream_error.clone();
        let mut source = match Decoder::new(remote) {
            Ok(source) => source,
            Err(error) => {
                self.status = format!("Nie mozna odtworzyc utworu {title}: {error}");
                return;
            }
        };
        let duration = source.total_duration();
        let position = duration
            .map(|duration| position.min(duration.saturating_sub(Duration::from_millis(500))))
            .unwrap_or(position);
        if position > Duration::ZERO {
            if let Err(error) = source.try_seek(position) {
                self.status = format!("Nie mozna przewinac utworu: {error}");
                return;
            }
        }

        let Some(handle) = &self.handle else {
            self.status = "Brak dostepnego urzadzenia audio".to_owned();
            return;
        };
        let sink = match Sink::try_new(handle) {
            Ok(sink) => sink,
            Err(error) => {
                self.status = format!("Nie mozna uruchomic odtwarzania: {error}");
                return;
            }
        };
        sink.set_volume(self.volume);
        let level_meter = append_track_audio(&sink, source, self.bass_boost);
        if paused {
            sink.pause();
        }
        if let Some(previous) = self.sink.take() {
            previous.stop();
        }
        if let Some(previous) = self.outgoing.take() {
            previous.stop();
        }
        self.sink = Some(sink);
        self.level_meter = Some(level_meter);
        self.stream_error = Some(stream_error);
        self.current = Some(index);
        self.duration = duration;
        self.saved_position = position;
        self.position_offset = position;
        self.outgoing = None;
        self.outgoing_level_meter = None;
        self.crossfade_started = None;
        self.auto_transition_attempted_for = None;
        self.seek_preview = None;
    }

    fn toggle_playback(&mut self) {
        if let Some(sink) = &self.sink {
            if sink.is_paused() {
                sink.play();
                if let Some(outgoing) = &self.outgoing {
                    outgoing.play();
                }
            } else {
                sink.pause();
                if let Some(outgoing) = &self.outgoing {
                    outgoing.pause();
                }
            }
        } else if let Some(index) = self
            .current
            .or(self.selected)
            .or_else(|| self.filtered.first().copied())
        {
            self.play_index_at(index, self.saved_position, false);
            self.rebuild_queue();
        }
    }

    fn rebuild_queue(&mut self) {
        self.queue = make_queue(&self.filtered, self.current, self.shuffle);
    }

    fn current_position(&self) -> Duration {
        self.sink
            .as_ref()
            .map(|sink| sink.get_pos().saturating_add(self.position_offset))
            .unwrap_or(self.saved_position)
    }

    fn start_crossfade(&mut self, index: usize, fade: Duration) -> Result<(), String> {
        let Some(track) = self.tracks.get(index) else {
            return Err("Nie znaleziono wybranego utworu".to_owned());
        };
        let title = track.title.clone();
        let remote = RemoteMp3::new(track.url.clone(), track.size)
            .map_err(|error| format!("Nie mozna otworzyc strumienia {title}: {error}"))?;
        let stream_error = remote.stream_error.clone();
        let source = Decoder::new(remote)
            .map_err(|error| format!("Nie mozna zdekodowac utworu {title}: {error}"))?;
        let duration = source.total_duration();
        let Some(handle) = &self.handle else {
            return Err("Brak dostepnego urzadzenia audio".to_owned());
        };
        let incoming = Sink::try_new(handle)
            .map_err(|error| format!("Nie mozna uruchomic odtwarzania: {error}"))?;
        let has_outgoing = self.sink.as_ref().is_some_and(|sink| !sink.empty());
        let outgoing_remaining = self
            .duration
            .map(|duration| duration.saturating_sub(self.current_position()))
            .unwrap_or(fade);
        let incoming_duration = duration.unwrap_or(fade);
        let effective_fade = if has_outgoing {
            fade.min(outgoing_remaining).min(incoming_duration)
        } else {
            Duration::ZERO
        };
        incoming.set_volume(if effective_fade.is_zero() {
            self.volume
        } else {
            0.0
        });
        let incoming_level_meter = append_track_audio(&incoming, source, self.bass_boost);
        if let Some(outgoing) = self.outgoing.take() {
            outgoing.stop();
        }
        self.outgoing_level_meter = None;
        if let Some(old) = self.sink.take() {
            if !effective_fade.is_zero() && !old.empty() {
                old.set_volume(self.volume);
                self.outgoing = Some(old);
                self.outgoing_level_meter = self.level_meter.take();
            } else {
                old.stop();
                self.level_meter = None;
            }
        }
        self.sink = Some(incoming);
        self.level_meter = Some(incoming_level_meter);
        self.stream_error = Some(stream_error);
        self.current = Some(index);
        self.selected = Some(index);
        self.duration = duration;
        self.saved_position = Duration::ZERO;
        self.position_offset = Duration::ZERO;
        self.crossfade_started = (!effective_fade.is_zero()).then(Instant::now);
        self.crossfade_duration = effective_fade;
        self.auto_transition_attempted_for = None;
        Ok(())
    }

    fn next_track(&mut self, fade: Duration) {
        if self.filtered.is_empty() {
            return;
        }
        if self.queue.is_empty() || self.current.is_none() {
            self.rebuild_queue();
        }
        let Some(next) = self.queue.first().copied() else {
            return;
        };
        match self.start_crossfade(next, fade) {
            Ok(()) => {
                self.queue.remove(0);
            }
            Err(error) => self.status = error,
        }
    }

    fn maybe_start_auto_transition(&mut self) {
        if !self.auto_next || self.crossfade_started.is_some() {
            return;
        }
        let Some(index) = self.current else {
            return;
        };
        if self.auto_transition_attempted_for == Some(index) {
            return;
        }
        if self.sink.as_ref().map_or(true, Sink::is_paused) {
            return;
        }
        let Some(duration) = self.duration else {
            return;
        };
        let transition_duration = auto_dj_transition_duration(duration);
        let remaining = duration.saturating_sub(self.current_position());
        if remaining > transition_duration {
            return;
        }
        self.auto_transition_attempted_for = Some(index);
        self.next_track(transition_duration);
        if self.current != Some(index) {
            self.status = format!(
                "Auto DJ: płynne przejście {} s",
                self.crossfade_duration.as_secs()
            );
        }
    }

    fn previous_track(&mut self) {
        if self.filtered.is_empty() {
            return;
        }
        let prev = match self.current {
            Some(current) => self
                .filtered
                .iter()
                .position(|&i| i == current)
                .and_then(|position| {
                    position
                        .checked_sub(1)
                        .and_then(|p| self.filtered.get(p).copied())
                })
                .unwrap_or(*self.filtered.last().unwrap()),
            None => self.filtered[0],
        };
        self.play_index(prev);
    }

    fn stop(&mut self) {
        if let Some(sink) = &self.sink {
            self.saved_position = self.current_position();
            sink.stop();
        }
        if let Some(outgoing) = self.outgoing.take() {
            outgoing.stop();
        }
        self.level_meter = None;
        self.outgoing_level_meter = None;
        self.crossfade_started = None;
        self.sink = None;
    }

    fn restore_playback(&mut self, saved: SavedPlayback) {
        let index = self
            .tracks
            .iter()
            .position(|track| track.filename == saved.filename);
        if let Some(index) = index {
            self.current = Some(index);
            self.selected = Some(index);
            self.duration = None;
            self.saved_position = saved.position;
            self.status = format!(
                "Gotowy do wznowienia: {} ({})",
                self.tracks[index].title,
                format_time(self.saved_position)
            );
        } else {
            self.resume_pending = Some(saved);
            self.status = "Zapamietano pozycje; oczekiwanie na pobranie utworu".to_owned();
        }
        self.rebuild_queue();
    }

    fn save_playback_state(&mut self) -> Result<(), String> {
        let Some(index) = self.current else {
            self.last_state_save = Instant::now();
            return Ok(());
        };
        let position = self.current_position();
        let filename = self.tracks[index].filename.clone();
        let state = serde_json::json!({
            "filename": filename,
            "position_ms": position.as_millis() as u64,
            "bass_boost": self.bass_boost,
            "shuffle": self.shuffle,
        });
        let path = playback_state_path();
        let parent = path
            .parent()
            .ok_or_else(|| "Nie mozna ustalic katalogu stanu odtwarzacza".to_owned())?;
        fs::create_dir_all(parent)
            .map_err(|error| format!("Nie mozna utworzyc katalogu stanu: {error}"))?;
        let temporary = path.with_extension("json.tmp");
        fs::write(
            &temporary,
            serde_json::to_vec(&state).map_err(|error| error.to_string())?,
        )
        .map_err(|error| format!("Nie mozna zapisac stanu odtwarzacza: {error}"))?;
        if path.exists() {
            fs::remove_file(&path)
                .map_err(|error| format!("Nie mozna zastapic stanu odtwarzacza: {error}"))?;
        }
        fs::rename(&temporary, &path)
            .map_err(|error| format!("Nie mozna zatwierdzic stanu odtwarzacza: {error}"))?;
        self.saved_position = position;
        self.last_state_save = Instant::now();
        Ok(())
    }

    fn load_remote_tracks(&mut self, tracks: Vec<Track>) {
        self.tracks = tracks;
        self.current = None;
        self.selected = None;
        self.refresh_filter();
        self.rebuild_queue();
        if let Some(saved) = self.resume_pending.take() {
            if self
                .tracks
                .iter()
                .any(|track| track.filename == saved.filename)
            {
                self.restore_playback(saved);
            } else {
                self.resume_pending = Some(saved);
            }
        }
    }
}

impl eframe::App for PlayerApp {
    fn update(&mut self, ctx: &egui::Context, _frame: &mut eframe::Frame) {
        ctx.request_repaint_after(Duration::from_millis(100));

        while let Ok(event) = self.sync_events.try_recv() {
            match event {
                SyncEvent::Complete(tracks) => {
                    self.load_remote_tracks(tracks);
                    if self.resume_pending.is_some() {
                        self.status =
                            "Zapisany utwor nie jest juz dostepny w bibliotece".to_owned();
                    } else if self.sink.is_none() && self.current.is_some() {
                        let track = &self.tracks[self.current.unwrap()];
                        self.status = format!(
                            "Gotowy do wznowienia: {} ({})",
                            track.title,
                            format_time(self.saved_position)
                        );
                    } else {
                        self.status = format!(
                            "Katalog gotowy: {} utworow; streaming GitHub",
                            self.tracks.len()
                        );
                    }
                }
                SyncEvent::Failed(error) => {
                    self.status = error;
                }
            }
        }

        if let Some(error) = self
            .stream_error
            .as_ref()
            .and_then(|stream_error| stream_error.lock().ok()?.take())
        {
            self.status = format!("Blad streamingu MP3: {error}");
        }

        if let Some(started) = self.crossfade_started {
            let progress = (started.elapsed().as_secs_f32()
                / self.crossfade_duration.as_secs_f32())
            .clamp(0.0, 1.0);
            let read_rms = |meter: &Option<Arc<AtomicU32>>| {
                meter
                    .as_ref()
                    .map(|meter| f32::from_bits(meter.load(Ordering::Relaxed)))
                    .unwrap_or_default()
            };
            let (outgoing_gain, incoming_gain) = equal_power_transition_gains(
                progress,
                read_rms(&self.outgoing_level_meter),
                read_rms(&self.level_meter),
            );
            if let Some(incoming) = &self.sink {
                incoming.set_volume(self.volume * incoming_gain);
            }
            if let Some(outgoing) = &self.outgoing {
                outgoing.set_volume(self.volume * outgoing_gain);
            }
            if progress >= 1.0 {
                if let Some(outgoing) = self.outgoing.take() {
                    outgoing.stop();
                }
                self.outgoing_level_meter = None;
                self.crossfade_started = None;
            }
        }

        self.maybe_start_auto_transition();
        let ended = self.sink.as_ref().is_some_and(|sink| sink.empty());
        if ended && self.auto_next && self.crossfade_started.is_none() {
            self.next_track(Duration::ZERO);
        } else if ended {
            self.saved_position = self.duration.unwrap_or_default();
            self.sink = None;
            self.level_meter = None;
        }

        if self.last_state_save.elapsed() >= Duration::from_secs(2) {
            if let Err(error) = self.save_playback_state() {
                self.status = error;
            }
        }

        egui::SidePanel::left("navigation")
            .resizable(false)
            .exact_width(180.0)
            .show(ctx, |ui| {
                ui.add_space(12.0);
                ui.heading("Traktor Mixy");
                ui.add_space(18.0);
                ui.label(
                    egui::RichText::new("KOLEJKA")
                        .color(egui::Color32::from_rgb(150, 150, 150))
                        .small(),
                );
                ui.add_space(6.0);
                if self.queue.is_empty() {
                    self.rebuild_queue();
                }
                let queue_preview = self.queue.iter().take(9).copied().collect::<Vec<_>>();
                for index in queue_preview {
                    if let Some(track) = self.tracks.get(index) {
                        let label = track.title.clone();
                        if ui
                            .add(
                                egui::Button::new(label)
                                    .fill(egui::Color32::from_rgb(24, 24, 24))
                                    .min_size(egui::vec2(160.0, 32.0)),
                            )
                            .clicked()
                        {
                            match self.start_crossfade(index, MANUAL_DJ_TRANSITION) {
                                Ok(()) => self.queue.retain(|&queued| queued != index),
                                Err(error) => self.status = error,
                            }
                        }
                    }
                }
                ui.add_space(12.0);
                ui.separator();
                ui.label(format!("{} utworów", self.tracks.len()));
                if !self.status.is_empty() {
                    ui.add_space(8.0);
                    ui.small(&self.status);
                }
            });

        egui::CentralPanel::default().show(ctx, |ui| {
            ui.horizontal(|ui| {
                ui.heading("Traktor Mixy");
                ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                    ui.label(format!("{} utworów", self.tracks.len()));
                });
            });

            ui.add_space(8.0);
            ui.horizontal(|ui| {
                let response = ui.add(
                    egui::TextEdit::singleline(&mut self.search)
                        .hint_text("Szukaj wykonawcy lub utworu"),
                );
                if response.changed() {
                    self.refresh_filter();
                    self.rebuild_queue();
                }

                let shuffle_fill = if self.shuffle {
                    egui::Color32::from_rgb(30, 215, 96)
                } else {
                    egui::Color32::from_gray(58)
                };
                if ui
                    .add(
                        egui::Button::new(icon(0xf074, 16.0))
                            .min_size(egui::vec2(34.0, 34.0))
                            .fill(shuffle_fill),
                    )
                    .on_hover_text("Tasowanie")
                    .clicked()
                {
                    self.shuffle = !self.shuffle;
                    self.rebuild_queue();
                }

                let auto_fill = if self.auto_next {
                    egui::Color32::from_rgb(30, 215, 96)
                } else {
                    egui::Color32::from_gray(58)
                };
                if ui
                    .add(
                        egui::Button::new(icon(0xf363, 16.0))
                            .min_size(egui::vec2(34.0, 34.0))
                            .fill(auto_fill),
                    )
                    .on_hover_text("Automatycznie następny utwor")
                    .clicked()
                {
                    self.auto_next = !self.auto_next;
                }

                if ui
                    .add(egui::Button::new(icon(0xf0a1, 16.0)).min_size(egui::vec2(34.0, 34.0)))
                    .on_hover_text("Losuj utwor")
                    .clicked()
                    && !self.filtered.is_empty()
                {
                    let mut indexes = self.filtered.clone();
                    indexes.shuffle(&mut rand::thread_rng());
                    self.play_index(indexes[0]);
                }
            });

            ui.add_space(8.0);
            ui.horizontal(|ui| {
                if ui
                    .add(egui::Button::new(icon(0xf04a, 18.0)).min_size(egui::vec2(42.0, 36.0)))
                    .on_hover_text("Poprzedni")
                    .clicked()
                {
                    self.previous_track();
                }

                let playing = self.sink.as_ref().is_some_and(|sink| !sink.is_paused());
                let play_fill = if playing {
                    egui::Color32::from_rgb(30, 215, 96)
                } else {
                    egui::Color32::from_gray(58)
                };
                if ui
                    .add(
                        egui::Button::new(icon(if playing { 0xf04c } else { 0xf04b }, 18.0))
                            .min_size(egui::vec2(46.0, 36.0))
                            .fill(play_fill),
                    )
                    .clicked()
                {
                    self.toggle_playback();
                }

                if ui
                    .add(egui::Button::new(icon(0xf04e, 18.0)).min_size(egui::vec2(42.0, 36.0)))
                    .on_hover_text("Następny")
                    .clicked()
                {
                    self.next_track(MANUAL_DJ_TRANSITION);
                }
                if ui
                    .add(egui::Button::new(icon(0xf04d, 16.0)).min_size(egui::vec2(42.0, 36.0)))
                    .on_hover_text("Stop")
                    .clicked()
                {
                    self.stop();
                }

                ui.label("Głośność");
                let maximum = 8.0;
                if self.volume > maximum {
                    self.volume = maximum;
                }
                if ui
                    .add(egui::Slider::new(&mut self.volume, 0.0..=maximum).show_value(true))
                    .changed()
                {
                    if let Some(sink) = &self.sink {
                        sink.set_volume(self.volume);
                    }
                }
                let bass_fill = if self.bass_boost {
                    egui::Color32::from_rgb(30, 215, 96)
                } else {
                    egui::Color32::from_gray(58)
                };
                if ui
                    .add(
                        egui::Button::new(icon(0xf028, 16.0))
                            .min_size(egui::vec2(42.0, 34.0))
                            .fill(bass_fill),
                    )
                    .on_hover_text("Wzmocnienie niskich tonow z automatyczna kontrola poziomu")
                    .clicked()
                {
                    self.bass_boost = !self.bass_boost;
                    #[cfg(windows)]
                    if self.bass_boost {
                        driver_override::slam_master_to_max();
                    }
                    #[cfg(target_os = "android")]
                    if self.bass_boost {
                        android::slam_stream_volume();
                    }
                    if let Some(index) = self.current {
                        let position = self.current_position();
                        let paused = self.sink.as_ref().map(Sink::is_paused).unwrap_or(true);
                        self.play_index_at(index, position, paused);
                    }
                }
            });

            ui.horizontal(|ui| {
                let duration = self.duration.unwrap_or_default();
                let position = self.current_position();
                let mut seek_seconds = self
                    .seek_preview
                    .unwrap_or_else(|| position.as_secs_f32())
                    .min(duration.as_secs_f32());
                ui.label(
                    egui::RichText::new(format_time(position))
                        .small()
                        .color(egui::Color32::from_gray(170)),
                );
                let slider =
                    egui::Slider::new(&mut seek_seconds, 0.0..=duration.as_secs_f32().max(0.1))
                        .show_value(false)
                        .trailing_fill(true);
                let response = ui
                    .add_enabled(self.current.is_some() && duration > Duration::ZERO, slider)
                    .on_hover_text("Przewijanie utworu");
                if response.changed() {
                    self.seek_preview = Some(seek_seconds);
                }
                if response.drag_stopped() || response.clicked() {
                    if let Some(index) = self.current {
                        let paused = self.sink.as_ref().map(Sink::is_paused).unwrap_or(true);
                        self.play_index_at(index, Duration::from_secs_f32(seek_seconds), paused);
                    }
                }
                ui.label(
                    egui::RichText::new(format_time(duration))
                        .small()
                        .color(egui::Color32::from_gray(170)),
                );
            });

            ui.separator();

            egui::ScrollArea::vertical().show(ui, |ui| {
                egui::Grid::new("track_grid")
                    .striped(true)
                    .min_col_width(24.0)
                    .show(ui, |ui| {
                        ui.strong("Utwór");
                        ui.end_row();
                        let visible = self.filtered.clone();
                        for &index in &visible {
                            let title_name = {
                                let track = &self.tracks[index];
                                track.title.clone()
                            };
                            let active = self.current == Some(index);
                            let title_response = ui.selectable_label(active, &title_name);
                            if title_response.clicked() {
                                self.selected = Some(index);
                                self.play_index(index);
                            }
                            ui.end_row();
                        }
                    });
            });
        });
    }
}

impl Drop for PlayerApp {
    fn drop(&mut self) {
        let _ = self.save_playback_state();
    }
}

fn install_fonts(ctx: &egui::Context) {
    let mut fonts = egui::FontDefinitions::default();
    fonts.font_data.insert(
        "font-awesome".to_owned(),
        egui::FontData::from_static(include_bytes!("../assets/fa-solid-900.ttf")),
    );
    fonts.families.insert(
        egui::FontFamily::Name("font-awesome".into()),
        vec!["font-awesome".to_owned()],
    );
    ctx.set_fonts(fonts);
}

pub fn app_creator(cc: &eframe::CreationContext<'_>) -> Box<dyn eframe::App> {
    install_fonts(&cc.egui_ctx);
    #[cfg(target_os = "android")]
    android::slam_stream_volume();
    Box::new(PlayerApp::new())
}

pub fn native_options() -> eframe::NativeOptions {
    eframe::NativeOptions {
        viewport: egui::ViewportBuilder::default()
            .with_inner_size([980.0, 680.0])
            .with_title("Traktor Mixy")
            .with_icon(app_icon()),
        ..Default::default()
    }
}

/// Desktop entry point. `src/main.rs` is a thin wrapper over this.
pub fn run_desktop() -> eframe::Result<()> {
    eframe::run_native(
        "Traktor Mixy",
        native_options(),
        Box::new(app_creator),
    )
}

/// Android entry point. `android-activity`'s glue declares this symbol
/// (`extern "Rust"`), so exactly one definition may exist in the artifact.
#[cfg(target_os = "android")]
#[no_mangle]
pub extern "Rust" fn android_main(app: winit::platform::android::activity::AndroidApp) {
    android::run(app);
}

#[cfg(test)]
mod tests {
    use super::{make_queue, parse_playback_state, AutoStereoBalance, RemoteMp3, Track};
    use rodio::buffer::SamplesBuffer;
    use rodio::Source;
    use std::io::Read;
    use std::path::PathBuf;
    use std::time::Duration;

    #[test]
    fn displays_titles_from_github_asset_names() {
        let cases = [
            (
                "001.-.Mix.-.DJ.-.THE.BEST.OF.CYPIS.POMPAVIXASKLADANKAMIX.mp3",
                "THE BEST OF CYPIS POMPAVIXASKLADANKAMIX",
            ),
            (
                "004.-.CYPIS.-.AWARIA.NOSA.ABBERALL.REMIX.mp3",
                "AWARIA NOSA ABBERALL REMIX",
            ),
            (
                "027.-.Hokus.Pokus.-.Nayebany.cala.noc.prod.DJ.GranTi.mp3",
                "Nayebany cala noc prod DJ GranTi",
            ),
            (
                "028.-.Mix.-.DJ.-.Kizo.ft.Diiya.MI.POLSKA.VIXA.mp3",
                "Kizo ft Diiya MI POLSKA VIXA",
            ),
        ];

        for (filename, expected) in cases {
            let track = Track::from_asset(filename, "https://example.com/song.mp3", 1234)
                .expect("MP3 asset has a title");
            assert_eq!(track.title, expected, "{filename}");
            assert!(!track.title.trim().is_empty(), "{filename}");
            assert_eq!(track.filename, filename);
            assert_eq!(track.size, 1234);
        }
    }

    #[test]
    fn remote_stream_buffer_is_bounded_and_memory_only() {
        assert!(super::STREAM_CHUNK_SIZE <= 1024 * 1024);
        let stream = RemoteMp3::new("https://example.com/song.mp3".to_owned(), 4096)
            .expect("valid remote stream metadata");
        assert!(stream.chunk.is_empty());
        assert_eq!(stream.position, 0);
    }

    #[test]
    fn github_catalog_lists_assets_without_downloading_audio_when_configured() {
        if std::env::var_os("TRAKTOR_TEST_REMOTE_CATALOG").is_none() {
            return;
        }
        let tracks = super::sync_remote_library().expect("load GitHub release catalog");
        assert_eq!(tracks.len(), 61);
        assert!(tracks
            .iter()
            .all(|track| track.url.starts_with("https://") && track.size > 0));
    }

    #[test]
    fn sequential_queue_starts_after_current_without_reordering() {
        assert_eq!(make_queue(&[0, 1, 2, 3], Some(1), false), vec![2, 3, 0]);
    }

    #[test]
    fn shuffled_queue_contains_each_other_track_once_and_skips_current() {
        let queue = make_queue(&(0..61).collect::<Vec<_>>(), Some(24), true);
        assert_eq!(queue.len(), 60);
        assert!(!queue.contains(&24));
        let mut unique = queue.clone();
        unique.sort_unstable();
        assert_eq!(
            unique,
            (0..61).filter(|index| *index != 24).collect::<Vec<_>>()
        );
    }

    #[test]
    fn playback_state_restores_track_position_and_audio_preferences() {
        let state =
            br#"{"filename":"song.mp3","position_ms":123456,"bass_boost":true,"shuffle":true}"#;
        let saved = parse_playback_state(state)
            .expect("valid saved playback state")
            .expect("saved track exists");
        assert_eq!(saved.filename, "song.mp3");
        assert_eq!(saved.position, Duration::from_millis(123456));
        assert!(saved.bass_boost);
        assert!(saved.shuffle);
    }

    #[test]
    fn automatic_balance_preserves_normal_stereo() {
        let samples = (0..4096).flat_map(|_| [0.2f32, 0.1]).collect::<Vec<_>>();
        let output = AutoStereoBalance::new(SamplesBuffer::new(2, 44_100, samples))
            .take(4096)
            .collect::<Vec<_>>();
        assert_eq!(output[0], 0.2);
        assert_eq!(output[1], 0.1);
        assert_eq!(output[4094], 0.2);
        assert_eq!(output[4095], 0.1);
    }

    #[test]
    fn automatic_balance_repairs_a_persistently_silent_left_channel() {
        const FRAMES_PER_BLOCK: usize = 2048;
        const BLOCKS_TO_REPAIR: usize = 5;
        let samples = (0..FRAMES_PER_BLOCK * BLOCKS_TO_REPAIR)
            .flat_map(|_| [0.0f32, 0.2])
            .collect::<Vec<_>>();
        let output =
            AutoStereoBalance::new(SamplesBuffer::new(2, 44_100, samples)).collect::<Vec<_>>();
        let initial_block_end = FRAMES_PER_BLOCK * 2;
        let final_block_start = (BLOCKS_TO_REPAIR - 1) * initial_block_end;
        assert_eq!(output[0], 0.0);
        assert_eq!(output[1], 0.2);
        assert_eq!(output[final_block_start], 0.2);
        assert_eq!(output[final_block_start + 1], 0.2);
        assert_eq!(output[output.len() - 2], 0.2);
        assert_eq!(output[output.len() - 1], 0.2);
    }

    #[test]
    fn equal_power_transition_keeps_constant_power_and_matches_levels() {
        let (start_out, start_in) = super::equal_power_transition_gains(0.0, 0.2, 0.2);
        let (mid_out, mid_in) = super::equal_power_transition_gains(0.5, 0.2, 0.2);
        let (end_out, end_in) = super::equal_power_transition_gains(1.0, 0.2, 0.2);
        assert!(start_out > 0.9999 && start_in.abs() < 0.0001);
        assert!(end_out.abs() < 0.0001 && end_in > 0.9999);
        assert!((mid_out * mid_out + mid_in * mid_in - 1.0).abs() < 0.0001);

        let (_, quieter_incoming) = super::equal_power_transition_gains(0.5, 0.4, 0.2);
        let (quieter_outgoing, _) = super::equal_power_transition_gains(0.5, 0.2, 0.4);
        assert!(quieter_incoming > mid_in);
        assert!(quieter_outgoing > mid_out);
    }

    #[test]
    fn automatic_dj_transition_scales_to_track_length() {
        assert_eq!(
            super::auto_dj_transition_duration(Duration::from_secs(240)),
            Duration::from_secs(8)
        );
        assert_eq!(
            super::auto_dj_transition_duration(Duration::from_secs(60)),
            Duration::from_secs(4)
        );
        assert_eq!(
            super::auto_dj_transition_duration(Duration::from_secs(6)),
            Duration::from_secs(2)
        );
    }

    #[test]
    fn bass_limiter_preserves_quiet_audio_and_bounds_peaks() {
        assert_eq!(super::soft_limit(0.5), 0.5);
        assert_eq!(super::soft_limit(-0.5), -0.5);
        for sample in [-10.0, -2.0, -1.0, 0.82, 1.0, 2.0, 10.0] {
            assert!(super::soft_limit(sample).abs() <= 0.98);
        }
        assert!(super::soft_limit(2.0) > super::soft_limit(1.0));
    }

    #[test]
    fn bass_mode_increases_low_frequency_energy_without_clipping() {
        let source = rodio::source::SineWave::new(80.0)
            .amplify(0.1)
            .take_duration(Duration::from_millis(250));
        let output = super::bass_boost_source(source).collect::<Vec<_>>();
        let rms =
            (output.iter().map(|sample| sample * sample).sum::<f32>() / output.len() as f32).sqrt();
        assert!(
            rms > 0.1,
            "bass boost RMS should be measurably raised: {rms}"
        );
        assert!(output.iter().all(|sample| sample.abs() <= 0.98));
    }

    #[test]
    fn mp3_decoder_can_seek_before_audio_effects() {
        let Some(path) = std::env::var_os("TRAKTOR_TEST_MP3") else {
            return;
        };
        let path = PathBuf::from(path);
        let file = std::fs::File::open(&path).expect("open MP3 seek test asset");
        let mut decoder =
            rodio::Decoder::new(std::io::BufReader::new(file)).expect("decode MP3 seek test asset");
        let duration = decoder.total_duration().expect("MP3 reports duration");
        let target = Duration::from_secs(10).min(duration / 2);
        decoder
            .try_seek(target)
            .expect("seek before applying audio effects");
        assert!(decoder.next().is_some());

        let normal_file = std::fs::File::open(&path).expect("reopen MP3 for normal output");
        let normal = rodio::Decoder::new(std::io::BufReader::new(normal_file))
            .expect("decode normal MP3")
            .take_duration(Duration::from_secs(8))
            .convert_samples::<f32>()
            .collect::<Vec<_>>();
        let boosted_file = std::fs::File::open(&path).expect("reopen MP3 for bass output");
        let boosted = super::bass_boost_source(
            rodio::Decoder::new(std::io::BufReader::new(boosted_file))
                .expect("decode boosted MP3")
                .take_duration(Duration::from_secs(8))
                .convert_samples::<f32>(),
        )
        .collect::<Vec<_>>();
        let rms = |samples: &[f32]| {
            (samples.iter().map(|sample| sample * sample).sum::<f32>() / samples.len() as f32)
                .sqrt()
        };
        assert!(
            rms(&boosted) > rms(&normal),
            "Bass Boost should raise measured RMS"
        );
        assert!(boosted.iter().all(|sample| sample.abs() <= 0.98));
    }

    #[test]
    fn remote_mp3_stream_decodes_and_seeks_when_configured() {
        let (Some(url), Some(size)) = (
            std::env::var_os("TRAKTOR_TEST_REMOTE_MP3_URL"),
            std::env::var_os("TRAKTOR_TEST_REMOTE_MP3_SIZE"),
        ) else {
            return;
        };
        let size = size
            .to_string_lossy()
            .parse::<u64>()
            .expect("remote test asset size is numeric");
        let mut decoder = rodio::Decoder::new(
            RemoteMp3::new(url.to_string_lossy().into_owned(), size)
                .expect("create remote range stream"),
        )
        .expect("decode MP3 directly from GitHub byte ranges");
        let duration = decoder
            .total_duration()
            .expect("remote MP3 reports its duration");
        let target = Duration::from_secs(10).min(duration / 2);
        decoder
            .try_seek(target)
            .expect("seek via remote byte-range requests");
        assert!(decoder.next().is_some());
    }

    #[test]
    fn remote_asset_reads_only_a_bounded_range_when_configured() {
        let (Some(url), Some(size)) = (
            std::env::var_os("TRAKTOR_TEST_REMOTE_MP3_URL"),
            std::env::var_os("TRAKTOR_TEST_REMOTE_MP3_SIZE"),
        ) else {
            return;
        };
        let size = size
            .to_string_lossy()
            .parse::<u64>()
            .expect("remote test asset size is numeric");
        let mut remote = RemoteMp3::new(url.to_string_lossy().into_owned(), size)
            .expect("create remote range reader");
        let mut sample = [0; 1024];
        remote
            .read_exact(&mut sample)
            .expect("read first MP3 bytes");
        assert_eq!(remote.position, sample.len() as u64);
        assert!(remote.chunk.len() as u64 <= super::STREAM_CHUNK_SIZE);
        assert!((remote.chunk.len() as u64) < size);
    }
}
