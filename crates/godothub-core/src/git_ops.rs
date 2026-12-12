//! Git operations beyond the basics in `git.rs`: reflog history and undo.
//!
//! Every call here runs git with `LC_ALL=C` and `GIT_TERMINAL_PROMPT=0`. Results come from exit codes and
//! machine formats, never from translated text.
//!
//! Discard snapshots live under `refs/godothub/discard/`. A mirror push (`git push --mirror`) sends every ref, so
//! those snapshots reach the remote too. Nothing here prevents that; history views exclude the namespace.

use crate::git_helpers;
use serde::{Deserialize, Serialize};
use std::io::Write;
use std::process::{Output, Stdio};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum ReflogAction {
    Commit,
    Amend,
    Merge,
    Pull,
    Reset,
    Checkout,
    Rebase,
    CherryPick,
    Revert,
    Other,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ReflogEntry {
    /// `HEAD@{n}`, newest first. Positional: it names a different entry after the next action.
    pub id: String,
    /// HEAD after the action.
    pub hash: String,
    pub action: ReflogAction,
    pub message: String,
    /// Unix seconds when the action happened (not the commit date).
    pub timestamp: i64,
    /// Only the newest entry can be undone, and never one whose result is on a remote-tracking branch.
    pub reversible: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct UndoResult {
    /// HEAD after the undo.
    pub hash: String,
    /// The kind of action that was undone.
    pub action: ReflogAction,
}

const NOT_A_REPO: &str = "Not a git repository";

pub(crate) fn git_env(path: &str, args: &[&str], env: &[(&str, &str)]) -> Result<Output, String> {
    git_io(path, args, env, None)
}

/// Runs git, optionally feeding `input` to its stdin.
pub(crate) fn git_io(
    path: &str,
    args: &[&str],
    env: &[(&str, &str)],
    input: Option<&[u8]>,
) -> Result<Output, String> {
    let mut cmd = git_helpers::git_command();
    cmd.env("LC_ALL", "C").env("GIT_TERMINAL_PROMPT", "0");
    for (key, value) in env {
        cmd.env(key, value);
    }
    cmd.args(args).current_dir(path);
    let Some(input) = input else {
        return cmd.output().map_err(|e| e.to_string());
    };
    cmd.stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());
    let mut child = cmd.spawn().map_err(|e| e.to_string())?;
    let mut stdin = child.stdin.take().ok_or("git has no stdin")?;
    let data = input.to_vec();
    let writer = std::thread::spawn(move || {
        let _ = stdin.write_all(&data);
    });
    let out = child.wait_with_output().map_err(|e| e.to_string());
    let _ = writer.join();
    out
}

pub(crate) fn is_repo(path: &str, env: &[(&str, &str)]) -> bool {
    git_env(path, &["rev-parse", "--git-dir"], env)
        .map(|o| o.status.success())
        .unwrap_or(false)
}

pub(crate) fn has_head(path: &str, env: &[(&str, &str)]) -> bool {
    git_env(path, &["rev-parse", "--verify", "-q", "HEAD"], env)
        .map(|o| o.status.success())
        .unwrap_or(false)
}

/// Classifies a reflog subject (`%gs`) and returns the text worth showing.
fn classify(subject: &str) -> (ReflogAction, String) {
    let subject = subject.trim();
    let (head, rest) = match subject.split_once(": ") {
        Some((head, rest)) => (head, rest.trim()),
        None => (subject, ""),
    };
    let rebasing = head.starts_with("rebase")
        || (head.starts_with("pull") && (head.contains("--rebase") || head.contains("(")));
    let action = if rebasing {
        ReflogAction::Rebase
    } else if head.starts_with("commit (amend)") {
        ReflogAction::Amend
    } else if head.starts_with("cherry-pick") || head.starts_with("commit (cherry-pick)") {
        ReflogAction::CherryPick
    } else if head.starts_with("revert") || head.starts_with("commit (revert)") {
        ReflogAction::Revert
    } else if head.starts_with("commit (merge)") || head.starts_with("merge") {
        ReflogAction::Merge
    } else if head.starts_with("commit") {
        ReflogAction::Commit
    } else if head.starts_with("pull") {
        ReflogAction::Pull
    } else if head.starts_with("reset") {
        ReflogAction::Reset
    } else if head.starts_with("checkout") {
        ReflogAction::Checkout
    } else {
        ReflogAction::Other
    };
    let message = if rest.is_empty() {
        subject.to_string()
    } else {
        rest.to_string()
    };
    (action, message)
}

struct RawEntry {
    hash: String,
    subject: String,
    timestamp: i64,
}

/// Parses `git reflog --date=unix --format=%H%x1f%gs%x1f%gd`, whose selector reads `HEAD@{<unix time>}`.
fn parse_reflog(stdout: &str) -> Vec<RawEntry> {
    stdout
        .lines()
        .filter_map(|line| {
            let mut parts = line.split('\u{1f}');
            let hash = parts.next()?.trim();
            let subject = parts.next()?;
            let selector = parts.next()?;
            if hash.is_empty() {
                return None;
            }
            let timestamp = selector
                .split_once('{')
                .and_then(|(_, t)| t.strip_suffix('}'))
                .and_then(|t| t.parse().ok())
                .unwrap_or(0);
            Some(RawEntry {
                hash: hash.to_string(),
                subject: subject.to_string(),
                timestamp,
            })
        })
        .collect()
}

enum Refusal {
    NotUndoable,
    NothingBefore,
    Pushed,
    InProgress,
}

impl Refusal {
    fn message(&self) -> &'static str {
        match self {
            Refusal::NotUndoable => "That action can't be undone from here.",
            Refusal::NothingBefore => "There is nothing before this commit to go back to.",
            Refusal::Pushed => {
                "That change is already on a remote branch, so undoing it would rewrite shared history."
            }
            Refusal::InProgress => {
                "A merge, cherry-pick, revert or rebase is in progress. Finish or abort it first."
            }
        }
    }
}

fn on_remote(path: &str, hash: &str, env: &[(&str, &str)]) -> bool {
    match git_env(path, &["branch", "-r", "--contains", hash], env) {
        Ok(out) if out.status.success() => !String::from_utf8_lossy(&out.stdout).trim().is_empty(),
        _ => true,
    }
}

/// A merge, cherry-pick, revert or rebase is half done. A failed lookup counts as in progress (conservative).
pub(crate) fn operation_in_progress(path: &str, env: &[(&str, &str)]) -> bool {
    [
        "MERGE_HEAD",
        "CHERRY_PICK_HEAD",
        "REVERT_HEAD",
        "rebase-merge",
        "rebase-apply",
    ]
    .iter()
    .any(
        |name| match git_env(path, &["rev-parse", "--git-path", name], env) {
            Ok(out) if out.status.success() => {
                let found = git_helpers::output_stdout(&out).trim().to_string();
                std::path::Path::new(path).join(found).exists()
            }
            _ => true,
        },
    )
}

fn can_undo(
    path: &str,
    newest: &RawEntry,
    previous: Option<&RawEntry>,
    env: &[(&str, &str)],
) -> Result<ReflogAction, Refusal> {
    let (action, _) = classify(&newest.subject);
    let undoable = matches!(
        action,
        ReflogAction::Commit
            | ReflogAction::Amend
            | ReflogAction::Merge
            | ReflogAction::Pull
            | ReflogAction::Reset
            | ReflogAction::CherryPick
            | ReflogAction::Revert
    );
    if !undoable {
        return Err(Refusal::NotUndoable);
    }
    let Some(previous) = previous else {
        return Err(Refusal::NothingBefore);
    };
    if previous.hash == newest.hash {
        return Err(Refusal::NotUndoable);
    }
    if operation_in_progress(path, env) {
        return Err(Refusal::InProgress);
    }
    // A commit we created (also by a cherry-pick or revert) can't be rewritten once it is on a remote; a reset,
    // merge or pull is undone by moving back with `--keep`.
    if matches!(
        action,
        ReflogAction::Commit
            | ReflogAction::Amend
            | ReflogAction::CherryPick
            | ReflogAction::Revert
    ) && on_remote(path, &newest.hash, env)
    {
        return Err(Refusal::Pushed);
    }
    Ok(action)
}

fn read_reflog(path: &str, limit: u32, env: &[(&str, &str)]) -> Result<Vec<ReflogEntry>, String> {
    if !is_repo(path, env) {
        return Err(NOT_A_REPO.into());
    }
    if !has_head(path, env) {
        return Ok(Vec::new());
    }
    let count = limit.max(1) as usize;
    let out = git_env(
        path,
        &[
            "reflog",
            "--date=unix",
            "--format=%H%x1f%gs%x1f%gd",
            "-n",
            &(count + 1).to_string(),
        ],
        env,
    )?;
    if !out.status.success() {
        return Err(format!(
            "Couldn't read the history of actions: {}",
            git_helpers::output_stderr(&out).trim()
        ));
    }
    let raw = parse_reflog(&git_helpers::output_stdout(&out));
    let mut entries = Vec::new();
    for (n, entry) in raw.iter().take(count).enumerate() {
        let (action, message) = classify(&entry.subject);
        let reversible = n == 0 && can_undo(path, entry, raw.get(n + 1), env).is_ok();
        entries.push(ReflogEntry {
            id: format!("HEAD@{{{n}}}"),
            hash: entry.hash.clone(),
            action,
            message,
            timestamp: entry.timestamp,
            reversible,
        });
    }
    Ok(entries)
}

fn undo_entry(
    path: &str,
    entry_id: &str,
    expected_hash: &str,
    env: &[(&str, &str)],
) -> Result<UndoResult, String> {
    if !is_repo(path, env) {
        return Err(NOT_A_REPO.into());
    }
    let index = entry_id
        .strip_prefix("HEAD@{")
        .and_then(|rest| rest.strip_suffix('}'))
        .and_then(|n| n.parse::<usize>().ok())
        .ok_or_else(|| "That history entry is not valid.".to_string())?;
    if index != 0 {
        return Err("Only the latest action can be undone.".into());
    }
    if !has_head(path, env) {
        return Err(Refusal::NotUndoable.message().into());
    }
    let out = git_env(
        path,
        &[
            "reflog",
            "--date=unix",
            "--format=%H%x1f%gs%x1f%gd",
            "-n",
            "2",
        ],
        env,
    )?;
    if !out.status.success() {
        return Err(format!(
            "Couldn't read the history of actions: {}",
            git_helpers::output_stderr(&out).trim()
        ));
    }
    let raw = parse_reflog(&git_helpers::output_stdout(&out));
    let Some(newest) = raw.first() else {
        return Err(Refusal::NotUndoable.message().into());
    };
    if newest.hash != expected_hash {
        return Err("The history changed, nothing was undone.".into());
    }
    let action = can_undo(path, newest, raw.get(1), env).map_err(|r| r.message().to_string())?;
    let target = raw[1].hash.clone();
    let mode = if matches!(action, ReflogAction::Commit | ReflogAction::Amend) {
        "--soft"
    } else {
        "--keep"
    };
    let reset = git_env(path, &["reset", mode, &target], env)?;
    if !reset.status.success() {
        let detail = git_helpers::output_stderr(&reset).trim().to_string();
        return Err(
            format!("Couldn't undo, your changes were left alone. {detail}")
                .trim()
                .to_string(),
        );
    }
    Ok(UndoResult {
        hash: target,
        action,
    })
}

pub async fn git_reflog(path: String, limit: u32) -> Result<Vec<ReflogEntry>, String> {
    tokio::task::spawn_blocking(move || read_reflog(&path, limit, &[]))
        .await
        .map_err(|e| e.to_string())?
}

/// Undoes the newest action. `expected_hash` is the HEAD the caller saw; any other HEAD means nothing is touched.
pub async fn git_undo(
    path: String,
    entry_id: String,
    expected_hash: String,
) -> Result<UndoResult, String> {
    tokio::task::spawn_blocking(move || undo_entry(&path, &entry_id, &expected_hash, &[]))
        .await
        .map_err(|e| e.to_string())?
}

// ---------------------------------------------------------------------------------------------------------------
// Safe discard: every destructive change first saves what it is about to delete under `refs/godothub/discard/`.
// ---------------------------------------------------------------------------------------------------------------

const SNAPSHOT_PREFIX: &str = "refs/godothub/discard/";
const SNAPSHOT_MAX_AGE_SECS: i64 = 14 * 24 * 60 * 60;
const SNAPSHOT_MAX_COUNT: usize = 50;
/// Bytes of paths per git command, so a big discard stays under the command-line limit on Windows.
const ARG_BUDGET: usize = 12_000;
/// Index entries are listed per path up to this many files, and all at once beyond it.
const LS_FILES_PATH_LIMIT: usize = 64;

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SafeDiscardResult {
    /// Names the snapshot to pass to `git_restore_snapshot`. Empty when there was nothing to discard.
    pub snapshot_id: String,
    /// The files that were discarded, relative to the project folder (a rename lists both paths).
    pub discarded: Vec<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct DiscardSnapshot {
    pub id: String,
    pub label: String,
    /// Unix seconds when the snapshot was taken.
    pub timestamp: i64,
    pub file_count: u32,
}

/// One record of `git status --porcelain=v1 -z`, paths relative to the repository root.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct StatusEntry {
    pub(crate) x: char,
    pub(crate) y: char,
    pub(crate) path: String,
    pub(crate) orig: Option<String>,
}

impl StatusEntry {
    fn untracked(&self) -> bool {
        self.x == '?'
    }

    fn unmerged(&self) -> bool {
        self.x == 'U'
            || self.y == 'U'
            || (self.x == 'A' && self.y == 'A')
            || (self.x == 'D' && self.y == 'D')
    }

    /// Added to the index (or marked intent-to-add), so HEAD has no version to go back to.
    fn is_new(&self) -> bool {
        self.x == 'A' || self.y == 'A' || self.x == 'R' || self.x == 'C'
    }
}

struct RepoCtx {
    top: String,
    /// The project folder relative to the root, `""` or ending in `/`.
    prefix: String,
    git_dir: String,
}

fn repo_ctx(path: &str, env: &[(&str, &str)]) -> Result<RepoCtx, String> {
    if !is_repo(path, env) {
        return Err(NOT_A_REPO.into());
    }
    let run = |args: &[&str]| -> Result<String, String> {
        let out = git_env(path, args, env)?;
        if !out.status.success() {
            return Err(git_helpers::output_stderr(&out).trim().to_string());
        }
        Ok(git_helpers::output_stdout(&out).trim().to_string())
    };
    Ok(RepoCtx {
        top: run(&["rev-parse", "--show-toplevel"])?,
        prefix: run(&["rev-parse", "--show-prefix"])?,
        git_dir: run(&["rev-parse", "--absolute-git-dir"])?,
    })
}

/// Removes `user:password@` / `token@` from every `scheme://...` in `text`, so a remote URL that carries
/// credentials is never shown. A plain `git@` user on an ssh URL is not a secret and stays.
fn scrub_credentials(text: &str) -> String {
    let mut out = String::with_capacity(text.len());
    let mut rest = text;
    while let Some(pos) = rest.find("://") {
        let (head, tail) = rest.split_at(pos + 3);
        out.push_str(head);
        let scheme: String = head[..pos]
            .chars()
            .rev()
            .take_while(|c| c.is_ascii_alphanumeric() || "+.-".contains(*c))
            .collect::<Vec<_>>()
            .into_iter()
            .rev()
            .collect();
        let end = tail
            .find(|c: char| c.is_whitespace() || "/'\"<>".contains(c))
            .unwrap_or(tail.len());
        let authority = &tail[..end];
        match authority.rfind('@') {
            Some(at) => {
                let userinfo = &authority[..at];
                let ssh = scheme.to_ascii_lowercase().contains("ssh");
                if ssh && !userinfo.contains(':') {
                    out.push_str(authority);
                } else {
                    out.push_str(&authority[at + 1..]);
                }
            }
            None => out.push_str(authority),
        }
        rest = &tail[end..];
    }
    out.push_str(rest);
    out
}

pub(crate) fn failure(out: &Output, what: &str) -> String {
    let detail = scrub_credentials(git_helpers::output_stderr(out).trim());
    if detail.is_empty() {
        what.to_string()
    } else {
        format!("{what}: {detail}")
    }
}

pub(crate) fn literal_env<'a>(env: &[(&'a str, &'a str)]) -> Vec<(&'a str, &'a str)> {
    let mut all = env.to_vec();
    all.push(("GIT_LITERAL_PATHSPECS", "1"));
    all
}

pub(crate) fn parse_status(stdout: &str) -> Vec<StatusEntry> {
    let mut parts = stdout.split('\0');
    let mut entries = Vec::new();
    while let Some(token) = parts.next() {
        let mut chars = token.chars();
        let (Some(x), Some(y), Some(' ')) = (chars.next(), chars.next(), chars.next()) else {
            continue;
        };
        let path = chars.as_str().to_string();
        let orig = if x == 'R' || x == 'C' || y == 'R' || y == 'C' {
            parts.next().map(str::to_string)
        } else {
            None
        };
        entries.push(StatusEntry { x, y, path, orig });
    }
    entries
}

/// Changed files under `dir` (all of them when `pathspecs` is empty). Untracked files are listed one by one.
fn status_entries(
    dir: &str,
    pathspecs: &[String],
    env: &[(&str, &str)],
) -> Result<Vec<StatusEntry>, String> {
    let mut args: Vec<&str> = vec!["status", "--porcelain=v1", "-z", "-uall", "--"];
    args.extend(pathspecs.iter().map(String::as_str));
    let out = git_env(dir, &args, &literal_env(env))?;
    if !out.status.success() {
        return Err(failure(&out, "Couldn't read the changes"));
    }
    Ok(dedupe_status(parse_status(&String::from_utf8_lossy(
        &out.stdout,
    ))))
}

/// A path that is staged as deleted and exists again as an untracked file is listed twice by git. The tracked record
/// wins: restoring HEAD overwrites the new file, and the snapshot has already saved it.
fn dedupe_status(entries: Vec<StatusEntry>) -> Vec<StatusEntry> {
    let tracked: std::collections::HashSet<String> = entries
        .iter()
        .filter(|e| !e.untracked())
        .map(|e| e.path.clone())
        .collect();
    entries
        .into_iter()
        .filter(|e| !(e.untracked() && tracked.contains(&e.path)))
        .collect()
}

/// Every path a snapshot has to cover for these entries, without duplicates.
fn entry_paths(entries: &[StatusEntry]) -> Vec<String> {
    let mut seen = std::collections::HashSet::new();
    let mut paths = Vec::new();
    for entry in entries {
        for p in std::iter::once(&entry.path).chain(entry.orig.iter()) {
            if seen.insert(p.clone()) {
                paths.push(p.clone());
            }
        }
    }
    paths
}

/// Quotes a path the way `hash-object --stdin-paths` reads it back.
fn c_quote(path: &str) -> String {
    let mut out = String::from("\"");
    for ch in path.chars() {
        match ch {
            '\\' => out.push_str("\\\\"),
            '"' => out.push_str("\\\""),
            '\n' => out.push_str("\\n"),
            '\t' => out.push_str("\\t"),
            '\r' => out.push_str("\\r"),
            c if (c as u32) < 0x20 => out.push_str(&format!("\\{:03o}", c as u32)),
            c => out.push(c),
        }
    }
    out.push('"');
    out
}

struct TreeEntry {
    mode: String,
    sha: String,
    path: String,
}

