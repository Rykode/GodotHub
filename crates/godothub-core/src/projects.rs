use crate::models::*;
use crate::persist;
use crate::process::{self, ProcessLiveness};
use crate::settings;
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;
use std::fs;
use std::path::{Path, PathBuf};
use std::process::Child;
use crate::AppHandle;
use uuid::Uuid;

use std::collections::HashMap;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Mutex, OnceLock};
use std::time::{Duration, Instant, SystemTime};

pub enum TrackedHandle {
    Child(Child),
    Pid { pid: u32, project_path: String },
}

pub struct TrackedProcess {
    pub handle: TrackedHandle,
    pub kill_tree: bool,
    pub launched_at: std::time::SystemTime,
    pid_revalidated: bool,
}

pub(crate) fn tracked_pid(app: &AppHandle, id: &str) -> Option<u32> {
    let state = app.try_state::<ActiveProcesses>()?;
    let active = state.0.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
    match &active.get(id)?.handle {
        TrackedHandle::Child(child) => Some(child.id()),
        TrackedHandle::Pid { pid, .. } => Some(*pid),
    }
}

/// What a cheap look at a tracked process shows. `Revalidate` means the PID looks gone but the
/// process list must confirm it; that lookup spawns PowerShell, so it is done by the caller
/// after releasing the `ActiveProcesses` lock.
enum Liveness {
    Running,
    Gone,
    Revalidate { pid: u32, project_path: String },
}

impl TrackedProcess {
    fn liveness(&mut self) -> Liveness {
        match &mut self.handle {
            TrackedHandle::Child(child) => {
                if matches!(child.try_wait(), Ok(None)) { Liveness::Running } else { Liveness::Gone }
            }
            TrackedHandle::Pid { pid, project_path } => match process::process_liveness(*pid) {
                ProcessLiveness::Alive | ProcessLiveness::Unknown => Liveness::Running,
                ProcessLiveness::Exited => {
                    if self.pid_revalidated {
                        return Liveness::Gone;
                    }
                    self.pid_revalidated = true;
                    Liveness::Revalidate { pid: *pid, project_path: project_path.clone() }
                }
            },
        }
    }
}

/// True when the Godot editor for `project_path` is still in the process list under `pid`.
fn still_listed(pid: u32, project_path: &str) -> bool {
    match process::find_running_godot_processes() {
        Ok(processes) => processes
            .iter()
            .any(|running| !running.is_export && running.pid == pid && same_path(&running.project_path, project_path)),
        Err(_) => true,
    }
}

pub struct ActiveProcesses(pub Mutex<HashMap<String, TrackedProcess>>);

#[derive(Debug, Clone, Serialize)]
pub struct RunningProjectInfo {
    pub id: String,
    pub name: String,
    pub version: String,
    pub launched_at_ms: u64,
    pub console: bool,
}

const SESSION_START_DELAY_MS: u64 = 3000;
const SETTLE_OK_TTL: Duration = Duration::from_secs(60);

static LAST_SETTLE_OK: Mutex<Option<Instant>> = Mutex::new(None);
static SETTLE_LOCK: Mutex<()> = Mutex::new(());
static EXIT_WHEN_EDITORS_CLOSE: AtomicBool = AtomicBool::new(false);

const DEFAULT_ICON_SVG: &[u8] = include_bytes!("../assets/icon.svg");

struct CachedIcon {
    project_godot_mtime: Option<SystemTime>,
    icon_scan_depth: u32,
    icon_file: Option<(PathBuf, Option<SystemTime>)>,
    data: Option<String>,
}

fn file_mtime(path: &Path) -> Option<SystemTime> {
    fs::metadata(path).and_then(|m| m.modified()).ok()
}

fn icon_cache() -> &'static Mutex<HashMap<String, CachedIcon>> {
    static CACHE: OnceLock<Mutex<HashMap<String, CachedIcon>>> = OnceLock::new();
    CACHE.get_or_init(|| Mutex::new(HashMap::new()))
}

#[derive(Clone)]
struct ProjectFileInfo {
    mtime: Option<SystemTime>,
    name: Option<String>,
    tags: Vec<String>,
}

fn project_file_cache() -> &'static Mutex<HashMap<String, ProjectFileInfo>> {
    static CACHE: OnceLock<Mutex<HashMap<String, ProjectFileInfo>>> = OnceLock::new();
    CACHE.get_or_init(|| Mutex::new(HashMap::new()))
}

fn ensured_identities() -> &'static Mutex<HashMap<String, (String, Option<String>)>> {
    static CACHE: OnceLock<Mutex<HashMap<String, (String, Option<String>)>>> = OnceLock::new();
    CACHE.get_or_init(|| Mutex::new(HashMap::new()))
}

fn cached_project_file_info(project_path: &str) -> Option<ProjectFileInfo> {
    let godot_file = Path::new(project_path).join("project.godot");
    let meta = fs::metadata(&godot_file).ok()?;
    if !meta.is_file() {
        return None;
    }
    let mtime = meta.modified().ok();
    {
        let cache = project_file_cache().lock().unwrap_or_else(|e| e.into_inner());
        if let Some(hit) = cache.get(project_path) {
            if mtime.is_some() && hit.mtime == mtime {
                return Some(hit.clone());
            }
        }
    }
    let info = ProjectFileInfo {
        mtime,
        name: resolve_project_name(project_path),
        tags: resolve_project_tags(project_path),
    };
    project_file_cache()
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .insert(project_path.to_string(), info.clone());
    Some(info)
}

pub(crate) fn native_path(path: &str) -> String {
    if cfg!(windows) {
        path.replace('/', "\\")
    } else {
        path.to_string()
    }
}

fn ensure_project_identity_cached(project_path: &str, id: &str, category: Option<&str>) {
    let wanted = (id.to_string(), category.map(str::to_string));
    {
        let cache = ensured_identities().lock().unwrap_or_else(|e| e.into_inner());
        if cache.get(project_path) == Some(&wanted) {
            return;
        }
    }
    if crate::project_identity::ensure_project_identity(project_path, id, category) {
        ensured_identities()
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .insert(project_path.to_string(), wanted);
    }
}

#[derive(serde::Serialize, serde::Deserialize, Default)]
pub(crate) struct ProjectStore {
    #[serde(default)]
    pub schema_version: u32,
    #[serde(default)]
    pub projects: Vec<Project>,
}

impl persist::Versioned for ProjectStore {
    const VERSION: u32 = 1;
    fn migrate(value: serde_json::Value, _from: u32) -> serde_json::Value {
        // Version 0 stored a bare array of projects at the top level.
        if value.is_array() {
            return serde_json::json!({ "schema_version": 1, "projects": value });
        }
        value
    }
}

fn projects_path(dir: &std::path::Path) -> std::path::PathBuf {
    dir.join("projects.json")
}

pub(crate) fn load_projects_from(dir: &std::path::Path) -> persist::Loaded<ProjectStore> {
    persist::load_json::<ProjectStore>(&projects_path(dir))
}

pub(crate) fn read_projects_from(dir: &std::path::Path) -> Vec<Project> {
    load_projects_from(dir).value.projects
}

pub(crate) fn read_projects(app: &AppHandle) -> Vec<Project> {
    read_projects_from(&crate::workspace::active_workspace_dir(app))
}

pub(crate) fn write_projects_to(
    dir: &std::path::Path,
    projects: &Vec<Project>,
) -> Result<(), String> {
    let store = ProjectStore {
        schema_version: <ProjectStore as persist::Versioned>::VERSION,
        projects: projects.clone(),
    };
    persist::write_json_with_backup(&projects_path(dir), &store).map_err(|e| e.to_string())
}

pub(crate) fn write_projects(app: &AppHandle, projects: &Vec<Project>) -> Result<(), String> {
    write_projects_to(&crate::workspace::active_workspace_dir(app), projects)
}

pub(crate) fn register_project_in_workspace(
    workspace_dir: &std::path::Path,
    project_path: &str,
    godot_version: String,
) -> Result<Project, String> {
    let project_path = native_path(project_path);
    if let Some(existing) = read_projects_from(workspace_dir)
        .into_iter()
        .find(|project| same_path(&project.path, &project_path))
    {
        return Ok(existing);
    }

    let name = resolve_project_name(&project_path).unwrap_or_else(|| {
        Path::new(&project_path)
            .file_name()
            .map(|n| n.to_string_lossy().to_string())
            .unwrap_or_else(|| project_path.clone())
    });
    let project = Project {
        id: Uuid::new_v4().to_string(),
        name,
        path: project_path.clone(),
        godot_version,
        created_at: chrono::Utc::now().to_rfc3339(),
        last_opened: None,
        category: None,
        pinned: false,
        sort_order: 0,
        launch_arguments: String::new(),
        tags: resolve_project_tags(&project_path),
        total_time_seconds: 0,
        session_started_at_ms: None,
        time_today_seconds: 0,
        time_week_seconds: 0,
        missing: false,
    };
    let mut project = project;
    let mut existing: Option<Project> = None;
    persist::update_json::<ProjectStore, _>(&projects_path(workspace_dir), |store| {
        if let Some(found) = store.projects.iter().find(|p| same_path(&p.path, &project_path)) {
            existing = Some(found.clone());
            return;
        }
        project.sort_order = next_sort_order(&store.projects, &None);
        store.projects.push(project.clone());
    })
    .map_err(|e| e.to_string())?;
    if let Some(found) = existing {
        return Ok(found);
    }
    let _ = crate::project_identity::ensure_project_identity(
        &project.path,
        &project.id,
        project.category.as_deref(),
    );
    Ok(project)
}

/// Serializes read-modify-write on the project registry so the UI, the watcher,
/// and the session-settle thread cannot clobber each other's updates. The vec is
/// read from disk under the lock, mutated, and written back atomically.
pub(crate) fn update_projects(
    app: &AppHandle,
    mutate: impl FnOnce(&mut Vec<Project>),
) -> Result<Vec<Project>, String> {
    let path = projects_path(&crate::workspace::active_workspace_dir(app));
    persist::update_json::<ProjectStore, _>(&path, |store| mutate(&mut store.projects))
        .map(|store| store.projects)
        .map_err(|e| e.to_string())
}

pub async fn get_projects_health(app: AppHandle) -> persist::LoadStatus {
    load_projects_from(&crate::workspace::active_workspace_dir(&app)).status
}

pub async fn restore_projects_from_backup(app: AppHandle) -> Result<usize, String> {
    let dir = crate::workspace::active_workspace_dir(&app);
    let backup = persist::backup_path(&projects_path(&dir));
    let loaded = persist::load_json::<ProjectStore>(&backup);
    if loaded.status != persist::LoadStatus::Ok {
        return Err("No usable backup to restore from.".into());
    }
    write_projects_to(&dir, &loaded.value.projects)?;
    Ok(loaded.value.projects.len())
}

pub(crate) fn epoch_ms() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_millis() as u64)
        .unwrap_or(0)
}

fn settle_project_session(app: &AppHandle, id: &str, active_elapsed: Option<std::time::Duration>) {
    let mut added_ms = 0u64;
    let mut session_start_ms: Option<u64> = None;
    let _ = update_projects(app, |projects| {
        let Some(project) = projects.iter_mut().find(|p| p.id == id) else {
            return;
        };
        match active_elapsed {
            Some(d) => {
                let marker = project.session_started_at_ms.take();
                added_ms = (d.as_millis() as u64).saturating_sub(SESSION_START_DELAY_MS);
                session_start_ms =
                    Some(marker.unwrap_or_else(|| epoch_ms().saturating_sub(added_ms)));
            }
            None => {
                if let Some(start) = project.session_started_at_ms.take() {
                    let observed_end = crate::time_stats::last_active_ms(app).max(start);
                    let end = epoch_ms().min(observed_end);
                    let elapsed_ms = end.saturating_sub(start);
                    added_ms = elapsed_ms.saturating_sub(SESSION_START_DELAY_MS);
                    session_start_ms = Some(start);
                }
            }
        }
        if added_ms > 0 {
            project.total_time_seconds += added_ms / 1000;
        }
    });
    if let Some(start_ms) = session_start_ms {
        crate::time_stats::record_session(app, id, start_ms, added_ms / 1000);
    }
}

pub(crate) fn settle_stale_sessions(app: &AppHandle) {
    settle_stale_sessions_inner(app, &LAST_SETTLE_OK, &SETTLE_LOCK, || {
        process::find_running_godot_processes()
    });
}

fn settle_due(last_ok: Option<Instant>, now: Instant) -> bool {
    match last_ok {
        None => true,
        Some(t) => now.saturating_duration_since(t) > SETTLE_OK_TTL,
    }
}

