//! MacVibe ASR sidecar — Telegram's TinyASR (vendored in `vendor/tinyasr`).
//!
//! Audio is streamed in while the user is still talking so the app can show
//! the text as it forms. Line-delimited JSON on stdin/stdout:
//!
//!   -> {"cmd":"start","id":"<uuid>","language":"auto"|"en"|…,"candidates":[…],"hotwords":[…]}
//!   -> {"cmd":"audio","pcm":"<base64 of 16 kHz mono s16le>"}
//!   -> {"cmd":"finish"}
//!   <- {"type":"status","state":"ready"|"error", …}
//!   <- {"type":"partial","id":"<uuid>","text":"…"}        live preview
//!   <- {"type":"transcription","id":"<uuid>","text":"…","detected_language":"en"}
//!   <- {"type":"error","id":"<uuid>","error":"…"}
//!   -> {"cmd":"shutdown"}
//!
//! Two passes, as TinyASR intends: a live `Session` produces the preview, and
//! at `finish` the whole recording is decoded again with full context
//! (`Transcription`) for the text that is actually pasted. That second pass
//! runs at >100x realtime, so it costs a few hundred ms at most.
//!
//! A TinyASR model recognizes exactly one language per run and each model file
//! covers a small language group (`en-es-it-pt.tzf.gz`, `he.tzf.gz`, …). In
//! "auto" mode `tinylid` picks the language among the installed models: once
//! enough speech has arrived for the preview, and again over the complete
//! recording for the final pass.

use anyhow::{anyhow, bail, Context, Result};
use base64::Engine as _;
use serde::{Deserialize, Serialize};
use std::collections::HashMap;
use std::env;
use std::io::{self, BufRead, Read, Write};
use std::path::{Path, PathBuf};
use std::time::Instant;
use tinyasr::{lid, Event as AsrEvent, Models, Session, Transcription, Word, DEFAULT_BEAM};

const SAMPLE_RATE: usize = tinyasr::SAMPLE_RATE as usize;
/// Speech needed before `tinylid` is trusted to pick the preview language.
const LID_MIN_SPEECH: usize = SAMPLE_RATE * 3 / 2;
/// How much new audio to wait for between language-detection attempts.
const LID_RETRY: usize = SAMPLE_RATE / 2;

#[derive(Debug, Deserialize)]
#[serde(tag = "cmd", rename_all = "lowercase")]
enum Request {
    Start {
        id: String,
        #[serde(default)]
        hotwords: Vec<String>,
        /// "auto" (or missing/empty) or a language code such as "en".
        #[serde(default)]
        language: Option<String>,
        /// The languages "auto" may choose among; empty: every installed one.
        #[serde(default)]
        candidates: Vec<String>,
    },
    Audio {
        pcm: String,
    },
    Finish,
    Shutdown,
}

#[derive(Debug, Serialize)]
#[serde(tag = "type", rename_all = "lowercase")]
enum Event<'a> {
    Status {
        state: &'a str,
        #[serde(skip_serializing_if = "Option::is_none")]
        error: Option<&'a str>,
    },
    Partial {
        id: &'a str,
        text: &'a str,
    },
    Transcription {
        id: &'a str,
        text: &'a str,
        /// What `tinylid` heard, independent of any pinned language, so the
        /// app can warn when the pin and the audio disagree.
        #[serde(skip_serializing_if = "Option::is_none")]
        detected_language: Option<&'a str>,
    },
    Error {
        id: &'a str,
        error: &'a str,
    },
}

fn emit(event: &Event) {
    let mut stdout = io::stdout().lock();
    let _ = serde_json::to_writer(&mut stdout, event);
    let _ = stdout.write_all(b"\n");
    let _ = stdout.flush();
}

fn log(msg: impl AsRef<str>) {
    let _ = writeln!(io::stderr().lock(), "[sidecar] {}", msg.as_ref());
}

fn read_gz(path: &Path) -> Result<Vec<u8>> {
    let file = std::fs::File::open(path).with_context(|| format!("opening {}", path.display()))?;
    let mut out = Vec::new();
    flate2::read::GzDecoder::new(file)
        .read_to_end(&mut out)
        .with_context(|| format!("unzipping {}", path.display()))?;
    Ok(out)
}

fn join_words(words: &[Word]) -> String {
    let mut text = String::new();
    for w in words {
        if !w.join && !text.is_empty() {
            text.push(' ');
        }
        text.push_str(&w.text);
    }
    text
}

/// The model directory and everything loaded from it.
struct Engine {
    dir: PathBuf,
    vad: Vec<u8>,
    lid: lid::Model,
    threads: usize,
    /// Recognizers by file name. Leaked on load: a `Session` borrows its
    /// model, and there are only ever a handful of them.
    loaded: HashMap<String, &'static Models>,
}