/// Parses `<mode> <sha> <stage>\t<path>\0` records from `ls-files -s -z` (`index`) or
/// `<mode> <type> <sha>\t<path>\0` from `ls-tree -r -z`. Conflict stages above 0 are skipped.
fn parse_tree_records(stdout: &[u8], index: bool) -> Vec<TreeEntry> {
    String::from_utf8_lossy(stdout)
        .split('\0')
        .filter_map(|record| {
            let (meta, path) = record.split_once('\t')?;
            let mut fields = meta.split(' ');
            let mode = fields.next()?;
            let (sha, stage) = if index {
                (fields.next()?, fields.next()?)
            } else {
                (fields.nth(1)?, "0")
            };
            if stage != "0" {
                return None;
            }
            Some(TreeEntry {
                mode: mode.to_string(),
                sha: sha.to_string(),
                path: path.to_string(),
            })
        })
        .collect()
}

fn index_entries(
    top: &str,
    files: &[String],
    env: &[(&str, &str)],
) -> Result<Vec<TreeEntry>, String> {
    let mut args: Vec<&str> = vec!["ls-files", "-s", "-z", "--"];
    let few = files.len() <= LS_FILES_PATH_LIMIT;
    if few {
        args.extend(files.iter().map(String::as_str));
    }
    let out = git_env(top, &args, &literal_env(env))?;
    if !out.status.success() {
        return Err(failure(&out, "Couldn't read the index"));
    }
    let mut all = parse_tree_records(&out.stdout, true);
    if !few {
        let wanted: std::collections::HashSet<&str> = files.iter().map(String::as_str).collect();
        all.retain(|e| wanted.contains(e.path.as_str()));
    }
    Ok(all)
}

/// A scratch index file next to the real one; removed when dropped. The real index is never read or written.
struct TempIndex(String);

impl TempIndex {
    fn new(git_dir: &str) -> TempIndex {
        let nanos = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_nanos())
            .unwrap_or(0);
        TempIndex(format!(
            "{git_dir}/godothub-snapshot-{}-{nanos}.idx",
            std::process::id()
        ))
    }
}

impl Drop for TempIndex {
    fn drop(&mut self) {
        let _ = std::fs::remove_file(&self.0);
    }
}

/// Writes a tree holding exactly `entries`, using a temporary index.
fn write_tree(
    ctx: &RepoCtx,
    entries: &[TreeEntry],
    env: &[(&str, &str)],
) -> Result<String, String> {
    let index = TempIndex::new(&ctx.git_dir);
    let mut all = env.to_vec();
    all.push(("GIT_INDEX_FILE", index.0.as_str()));
    let mut input = Vec::new();
    for e in entries {
        input.extend_from_slice(format!("{} {} 0\t{}\0", e.mode, e.sha, e.path).as_bytes());
    }
    let out = git_io(
        &ctx.top,
        &["update-index", "--add", "-z", "--index-info"],
        &all,
        Some(&input),
    )?;
    if !out.status.success() {
        return Err(failure(&out, "Couldn't build the snapshot"));
    }
    let out = git_env(&ctx.top, &["write-tree"], &all)?;
    if !out.status.success() {
        return Err(failure(&out, "Couldn't build the snapshot"));
    }
    Ok(git_helpers::output_stdout(&out).trim().to_string())
}

/// Saves the current work-tree bytes of `files` without any filter (no line-ending or LFS conversion).
fn worktree_entries(
    ctx: &RepoCtx,
    files: &[String],
    index: &[TreeEntry],
    env: &[(&str, &str)],
) -> Result<Vec<TreeEntry>, String> {
    let mut regular: Vec<(&String, &str)> = Vec::new();
    let mut entries = Vec::new();
    for file in files {
        let full = std::path::Path::new(&ctx.top).join(file);
        let Ok(meta) = std::fs::symlink_metadata(&full) else {
            continue;
        };
        if meta.is_symlink() {
            let target = std::fs::read_link(&full).map_err(|e| e.to_string())?;
            let out = git_io(
                &ctx.top,
                &["hash-object", "-w", "--stdin"],
                env,
                Some(target.to_string_lossy().as_bytes()),
            )?;
            if !out.status.success() {
                return Err(failure(&out, "Couldn't save a file"));
            }
            entries.push(TreeEntry {
                mode: "120000".into(),
                sha: git_helpers::output_stdout(&out).trim().to_string(),
                path: file.clone(),
            });
        } else if meta.is_file() {
            #[cfg(unix)]
            let exec = {
                use std::os::unix::fs::PermissionsExt;
                let _ = index;
                meta.permissions().mode() & 0o111 != 0
            };
            #[cfg(not(unix))]
            let exec = index.iter().any(|e| e.path == *file && e.mode == "100755");
            regular.push((file, if exec { "100755" } else { "100644" }));
        }
    }
    if !regular.is_empty() {
        let input: String = regular
            .iter()
            .map(|(f, _)| format!("{}\n", c_quote(f)))
            .collect();
        let out = git_io(
            &ctx.top,
            &["hash-object", "-w", "--no-filters", "--stdin-paths"],
            env,
            Some(input.as_bytes()),
        )?;
        if !out.status.success() {
            return Err(failure(&out, "Couldn't save the files"));
        }
        let stdout = git_helpers::output_stdout(&out);
        let shas: Vec<&str> = stdout.lines().collect();
        if shas.len() != regular.len() {
            return Err("Couldn't save the files".into());
        }
        for ((file, mode), sha) in regular.iter().zip(shas) {
            entries.push(TreeEntry {
                mode: (*mode).to_string(),
                sha: sha.trim().to_string(),
                path: (*file).clone(),
            });
        }
    }
    Ok(entries)
}

pub(crate) fn now_secs() -> i64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs() as i64)
        .unwrap_or(0)
}

pub(crate) fn commit_env<'a>(env: &[(&'a str, &'a str)]) -> Vec<(&'a str, &'a str)> {
    let mut all = env.to_vec();
    all.extend([
        ("GIT_AUTHOR_NAME", "GodotHub"),
        ("GIT_AUTHOR_EMAIL", "godothub@localhost"),
        ("GIT_COMMITTER_NAME", "GodotHub"),
        ("GIT_COMMITTER_EMAIL", "godothub@localhost"),
    ]);
    all
}

/// Records the index state and the work-tree bytes of the files behind `entries` as a commit under
/// `refs/godothub/discard/<unix-ts>` and returns that id. The commit's tree is the work tree, its parent's tree the
/// index, and the message ends with the file list as JSON. The repository's own index, HEAD and branches are not
/// touched.
fn snapshot_entries(
    ctx: &RepoCtx,
    label: &str,
    entries: &[StatusEntry],
    env: &[(&str, &str)],
) -> Result<String, String> {
    let files = entry_paths(entries);
    let index = index_entries(&ctx.top, &files, env)?;
    let work = worktree_entries(ctx, &files, &index, env)?;
    let index_tree = write_tree(ctx, &index, env)?;
    let work_tree = write_tree(ctx, &work, env)?;
    let cenv = commit_env(env);
    let out = git_env(
        &ctx.top,
        &[
            "-c",
            "commit.gpgsign=false",
            "commit-tree",
            index_tree.as_str(),
            "-m",
            "godothub snapshot (index)",
        ],
        &cenv,
    )?;
    if !out.status.success() {
        return Err(failure(&out, "Couldn't save the snapshot"));
    }
    let index_commit = git_helpers::output_stdout(&out).trim().to_string();
    let label = label.replace(['\n', '\r'], " ");
    let message = format!(
        "{label}\n\nfiles: {}\n",
        serde_json::to_string(&files).map_err(|e| e.to_string())?
    );
    let out = git_io(
        &ctx.top,
        &[
            "-c",
            "commit.gpgsign=false",
            "commit-tree",
            work_tree.as_str(),
            "-p",
            index_commit.as_str(),
            "-F",
            "-",
        ],
        &cenv,
        Some(message.as_bytes()),
    )?;
    if !out.status.success() {
        return Err(failure(&out, "Couldn't save the snapshot"));
    }
    let commit = git_helpers::output_stdout(&out).trim().to_string();
    let ts = now_secs();
    for n in 0..1000 {
        let id = if n == 0 {
            ts.to_string()
        } else {
            format!("{ts}-{n}")
        };
        let name = format!("{SNAPSHOT_PREFIX}{id}");
        let out = git_env(&ctx.top, &["update-ref", &name, &commit, ""], env)?;
        if out.status.success() {
            return Ok(id);
        }
    }
    Err("Couldn't name the snapshot".into())
}

/// Saves everything that is changed in the repository (staged, unstaged and untracked) so a destructive command
/// can be taken back with `git_restore_snapshot`. Returns the snapshot id, or `None` when the tree is clean.
/// Any command that can throw work away (a hard reset, a clean) must call this first.
pub fn snapshot_before(path: &str, label: &str) -> Result<Option<String>, String> {
    snapshot_before_env(path, label, &[])
}

pub(crate) fn snapshot_before_env(
    path: &str,
    label: &str,
    env: &[(&str, &str)],
) -> Result<Option<String>, String> {
    snapshot_before_noted(path, label, env).map(|(id, _)| id)
}

/// Largest untracked file a snapshot copies. Bigger ones (and untracked `.godot` import caches) are left out.
const SNAPSHOT_UNTRACKED_FILE_CAP: u64 = 64 * 1024 * 1024;

/// Like [`snapshot_before_env`], and also returns the untracked paths that were left out (too big, or import cache).
/// Conflicted files are included: their work-tree bytes, markers and all, are saved.
pub(crate) fn snapshot_before_noted(
    path: &str,
    label: &str,
    env: &[(&str, &str)],
) -> Result<(Option<String>, Vec<String>), String> {
    let ctx = repo_ctx(path, env)?;
    let mut left_out = Vec::new();
    let mut entries: Vec<StatusEntry> = Vec::new();
    for e in status_entries(&ctx.top, &[], env)? {
        if is_directory(&ctx, &e) {
            continue;
        }
        if e.untracked() {
            let cache = e.path.split('/').any(|part| part == ".godot");
            let big = std::fs::symlink_metadata(std::path::Path::new(&ctx.top).join(&e.path))
                .is_ok_and(|m| m.is_file() && m.len() > SNAPSHOT_UNTRACKED_FILE_CAP);
            if cache || big {
                left_out.push(e.path.clone());
                continue;
            }
        }
        entries.push(e);
    }
    if entries.is_empty() {
        return Ok((None, left_out));
    }
    snapshot_entries(&ctx, label, &entries, env).map(|id| (Some(id), left_out))
}

fn is_directory(ctx: &RepoCtx, entry: &StatusEntry) -> bool {
    // A symlink that points at a directory is a symlink, not a directory: it is saved and removed as one.
    entry.path.ends_with('/')
        || std::fs::symlink_metadata(std::path::Path::new(&ctx.top).join(&entry.path))
            .is_ok_and(|m| m.is_dir())
}

fn chunks(paths: &[String]) -> Vec<Vec<&str>> {
    let mut out: Vec<Vec<&str>> = Vec::new();
    let mut size = 0;
    for p in paths {
        if out.is_empty() || size + p.len() + 1 > ARG_BUDGET {
            out.push(Vec::new());
            size = 0;
        }
        size += p.len() + 1;
        out.last_mut().unwrap().push(p);
    }
    out
}

/// Removes a regular file or a symlink (never followed) and the folders it leaves empty. `Ok(true)`: it is gone
/// (or already was). `Ok(false)`: it is something else (a folder, a device, a socket) and was left alone.
#[cfg(test)]
fn remove_with_empty_parents(top: &str, rel: &str) -> Result<bool, String> {
    remove_below(top, top, rel)
}

/// Like [`remove_with_empty_parents`], but the emptied folders are only removed below `stop` (the project folder,
/// which may sit inside the repository), never `stop` itself.
fn remove_below(top: &str, stop: &str, rel: &str) -> Result<bool, String> {
    let full = std::path::Path::new(top).join(rel);
    let meta = match std::fs::symlink_metadata(&full) {
        Ok(m) => m,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(true),
        Err(e) => return Err(format!("{rel}: {e}")),
    };
    if meta.is_symlink() {
        // A symlink to a folder needs remove_dir on Windows; neither call touches the target.
        std::fs::remove_file(&full)
            .or_else(|_| std::fs::remove_dir(&full))
            .map_err(|e| format!("{rel}: {e}"))?;
    } else if meta.is_file() {
        std::fs::remove_file(&full).map_err(|e| format!("{rel}: {e}"))?;
    } else {
        return Ok(false);
    }
    let root = std::path::Path::new(stop);
    let mut dir = full.parent().map(|p| p.to_path_buf());
    while let Some(d) = dir {
        if d == root || !d.starts_with(root) || std::fs::remove_dir(&d).is_err() {
            break;
        }
        dir = d.parent().map(|p| p.to_path_buf());
    }
    Ok(true)
}

/// Puts the entries back to HEAD: tracked files are restored, new files (untracked, staged-new, renamed) are removed.
/// Nothing here saves anything, so callers snapshot first. Returns the paths that were left alone because they are
/// not regular files; a file that could not be removed is an error.
fn discard_entries(
    ctx: &RepoCtx,
    entries: &[StatusEntry],
    env: &[(&str, &str)],
) -> Result<Vec<String>, String> {
    let genv = literal_env(env);
    let mut unstage_new: Vec<String> = Vec::new();
    let mut delete: Vec<String> = Vec::new();
    let mut restore: Vec<String> = Vec::new();
    for e in entries {
        if e.untracked() {
            delete.push(e.path.clone());
        } else if e.is_new() {
            unstage_new.push(e.path.clone());
            delete.push(e.path.clone());
            if let Some(orig) = &e.orig {
                restore.push(orig.clone());
            }
        } else {
            restore.push(e.path.clone());
        }
    }
    for group in chunks(&unstage_new) {
        let mut args = vec!["rm", "--cached", "-q", "-f", "--ignore-unmatch", "--"];
        args.extend(group);
        let out = git_env(&ctx.top, &args, &genv)?;
        if !out.status.success() {
            return Err(failure(&out, "Couldn't unstage the new files"));
        }
    }
    for group in chunks(&restore) {
        let mut args = vec!["restore", "--source=HEAD", "--staged", "--worktree", "--"];
        args.extend(group);
        let out = git_env(&ctx.top, &args, &genv)?;
        if !out.status.success() {
            return Err(failure(&out, "Couldn't restore the files"));
        }
    }
    let mut left = Vec::new();
    let mut failed = Vec::new();
    for rel in &delete {
        match remove_below(&ctx.top, &project_root(ctx), rel) {
            Ok(true) => {}
            Ok(false) => left.push(rel.clone()),
            Err(e) => failed.push(e),
        }
    }
    if !failed.is_empty() {
        return Err(format!("Couldn't remove {}", failed.join("; ")));
    }
    Ok(left)
}

fn project_root(ctx: &RepoCtx) -> String {
    std::path::Path::new(&ctx.top)
        .join(ctx.prefix.trim_end_matches('/'))
        .to_string_lossy()
        .to_string()
}

fn relative_to_project(ctx: &RepoCtx, path: &str) -> String {
    path.strip_prefix(ctx.prefix.as_str())
        .unwrap_or(path)
        .to_string()
}

fn discard_scope(
    path: &str,
    files: &[String],
    env: &[(&str, &str)],
) -> Result<(RepoCtx, Vec<StatusEntry>), String> {
    let ctx = repo_ctx(path, env)?;
    // Status runs without a pathspec when files are named, so a rename keeps both of its paths in one record.
    let mut all = if files.is_empty() {
        status_entries(path, &[".".to_string()], env)?
    } else {
        let wanted: Vec<String> = files
            .iter()
            .map(|f| {
                format!("{}{}", ctx.prefix, f.trim_end_matches('/'))
                    .trim_end_matches('/')
                    .to_string()
            })
            .collect();
        let covers = |p: &str| {
            wanted.iter().any(|w| {
                p == w
                    || p.strip_prefix(w.as_str())
                        .is_some_and(|r| r.starts_with('/'))
            })
        };
        status_entries(path, &[], env)?
            .into_iter()
            .filter(|e| covers(&e.path) || e.orig.as_deref().is_some_and(covers))
            .collect()
    };
    all.retain(|e| !e.path.is_empty());
    if let Some(conflict) = all.iter().find(|e| e.unmerged()) {
        return Err(format!(
            "{} has merge conflicts. Resolve it before discarding.",
            relative_to_project(&ctx, &conflict.path)
        ));
    }
    let entries = all.into_iter().filter(|e| !is_directory(&ctx, e)).collect();
    Ok((ctx, entries))
}

fn discard_safe(
    path: &str,
    files: &[String],
    env: &[(&str, &str)],
) -> Result<SafeDiscardResult, String> {
    let (ctx, entries) = discard_scope(path, files, env)?;
    let _ = prune_at(&ctx, now_secs(), env);
    if entries.is_empty() {
        return Ok(SafeDiscardResult {
            snapshot_id: String::new(),
            discarded: Vec::new(),
        });
    }
    let label = if files.is_empty() {
        "Discarded all changes".to_string()
    } else {
        format!("Discarded {} file(s)", entry_paths(&entries).len())
    };
    let snapshot_id = snapshot_entries(&ctx, &label, &entries, env)?;
    let left = discard_entries(&ctx, &entries, env).map_err(|e| {
        format!("{e} (your changes are saved as snapshot {snapshot_id} and can be restored)")
    })?;
    Ok(SafeDiscardResult {
        snapshot_id,
        discarded: entry_paths(&entries)
            .iter()
            .filter(|p| !left.contains(p))
            .map(|p| relative_to_project(&ctx, p))
            .collect(),
    })
}

/// The old per-file discard without a snapshot (Safe discard turned off). New files are removed instead of failing
/// with "pathspec did not match".
pub fn discard_without_snapshot(path: &str, file: &str) -> Result<(), String> {
    let (ctx, entries) = discard_scope(path, &[file.to_string()], &[])?;
    discard_entries(&ctx, &entries, &[]).map(|_| ())
}

#[derive(Debug, Clone, PartialEq, Eq)]
struct SnapshotRef {
    id: String,
    timestamp: i64,
    sequence: i64,
    refname: String,
}

fn list_snapshot_refs(ctx: &RepoCtx, env: &[(&str, &str)]) -> Result<Vec<SnapshotRef>, String> {
    let out = git_env(
        &ctx.top,
        &["for-each-ref", "--format=%(refname)", SNAPSHOT_PREFIX],
        env,
    )?;
    if !out.status.success() {
        return Err(failure(&out, "Couldn't list the snapshots"));
    }
    let mut refs: Vec<SnapshotRef> = git_helpers::output_stdout(&out)
        .lines()
        .filter_map(|line| {
            let id = line.trim().strip_prefix(SNAPSHOT_PREFIX)?;
            let (ts, seq) = match id.split_once('-') {
                Some((ts, seq)) => (ts, seq.parse().ok()?),
                None => (id, 0),
            };
            Some(SnapshotRef {
                id: id.to_string(),
                timestamp: ts.parse().ok()?,
                sequence: seq,
                refname: line.trim().to_string(),
            })
        })
        .collect();
    refs.sort_by(|a, b| (b.timestamp, b.sequence).cmp(&(a.timestamp, a.sequence)));
    Ok(refs)
}