fn settle_stale_sessions_inner(
    app: &AppHandle,
    last_ok: &Mutex<Option<Instant>>,
    settle_lock: &Mutex<()>,
    find_processes: impl FnOnce() -> Result<Vec<process::RunningProcess>, String>,
) {
    let _settling = settle_lock.lock().unwrap_or_else(std::sync::PoisonError::into_inner);

    let need = {
        let guard = last_ok.lock().unwrap_or_else(|e| e.into_inner());
        settle_due(*guard, Instant::now())
    };
    if !need {
        return;
    }

    let running: std::collections::HashSet<String> = {
        let Some(state) = app.try_state::<ActiveProcesses>() else {
            return;
        };
        let active = state.0.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        active.keys().cloned().collect()
    };
    let projects = read_projects(app);

    let Ok(os_running) = find_processes() else {
        return;
    };

    for p in projects {
        if p.session_started_at_ms.is_some() && !running.contains(&p.id) {
            if let Some(running_process) = os_running
                .iter()
                .find(|process| !process.is_export && same_path(&process.project_path, &p.path))
            {
                retrack_stale_session(
                    app,
                    &p,
                    TrackedHandle::Pid {
                        pid: running_process.pid,
                        project_path: p.path.clone(),
                    },
                    false,
                );
            } else {
                settle_project_session(app, &p.id, None);
            }
        }
    }

    *last_ok.lock().unwrap_or_else(|e| e.into_inner()) = Some(Instant::now());
}

fn retrack_stale_session(app: &AppHandle, project: &Project, handle: TrackedHandle, reopen_when_closed: bool) {
    let Some(state) = app.try_state::<ActiveProcesses>() else {
        return;
    };

    let id = project.id.clone();
    let app_clone = app.clone();

    let tracked = TrackedProcess {
        handle,
        kill_tree: false,
        pid_revalidated: false,
        launched_at: std::time::UNIX_EPOCH
            + std::time::Duration::from_millis(
                project
                    .session_started_at_ms
                    .unwrap_or_else(|| epoch_ms())
                    .saturating_sub(SESSION_START_DELAY_MS),
            ),
    };
    state.0.lock().unwrap_or_else(std::sync::PoisonError::into_inner).insert(id.clone(), tracked);

    std::thread::spawn(move || {
        wait_until_exited(&app_clone, &id, reopen_when_closed);
    });
}

#[cfg(target_os = "linux")]
fn case_fold(path: &str) -> String {
    path.to_string()
}

#[cfg(not(target_os = "linux"))]
fn case_fold(path: &str) -> String {
    path.to_lowercase()
}

fn normalize_path(path: &str) -> String {
    let trimmed = path.trim_end_matches(['/', '\\']);
    case_fold(if trimmed.is_empty() { path } else { trimmed })
}

pub fn same_path(a: &str, b: &str) -> bool {
    // C:/x and C:\x name the same folder on Windows, so compare them with one separator.
    // normalize_path alone stays the stored key (dismissed projects), so it must not change.
    let comparable = |path: &str| {
        let normalized = normalize_path(path);
        if cfg!(windows) { normalized.replace('\\', "/") } else { normalized }
    };
    comparable(a) == comparable(b)
}

pub fn path_is_within(path: &str, folder: &str) -> bool {
    fn normalize_candidate(value: &str) -> String {
        let trimmed = value.trim_end_matches(['/', '\\']);
        let trimmed = if trimmed.is_empty() { value } else { trimmed };
        case_fold(&trimmed.replace('\\', "/"))
    }

    let path = normalize_candidate(path);
    let folder = normalize_candidate(folder);
    if folder.is_empty() {
        return false;
    }
    if path == folder {
        return true;
    }
    if folder.ends_with('/') {
        // a bare root such as "/" or "c:/" keeps its separator after trimming
        return path.starts_with(&folder);
    }
    match path.strip_prefix(&folder) {
        Some(rest) => rest.starts_with('/'),
        None => false,
    }
}

pub fn contains_path(paths: &[String], path: &str) -> bool {
    paths.iter().any(|p| same_path(p, path))
}

fn undismiss(app: &AppHandle, path: &str) {
    let mut s = settings::read_settings(app);
    let before = s.dismissed_project_paths.len();
    s.dismissed_project_paths.retain(|p| !same_path(p, path));
    if s.dismissed_project_paths.len() != before {
        let _ = settings::write_settings(app, &s);
    }
    let mut archive = read_dismissed_archive(app);
    if take_archived(&mut archive, path).is_some() {
        let _ = write_dismissed_archive(app, &archive);
    }
}

fn archive_key(path: &str) -> String {
    let key = normalize_path(path);
    if cfg!(windows) { key.replace('\\', "/") } else { key }
}

/// Removes the archived entry for `path`, also matching keys saved with backslashes by older builds.
fn take_archived(archive: &mut BTreeMap<String, Project>, path: &str) -> Option<Project> {
    if let Some(found) = archive.remove(&archive_key(path)) {
        return Some(found);
    }
    let legacy = archive.keys().find(|key| same_path(key, path)).cloned()?;
    archive.remove(&legacy)
}

fn dismissed_archive_file(app: &AppHandle) -> PathBuf {
    crate::workspace::active_workspace_dir(app).join("dismissed_projects.json")
}

fn read_dismissed_archive(app: &AppHandle) -> BTreeMap<String, Project> {
    let file = dismissed_archive_file(app);
    if !file.exists() {
        return BTreeMap::new();
    }
    serde_json::from_str(&fs::read_to_string(&file).unwrap_or_default()).unwrap_or_default()
}

fn write_dismissed_archive(app: &AppHandle, archive: &BTreeMap<String, Project>) -> Result<(), String> {
    persist::write_json(&dismissed_archive_file(app), archive).map_err(|e| e.to_string())
}

fn next_sort_order(projects: &[Project], category: &Option<String>) -> i64 {
    projects
        .iter()
        .filter(|p| !p.pinned && &p.category == category)
        .map(|p| p.sort_order)
        .max()
        .map(|m| m + 1)
        .unwrap_or(0)
}

pub async fn list_projects(app: AppHandle) -> Vec<Project> {
    tokio::task::spawn_blocking(move || list_projects_blocking(&app))
        .await
        .unwrap_or_default()
}

/// Brings registry entries in line with what is on disk. A project whose
/// `project.godot` cannot be read right now (unplugged drive, offline network
/// share, deleted folder) is kept and flagged `missing`; it is only ever
/// removed through an explicit `remove_project` call. Returns true when a
/// persisted field changed and the registry should be written back.
fn reconcile_with_disk(
    projects: &mut [Project],
    file_info: impl Fn(&str) -> Option<ProjectFileInfo>,
) -> bool {
    let mut changed = false;
    for p in projects.iter_mut() {
        let native = native_path(&p.path);
        if native != p.path {
            p.path = native;
            changed = true;
        }
        let Some(info) = file_info(&p.path) else {
            p.missing = true;
            continue;
        };
        p.missing = false;
        if p.tags.is_empty() && !info.tags.is_empty() {
            p.tags = info.tags;
            changed = true;
        }
        let folder = Path::new(&p.path)
            .file_name()
            .map(|n| n.to_string_lossy().to_string());
        if let (Some(folder_name), Some(resolved)) = (folder, info.name) {
            if p.name == folder_name && !resolved.trim().is_empty() && resolved != p.name {
                p.name = resolved;
                changed = true;
            }
        }
    }
    changed
}

pub(crate) fn list_projects_blocking(app: &AppHandle) -> Vec<Project> {
    let app = app.clone();
    settle_stale_sessions(&app);
    let mut kept = read_projects(&app);
    let mut file_infos: HashMap<String, Option<ProjectFileInfo>> = HashMap::new();
    for p in &kept {
        let path = native_path(&p.path);
        let info = cached_project_file_info(&path);
        file_infos.insert(path, info);
    }
    let lookup = |path: &str| file_infos.get(path).cloned().flatten();

    let running = running_project_ids(&app);
    let mut needs_write = reconcile_with_disk(&mut kept, lookup);
    let mut probe = kept.clone();
    needs_write |= !fold_worktree_duplicates(&mut probe, &running).is_empty();

    if needs_write {
        // Re-apply on the registry as it is on disk, under its lock, so a
        // concurrent update is never overwritten by this refresh.
        let mut merges = Vec::new();
        let updated = update_projects(&app, |projects| {
            reconcile_with_disk(projects, |path: &str| {
                file_infos
                    .get(path)
                    .cloned()
                    .unwrap_or_else(|| cached_project_file_info(path))
            });
            merges = fold_worktree_duplicates(projects, &running);
        });
        match updated {
            Ok(projects) => {
                // `update_projects` returns the in-memory value, which still
                // carries the `missing` flags set inside the closure.
                kept = projects;
                for (from, from_path, into) in &merges {
                    crate::time_stats::merge_project_stats(&app, from, Path::new(from_path), into);
                }
            }
            Err(_) => kept = probe,
        }
    }
    for p in kept.iter().filter(|p| !p.missing) {
        ensure_project_identity_cached(&p.path, &p.id, p.category.as_deref());
    }
    let workspace_dir = crate::workspace::active_workspace_dir(&app);
    crate::time_stats::flush_pending_in(&workspace_dir, &kept);
    let stats = crate::time_stats::read_stats_for(&workspace_dir, &kept);
    let now = chrono::Local::now();
    for p in kept.iter_mut() {
        let (today, week) = crate::time_stats::breakdown(&stats, &p.id, now);
        p.time_today_seconds = today;
        p.time_week_seconds = week;
    }
    kept
}

fn merge_project_into(target: &mut Project, duplicate: Project) {
    target.total_time_seconds += duplicate.total_time_seconds;
    target.pinned |= duplicate.pinned;
    for tag in duplicate.tags {
        if !target.tags.contains(&tag) {
            target.tags.push(tag);
        }
    }
    if duplicate.last_opened > target.last_opened {
        target.last_opened = duplicate.last_opened;
    }
}

fn running_project_ids(app: &AppHandle) -> std::collections::HashSet<String> {
    app.try_state::<ActiveProcesses>()
        .map(|state| {
            state
                .0
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .keys()
                .cloned()
                .collect()
        })
        .unwrap_or_default()
}

/// Missing projects are never folded: their repository cannot be inspected.
fn fold_worktree_duplicates(
    projects: &mut Vec<Project>,
    running: &std::collections::HashSet<String>,
) -> Vec<(String, String, String)> {
    let mut owners: HashMap<crate::repo_identity::RepoIdentity, usize> = HashMap::new();
    let mut folded: Vec<Project> = Vec::with_capacity(projects.len());
    let mut merges: Vec<(String, String, String)> = Vec::new();
    for project in projects.drain(..) {
        let identity = if project.missing {
            None
        } else {
            crate::repo_identity::identity(Path::new(&project.path))
        };
        let busy = project.session_started_at_ms.is_some() || running.contains(&project.id);
        match identity.as_ref().and_then(|id| owners.get(id).copied()) {
            Some(owner) if !busy => {
                merges.push((project.id.clone(), project.path.clone(), folded[owner].id.clone()));
                merge_project_into(&mut folded[owner], project);
            }
            _ => {
                if let Some(id) = identity {
                    owners.entry(id).or_insert(folded.len());
                }
                folded.push(project);
            }
        }
    }
    *projects = folded;
    merges
}

fn capitalize_word(word: &str) -> String {
    let mut chars = word.chars();
    match chars.next() {
        Some(first) => first.to_uppercase().collect::<String>() + &chars.as_str().to_lowercase(),
        None => String::new(),
    }
}

fn split_naming_words(name: &str) -> Vec<String> {
    let mut words: Vec<String> = Vec::new();
    let mut current = String::new();
    let chars: Vec<char> = name.chars().collect();
    let n = chars.len();
    for (i, &c) in chars.iter().enumerate() {
        if !c.is_alphanumeric() {
            if !current.is_empty() {
                words.push(std::mem::take(&mut current));
            }
            continue;
        }
        if !current.is_empty() {
            let last = current.chars().last().unwrap();
            let split = (last.is_lowercase() || last.is_ascii_digit())
                && c.is_uppercase()
                || last.is_uppercase()
                    && c.is_uppercase()
                    && i + 1 < n
                    && chars[i + 1].is_lowercase();
            if split {
                words.push(std::mem::take(&mut current));
            }
        }
        current.push(c);
    }
    if !current.is_empty() {
        words.push(current);
    }
    words
}

pub(crate) fn apply_naming_convention(name: &str, convention: &str) -> String {
    sanitize_folder_name(&convert_naming(name, convention))
}

fn convert_naming(name: &str, convention: &str) -> String {
    let words = split_naming_words(name);
    if words.is_empty() {
        return name.trim().to_string();
    }
    match convention {
        "kebab-case" => words
            .iter()
            .map(|w| w.to_lowercase())
            .collect::<Vec<_>>()
            .join("-"),
        "snake_case" => words
            .iter()
            .map(|w| w.to_lowercase())
            .collect::<Vec<_>>()
            .join("_"),
        "camelCase" => {
            let mut out = String::new();
            for (i, w) in words.iter().enumerate() {
                if i == 0 {
                    out.push_str(&w.to_lowercase());
                } else {
                    out.push_str(&capitalize_word(w));
                }
            }
            out
        }
        "PascalCase" => words.iter().map(|w| capitalize_word(w)).collect::<String>(),
        "Title Case" => words
            .iter()
            .map(|w| capitalize_word(w))
            .collect::<Vec<_>>()
            .join(" "),
        _ => name.to_string(),
    }
}

/// Quotes a value for project.godot, escaping `\` and `"`. Control characters are refused.
pub(crate) fn godot_quote(value: &str) -> Result<String, String> {
    if value.chars().any(char::is_control) {
        return Err("Names and tags cannot contain control characters".into());
    }
    let mut out = String::with_capacity(value.len() + 2);
    out.push('"');
    for c in value.chars() {
        if c == '\\' || c == '"' {
            out.push('\\');
        }
        out.push(c);
    }
    out.push('"');
    Ok(out)
}