impl Engine {
    fn new(dir: PathBuf) -> Result<Engine> {
        let vad = read_gz(&dir.join("silero_vad.onnx.gz"))?;
        let mut lid = lid::Model::from_bytes(&read_gz(&dir.join("tinylid.bin.gz"))?)
            .map_err(|e| anyhow!("tinylid: {e}"))?;
        lid.set_vad(&vad).map_err(|e| anyhow!("vad: {e}"))?;
        // More threads than performance cores is slower, not faster: every
        // step waits for its slowest task.
        let threads = std::thread::available_parallelism().map_or(4, |n| n.get()).min(4);
        lid.set_threads(threads);
        Ok(Engine { dir, vad, lid, threads, loaded: HashMap::new() })
    }

    /// Installed recognizers as (language, file name). A file is named after
    /// the languages it covers, so the directory listing is the manifest; it
    /// is re-read every time because the app keeps downloading models after
    /// launch.
    fn installed(&self) -> Vec<(String, String)> {
        let mut files: Vec<String> = std::fs::read_dir(&self.dir)
            .into_iter()
            .flatten()
            .flatten()
            .filter_map(|e| e.file_name().into_string().ok())
            .filter(|n| n.ends_with(".tzf.gz"))
            .collect();
        files.sort();
        let mut out: Vec<(String, String)> = Vec::new();
        for file in files {
            for lang in file.trim_end_matches(".tzf.gz").split('-') {
                if !out.iter().any(|(l, _)| l == lang) {
                    out.push((lang.to_string(), file.clone()));
                }
            }
        }
        out
    }

    fn models(&mut self, lang: &str) -> Result<&'static Models> {
        let file = self
            .installed()
            .into_iter()
            .find(|(l, _)| l == lang)
            .map(|(_, f)| f)
            .ok_or_else(|| anyhow!("the speech model for “{lang}” is not downloaded yet"))?;
        if let Some(m) = self.loaded.get(&file) {
            return Ok(m);
        }
        let started = Instant::now();
        let asr = read_gz(&self.dir.join(&file))?;
        let mut models = Models::load(tinyasr::Files { asr: &asr, vad: &self.vad })
            .map_err(|e| anyhow!("{file}: {e}"))?;
        models.set_threads(self.threads);
        log(format!("loaded {file} in {:.2}s", started.elapsed().as_secs_f32()));
        let models: &'static Models = Box::leak(Box::new(models));
        self.loaded.insert(file, models);
        Ok(models)
    }

    /// The language `tinylid` hears among the installed ones the app allows
    /// (`allowed` empty: all of them); None: no speech.
    fn detect(&self, audio: &[f32], allowed: &[String]) -> Option<String> {
        let installed = self.installed();
        let candidates: Vec<&str> = installed
            .iter()
            .map(|(l, _)| l.as_str())
            .filter(|l| allowed.is_empty() || allowed.iter().any(|a| a == l))
            .collect();
        self.lid.detect(audio, &candidates).map(|(lang, _)| lang)
    }
}

/// One dictation, from `start` to `finish`.
struct Dictation {
    id: String,
    /// None: auto-detect.
    pinned: Option<String>,
    candidates: Vec<String>,
    hotwords: Vec<String>,
    /// Everything recorded so far; the final pass decodes it again.
    audio: Vec<f32>,
    /// The live preview. In auto mode it starts once the language is known.
    live: Option<Session<'static>>,
    committed: Vec<Word>,
    /// Audio length at the last failed language detection.
    lid_tried: usize,
}

impl Dictation {
    fn start_live(&mut self, engine: &mut Engine, lang: &str) -> Result<()> {
        let models = engine.models(lang)?;
        // With a clock the session spaces its re-decodes of the open sentence
        // by how long they really take; without one it guesses, and a long
        // unbroken sentence can saturate the CPU. `low_cpu` halves the
        // preview's CPU use (measured: ~0.3 cores for English, ~0.8 for
        // Hebrew) by decoding it greedily; the pasted text comes from the
        // final pass, which is unaffected.
        let epoch = Instant::now();
        let options = tinyasr::Options {
            clock: Some(Box::new(move || epoch.elapsed().as_secs_f64())),
            low_cpu: true,
            ..Default::default()
        };
        let mut session = Session::new(models, lang, options).map_err(|e| anyhow!(e))?;
        let phrases: Vec<&str> = self.hotwords.iter().map(String::as_str).collect();
        session.set_context_phrases(&phrases, 0.0);
        log(format!("live preview in {}", session.lang()));
        self.live = Some(session);
        Ok(())
    }

    fn push(&mut self, engine: &mut Engine, samples: &[f32]) -> Result<()> {
        self.audio.extend_from_slice(samples);
        if let Some(session) = self.live.as_mut() {
            let events = session.push(samples);
            self.preview(events);
            return Ok(());
        }
        if self.audio.len() < self.lid_tried + LID_RETRY {
            return Ok(());
        }
        self.lid_tried = self.audio.len();
        let enough = engine.lid.speech(&self.audio).is_some_and(|s| s.len() >= LID_MIN_SPEECH);
        if let Some(lang) = enough.then(|| engine.detect(&self.audio, &self.candidates)).flatten() {
            self.start_live(engine, &lang)?;
            let backlog = std::mem::take(&mut self.audio);
            let events = self.live.as_mut().unwrap().push(&backlog);
            self.audio = backlog;
            self.preview(events);
        }
        Ok(())
    }

