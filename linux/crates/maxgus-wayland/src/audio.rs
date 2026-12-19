//! PipeWire / PulseAudio virtual audio bridge for Maxgus-mirror.
//!
//! Creates on-demand virtual PipeWire devices on the Linux host so remote Linux apps
//! can play audio to the user's chosen MacBook output device and record from the
//! user's chosen MacBook microphone over a dedicated QUIC/UDP audio connection:
//! - Output sink (`maxgus_mirror_out`): 48 kHz stereo `s16le` captured via `parec`
//! - Virtual mic (`maxgus_mirror_mic`): 48 kHz mono `s16le` injected via `pw-play`

use std::io::{Read, Write};
use std::process::{Child, Command, Stdio};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, RwLock};

use tokio::sync::mpsc;
use tracing::{debug, info, warn};

pub const AUDIO_SAMPLE_RATE: u32 = 48_000;
pub const AUDIO_OUT_CHANNELS: u16 = 2;
pub const AUDIO_IN_CHANNELS: u16 = 1;
/// 20 ms of 48 kHz stereo 16-bit PCM = 960 frames * 4 bytes = 3,840 bytes.
pub const AUDIO_OUT_CHUNK_BYTES: usize = 3_840;

pub const VIRTUAL_SINK_NAME: &str = "maxgus_mirror_out";
pub const VIRTUAL_MIC_NAME: &str = "maxgus_mirror_mic";

/// Shared active PipeWire device names applied to newly launched app sessions via
/// `PULSE_SINK` / `PULSE_SOURCE` whenever macOS audio forwarding is active.
#[derive(Debug, Default, Clone)]
pub struct AudioRoutingState {
    pub sink_name: Option<String>,
    pub source_name: Option<String>,
}

pub type SharedAudioRouting = Arc<RwLock<AudioRoutingState>>;

pub fn new_shared_audio_routing() -> SharedAudioRouting {
    Arc::new(RwLock::new(AudioRoutingState::default()))
}

/// Active PipeWire virtual device session bound to a dedicated `maxgus-mirror-audio/1` connection.
pub struct PipeWireAudioBridge {
    pub output_sink: Option<String>,
    pub input_source: Option<String>,
    sink_module_id: Option<String>,
    mic_module_id: Option<String>,
    capture_child: Option<Child>,
    playback_child: Option<Child>,
    mic_tx: Option<std::sync::mpsc::SyncSender<Vec<u8>>>,
    stop_flag: Arc<AtomicBool>,
    routing: SharedAudioRouting,
}

impl PipeWireAudioBridge {
    /// Loads requested PipeWire virtual devices and starts low-latency PCM capture/playback.
    pub fn start(
        enable_output: bool,
        enable_input: bool,
        output_pcm_tx: mpsc::Sender<Vec<u8>>,
        routing: SharedAudioRouting,
    ) -> std::io::Result<Self> {
        // Clean up any leftover modules from a previous unclean disconnect.
        unload_existing_modules();

        let stop_flag = Arc::new(AtomicBool::new(false));
        let mut sink_module_id = None;
        let mut mic_module_id = None;
        let mut output_sink = None;
        let mut input_source = None;
        let mut capture_child = None;
        let mut playback_child = None;
        let mut mic_tx = None;

        if enable_output {
            let mod_id = load_pactl_module(&[
                "module-null-sink",
                &format!("sink_name={VIRTUAL_SINK_NAME}"),
                "sink_properties=device.description=Maxgus-mirror_MacBook_Speakers",
                &format!("rate={AUDIO_SAMPLE_RATE}"),
                &format!("channels={AUDIO_OUT_CHANNELS}"),
            ])?;
            info!(module = %mod_id, sink = VIRTUAL_SINK_NAME, "created PipeWire virtual output sink");
            sink_module_id = Some(mod_id);
            output_sink = Some(VIRTUAL_SINK_NAME.to_string());

            let mut child = Command::new("parec")
                .args([
                    &format!("--device={VIRTUAL_SINK_NAME}.monitor"),
                    "--format=s16le",
                    &format!("--rate={AUDIO_SAMPLE_RATE}"),
                    &format!("--channels={AUDIO_OUT_CHANNELS}"),
                    "--latency-msec=15",
                ])
                .stdin(Stdio::null())
                .stdout(Stdio::piped())
                .stderr(Stdio::null())
                .spawn()?;

            let mut stdout = child
                .stdout
                .take()
                .ok_or_else(|| std::io::Error::other("missing parec stdout"))?;
            let stop_reader = Arc::clone(&stop_flag);
            std::thread::Builder::new()
                .name("audio-cap".to_string())
                .spawn(move || {
                    let mut buf = vec![0u8; AUDIO_OUT_CHUNK_BYTES];
                    while !stop_reader.load(Ordering::Relaxed) {
                        if stdout.read_exact(&mut buf).is_err() {
                            break;
                        }
                        // Drop silently if network stalls so audio latency stays bounded (< 100ms).
                        if let Err(err) = output_pcm_tx.try_send(buf.clone()) {
                            debug!(%err, "audio output chunk dropped under backpressure");
                        }
                    }
                })?;
            capture_child = Some(child);
        }

        if enable_input {
            let mod_id = load_pactl_module(&[
                "module-null-sink",
                "media.class=Audio/Source/Virtual",
                &format!("sink_name={VIRTUAL_MIC_NAME}"),
                "sink_properties=device.description=Maxgus-mirror_MacBook_Mic",
                &format!("rate={AUDIO_SAMPLE_RATE}"),
                &format!("channels={AUDIO_IN_CHANNELS}"),
                "channel_map=mono",
            ])?;
            info!(module = %mod_id, source = VIRTUAL_MIC_NAME, "created PipeWire virtual microphone source");
            mic_module_id = Some(mod_id);
            input_source = Some(VIRTUAL_MIC_NAME.to_string());

            let mut child = Command::new("pw-play")
                .args([
                    &format!("--target={VIRTUAL_MIC_NAME}"),
                    "--raw",
                    "--format=s16",
                    &format!("--rate={AUDIO_SAMPLE_RATE}"),
                    &format!("--channels={AUDIO_IN_CHANNELS}"),
                    "-",
                ])
                .stdin(Stdio::piped())
                .stdout(Stdio::null())
                .stderr(Stdio::null())
                .spawn()?;

            let mut stdin = child
                .stdin
                .take()
                .ok_or_else(|| std::io::Error::other("missing pw-play stdin"))?;
            let (tx, rx) = std::sync::mpsc::sync_channel::<Vec<u8>>(8);
            let stop_writer = Arc::clone(&stop_flag);
            std::thread::Builder::new()
                .name("audio-mic".to_string())
                .spawn(move || {
                    while !stop_writer.load(Ordering::Relaxed) {
                        match rx.recv() {
                            Ok(pcm) => {
                                if stdin.write_all(&pcm).is_err() {
                                    break;
                                }
                                let _ = stdin.flush();
                            }
                            Err(_) => break,
                        }
                    }
                })?;
            mic_tx = Some(tx);
            playback_child = Some(child);
        }

        if let Ok(mut guard) = routing.write() {
            guard.sink_name = output_sink.clone();
            guard.source_name = input_source.clone();
        }

        Ok(Self {
            output_sink,
            input_source,
            sink_module_id,
            mic_module_id,
            capture_child,
            playback_child,
            mic_tx,
            stop_flag,
            routing,
        })
    }