/// Reads the quoted strings of a `PackedStringArray(...)` body, honouring escapes.
fn parse_quoted_list(inner: &str) -> Vec<String> {
    let mut items = Vec::new();
    let mut current: Option<String> = None;
    let mut chars = inner.chars();
    while let Some(c) = chars.next() {
        match (&mut current, c) {
            (None, '"') => current = Some(String::new()),
            (Some(buf), '\\') => {
                if let Some(next) = chars.next() {
                    buf.push(match next {
                        'n' => '\n',
                        't' => '\t',
                        other => other,
                    });
                }
            }
            (Some(_), '"') => items.extend(current.take()),
            (Some(buf), other) => buf.push(other),
            (None, _) => {}
        }
    }
    items
}

/// Edits the lines of a project.godot text and keeps its line ending and trailing newline.
fn edit_godot_lines(text: &str, edit: impl FnOnce(&mut Vec<String>)) -> String {
    let eol = if text.contains("\r\n") { "\r\n" } else { "\n" };
    let mut lines: Vec<String> = text.lines().map(String::from).collect();
    edit(&mut lines);
    let mut out = lines.join(eol);
    if text.is_empty() || text.ends_with('\n') {
        out.push_str(eol);
    }
    out
}

/// Replaces the `key=` line, or adds it under `[application]` when it is missing.
fn set_application_key(lines: &mut Vec<String>, key: &str, line: String, replace_all: bool) {
    let prefix = format!("{key}=");
    let mut found = false;
    for existing in lines.iter_mut() {
        if existing.trim().starts_with(&prefix) {
            *existing = line.clone();
            found = true;
            if !replace_all {
                break;
            }
        }
    }
    if found {
        return;
    }
    if let Some(idx) = lines.iter().position(|l| l.trim() == "[application]") {
        lines.insert(idx + 1, line);
    } else {
        lines.push(String::new());
        lines.push("[application]".to_string());
        lines.push(line);
    }
}

pub(crate) fn write_godot_file(path: &Path, content: &str) -> Result<(), String> {
    persist::write_bytes(path, content.as_bytes()).map_err(|e| e.to_string())
}

/// Folder names must stay one path component: no separators, drive letters or `..`.
fn sanitize_folder_name(name: &str) -> String {
    let cleaned: String = name
        .chars()
        .map(|c| if c.is_control() || "\\/:*?\"<>|".contains(c) { '_' } else { c })
        .collect();
    cleaned.trim().trim_end_matches(['.', ' ']).to_string()
}

pub async fn create_project(
    app: AppHandle,
    name: String,
    location: String,
    godot_version: String,
    icon_path: Option<String>,
    template_id: Option<String>,
    category: Option<String>,
) -> Result<Project, String> {
    let settings = settings::read_settings(&app);
    let folder_name = apply_naming_convention(&name, &settings.directory_naming_convention);
    if folder_name.is_empty() {
        return Err("Enter a valid project name".into());
    }
    let name_value = godot_quote(&name)?;
    let project_dir = PathBuf::from(&location).join(&folder_name);
    if project_dir.exists() {
        return Err(format!(
            "A folder named '{}' already exists at this location",
            folder_name
        ));
    }

    if let Some(ref tid) = template_id {
        let template_src = crate::templates::template_dir(&app, tid);
        if !template_src.exists() {
            return Err("Template not found".into());
        }
        crate::templates::copy_dir(&template_src, &project_dir, &[".git", ".godot"])?;
        let _ = fs::remove_file(project_dir.join("template.json"));
    } else {
        fs::create_dir_all(&project_dir).map_err(|e| e.to_string())?;
    }

    let feature_tag = version_feature_tag(&godot_version);
    let mut project_godot = format!(
        "; Engine configuration file.\n\n[application]\n\nconfig/name={}\nconfig/icon=\"res://icon.svg\"\nconfig/features=PackedStringArray(\"{}\")\n",
        name_value, feature_tag
    );

    if let Some(icon) = &icon_path {
        let src = PathBuf::from(icon);
        if src.is_file() {
            let ext = src.extension().and_then(|e| e.to_str()).unwrap_or("svg");
            let icon_name = format!("icon.{ext}");
            let dest = project_dir.join(&icon_name);
            fs::copy(&src, dest).map_err(|e| e.to_string())?;
            if ext != "svg" {
                project_godot =
                    project_godot.replace("res://icon.svg", &format!("res://icon.{ext}"));
            }
        }
    } else if template_id.is_none() {
        fs::write(project_dir.join("icon.svg"), DEFAULT_ICON_SVG).map_err(|e| e.to_string())?;
    }

    if project_dir.join("project.godot").exists() {
        let existing = fs::read_to_string(project_dir.join("project.godot")).map_err(|e| e.to_string())?;
        let updated = edit_godot_lines(&existing, |lines| {
            set_application_key(lines, "config/name", format!("config/name={name_value}"), true)
        });
        write_godot_file(&project_dir.join("project.godot"), &updated)?;
    } else {
        fs::write(project_dir.join("project.godot"), &project_godot).map_err(|e| e.to_string())?;
        let _ = fs::create_dir(project_dir.join(".godot"));
    }

    let project_path = project_dir.to_string_lossy().to_string();
    let mut effective_category = category.as_ref().and_then(|c| {
        if c.trim().is_empty() {
            None
        } else {
            Some(c.clone())
        }
    });
    if effective_category.is_none() {
        effective_category = crate::categories::category_for_path(&app, &project_path);
    }
    let tags = resolve_project_tags(&project_path);
    let project = Project {
        id: Uuid::new_v4().to_string(),
        name,
        path: project_path,
        godot_version,
        created_at: chrono::Utc::now().to_rfc3339(),
        last_opened: None,
        category: effective_category.clone(),
        pinned: false,
        sort_order: 0,
        launch_arguments: String::new(),
        tags,
        total_time_seconds: 0,
        session_started_at_ms: None,
        time_today_seconds: 0,
        time_week_seconds: 0,
        missing: false,
    };

    let mut project = project;
    let added = project.clone();
    update_projects(&app, |projects| {
        project.sort_order = next_sort_order(projects, &effective_category);
        projects.push(project.clone());
    })?;
    let project = Project { sort_order: project.sort_order, ..added };
    let _ = crate::project_identity::ensure_project_identity(
        &project.path,
        &project.id,
        project.category.as_deref(),
    );
    undismiss(&app, &project.path);
    if !project.godot_version.is_empty() {
        let _ =
            crate::godotenv::pin_version(&project.path, &project.godot_version, settings.use_mise);
    }
    Ok(project)
}

pub async fn duplicate_project(
    app: AppHandle,
    id: String,
    name: String,
    dest_dir: Option<String>,
) -> Result<Project, String> {
    let settings = settings::read_settings(&app);
    let projects = read_projects(&app);
    let source = projects
        .into_iter()
        .find(|p| p.id == id)
        .ok_or_else(|| "Project not found".to_string())?;
    let source_dir = PathBuf::from(&source.path);
    if !source_dir.is_dir() {
        return Err("Source project folder not found".into());
    }

    let dest = match dest_dir {
        Some(d) if !d.trim().is_empty() => PathBuf::from(d),
        _ => source_dir.parent().unwrap_or(&source_dir).to_path_buf(),
    };
    let folder_name = apply_naming_convention(&name, &settings.directory_naming_convention);
    if folder_name.is_empty() {
        return Err("Enter a valid project name".into());
    }
    let name_value = godot_quote(&name)?;
    let target_dir = dest.join(&folder_name);
    if target_dir.exists() {
        return Err(format!(
            "A folder named '{}' already exists at this location",
            folder_name
        ));
    }

    crate::templates::copy_dir(&source_dir, &target_dir, &[".git", ".godot"])?;

    let godot_path = target_dir.join("project.godot");
    if godot_path.exists() {
        let existing = fs::read_to_string(&godot_path).map_err(|e| e.to_string())?;
        let updated = edit_godot_lines(&existing, |lines| {
            set_application_key(lines, "config/name", format!("config/name={name_value}"), true)
        });
        write_godot_file(&godot_path, &updated)?;
    }

    let project_path = target_dir.to_string_lossy().to_string();
    let tags = resolve_project_tags(&project_path);
    let category = source
        .category
        .clone()
        .or_else(|| crate::categories::category_for_path(&app, &project_path));
    let project = Project {
        id: Uuid::new_v4().to_string(),
        name,
        path: project_path,
        godot_version: source.godot_version.clone(),
        created_at: chrono::Utc::now().to_rfc3339(),
        last_opened: None,
        category: category.clone(),
        pinned: false,
        sort_order: 0,
        launch_arguments: String::new(),
        tags,
        total_time_seconds: 0,
        session_started_at_ms: None,
        time_today_seconds: 0,
        time_week_seconds: 0,
        missing: false,
    };

    let mut project = project;
    update_projects(&app, |projects| {
        project.sort_order = next_sort_order(projects, &category);
        projects.push(project.clone());
    })?;
    if let Err(error) = crate::project_todos::copy_project_todos(&app, &id, &project.id) {
        eprintln!("Could not copy to-dos to the duplicated project: {error}");
    }
    // Copies exclude identity markers; stamp a new identity so the two projects
    // track time independently.
    let _ = crate::project_identity::ensure_project_identity(
        &project.path,
        &project.id,
        project.category.as_deref(),
    );
    undismiss(&app, &project.path);
    if !project.godot_version.is_empty() {
        let _ =
            crate::godotenv::pin_version(&project.path, &project.godot_version, settings.use_mise);
    }
    Ok(project)
}

pub(crate) fn project_has_main_scene(project_path: &str) -> bool {
    let Ok(content) = fs::read_to_string(Path::new(project_path).join("project.godot")) else {
        return true;
    };
    let mut in_application = false;
    for line in content.lines() {
        let trimmed = line.trim();
        if trimmed.starts_with('[') {
            in_application = trimmed.trim_matches(['[', ']']) == "application";
            continue;
        }
        if !in_application {
            continue;
        }
        let Some((key, value)) = trimmed.split_once('=') else {
            continue;
        };
        if key.trim() != "run/main_scene" {
            continue;
        }
        if !value.trim().trim_matches('"').is_empty() {
            return true;
        }
    }
    false
}

fn version_feature_tag(tag: &str) -> String {
    let cleaned = tag.trim().trim_start_matches('v');
    let mut parts = cleaned.split(['.', '-']);
    let is_num = |s: &str| !s.is_empty() && s.bytes().all(|b| b.is_ascii_digit());
    match (parts.next(), parts.next()) {
        (Some(m), Some(n)) if is_num(m) && is_num(n) => format!("{}.{}", m, n),
        _ => "4.3".to_string(),
    }
}

fn rebind_project_to_spec(
    p: &mut Project,
    spec: &crate::godotenv::DetectedVersion,
    installed: &[InstalledGodotVersion],
) -> bool {
    let Some(v) = crate::godotenv::best_match(spec, installed) else {
        return false;
    };
    if p.godot_version == v.tag {
        return false;
    }
    if !p.godot_version.is_empty() {
        let bound_is_mono = p.godot_version.trim_end().ends_with("-mono");
        if bound_is_mono == spec.is_dotnet {
            return false;
        }
    }
    p.godot_version = v.tag.clone();
    true
}

pub fn rebind_projects_to_version(app: &AppHandle, version: &InstalledGodotVersion) {
    let installed = crate::godot_versions::read_registry(app);
    let _ = update_projects(app, |projects| {
        for p in projects.iter_mut() {
            let Some(spec) = crate::godotenv::detect_version(&p.path) else {
                continue;
            };
            if !crate::godotenv::matches_detected(&spec, &version.tag) {
                continue;
            }
            rebind_project_to_spec(p, &spec, &installed);
        }
    });
}

pub fn rebind_projects_to_installed(app: &AppHandle) {
    let installed = crate::godot_versions::read_registry(app);
    let _ = update_projects(app, |projects| {
        for p in projects.iter_mut() {
            let Some(spec) = crate::godotenv::detect_version(&p.path) else {
                continue;
            };
            rebind_project_to_spec(p, &spec, &installed);
        }
    });
}

enum Registered {
    New,
    Archived,
    Relocated,
}

pub fn register_project(
    app: AppHandle,
    path: String,
    godot_version: String,
    category: Option<String>,
) -> Result<Project, String> {
    if !PathBuf::from(&path).join("project.godot").exists() {
        return Err("No project.godot found in the selected folder".into());
    }
    let category = category.filter(|c| !c.trim().is_empty());
    let rule_category = if category.is_none() {
        crate::categories::category_for_path(&app, &path)
    } else {
        None
    };

    let mut archive = read_dismissed_archive(&app);
    let mut outcome: Option<Result<(Project, Registered), String>> = None;
    update_projects(&app, |projects| {
        outcome = Some(register_into(&app, projects, &mut archive, &path, godot_version, category, rule_category));
    })?;
    let (project, kind) = outcome.ok_or("Could not register the project")??;
    match kind {
        Registered::Archived => {
            if let Err(error) = write_dismissed_archive(&app, &archive) {
                eprintln!("Could not update the dismissed project archive: {error}");
            }
        }
        Registered::Relocated => undismiss(&app, &path),
        Registered::New => {}
    }
    let _ = crate::project_identity::ensure_project_identity(&path, &project.id, project.category.as_deref());
    if matches!(kind, Registered::Archived) {
        undismiss(&app, &path);
    }
    Ok(project)
}