/// Snapshot ids that a `godothub/pre-*` version snapshot tag points at (`dirty: <id>` in its message): rolling back
/// needs them, so they are never pruned.
fn ids_kept_by_upgrade_tags(ctx: &RepoCtx, env: &[(&str, &str)]) -> std::collections::HashSet<String> {
    let mut ids = std::collections::HashSet::new();
    let Ok(out) = git_env(
        &ctx.top,
        &["for-each-ref", "--format=%(contents)%1e", "refs/tags/godothub/pre-*"],
        env,
    ) else {
        return ids;
    };
    for line in String::from_utf8_lossy(&out.stdout).lines() {
        if let Some(id) = line.trim_start_matches('\u{1e}').strip_prefix("dirty:") {
            let id = id.trim();
            if valid_snapshot_id(id) {
                ids.insert(id.to_string());
            }
        }
    }
    ids
}

/// Deletes snapshots older than 14 days, then everything beyond the newest 50.
fn prune_at(ctx: &RepoCtx, now: i64, env: &[(&str, &str)]) -> Result<usize, String> {
    let refs = list_snapshot_refs(ctx, env)?;
    let kept = ids_kept_by_upgrade_tags(ctx, env);
    let doomed: Vec<&SnapshotRef> = refs
        .iter()
        .enumerate()
        .filter(|(i, r)| (now - r.timestamp > SNAPSHOT_MAX_AGE_SECS || *i >= SNAPSHOT_MAX_COUNT) && !kept.contains(&r.id))
        .map(|(_, r)| r)
        .collect();
    if doomed.is_empty() {
        return Ok(0);
    }
    let input: String = doomed
        .iter()
        .map(|r| format!("delete {}\n", r.refname))
        .collect();
    let out = git_io(
        &ctx.top,
        &["update-ref", "--stdin"],
        env,
        Some(input.as_bytes()),
    )?;
    if !out.status.success() {
        return Err(failure(&out, "Couldn't prune the snapshots"));
    }
    Ok(doomed.len())
}

fn snapshot_files(ctx: &RepoCtx, id: &str, env: &[(&str, &str)]) -> Result<Vec<String>, String> {
    let out = git_env(
        &ctx.top,
        &["cat-file", "commit", &format!("{SNAPSHOT_PREFIX}{id}")],
        env,
    )?;
    if !out.status.success() {
        return Err("That snapshot no longer exists.".into());
    }
    let text = String::from_utf8_lossy(&out.stdout).to_string();
    let body = text.split_once("\n\n").map(|(_, b)| b).unwrap_or("");
    body.lines()
        .find_map(|l| l.strip_prefix("files: "))
        .and_then(|json| serde_json::from_str::<Vec<String>>(json).ok())
        .ok_or_else(|| "That snapshot is not readable.".to_string())
}

/// A path a snapshot may restore: relative, inside the work tree, never `.`/`..` and never inside `.git`. Snapshot refs
/// can arrive from a remote, so their file list is not trusted.
fn safe_relative_path(path: &str) -> bool {
    let bytes = path.as_bytes();
    if path.is_empty() || path.contains('\0') || bytes[0] == b'/' || bytes[0] == b'\\' {
        return false;
    }
    // A drive letter is never a path inside the work tree, on any platform.
    if bytes.len() >= 2 && bytes[0].is_ascii_alphabetic() && bytes[1] == b':' {
        return false;
    }
    // NTFS reads `name:stream` and `.git::$INDEX_ALLOCATION` as other names for a file or folder, and 8.3 short
    // names (`GIT~1`) as aliases, so on Windows a colon or a `~digit` is refused. Linux allows both.
    let windows = cfg!(windows);
    if windows && path.contains(':') {
        return false;
    }
    path.split(['/', '\\']).all(|part| {
        let name = part.trim_end_matches(['.', ' ']).to_ascii_lowercase();
        let short = windows && name.split('~').skip(1).any(|r| r.starts_with(|c: char| c.is_ascii_digit()));
        !part.is_empty() && part != "." && part != ".." && name != ".git" && name != "git~1" && !short
    })
}

fn valid_snapshot_id(id: &str) -> bool {
    !id.is_empty() && id.chars().all(|c| c.is_ascii_digit() || c == '-')
}

fn list_snapshots(path: &str, env: &[(&str, &str)]) -> Result<Vec<DiscardSnapshot>, String> {
    let ctx = repo_ctx(path, env)?;
    let mut out = Vec::new();
    for r in list_snapshot_refs(&ctx, env)? {
        let Ok(files) = snapshot_files(&ctx, &r.id, env) else {
            continue;
        };
        let label = git_env(&ctx.top, &["log", "-1", "--format=%s", &r.refname], env)
            .ok()
            .map(|o| git_helpers::output_stdout(&o).trim().to_string())
            .unwrap_or_default();
        out.push(DiscardSnapshot {
            id: r.id,
            label,
            timestamp: r.timestamp,
            file_count: files.len() as u32,
        });
    }
    Ok(out)
}

fn read_tree_entries(
    ctx: &RepoCtx,
    rev: &str,
    env: &[(&str, &str)],
) -> Result<Vec<TreeEntry>, String> {
    let out = git_env(&ctx.top, &["ls-tree", "-r", "-z", rev], env)?;
    if !out.status.success() {
        return Err(failure(&out, "Couldn't read the snapshot"));
    }
    Ok(parse_tree_records(&out.stdout, false))
}

pub(crate) fn restore_snapshot(path: &str, id: &str, env: &[(&str, &str)]) -> Result<Vec<String>, String> {
    let ctx = repo_ctx(path, env)?;
    if !valid_snapshot_id(id) {
        return Err("That snapshot is not valid.".into());
    }
    let files = snapshot_files(&ctx, id, env)?;
    if !files.iter().all(|f| safe_relative_path(f)) {
        return Err("That snapshot is not valid.".into());
    }
    let refname = format!("{SNAPSHOT_PREFIX}{id}");
    let work = read_tree_entries(&ctx, &refname, env)?;
    let index = read_tree_entries(&ctx, &format!("{refname}^1"), env)?;
    // Restoring overwrites files, so what is there now is saved first.
    let wanted: std::collections::HashSet<&str> = files.iter().map(String::as_str).collect();
    let current: Vec<StatusEntry> = status_entries(&ctx.top, &[], env)?
        .into_iter()
        .filter(|e| {
            !e.unmerged()
                && !is_directory(&ctx, e)
                && (wanted.contains(e.path.as_str())
                    || e.orig.as_deref().is_some_and(|o| wanted.contains(o)))
        })
        .collect();
    if !current.is_empty() {
        snapshot_entries(&ctx, "Before restoring a snapshot", &current, env)?;
    }

    let mut index_info = Vec::new();
    let mut index_remove = Vec::new();
    for file in &files {
        match work.iter().find(|e| &e.path == file) {
            Some(entry) => {
                let blob = git_env(&ctx.top, &["cat-file", "blob", &entry.sha], env)?;
                if !blob.status.success() {
                    return Err(failure(&blob, "Couldn't read a saved file"));
                }
                write_restored_file(&ctx.top, file, &entry.mode, &blob.stdout)?;
            }
            None => {
                remove_below(&ctx.top, &project_root(&ctx), file)?;
            }
        }
        match index.iter().find(|e| &e.path == file) {
            Some(entry) => index_info.extend_from_slice(
                format!("{} {} 0\t{}\0", entry.mode, entry.sha, entry.path).as_bytes(),
            ),
            None => {
                index_remove.extend_from_slice(file.as_bytes());
                index_remove.push(0);
            }
        }
    }
    if !index_info.is_empty() {
        let out = git_io(
            &ctx.top,
            &["update-index", "--add", "-z", "--index-info"],
            env,
            Some(&index_info),
        )?;
        if !out.status.success() {
            return Err(failure(&out, "Couldn't restore the staged state"));
        }
    }
    if !index_remove.is_empty() {
        let out = git_io(
            &ctx.top,
            &["update-index", "--force-remove", "-z", "--stdin"],
            env,
            Some(&index_remove),
        )?;
        if !out.status.success() {
            return Err(failure(&out, "Couldn't restore the staged state"));
        }
    }
    Ok(files.iter().map(|p| relative_to_project(&ctx, p)).collect())
}

fn write_restored_file(top: &str, rel: &str, mode: &str, bytes: &[u8]) -> Result<(), String> {
    let full = std::path::Path::new(top).join(rel);
    if let Some(parent) = full.parent() {
        // A symlinked folder on the way would send the write outside the work tree, so none is followed.
        let mut walk = std::path::PathBuf::from(top);
        let below = parent.strip_prefix(top).unwrap_or(parent);
        for part in below.components() {
            walk.push(part);
            if std::fs::symlink_metadata(&walk).is_ok_and(|m| m.is_symlink()) {
                return Err(format!("{rel}: a folder on the way is a link, so it was not written"));
            }
        }
        std::fs::create_dir_all(parent).map_err(|e| e.to_string())?;
    }
    if std::fs::symlink_metadata(&full).is_ok_and(|m| m.is_symlink()) && mode != "120000" {
        std::fs::remove_file(&full).or_else(|_| std::fs::remove_dir(&full)).map_err(|e| format!("{rel}: {e}"))?;
    }
    #[cfg(unix)]
    if mode == "120000" {
        let _ = std::fs::remove_file(&full);
        let target = String::from_utf8_lossy(bytes).to_string();
        return std::os::unix::fs::symlink(target, &full).map_err(|e| e.to_string());
    }
    std::fs::write(&full, bytes).map_err(|e| format!("{rel}: {e}"))?;
    #[cfg(unix)]
    if mode == "100755" {
        use std::os::unix::fs::PermissionsExt;
        let _ = std::fs::set_permissions(&full, std::fs::Permissions::from_mode(0o755));
    }
    #[cfg(not(unix))]
    let _ = mode;
    Ok(())
}

/// Discards the given files (or every change under the project folder when `files` is empty) after saving them as a
/// snapshot. Untracked, staged-new and renamed files are removed too; `git_restore_snapshot` brings them back.
pub async fn git_discard_safe(
    path: String,
    files: Vec<String>,
) -> Result<SafeDiscardResult, String> {
    tokio::task::spawn_blocking(move || discard_safe(&path, &files, &[]))
        .await
        .map_err(|e| e.to_string())?
}

/// Puts a discard snapshot back: file contents and the staged state. What is there now is snapshotted first.
pub async fn git_restore_snapshot(path: String, id: String) -> Result<Vec<String>, String> {
    tokio::task::spawn_blocking(move || restore_snapshot(&path, &id, &[]))
        .await
        .map_err(|e| e.to_string())?
}

