//! ONNX Runtime, loaded once from its library file (onnxruntime.dll on Windows) and shared by every model.

use crate::backend::BackendError;
use ort::environment::Environment;
use ort::session::Session;
use std::path::Path;

#[derive(Clone)]
pub struct Runtime {
    environment: Environment,
}

static LOADED: std::sync::Mutex<Option<Runtime>> = std::sync::Mutex::new(None);

impl Runtime {
    /// ONNX Runtime from `library`. It can be loaded only once in a program, so later calls get the same one.
    pub fn load(library: &Path) -> Result<Runtime, BackendError> {
        let mut loaded = LOADED.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(r) = loaded.as_ref() { return Ok(r.clone()); }
        let environment = ort::init_from(library)
            .map_err(|e| BackendError::Unavailable(format!("ONNX Runtime couldn't be loaded: {e}")))?
            .with_name("cutout")
            .build()
            .map_err(|e| BackendError::Unavailable(format!("ONNX Runtime couldn't start: {e}")))?;
        let runtime = Runtime { environment };
        *loaded = Some(runtime.clone());
        Ok(runtime)
    }

    /// A model file as a session; a missing file is "not installed", in words for the user.
    pub fn open(&self, path: &Path, what: &str) -> Result<Session, BackendError> {
        if !path.is_file() {
            return Err(BackendError::Unavailable(format!("the cutout model {what} isn't installed")));
        }
        Session::builder(&self.environment)
            .and_then(|mut b| b.commit_from_file(path))
            .map_err(|e| BackendError::Failed(format!("{what}: {e}")))
    }
}
