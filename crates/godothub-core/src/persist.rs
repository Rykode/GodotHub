use serde::de::DeserializeOwned;
use serde::Serialize;
use serde_json::Value;
use std::collections::HashMap;
use std::fs::{self, File};
use std::io::Write;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, OnceLock};

use crate::error::{AppError, AppResult};

pub fn read_json<T: DeserializeOwned + Default>(path: &Path) -> T {
    read_json_opt(path).unwrap_or_default()
}

pub fn read_json_opt<T: DeserializeOwned>(path: &Path) -> Option<T> {
    let raw = fs::read_to_string(path).ok()?;
    serde_json::from_str(&raw).ok()
}

pub fn backup_path(path: &Path) -> PathBuf {
    sibling(path, ".bak")
}

fn sibling(path: &Path, suffix: &str) -> PathBuf {
    let name = path
        .file_name()
        .map(|n| n.to_string_lossy().to_string())
        .unwrap_or_default();
    path.with_file_name(format!("{name}{suffix}"))
}

fn tmp_path(path: &Path) -> PathBuf {
    let name = path
        .file_name()
        .map(|n| n.to_string_lossy().to_string())
        .unwrap_or_default();
    path.with_file_name(format!(".{name}.tmp"))
}

pub fn read_json_with_backup<T: DeserializeOwned + Default>(path: &Path) -> T {
    read_json_opt_with_backup(path).unwrap_or_default()
}

pub fn read_json_opt_with_backup<T: DeserializeOwned>(path: &Path) -> Option<T> {
    read_json_opt(path).or_else(|| read_json_opt(&backup_path(path)))
}

const BACKUP_INTERVAL: std::time::Duration = std::time::Duration::from_secs(60);

fn backup_due(path: &Path) -> bool {
    static LAST: OnceLock<Mutex<HashMap<PathBuf, std::time::Instant>>> = OnceLock::new();
    let mut last = LAST
        .get_or_init(|| Mutex::new(HashMap::new()))
        .lock()
        .unwrap_or_else(|e| e.into_inner());
    let now = std::time::Instant::now();
    let due = last
        .get(path)
        .is_none_or(|t| now.saturating_duration_since(*t) >= BACKUP_INTERVAL)
        || !backup_path(path).is_file();
    if due {
        last.insert(path.to_path_buf(), now);
    }
    due
}

fn write_with_backup(path: &Path, json: &[u8], private: bool) -> AppResult<()> {
    if let Ok(previous) = fs::read(path) {
        if previous == json {
            return Ok(());
        }
        // Never rotate unparseable bytes over a good backup.
        if !previous.is_empty() && serde_json::from_slice::<Value>(&previous).is_ok() && backup_due(path) {
            let _ = write_bytes_with(&backup_path(path), &previous, private);
        }
    }
    write_bytes_with(path, json, private)
}

pub fn write_json_with_backup<T: Serialize>(path: &Path, data: &T) -> AppResult<()> {
    let json = serde_json::to_string_pretty(data)?;
    write_with_backup(path, json.as_bytes(), false)
}

pub fn write_json_with_backup_private<T: Serialize>(path: &Path, data: &T) -> AppResult<()> {
    let json = serde_json::to_string_pretty(data)?;
    write_with_backup(path, json.as_bytes(), true)
}

pub fn write_json<T: Serialize>(path: &Path, data: &T) -> AppResult<()> {
    let json = serde_json::to_string_pretty(data)?;
    write_bytes(path, json.as_bytes())
}

pub fn write_json_private<T: Serialize>(path: &Path, data: &T) -> AppResult<()> {
    let json = serde_json::to_string_pretty(data)?;
    write_private_bytes(path, json.as_bytes())
}

pub(crate) fn write_private_bytes(path: &Path, bytes: &[u8]) -> AppResult<()> {
    write_bytes_with(path, bytes, true)
}

pub(crate) fn write_bytes(path: &Path, bytes: &[u8]) -> AppResult<()> {
    write_bytes_with(path, bytes, false)
}

fn create_file(path: &Path, private: bool) -> std::io::Result<File> {
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        let mut options = fs::OpenOptions::new();
        options.write(true).create(true).truncate(true);
        if private {
            options.mode(0o600);
        }
        options.open(path)
    }
    #[cfg(not(unix))]
    {
        let _ = private;
        File::create(path)
    }
}

/// Err when the file exists but cannot be read (locked, permissions, not a file). A missing
/// file is Ok. Use before a read-modify-write so a failed read is never mistaken for "empty".
pub fn ensure_readable(path: &Path) -> AppResult<()> {
    match fs::read(path) {
        Ok(_) => Ok(()),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(()),
        Err(e) => Err(AppError::Message(format!("could not read {}: {e}", path.display()))),
    }
}