    /// Feeds an incoming 48 kHz mono `s16le` PCM chunk from the macOS microphone into PipeWire.
    pub fn push_mic_pcm(&self, pcm: Vec<u8>) {
        if let Some(tx) = &self.mic_tx {
            let _ = tx.try_send(pcm);
        }
    }
}

impl Drop for PipeWireAudioBridge {
    fn drop(&mut self) {
        self.stop_flag.store(true, Ordering::Relaxed);
        self.mic_tx = None;

        if let Ok(mut guard) = self.routing.write() {
            if guard.sink_name.as_deref() == self.output_sink.as_deref() {
                guard.sink_name = None;
            }
            if guard.source_name.as_deref() == self.input_source.as_deref() {
                guard.source_name = None;
            }
        }

        if let Some(mut c) = self.capture_child.take() {
            let _ = c.kill();
            let _ = c.wait();
        }
        if let Some(mut c) = self.playback_child.take() {
            let _ = c.kill();
            let _ = c.wait();
        }
        if let Some(id) = self.sink_module_id.take() {
            unload_pactl_module(&id);
        }
        if let Some(id) = self.mic_module_id.take() {
            unload_pactl_module(&id);
        }
        info!("stopped PipeWire virtual audio bridge and unloaded modules");
    }
}

fn load_pactl_module(args: &[&str]) -> std::io::Result<String> {
    let mut cmd = Command::new("pactl");
    cmd.arg("load-module").args(args);
    let out = cmd.output()?;
    if !out.status.success() {
        let stderr = String::from_utf8_lossy(&out.stderr);
        return Err(std::io::Error::other(format!(
            "pactl load-module failed: {}",
            stderr.trim()
        )));
    }
    Ok(String::from_utf8_lossy(&out.stdout).trim().to_string())
}

fn unload_pactl_module(id: &str) {
    if let Err(err) = Command::new("pactl")
        .args(["unload-module", id])
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status()
    {
        warn!(%err, module_id = %id, "failed to unload PipeWire audio module");
    }
}

fn unload_existing_modules() {
    let Ok(out) = Command::new("pactl")
        .args(["list", "short", "modules"])
        .output()
    else {
        return;
    };
    let text = String::from_utf8_lossy(&out.stdout);
    for line in text.lines() {
        if (line.contains(VIRTUAL_SINK_NAME) || line.contains(VIRTUAL_MIC_NAME))
            && let Some(id) = line.split_whitespace().next()
        {
            unload_pactl_module(id);
        }
    }
}

/// Checks if PipeWire / PulseAudio (`pactl`, `parec`, `pw-play`) is available on this host.
pub fn is_pipewire_audio_available() -> bool {
    Command::new("pactl")
        .arg("info")
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status()
        .is_ok_and(|s| s.success())
}