/// The saved discard snapshots, newest first.
pub async fn git_discard_snapshots(path: String) -> Result<Vec<DiscardSnapshot>, String> {
    tokio::task::spawn_blocking(move || list_snapshots(&path, &[]))
        .await
        .map_err(|e| e.to_string())?
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum MergeStrategy {
    /// Fast-forward when possible, otherwise a merge commit (git's default).
    Ff,
    /// Always a merge commit.
    NoFf,
    /// Stage the combined changes without committing; no merge is recorded.
    Squash,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum MergeState {
    Clean,
    /// The merge stopped on conflicts. A normal merge stays in the merging state (the merge banner takes over); a
    /// squash that conflicts is rolled back, because it has no merge state to abort.
    Conflicts,
    UpToDate,
    /// The merge is half done but nothing conflicts: git stopped before the merge commit (a hook said no, no
    /// identity, signing). The repository is left merging; committing finishes it and the banner can abort it.
    Stopped,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct MergeResult {
    pub state: MergeState,
    pub conflicts: Vec<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct TagInfo {
    pub name: String,
    /// The commit the tag points at.
    pub target: String,
    pub annotated: bool,
    /// The annotation; empty for a lightweight tag.
    pub message: String,
    /// Unix seconds: the tagging time of an annotated tag, the commit time of a lightweight one.
    pub timestamp: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct RemoteDetail {
    pub name: String,
    pub url: String,
    /// Empty unless a separate push URL is configured.
    pub push_url: String,
}

pub(crate) fn bad_name(name: &str) -> bool {
    name.trim().is_empty() || name.starts_with('-') || name.chars().any(|c| c.is_control())
}

pub(crate) fn rev_ok(path: &str, spec: &str, env: &[(&str, &str)]) -> bool {
    git_env(path, &["rev-parse", "--verify", "-q", spec], env)
        .map(|o| o.status.success())
        .unwrap_or(false)
}

pub(crate) fn git_ok(path: &str, args: &[&str], env: &[(&str, &str)]) -> bool {
    git_env(path, args, env)
        .map(|o| o.status.success())
        .unwrap_or(false)
}

/// Conflicted paths under the project folder, relative to it (what checkout and add need when the project sits in
/// a repo subfolder). A git failure is an error, not an empty list.
pub(crate) fn unmerged_files(path: &str, env: &[(&str, &str)]) -> Result<Vec<String>, String> {
    let out = git_env(path, &["ls-files", "-u", "-z"], env)?;
    if !out.status.success() {
        return Err(failure(&out, "Couldn't read the conflicts"));
    }
    let mut seen = std::collections::HashSet::new();
    let mut files = Vec::new();
    for record in String::from_utf8_lossy(&out.stdout).split('\0') {
        let Some((_, file)) = record.split_once('\t') else {
            continue;
        };
        if seen.insert(file.to_string()) {
            files.push(file.to_string());
        }
    }
    Ok(files)
}

/// Conflicted paths anywhere in the repository (root-relative).
fn unmerged_anywhere(path: &str, env: &[(&str, &str)]) -> Result<Vec<String>, String> {
    let out = git_env(path, &["diff", "--name-only", "--diff-filter=U", "-z"], env)?;
    if !out.status.success() {
        return Err(failure(&out, "Couldn't read the conflicts"));
    }
    Ok(String::from_utf8_lossy(&out.stdout)
        .split('\0')
        .filter(|p| !p.is_empty())
        .map(str::to_string)
        .collect())
}

fn merge_branch(
    path: &str,
    branch: &str,
    strategy: MergeStrategy,
    env: &[(&str, &str)],
) -> Result<MergeResult, String> {
    if !is_repo(path, env) {
        return Err(NOT_A_REPO.into());
    }
    let branch = branch.trim();
    if bad_name(branch) {
        return Err("That is not a valid branch name.".into());
    }
    if !has_head(path, env) {
        return Err(
            "This repository has no commits yet, so there is nothing to merge into.".into(),
        );
    }
    if !git_ok(path, &["symbolic-ref", "-q", "HEAD"], env) {
        return Err("HEAD is detached. Switch to a branch before merging.".into());
    }
    if operation_in_progress(path, env) {
        return Err(
            "A merge, cherry-pick, revert or rebase is already in progress. Finish or abort it first."
                .into(),
        );
    }
    if !unmerged_anywhere(path, env)?.is_empty() {
        return Err("Resolve or abort pending conflicts first.".into());
    }
    let spec = format!("{branch}^{{commit}}");
    if !rev_ok(path, &spec, env) {
        return Err(format!("There is no branch named {branch}."));
    }
    if git_ok(path, &["merge-base", "--is-ancestor", &spec, "HEAD"], env) {
        return Ok(MergeResult {
            state: MergeState::UpToDate,
            conflicts: Vec::new(),
        });
    }
    let flag = match strategy {
        MergeStrategy::Ff => "--ff",
        MergeStrategy::NoFf => "--no-ff",
        MergeStrategy::Squash => "--squash",
    };
    let mut all = env.to_vec();
    all.push(("GIT_MERGE_AUTOEDIT", "no"));
    let out = git_env(path, &["merge", flag, "--no-edit", branch], &all)?;
    if out.status.success() {
        return Ok(MergeResult {
            state: MergeState::Clean,
            conflicts: Vec::new(),
        });
    }
    let conflicts = unmerged_files(path, env)?;
    let merging = rev_ok(path, "MERGE_HEAD", env);
    if !merging && conflicts.is_empty() {
        // Refused before touching anything, e.g. local changes the merge would overwrite.
        return Err(failure(&out, "The merge could not start"));
    }
    if strategy == MergeStrategy::Squash && !merging && !conflicts.is_empty() {
        // A squash has no MERGE_HEAD, so `merge --abort` can't undo it. Nothing was unmerged before this squash
        // (checked above), so `reset --merge` only drops what it left and keeps earlier local edits.
        let reset = git_env(path, &["reset", "--merge"], env)?;
        if !reset.status.success() {
            return Err(failure(
                &reset,
                "The squash hit conflicts and could not be rolled back",
            ));
        }
    }
    Ok(MergeResult {
        state: if conflicts.is_empty() {
            MergeState::Stopped
        } else {
            MergeState::Conflicts
        },
        conflicts,
    })
}

fn valid_tag_name(path: &str, name: &str, env: &[(&str, &str)]) -> Result<(), String> {
    if bad_name(name) || name != name.trim() {
        return Err("That is not a valid tag name.".into());
    }
    if !git_ok(
        path,
        &["check-ref-format", &format!("refs/tags/{name}")],
        env,
    ) {
        return Err("That is not a valid tag name.".into());
    }
    Ok(())
}

fn list_tags(path: &str, env: &[(&str, &str)]) -> Result<Vec<TagInfo>, String> {
    if !is_repo(path, env) {
        return Err(NOT_A_REPO.into());
    }
    let out = git_env(
        path,
        &[
            "for-each-ref",
            "--sort=-creatordate",
            "--format=%(refname)%1f%(objecttype)%1f%(objectname)%1f%(*objectname)%1f%(creatordate:unix)%1f%(contents)%1e",
            "refs/tags",
        ],
        env,
    )?;
    if !out.status.success() {
        return Err(failure(&out, "Couldn't list the tags"));
    }
    let text = String::from_utf8_lossy(&out.stdout).to_string();
    let mut tags = Vec::new();
    for record in text.split('\u{1e}') {
        let record = record.trim_start_matches('\n');
        let fields: Vec<&str> = record.splitn(6, '\u{1f}').collect();
        if fields.len() < 6 {
            continue;
        }
        // The upgrade snapshot tags are GodotHub's own and stay out of the user's tag list.
        if fields[0].starts_with("refs/tags/godothub/pre-") {
            continue;
        }
        let annotated = fields[1] == "tag";
        let target = if annotated && !fields[3].is_empty() {
            fields[3]
        } else {
            fields[2]
        };
        tags.push(TagInfo {
            name: fields[0]
                .strip_prefix("refs/tags/")
                .unwrap_or(fields[0])
                .to_string(),
            target: target.to_string(),
            annotated,
            message: if annotated {
                fields[5].trim().to_string()
            } else {
                String::new()
            },
            timestamp: fields[4].trim().parse().unwrap_or(0),
        });
    }
    Ok(tags)
}

fn create_tag(
    path: &str,
    name: &str,
    target: &str,
    message: Option<&str>,
    env: &[(&str, &str)],
) -> Result<(), String> {
    if !is_repo(path, env) {
        return Err(NOT_A_REPO.into());
    }
    valid_tag_name(path, name, env)?;
    let target = target.trim();
    let target = if target.is_empty() { "HEAD" } else { target };
    if target.starts_with('-') || target.chars().any(|c| c.is_control()) {
        return Err("That is not a valid target.".into());
    }
    if !rev_ok(path, &format!("{target}^{{commit}}"), env) {
        return Err(format!("There is no commit named {target}."));
    }
    if rev_ok(path, &format!("refs/tags/{name}"), env) {
        return Err(format!("A tag named {name} already exists."));
    }
    let message = message.map(str::trim).filter(|m| !m.is_empty());
    let mut args = vec!["tag"];
    if let Some(message) = message {
        args.extend(["-a", "-m", message]);
    }
    args.extend([name, target]);
    let out = git_env(path, &args, env)?;
    if !out.status.success() {
        return Err(failure(&out, "Couldn't create the tag"));
    }
    Ok(())
}

fn delete_tag(path: &str, name: &str, env: &[(&str, &str)]) -> Result<(), String> {
    if !is_repo(path, env) {
        return Err(NOT_A_REPO.into());
    }
    valid_tag_name(path, name, env)?;
    if !rev_ok(path, &format!("refs/tags/{name}"), env) {
        return Err(format!("There is no tag named {name}."));
    }
    let out = git_env(path, &["tag", "-d", name], env)?;
    if !out.status.success() {
        return Err(failure(&out, "Couldn't delete the tag"));
    }
    Ok(())
}

fn remote_names(path: &str, env: &[(&str, &str)]) -> Result<Vec<String>, String> {
    let out = git_env(path, &["remote"], env)?;
    if !out.status.success() {
        return Err(failure(&out, "Couldn't list the remotes"));
    }
    Ok(String::from_utf8_lossy(&out.stdout)
        .lines()
        .map(|l| l.trim().to_string())
        .filter(|l| !l.is_empty())
        .collect())
}

fn existing_remote(path: &str, remote: &str, env: &[(&str, &str)]) -> Result<(), String> {
    if bad_name(remote) || !remote_names(path, env)?.iter().any(|r| r == remote) {
        return Err(format!("There is no remote named {remote}."));
    }
    Ok(())
}

/// Pushes one tag. Never forces: a remote tag with the same name on a different commit is reported, not replaced.
fn push_tag(path: &str, remote: &str, name: &str, env: &[(&str, &str)]) -> Result<(), String> {
    if !is_repo(path, env) {
        return Err(NOT_A_REPO.into());
    }
    valid_tag_name(path, name, env)?;
    existing_remote(path, remote, env)?;
    if name.starts_with("godothub/pre-") || !rev_ok(path, &format!("refs/tags/{name}"), env) {
        return Err(format!("There is no tag named {name}."));
    }
    let out = git_env(path, &["push", remote, &format!("refs/tags/{name}")], env)?;
    if !out.status.success() {
        return Err(failure(&out, "Couldn't push the tag"));
    }
    Ok(())
}

fn delete_remote_tag(
    path: &str,
    remote: &str,
    name: &str,
    env: &[(&str, &str)],
) -> Result<(), String> {
    if !is_repo(path, env) {
        return Err(NOT_A_REPO.into());
    }
    valid_tag_name(path, name, env)?;
    existing_remote(path, remote, env)?;
    let out = git_env(
        path,
        &["push", remote, "--delete", &format!("refs/tags/{name}")],
        env,
    )?;
    if !out.status.success() {
        return Err(failure(&out, "Couldn't delete the tag on the remote"));
    }
    Ok(())
}

fn remote_details(path: &str, env: &[(&str, &str)]) -> Result<Vec<RemoteDetail>, String> {
    if !is_repo(path, env) {
        return Err(NOT_A_REPO.into());
    }
    let config = |key: String| -> String {
        git_env(path, &["config", "--get", &key], env)
            .ok()
            .filter(|o| o.status.success())
            .map(|o| scrub_credentials(git_helpers::output_stdout(&o).trim()))
            .unwrap_or_default()
    };
    Ok(remote_names(path, env)?
        .into_iter()
        .map(|name| RemoteDetail {
            url: config(format!("remote.{name}.url")),
            push_url: config(format!("remote.{name}.pushurl")),
            name,
        })
        .collect())
}

fn valid_remote_name(path: &str, name: &str, env: &[(&str, &str)]) -> Result<(), String> {
    let trimmed = name.trim();
    if trimmed.is_empty() {
        return Err("Enter a name for the remote.".into());
    }
    if name != trimmed || name.chars().any(|c| c.is_whitespace() || c.is_control()) {
        return Err("A remote name can't contain spaces.".into());
    }
    if name.starts_with('-')
        || !git_ok(
            path,
            &["check-ref-format", &format!("refs/remotes/{name}/HEAD")],
            env,
        )
    {
        return Err("That is not a valid remote name.".into());
    }
    Ok(())
}

pub(crate) fn valid_remote_url(url: &str) -> Result<(), String> {
    let bad = || Err("That is not a valid remote URL.".to_string());
    if url.is_empty()
        || url != url.trim()
        || url.starts_with('-')
        || url.chars().any(char::is_control)
    {
        return bad();
    }
    // `ext::command` and similar transport helpers run programs; only plain URLs and paths are accepted.
    if let Some(pos) = url.find("::") {
        if url[..pos]
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || "+.-".contains(c))
        {
            return bad();
        }
    }
    // A folder that exists is fine as it is, spaces and all (`C:\My Projects\repo.git`).
    if std::path::Path::new(url).exists() {
        return Ok(());
    }
    if url.chars().any(char::is_whitespace) {
        return bad();
    }
    if let Some((scheme, rest)) = url.split_once("://") {
        let known = [
            "http", "https", "ssh", "git", "ftp", "ftps", "file", "git+ssh", "ssh+git",
        ];
        let ok = known.contains(&scheme.to_ascii_lowercase().as_str());
        let authority = rest.split('/').next().unwrap_or("");
        // A host that starts with `-` would be read by ssh as an option (`ssh://-oProxyCommand=...`).
        let host = authority.rsplit('@').next().unwrap_or("");
        let local = scheme.eq_ignore_ascii_case("file");
        return if ok && !rest.is_empty() && (local || !host.is_empty()) && !host.starts_with('-') {
            Ok(())
        } else {
            bad()
        };
    }
    // scp-like: [user@]host:path (a single letter before the colon is a drive letter, not a host).
    if let Some((host, rest)) = url.split_once(':') {
        let host = host.rsplit('@').next().unwrap_or("");
        if host.len() > 1 && !host.contains('/') && !host.starts_with('-') && !rest.is_empty() {
            return Ok(());
        }
    }
    bad()
}

fn remote_add(path: &str, name: &str, url: &str, env: &[(&str, &str)]) -> Result<(), String> {
    if !is_repo(path, env) {
        return Err(NOT_A_REPO.into());
    }
    valid_remote_name(path, name, env)?;
    valid_remote_url(url)?;
    if remote_names(path, env)?.iter().any(|r| r == name) {
        return Err(format!("A remote named {name} already exists."));
    }
    let out = git_env(path, &["remote", "add", name, url], env)?;
    if !out.status.success() {
        return Err(failure(&out, "Couldn't add the remote"));
    }
    Ok(())
}

fn remote_remove(path: &str, name: &str, env: &[(&str, &str)]) -> Result<(), String> {
    if !is_repo(path, env) {
        return Err(NOT_A_REPO.into());
    }
    existing_remote(path, name, env)?;
    let out = git_env(path, &["remote", "remove", name], env)?;
    if !out.status.success() {
        return Err(failure(&out, "Couldn't remove the remote"));
    }
    Ok(())
}

fn remote_rename(path: &str, old: &str, new: &str, env: &[(&str, &str)]) -> Result<(), String> {
    if !is_repo(path, env) {
        return Err(NOT_A_REPO.into());
    }
    existing_remote(path, old, env)?;
    valid_remote_name(path, new, env)?;
    if old == new {
        return Ok(());
    }
    if remote_names(path, env)?.iter().any(|r| r == new) {
        return Err(format!("A remote named {new} already exists."));
    }
    let out = git_env(path, &["remote", "rename", old, new], env)?;
    if !out.status.success() {
        return Err(failure(&out, "Couldn't rename the remote"));
    }
    Ok(())
}

fn remote_set_url(path: &str, name: &str, url: &str, env: &[(&str, &str)]) -> Result<(), String> {
    if !is_repo(path, env) {
        return Err(NOT_A_REPO.into());
    }
    existing_remote(path, name, env)?;
    valid_remote_url(url)?;
    let out = git_env(path, &["remote", "set-url", name, url], env)?;
    if !out.status.success() {
        return Err(failure(&out, "Couldn't change the remote URL"));
    }
    Ok(())
}

// ---------------------------------------------------------------------------------------------------------------
// Reset, revert, cherry-pick, ignore and identity.
// ---------------------------------------------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum ResetMode {
    /// Moves the branch only; the changes stay staged.
    Soft,
    /// Moves the branch and unstages; the changes stay in the files.
    Mixed,
    /// Moves the branch and rewrites the files. Saves the uncommitted work as a snapshot first.
    Hard,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ResetResult {
    /// HEAD after the reset.
    pub hash: String,
    /// The discard snapshot a hard reset saved first (restore it with `git_restore_snapshot`); empty when nothing
    /// was saved.
    pub snapshot_id: String,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum OperationState {
    Idle,
    Merging,
    Rebasing,
    CherryPicking,
    Reverting,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum IgnoreScope {
    /// The `.gitignore` in the project folder.
    Repo,
    /// The user's global excludes file (`core.excludesFile`, else `$XDG_CONFIG_HOME/git/ignore`).
    Global,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct IgnoreResult {
    /// False when the pattern was already in the file.
    pub added: bool,
    /// The pattern as written (after normalising).
    pub pattern: String,
    /// The file that holds it.
    pub file: String,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum IdentityScope {
    /// What git would use: the repository's setting, else the global one. Read only.
    Effective,
    Repo,
    Global,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct GitIdentity {
    /// Empty when not set.
    pub name: String,
    pub email: String,
}

const IN_PROGRESS_MESSAGE: &str =
    "A merge, cherry-pick, revert or rebase is in progress. Finish or abort it first.";

fn state_file_exists(path: &str, name: &str, env: &[(&str, &str)]) -> bool {
    match git_env(path, &["rev-parse", "--git-path", name], env) {
        Ok(out) if out.status.success() => {
            let found = git_helpers::output_stdout(&out).trim().to_string();
            std::path::Path::new(path).join(found).exists()
        }
        _ => false,
    }
}

pub(crate) fn operation_state(path: &str, env: &[(&str, &str)]) -> Result<OperationState, String> {
    if !is_repo(path, env) {
        return Err(NOT_A_REPO.into());
    }
    let has = |name: &str| state_file_exists(path, name, env);
    Ok(if has("CHERRY_PICK_HEAD") {
        OperationState::CherryPicking
    } else if has("REVERT_HEAD") {
        OperationState::Reverting
    } else if has("MERGE_HEAD") {
        OperationState::Merging
    } else if has("rebase-merge") || has("rebase-apply") {
        OperationState::Rebasing
    } else {
        OperationState::Idle
    })
}

pub(crate) fn head_hash(path: &str, env: &[(&str, &str)]) -> String {
    git_env(path, &["rev-parse", "--verify", "-q", "HEAD"], env)
        .ok()
        .filter(|o| o.status.success())
        .map(|o| git_helpers::output_stdout(&o).trim().to_string())
        .unwrap_or_default()
}

/// The full hash of the commit `rev` names, or a plain message when there is none.
pub(crate) fn resolve_commit(path: &str, rev: &str, env: &[(&str, &str)]) -> Result<String, String> {
    let rev = rev.trim();
    if bad_name(rev) {
        return Err("That is not a valid commit.".into());
    }
    let spec = format!("{rev}^{{commit}}");
    let out = git_env(path, &["rev-parse", "--verify", "-q", &spec], env)?;
    if !out.status.success() {
        return Err(format!("There is no commit named {rev}."));
    }
    Ok(git_helpers::output_stdout(&out).trim().to_string())
}

/// Files in the work tree that are not tracked now (untracked or ignored) but that `target` does track: a hard
/// reset writes the target's version over them without asking.
fn colliding_files(
    ctx: &RepoCtx,
    target: &str,
    env: &[(&str, &str)],
) -> Result<Vec<String>, String> {
    let out = git_env(
        &ctx.top,
        &["ls-tree", "-r", "-z", "--name-only", "--full-tree", target],
        env,
    )?;
    if !out.status.success() {
        return Err(failure(&out, "Couldn't read the commit to reset to"));
    }
    let in_target = String::from_utf8_lossy(&out.stdout).to_string();
    let present: Vec<String> = in_target
        .split('\0')
        .filter(|p| !p.is_empty())
        .filter(|p| std::fs::symlink_metadata(std::path::Path::new(&ctx.top).join(p)).is_ok())
        .map(str::to_string)
        .collect();
    if present.is_empty() {
        return Ok(present);
    }
    let out = git_env(&ctx.top, &["ls-files", "-z"], &literal_env(env))?;
    if !out.status.success() {
        return Err(failure(&out, "Couldn't read the index"));
    }
    let tracked = String::from_utf8_lossy(&out.stdout).to_string();
    let tracked: std::collections::HashSet<&str> =
        tracked.split('\0').filter(|p| !p.is_empty()).collect();
    Ok(present
        .into_iter()
        .filter(|p| !tracked.contains(p.as_str()))
        .collect())
}

/// A hard reset throws away tracked changes, and it also overwrites an untracked or ignored file when the target
/// commit has a file at the same path. Those are saved too; other untracked files stay put and are not saved.
fn snapshot_tracked(
    path: &str,
    label: &str,
    target: &str,
    env: &[(&str, &str)],
) -> Result<Option<String>, String> {
    let ctx = repo_ctx(path, env)?;
    let mut entries: Vec<StatusEntry> = status_entries(&ctx.top, &[], env)?
        .into_iter()
        .filter(|e| !e.untracked() && !e.unmerged() && !is_directory(&ctx, e))
        .collect();
    for file in colliding_files(&ctx, target, env)? {
        let entry = StatusEntry {
            x: '?',
            y: '?',
            path: file,
            orig: None,
        };
        if !is_directory(&ctx, &entry) {
            entries.push(entry);
        }
    }
    if entries.is_empty() {
        return Ok(None);
    }
    snapshot_entries(&ctx, label, &entries, env).map(Some)
}

fn reset_to(
    path: &str,
    target: &str,
    mode: ResetMode,
    env: &[(&str, &str)],
) -> Result<ResetResult, String> {
    if !is_repo(path, env) {
        return Err(NOT_A_REPO.into());
    }
    if !has_head(path, env) {
        return Err("This repository has no commits yet, so there is nothing to reset to.".into());
    }
    let hash = resolve_commit(path, target, env)?;
    if operation_in_progress(path, env) {
        return Err(IN_PROGRESS_MESSAGE.into());
    }
    let mut snapshot_id = String::new();
    let flag = match mode {
        ResetMode::Soft => "--soft",
        ResetMode::Mixed => "--mixed",
        ResetMode::Hard => "--hard",
    };
    if mode == ResetMode::Hard {
        let label = format!("Reset --hard to {}", &hash[..hash.len().min(7)]);
        if let Some(id) = snapshot_tracked(path, &label, &hash, env)? {
            snapshot_id = id;
        }
    }
    let out = git_env(path, &["reset", flag, &hash], env)?;
    if !out.status.success() {
        let mut message = failure(&out, "The reset failed");
        if !snapshot_id.is_empty() {
            message.push_str(&format!(
                " (your changes are saved as snapshot {snapshot_id} and can be restored)"
            ));
        }
        return Err(message);
    }
    Ok(ResetResult { hash, snapshot_id })
}

/// Whether `target` is already part of the current branch's history. When it is not, a reset leaves commits that are
/// only on this branch behind (they stay in the reflog). No commits yet counts as true: there is nothing to leave.
fn target_is_ancestor(path: &str, target: &str, env: &[(&str, &str)]) -> Result<bool, String> {
    if !is_repo(path, env) {
        return Err(NOT_A_REPO.into());
    }
    let hash = resolve_commit(path, target, env)?;
    if !has_head(path, env) {
        return Ok(true);
    }
    Ok(git_ok(
        path,
        &["merge-base", "--is-ancestor", &hash, "HEAD"],
        env,
    ))
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum Sequence {
    CherryPick,
    Revert,
}

impl Sequence {
    fn command(self) -> &'static str {
        match self {
            Sequence::CherryPick => "cherry-pick",
            Sequence::Revert => "revert",
        }
    }

    fn state(self) -> OperationState {
        match self {
            Sequence::CherryPick => OperationState::CherryPicking,
            Sequence::Revert => OperationState::Reverting,
        }
    }
}

fn parent_count(path: &str, hash: &str, env: &[(&str, &str)]) -> usize {
    git_env(path, &["rev-list", "--parents", "-n", "1", hash], env)
        .ok()
        .map(|o| {
            git_helpers::output_stdout(&o)
                .split_whitespace()
                .count()
                .saturating_sub(1)
        })
        .unwrap_or(0)
}

/// `GIT_EDITOR=true` so a continue or a merge-message prompt never waits for an editor nobody can see.
pub(crate) fn sequence_env<'a>(env: &[(&'a str, &'a str)]) -> Vec<(&'a str, &'a str)> {
    let mut all = env.to_vec();
    all.push(("GIT_EDITOR", "true"));
    all.push(("GIT_SEQUENCE_EDITOR", "true"));
    all
}

/// True when the stop is git saying the step turned out empty: nothing is staged against HEAD and git's own words
/// say so. A failed commit step (missing identity, a hook, signing) leaves the resolved work staged, so it never
/// matches and nothing is skipped.
fn stopped_on_empty_step(path: &str, out: &Output, env: &[(&str, &str)]) -> bool {
    if !git_ok(path, &["diff", "--cached", "--quiet"], env) {
        return false;
    }
    let text = format!(
        "{}\n{}",
        git_helpers::output_stderr(out),
        git_helpers::output_stdout(out)
    )
    .to_lowercase();
    ["is now empty", "nothing to commit", "no changes", "--skip"]
        .iter()
        .any(|needle| text.contains(needle))
}

/// Turns the outcome of a cherry-pick/revert command into a result. A stop on conflicts leaves the operation
/// in progress (the banner takes over). A step that became empty is skipped. Any other stop (the commit step
/// failed on identity, a hook or signing) is an error and the operation stays exactly as it is, so the resolved
/// work is never thrown away.
fn settle(
    path: &str,
    sequence: Sequence,
    first: &Output,
    before: &str,
    env: &[(&str, &str)],
) -> Result<MergeResult, String> {
    if first.status.success() {
        return Ok(MergeResult {
            state: MergeState::Clean,
            conflicts: Vec::new(),
        });
    }
    let name = sequence.command();
    let mut current = first.clone();
    let mut last = failure(&current, &format!("The {name} could not finish"));
    for _ in 0..50 {
        if operation_state(path, env)? != sequence.state() {
            // A revert whose inverse is already in the branch exits 1 without leaving any state and without an
            // error on stderr ("nothing to commit" goes to stdout). A real refusal always says why on stderr.
            if git_helpers::output_stderr(&current).trim().is_empty()
                && head_hash(path, env) == before
            {
                return Ok(MergeResult {
                    state: MergeState::UpToDate,
                    conflicts: Vec::new(),
                });
            }
            return Err(last);
        }
        let conflicts = unmerged_files(path, env)?;
        if !conflicts.is_empty() {
            return Ok(MergeResult {
                state: MergeState::Conflicts,
                conflicts,
            });
        }
        if !stopped_on_empty_step(path, &current, env) {
            return Err(last);
        }
        let skip = git_env(path, &[name, "--skip"], env)?;
        if skip.status.success() {
            let moved = head_hash(path, env) != before;
            return Ok(MergeResult {
                state: if moved {
                    MergeState::Clean
                } else {
                    MergeState::UpToDate
                },
                conflicts: Vec::new(),
            });
        }
        last = failure(&skip, &format!("The {name} could not finish"));
        current = skip;
    }
    Err(last)
}

fn start_sequence(
    path: &str,
    sequence: Sequence,
    revs: &[String],
    env: &[(&str, &str)],
) -> Result<MergeResult, String> {
    if !is_repo(path, env) {
        return Err(NOT_A_REPO.into());
    }
    if revs.is_empty() {
        return Err("Pick at least one commit.".into());
    }
    if !has_head(path, env) {
        return Err("This repository has no commits yet.".into());
    }
    if operation_in_progress(path, env) {
        return Err(IN_PROGRESS_MESSAGE.into());
    }
    let mut hashes = Vec::new();
    for rev in revs {
        hashes.push(resolve_commit(path, rev, env)?);
    }
    if sequence == Sequence::CherryPick {
        // A commit that is already in this branch has nothing left to apply.
        hashes.retain(|h| !git_ok(path, &["merge-base", "--is-ancestor", h, "HEAD"], env));
        if hashes.is_empty() {
            return Ok(MergeResult {
                state: MergeState::UpToDate,
                conflicts: Vec::new(),
            });
        }
    }
    let merges = hashes
        .iter()
        .filter(|h| parent_count(path, h, env) > 1)
        .count();
    if merges > 0 && hashes.len() > 1 {
        return Err("A merge commit has to be handled on its own.".into());
    }
    let mut args = vec![sequence.command(), "--no-edit"];
    if merges == 1 {
        // The first parent is the branch the merge landed on.
        args.extend(["-m", "1"]);
    }
    args.extend(hashes.iter().map(String::as_str));
    let all = sequence_env(env);
    let before = head_hash(path, env);
    let out = git_env(path, &args, &all)?;
    settle(path, sequence, &out, &before, &all)
}

pub(crate) fn continue_operation(path: &str, env: &[(&str, &str)]) -> Result<MergeResult, String> {
    let sequence = match operation_state(path, env)? {
        OperationState::CherryPicking => Sequence::CherryPick,
        OperationState::Reverting => Sequence::Revert,
        OperationState::Rebasing => return crate::git_blame_rebase::rebase_continue(path, env),
        OperationState::Idle => return Err("Nothing is in progress.".into()),
        _ => return Err("Only a cherry-pick, a revert or a rebase can be continued here.".into()),
    };
    let all = sequence_env(env);
    let before = head_hash(path, env);
    let out = git_env(path, &[sequence.command(), "--continue"], &all)?;
    settle(path, sequence, &out, &before, &all)
}

pub(crate) fn abort_operation(path: &str, env: &[(&str, &str)]) -> Result<(), String> {
    let args: [&str; 2] = match operation_state(path, env)? {
        OperationState::CherryPicking => ["cherry-pick", "--abort"],
        OperationState::Reverting => ["revert", "--abort"],
        OperationState::Merging => ["merge", "--abort"],
        OperationState::Rebasing => ["rebase", "--abort"],
        OperationState::Idle => return Err("Nothing is in progress.".into()),
    };
    let out = git_env(path, &args, env)?;
    if !out.status.success() {
        return Err(failure(&out, "Couldn't abort"));
    }
    Ok(())
}

/// Drops trailing whitespace the way git reads an ignore line: a trailing space that is escaped with an odd number
/// of backslashes (`name\ `) is part of the pattern and stays.
fn trim_ignore_end(line: &str) -> &str {
    let mut end = line.len();
    while let Some(last) = line[..end].chars().next_back() {
        if !last.is_whitespace() {
            break;
        }
        let before = &line[..end - last.len_utf8()];
        let slashes = before.chars().rev().take_while(|&c| c == '\\').count();
        if slashes % 2 == 1 {
            break;
        }
        end = before.len();
    }
    &line[..end]
}

/// Trims, turns Windows separators into `/`, drops a leading `./` and doubled slashes. A backslash that escapes
/// `#`, `!`, a space or a glob character stays an escape, so a trailing `\ ` keeps its space. A leading `!` is
/// git's negation (re-include something an earlier pattern ignored) and is accepted as written; only a bare `!` is
/// refused. The UI never builds a negated pattern, it escapes a literal `\!`.
fn normalize_ignore_pattern(raw: &str) -> Result<String, String> {
    // Typed input: stray leading spaces are dropped. A name that really starts with a space is written `\ name`.
    let trimmed = trim_ignore_end(raw.trim_start());
    if trimmed.chars().any(|c| c == '\n' || c == '\r' || c == '\0') {
        return Err("An ignore pattern is a single line.".into());
    }
    let chars: Vec<char> = trimmed.chars().collect();
    let mut out = String::new();
    let mut i = 0;
    while i < chars.len() {
        let c = chars[i];
        if c == '\\' {
            match chars.get(i + 1) {
                // `*` and `?` cannot be in a Windows file name, so there `\*` is a separator before a glob.
                Some(&next) if "#! *?[]".contains(next) && !(cfg!(windows) && "*?".contains(next)) => {
                    out.push('\\');
                    out.push(next);
                    i += 2;
                    continue;
                }
                _ => out.push('/'),
            }
        } else if c == '/' && out.ends_with('/') {
            // collapse a doubled slash
        } else {
            out.push(c);
        }
        i += 1;
    }
    while let Some(rest) = out.strip_prefix("./") {
        out = rest.to_string();
    }
    if out.trim().is_empty() || out == "/" || out == "!" {
        return Err("Enter something to ignore.".into());
    }
    if out.starts_with('#') {
        return Err("A line that starts with # is a comment. Escape it as \\#.".into());
    }
    Ok(out)
}

fn env_value(env: &[(&str, &str)], key: &str) -> Option<String> {
    env.iter()
        .rev()
        .find(|(k, _)| *k == key)
        .map(|(_, v)| v.to_string())
        .or_else(|| std::env::var(key).ok())
        .filter(|v| !v.is_empty())
}

/// `core.excludesFile` from any config scope (a repo or system setting wins over the global one, as for git
/// itself, with `~` expanded), else git's default location.
fn global_ignore_file(path: &str, env: &[(&str, &str)]) -> Result<std::path::PathBuf, String> {
    let out = git_env(
        path,
        &["config", "--type=path", "--get", "core.excludesFile"],
        env,
    )?;
    let configured = git_helpers::output_stdout(&out).trim().to_string();
    if out.status.success() && !configured.is_empty() {
        return Ok(std::path::PathBuf::from(configured));
    }
    if let Some(xdg) = env_value(env, "XDG_CONFIG_HOME") {
        return Ok(std::path::Path::new(&xdg).join("git").join("ignore"));
    }
    let home = env_value(env, "HOME")
        .or_else(|| env_value(env, "USERPROFILE"))
        .ok_or("Couldn't find your home folder for the global ignore file.")?;
    Ok(std::path::Path::new(&home)
        .join(".config")
        .join("git")
        .join("ignore"))
}

fn ignore_add(
    path: &str,
    pattern: &str,
    scope: IgnoreScope,
    env: &[(&str, &str)],
) -> Result<IgnoreResult, String> {
    let pattern = normalize_ignore_pattern(pattern)?;
    if !is_repo(path, env) {
        return Err(NOT_A_REPO.into());
    }
    let file = match scope {
        IgnoreScope::Repo => std::path::Path::new(path).join(".gitignore"),
        IgnoreScope::Global => global_ignore_file(path, env)?,
    };
    let shown = file.to_string_lossy().to_string();
    let existing = match std::fs::read_to_string(&file) {
        Ok(text) => text,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => String::new(),
        Err(e) => return Err(format!("Couldn't read {shown}: {e}")),
    };
    if existing
        .trim_start_matches('\u{feff}')
        .lines()
        .any(|line| trim_ignore_end(line) == pattern)
    {
        return Ok(IgnoreResult {
            added: false,
            pattern,
            file: shown,
        });
    }
    let eol = if existing.contains("\r\n") {
        "\r\n"
    } else {
        "\n"
    };
    let mut text = existing;
    if !text.is_empty() && !text.ends_with('\n') {
        text.push_str(eol);
    }
    text.push_str(&pattern);
    text.push_str(eol);
    if let Some(parent) = file.parent() {
        std::fs::create_dir_all(parent).map_err(|e| format!("Couldn't create {shown}: {e}"))?;
    }
    let tmp = file.with_file_name(format!(
        "{}.godothub-tmp",
        file.file_name().map(|n| n.to_string_lossy().to_string()).unwrap_or_default()
    ));
    std::fs::write(&tmp, text)
        .and_then(|_| std::fs::rename(&tmp, &file))
        .map_err(|e| {
            let _ = std::fs::remove_file(&tmp);
            format!("Couldn't write {shown}: {e}")
        })?;
    Ok(IgnoreResult {
        added: true,
        pattern,
        file: shown,
    })
}

fn config_value(
    path: &str,
    scope: IdentityScope,
    key: &str,
    env: &[(&str, &str)],
) -> Result<String, String> {
    let mut args = vec!["config"];
    match scope {
        IdentityScope::Effective => {}
        IdentityScope::Repo => args.push("--local"),
        IdentityScope::Global => args.push("--global"),
    }
    args.extend(["--get", key]);
    let out = git_env(path, &args, env)?;
    match out.status.code() {
        Some(0) => Ok(git_helpers::output_stdout(&out).trim().to_string()),
        // 1 means the key is not set.
        Some(1) => Ok(String::new()),
        _ => Err(failure(&out, "Couldn't read the git identity")),
    }
}

fn identity_get(
    path: &str,
    scope: IdentityScope,
    env: &[(&str, &str)],
) -> Result<GitIdentity, String> {
    if scope != IdentityScope::Global && !is_repo(path, env) {
        return Err(NOT_A_REPO.into());
    }
    Ok(GitIdentity {
        name: config_value(path, scope, "user.name", env)?,
        email: config_value(path, scope, "user.email", env)?,
    })
}

fn valid_identity(name: &str, email: &str) -> Result<(), String> {
    let bad = |s: &str| s.chars().any(|c| c.is_control() || c == '<' || c == '>');
    if name.is_empty() || bad(name) {
        return Err("Enter your name.".into());
    }
    let at = email.find('@');
    if email.is_empty()
        || bad(email)
        || email.chars().any(char::is_whitespace)
        || at.is_none_or(|i| i == 0 || i + 1 == email.len())
    {
        return Err("Enter a valid email address.".into());
    }
    Ok(())
}

fn identity_set(
    path: &str,
    scope: IdentityScope,
    name: &str,
    email: &str,
    env: &[(&str, &str)],
) -> Result<(), String> {
    let flag = match scope {
        IdentityScope::Effective => return Err("Choose the repository or global settings.".into()),
        IdentityScope::Repo => "--local",
        IdentityScope::Global => "--global",
    };
    let (name, email) = (name.trim(), email.trim());
    valid_identity(name, email)?;
    if scope == IdentityScope::Repo && !is_repo(path, env) {
        return Err(NOT_A_REPO.into());
    }
    for (key, value) in [("user.name", name), ("user.email", email)] {
        // `--` so a value that starts with `-` is a value, not an option.
        let out = git_env(path, &["config", flag, "--", key, value], env)?;
        if !out.status.success() {
            return Err(failure(&out, "Couldn't save the git identity"));
        }
    }
    Ok(())
}

/// Moves the current branch to `target`. A hard reset first saves the uncommitted tracked work, and any untracked or
/// ignored file the target would overwrite, as a discard
/// snapshot (the id comes back in the result, and History of actions lists it), and the move itself is in the
/// reflog, so Undo can take the branch back.
pub async fn git_reset(
    path: String,
    target: String,
    mode: ResetMode,
) -> Result<ResetResult, String> {
    blocking(move || reset_to(&path, &target, mode, &[])).await
}

/// True when `target` is in the current branch's history. False means a reset would leave this branch's own
/// commits behind.
pub async fn git_reset_target_is_ancestor(path: String, target: String) -> Result<bool, String> {
    blocking(move || target_is_ancestor(&path, &target, &[])).await
}

/// Reverts one commit with a new commit. A conflict leaves the repository reverting (the banner takes over).
pub async fn git_revert(path: String, hash: String) -> Result<MergeResult, String> {
    blocking(move || start_sequence(&path, Sequence::Revert, &[hash], &[])).await
}

/// Cherry-picks `hashes` (oldest first). A conflict leaves the repository cherry-picking.
pub async fn git_cherry_pick(path: String, hashes: Vec<String>) -> Result<MergeResult, String> {
    blocking(move || start_sequence(&path, Sequence::CherryPick, &hashes, &[])).await
}

/// What is half done in the repository: a merge, rebase, cherry-pick or revert.
pub async fn git_operation_state(path: String) -> Result<OperationState, String> {
    blocking(move || operation_state(&path, &[])).await
}

/// Continues a cherry-pick or revert once its conflicts are resolved.
pub async fn git_operation_continue(path: String) -> Result<MergeResult, String> {
    blocking(move || continue_operation(&path, &[])).await
}

/// Abandons the merge, rebase, cherry-pick or revert that is in progress.
pub async fn git_operation_abort(path: String) -> Result<(), String> {
    blocking(move || abort_operation(&path, &[])).await
}

/// Adds `pattern` to the project's `.gitignore` or to the global excludes file, once.
pub async fn git_ignore_add(
    path: String,
    pattern: String,
    scope: IgnoreScope,
) -> Result<IgnoreResult, String> {
    blocking(move || ignore_add(&path, &pattern, scope, &[])).await
}

pub async fn git_identity_get(path: String, scope: IdentityScope) -> Result<GitIdentity, String> {
    blocking(move || identity_get(&path, scope, &[])).await
}

pub async fn git_identity_set(
    path: String,
    scope: IdentityScope,
    name: String,
    email: String,
) -> Result<(), String> {
    blocking(move || identity_set(&path, scope, &name, &email, &[])).await
}

pub(crate) async fn blocking<T: Send + 'static>(
    f: impl FnOnce() -> Result<T, String> + Send + 'static,
) -> Result<T, String> {
    tokio::task::spawn_blocking(f)
        .await
        .map_err(|e| e.to_string())?
}

/// Merges `branch` into the current branch. The merge is recorded in the reflog, so Undo classifies it as a merge.
/// A dirty tree is left to git: it refuses when the merge would overwrite local edits and nothing changes.
pub async fn git_merge(
    path: String,
    branch: String,
    strategy: MergeStrategy,
) -> Result<MergeResult, String> {
    blocking(move || merge_branch(&path, &branch, strategy, &[])).await
}

/// The tags, newest first.
pub async fn git_list_tags(path: String) -> Result<Vec<TagInfo>, String> {
    blocking(move || list_tags(&path, &[])).await
}

/// Creates a tag on `target` (empty means HEAD). A non-blank `message` makes it annotated.
pub async fn git_create_tag(
    path: String,
    name: String,
    target: String,
    message: Option<String>,
) -> Result<(), String> {
    blocking(move || create_tag(&path, &name, &target, message.as_deref(), &[])).await
}

pub async fn git_delete_tag(path: String, name: String) -> Result<(), String> {
    blocking(move || delete_tag(&path, &name, &[])).await
}

pub async fn git_push_tag(path: String, remote: String, name: String) -> Result<(), String> {
    blocking(move || push_tag(&path, &remote, &name, &[])).await
}

pub async fn git_delete_remote_tag(
    path: String,
    remote: String,
    name: String,
) -> Result<(), String> {
    blocking(move || delete_remote_tag(&path, &remote, &name, &[])).await
}

pub async fn git_remote_details(path: String) -> Result<Vec<RemoteDetail>, String> {
    blocking(move || remote_details(&path, &[])).await
}

pub async fn git_remote_add(path: String, name: String, url: String) -> Result<(), String> {
    blocking(move || remote_add(&path, &name, &url, &[])).await
}

pub async fn git_remote_remove(path: String, name: String) -> Result<(), String> {
    blocking(move || remote_remove(&path, &name, &[])).await
}

pub async fn git_remote_rename(path: String, old: String, new: String) -> Result<(), String> {
    blocking(move || remote_rename(&path, &old, &new, &[])).await
}

pub async fn git_remote_set_url(path: String, name: String, url: String) -> Result<(), String> {
    blocking(move || remote_set_url(&path, &name, &url, &[])).await
}

/// The diff of one file for partial staging: the working tree against the index (`staged` false) or the index
/// against HEAD (`staged` true). Unlike `git_file_diff` it never falls back to the other side, and it is byte exact
/// (lines keep their `\r`, `\ No newline at end of file` is a `no_newline` line), so a patch built from it applies.
/// A file with no change on that side, or a binary one, comes back with no hunks.
fn file_diff_side(
    path: &str,
    file: &str,
    staged: bool,
    env: &[(&str, &str)],
) -> Result<crate::git::GitDiffResult, String> {
    if !is_repo(path, env) {
        return Err(NOT_A_REPO.into());
    }
    // suppressBlankEmpty would print an empty context line without its leading space, which a patch cannot replay;
    // quotepath keeps non-ASCII names readable in the headers.
    let mut args = vec![
        "-c",
        "core.quotepath=false",
        "-c",
        "diff.suppressBlankEmpty=false",
        "diff",
        "--no-color",
        "--no-ext-diff",
        "--no-textconv",
        "-U3",
    ];
    if staged {
        args.push("--cached");
    }
    args.extend(["--", file]);
    let out = git_env(path, &args, &literal_env(env))?;
    if !out.status.success() {
        return Err(failure(&out, "Could not read the diff"));
    }
    // A lossy conversion would turn a non-UTF-8 byte into U+FFFD and a patch built from it would stage that instead.
    let text = String::from_utf8(out.stdout)
        .map_err(|_| "This file is not UTF-8 text, so it can only be staged whole.".to_string())?;
    Ok(crate::git::parse_diff_exact(&text))
}

/// Applies `patch` to the index only (the working tree is never touched), or reverses it out of the index.
/// The patch names files relative to the project folder; `--recount` lets the caller leave the hunk counts to git.
fn stage_patch(path: &str, patch: &str, reverse: bool, env: &[(&str, &str)]) -> Result<(), String> {
    if !patch.contains("@@ -") {
        return Err("There is nothing selected to stage.".into());
    }
    let ctx = repo_ctx(path, env)?;
    let directory = format!("--directory={}", ctx.prefix);
    let mut args = vec!["apply", "--cached", "--recount", "--whitespace=nowarn"];
    if reverse {
        args.push("--reverse");
    }
    if !ctx.prefix.is_empty() {
        args.push(&directory);
    }
    args.push("-");
    let out = git_io(&ctx.top, &args, env, Some(patch.as_bytes()))?;
    if out.status.success() {
        return Ok(());
    }
    let what = if reverse {
        "Could not unstage the selected changes (the file may have changed since the diff was loaded)"
    } else {
        "Could not stage the selected changes (the file may have changed since the diff was loaded)"
    };
    Err(failure(&out, what))
}

pub async fn git_file_diff_side(
    path: String,
    file_path: String,
    staged: bool,
) -> Result<crate::git::GitDiffResult, String> {
    blocking(move || file_diff_side(&path, &file_path, staged, &[])).await
}

/// Stages (or, with `reverse`, unstages) the hunks and lines in `patch`, a unified diff of one file built by the UI.
pub async fn git_stage_patch(path: String, patch: String, reverse: bool) -> Result<(), String> {
    blocking(move || stage_patch(&path, &patch, reverse, &[])).await
}

#[cfg(test)]
mod reflog_tests {
    use super::*;
    use std::fs;
    use std::path::{Path, PathBuf};

    fn sh(dir: &Path, args: &[&str]) {
        let base = [
            "-c",
            "user.name=t",
            "-c",
            "user.email=t@t",
            "-c",
            "commit.gpgsign=false",
            "-c",
            "core.autocrlf=false",
        ];
        let all: Vec<&str> = base.iter().copied().chain(args.iter().copied()).collect();
        git_helpers::git_cmd(dir.to_str().unwrap(), all).unwrap();
    }

    fn repo(name: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("godothub-ops-{name}-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();
        sh(&dir, &["init", "-q"]);
        dir
    }

    fn commit(dir: &Path, file: &str) {
        fs::write(dir.join(file), file).unwrap();
        sh(dir, &["add", "."]);
        sh(dir, &["commit", "-q", "-m", file]);
    }

    fn status(dir: &Path) -> String {
        git_helpers::git_cmd(dir.to_str().unwrap(), ["status", "--short"]).unwrap()
    }

    #[test]
    fn reflog_lists_commit_and_checkout_entries_newest_first() {
        let dir = repo("list");
        commit(&dir, "one.txt");
        commit(&dir, "two.txt");
        sh(&dir, &["checkout", "-q", "-b", "side"]);
        let entries = read_reflog(dir.to_str().unwrap(), 30, &[]).unwrap();
        let _ = fs::remove_dir_all(&dir);
        let kinds: Vec<_> = entries.iter().map(|e| e.action).collect();
        assert_eq!(
            kinds,
            vec![
                ReflogAction::Checkout,
                ReflogAction::Commit,
                ReflogAction::Commit
            ]
        );
        assert_eq!(entries[0].id, "HEAD@{0}");
        assert_eq!(entries[1].message, "two.txt");
        assert!(!entries[0].reversible, "a checkout can't be undone");
        assert!(
            entries[0].timestamp >= entries[2].timestamp && entries[2].timestamp > 1_500_000_000
        );
    }

    #[test]
    fn undo_of_a_commit_keeps_the_changes_staged() {
        let dir = repo("undo");
        commit(&dir, "one.txt");
        commit(&dir, "two.txt");
        let path = dir.to_str().unwrap();
        let entries = read_reflog(path, 30, &[]).unwrap();
        assert!(entries[0].reversible);
        let result = undo_entry(path, &entries[0].id, &head_of(path), &[]).unwrap();
        let after = status(&dir);
        let exists = dir.join("two.txt").exists();
        let _ = fs::remove_dir_all(&dir);
        assert_eq!(result.action, ReflogAction::Commit);
        assert_eq!(after, "A  two.txt");
        assert!(exists);
    }

    #[test]
    fn undo_refuses_when_the_commit_is_on_a_remote_branch() {
        let root = std::env::temp_dir().join(format!("godothub-ops-remote-{}", std::process::id()));
        let _ = fs::remove_dir_all(&root);
        fs::create_dir_all(&root).unwrap();
        let remote = root.join("remote.git");
        let work = root.join("work");
        sh(&root, &["init", "-q", "--bare", remote.to_str().unwrap()]);
        sh(
            &root,
            &[
                "clone",
                "-q",
                remote.to_str().unwrap(),
                work.to_str().unwrap(),
            ],
        );
        commit(&work, "one.txt");
        commit(&work, "two.txt");
        sh(&work, &["push", "-q", "-u", "origin", "HEAD"]);
        let path = work.to_str().unwrap();
        let entries = read_reflog(path, 30, &[]).unwrap();
        let err = undo_entry(path, "HEAD@{0}", &head_of(path), &[]).unwrap_err();
        let head = git_helpers::git_cmd(path, ["log", "-1", "--format=%s"]).unwrap();
        let _ = fs::remove_dir_all(&root);
        assert!(!entries[0].reversible);
        assert!(err.contains("remote"), "got {err:?}");
        assert_eq!(head, "two.txt");
    }

    #[test]
    fn only_the_newest_entry_can_be_undone() {
        let dir = repo("newest");
        commit(&dir, "one.txt");
        commit(&dir, "two.txt");
        commit(&dir, "three.txt");
        let path = dir.to_str().unwrap();
        let entries = read_reflog(path, 30, &[]).unwrap();
        let err = undo_entry(path, "HEAD@{1}", &head_of(path), &[]).unwrap_err();
        let _ = fs::remove_dir_all(&dir);
        assert!(entries[0].reversible);
        assert!(!entries[1].reversible);
        assert!(err.contains("latest"), "got {err:?}");
    }

    #[test]
    fn the_first_commit_has_nothing_to_go_back_to() {
        let dir = repo("first");
        commit(&dir, "one.txt");
        let path = dir.to_str().unwrap();
        let entries = read_reflog(path, 30, &[]).unwrap();
        let err = undo_entry(path, "HEAD@{0}", &head_of(path), &[]).unwrap_err();
        let _ = fs::remove_dir_all(&dir);
        assert!(!entries[0].reversible);
        assert!(err.contains("nothing before"), "got {err:?}");
    }

    #[test]
    fn a_repo_with_no_commits_has_an_empty_history() {
        let dir = repo("empty");
        let entries = read_reflog(dir.to_str().unwrap(), 30, &[]).unwrap();
        let missing = read_reflog(
            std::env::temp_dir()
                .join("godothub-ops-not-a-repo-xyz")
                .to_str()
                .unwrap(),
            30,
            &[],
        );
        let _ = fs::remove_dir_all(&dir);
        assert!(entries.is_empty());
        assert!(missing.is_err());
    }

    #[test]
    fn undo_is_language_independent() {
        let dir = repo("lang");
        commit(&dir, "one.txt");
        commit(&dir, "two.txt");
        let path = dir.to_str().unwrap();
        let env = [("LANGUAGE", "fr"), ("LANG", "fr_FR.UTF-8")];
        let entries = read_reflog(path, 30, &env).unwrap();
        let result = undo_entry(path, "HEAD@{0}", &head_of(path), &env).unwrap();
        let _ = fs::remove_dir_all(&dir);
        assert_eq!(entries[0].action, ReflogAction::Commit);
        assert_eq!(result.action, ReflogAction::Commit);
    }

    #[test]
    fn undoing_a_merge_goes_back_and_refuses_to_overwrite_local_changes() {
        let dir = repo("merge");
        commit(&dir, "base.txt");
        sh(&dir, &["checkout", "-q", "-b", "side"]);
        commit(&dir, "side.txt");
        sh(&dir, &["checkout", "-q", "-"]);
        commit(&dir, "main.txt");
        sh(&dir, &["merge", "-q", "--no-ff", "-m", "join", "side"]);
        let path = dir.to_str().unwrap();
        let entries = read_reflog(path, 30, &[]).unwrap();
        assert_eq!(entries[0].action, ReflogAction::Merge);
        assert!(entries[0].reversible);
        fs::write(dir.join("side.txt"), "local edit").unwrap();
        let refused = undo_entry(path, "HEAD@{0}", &head_of(path), &[]);
        let still_merged = dir.join("side.txt").exists();
        sh(&dir, &["checkout", "--", "side.txt"]);
        let done = undo_entry(path, "HEAD@{0}", &head_of(path), &[]);
        let gone = !dir.join("side.txt").exists();
        let _ = fs::remove_dir_all(&dir);
        assert!(refused.is_err());
        assert!(still_merged);
        assert!(done.is_ok(), "got {done:?}");
        assert!(gone);
    }

    fn head_of(path: &str) -> String {
        git_helpers::git_cmd(path, ["rev-parse", "HEAD"]).unwrap()
    }

    fn pushed_pair(name: &str) -> (std::path::PathBuf, std::path::PathBuf) {
        let root = std::env::temp_dir().join(format!("godothub-ops-{name}-{}", std::process::id()));
        let _ = fs::remove_dir_all(&root);
        fs::create_dir_all(&root).unwrap();
        let remote = root.join("remote.git");
        let work = root.join("work");
        sh(&root, &["init", "-q", "--bare", remote.to_str().unwrap()]);
        sh(
            &root,
            &[
                "clone",
                "-q",
                remote.to_str().unwrap(),
                work.to_str().unwrap(),
            ],
        );
        commit(&work, "one.txt");
        commit(&work, "two.txt");
        sh(&work, &["push", "-q", "-u", "origin", "HEAD"]);
        (root, work)
    }

    #[test]
    fn a_reset_on_pushed_history_can_be_undone() {
        let (root, work) = pushed_pair("reset-pushed");
        sh(&work, &["reset", "-q", "--hard", "HEAD~1"]);
        let path = work.to_str().unwrap();
        let before = git_helpers::git_cmd(path, ["rev-parse", "HEAD@{1}"]).unwrap();
        let entries = read_reflog(path, 30, &[]).unwrap();
        let done = undo_entry(path, "HEAD@{0}", &head_of(path), &[]);
        let after = head_of(path);
        let _ = fs::remove_dir_all(&root);
        assert_eq!(entries[0].action, ReflogAction::Reset);
        assert!(entries[0].reversible, "a reset is local, pushed or not");
        assert!(done.is_ok(), "got {done:?}");
        assert_eq!(after, before);
    }

    #[test]
    fn a_reset_that_moved_nothing_is_not_undoable() {
        let dir = repo("noop-reset");
        commit(&dir, "one.txt");
        commit(&dir, "two.txt");
        sh(&dir, &["reset", "-q", "--hard", "HEAD"]);
        let path = dir.to_str().unwrap();
        let entries = read_reflog(path, 30, &[]).unwrap();
        let err = undo_entry(path, "HEAD@{0}", &head_of(path), &[]);
        let _ = fs::remove_dir_all(&dir);
        assert_eq!(entries[0].action, ReflogAction::Reset);
        assert!(!entries[0].reversible);
        assert!(err.is_err());
    }

    #[test]
    fn undo_is_refused_while_an_operation_is_in_progress() {
        for marker in [
            "MERGE_HEAD",
            "CHERRY_PICK_HEAD",
            "REVERT_HEAD",
            "rebase-merge",
            "rebase-apply",
        ] {
            let dir = repo(&format!("busy-{marker}"));
            commit(&dir, "one.txt");
            commit(&dir, "two.txt");
            let path = dir.to_str().unwrap();
            let marked = git_helpers::git_cmd(path, ["rev-parse", "--git-path", marker]).unwrap();
            let marked = dir.join(marked);
            if marker.contains('-') && !marker.contains('_') {
                fs::create_dir_all(&marked).unwrap();
            } else {
                fs::write(&marked, head_of(path)).unwrap();
            }
            let entries = read_reflog(path, 30, &[]).unwrap();
            let err = undo_entry(path, "HEAD@{0}", &head_of(path), &[]);
            let _ = fs::remove_dir_all(&dir);
            assert!(!entries[0].reversible, "{marker}");
            assert!(err.is_err(), "{marker}");
        }
    }

    #[test]
    fn undo_refuses_when_the_head_is_not_the_one_on_offer() {
        let dir = repo("stale");
        commit(&dir, "one.txt");
        commit(&dir, "two.txt");
        let path = dir.to_str().unwrap();
        let err = undo_entry(
            path,
            "HEAD@{0}",
            "0123456789abcdef0123456789abcdef01234567",
            &[],
        )
        .unwrap_err();
        let head = git_helpers::git_cmd(path, ["log", "-1", "--format=%s"]).unwrap();
        let _ = fs::remove_dir_all(&dir);
        assert!(err.contains("changed"), "got {err:?}");
        assert_eq!(head, "two.txt");
    }

    #[test]
    fn classifies_reflog_subjects() {
        let cases = [
            ("commit: add", ReflogAction::Commit, "add"),
            ("commit (initial): first", ReflogAction::Commit, "first"),
            ("commit (amend): fix", ReflogAction::Amend, "fix"),
            ("commit (merge): join", ReflogAction::Merge, "join"),
            (
                "merge side: Fast-forward",
                ReflogAction::Merge,
                "Fast-forward",
            ),
            ("pull: Fast-forward", ReflogAction::Pull, "Fast-forward"),
            (
                "pull origin main: Fast-forward",
                ReflogAction::Pull,
                "Fast-forward",
            ),
            (
                "pull --rebase (finish): returning to refs/heads/main",
                ReflogAction::Rebase,
                "returning to refs/heads/main",
            ),
            (
                "reset: moving to HEAD~1",
                ReflogAction::Reset,
                "moving to HEAD~1",
            ),
            (
                "checkout: moving from a to b",
                ReflogAction::Checkout,
                "moving from a to b",
            ),
            ("rebase (pick): x", ReflogAction::Rebase, "x"),
            ("cherry-pick: x", ReflogAction::CherryPick, "x"),
            ("commit (cherry-pick): x", ReflogAction::CherryPick, "x"),
            ("revert: x", ReflogAction::Revert, "x"),
        ];
        for (subject, action, message) in cases {
            assert_eq!(
                classify(subject),
                (action, message.to_string()),
                "subject {subject:?}"
            );
        }
    }
}

#[cfg(test)]
mod discard_tests {
    use super::*;
    use std::fs;
    use std::path::{Path, PathBuf};

    fn sh(dir: &Path, args: &[&str]) {
        let base = [
            "-c",
            "user.name=t",
            "-c",
            "user.email=t@t",
            "-c",
            "commit.gpgsign=false",
        ];
        let all: Vec<&str> = base.iter().copied().chain(args.iter().copied()).collect();
        git_helpers::git_cmd(dir.to_str().unwrap(), all).unwrap();
    }

    fn out(dir: &Path, args: &[&str]) -> String {
        git_helpers::git_cmd(dir.to_str().unwrap(), args.iter().copied()).unwrap()
    }

    fn repo(name: &str) -> PathBuf {
        let dir =
            std::env::temp_dir().join(format!("godothub-discard-{name}-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();
        sh(&dir, &["init", "-q"]);
        // A global autocrlf on the machine running the tests must not change what is committed or restored.
        sh(&dir, &["config", "core.autocrlf", "false"]);
        dir
    }

    fn commit_file(dir: &Path, file: &str, content: &[u8]) {
        let full = dir.join(file);
        fs::create_dir_all(full.parent().unwrap()).unwrap();
        fs::write(full, content).unwrap();
        sh(dir, &["add", "."]);
        sh(dir, &["commit", "-q", "-m", file]);
    }

    fn status(dir: &Path) -> String {
        out(dir, &["status", "--short", "-uall"])
    }

    fn discard(dir: &Path, files: &[&str]) -> SafeDiscardResult {
        let files: Vec<String> = files.iter().map(|f| f.to_string()).collect();
        discard_safe(dir.to_str().unwrap(), &files, &[]).unwrap()
    }

    fn restore(dir: &Path, id: &str) -> Vec<String> {
        restore_snapshot(dir.to_str().unwrap(), id, &[]).unwrap()
    }

    #[test]
    fn discarding_a_modified_tracked_file_can_be_restored_byte_for_byte() {
        let dir = repo("modified");
        commit_file(&dir, "a.txt", b"one\n");
        fs::write(dir.join("a.txt"), b"two\nthree\n").unwrap();
        let result = discard(&dir, &["a.txt"]);
        assert_eq!(fs::read(dir.join("a.txt")).unwrap(), b"one\n");
        assert_eq!(status(&dir), "");
        assert_eq!(result.discarded, vec!["a.txt"]);
        restore(&dir, &result.snapshot_id);
        assert_eq!(fs::read(dir.join("a.txt")).unwrap(), b"two\nthree\n");
        assert_eq!(status(&dir), " M a.txt");
    }

    #[test]
    fn discarding_an_untracked_file_works_and_restores() {
        let dir = repo("untracked");
        commit_file(&dir, "a.txt", b"one\n");
        fs::write(dir.join("new.txt"), b"fresh").unwrap();
        let result = discard(&dir, &["new.txt"]);
        assert!(!dir.join("new.txt").exists());
        assert_eq!(status(&dir), "");
        restore(&dir, &result.snapshot_id);
        assert_eq!(fs::read(dir.join("new.txt")).unwrap(), b"fresh");
        assert_eq!(status(&dir), "?? new.txt");
    }

    #[test]
    fn the_old_discard_of_an_untracked_file_no_longer_fails() {
        let dir = repo("old-untracked");
        commit_file(&dir, "a.txt", b"one\n");
        fs::write(dir.join("new.txt"), b"fresh").unwrap();
        discard_without_snapshot(dir.to_str().unwrap(), "new.txt").unwrap();
        assert!(!dir.join("new.txt").exists());
        fs::write(dir.join("b.txt"), b"x").unwrap();
        sh(&dir, &["add", "b.txt"]);
        discard_without_snapshot(dir.to_str().unwrap(), "b.txt").unwrap();
        assert!(!dir.join("b.txt").exists());
        assert_eq!(status(&dir), "");
    }

    #[test]
    fn discarding_a_staged_new_file_restores_it_with_its_content_and_staged() {
        let dir = repo("staged-new");
        commit_file(&dir, "a.txt", b"one\n");
        fs::write(dir.join("n.txt"), b"staged content").unwrap();
        sh(&dir, &["add", "n.txt"]);
        fs::write(dir.join("n.txt"), b"staged content, then edited").unwrap();
        let result = discard(&dir, &["n.txt"]);
        assert!(!dir.join("n.txt").exists());
        assert_eq!(status(&dir), "");
        restore(&dir, &result.snapshot_id);
        assert_eq!(
            fs::read(dir.join("n.txt")).unwrap(),
            b"staged content, then edited"
        );
        assert_eq!(status(&dir), "AM n.txt");
        assert_eq!(out(&dir, &["show", ":n.txt"]), "staged content");
    }

    #[test]
    fn discarding_a_rename_restores_both_paths() {
        let dir = repo("rename");
        commit_file(
            &dir,
            "old.txt",
            b"some content that is long enough to be a rename\n",
        );
        sh(&dir, &["mv", "old.txt", "new.txt"]);
        assert_eq!(status(&dir), "R  old.txt -> new.txt");
        let result = discard(&dir, &["new.txt"]);
        assert!(dir.join("old.txt").exists());
        assert!(!dir.join("new.txt").exists());
        assert_eq!(status(&dir), "");
        assert!(result.discarded.contains(&"old.txt".to_string()));
        assert!(result.discarded.contains(&"new.txt".to_string()));
        restore(&dir, &result.snapshot_id);
        assert!(!dir.join("old.txt").exists());
        assert_eq!(
            fs::read(dir.join("new.txt")).unwrap(),
            b"some content that is long enough to be a rename\n"
        );
        assert_eq!(status(&dir), "R  old.txt -> new.txt");
    }

    #[test]
    fn a_binary_file_round_trips() {
        let dir = repo("binary");
        let original: Vec<u8> = (0..=255u8).collect();
        commit_file(&dir, "d.bin", &original);
        let changed: Vec<u8> = (0..=255u8).rev().chain([0, 0, 13, 10, 0xff]).collect();
        fs::write(dir.join("d.bin"), &changed).unwrap();
        fs::write(dir.join("e.bin"), &changed).unwrap();
        let result = discard(&dir, &["d.bin", "e.bin"]);
        assert_eq!(fs::read(dir.join("d.bin")).unwrap(), original);
        assert!(!dir.join("e.bin").exists());
        restore(&dir, &result.snapshot_id);
        assert_eq!(fs::read(dir.join("d.bin")).unwrap(), changed);
        assert_eq!(fs::read(dir.join("e.bin")).unwrap(), changed);
    }

    #[test]
    fn a_nested_untracked_directory_is_removed_with_its_folders_and_restored() {
        let dir = repo("nested");
        commit_file(&dir, "a.txt", b"one\n");
        fs::create_dir_all(dir.join("x/y/z")).unwrap();
        fs::write(dir.join("x/y/z/deep.txt"), b"deep").unwrap();
        fs::write(dir.join("x/top.txt"), b"top").unwrap();
        let result = discard(&dir, &["x"]);
        assert!(!dir.join("x").exists(), "empty folders are cleaned up");
        assert_eq!(result.discarded.len(), 2);
        restore(&dir, &result.snapshot_id);
        assert_eq!(fs::read(dir.join("x/y/z/deep.txt")).unwrap(), b"deep");
        assert_eq!(fs::read(dir.join("x/top.txt")).unwrap(), b"top");
    }

    #[test]
    fn crlf_and_mixed_line_endings_survive_even_with_autocrlf() {
        let dir = repo("crlf");
        sh(&dir, &["config", "core.autocrlf", "true"]);
        commit_file(&dir, "a.txt", b"one\r\ntwo\r\n");
        let mixed: &[u8] = b"one\r\ntwo\nthree\r\n\r\nfour";
        fs::write(dir.join("a.txt"), mixed).unwrap();
        fs::write(dir.join("b.txt"), mixed).unwrap();
        let result = discard(&dir, &[]);
        assert!(!dir.join("b.txt").exists());
        restore(&dir, &result.snapshot_id);
        assert_eq!(fs::read(dir.join("a.txt")).unwrap(), mixed);
        assert_eq!(fs::read(dir.join("b.txt")).unwrap(), mixed);
    }

    #[test]
    fn discard_all_covers_every_kind_at_once() {
        let dir = repo("all");
        commit_file(&dir, "m.txt", b"m\n");
        commit_file(&dir, "gone.txt", b"gone\n");
        fs::write(dir.join("m.txt"), b"m changed\n").unwrap();
        fs::remove_file(dir.join("gone.txt")).unwrap();
        fs::write(dir.join("u.txt"), b"u").unwrap();
        fs::write(dir.join("s.txt"), b"s").unwrap();
        sh(&dir, &["add", "s.txt"]);
        let before = status(&dir);
        let result = discard(&dir, &[]);
        assert_eq!(status(&dir), "");
        assert_eq!(fs::read(dir.join("gone.txt")).unwrap(), b"gone\n");
        restore(&dir, &result.snapshot_id);
        assert_eq!(status(&dir), before);
        assert!(!dir.join("gone.txt").exists());
    }

    #[test]
    fn a_repo_with_no_commits_can_discard_staged_and_untracked_files() {
        let dir = repo("unborn");
        fs::write(dir.join("s.txt"), b"s").unwrap();
        sh(&dir, &["add", "s.txt"]);
        fs::write(dir.join("u.txt"), b"u").unwrap();
        let result = discard(&dir, &[]);
        assert_eq!(status(&dir), "");
        assert!(!dir.join("s.txt").exists() && !dir.join("u.txt").exists());
        restore(&dir, &result.snapshot_id);
        assert_eq!(status(&dir), "A  s.txt\n?? u.txt");
    }

    #[test]
    fn a_clean_tree_discards_nothing_and_makes_no_snapshot() {
        let dir = repo("clean");
        commit_file(&dir, "a.txt", b"one\n");
        let result = discard(&dir, &[]);
        assert_eq!(result.snapshot_id, "");
        assert!(result.discarded.is_empty());
        assert_eq!(snapshot_before(dir.to_str().unwrap(), "x").unwrap(), None);
        assert!(list_snapshots(dir.to_str().unwrap(), &[])
            .unwrap()
            .is_empty());
    }

    #[test]
    fn snapshotting_leaves_the_real_index_and_files_alone() {
        let dir = repo("untouched");
        commit_file(&dir, "a.txt", b"one\n");
        fs::write(dir.join("a.txt"), b"staged\n").unwrap();
        sh(&dir, &["add", "a.txt"]);
        fs::write(dir.join("a.txt"), b"unstaged on top\n").unwrap();
        fs::write(dir.join("u.txt"), b"u").unwrap();
        let before = (
            status(&dir),
            out(&dir, &["diff", "--cached"]),
            out(&dir, &["ls-files", "-s"]),
        );
        let id = snapshot_before(dir.to_str().unwrap(), "test")
            .unwrap()
            .unwrap();
        let after = (
            status(&dir),
            out(&dir, &["diff", "--cached"]),
            out(&dir, &["ls-files", "-s"]),
        );
        assert_eq!(before, after);
        assert_eq!(fs::read(dir.join("a.txt")).unwrap(), b"unstaged on top\n");
        assert!(out(&dir, &["for-each-ref", "refs/godothub/discard/"]).contains(&id));
        assert_eq!(out(&dir, &["stash", "list"]), "", "never in the stash list");
        let leftovers = fs::read_dir(dir.join(".git"))
            .unwrap()
            .filter_map(|e| e.ok())
            .filter(|e| {
                e.file_name()
                    .to_string_lossy()
                    .contains("godothub-snapshot")
            })
            .count();
        assert_eq!(leftovers, 0, "temporary index files are removed");
    }

    #[test]
    fn restore_brings_back_the_staged_and_unstaged_state_of_a_tracked_file() {
        let dir = repo("both-states");
        commit_file(&dir, "a.txt", b"one\n");
        fs::write(dir.join("a.txt"), b"staged\n").unwrap();
        sh(&dir, &["add", "a.txt"]);
        fs::write(dir.join("a.txt"), b"unstaged on top\n").unwrap();
        let result = discard(&dir, &["a.txt"]);
        assert_eq!(status(&dir), "");
        restore(&dir, &result.snapshot_id);
        assert_eq!(status(&dir), "MM a.txt");
        assert_eq!(out(&dir, &["show", ":a.txt"]), "staged");
        assert_eq!(fs::read(dir.join("a.txt")).unwrap(), b"unstaged on top\n");
    }

    #[test]
    fn restoring_saves_what_it_overwrites_first() {
        let dir = repo("restore-safe");
        commit_file(&dir, "a.txt", b"one\n");
        fs::write(dir.join("a.txt"), b"first edit\n").unwrap();
        let result = discard(&dir, &["a.txt"]);
        fs::write(dir.join("a.txt"), b"second edit\n").unwrap();
        restore(&dir, &result.snapshot_id);
        assert_eq!(fs::read(dir.join("a.txt")).unwrap(), b"first edit\n");
        let snaps = list_snapshots(dir.to_str().unwrap(), &[]).unwrap();
        assert_eq!(snaps.len(), 2);
        let newest = &snaps[0];
        restore(&dir, &newest.id);
        assert_eq!(fs::read(dir.join("a.txt")).unwrap(), b"second edit\n");
    }

    #[test]
    fn snapshots_are_listed_newest_first_with_label_and_count() {
        let dir = repo("list");
        commit_file(&dir, "a.txt", b"one\n");
        fs::write(dir.join("a.txt"), b"x").unwrap();
        fs::write(dir.join("b.txt"), b"y").unwrap();
        let first = discard(&dir, &[]);
        fs::write(dir.join("c.txt"), b"z").unwrap();
        let second = discard(&dir, &["c.txt"]);
        assert_ne!(
            first.snapshot_id, second.snapshot_id,
            "same-second ids are made unique"
        );
        let snaps = list_snapshots(dir.to_str().unwrap(), &[]).unwrap();
        assert_eq!(snaps.len(), 2);
        assert_eq!(snaps[0].id, second.snapshot_id);
        assert_eq!(snaps[0].file_count, 1);
        assert_eq!(snaps[1].file_count, 2);
        assert!(snaps[1].label.contains("all"));
    }

    #[test]
    fn pruning_removes_snapshots_older_than_14_days_and_keeps_the_newest_50() {
        let dir = repo("prune");
        commit_file(&dir, "a.txt", b"one\n");
        fs::write(dir.join("a.txt"), b"x").unwrap();
        let fresh = discard(&dir, &[]);
        let commit = out(
            &dir,
            &[
                "rev-parse",
                &format!("{SNAPSHOT_PREFIX}{}", fresh.snapshot_id),
            ],
        );
        let ctx = repo_ctx(dir.to_str().unwrap(), &[]).unwrap();
        let now = now_secs();
        let day = 24 * 60 * 60;
        for (i, age) in [15 * day, 20 * day, 14 * day - 60].iter().enumerate() {
            let name = format!("{SNAPSHOT_PREFIX}{}-{i}", now - age);
            sh(&dir, &["update-ref", &name, &commit]);
        }
        assert_eq!(list_snapshot_refs(&ctx, &[]).unwrap().len(), 4);
        assert_eq!(prune_at(&ctx, now, &[]).unwrap(), 2);
        let left = list_snapshot_refs(&ctx, &[]).unwrap();
        assert_eq!(left.len(), 2);
        assert!(left.iter().any(|r| r.id == fresh.snapshot_id));
        for i in 0..60 {
            let name = format!("{SNAPSHOT_PREFIX}{}-{}", now - 100 - i, 100 + i);
            sh(&dir, &["update-ref", &name, &commit]);
        }
        assert_eq!(prune_at(&ctx, now, &[]).unwrap(), 12);
        let left = list_snapshot_refs(&ctx, &[]).unwrap();
        assert_eq!(left.len(), 50);
        assert!(
            left.iter().any(|r| r.id == fresh.snapshot_id),
            "the newest survives the cap"
        );
    }

    #[test]
    fn a_project_inside_a_bigger_repo_discards_only_its_own_files() {
        let dir = repo("nested-project");
        commit_file(&dir, "proj/a.txt", b"one\n");
        commit_file(&dir, "other/b.txt", b"two\n");
        fs::write(dir.join("proj/a.txt"), b"changed").unwrap();
        fs::write(dir.join("proj/new.txt"), b"new").unwrap();
        fs::write(dir.join("other/b.txt"), b"changed").unwrap();
        let project = dir.join("proj");
        let result = discard_safe(project.to_str().unwrap(), &[], &[]).unwrap();
        let mut names = result.discarded.clone();
        names.sort();
        assert_eq!(names, vec!["a.txt", "new.txt"]);
        assert_eq!(fs::read(dir.join("other/b.txt")).unwrap(), b"changed");
        assert_eq!(fs::read(dir.join("proj/a.txt")).unwrap(), b"one\n");
        assert!(dir.join("proj").exists());
        let restored =
            restore_snapshot(project.to_str().unwrap(), &result.snapshot_id, &[]).unwrap();
        assert!(restored.contains(&"new.txt".to_string()));
        assert_eq!(fs::read(dir.join("proj/new.txt")).unwrap(), b"new");
    }

    #[test]
    fn files_with_unusual_names_are_saved_and_restored() {
        let dir = repo("names");
        commit_file(&dir, "a.txt", b"one\n");
        let names = ["with space.txt", "quote'd.txt", "\u{fc}n\u{ef}.txt"];
        for name in names {
            fs::write(dir.join(name), name.as_bytes()).unwrap();
        }
        let result = discard(&dir, &[]);
        assert_eq!(status(&dir), "");
        restore(&dir, &result.snapshot_id);
        for name in names {
            assert_eq!(fs::read(dir.join(name)).unwrap(), name.as_bytes());
        }
    }

    #[test]
    fn a_conflicted_file_refuses_the_discard_and_changes_nothing() {
        let dir = repo("conflict");
        commit_file(&dir, "a.txt", b"base\n");
        sh(&dir, &["checkout", "-q", "-b", "side"]);
        commit_file(&dir, "a.txt", b"side\n");
        sh(&dir, &["checkout", "-q", "-"]);
        commit_file(&dir, "a.txt", b"main\n");
        // A CI machine has no global identity, and without one git fails before it reaches the conflict.
        let merge = git_helpers::git_command()
            .args(["-c", "user.name=t", "-c", "user.email=t@t", "merge", "side"])
            .current_dir(&dir)
            .output()
            .unwrap();
        assert!(!merge.status.success());
        assert!(
            String::from_utf8_lossy(&merge.stdout).contains("CONFLICT"),
            "the merge must stop on a conflict"
        );
        let err = discard_safe(dir.to_str().unwrap(), &[], &[]).unwrap_err();
        assert!(err.contains("a.txt"));
        assert!(list_snapshots(dir.to_str().unwrap(), &[])
            .unwrap()
            .is_empty());
    }

    #[test]
    fn restore_rejects_ids_that_are_not_snapshot_ids() {
        let dir = repo("bad-id");
        commit_file(&dir, "a.txt", b"one\n");
        for id in ["", "../heads/main", "1;rm", "99999"] {
            assert!(
                restore_snapshot(dir.to_str().unwrap(), id, &[]).is_err(),
                "{id:?}"
            );
        }
    }

    #[test]
    fn discard_is_language_independent() {
        let dir = repo("lang");
        commit_file(&dir, "a.txt", b"one\n");
        fs::write(dir.join("a.txt"), b"x").unwrap();
        fs::write(dir.join("u.txt"), b"y").unwrap();
        let env = [("LANGUAGE", "fr"), ("LANG", "fr_FR.UTF-8")];
        let result = discard_safe(dir.to_str().unwrap(), &[], &env).unwrap();
        assert_eq!(status(&dir), "");
        restore_snapshot(dir.to_str().unwrap(), &result.snapshot_id, &env).unwrap();
        assert_eq!(status(&dir), " M a.txt\n?? u.txt");
    }

    #[test]
    fn snapshots_never_appear_in_the_commit_log() {
        let dir = repo("log");
        commit_file(&dir, "a.txt", b"one\n");
        fs::write(dir.join("a.txt"), b"two\n").unwrap();
        fs::write(dir.join("u.txt"), b"y").unwrap();
        discard(&dir, &[]);
        assert!(out(&dir, &["for-each-ref", "refs/godothub/"]).contains("refs/godothub/discard/"));
        let entries = crate::git::log_entries(dir.to_str().unwrap()).unwrap();
        assert_eq!(entries.len(), 1);
        assert_eq!(entries[0].message, "a.txt");
        let commits = crate::todo_sync::git_log(dir.to_str().unwrap(), true, 100).unwrap();
        assert_eq!(commits.len(), 1);
    }

    #[test]
    fn a_staged_delete_with_the_file_back_as_untracked_is_one_entry() {
        let dir = repo("d-untracked");
        commit_file(&dir, "a.txt", b"one\n");
        sh(&dir, &["rm", "--cached", "-q", "a.txt"]);
        assert_eq!(status(&dir), "D  a.txt\n?? a.txt");
        let result = discard(&dir, &["a.txt"]);
        assert_eq!(result.discarded, vec!["a.txt"]);
        assert_eq!(fs::read(dir.join("a.txt")).unwrap(), b"one\n");
        assert_eq!(status(&dir), "");
        restore(&dir, &result.snapshot_id);
        assert_eq!(fs::read(dir.join("a.txt")).unwrap(), b"one\n");
        assert_eq!(status(&dir), "D  a.txt\n?? a.txt");
    }

    fn dir_symlink(link: &Path, target: &Path) -> bool {
        #[cfg(unix)]
        return std::os::unix::fs::symlink(target, link).is_ok();
        #[cfg(windows)]
        return std::os::windows::fs::symlink_dir(target, link).is_ok();
        #[allow(unreachable_code)]
        false
    }

    #[test]
    fn a_symlink_to_a_directory_is_handled_as_a_symlink_and_not_followed() {
        let dir = repo("dirlink");
        commit_file(&dir, "a.txt", b"one\n");
        fs::create_dir_all(dir.join("real")).unwrap();
        fs::write(dir.join("real/keep.txt"), b"keep").unwrap();
        // Creating symlinks needs a privilege on Windows; without it there is nothing to test.
        if !dir_symlink(&dir.join("link"), &dir.join("real")) {
            return;
        }
        let ctx = repo_ctx(dir.to_str().unwrap(), &[]).unwrap();
        let entry = StatusEntry {
            x: '?',
            y: '?',
            path: "link".into(),
            orig: None,
        };
        assert!(!is_directory(&ctx, &entry));
        assert_eq!(
            remove_with_empty_parents(dir.to_str().unwrap(), "link"),
            Ok(true)
        );
        assert!(fs::symlink_metadata(dir.join("link")).is_err());
        assert_eq!(fs::read(dir.join("real/keep.txt")).unwrap(), b"keep");
    }

    #[test]
    fn removing_never_deletes_a_folder_or_reports_it_as_removed() {
        let dir = repo("not-regular");
        fs::create_dir_all(dir.join("sub")).unwrap();
        fs::write(dir.join("sub/f.txt"), b"x").unwrap();
        assert_eq!(
            remove_with_empty_parents(dir.to_str().unwrap(), "sub"),
            Ok(false)
        );
        assert_eq!(fs::read(dir.join("sub/f.txt")).unwrap(), b"x");
        assert_eq!(
            remove_with_empty_parents(dir.to_str().unwrap(), "missing.txt"),
            Ok(true)
        );
    }

    #[cfg(windows)]
    #[test]
    fn a_file_that_cannot_be_removed_is_an_error_naming_the_snapshot_not_a_discard() {
        use std::os::windows::fs::OpenOptionsExt;
        let dir = repo("locked");
        commit_file(&dir, "a.txt", b"one\n");
        fs::write(dir.join("a.txt"), b"two\n").unwrap();
        fs::write(dir.join("locked.txt"), b"y").unwrap();
        // Share mode 1 (read): others can read the file (so it is snapshotted) but not delete it while the handle lives.
        let _hold = fs::OpenOptions::new()
            .read(true)
            .share_mode(1)
            .open(dir.join("locked.txt"))
            .unwrap();
        let err = discard_safe(dir.to_str().unwrap(), &[], &[]).unwrap_err();
        assert!(err.contains("locked.txt"), "{err}");
        let id = err
            .split("snapshot ")
            .nth(1)
            .and_then(|r| r.split(' ').next())
            .unwrap()
            .to_string();
        assert!(valid_snapshot_id(&id), "{err}");
    }

    #[test]
    fn restore_only_accepts_paths_inside_the_work_tree() {
        for bad in [
            "",
            "../x",
            "a/../../x",
            "/etc/passwd",
            "\\x",
            "C:/x",
            ".git/config",
            "sub/.git/hooks/pre-commit",
            ".GIT/config",
            ".git./config",
            "git~1/config",
            "a//b",
            "./a",
        ] {
            assert!(!safe_relative_path(bad), "{bad:?} should be refused");
        }
        for good in [
            "a.txt",
            "dir/sub/file.gd",
            ".gitignore",
            "my .gitmodules",
            "dé/ü.txt",
        ] {
            assert!(safe_relative_path(good), "{good:?} should be allowed");
        }
    }
}

#[cfg(test)]
mod merge_tag_remote_tests {
    use super::*;
    use std::fs;
    use std::path::{Path, PathBuf};

    const ENV: [(&str, &str); 4] = [
        ("GIT_COMMITTER_NAME", "t"),
        ("GIT_COMMITTER_EMAIL", "t@t"),
        ("GIT_AUTHOR_NAME", "t"),
        ("GIT_AUTHOR_EMAIL", "t@t"),
    ];

    fn sh(dir: &Path, args: &[&str]) {
        let base = [
            "-c",
            "user.name=t",
            "-c",
            "user.email=t@t",
            "-c",
            "commit.gpgsign=false",
            "-c",
            "core.autocrlf=false",
        ];
        let all: Vec<&str> = base.iter().copied().chain(args.iter().copied()).collect();
        git_helpers::git_cmd(dir.to_str().unwrap(), all).unwrap();
    }

    fn out(dir: &Path, args: &[&str]) -> String {
        git_helpers::git_cmd(dir.to_str().unwrap(), args.iter().copied()).unwrap()
    }

    fn repo(name: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("godothub-mtr-{name}-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();
        sh(&dir, &["init", "-q"]);
        dir
    }

    fn commit(dir: &Path, file: &str, body: &str) {
        fs::write(dir.join(file), body).unwrap();
        sh(dir, &["add", "."]);
        sh(dir, &["commit", "-q", "-m", file]);
    }

    fn current(dir: &Path) -> String {
        out(dir, &["rev-parse", "--abbrev-ref", "HEAD"])
    }

    fn p(dir: &Path) -> &str {
        dir.to_str().unwrap()
    }

    /// `base` commit, a `side` branch with side.txt, and the original branch moved on with main.txt.
    fn diverged(name: &str) -> PathBuf {
        let dir = repo(name);
        commit(&dir, "base.txt", "base");
        let main = current(&dir);
        sh(&dir, &["checkout", "-q", "-b", "side"]);
        commit(&dir, "side.txt", "side");
        sh(&dir, &["checkout", "-q", &main]);
        commit(&dir, "main.txt", "main");
        dir
    }

    /// `base`, then `side` ahead of the original branch.
    fn side_ahead(name: &str) -> PathBuf {
        let dir = repo(name);
        commit(&dir, "base.txt", "base");
        let main = current(&dir);
        sh(&dir, &["checkout", "-q", "-b", "side"]);
        commit(&dir, "side.txt", "side");
        sh(&dir, &["checkout", "-q", &main]);
        dir
    }

    fn conflicting(name: &str) -> PathBuf {
        let dir = repo(name);
        commit(&dir, "a.txt", "base\n");
        let main = current(&dir);
        sh(&dir, &["checkout", "-q", "-b", "side"]);
        commit(&dir, "a.txt", "side\n");
        sh(&dir, &["checkout", "-q", &main]);
        commit(&dir, "a.txt", "main\n");
        dir
    }

    #[test]
    fn merge_fast_forwards_when_possible() {
        let dir = side_ahead("ff");
        let result = merge_branch(p(&dir), "side", MergeStrategy::Ff, &ENV).unwrap();
        let parents = out(&dir, &["log", "-1", "--format=%p"]);
        let exists = dir.join("side.txt").exists();
        let again = merge_branch(p(&dir), "side", MergeStrategy::Ff, &ENV).unwrap();
        let _ = fs::remove_dir_all(&dir);
        assert_eq!(result.state, MergeState::Clean);
        assert!(!parents.contains(' '), "fast-forward makes no merge commit");
        assert!(exists);
        assert_eq!(again.state, MergeState::UpToDate);
    }

    #[test]
    fn ff_falls_back_to_a_merge_commit_when_branches_diverged() {
        let dir = diverged("ffdiv");
        let result = merge_branch(p(&dir), "side", MergeStrategy::Ff, &ENV).unwrap();
        let parents = out(&dir, &["log", "-1", "--format=%p"]);
        let _ = fs::remove_dir_all(&dir);
        assert_eq!(result.state, MergeState::Clean);
        assert!(parents.contains(' '));
    }

    #[test]
    fn no_ff_creates_a_merge_commit_and_undo_classifies_it_as_a_merge() {
        let dir = side_ahead("noff");
        let result = merge_branch(p(&dir), "side", MergeStrategy::NoFf, &ENV).unwrap();
        let parents = out(&dir, &["log", "-1", "--format=%p"]);
        let entries = read_reflog(p(&dir), 30, &[]).unwrap();
        let _ = fs::remove_dir_all(&dir);
        assert_eq!(result.state, MergeState::Clean);
        assert!(parents.contains(' '));
        assert_eq!(entries[0].action, ReflogAction::Merge);
        assert!(entries[0].reversible, "Undo must offer the merge");
    }

    #[test]
    fn a_fast_forward_merge_is_undoable_too() {
        let dir = side_ahead("ffundo");
        merge_branch(p(&dir), "side", MergeStrategy::Ff, &ENV).unwrap();
        let entries = read_reflog(p(&dir), 30, &[]).unwrap();
        let _ = fs::remove_dir_all(&dir);
        assert_eq!(entries[0].action, ReflogAction::Merge);
        assert!(entries[0].reversible);
    }

    #[test]
    fn squash_stages_the_changes_without_committing() {
        let dir = diverged("squash");
        let before = out(&dir, &["rev-parse", "HEAD"]);
        let result = merge_branch(p(&dir), "side", MergeStrategy::Squash, &ENV).unwrap();
        let after = out(&dir, &["rev-parse", "HEAD"]);
        let status = out(&dir, &["status", "--short"]);
        let merging = operation_in_progress(p(&dir), &[]);
        let _ = fs::remove_dir_all(&dir);
        assert_eq!(result.state, MergeState::Clean);
        assert_eq!(before, after);
        assert_eq!(status, "A  side.txt");
        assert!(!merging);
    }

    #[test]
    fn merge_with_conflicts_reports_the_files_and_leaves_the_repo_merging() {
        let dir = conflicting("conflict");
        let result = merge_branch(p(&dir), "side", MergeStrategy::Ff, &ENV).unwrap();
        let merging = operation_in_progress(p(&dir), &[]);
        let merge_head = rev_ok(p(&dir), "MERGE_HEAD", &[]);
        let again = merge_branch(p(&dir), "side", MergeStrategy::Ff, &ENV);
        let _ = fs::remove_dir_all(&dir);
        assert_eq!(result.state, MergeState::Conflicts);
        assert_eq!(result.conflicts, vec!["a.txt".to_string()]);
        assert!(merging && merge_head);
        assert!(
            again.unwrap_err().contains("in progress"),
            "a second merge is refused while one is open"
        );
    }

    #[test]
    fn a_squash_with_conflicts_is_rolled_back_and_keeps_unrelated_local_edits() {
        let dir = conflicting("squashconflict");
        fs::write(dir.join("local.txt"), "mine").unwrap();
        let before = out(&dir, &["rev-parse", "HEAD"]);
        let result = merge_branch(p(&dir), "side", MergeStrategy::Squash, &ENV).unwrap();
        let after = out(&dir, &["rev-parse", "HEAD"]);
        let status = out(&dir, &["status", "--short"]);
        let content = fs::read_to_string(dir.join("a.txt")).unwrap();
        let local = fs::read_to_string(dir.join("local.txt")).unwrap();
        let _ = fs::remove_dir_all(&dir);
        assert_eq!(result.state, MergeState::Conflicts);
        assert_eq!(result.conflicts, vec!["a.txt".to_string()]);
        assert_eq!(before, after);
        assert_eq!(
            status, "?? local.txt",
            "no conflict markers or staged squash left behind"
        );
        assert_eq!(content.trim_end(), "main");
        assert_eq!(local, "mine");
    }

    #[test]
    fn merge_on_a_dirty_tree_that_overlaps_is_refused_and_nothing_changes() {
        let dir = repo("dirty");
        commit(&dir, "a.txt", "base\n");
        let main = current(&dir);
        sh(&dir, &["checkout", "-q", "-b", "side"]);
        commit(&dir, "a.txt", "side\n");
        sh(&dir, &["checkout", "-q", &main]);
        fs::write(dir.join("a.txt"), "my edit\n").unwrap();
        let before = out(&dir, &["rev-parse", "HEAD"]);
        let err = merge_branch(p(&dir), "side", MergeStrategy::Ff, &ENV).unwrap_err();
        let after = out(&dir, &["rev-parse", "HEAD"]);
        let content = fs::read_to_string(dir.join("a.txt")).unwrap();
        let merging = operation_in_progress(p(&dir), &[]);
        let _ = fs::remove_dir_all(&dir);
        assert!(err.contains("could not start"), "got {err:?}");
        assert_eq!(before, after);
        assert_eq!(content, "my edit\n");
        assert!(!merging);
    }

    #[test]
    fn merge_with_unrelated_local_edits_works_and_keeps_them() {
        let dir = diverged("dirtyok");
        fs::write(dir.join("base.txt"), "edited").unwrap();
        let result = merge_branch(p(&dir), "side", MergeStrategy::Ff, &ENV).unwrap();
        let content = fs::read_to_string(dir.join("base.txt")).unwrap();
        let _ = fs::remove_dir_all(&dir);
        assert_eq!(result.state, MergeState::Clean);
        assert_eq!(content, "edited");
    }

    #[test]
    fn merge_refuses_bad_input_detached_head_and_empty_repos() {
        let dir = diverged("refuse");
        let missing = merge_branch(p(&dir), "nope", MergeStrategy::Ff, &ENV).unwrap_err();
        let dash = merge_branch(p(&dir), "--abort", MergeStrategy::Ff, &ENV).unwrap_err();
        let blank = merge_branch(p(&dir), "  ", MergeStrategy::Ff, &ENV).unwrap_err();
        sh(&dir, &["checkout", "-q", "--detach"]);
        let detached = merge_branch(p(&dir), "side", MergeStrategy::Ff, &ENV).unwrap_err();
        let empty = repo("refuse-empty");
        let none = merge_branch(p(&empty), "side", MergeStrategy::Ff, &ENV).unwrap_err();
        let not_a_repo = std::env::temp_dir().join("godothub-mtr-nope");
        let missing_dir = merge_branch(p(&not_a_repo), "side", MergeStrategy::Ff, &ENV);
        let _ = fs::remove_dir_all(&dir);
        let _ = fs::remove_dir_all(&empty);
        assert!(missing.contains("no branch"), "got {missing:?}");
        assert!(dash.contains("valid"));
        assert!(blank.contains("valid"));
        assert!(detached.contains("detached"));
        assert!(none.contains("no commits"));
        assert!(missing_dir.is_err());
    }

    #[test]
    fn merge_is_language_independent() {
        let dir = conflicting("lang");
        let mut env = ENV.to_vec();
        env.push(("LANGUAGE", "fr"));
        env.push(("LANG", "fr_FR.UTF-8"));
        let result = merge_branch(p(&dir), "side", MergeStrategy::NoFf, &env).unwrap();
        let _ = fs::remove_dir_all(&dir);
        assert_eq!(result.state, MergeState::Conflicts);
    }

    fn env_on(day: &str) -> Vec<(String, String)> {
        let mut env: Vec<(String, String)> = ENV
            .iter()
            .map(|(k, v)| (k.to_string(), v.to_string()))
            .collect();
        env.push(("GIT_COMMITTER_DATE".into(), format!("{day}T12:00:00Z")));
        env.push(("GIT_AUTHOR_DATE".into(), format!("{day}T12:00:00Z")));
        env
    }

    #[test]
    fn tag_create_list_delete_round_trip_with_an_annotated_message() {
        let dir = repo("tags");
        commit(&dir, "one.txt", "1");
        let first = out(&dir, &["rev-parse", "HEAD"]);
        commit(&dir, "two.txt", "2");
        let second = out(&dir, &["rev-parse", "HEAD"]);
        let e1 = env_on("2090-01-01");
        let r1: Vec<(&str, &str)> = e1.iter().map(|(k, v)| (k.as_str(), v.as_str())).collect();
        create_tag(p(&dir), "v1", &first, None, &r1).unwrap();
        let e2 = env_on("2099-01-01");
        let r2: Vec<(&str, &str)> = e2.iter().map(|(k, v)| (k.as_str(), v.as_str())).collect();
        create_tag(p(&dir), "v2", "", Some("Second release\n\nnotes"), &r2).unwrap();
        let tags = list_tags(p(&dir), &[]).unwrap();
        let dup = create_tag(p(&dir), "v1", "", None, &ENV).unwrap_err();
        delete_tag(p(&dir), "v1", &[]).unwrap();
        let after = list_tags(p(&dir), &[]).unwrap();
        let gone = delete_tag(p(&dir), "v1", &[]).unwrap_err();
        let _ = fs::remove_dir_all(&dir);
        assert_eq!(tags.len(), 2);
        assert_eq!(tags[0].name, "v2", "newest first");
        assert!(tags[0].annotated);
        assert_eq!(tags[0].message, "Second release\n\nnotes");
        assert_eq!(tags[0].target, second, "the commit, not the tag object");
        assert_eq!(tags[1].name, "v1");
        assert!(!tags[1].annotated);
        assert_eq!(tags[1].message, "");
        assert_eq!(tags[1].target, first);
        assert!(tags[0].timestamp > tags[1].timestamp);
        assert!(dup.contains("already exists"));
        assert_eq!(after.len(), 1);
        assert!(gone.contains("no tag"));
    }

    #[test]
    fn tag_names_and_targets_are_validated() {
        let dir = repo("tagbad");
        commit(&dir, "one.txt", "1");
        let results = [
            create_tag(p(&dir), "", "", None, &ENV),
            create_tag(p(&dir), "-f", "", None, &ENV),
            create_tag(p(&dir), "a b", "", None, &ENV),
            create_tag(p(&dir), "a..b", "", None, &ENV),
            create_tag(p(&dir), "ok", "nope", None, &ENV),
            create_tag(p(&dir), "ok", "--all", None, &ENV),
        ];
        let tags = list_tags(p(&dir), &[]).unwrap();
        let empty = repo("tagbad-empty");
        let unborn = create_tag(p(&empty), "v1", "", None, &ENV);
        let _ = fs::remove_dir_all(&dir);
        let _ = fs::remove_dir_all(&empty);
        for r in results {
            assert!(r.is_err());
        }
        assert!(tags.is_empty());
        assert!(unborn.is_err());
    }

    fn with_remote(name: &str) -> (PathBuf, PathBuf) {
        let root = std::env::temp_dir().join(format!("godothub-mtr-{name}-{}", std::process::id()));
        let _ = fs::remove_dir_all(&root);
        fs::create_dir_all(&root).unwrap();
        let remote = root.join("remote.git");
        let work = root.join("work");
        sh(&root, &["init", "-q", "--bare", remote.to_str().unwrap()]);
        sh(
            &root,
            &[
                "clone",
                "-q",
                remote.to_str().unwrap(),
                work.to_str().unwrap(),
            ],
        );
        commit(&work, "one.txt", "1");
        (root, work)
    }

    #[test]
    fn a_tag_can_be_pushed_and_deleted_on_the_remote() {
        let (root, work) = with_remote("pushtag");
        let remote = root.join("remote.git");
        create_tag(p(&work), "v1", "", Some("rel"), &ENV).unwrap();
        push_tag(p(&work), "origin", "v1", &[]).unwrap();
        let there = out(&remote, &["tag", "--list"]);
        let missing_remote = push_tag(p(&work), "nope", "v1", &[]).unwrap_err();
        let missing_tag = push_tag(p(&work), "origin", "zzz", &[]).unwrap_err();
        delete_remote_tag(p(&work), "origin", "v1", &[]).unwrap();
        let after = out(&remote, &["tag", "--list"]);
        let local = list_tags(p(&work), &[]).unwrap();
        let _ = fs::remove_dir_all(&root);
        assert_eq!(there, "v1");
        assert!(missing_remote.contains("no remote"));
        assert!(missing_tag.contains("no tag"));
        assert_eq!(after, "");
        assert_eq!(local.len(), 1, "the local tag survives a remote delete");
    }

    #[test]
    fn pushing_a_tag_never_overwrites_a_different_remote_tag() {
        let (root, work) = with_remote("pushclash");
        let remote = root.join("remote.git");
        create_tag(p(&work), "v1", "", None, &ENV).unwrap();
        push_tag(p(&work), "origin", "v1", &[]).unwrap();
        commit(&work, "two.txt", "2");
        sh(&work, &["tag", "-f", "v1"]);
        let err = push_tag(p(&work), "origin", "v1", &[]);
        let remote_target = out(&remote, &["rev-parse", "v1"]);
        let first = out(&work, &["rev-parse", "HEAD~1"]);
        let _ = fs::remove_dir_all(&root);
        assert!(err.is_err());
        assert_eq!(remote_target, first);
    }

    #[test]
    fn remote_add_rejects_a_duplicate_name_and_an_invalid_url() {
        let dir = repo("remoteadd");
        remote_add(p(&dir), "origin", "https://example.com/a/b.git", &[]).unwrap();
        let dup = remote_add(p(&dir), "origin", "https://example.com/c.git", &[]).unwrap_err();
        for url in [
            "",
            "not a url",
            "plainword",
            "-oProxyCommand=evil",
            "ext::sh -c evil",
            "ext::sh%20evil",
            "ftp://",
            "gopher://example.com/x",
            "https://",
            " https://example.com/x.git",
            "C",
        ] {
            let result = remote_add(p(&dir), "other", url, &[]);
            assert!(result.is_err(), "{url:?} should be rejected");
        }
        for (i, url) in [
            "https://example.com/x.git",
            "git@github.com:me/repo.git",
            "ssh://git@host:2222/me/repo.git",
            "host.example:path/repo",
            "file:///tmp/repo.git",
        ]
        .iter()
        .enumerate()
        {
            remote_add(p(&dir), &format!("r{i}"), url, &[])
                .unwrap_or_else(|e| panic!("{url:?}: {e}"));
        }
        let details = remote_details(p(&dir), &[]).unwrap();
        let _ = fs::remove_dir_all(&dir);
        assert!(dup.contains("already exists"));
        assert_eq!(details[0].name, "origin");
        assert_eq!(details[0].url, "https://example.com/a/b.git");
        assert_eq!(details.len(), 6);
    }

    #[test]
    fn remote_names_with_spaces_or_a_leading_dash_are_rejected() {
        let dir = repo("remotename");
        let url = "https://example.com/x.git";
        for name in [
            "",
            " ",
            "my remote",
            "-origin",
            "a:b",
            "a..b",
            " origin",
            "origin ",
            "a~b",
        ] {
            assert!(
                remote_add(p(&dir), name, url, &[]).is_err(),
                "{name:?} should be rejected"
            );
        }
        remote_add(p(&dir), "good-name_1.x", url, &[]).unwrap();
        let rename_bad = remote_rename(p(&dir), "good-name_1.x", "bad name", &[]);
        let _ = fs::remove_dir_all(&dir);
        assert!(rename_bad.is_err());
    }

    #[test]
    fn remotes_can_be_renamed_re_pointed_and_removed() {
        let dir = repo("remoteedit");
        remote_add(p(&dir), "origin", "https://example.com/a.git", &[]).unwrap();
        remote_add(p(&dir), "backup", "https://example.com/b.git", &[]).unwrap();
        let clash = remote_rename(p(&dir), "backup", "origin", &[]).unwrap_err();
        let missing = remote_rename(p(&dir), "ghost", "x", &[]).unwrap_err();
        remote_rename(p(&dir), "backup", "mirror", &[]).unwrap();
        remote_set_url(p(&dir), "mirror", "git@example.com:me/b.git", &[]).unwrap();
        let bad_url = remote_set_url(p(&dir), "mirror", "no spaces allowed", &[]);
        let missing_url = remote_set_url(p(&dir), "ghost", "https://example.com/x.git", &[]);
        let details = remote_details(p(&dir), &[]).unwrap();
        remote_remove(p(&dir), "mirror", &[]).unwrap();
        let gone = remote_remove(p(&dir), "mirror", &[]).unwrap_err();
        let after = remote_details(p(&dir), &[]).unwrap();
        let _ = fs::remove_dir_all(&dir);
        assert!(clash.contains("already exists"));
        assert!(missing.contains("no remote"));
        assert!(bad_url.is_err() && missing_url.is_err());
        assert_eq!(
            details.iter().find(|r| r.name == "mirror").unwrap().url,
            "git@example.com:me/b.git"
        );
        assert!(gone.contains("no remote"));
        assert_eq!(after.len(), 1);
        assert_eq!(after[0].name, "origin");
    }
}

#[cfg(test)]
#[path = "git_ops_reset_tests.rs"]
mod reset_pick_ignore_tests;

#[cfg(test)]
#[path = "git_ops_fix1_tests.rs"]
mod fix1_tests;

#[cfg(test)]
#[path = "git_ops_patch_tests.rs"]
mod patch_tests;

#[cfg(test)]
#[path = "git_ops_hardening_tests.rs"]
mod fix2_tests;
