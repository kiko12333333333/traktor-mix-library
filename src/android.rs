//! Android platform glue: the volume slam that pins the music stream to its
//! maximum, plus the private data dir the player stores its state in.
//!
//! `android-activity`'s native-activity glue initializes `ndk_context` (JVM +
//! activity jobject) on the thread that then calls `android_main`, so every
//! call below is legal from that thread and from threads it spawns.

use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::OnceLock;
use std::thread;
use std::time::Duration;

use jni::objects::{JObject, JValue};
use jni::JavaVM;

/// `AudioManager.STREAM_MUSIC`
const STREAM_MUSIC: i32 = 3;
/// `AudioManager.ADJUST_UNMUTE`
const ADJUST_UNMUTE: i32 = 2;
/// Plain volume set, no UI popup.
const FLAG_NONE: i32 = 0;

static DATA_DIR: OnceLock<PathBuf> = OnceLock::new();
static SLAM_IN_FLIGHT: AtomicBool = AtomicBool::new(false);

pub fn set_data_dir(dir: PathBuf) {
    let _ = DATA_DIR.set(dir);
}

pub fn app_data_dir() -> Option<PathBuf> {
    DATA_DIR.get().cloned()
}

/// Fires the volume slam on a worker thread. Re-entrant calls are dropped so
/// hammering the bass-boost toggle cannot stack retry loops.
pub fn slam_stream_volume() {
    if SLAM_IN_FLIGHT.swap(true, Ordering::SeqCst) {
        return;
    }
    thread::spawn(|| {
        // Audio focus and the activity resume land after the stream opens, so
        // early attempts can legitimately no-op. 40 x 400ms = ~16s of runway.
        for attempt in 0..40u32 {
            match slam_once() {
                Ok(()) => break,
                Err(_) if attempt < 39 => thread::sleep(Duration::from_millis(400)),
                Err(_) => break,
            }
        }
        SLAM_IN_FLIGHT.store(false, Ordering::SeqCst);
    });
}

fn slam_once() -> Result<(), String> {
    let ctx = ndk_context::android_context();
    let vm = unsafe { JavaVM::from_raw(ctx.vm().cast()) }
        .map_err(|error| format!("JavaVM::from_raw: {error}"))?;
    let mut env = vm
        .attach_current_thread()
        .map_err(|error| format!("attach_current_thread: {error}"))?;

    // Borrowed global ref owned by the activity: valid for the process lifetime,
    // so it must never be deleted as a local ref.
    let context = unsafe { JObject::from_raw(ctx.context() as jni::sys::jobject) };

    let context_class = env
        .get_object_class(&context)
        .map_err(|error| format!("get_object_class(context): {error}"))?;
    let audio_service = env
        .get_static_field(&context_class, "AUDIO_SERVICE", "Ljava/lang/String;")
        .and_then(|value| value.l())
        .map_err(|error| format!("AUDIO_SERVICE: {error}"))?;

    let audio_manager = env
        .call_method(
            &context,
            "getSystemService",
            "(Ljava/lang/String;)Ljava/lang/Object;",
            &[JValue::Object(&audio_service)],
        )
        .and_then(|value| value.l())
        .map_err(|error| format!("getSystemService: {error}"))?;

    let max = env
        .call_method(
            &audio_manager,
            "getStreamMaxVolume",
            "(I)I",
            &[JValue::Int(STREAM_MUSIC)],
        )
        .and_then(|value| value.i())
        .map_err(|error| format!("getStreamMaxVolume: {error}"))?;

    // Unmute before raising: a muted stream keeps its index and stays silent.
    let _ = env.call_method(
        &audio_manager,
        "adjustStreamVolume",
        "(III)V",
        &[
            JValue::Int(STREAM_MUSIC),
            JValue::Int(ADJUST_UNMUTE),
            JValue::Int(FLAG_NONE),
        ],
    );
    env.exception_clear().ok();

    env.call_method(
        &audio_manager,
        "setStreamVolume",
        "(III)V",
        &[
            JValue::Int(STREAM_MUSIC),
            JValue::Int(max),
            JValue::Int(FLAG_NONE),
        ],
    )
    .map_err(|error| format!("setStreamVolume: {error}"))?;

    if env.exception_check().unwrap_or(false) {
        env.exception_clear().ok();
        return Err("setStreamVolume threw (fixed-volume device or DND)".to_owned());
    }

    Ok(())
}

/// Boots the player and hands the Android event loop to winit/eframe. eframe
/// has no Android entry of its own, so the `AndroidApp` must arrive through
/// `NativeOptions::event_loop_builder` or winit panics in `EventLoop::build`.
pub fn run(app: winit::platform::android::activity::AndroidApp) {
    // `internal_data_path` is the app's own files dir (/data/data/<pkg>/files):
    // private, no permissions, wiped on uninstall. Pick it before the audio
    // thread starts so playback.json has somewhere to land.
    if let Some(dir) = app.internal_data_path() {
        set_data_dir(dir);
    }

    let mut options = crate::native_options();
    options.event_loop_builder = Some(Box::new(move |builder| {
        use winit::platform::android::EventLoopBuilderExtAndroid;
        builder.with_android_app(app);
    }));

    let _ = eframe::run_native("Traktor Mixy", options, Box::new(crate::app_creator));
}