fn register_into(
    app: &AppHandle,
    projects: &mut Vec<Project>,
    archive: &mut BTreeMap<String, Project>,
    path: &str,
    godot_version: String,
    category: Option<String>,
    rule_category: Option<String>,
) -> Result<(Project, Registered), String> {
    let path = path.to_string();
    let folder_name = PathBuf::from(&path)
        .file_name()
        .map(|n| n.to_string_lossy().to_string())
        .unwrap_or_else(|| "Untitled".into());
    let name = resolve_project_name(&path).unwrap_or(folder_name);

    if projects.iter().any(|p| same_path(&p.path, &path)) {
        return Err("This project is already in your library".into());
    }
    if let Some(identity) = crate::repo_identity::identity(Path::new(&path)) {
        if let Some(existing) = projects
            .iter()
            .find(|p| crate::repo_identity::identity(Path::new(&p.path)).as_ref() == Some(&identity))
        {
            return Err(format!(
                "This is another worktree of \"{}\", which is already in your library. Switch worktrees from its Git sidebar.",
                existing.name
            ));
        }
    }

    // A project folder carries its own identity marker, so we can recognize it
    // again after it is renamed or moved. When its previous location no longer
    // exists this is the same project at a new path: repoint the existing entry
    // instead of adding a duplicate that would restart time tracking at zero.
    let carried_id = crate::project_identity::read_project_identity(&path);
    let carried_category = crate::project_identity::read_project_category(&path);
    if let Some(id) = &carried_id {
        if let Some(idx) = projects.iter().position(|p| &p.id == id) {
            let old = Path::new(&projects[idx].path);
            // An offline drive also makes the old path vanish, so only take over the entry when the
            // drive (or share) the old path lived on is reachable. A renamed or deleted parent folder is fine.
            let old_parent_online = old.ancestors().last().map(|root| root.as_os_str().is_empty() || root.exists()).unwrap_or(false);
            if !same_path(&projects[idx].path, &path) && !old.join("project.godot").exists() && old_parent_online {
                let updated = relocate_project_entry(app, projects, idx, &path, godot_version, category, rule_category);
                return Ok((updated, Registered::Relocated));
            }
        }
    }

    if let Some(mut archived) = take_archived(archive, &path) {
        archived.session_started_at_ms = None;
        archived.time_today_seconds = 0;
        archived.time_week_seconds = 0;
        let folder_name = PathBuf::from(&path).file_name().map(|n| n.to_string_lossy().to_string());
        if let Some(folder) = folder_name {
            if archived.name == folder {
                if let Some(resolved) = resolve_project_name(&path) {
                    if !resolved.trim().is_empty() {
                        archived.name = resolved;
                    }
                }
            }
        }
        if !godot_version.is_empty() {
            archived.godot_version = godot_version;
        }
        if let Some(cat) = &category {
            archived.category = Some(cat.clone());
        } else if archived.category.is_none() {
            archived.category = rule_category.clone();
        }
        if archived.godot_version.is_empty() {
            if let Some(spec) = crate::godotenv::detect_version(&path) {
                let installed = crate::godot_versions::read_registry(app);
                if let Some(v) = crate::godotenv::best_match(&spec, &installed) {
                    archived.godot_version = v.tag.clone();
                }
            }
        }
        if archived.godot_version.is_empty() {
            if let Some(tag) = crate::discovery::engine_match_tag(app, &path) {
                archived.godot_version = tag;
            }
        }
        // A stale archive entry can carry an id that is in use again.
        if projects.iter().any(|p| p.id == archived.id) {
            archived.id = Uuid::new_v4().to_string();
        }
        projects.push(archived.clone());
        return Ok((archived, Registered::Archived));
    }

    let mut godot_version = godot_version;
    if godot_version.is_empty() {
        if let Some(spec) = crate::godotenv::detect_version(&path) {
            let installed = crate::godot_versions::read_registry(app);
            if let Some(v) = crate::godotenv::best_match(&spec, &installed) {
                godot_version = v.tag.clone();
            }
        }
    }
    if godot_version.is_empty() {
        if let Some(tag) = crate::discovery::engine_match_tag(app, &path) {
            godot_version = tag;
        }
    }
    let tags = resolve_project_tags(&path);
    // Reuse the id carried by the folder when it is free (for example the
    // project was dropped from the library but its stats survive). A folder
    // copied from a tracked project keeps a marker whose id is still in use, so
    // that copy gets a fresh id instead.
    let project_id = match carried_id {
        Some(id) if !projects.iter().any(|p| p.id == id) => id,
        _ => Uuid::new_v4().to_string(),
    };
    // When the project is recognized again after being dropped from the library
    // (renamed/moved folder), restore the category it carried with it so it
    // doesn't fall back to Uncategorized.
    if category.is_none() {
        if let Some(name) = &carried_category {
            crate::categories::ensure_category_exists(app, name);
        }
    }
    let category = category.or(carried_category).or(rule_category);
    let project = Project {
        id: project_id.clone(),
        name,
        path: path.clone(),
        godot_version,
        created_at: chrono::Utc::now().to_rfc3339(),
        last_opened: None,
        sort_order: next_sort_order(projects, &category),
        category,
        pinned: false,
        launch_arguments: String::new(),
        tags,
        total_time_seconds: crate::time_stats::total_seconds_for(app, &project_id, Path::new(&path)),
        session_started_at_ms: None,
        time_today_seconds: 0,
        time_week_seconds: 0,
        missing: false,
    };
    projects.push(project.clone());
    Ok((project, Registered::New))
}

/// Repoint an existing tracked project to a new path after its folder was
/// renamed or moved. Time tracking is stored per project id, so keeping the
/// same entry preserves all of its stats.
fn relocate_project_entry(
    app: &AppHandle,
    projects: &mut [Project],
    idx: usize,
    path: &str,
    godot_version: String,
    category: Option<String>,
    rule_category: Option<String>,
) -> Project {
    let project = &mut projects[idx];
    project.path = path.to_string();
    let folder_name = PathBuf::from(path).file_name().map(|n| n.to_string_lossy().to_string());
    if let Some(folder) = folder_name {
        if project.name == folder {
            if let Some(resolved) = resolve_project_name(path) {
                if !resolved.trim().is_empty() {
                    project.name = resolved;
                }
            }
        }
    }
    if !godot_version.is_empty() {
        project.godot_version = godot_version;
    } else if project.godot_version.is_empty() {
        if let Some(spec) = crate::godotenv::detect_version(path) {
            let installed = crate::godot_versions::read_registry(app);
            if let Some(v) = crate::godotenv::best_match(&spec, &installed) {
                project.godot_version = v.tag.clone();
            }
        }
    }
    if let Some(cat) = category {
        project.category = Some(cat);
    } else if project.category.is_none() {
        project.category = rule_category;
    }
    let tags = resolve_project_tags(path);
    if !tags.is_empty() {
        project.tags = tags;
    }
    project.clone()
}

pub async fn import_project(
    app: AppHandle,
    path: String,
    godot_version: String,
    category: Option<String>,
) -> Result<Project, String> {
    let effective_category = category.as_ref().and_then(|c| {
        if c.trim().is_empty() {
            None
        } else {
            Some(c.clone())
        }
    });
    let project = register_project(app.clone(), path.clone(), godot_version, effective_category)?;
    undismiss(&app, &path);
    Ok(project)
}

pub async fn remove_project(app: AppHandle, id: String, delete_files: bool) -> Result<(), String> {
    let project = read_projects(&app)
        .into_iter()
        .find(|p| p.id == id)
        .ok_or("Project not found")?;

    if delete_files {
        let running = app
            .try_state::<ActiveProcesses>()
            .map(|state| state.0.lock().unwrap_or_else(std::sync::PoisonError::into_inner).contains_key(&id))
            .unwrap_or(false);
        if running {
            return Err("Close the editor before deleting the project files.".into());
        }
        // Trash first: if it fails the entry stays and the folder is not re-imported as a stray.
        let path = project.path.clone();
        if Path::new(&path).exists() {
            tokio::task::spawn_blocking(move || trash::delete_all([&path]).map_err(|e| e.to_string()))
                .await
                .map_err(|e| e.to_string())??;
        }
    }

    let mut archived = false;
    if !delete_files {
        let mut snapshot = project.clone();
        snapshot.session_started_at_ms = None;
        snapshot.time_today_seconds = 0;
        snapshot.time_week_seconds = 0;
        let mut archive = read_dismissed_archive(&app);
        archive.insert(archive_key(&project.path), snapshot);
        match write_dismissed_archive(&app, &archive) {
            Ok(()) => archived = true,
            Err(error) => eprintln!("Could not archive the removed project: {error}"),
        }
    }

    let removal = update_projects(&app, |projects| projects.retain(|p| p.id != id));
    if let Err(error) = removal {
        if archived {
            let mut archive = read_dismissed_archive(&app);
            archive.remove(&archive_key(&project.path));
            let _ = write_dismissed_archive(&app, &archive);
        }
        return Err(error);
    }
    crate::time_stats::retire_project(&app, &project.id, Path::new(&project.path));

    if !delete_files {
        let mut s = crate::settings::read_settings(&app);
        if !contains_path(&s.dismissed_project_paths, &project.path) {
            s.dismissed_project_paths.push(project.path.clone());
            let _ = crate::settings::write_settings(&app, &s);
        }
    }

    crate::console::forget_console(&app, &id);

    if delete_files {
        if let Err(error) = crate::project_todos::remove_project_todos(&app, &project.id) {
            eprintln!(
                "Failed to remove todos for project {}: {}",
                project.id, error
            );
        }
    }

    Ok(())
}

pub fn reintroduce_dismissed_projects(
    app: AppHandle,
    paths: Vec<String>,
) -> Result<Vec<Project>, String> {
    let mut added = vec![];
    for path in &paths {
        if let Ok(p) = register_project(app.clone(), path.clone(), String::new(), None) {
            undismiss(&app, path);
            added.push(p);
        }
    }
    Ok(added)
}

pub fn update_project(
    app: AppHandle,
    id: String,
    updates: ProjectUpdate,
) -> Result<Project, String> {
    let use_mise = settings::read_settings(&app).use_mise;
    let mut outcome: Option<Result<Project, String>> = None;
    update_projects(&app, |projects| {
        outcome = Some(apply_project_update(projects, &id, updates, use_mise));
    })?;
    let updated = outcome.ok_or("Project not found")??;
    let _ = crate::project_identity::ensure_project_identity(
        &updated.path,
        &updated.id,
        updated.category.as_deref(),
    );
    Ok(updated)
}

fn apply_project_update(
    projects: &mut [Project],
    id: &str,
    updates: ProjectUpdate,
    use_mise: bool,
) -> Result<Project, String> {
    if let Some(path) = updates.path.as_deref().map(str::trim).filter(|p| !p.is_empty()) {
        let dir = std::path::Path::new(path);
        if !dir.join("project.godot").is_file() {
            return Err("That folder doesn't contain a Godot project.".into());
        }
        if projects.iter().any(|p| p.id != id && contains_path(&[p.path.clone()], path)) {
            return Err("That folder is already in your library as another project.".into());
        }
    }
    let project = projects
        .iter_mut()
        .find(|p| p.id == id)
        .ok_or("Project not found")?;
    if let Some(path) = updates.path.map(|p| p.trim().to_string()).filter(|p| !p.is_empty()) {
        project.path = native_path(&path);
    }
    if let Some(name) = updates.name {
        project.name = name;
    }
    if let Some(v) = updates.godot_version {
        if project.godot_version != v {
            project.godot_version = v.clone();
            if !v.is_empty() {
                let _ = crate::godotenv::pin_version(&project.path, &v, use_mise);
            }
        }
    }
    if let Some(category) = updates.category {
        project.category = if category.trim().is_empty() {
            None
        } else {
            Some(category)
        };
    }
    if let Some(pinned) = updates.pinned {
        project.pinned = pinned;
    }
    if let Some(launch_arguments) = updates.launch_arguments {
        project.launch_arguments = launch_arguments;
    }
    Ok(project.clone())
}

pub fn reorder_projects(app: AppHandle, ordered_ids: Vec<String>) -> Result<(), String> {
    update_projects(&app, |projects| {
        for (i, id) in ordered_ids.iter().enumerate() {
            if let Some(p) = projects.iter_mut().find(|p| &p.id == id) {
                p.sort_order = i as i64;
            }
        }
    })
    .map(|_| ())
}

pub(crate) fn split_launch_args(raw: &str) -> Vec<String> {
    if cfg!(windows) {
        return split_args_literal_backslash(raw);
    }
    shlex::split(raw).unwrap_or_else(|| raw.split_whitespace().map(str::to_string).collect())
}

/// Splits on whitespace and groups quoted text, but treats `\` as a plain character so
/// Windows paths like `C:\out\x.pck` survive.
fn split_args_literal_backslash(raw: &str) -> Vec<String> {
    let mut args = Vec::new();
    let mut current = String::new();
    let mut in_token = false;
    let mut quote: Option<char> = None;
    for c in raw.chars() {
        match quote {
            Some(q) if c == q => quote = None,
            Some(_) => current.push(c),
            None if c == '"' || c == '\'' => {
                quote = Some(c);
                in_token = true;
            }
            None if c.is_whitespace() => {
                if in_token {
                    args.push(std::mem::take(&mut current));
                    in_token = false;
                }
            }
            None => {
                current.push(c);
                in_token = true;
            }
        }
    }
    if quote.is_some() {
        return raw.split_whitespace().map(str::to_string).collect();
    }
    if in_token {
        args.push(current);
    }
    args
}