/// Copies a file whose contents are not valid JSON to `<name>.corrupt` so a deliberate overwrite
/// (a user save, a reset) does not destroy the only copy of the bytes.
pub fn quarantine_if_unparseable(path: &Path) {
    if let Ok(bytes) = fs::read(path) {
        if !bytes.is_empty() && serde_json::from_slice::<Value>(&bytes).is_err() {
            let _ = fs::write(sibling(path, ".corrupt"), bytes);
        }
    }
}

/// Copies the current bytes to `<name>.corrupt-<unix seconds>` before they are replaced.
fn quarantine_bytes(path: &Path) {
    let Ok(bytes) = fs::read(path) else { return };
    if bytes.is_empty() {
        return;
    }
    let stamp = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0);
    let _ = fs::write(sibling(path, &format!(".corrupt-{stamp}")), bytes);
}

/// Reads a file that may not exist. `Ok(None)` only when it is missing; any other failure is an Err.
pub fn read_string_strict(path: &Path) -> AppResult<Option<String>> {
    match fs::read_to_string(path) {
        Ok(s) => Ok(Some(s)),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(None),
        Err(e) => Err(AppError::Message(format!("could not read {}: {e}", path.display()))),
    }
}

/// Replaces `to` with `from`. On Windows the target can be held open for a moment by
/// antivirus, the search indexer or another process, which makes the rename fail with
/// access denied, so a few short retries are made before giving up.
fn rename_over(from: &Path, to: &Path) -> std::io::Result<()> {
    let mut attempt = 0;
    loop {
        match fs::rename(from, to) {
            Ok(()) => return Ok(()),
            // 5 = access denied (target held open), 32 = sharing violation (temp file still being
            // scanned). The latter has no ErrorKind of its own, so match the raw code.
            Err(e) if cfg!(windows) && matches!(e.raw_os_error(), Some(5) | Some(32)) && attempt < 5 => {
                attempt += 1;
                std::thread::sleep(std::time::Duration::from_millis(20 * attempt));
            }
            Err(e) => return Err(e),
        }
    }
}

/// One writer per target at a time: every writer of a file shares the same temp name, so
/// two overlapping writes would truncate each other's temp file. This is separate from
/// `file_lock`, which `update_json` holds across its whole read-modify-write.
fn write_lock(path: &Path) -> Arc<Mutex<()>> {
    static REGISTRY: OnceLock<Mutex<HashMap<PathBuf, Arc<Mutex<()>>>>> = OnceLock::new();
    let registry = REGISTRY.get_or_init(|| Mutex::new(HashMap::new()));
    let key = lock_key(path);
    let mut map = registry.lock().unwrap_or_else(|e| e.into_inner());
    map.entry(key).or_insert_with(|| Arc::new(Mutex::new(()))).clone()
}

fn write_bytes_with(path: &Path, bytes: &[u8], private: bool) -> AppResult<()> {
    let lock = write_lock(path);
    let _guard = lock.lock().unwrap_or_else(|e| e.into_inner());
    let tmp = tmp_path(path);
    {
        let mut file = create_file(&tmp, private)?;
        file.write_all(bytes)?;
        file.sync_all()?;
    }
    if let Err(e) = rename_over(&tmp, path) {
        let _ = fs::remove_file(&tmp);
        return Err(e.into());
    }
    Ok(())
}