    fn preview(&mut self, events: Vec<AsrEvent>) {
        let mut pending = None;
        for event in events {
            match event {
                AsrEvent::Commit(words) => self.committed.extend(words),
                AsrEvent::Replace(words) => self.committed = words,
                AsrEvent::Partial { open, tail } => pending = Some([open, tail].concat()),
                AsrEvent::Eou { .. } => continue,
            }
            let unsure = pending.as_deref().unwrap_or(&[]);
            let text = join_words(&[self.committed.as_slice(), unsure].concat());
            emit(&Event::Partial { id: &self.id, text: &text });
        }
    }

    /// The full-context pass over the whole recording.
    fn finish(self, engine: &mut Engine) -> Result<(String, Option<String>)> {
        let started = Instant::now();
        let detected = engine.detect(&self.audio, &self.candidates);
        let Some(lang) = self.pinned.or_else(|| detected.clone()) else {
            return Ok((String::new(), None)); // auto, and nobody spoke
        };
        let models = engine.models(&lang)?;
        let mut pass = Transcription::new(models, &lang, DEFAULT_BEAM).map_err(|e| anyhow!(e))?;
        let phrases: Vec<&str> = self.hotwords.iter().map(String::as_str).collect();
        pass.set_context_phrases(&phrases, 0.0);
        pass.push(&self.audio);
        pass.finish();
        let words: Vec<Word> = pass.flatten().collect();
        let text = join_words(&words);
        log(format!(
            "{:.1}s of {} in {:.2}s: {:?}",
            self.audio.len() as f32 / SAMPLE_RATE as f32,
            lang,
            started.elapsed().as_secs_f32(),
            text.chars().take(80).collect::<String>()
        ));
        Ok((text, detected))
    }
}

fn decode_pcm(b64: &str) -> Result<Vec<f32>> {
    let bytes = base64::engine::general_purpose::STANDARD.decode(b64).context("bad base64 audio")?;
    Ok(bytes
        .chunks_exact(2)
        .map(|b| i16::from_le_bytes([b[0], b[1]]) as f32 / 32768.0)
        .collect())
}

fn handle(engine: &mut Engine, current: &mut Option<Dictation>, req: Request) -> Result<bool> {
    match req {
        Request::Shutdown => return Ok(false),
        Request::Start { id, hotwords, language, candidates } => {
            let pinned = language.filter(|l| !l.is_empty() && l != "auto");
            let mut dictation = Dictation {
                id,
                pinned: pinned.clone(),
                candidates,
                hotwords,
                audio: Vec::new(),
                live: None,
                committed: Vec::new(),
                lid_tried: 0,
            };
            // Keep the dictation even if the preview can't start, so the
            // error is reported against its id.
            let started = pinned.map_or(Ok(()), |lang| dictation.start_live(engine, &lang));
            *current = Some(dictation);
            started?;
        }
        Request::Audio { pcm } => {
            if let Some(dictation) = current.as_mut() {
                dictation.push(engine, &decode_pcm(&pcm)?)?;
            }
        }
        Request::Finish => {
            let Some(dictation) = current.take() else { bail!("finish without start") };
            let id = dictation.id.clone();
            let (text, detected) = dictation.finish(engine)?;
            emit(&Event::Transcription { id: &id, text: &text, detected_language: detected.as_deref() });
        }
    }
    Ok(true)
}

fn main() -> Result<()> {
    let dir = env::var_os("MACVIBE_MODEL_DIR").map(PathBuf::from).context("MACVIBE_MODEL_DIR not set");
    let mut engine = match dir.and_then(Engine::new) {
        Ok(engine) => engine,
        Err(e) => {
            let msg = format!("{e:#}");
            log(&msg);
            emit(&Event::Status { state: "error", error: Some(&msg) });
            return Err(e);
        }
    };
    emit(&Event::Status { state: "ready", error: None });

    let mut current: Option<Dictation> = None;
    for line in io::stdin().lock().lines() {
        let Ok(line) = line else { break };
        if line.trim().is_empty() {
            continue;
        }
        let id = current.as_ref().map(|d| d.id.clone());
        let result = serde_json::from_str::<Request>(&line)
            .context("bad json")
            .and_then(|req| handle(&mut engine, &mut current, req));
        match result {
            Ok(true) => {}
            Ok(false) => break,
            Err(e) => {
                // A failed dictation is over: drop it so later audio for it
                // is ignored, and tell the app which one it was.
                let id = current.take().map(|d| d.id).or(id).unwrap_or_default();
                log(format!("FAILED {id}: {e:#}"));
                emit(&Event::Error { id: &id, error: &format!("{e:#}") });
            }
        }
    }
    Ok(())
}