pub async fn open_project(
    app: AppHandle,
    id: String,
    editor: bool,
    console: Option<bool>,
) -> Result<(), String> {
    launch_project(app, id, editor, console, None)
}

pub(crate) fn launch_project(
    app: AppHandle,
    id: String,
    editor: bool,
    console: Option<bool>,
    target: Option<String>,
) -> Result<(), String> {
    let project = read_projects(&app)
        .into_iter()
        .find(|p| p.id == id)
        .ok_or("Project not found")?;
    if !Path::new(&project.path).join("project.godot").is_file() {
        return Err(
            "This project's folder is unavailable. Reconnect its drive or network share and try again."
                .into(),
        );
    }
    let project_name = resolve_project_name(&project.path).unwrap_or_else(|| project.name.clone());
    // A project-local pin takes precedence over the app binding so the editor
    // launches the same engine terminals and CI resolve.
    let project_version = crate::project_identity::read_project_version(&project.path)
        .filter(|tag| !tag.is_empty())
        .unwrap_or_else(|| project.godot_version.clone());

    if project_version.is_empty() {
        return Err("No Godot version bound to this project".into());
    }

    let versions = crate::godot_versions::list_installed_godot_versions_blocking(&app)?;
    let version = versions
        .iter()
        .find(|v| v.tag == project_version)
        .ok_or_else(|| format!("Godot {project_version} is not installed"))?;

    let mut args = vec!["--path".to_string(), project.path.clone()];
    if editor {
        args.push("-e".to_string());
    }
    if let Some(target) = &target {
        args.push(target.clone());
    }
    args.extend(split_launch_args(&project.launch_arguments));

    if !editor
        && project.launch_arguments.trim().is_empty()
        && !project_has_main_scene(&project.path)
    {
        return Err("This project has no main scene to run yet. Open it in the editor and set application/run/main_scene under Project Settings.".into());
    }

    let settings = settings::read_settings(&app);
    let use_console = console.unwrap_or(settings.launch_with_console);
    let exe = Path::new(&version.executable_path);
    if !exe.exists() {
        return Err(format!(
            "Godot {project_version} is unavailable. Reconnect its drive or network share and try again."
        ));
    }

    let mut in_app_console = false;
    let launched = if use_console && settings.builtin_console {
        match crate::console::spawn_in_app_console(&app, exe, &args, &id) {
            Ok(launched) => {
                in_app_console = true;
                launched
            }
            Err(_) => crate::godot_versions::spawn_editor(&app, exe, &args, &project_name, true)?,
        }
    } else {
        crate::godot_versions::spawn_editor(&app, exe, &args, &project_name, use_console)?
    };
    #[cfg(unix)]
    let pid_file = launched.pid_file.clone();
    let kill_tree = launched.kill_tree;

    // Track the process before touching the registry so a failed write can never leave Godot untracked.
    // A second editor on a project that is already tracked joins the running session.
    let mut already_tracked = false;
    if let Some(state) = app.try_state::<ActiveProcesses>() {
        let mut active = state.0.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        let launched_at = active.get(&id).map(|t| t.launched_at).unwrap_or_else(std::time::SystemTime::now);
        already_tracked = active.contains_key(&id);
        active.insert(
            id.clone(),
            TrackedProcess {
                handle: TrackedHandle::Child(launched.child),
                kill_tree,
                pid_revalidated: false,
                launched_at,
            },
        );
    }
    let opened_at = chrono::Utc::now().to_rfc3339();
    if let Err(error) = update_projects(&app, |projects| {
        if let Some(entry) = projects.iter_mut().find(|p| p.id == id) {
            entry.last_opened = Some(opened_at);
            if !(already_tracked && entry.session_started_at_ms.is_some()) {
                entry.session_started_at_ms = Some(epoch_ms() + SESSION_START_DELAY_MS);
            }
        }
    }) {
        eprintln!("Could not record the project launch: {error}");
    }
    crate::time_stats::touch_activity(&app);

    app.host().refresh_menus();

    let _ = app.emit(
        "project:launched",
        serde_json::json!({
            "id": id.clone(),
            "name": project_name,
            "version": project_version,
            "console": in_app_console,
        }),
    );

    let mut reopen_when_closed = false;

    if settings.close_on_project_open {
        #[cfg(target_os = "macos")]
        let keep_alive = true;
        #[cfg(not(target_os = "macos"))]
        // With no tray the window can only come back by itself when Godot closes.
        let keep_alive = settings.minimize_to_tray && (settings.reopen_after_godot_closes || tray_available());

        if keep_alive {
            app.host().hide_main_window();
            reopen_when_closed = settings.reopen_after_godot_closes;
        } else if app.host().main_window_visible().is_some() {
            EXIT_WHEN_EDITORS_CLOSE.store(true, Ordering::SeqCst);
            app.host().hide_main_window();
        } else {
            app.host().exit(0);
        }
    }

    let app_clone = app.clone();
    let watched = id.clone();
    std::thread::spawn(move || {
        #[cfg(unix)]
        if let Some(file) = pid_file {
            adopt_terminal_pid(&app_clone, &watched, &file);
        }

        wait_until_exited(&app_clone, &watched, reopen_when_closed);
    });

    Ok(())
}

/// Whether hiding the main window leaves a tray icon to bring it back. Only Linux can
/// lack one: a desktop without a StatusNotifier host (GNOME without the AppIndicator
/// extension) shows no icon at all. Mirrors `linuxTrayHostRunning` in the app, so when
/// the bus cannot be asked the tray is assumed to be there.
#[cfg(not(target_os = "macos"))]
fn tray_available() -> bool {
    #[cfg(target_os = "linux")]
    {
        for name in ["org.kde.StatusNotifierWatcher", "com.canonical.StatusNotifierWatcher"] {
            let output = std::process::Command::new("gdbus")
                .args([
                    "call",
                    "--session",
                    "--dest",
                    "org.freedesktop.DBus",
                    "--object-path",
                    "/org/freedesktop/DBus",
                    "--method",
                    "org.freedesktop.DBus.NameHasOwner",
                    name,
                ])
                .output();
            match output {
                Ok(out) if out.status.success() => {
                    if String::from_utf8_lossy(&out.stdout).contains("true") {
                        return true;
                    }
                }
                _ => return true,
            }
        }
        false
    }
    #[cfg(not(target_os = "linux"))]
    {
        true
    }
}

#[cfg(unix)]
fn adopt_terminal_pid(app: &AppHandle, id: &str, pid_file: &Path) {
    const ATTEMPTS: u32 = 200;

    for _ in 0..ATTEMPTS {
        if let Some(pid) = crate::terminal::read_pid_file(pid_file) {
            let _ = fs::remove_file(pid_file);

            let replaced = {
                let Some(state) = app.try_state::<ActiveProcesses>() else {
                    return;
                };
                let mut active = state.0.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
                active.get_mut(id).map(|tracked| {
                    std::mem::replace(
                        &mut tracked.handle,
                        TrackedHandle::Pid {
                            pid,
                            project_path: read_projects(app)
                                .into_iter()
                                .find(|project| project.id == id)
                                .map(|project| project.path)
                                .unwrap_or_default(),
                        },
                    )
                })
            };

            if let Some(TrackedHandle::Child(mut launcher)) = replaced {
                let _ = launcher.wait();
            }
            return;
        }
        std::thread::sleep(std::time::Duration::from_millis(50));
    }
}

fn exit_if_hidden_and_idle(app: &AppHandle) {
    if !EXIT_WHEN_EDITORS_CLOSE.load(Ordering::SeqCst) {
        return;
    }
    if app.host().main_window_visible() != Some(false) {
        return;
    }
    let idle = app.try_state::<ActiveProcesses>().is_none_or(|state| {
        state.0.lock().unwrap_or_else(std::sync::PoisonError::into_inner).is_empty()
    });
    if idle {
        app.host().exit(0);
    }
}

/// Another editor still open on the project whose tracked editor just closed, if any.
fn surviving_editor(app: &AppHandle, id: &str) -> Option<(Project, TrackedHandle)> {
    // Project > Reload Current Project starts the new editor as the old one shuts down, so it can
    // appear in the process list a moment after the old process is gone. Give it a couple of seconds.
    const ATTEMPTS: u32 = 5;
    let project = read_projects(app).into_iter().find(|p| p.id == id)?;
    for attempt in 0..ATTEMPTS {
        if attempt > 0 {
            std::thread::sleep(std::time::Duration::from_millis(500));
            crate::time_stats::touch_activity(app);
        }
        let Ok(running) = process::find_running_godot_processes() else {
            return None;
        };
        if let Some(other) = running
            .iter()
            .find(|process| !process.is_export && same_path(&process.project_path, &project.path))
        {
            let handle = TrackedHandle::Pid { pid: other.pid, project_path: project.path.clone() };
            return Some((project, handle));
        }
    }
    None
}

/// Blocks until the tracked editor (and any editor that replaces it) is gone, then settles the
/// session and, when asked, brings the main window back.
fn wait_until_exited(app: &AppHandle, id: &str, reopen_when_closed: bool) {
    const POLL: std::time::Duration = std::time::Duration::from_millis(500);
    loop {
        crate::time_stats::touch_activity(app);
        let Some(state) = app.try_state::<ActiveProcesses>() else {
            return;
        };

        let (liveness, launched_at) = {
            let mut active = state.0.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
            let Some(tracked) = active.get_mut(id) else {
                return;
            };
            (tracked.liveness(), tracked.launched_at)
        };
        // The process-list lookup runs without the lock, so stopping or listing projects is not
        // held up behind a PowerShell call.
        let running = match liveness {
            Liveness::Running => true,
            Liveness::Gone => false,
            Liveness::Revalidate { pid, project_path } => still_listed(pid, &project_path),
        };

        // The same project can be open in more than one editor. The session only ends when the
        // last of them closes, so look for a survivor before settling.
        // Measured before the search so the wait for a successor is not counted as play time.
        let elapsed_at_exit = launched_at.elapsed().ok();
        let survivor = if running { None } else { surviving_editor(app, id) };

        let exited = if running {
            None
        } else {
            let mut active = state.0.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
            match active.get(id) {
                // Removed meanwhile (stopped), or replaced by a newer launch that has its own watcher.
                None => return,
                Some(tracked) if tracked.launched_at != launched_at => return,
                Some(_) if survivor.is_some() => {
                    drop(active);
                    if let Some((project, handle)) = survivor {
                        // Replaces this entry and starts a watcher for the editor still open.
                        retrack_stale_session(app, &project, handle, reopen_when_closed);
                    }
                    return;
                }
                Some(_) => {
                    active.remove(id);
                    Some(elapsed_at_exit)
                }
            }
        };

        if let Some(elapsed) = exited {
            settle_project_session(app, id, elapsed);
            let _ = app.emit("project:exited", serde_json::json!({ "id": id }));
            if reopen_when_closed {
                app.host().show_main_window();
            }
            exit_if_hidden_and_idle(app);
            return;
        }

        std::thread::sleep(POLL);
    }
}

#[cfg(target_os = "windows")]
fn hide_console_window(cmd: &mut std::process::Command) {
    use std::os::windows::process::CommandExt;
    cmd.creation_flags(crate::terminal::CREATE_NO_WINDOW);
}

#[cfg(not(target_os = "windows"))]
fn hide_console_window(_cmd: &mut std::process::Command) {}

fn kill_tracked(tracked: &mut TrackedProcess) -> Result<(), String> {
    match &mut tracked.handle {
        TrackedHandle::Child(child) => {
            if tracked.kill_tree {
                #[cfg(target_os = "windows")]
                {
                    use std::os::windows::process::CommandExt;

                    return std::process::Command::new("taskkill")
                        .args(["/PID", &child.id().to_string(), "/T", "/F"])
                        .creation_flags(crate::terminal::CREATE_NO_WINDOW)
                        .status()
                        .map_err(|e| format!("Failed to kill process: {e}"))
                        .and_then(|status| match status.code() {
                            // 128 means the process was already gone, which is what was asked for.
                            Some(0) | Some(128) => Ok(()),
                            _ => Err(format!("Failed to kill process: taskkill exited with {status}")),
                        });
                }
            }

            child
                .kill()
                .map_err(|e| format!("Failed to kill process: {e}"))?;
            child.wait().ok();
            Ok(())
        }
        TrackedHandle::Pid { pid, project_path } => {
            let processes = process::find_running_godot_processes()
                .map_err(|error| format!("Could not verify Godot process identity: {error}"))?;
            if !processes.iter().any(|running| {
                !running.is_export
                    && running.pid == *pid
                    && same_path(&running.project_path, project_path)
            }) {
                return Err(
                    "Refusing to terminate a PID whose Godot identity no longer matches".into(),
                );
            }
            process::terminate_process(*pid)
        }
    }
}

pub async fn list_running_projects(app: AppHandle) -> Vec<RunningProjectInfo> {
    tokio::task::spawn_blocking(move || list_running_projects_blocking(app))
        .await
        .unwrap_or_default()
}