#[allow(dead_code)]
pub fn ensure_dir(dir: &Path) -> AppResult<()> {
    if !dir.exists() {
        fs::create_dir_all(dir)?;
    }
    Ok(())
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum LoadStatus {
    Missing,
    Ok,
    RecoveredFromBackup,
    /// Both the primary file and its backup failed to parse. The caller gets a
    /// default value and should surface this rather than treat it as empty.
    Corrupt,
}

pub struct Loaded<T> {
    pub value: T,
    pub status: LoadStatus,
}

/// A versioned store. Additions are handled by serde defaults; renames and
/// structural changes are handled by `migrate`, applied on load when the file's
/// `schema_version` is older than `VERSION`.
pub trait Versioned {
    const VERSION: u32;
    fn migrate(value: Value, _from: u32) -> Value {
        value
    }
}

/// Reads a file as JSON. `Ok(None)` means the file is absent; `Err` means it
/// exists but could not be read or parsed (corruption).
fn read_value(path: &Path) -> Result<Option<Value>, String> {
    match fs::read_to_string(path) {
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(None),
        Err(e) => Err(e.to_string()),
        Ok(raw) => serde_json::from_str::<Value>(&raw)
            .map(Some)
            .map_err(|e| e.to_string()),
    }
}

fn finalize<T: DeserializeOwned + Versioned>(mut value: Value) -> Option<T> {
    let from = value
        .get("schema_version")
        .and_then(|v| v.as_u64())
        .unwrap_or(0) as u32;
    if from < T::VERSION {
        value = T::migrate(value, from);
    }
    if let Value::Object(ref mut map) = value {
        map.insert("schema_version".into(), Value::from(T::VERSION));
    }
    serde_json::from_value(value).ok()
}

pub fn load_json<T: DeserializeOwned + Default + Versioned>(path: &Path) -> Loaded<T> {
    match read_value(path) {
        Ok(Some(value)) => {
            if let Some(value) = finalize::<T>(value) {
                return Loaded {
                    value,
                    status: LoadStatus::Ok,
                };
            }
            // Parsed as JSON but did not fit the type: treat like corruption.
        }
        Ok(None) => {
            if let Ok(Some(value)) = read_value(&backup_path(path)) {
                if let Some(value) = finalize::<T>(value) {
                    return Loaded {
                        value,
                        status: LoadStatus::RecoveredFromBackup,
                    };
                }
            }
            return Loaded {
                value: T::default(),
                status: LoadStatus::Missing,
            };
        }
        Err(_) => {}
    }

    if let Ok(Some(value)) = read_value(&backup_path(path)) {
        if let Some(value) = finalize::<T>(value) {
            return Loaded {
                value,
                status: LoadStatus::RecoveredFromBackup,
            };
        }
    }
    Loaded {
        value: T::default(),
        status: LoadStatus::Corrupt,
    }
}

/// Key on the canonical parent directory plus the file name so the same file
/// maps to the same lock even before it exists on disk.
fn lock_key(path: &Path) -> PathBuf {
    match path.parent() {
        Some(parent) => fs::canonicalize(parent)
            .unwrap_or_else(|_| parent.to_path_buf())
            .join(path.file_name().unwrap_or_default()),
        None => path.to_path_buf(),
    }
}

fn file_lock(path: &Path) -> Arc<Mutex<()>> {
    static REGISTRY: OnceLock<Mutex<HashMap<PathBuf, Arc<Mutex<()>>>>> = OnceLock::new();
    let registry = REGISTRY.get_or_init(|| Mutex::new(HashMap::new()));
    let key = lock_key(path);
    let mut map = registry.lock().unwrap_or_else(|e| e.into_inner());
    map.entry(key)
        .or_insert_with(|| Arc::new(Mutex::new(())))
        .clone()
}

/// Serializes read-modify-write on a single store so concurrent writers (UI,
/// watcher, session-settle thread) cannot lose each other's updates. The current
/// value is read from disk under the lock, mutated, and written back atomically.
pub fn update_json<T, F>(path: &Path, mutate: F) -> AppResult<T>
where
    T: DeserializeOwned + Default + Serialize + Versioned,
    F: FnOnce(&mut T),
{
    let lock = file_lock(path);
    let _guard = lock.lock().unwrap_or_else(|e| e.into_inner());
    ensure_readable(path)?;
    let loaded = load_json::<T>(path);
    // Neither the file nor its backup fits the type, so nothing usable is lost: keep the bytes
    // aside and start from defaults instead of failing every later save.
    if loaded.status == LoadStatus::Corrupt {
        quarantine_bytes(path);
    }
    let mut value: T = loaded.value;
    mutate(&mut value);
    write_json_with_backup(path, &value)?;
    Ok(value)
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde::Deserialize;

    #[derive(Serialize, Deserialize, Default, Debug, PartialEq)]
    struct Counter {
        #[serde(default)]
        schema_version: u32,
        #[serde(default)]
        n: u64,
    }
    impl Versioned for Counter {
        const VERSION: u32 = 1;
    }

    #[derive(Serialize, Deserialize, Default, Debug, PartialEq, Clone)]
    struct Proj {
        id: String,
    }
    #[derive(Serialize, Deserialize, Default, Debug, PartialEq)]
    struct ProjectStore {
        #[serde(default)]
        schema_version: u32,
        #[serde(default)]
        projects: Vec<Proj>,
    }
    impl Versioned for ProjectStore {
        const VERSION: u32 = 1;
        fn migrate(value: Value, _from: u32) -> Value {
            // Version 0 stored a bare array of projects.
            if value.is_array() {
                return serde_json::json!({ "schema_version": 1, "projects": value });
            }
            value
        }
    }

    fn scratch(tag: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!(
            "godothub-persist-test-{tag}-{}",
            std::process::id()
        ));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();
        dir
    }

    #[test]
    fn missing_file_is_not_treated_as_corrupt() {
        let path = scratch("missing").join("x.json");
        let loaded = load_json::<Counter>(&path);
        assert_eq!(loaded.status, LoadStatus::Missing);
        assert_eq!(loaded.value, Counter::default());
    }

    #[test]
    fn corrupt_primary_recovers_from_backup() {
        let path = scratch("recover").join("c.json");
        write_json_with_backup(
            &path,
            &Counter {
                schema_version: 1,
                n: 42,
            },
        )
        .unwrap();
        write_json_with_backup(
            &path,
            &Counter {
                schema_version: 1,
                n: 43,
            },
        )
        .unwrap();
        fs::write(&path, b"{ this is not json").unwrap();
        let loaded = load_json::<Counter>(&path);
        assert_eq!(loaded.status, LoadStatus::RecoveredFromBackup);
        assert_eq!(loaded.value.n, 42);
    }

    #[test]
    fn both_corrupt_reports_corrupt_not_silent_default() {
        let path = scratch("corrupt").join("c.json");
        fs::write(&path, b"garbage").unwrap();
        fs::write(&backup_path(&path), b"also garbage").unwrap();
        let loaded = load_json::<Counter>(&path);
        assert_eq!(loaded.status, LoadStatus::Corrupt);
    }

    #[test]
    fn update_json_keeps_the_bytes_aside_when_nothing_is_recoverable() {
        let dir = scratch("upd-corrupt");
        let path = dir.join("c.json");
        fs::write(&path, b"garbage").unwrap();
        fs::write(&backup_path(&path), b"also garbage").unwrap();
        let saved = update_json::<Counter, _>(&path, |c| c.n += 1).unwrap();
        assert_eq!(saved.n, 1);
        let kept: Vec<_> = fs::read_dir(&dir)
            .unwrap()
            .filter_map(|e| e.ok())
            .filter(|e| e.file_name().to_string_lossy().contains(".corrupt-"))
            .collect();
        assert_eq!(kept.len(), 1);
        assert_eq!(fs::read(kept[0].path()).unwrap(), b"garbage");
    }

    #[test]
    fn corrupt_bytes_do_not_replace_good_backup() {
        let path = scratch("bak-keep").join("c.json");
        write_json_with_backup(&path, &Counter { schema_version: 1, n: 1 }).unwrap();
        write_json_with_backup(&path, &Counter { schema_version: 1, n: 2 }).unwrap();
        let good = fs::read(&backup_path(&path)).unwrap();
        fs::write(&path, b"{ broken").unwrap();
        write_json_with_backup(&path, &Counter { schema_version: 1, n: 3 }).unwrap();
        assert_eq!(fs::read(&backup_path(&path)).unwrap(), good);
    }

    #[test]
    fn concurrent_updates_do_not_lose_writes() {
        let path = scratch("concurrent").join("counter.json");
        write_json_with_backup(
            &path,
            &Counter {
                schema_version: 1,
                n: 0,
            },
        )
        .unwrap();
        let threads = 16u64;
        let per_thread = 50u64;
        let mut handles = Vec::new();
        for _ in 0..threads {
            let path = path.clone();
            handles.push(std::thread::spawn(move || {
                for _ in 0..per_thread {
                    update_json::<Counter, _>(&path, |c| c.n += 1).unwrap();
                }
            }));
        }
        for h in handles {
            h.join().unwrap();
        }
        let final_n = load_json::<Counter>(&path).value.n;
        assert_eq!(final_n, threads * per_thread, "lost updates: got {final_n}");
    }

    #[test]
    fn migrates_bare_array_to_versioned_envelope() {
        let path = scratch("migrate").join("projects.json");
        fs::write(&path, br#"[{"id":"a"},{"id":"b"}]"#).unwrap();
        let loaded = load_json::<ProjectStore>(&path);
        assert_eq!(loaded.status, LoadStatus::Ok);
        assert_eq!(loaded.value.schema_version, 1);
        assert_eq!(loaded.value.projects.len(), 2);
        assert_eq!(loaded.value.projects[0].id, "a");
    }

    #[test]
    fn serde_default_fills_added_field() {
        let path = scratch("added").join("c.json");
        fs::write(&path, br#"{"schema_version":1}"#).unwrap();
        let loaded = load_json::<Counter>(&path);
        assert_eq!(loaded.status, LoadStatus::Ok);
        assert_eq!(loaded.value.n, 0);
    }
}
