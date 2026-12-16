//! ONNX Runtime, loaded once from its library file (onnxruntime.dll on Windows) and shared by every model.
//!
//! On Windows the models run on the graphics card through DirectML when the library supports it (the
//! `Microsoft.ML.OnnxRuntime.DirectML` build, with DirectML.dll beside it); everywhere else, and whenever the
//! card can't be used, on the processor. [`Runtime::device`] says which, for the user.

use crate::backend::BackendError;
use ort::environment::Environment;
use ort::ep;
use ort::session::Session;
use std::path::Path;
use std::sync::{Arc, Mutex};

/// Where the models run.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Device {
    /// The graphics card, through DirectML.
    GraphicsCard,
    Processor,
}

/// What the caller allows.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Default)]
pub enum Preference {
    /// The graphics card when it works, else the processor.
    #[default]
    Fastest,
    /// The processor only (for comparing, or when a card's driver misbehaves).
    ProcessorOnly,
}

#[derive(Clone)]
pub struct Runtime {
    environment: Environment,
    preference: Preference,
    /// Where the last model opened ended up (they all end up in the same place unless a card refuses one).
    device: Arc<Mutex<Option<Device>>>,
}

static LOADED: Mutex<Option<Runtime>> = Mutex::new(None);

impl Runtime {
    /// ONNX Runtime from `library`. It can be loaded only once in a program, so later calls get the same one.
    pub fn load(library: &Path) -> Result<Runtime, BackendError> {
        Self::load_with(library, Preference::default())
    }

    pub fn load_with(library: &Path, preference: Preference) -> Result<Runtime, BackendError> {
        let mut loaded = LOADED.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(r) = loaded.as_ref() {
            return Ok(Runtime { preference, ..r.clone() });
        }
        let environment = ort::init_from(library)
            .map_err(|e| BackendError::Unavailable(format!("ONNX Runtime couldn't be loaded: {e}")))?
            .with_name("cutout")
            .build()
            .map_err(|e| BackendError::Unavailable(format!("ONNX Runtime couldn't start: {e}")))?;
        let runtime = Runtime { environment, preference, device: Arc::new(Mutex::new(None)) };
        *loaded = Some(runtime.clone());
        Ok(runtime)
    }

    /// Whether this ONNX Runtime library can use DirectML at all (the DirectML build was installed).
    pub fn supports_graphics_card(&self) -> bool { ep::directml::api().is_some() }

    /// Where the models run, once one has been opened.
    pub fn device(&self) -> Option<Device> { *self.device.lock().unwrap_or_else(|e| e.into_inner()) }

    /// A model file as a session; a missing file is "not installed", in words for the user.
    pub fn open(&self, path: &Path, what: &str) -> Result<Session, BackendError> { self.open_with(path, what, false) }

    /// `open`, with only the basic graph optimisations on the processor when `basic` (some half-float graphs,
    /// such as Whisper's, can't take the processor's fusing of layer norms).
    pub fn open_with(&self, path: &Path, what: &str, basic: bool) -> Result<Session, BackendError> {
        if !path.is_file() {
            return Err(BackendError::Unavailable(format!("the cutout model {what} isn't installed")));
        }
        let failed = |e: ort::Error| BackendError::Failed(format!("{what}: {e}"));
        if self.preference == Preference::Fastest {
            // The fastest card (a separate graphics card over the one built into the processor). Windows' software
            // renderer, on a computer without a card, would be slower than the processor, so it isn't tried.
            let tries = [ep::DirectML::default()
                .with_device_filter(ep::directml::DeviceFilter::Gpu)
                .with_performance_preference(ep::directml::PerformancePreference::HighPerformance)];
            for dml in tries {
                // DirectML needs the graph run in order and without ONNX Runtime's memory planning.
                let session = Session::builder(&self.environment)
                    .and_then(|b| b.with_memory_pattern(false).map_err(Into::into))
                    .and_then(|b| b.with_parallel_execution(false).map_err(Into::into))
                    .and_then(|b| b.with_execution_providers([dml.build().error_on_failure()]).map_err(Into::into))
                    .and_then(|mut b| b.commit_from_file(path));
                if let Ok(session) = session {
                    *self.device.lock().unwrap_or_else(|e| e.into_inner()) = Some(Device::GraphicsCard);
                    return Ok(session);
                }
            }
        }
        let level = if basic { ort::session::builder::GraphOptimizationLevel::Level1 } else { ort::session::builder::GraphOptimizationLevel::Level3 };
        let session = Session::builder(&self.environment)
            .and_then(|b| b.with_optimization_level(level).map_err(Into::into))
            .and_then(|mut b| b.commit_from_file(path)).map_err(failed)?;
        *self.device.lock().unwrap_or_else(|e| e.into_inner()) = Some(Device::Processor);
        Ok(session)
    }
}