fn list_running_projects_blocking(app: AppHandle) -> Vec<RunningProjectInfo> {
    settle_stale_sessions(&app);
    let entries: Vec<(String, std::time::SystemTime)> = {
        let Some(state) = app.try_state::<ActiveProcesses>() else {
            return vec![];
        };
        let active = state.0.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        active
            .iter()
            .map(|(id, p)| (id.clone(), p.launched_at))
            .collect()
    };
    if entries.is_empty() {
        return vec![];
    }
    let projects = read_projects(&app);
    entries
        .into_iter()
        .filter_map(|(id, launched_at)| {
            let project = projects.iter().find(|p| p.id == id)?;
            let launched_at_ms = launched_at
                .duration_since(std::time::UNIX_EPOCH)
                .map(|d| d.as_millis() as u64)
                .unwrap_or(0);
            Some(RunningProjectInfo {
                console: crate::console::has_console_log(&app, &id),
                id,
                name: project.name.clone(),
                version: project.godot_version.clone(),
                launched_at_ms,
            })
        })
        .collect()
}

pub async fn stop_project(app: AppHandle, id: String) -> Result<(), String> {
    tokio::task::spawn_blocking(move || stop_project_blocking(app, id))
        .await
        .map_err(|e| e.to_string())?
}

fn stop_project_blocking(app: AppHandle, id: String) -> Result<(), String> {
    let state = app
        .try_state::<ActiveProcesses>()
        .ok_or("No running process found for this project")?;

    let mut tracked = {
        let mut active = state.0.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        active
            .remove(&id)
            .ok_or("No running process found for this project")?
    };

    let elapsed = tracked.launched_at.elapsed().ok();
    if let Err(error) = kill_tracked(&mut tracked) {
        // The editor is still running: keep tracking it unless a newer launch already took the slot.
        state
            .0
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .entry(id.clone())
            .or_insert(tracked);
        return Err(error);
    }
    settle_project_session(&app, &id, elapsed);
    let _ = app.emit("project:exited", serde_json::json!({ "id": id }));
    Ok(())
}

#[cfg(all(unix, not(target_os = "macos")))]
fn spawn_detached_checked(bin: &str, args: &[std::ffi::OsString]) -> Result<(), String> {
    let mut cmd = std::process::Command::new(bin);
    crate::terminal::sanitize_child_env(&mut cmd);
    cmd.args(args);
    let mut child = cmd.spawn().map_err(|e| format!("{bin}: {e}"))?;

    let deadline = std::time::Instant::now() + std::time::Duration::from_millis(1500);
    loop {
        match child.try_wait() {
            Ok(Some(status)) if status.success() => return Ok(()),
            Ok(Some(_)) => return Err(format!("{bin} exited with an error")),
            Ok(None) if std::time::Instant::now() >= deadline => return Ok(()),
            Ok(None) => std::thread::sleep(std::time::Duration::from_millis(50)),
            Err(e) => return Err(format!("{bin}: {e}")),
        }
    }
}

#[cfg(all(unix, not(target_os = "macos")))]
fn open_folder_linux(path: &str, dir: &Path) -> Result<(), String> {
    let dir_arg = dir.as_os_str().to_os_string();
    let path_arg = std::ffi::OsString::from(path);

    let mut last_err = String::from("no file manager could open the folder");

    for (bin, args) in [("xdg-open", vec![dir_arg.clone()])] {
        match spawn_detached_checked(bin, &args) {
            Ok(()) => return Ok(()),
            Err(e) => last_err = e,
        }
    }

    let file_managers: [(&str, Vec<std::ffi::OsString>); 12] = [
        (
            "gio",
            vec![std::ffi::OsString::from("open"), path_arg.clone()],
        ),
        ("nautilus", vec![path_arg.clone()]),
        ("org.gnome.Nautilus", vec![path_arg.clone()]),
        ("dolphin", vec![path_arg.clone()]),
        ("thunar", vec![path_arg.clone()]),
        ("pcmanfm", vec![path_arg.clone()]),
        ("pcmanfm-qt", vec![path_arg.clone()]),
        ("nemo", vec![path_arg.clone()]),
        ("caja", vec![path_arg.clone()]),
        ("konqueror", vec![path_arg.clone()]),
        (
            "exo-open",
            vec![
                std::ffi::OsString::from("--launch"),
                std::ffi::OsString::from("FileManager"),
                path_arg.clone(),
            ],
        ),
        ("gnome-open", vec![path_arg.clone()]),
    ];
    for (bin, args) in file_managers {
        match spawn_detached_checked(bin, &args) {
            Ok(()) => return Ok(()),
            Err(e) => last_err = e,
        }
    }

    Err(format!(
        "{last_err}.\n\nNo file manager was found. Install one (e.g. `sudo pacman -S nautilus` \
         on Arch) or register your default folder handler:\n  xdg-mime default <file-manager>.desktop \
         inode/directory"
    ))
}

pub async fn open_project_folder(path: String) -> Result<(), String> {
    tokio::task::spawn_blocking(move || open_project_folder_blocking(path))
        .await
        .map_err(|e| e.to_string())?
}

pub(crate) fn open_project_folder_blocking(path: String) -> Result<(), String> {
    let path = native_path(&path);
    let dir = PathBuf::from(&path);
    if !dir.exists() {
        return Err("This folder no longer exists".into());
    }

    #[cfg(target_os = "windows")]
    let result = std::process::Command::new("explorer").arg(&dir).spawn();

    #[cfg(target_os = "macos")]
    let result = std::process::Command::new("open").arg(&dir).spawn();

    #[cfg(all(unix, not(target_os = "macos")))]
    return open_folder_linux(&path, &dir);

    #[cfg(any(target_os = "windows", target_os = "macos"))]
    result.map(|_| ()).map_err(|e| e.to_string())
}

pub fn open_in_editor(app: AppHandle, path: String) -> Result<(), String> {
    let dir = PathBuf::from(&path);
    if !dir.exists() {
        return Err("This folder no longer exists".into());
    }

    let settings = settings::read_settings(&app);
    if let Some(editor_path) = &settings.external_editor_path {
        if !editor_path.trim().is_empty() {
            let mut cmd = std::process::Command::new(editor_path.trim());
            crate::terminal::sanitize_child_env(&mut cmd);
            // A .cmd/.bat wrapper (code.cmd) runs through cmd.exe, which would flash a console.
            // Other editors are left alone: one may be a terminal editor that needs its window.
            let lower = editor_path.trim().to_lowercase();
            if lower.ends_with(".cmd") || lower.ends_with(".bat") {
                hide_console_window(&mut cmd);
            }
            let result = cmd.arg(&dir).spawn();
            if result.is_ok() {
                return Ok(());
            }
        }
    }

    for editor in &["code", "rider", "idea", "code-insiders", "codium", "zed"] {
        let mut cmd = std::process::Command::new(editor);
        crate::terminal::sanitize_child_env(&mut cmd);
        hide_console_window(&mut cmd);
        if cmd.arg(&dir).spawn().is_ok() {
            return Ok(());
        }
    }

    #[cfg(target_os = "windows")]
    {
        let username = std::env::var("USERNAME").unwrap_or_else(|_| "default".into());
        let common_paths = [
            format!("C:\\Users\\{username}\\AppData\\Local\\Programs\\Microsoft VS Code\\Code.exe"),
            "C:\\Program Files\\Microsoft VS Code\\Code.exe".into(),
            "C:\\Program Files (x86)\\Microsoft VS Code\\Code.exe".into(),
        ];
        for exe_path in &common_paths {
            let p = std::path::Path::new(exe_path);
            if p.exists() && std::process::Command::new(p).arg(&dir).spawn().is_ok() {
                return Ok(());
            }
        }
    }

    Err("No supported IDE found. Install VS Code, Rider, or configure your editor path in Settings.".into())
}

pub async fn read_image_file(path: String) -> Option<String> {
    tokio::task::spawn_blocking(move || {
        let bytes = std::fs::read(&path).ok()?;
        let lower = path.to_lowercase();
        let mime = if lower.ends_with(".png") {
            "image/png"
        } else if lower.ends_with(".jpg") || lower.ends_with(".jpeg") {
            "image/jpeg"
        } else if lower.ends_with(".webp") {
            "image/webp"
        } else {
            "image/svg+xml"
        };
        use base64::{engine::general_purpose, Engine as _};
        Some(format!(
            "data:{};base64,{}",
            mime,
            general_purpose::STANDARD.encode(bytes)
        ))
    })
    .await
    .ok()
    .flatten()
}

fn find_resource_by_uid(
    dir: &Path,
    target_uid: &str,
    depth: usize,
    max_depth: usize,
    budget: &mut usize,
) -> Option<PathBuf> {
    if depth > max_depth || *budget == 0 {
        return None;
    }
    let entries = match fs::read_dir(dir) {
        Ok(e) => e,
        Err(_) => return None,
    };

    let mut subdirs: Vec<PathBuf> = Vec::new();
    for entry in entries.flatten() {
        if *budget == 0 {
            break;
        }
        *budget -= 1;
        let path = entry.path();
        if path.is_dir() {
            let name = path.file_name().and_then(|n| n.to_str()).unwrap_or("");
            if name == ".git" || name == ".godot" || name == "node_modules" {
                continue;
            }
            subdirs.push(path);
        } else if path.extension().and_then(|e| e.to_str()) == Some("import") {
            if let Ok(content) = fs::read_to_string(&path) {
                let target_line = format!("uid=\"{}\"", target_uid);
                if content.lines().any(|l| l.trim() == target_line) {
                    let mut src = path.clone();
                    src.set_extension("");
                    return Some(src);
                }
            }
        }
    }

    for sub in subdirs {
        if let Some(found) = find_resource_by_uid(&sub, target_uid, depth + 1, max_depth, budget) {
            return Some(found);
        }
    }
    None
}

fn resolve_project_icon(
    project_path: &str,
    icon_scan_depth: u32,
) -> Option<(Vec<u8>, &'static str, PathBuf)> {
    let dir = PathBuf::from(project_path);
    let godot_file = dir.join("project.godot");
    let mut icon_rel: Option<String> = None;
    let mut icon_uid: Option<String> = None;

    if let Ok(content) = fs::read_to_string(&godot_file) {
        for line in content.lines() {
            let line = line.trim();
            if let Some(rest) = line.strip_prefix("config/icon=") {
                let cleaned = rest.trim().trim_matches('"');
                if let Some(uid) = cleaned.strip_prefix("uid://") {
                    icon_uid = Some(format!("uid://{uid}"));
                } else {
                    icon_rel = Some(cleaned.trim_start_matches("res://").to_string());
                }
                break;
            }
        }
    }

    let mut candidates: Vec<String> = Vec::new();
    if let Some(p) = icon_rel {
        candidates.push(p);
    }
    if let Some(uid) = icon_uid {
        let mut budget = 8000usize;
        if let Some(found) =
            find_resource_by_uid(&dir, &uid, 0, icon_scan_depth.max(1) as usize, &mut budget)
        {
            if let Ok(rel) = found.strip_prefix(&dir) {
                if let Some(rel_str) = rel.to_str() {
                    candidates.push(rel_str.to_string());
                }
            }
        }
    }

    for fallback in ["icon.svg", "icon.png"] {
        if !candidates.iter().any(|c| c == fallback) {
            candidates.push(fallback.to_string());
        }
    }

    for rel in candidates {
        let full = dir.join(&rel);
        if full.is_file() {
            if let Ok(bytes) = fs::read(&full) {
                let lower = rel.to_lowercase();
                let mime = if lower.ends_with(".svg") {
                    "image/svg+xml"
                } else if lower.ends_with(".png") {
                    "image/png"
                } else if lower.ends_with(".jpg") || lower.ends_with(".jpeg") {
                    "image/jpeg"
                } else {
                    continue;
                };
                return Some((bytes, mime, full));
            }
        }
    }
    None
}

pub fn write_project_tags(
    app: AppHandle,
    id: String,
    path: String,
    tags: Vec<String>,
) -> Result<Project, String> {
    let godot_file = PathBuf::from(&path).join("project.godot");
    let content = fs::read_to_string(&godot_file).map_err(|e| e.to_string())?;
    let quoted: Vec<String> = tags.iter().map(|t| godot_quote(t)).collect::<Result<_, _>>()?;

    let updated = edit_godot_lines(&content, |lines| {
        if tags.is_empty() {
            lines.retain(|l| !l.trim().starts_with("config/tags="));
        } else {
            let tag_line = format!("config/tags=PackedStringArray({})", quoted.join(", "));
            set_application_key(lines, "config/tags", tag_line, false);
        }
    });
    write_godot_file(&godot_file, &updated)?;

    let mut outcome: Option<Project> = None;
    update_projects(&app, |projects| {
        if let Some(project) = projects.iter_mut().find(|p| p.id == id) {
            project.tags = tags.clone();
            outcome = Some(project.clone());
        }
    })?;
    outcome.ok_or_else(|| "Project not found".to_string())
}

pub(crate) fn resolve_project_tags(project_path: &str) -> Vec<String> {
    let godot_file = PathBuf::from(project_path).join("project.godot");
    let content = match fs::read_to_string(&godot_file) {
        Ok(c) => c,
        Err(_) => return vec![],
    };
    for line in content.lines() {
        let line = line.trim();
        if let Some(rest) = line.strip_prefix("config/tags=") {
            if let Some(inner) = rest
                .strip_prefix("PackedStringArray(")
                .and_then(|s| s.strip_suffix(')'))
            {
                return parse_quoted_list(inner).into_iter().filter(|t| !t.is_empty()).collect();
            }
        }
    }
    vec![]
}

#[derive(Serialize, Deserialize)]
struct ProjectTimeStats {
    id: String,
    path: String,
    total_time_seconds: u64,
    #[serde(default)]
    sessions: Vec<crate::time_stats::SessionRecord>,
    #[serde(default)]
    daily: std::collections::BTreeMap<String, u64>,
}

#[derive(Serialize, Deserialize)]
struct TimeStatsExport {
    exported_at: String,
    projects: Vec<ProjectTimeStats>,
}

pub async fn export_project_stats(app: AppHandle, path: String) -> Result<(), String> {
    let projects = read_projects(&app);
    let store = crate::time_stats::read_stats(&app);
    let stats = TimeStatsExport {
        exported_at: chrono::Utc::now().to_rfc3339(),
        projects: projects
            .iter()
            .map(|p| ProjectTimeStats {
                id: p.id.clone(),
                path: p.path.clone(),
                total_time_seconds: p.total_time_seconds,
                sessions: store.projects.get(&p.id).cloned().unwrap_or_default(),
                daily: store.daily.get(&p.id).cloned().unwrap_or_default(),
            })
            .collect(),
    };
    persist::write_json(Path::new(&path), &stats).map_err(|e| e.to_string())
}

pub async fn import_project_stats(app: AppHandle, path: String) -> Result<usize, String> {
    let stats: Option<TimeStatsExport> = persist::read_json_opt(Path::new(&path));
    let Some(stats) = stats else {
        return Err("Couldn't read the stats backup file".into());
    };
    let mut imported = 0usize;
    let mut restored: Vec<(
        String,
        Vec<crate::time_stats::SessionRecord>,
        std::collections::BTreeMap<String, u64>,
    )> = Vec::new();
    update_projects(&app, |projects| {
        for s in &stats.projects {
            let idx = projects
                .iter()
                .position(|p| p.id == s.id)
                .or_else(|| projects.iter().position(|p| same_path(&p.path, &s.path)));
            if let Some(idx) = idx {
                projects[idx].total_time_seconds = s.total_time_seconds;
                restored.push((
                    projects[idx].id.clone(),
                    s.sessions.clone(),
                    s.daily.clone(),
                ));
                imported += 1;
            }
        }
    })?;
    if imported > 0 {
        crate::time_stats::replace_project_stats(&app, restored);
    }
    Ok(imported)
}

pub(crate) fn resolve_project_name(project_path: &str) -> Option<String> {
    let godot_file = PathBuf::from(project_path).join("project.godot");
    let content = fs::read_to_string(&godot_file).ok()?;
    for line in content.lines() {
        let line = line.trim();
        if let Some(rest) = line.strip_prefix("config/name=") {
            let rest = rest.trim();
            let cleaned = parse_quoted_list(rest).into_iter().next().unwrap_or_else(|| rest.trim_matches('"').to_string());
            if !cleaned.is_empty() {
                return Some(cleaned);
            }
            break;
        }
    }
    None
}

pub async fn get_project_name(path: String) -> Option<String> {
    tokio::task::spawn_blocking(move || cached_project_file_info(&path).and_then(|info| info.name))
        .await
        .ok()
        .flatten()
}

pub async fn get_project_icon(path: String, app: AppHandle) -> Option<String> {
    let icon_scan_depth = crate::settings::read_settings(&app).icon_scan_depth;
    tokio::task::spawn_blocking(move || {
        let mtime = fs::metadata(PathBuf::from(&path).join("project.godot"))
            .and_then(|m| m.modified())
            .ok();

        if let Some(cached) = icon_cache().lock().unwrap_or_else(std::sync::PoisonError::into_inner).get(&path) {
            let icon_unchanged = cached
                .icon_file
                .as_ref()
                .is_none_or(|(file, file_mtime_then)| file_mtime(file) == *file_mtime_then);
            if cached.project_godot_mtime == mtime
                && cached.icon_scan_depth == icon_scan_depth
                && icon_unchanged
            {
                return cached.data.clone();
            }
        }

        let (bytes, mime, icon_path) = match resolve_project_icon(&path, icon_scan_depth) {
            Some(v) => v,
            None => {
                icon_cache().lock().unwrap_or_else(std::sync::PoisonError::into_inner).insert(
                    path.clone(),
                    CachedIcon {
                        project_godot_mtime: mtime,
                        icon_scan_depth,
                        icon_file: None,
                        data: None,
                    },
                );
                return None;
            }
        };
        let icon_file = Some((icon_path.clone(), file_mtime(&icon_path)));
        use base64::{engine::general_purpose, Engine as _};
        let encoded = general_purpose::STANDARD.encode(bytes);
        let data_url = format!("data:{};base64,{}", mime, encoded);

        icon_cache().lock().unwrap_or_else(std::sync::PoisonError::into_inner).insert(
            path.clone(),
            CachedIcon {
                project_godot_mtime: mtime,
                icon_scan_depth,
                icon_file,
                data: Some(data_url.clone()),
            },
        );
        Some(data_url)
    })
    .await
    .ok()
    .flatten()
}

#[derive(Clone, Serialize)]
pub struct FileSizeCategory {
    pub label: String,
    pub size: u64,
    pub count: usize,
}

#[derive(Clone, Serialize)]
pub struct ProjectSizeInfo {
    pub total_size: u64,
    pub categories: Vec<FileSizeCategory>,
    pub file_count: usize,
}

struct CachedSize {
    dir_mtime: Option<SystemTime>,
    computed_at: Instant,
    data: Result<ProjectSizeInfo, String>,
}

const SIZE_CACHE_TTL: Duration = Duration::from_secs(300);

fn size_cache() -> &'static Mutex<HashMap<String, CachedSize>> {
    static CACHE: OnceLock<Mutex<HashMap<String, CachedSize>>> = OnceLock::new();
    CACHE.get_or_init(|| Mutex::new(HashMap::new()))
}

fn classify_extension(ext: &str) -> Option<&'static str> {
    match ext.to_lowercase().as_str() {
        "gd" => Some("Scripts"),
        "cs" => Some("C# Scripts"),
        "tscn" => Some("Scenes"),
        "scn" => Some("Scenes"),
        "escn" => Some("Scenes"),
        "tres" => Some("Resources"),
        "res" => Some("Resources"),
        "theme" => Some("Themes"),
        "png" => Some("Images"),
        "svg" => Some("Images"),
        "jpg" | "jpeg" => Some("Images"),
        "webp" => Some("Images"),
        "bmp" => Some("Images"),
        "tga" => Some("Images"),
        "ktx" => Some("Images"),
        "ogg" | "oga" => Some("Audio"),
        "wav" => Some("Audio"),
        "mp3" => Some("Audio"),
        "flac" => Some("Audio"),
        "glb" | "gltf" => Some("3D Models"),
        "obj" => Some("3D Models"),
        "fbx" => Some("3D Models"),
        "dae" => Some("3D Models"),
        "gdshader" | "gdshaderinc" => Some("Shaders"),
        "godot" => Some("Engine Files"),
        "import" => Some("Imports"),
        _ => None,
    }
}

/// At most this many folder-size walks run at once: every visible project card asks for its
/// size, and an unbounded burst of recursive walks saturates the disk and the blocking pool.
const SIZE_WALK_LIMIT: usize = 3;

/// A fresh cached size, if there is one; checked before queueing for a walk so a cache hit never
/// waits behind other projects' full walks.
fn fresh_cached_size(path: &str) -> Option<Result<ProjectSizeInfo, String>> {
    let dir_mtime = fs::metadata(path).and_then(|m| m.modified()).ok();
    let cache = size_cache().lock().unwrap_or_else(std::sync::PoisonError::into_inner);
    let cached = cache.get(path)?;
    (cached.dir_mtime == dir_mtime && cached.computed_at.elapsed() < SIZE_CACHE_TTL).then(|| cached.data.clone())
}

pub async fn get_project_size(path: String) -> Result<ProjectSizeInfo, String> {
    // Stats run on the blocking pool and before queueing: a project on a sleeping NAS or an unplugged
    // drive can stall a stat for the network timeout, and must neither block an async worker nor hold
    // one of the few walk permits other projects are waiting for.
    let precheck = {
        let path = path.clone();
        tokio::task::spawn_blocking(move || {
            if let Some(hit) = fresh_cached_size(&path) {
                return Some(hit);
            }
            (!Path::new(&path).exists()).then(|| Err("Project folder does not exist".to_string()))
        })
        .await
        .map_err(|e| e.to_string())?
    };
    if let Some(done) = precheck {
        return done;
    }
    static LIMIT: tokio::sync::Semaphore = tokio::sync::Semaphore::const_new(SIZE_WALK_LIMIT);
    let _permit = LIMIT.acquire().await.map_err(|e| e.to_string())?;
    tokio::task::spawn_blocking(move || -> Result<ProjectSizeInfo, String> {
        let dir = PathBuf::from(&path);
        if !dir.exists() {
            return Err("Project folder does not exist".into());
        }

        let dir_mtime = fs::metadata(&dir).and_then(|m| m.modified()).ok();

        if let Some(cached) = size_cache().lock().unwrap_or_else(std::sync::PoisonError::into_inner).get(&path) {
            if cached.dir_mtime == dir_mtime && cached.computed_at.elapsed() < SIZE_CACHE_TTL {
                return match &cached.data {
                    Ok(data) => Ok(data.clone()),
                    Err(e) => Err(e.clone()),
                };
            }
        }

        let mut total_size: u64 = 0;
        let mut total_count: usize = 0;
        let mut categories: BTreeMap<&'static str, (u64, usize)> = BTreeMap::new();
        let mut other_size: u64 = 0;
        let mut other_count: usize = 0;

        fn walk(
            dir: &Path,
            total_size: &mut u64,
            total_count: &mut usize,
            categories: &mut BTreeMap<&'static str, (u64, usize)>,
            other_size: &mut u64,
            other_count: &mut usize,
        ) {
            let entries = match fs::read_dir(dir) {
                Ok(e) => e,
                Err(_) => return,
            };

            for entry in entries.flatten() {
                // The type comes with the directory listing, so no extra stat per entry. A symlink
                // or junction is neither a dir nor a file here, which also stops a link loop (or a
                // link out of the project) from being walked and counted.
                let Ok(kind) = entry.file_type() else { continue };
                let path = entry.path();
                if kind.is_dir() {
                    let name = entry.file_name();
                    let name = name.to_str().unwrap_or("");
                    if name == ".git" || name == "node_modules" || name == ".import" {
                        continue;
                    }
                    walk(
                        &path,
                        total_size,
                        total_count,
                        categories,
                        other_size,
                        other_count,
                    );
                } else if kind.is_file() {
                    if let Ok(meta) = entry.metadata() {
                        let size = meta.len();
                        *total_size += size;
                        *total_count += 1;

                        let ext = path.extension().and_then(|e| e.to_str()).unwrap_or("");

                        if let Some(cat) = classify_extension(ext) {
                            let entry = categories.entry(cat).or_insert((0, 0));
                            entry.0 += size;
                            entry.1 += 1;
                        } else {
                            *other_size += size;
                            *other_count += 1;
                        }
                    }
                }
            }
        }

        walk(
            &dir,
            &mut total_size,
            &mut total_count,
            &mut categories,
            &mut other_size,
            &mut other_count,
        );

        let mut cat_vec: Vec<FileSizeCategory> = categories
            .into_iter()
            .map(|(label, (size, count))| FileSizeCategory {
                label: label.to_string(),
                size,
                count,
            })
            .collect();

        if other_count > 0 || other_size > 0 {
            cat_vec.push(FileSizeCategory {
                label: "Other".to_string(),
                size: other_size,
                count: other_count,
            });
        }

        cat_vec.sort_by_key(|a| std::cmp::Reverse(a.size));

        let result = Ok(ProjectSizeInfo {
            total_size,
            file_count: total_count,
            categories: cat_vec,
        });

        size_cache().lock().unwrap_or_else(std::sync::PoisonError::into_inner).insert(
            path.clone(),
            CachedSize {
                dir_mtime,
                computed_at: Instant::now(),
                data: result.clone(),
            },
        );

        result
    })
    .await
    .map_err(|e| e.to_string())?
}

#[derive(Clone, Serialize)]
pub struct ProjectFileEntry {
    pub path: String,
    pub is_dir: bool,
    pub size: u64,
}

pub async fn get_project_file_tree(path: String) -> Result<Vec<ProjectFileEntry>, String> {
    tokio::task::spawn_blocking(move || -> Result<Vec<ProjectFileEntry>, String> {
        let dir = PathBuf::from(&path);
        if !dir.exists() {
            return Err("Project folder does not exist".into());
        }

        let mut entries = Vec::new();
        let skip = [".git", "node_modules", ".import", ".godot"];

        const MAX_DEPTH: usize = 40;

        fn walk(dir: &Path, base: &Path, entries: &mut Vec<ProjectFileEntry>, skip: &[&str], depth: usize) {
            if depth > MAX_DEPTH {
                return;
            }
            let read = match fs::read_dir(dir) {
                Ok(r) => r,
                Err(_) => return,
            };

            for entry in read.flatten() {
                // Links and junctions can loop back to an ancestor, so they are not followed.
                let Ok(file_type) = entry.file_type() else { continue };
                if file_type.is_symlink() {
                    continue;
                }
                let path = entry.path();
                let name = path.file_name().and_then(|n| n.to_str()).unwrap_or("");

                if skip.contains(&name) {
                    continue;
                }

                let rel = path.strip_prefix(base).unwrap_or(&path);
                let rel_str = rel.to_string_lossy().replace('\\', "/");

                if file_type.is_dir() {
                    entries.push(ProjectFileEntry {
                        path: format!("{}/", rel_str),
                        is_dir: true,
                        size: 0,
                    });
                    walk(&path, base, entries, skip, depth + 1);
                } else if file_type.is_file() {
                    let size = fs::metadata(&path).map(|m| m.len()).unwrap_or(0);
                    entries.push(ProjectFileEntry {
                        path: rel_str,
                        is_dir: false,
                        size,
                    });
                }
            }
        }

        walk(&dir, &dir, &mut entries, &skip, 0);
        Ok(entries)
    })
    .await
    .map_err(|e| e.to_string())?
}

#[cfg(test)]
mod launch_arg_tests {
    use super::split_launch_args;

    #[test]
    fn keeps_quoted_path_as_one_argument() {
        assert_eq!(
            split_launch_args(r#"--write-movie "my clip.avi""#),
            vec!["--write-movie".to_string(), "my clip.avi".to_string()]
        );
    }

    #[test]
    fn splits_plain_arguments_on_whitespace() {
        assert_eq!(
            split_launch_args("--headless --quit"),
            vec!["--headless".to_string(), "--quit".to_string()]
        );
    }

    #[test]
    fn empty_input_yields_no_arguments() {
        assert!(split_launch_args("   ").is_empty());
        assert!(split_launch_args("").is_empty());
    }

    #[test]
    fn single_quotes_group_too() {
        assert_eq!(
            split_launch_args("--path '/tmp/My Game'"),
            vec!["--path".to_string(), "/tmp/My Game".to_string()]
        );
    }

    #[test]
    fn windows_style_splitter_keeps_backslashes() {
        assert_eq!(
            super::split_args_literal_backslash(r#"--write-movie C:\out\x.avi --path "D:\My Game\p""#),
            vec![
                "--write-movie".to_string(),
                r"C:\out\x.avi".to_string(),
                "--path".to_string(),
                r"D:\My Game\p".to_string()
            ]
        );
    }

    #[test]
    fn godot_quote_escapes_and_rejects_control_chars() {
        assert_eq!(super::godot_quote(r#"a"b\c"#).unwrap(), r#""a\"b\\c""#);
        assert!(super::godot_quote("a\nb").is_err());
        assert_eq!(super::parse_quoted_list(r#""a\"b\\c", "d""#), vec![r#"a"b\c"#.to_string(), "d".to_string()]);
    }

    #[test]
    fn godot_edit_keeps_crlf_and_trailing_newline() {
        let text = "[application]\r\nconfig/name=\"x\"\r\n";
        let out = super::edit_godot_lines(text, |lines| {
            super::set_application_key(lines, "config/name", "config/name=\"y\"".into(), true)
        });
        assert_eq!(out, "[application]\r\nconfig/name=\"y\"\r\n");
    }

    #[test]
    fn folder_names_cannot_escape() {
        assert_eq!(super::apply_naming_convention("..\\x", "none"), ".._x");
        assert_eq!(super::apply_naming_convention("a/b", "none"), "a_b");
        assert_eq!(super::apply_naming_convention("..", "none"), "");
    }

    #[test]
    fn root_contains_everything() {
        assert!(super::path_is_within("/a/b", "/"));
        assert!(!super::path_is_within("/ab", "/a"));
    }

    #[test]
    fn unbalanced_quotes_fall_back_to_whitespace() {
        // shlex returns None on an unterminated quote; we must not drop the args.
        assert_eq!(
            split_launch_args(r#"--write-movie "oops"#),
            vec!["--write-movie".to_string(), "\"oops".to_string()]
        );
    }
}

#[cfg(test)]
mod path_environment_tests {
    use super::*;

    #[test]
    fn naming_conventions_keep_non_ascii_letters() {
        assert_eq!(apply_naming_convention("Café Run", "kebab-case"), "café-run");
        assert_eq!(apply_naming_convention("Café Run", "snake_case"), "café_run");
        assert_eq!(apply_naming_convention("Café Run", "PascalCase"), "CaféRun");
        assert_eq!(apply_naming_convention("日本 Game", "kebab-case"), "日本-game");
    }


    #[test]
    fn projects_in_long_non_ascii_paths_with_spaces_work() {
        let root = std::env::temp_dir().join(format!("godothub-paths-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&root);
        let mut dir = root.join("Ünïcödé Üser 名前 Ряко");
        while dir.as_os_str().len() < 300 {
            dir = dir.join("a folder with spaces ñ");
        }
        let project = dir.join("My Gämé 🎮");
        std::fs::create_dir_all(project.join("scenes")).unwrap();
        std::fs::write(project.join("project.godot"), "[application]\nconfig/name=\"Gämé 名前\"\n").unwrap();
        std::fs::write(project.join("scenes").join("main.tscn"), "[gd_scene format=3]\n").unwrap();
        assert!(project.as_os_str().len() > 260);
        let path = project.to_string_lossy().to_string();
        let runtime = tokio::runtime::Runtime::new().unwrap();
        assert_eq!(runtime.block_on(get_project_name(path.clone())).as_deref(), Some("Gämé 名前"));
        let size = runtime.block_on(get_project_size(path.clone())).unwrap();
        assert_eq!(size.file_count, 2);
        let tree = runtime.block_on(get_project_file_tree(path.clone())).unwrap();
        assert!(tree.iter().any(|e| e.path.ends_with("main.tscn")));
        assert!(path_is_within(&project.join("scenes").to_string_lossy(), &path));
        std::fs::remove_dir_all(&root).unwrap();
    }
}

#[cfg(test)]
mod missing_project_tests {
    use super::*;
    use crate::Paths;
    use std::sync::Arc;

    struct NoEvents;
    impl crate::EventSink for NoEvents {
        fn emit(&self, _event: &str, _payload: &serde_json::value::RawValue) {}
    }
    struct NoHost;
    impl crate::Host for NoHost {
        fn show_main_window(&self) {}
        fn hide_main_window(&self) {}
        fn exit(&self, _code: i32) {}
        fn refresh_menus(&self) {}
    }

    struct Sandbox {
        root: PathBuf,
        app: AppHandle,
    }
    impl Drop for Sandbox {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.root);
        }
    }

    fn sandbox(name: &str) -> Sandbox {
        let root = std::env::temp_dir().join(format!("godothub-missing-{name}-{}", Uuid::new_v4()));
        let data = root.join("data");
        fs::create_dir_all(&data).unwrap();
        let app = AppHandle::new(
            Paths::at(data.clone(), data, root.join("cache")),
            Arc::new(NoEvents),
            Arc::new(NoHost),
        );
        Sandbox { root, app }
    }

    fn project(id: &str, path: &Path) -> Project {
        Project {
            id: id.into(),
            name: id.into(),
            path: native_path(&path.to_string_lossy()),
            godot_version: String::new(),
            created_at: String::new(),
            last_opened: None,
            category: None,
            pinned: false,
            sort_order: 0,
            launch_arguments: String::new(),
            tags: vec![],
            total_time_seconds: 42,
            session_started_at_ms: None,
            time_today_seconds: 0,
            time_week_seconds: 0,
            missing: false,
        }
    }

    fn make_project_dir(dir: &Path) {
        fs::create_dir_all(dir).unwrap();
        fs::write(dir.join("project.godot"), "[application]\nconfig/name=\"Game\"\n").unwrap();
    }

    fn persisted_ids(app: &AppHandle) -> Vec<String> {
        read_projects(app).into_iter().map(|p| p.id).collect()
    }

    #[test]
    fn category_saved_in_the_project_folder_is_recreated_after_a_data_wipe() {
        let sb = sandbox("category-restore");
        let dir = sb.root.join("games").join("platformer");
        make_project_dir(&dir);
        let path = native_path(&dir.to_string_lossy());
        assert!(crate::project_identity::write_project_identity(&path, "pid-1", Some("Jams")));

        assert!(crate::categories::list_categories(sb.app.clone()).is_empty());
        let registered = register_project(sb.app.clone(), path.clone(), String::new(), None).unwrap();
        assert_eq!(registered.id, "pid-1");
        assert_eq!(registered.category.as_deref(), Some("Jams"));
        let categories = crate::categories::list_categories(sb.app.clone());
        assert_eq!(categories.iter().map(|c| c.name.as_str()).collect::<Vec<_>>(), ["Jams"]);

        fs::remove_dir_all(sb.root.join("data")).unwrap();
        fs::create_dir_all(sb.root.join("data")).unwrap();
        let again = register_project(sb.app.clone(), path, String::new(), None).unwrap();
        assert_eq!(again.category.as_deref(), Some("Jams"));
        assert_eq!(crate::categories::list_categories(sb.app.clone()).len(), 1);
    }

    #[test]
    fn unplugged_drive_keeps_project_and_reconnecting_restores_it() {
        let sb = sandbox("unplug");
        let drive = sb.root.join("external-drive");
        let present = sb.root.join("local").join("present");
        let on_drive = drive.join("games").join("on_drive");
        make_project_dir(&present);
        make_project_dir(&on_drive);
        write_projects(&sb.app, &vec![project("present", &present), project("on_drive", &on_drive)]).unwrap();

        let listed = list_projects_blocking(&sb.app);
        assert!(listed.iter().all(|p| !p.missing));

        let unplugged = sb.root.join("drive-unplugged");
        fs::rename(&drive, &unplugged).unwrap();
        let listed = list_projects_blocking(&sb.app);
        let gone = listed.iter().find(|p| p.id == "on_drive").expect("project must stay listed");
        assert!(gone.missing);
        assert_eq!(gone.total_time_seconds, 42);
        assert!(!listed.iter().find(|p| p.id == "present").unwrap().missing);
        assert_eq!(persisted_ids(&sb.app), vec!["present", "on_drive"]);

        list_projects_blocking(&sb.app);
        assert_eq!(persisted_ids(&sb.app), vec!["present", "on_drive"]);

        fs::rename(&unplugged, &drive).unwrap();
        let listed = list_projects_blocking(&sb.app);
        assert!(listed.iter().all(|p| !p.missing));
    }

    #[test]
    fn unreadable_project_file_is_flagged_not_removed() {
        let sb = sandbox("unreadable");
        let dir = sb.root.join("broken");
        fs::create_dir_all(dir.join("project.godot")).unwrap(); // not a file
        write_projects(&sb.app, &vec![project("broken", &dir)]).unwrap();
        let listed = list_projects_blocking(&sb.app);
        assert_eq!(listed.len(), 1);
        assert!(listed[0].missing);
        assert_eq!(persisted_ids(&sb.app), vec!["broken"]);
    }

    #[test]
    fn refresh_that_writes_does_not_drop_missing_entries() {
        // A path in a non-native form forces a registry write; the missing
        // entry written alongside it must survive that write.
        let sb = sandbox("write");
        let present = sb.root.join("present");
        make_project_dir(&present);
        let mut moved = project("present", &present);
        moved.path = if cfg!(windows) { moved.path.replace('\\', "/") } else { moved.path };
        let offline = project("offline", &sb.root.join("nowhere").join("game"));
        write_projects(&sb.app, &vec![moved, offline]).unwrap();
        let listed = list_projects_blocking(&sb.app);
        assert_eq!(listed.len(), 2);
        assert!(listed.iter().find(|p| p.id == "offline").unwrap().missing);
        assert_eq!(persisted_ids(&sb.app), vec!["present", "offline"]);
    }

    #[test]
    fn missing_flag_is_never_persisted() {
        let sb = sandbox("persist");
        let mut p = project("x", &sb.root.join("nowhere"));
        p.missing = true;
        write_projects(&sb.app, &vec![p]).unwrap();
        let raw = fs::read_to_string(projects_path(&crate::workspace::active_workspace_dir(&sb.app))).unwrap();
        assert!(!raw.contains("\"missing\""));
    }

    #[test]
    fn network_share_offline_is_flagged_missing() {
        // Network shares are reconciled through the same lookup; an offline
        // share simply yields no file info.
        let mut projects = vec![project("net", Path::new(r"\\nas\games\project"))];
        let changed = reconcile_with_disk(&mut projects, |_| None);
        assert!(projects[0].missing);
        assert!(!changed, "flagging missing must not force a registry write");
    }
}

#[cfg(test)]
mod missing_project_metadata_tests {
    #[test]
    fn identity_is_not_written_into_a_vanished_folder() {
        let root = std::env::temp_dir().join(format!("godothub-vanished-{}", uuid::Uuid::new_v4()));
        let project = root.join("unmounted").join("game");
        assert!(!crate::project_identity::write_project_identity(&project.to_string_lossy(), "id", None));
        assert!(!project.exists(), "the project folder must not be recreated");
        let _ = std::fs::remove_dir_all(&root);
    }
}
