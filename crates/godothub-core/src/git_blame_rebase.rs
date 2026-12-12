//! Blame, rebase and the ref labels for the commit graph.
//!
//! Like `git_ops`, every call runs git with `LC_ALL=C` and `GIT_TERMINAL_PROMPT=0` and reads machine formats and exit
//! codes, never translated text. A rebase is the non-interactive kind (`git rebase <onto>`); its half-done state is
//! reported by `git_ops::git_operation_state` (`Rebasing`), continued and aborted through the same operation API, and
//! `git_rebase_continue` / `git_rebase_skip` / `git_rebase_abort` here are the rebase-specific entry points.

use crate::git_helpers;
use crate::git_ops::{
    bad_name, failure, git_env, has_head, head_hash, is_repo, literal_env, operation_in_progress, operation_state,
    resolve_commit, sequence_env, unmerged_files, MergeResult, MergeState, OperationState,
};
use serde::{Deserialize, Serialize};
use std::collections::HashMap;

const NOT_A_REPO: &str = "Not a git repository";
const IN_PROGRESS_MESSAGE: &str =
    "A merge, cherry-pick, revert or rebase is in progress. Finish or abort it first.";
const DIRTY_MESSAGE: &str =
    "You have uncommitted changes. Commit or stash them first, or rebase with auto-stash.";
const NO_REBASE: &str = "No rebase is in progress.";
/// Godot version snapshots (`version_snapshot.rs`) are tags in this namespace; they would only clutter the graph.
const HIDDEN_TAG_PREFIX: &str = "refs/tags/godothub/";

// ---------------------------------------------------------------------------------------------------------------
// Blame
// ---------------------------------------------------------------------------------------------------------------

/// A run of consecutive lines that were last changed by the same commit.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct BlameRange {
    /// 1-based first line.
    pub start: u32,
    pub count: u32,
    /// The full commit hash. Empty for lines that are not committed yet.
    pub hash: String,
    /// Empty for lines that are not committed yet.
    pub author: String,
    /// Unix seconds (author time). 0 for lines that are not committed yet.
    pub time: i64,
    /// The commit's subject line. Empty for lines that are not committed yet.
    pub summary: String,
    /// The lines are in the working tree and not committed (the other text fields are empty).
    pub uncommitted: bool,
    /// The commit is the root of the blamed history (it has no parent to look further into).
    pub boundary: bool,
}

#[derive(Default)]
struct CommitMeta {
    author: String,
    time: i64,
    summary: String,
    boundary: bool,
}

fn is_hash_token(token: &str) -> bool {
    (token.len() == 40 || token.len() == 64) && token.bytes().all(|b| b.is_ascii_hexdigit())
}

/// Parses `git blame --porcelain`. Every source line has a header `<hash> <orig-line> <final-line> [<group-size>]`,
/// then (the first time a commit shows up) its metadata, then the line's text after a tab. Adjacent lines from the
/// same commit are merged into one range.
pub(crate) fn parse_blame(text: &str) -> Vec<BlameRange> {
    let mut metas: HashMap<String, CommitMeta> = HashMap::new();
    let mut lines: Vec<(u32, String)> = Vec::new();
    let mut current: Option<(String, u32)> = None;
    for raw in text.split('\n') {
        if raw.starts_with('\t') {
            if let Some((hash, final_line)) = current.take() {
                lines.push((final_line, hash));
            }
            continue;
        }
        let line = raw.strip_suffix('\r').unwrap_or(raw);
        let mut parts = line.split(' ');
        let first = parts.next().unwrap_or("");
        if is_hash_token(first) {
            let orig = parts.next().and_then(|v| v.parse::<u32>().ok());
            let fin = parts.next().and_then(|v| v.parse::<u32>().ok());
            if let (Some(_), Some(fin)) = (orig, fin) {
                metas.entry(first.to_string()).or_default();
                current = Some((first.to_string(), fin));
                continue;
            }
        }
        let Some((hash, _)) = &current else { continue };
        let Some(meta) = metas.get_mut(hash) else { continue };
        if let Some(v) = line.strip_prefix("author ") {
            meta.author = v.to_string();
        } else if let Some(v) = line.strip_prefix("author-time ") {
            meta.time = v.trim().parse().unwrap_or(0);
        } else if let Some(v) = line.strip_prefix("summary ") {
            meta.summary = v.to_string();
        } else if line == "boundary" {
            meta.boundary = true;
        }
    }
    lines.sort_by_key(|(n, _)| *n);
    let mut out: Vec<BlameRange> = Vec::new();
    for (n, hash) in lines {
        let uncommitted = hash.bytes().all(|b| b == b'0');
        if let Some(last) = out.last_mut() {
            let same = if uncommitted { last.uncommitted } else { last.hash == hash };
            if same && last.start + last.count == n {
                last.count += 1;
                continue;
            }
        }
        let meta = metas.get(&hash);
        out.push(BlameRange {
            start: n,
            count: 1,
            hash: if uncommitted { String::new() } else { hash },
            author: if uncommitted { String::new() } else { meta.map(|m| m.author.clone()).unwrap_or_default() },
            time: if uncommitted { 0 } else { meta.map(|m| m.time).unwrap_or(0) },
            summary: if uncommitted { String::new() } else { meta.map(|m| m.summary.clone()).unwrap_or_default() },
            uncommitted,
            boundary: !uncommitted && meta.is_some_and(|m| m.boundary),
        });
    }
    out
}

pub(crate) fn blame_file(path: &str, file: &str, rev: &str, env: &[(&str, &str)]) -> Result<Vec<BlameRange>, String> {
    if !is_repo(path, env) {
        return Err(NOT_A_REPO.into());
    }
    if file.trim().is_empty() || file.contains('\0') {
        return Err("Pick a file to blame.".into());
    }
    let rev = rev.trim();
    let hash = if rev.is_empty() || rev == "WORKTREE" {
        None
    } else {
        if !has_head(path, env) {
            return Err("This repository has no commits yet.".into());
        }
        Some(resolve_commit(path, rev, env)?)
    };
    let mut args = vec!["-c", "core.quotepath=false", "blame", "--porcelain"];
    if let Some(hash) = &hash {
        args.push(hash);
    }
    args.extend(["--", file]);
    let out = git_env(path, &args, &literal_env(env))?;
    if !out.status.success() {
        return Err(failure(&out, "Could not read the blame"));
    }
    Ok(parse_blame(&String::from_utf8_lossy(&out.stdout)))
}

/// Who last changed each line of `file` (relative to the project folder) as of `rev`. An empty `rev` or `WORKTREE`
/// blames the working tree, so lines that are not committed come back with `uncommitted` set.
pub async fn git_blame(path: String, file: String, rev: String) -> Result<Vec<BlameRange>, String> {
    crate::git_ops::blocking(move || blame_file(&path, &file, &rev, &[])).await
}

// ---------------------------------------------------------------------------------------------------------------
// Rebase
// ---------------------------------------------------------------------------------------------------------------

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct RebaseProgress {
    /// 1-based step the rebase is on (the commit that stopped it).
    pub step: u32,
    pub total: u32,
    /// The branch being rebased (empty when HEAD was detached).
    pub branch: String,
}

fn has_tracked_changes(path: &str, env: &[(&str, &str)]) -> Result<bool, String> {
    let out = git_env(path, &["status", "--porcelain=v1", "-uno"], env)?;
    if !out.status.success() {
        return Err(failure(&out, "Couldn't read the status"));
    }
    Ok(!git_helpers::output_stdout(&out).trim().is_empty())
}

/// Turns the outcome of a rebase command into a result. A stop on conflicts leaves the rebase in progress (the banner
/// takes over). A failure that left nothing in progress is an error.
fn settle_rebase(path: &str, out: &std::process::Output, before: &str, what: &str, env: &[(&str, &str)]) -> Result<MergeResult, String> {
    let state = operation_state(path, env)?;
    if state == OperationState::Rebasing {
        let conflicts = unmerged_files(path, env)?;
        if conflicts.is_empty() && !out.status.success() {
            // Stopped for a reason other than conflicts (identity, hook, signing): the rebase stays as it is.
            return Err(failure(out, what));
        }
        return Ok(MergeResult {
            state: MergeState::Conflicts,
            conflicts,
        });
    }
    if !out.status.success() {
        return Err(failure(out, what));
    }
    // An auto-stash that did not apply cleanly leaves conflicts behind even though the rebase itself finished.
    let leftover = unmerged_files(path, env)?;
    if !leftover.is_empty() {
        return Ok(MergeResult {
            state: MergeState::Conflicts,
            conflicts: leftover,
        });
    }
    let moved = head_hash(path, env) != before;
    Ok(MergeResult {
        state: if moved { MergeState::Clean } else { MergeState::UpToDate },
        conflicts: Vec::new(),
    })
}

pub(crate) fn rebase_start(path: &str, onto: &str, autostash: bool, env: &[(&str, &str)]) -> Result<MergeResult, String> {
    if !is_repo(path, env) {
        return Err(NOT_A_REPO.into());
    }
    if !has_head(path, env) {
        return Err("This repository has no commits yet.".into());
    }
    if operation_in_progress(path, env) {
        return Err(IN_PROGRESS_MESSAGE.into());
    }
    let onto = onto.trim();
    if bad_name(onto) {
        return Err("Pick a branch or commit to rebase onto.".into());
    }
    resolve_commit(path, onto, env).map_err(|_| "That branch or commit does not exist.".to_string())?;
    if !autostash && has_tracked_changes(path, env)? {
        return Err(DIRTY_MESSAGE.into());
    }
    let mut args = vec!["rebase"];
    // Without this a rebase flattens merge commits. It is only added when there are merges to keep, because it also
    // puts label/reset lines in the todo list and the step counter would show them.
    let merges = git_env(path, &["rev-list", "--merges", "--max-count=1", &format!("{onto}..HEAD"), "--"], env)?;
    if merges.status.success() && !git_helpers::output_stdout(&merges).trim().is_empty() {
        args.push("--rebase-merges");
    }
    if autostash {
        args.push("--autostash");
    }
    args.push(onto);
    let all = sequence_env(env);
    let before = head_hash(path, env);
    let out = git_env(path, &args, &all)?;
    settle_rebase(path, &out, &before, "The rebase could not start", &all)
}

fn rebase_step(path: &str, flag: &str, what: &str, env: &[(&str, &str)]) -> Result<MergeResult, String> {
    if operation_state(path, env)? != OperationState::Rebasing {
        return Err(NO_REBASE.into());
    }
    let all = sequence_env(env);
    // HEAD is already detached at the new base mid-rebase, so a comparison would say nothing moved: a finished rebase is Clean.
    let before = String::new();
    let out = git_env(path, &["rebase", flag], &all)?;
    settle_rebase(path, &out, &before, what, &all)
}

/// Continues a rebase once its conflicts are resolved and staged.
pub(crate) fn rebase_continue(path: &str, env: &[(&str, &str)]) -> Result<MergeResult, String> {
    rebase_step(path, "--continue", "The rebase could not continue", env)
}

fn rebase_skip(path: &str, env: &[(&str, &str)]) -> Result<MergeResult, String> {
    rebase_step(path, "--skip", "Couldn't skip this commit", env)
}

fn rebase_abort(path: &str, env: &[(&str, &str)]) -> Result<(), String> {
    if operation_state(path, env)? != OperationState::Rebasing {
        return Err(NO_REBASE.into());
    }
    let out = git_env(path, &["rebase", "--abort"], env)?;
    if !out.status.success() {
        return Err(failure(&out, "Couldn't abort"));
    }
    Ok(())
}

fn read_state_file(path: &str, name: &str, env: &[(&str, &str)]) -> Option<String> {
    let out = git_env(path, &["rev-parse", "--git-path", name], env).ok()?;
    if !out.status.success() {
        return None;
    }
    let found = git_helpers::output_stdout(&out).trim().to_string();
    std::fs::read_to_string(std::path::Path::new(path).join(found)).ok().map(|s| s.trim().to_string())
}

fn rebase_progress(path: &str, env: &[(&str, &str)]) -> Result<Option<RebaseProgress>, String> {
    if operation_state(path, env)? != OperationState::Rebasing {
        return Ok(None);
    }
    let number = |name: &str| read_state_file(path, name, env).and_then(|v| v.parse::<u32>().ok()).unwrap_or(0);
    let (step, total) = if read_state_file(path, "rebase-merge/end", env).is_some() {
        (number("rebase-merge/msgnum"), number("rebase-merge/end"))
    } else {
        (number("rebase-apply/next"), number("rebase-apply/last"))
    };
    let branch = read_state_file(path, "rebase-merge/head-name", env)
        .or_else(|| read_state_file(path, "rebase-apply/head-name", env))
        .map(|n| n.strip_prefix("refs/heads/").unwrap_or(&n).to_string())
        .filter(|n| n != "detached HEAD")
        .unwrap_or_default();
    Ok(Some(RebaseProgress { step, total, branch }))
}

/// Rebases the current branch onto `onto` (a branch, tag or commit). Refused while tracked files have uncommitted
/// changes unless `autostash` is set (git stashes them first and puts them back after). A conflict leaves the
/// repository rebasing: `git_operation_state` says `Rebasing` and the banner takes over.
pub async fn git_rebase(path: String, onto: String, autostash: bool) -> Result<MergeResult, String> {
    crate::git_ops::blocking(move || rebase_start(&path, &onto, autostash, &[])).await
}

/// Continues the rebase after its conflicts are resolved and staged.
pub async fn git_rebase_continue(path: String) -> Result<MergeResult, String> {
    crate::git_ops::blocking(move || rebase_continue(&path, &[])).await
}

/// Drops the commit the rebase stopped on and goes on with the next one.
pub async fn git_rebase_skip(path: String) -> Result<MergeResult, String> {
    crate::git_ops::blocking(move || rebase_skip(&path, &[])).await
}

/// Abandons the rebase and puts the branch back where it was.
pub async fn git_rebase_abort(path: String) -> Result<(), String> {
    crate::git_ops::blocking(move || rebase_abort(&path, &[])).await
}

/// Which step a rebase in progress is on. `None` when no rebase is in progress.
pub async fn git_rebase_progress(path: String) -> Result<Option<RebaseProgress>, String> {
    crate::git_ops::blocking(move || rebase_progress(&path, &[])).await
}

// ---------------------------------------------------------------------------------------------------------------
// Ref labels
// ---------------------------------------------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum RefKind {
    Head,
    Branch,
    Remote,
    Tag,
}

/// A branch, remote branch, tag or HEAD that points at a commit, for the chips on the graph.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct RefLabel {
    /// The full hash of the commit it points at (an annotated tag is peeled to its commit).
    pub hash: String,
    /// `main`, `origin/main`, `v1.0`, or `HEAD`.
    pub name: String,
    pub kind: RefKind,
    /// A branch that is checked out.
    pub current: bool,
}

pub(crate) fn log_refs(path: &str, env: &[(&str, &str)]) -> Result<Vec<RefLabel>, String> {
    if !is_repo(path, env) {
        return Err(NOT_A_REPO.into());
    }
    let mut out = Vec::new();
    if !has_head(path, env) {
        return Ok(out);
    }
    out.push(RefLabel {
        hash: head_hash(path, env),
        name: "HEAD".into(),
        kind: RefKind::Head,
        current: false,
    });
    let result = git_env(
        path,
        &[
            "for-each-ref",
            "--format=%(objectname)%00%(*objectname)%00%(refname)%00%(HEAD)%00%(symref)",
            "refs/heads",
            "refs/remotes",
            "refs/tags",
        ],
        env,
    )?;
    if !result.status.success() {
        return Err(failure(&result, "Couldn't read the branches and tags"));
    }
    for line in String::from_utf8_lossy(&result.stdout).lines() {
        let mut parts = line.split('\0');
        let (Some(object), Some(peeled), Some(refname), Some(head)) = (parts.next(), parts.next(), parts.next(), parts.next()) else {
            continue;
        };
        let symref = parts.next().unwrap_or("");
        let hash = if peeled.is_empty() { object } else { peeled }.to_string();
        let (name, kind) = if let Some(n) = refname.strip_prefix("refs/heads/") {
            (n, RefKind::Branch)
        } else if let Some(n) = refname.strip_prefix("refs/remotes/") {
            // Only the symbolic `<remote>/HEAD` is noise; a real branch named HEAD on a remote stays.
            if n.ends_with("/HEAD") && !symref.is_empty() {
                continue;
            }
            (n, RefKind::Remote)
        } else if let Some(n) = refname.strip_prefix("refs/tags/") {
            if refname.starts_with(HIDDEN_TAG_PREFIX) {
                continue;
            }
            (n, RefKind::Tag)
        } else {
            continue;
        };
        out.push(RefLabel {
            hash,
            name: name.to_string(),
            kind,
            current: head.trim() == "*",
        });
    }
    Ok(out)
}

/// The labels for the graph: HEAD first, then local branches, remote branches and tags. Each points at a full
/// commit hash. The `godothub/pre-*` version snapshot tags are left out.
pub async fn git_log_refs(path: String) -> Result<Vec<RefLabel>, String> {
    crate::git_ops::blocking(move || log_refs(&path, &[])).await
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;
    use std::path::{Path, PathBuf};

    fn sh(dir: &Path, args: &[&str]) {
        let base = [
            "-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false", "-c", "core.autocrlf=false",
        ];
        let all: Vec<&str> = base.iter().copied().chain(args.iter().copied()).collect();
        git_helpers::git_cmd(dir.to_str().unwrap(), all).unwrap();
    }

    fn out(dir: &Path, args: &[&str]) -> String {
        git_helpers::git_cmd(dir.to_str().unwrap(), args.iter().copied()).unwrap()
    }

    fn repo(name: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("godothub-blame-{name}-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();
        sh(&dir, &["init", "-q"]);
        sh(&dir, &["checkout", "-q", "-b", "main"]);
        // The code under test runs plain git (rebase --continue, stash), and a CI machine has no global identity.
        sh(&dir, &["config", "user.name", "t"]);
        sh(&dir, &["config", "user.email", "t@t"]);
        sh(&dir, &["config", "commit.gpgsign", "false"]);
        dir
    }

    fn p(dir: &Path) -> &str {
        dir.to_str().unwrap()
    }

    fn commit_file(dir: &Path, file: &str, content: &str, message: &str) {
        fs::write(dir.join(file), content).unwrap();
        sh(dir, &["add", "."]);
        sh(dir, &["commit", "-q", "-m", message]);
    }

    // -- blame ------------------------------------------------------------------------------------------------

    #[test]
    fn blame_returns_author_hash_and_line_ranges() {
        let dir = repo("ranges");
        commit_file(&dir, "f.txt", "a\nb\nc\nd\n", "first");
        sh(&dir, &["-c", "user.name=Zo\u{eb} \u{dc}ber", "commit", "-q", "--amend", "--reset-author", "-m", "first"]);
        let first = out(&dir, &["rev-parse", "HEAD"]);
        fs::write(dir.join("f.txt"), "a\nB1\nB2\nd\n").unwrap();
        sh(&dir, &["add", "."]);
        sh(&dir, &["-c", "user.name=Bob", "commit", "-q", "-m", "second: caf\u{e9} \u{6f22}\u{5b57}"]);
        let second = out(&dir, &["rev-parse", "HEAD"]);
        let ranges = blame_file(p(&dir), "f.txt", "HEAD", &[]).unwrap();
        let _ = fs::remove_dir_all(&dir);
        assert_eq!(ranges.len(), 3, "{ranges:?}");
        assert_eq!((ranges[0].start, ranges[0].count), (1, 1));
        assert_eq!(ranges[0].hash, first);
        assert_eq!(ranges[0].author, "Zo\u{eb} \u{dc}ber");
        assert_eq!(ranges[0].summary, "first");
        assert!(ranges[0].boundary && !ranges[0].uncommitted);
        assert_eq!((ranges[1].start, ranges[1].count), (2, 2));
        assert_eq!(ranges[1].hash, second);
        assert_eq!(ranges[1].author, "Bob");
        assert_eq!(ranges[1].summary, "second: caf\u{e9} \u{6f22}\u{5b57}");
        assert!(!ranges[1].boundary && ranges[1].time > 1_500_000_000);
        assert_eq!((ranges[2].start, ranges[2].count), (4, 1));
        assert_eq!(ranges[2].hash, first);
    }

    #[test]
    fn blame_marks_uncommitted_lines() {
        let dir = repo("dirty");
        commit_file(&dir, "f.txt", "a\nb\n", "first");
        fs::write(dir.join("f.txt"), "a\nb\nnew1\nnew2\n").unwrap();
        let worktree = blame_file(p(&dir), "f.txt", "", &[]).unwrap();
        let committed = blame_file(p(&dir), "f.txt", "HEAD", &[]).unwrap();
        let _ = fs::remove_dir_all(&dir);
        assert_eq!(worktree.len(), 2, "{worktree:?}");
        assert_eq!((worktree[1].start, worktree[1].count), (3, 2));
        assert!(worktree[1].uncommitted && worktree[1].hash.is_empty() && worktree[1].author.is_empty());
        assert!(!worktree[0].uncommitted);
        assert_eq!(committed.len(), 1);
    }

    #[test]
    fn blame_handles_crlf_files_and_errors_cleanly() {
        let dir = repo("crlf");
        commit_file(&dir, "f.txt", "a\r\nb\r\n", "first");
        let ok = blame_file(p(&dir), "f.txt", "HEAD", &[]).unwrap();
        let missing = blame_file(p(&dir), "nope.txt", "HEAD", &[]).unwrap_err();
        let bad_rev = blame_file(p(&dir), "f.txt", "--evil", &[]).unwrap_err();
        let _ = fs::remove_dir_all(&dir);
        assert_eq!(ok.len(), 1);
        assert_eq!(ok[0].count, 2);
        assert!(!missing.is_empty() && !bad_rev.is_empty());
    }

    #[test]
    fn parse_blame_merges_adjacent_lines_of_one_commit() {
        let h = "a".repeat(40);
        let text = format!(
            "{h} 1 1 2\nauthor X\nauthor-time 100\nsummary s\nboundary\nfilename f\n\tone\n{h} 2 2\nfilename f\n\ttwo\n"
        );
        let ranges = parse_blame(&text);
        assert_eq!(ranges.len(), 1);
        assert_eq!((ranges[0].start, ranges[0].count, ranges[0].time), (1, 2, 100));
    }

    // -- rebase -----------------------------------------------------------------------------------------------

    /// main has `base`, then a commit changing f.txt; `topic` branches from `base` and changes f.txt differently.
    fn conflict_repo(name: &str) -> PathBuf {
        let dir = repo(name);
        commit_file(&dir, "f.txt", "one\n", "base");
        sh(&dir, &["checkout", "-q", "-b", "topic"]);
        commit_file(&dir, "f.txt", "topic\n", "topic change");
        sh(&dir, &["checkout", "-q", "main"]);
        commit_file(&dir, "f.txt", "main\n", "main change");
        sh(&dir, &["checkout", "-q", "topic"]);
        dir
    }

    #[test]
    fn rebase_conflict_puts_the_repo_in_rebasing_state_and_abort_restores() {
        let dir = conflict_repo("abort");
        let before = out(&dir, &["rev-parse", "HEAD"]);
        let result = rebase_start(p(&dir), "main", false, &[]).unwrap();
        let state = operation_state(p(&dir), &[]).unwrap();
        let progress = rebase_progress(p(&dir), &[]).unwrap();
        rebase_abort(p(&dir), &[]).unwrap();
        let after_state = operation_state(p(&dir), &[]).unwrap();
        let after = out(&dir, &["rev-parse", "HEAD"]);
        let branch = out(&dir, &["rev-parse", "--abbrev-ref", "HEAD"]);
        let content = fs::read_to_string(dir.join("f.txt")).unwrap();
        let again = rebase_abort(p(&dir), &[]).unwrap_err();
        let _ = fs::remove_dir_all(&dir);
        assert_eq!(result.state, MergeState::Conflicts);
        assert_eq!(result.conflicts, vec!["f.txt".to_string()]);
        assert_eq!(state, OperationState::Rebasing);
        let progress = progress.unwrap();
        assert_eq!((progress.step, progress.total, progress.branch.as_str()), (1, 1, "topic"));
        assert_eq!(after_state, OperationState::Idle);
        assert_eq!(after, before);
        assert_eq!(branch, "topic");
        assert_eq!(content.replace("\r\n", "\n"), "topic\n");
        assert_eq!(again, NO_REBASE);
    }

    #[test]
    fn rebase_continue_after_resolving_finishes_through_the_operation_api() {
        let dir = conflict_repo("continue");
        let r = rebase_start(p(&dir), "main", false, &[]).unwrap();
        assert_eq!(r.state, MergeState::Conflicts);
        // Still unresolved: continuing reports the conflict again, nothing is lost.
        let again = crate::git_ops::continue_operation(p(&dir), &[]).unwrap();
        fs::write(dir.join("f.txt"), "resolved\n").unwrap();
        sh(&dir, &["add", "f.txt"]);
        let done = crate::git_ops::continue_operation(p(&dir), &[]).unwrap();
        let state = operation_state(p(&dir), &[]).unwrap();
        let count = out(&dir, &["rev-list", "--count", "main..HEAD"]);
        let parent = out(&dir, &["rev-parse", "HEAD~1"]);
        let main = out(&dir, &["rev-parse", "main"]);
        let _ = fs::remove_dir_all(&dir);
        assert_eq!(again.state, MergeState::Conflicts);
        assert_eq!(done.state, MergeState::Clean);
        assert_eq!(state, OperationState::Idle);
        assert_eq!(count, "1");
        assert_eq!(parent, main);
    }

    #[test]
    fn rebase_skip_drops_the_conflicting_commit() {
        let dir = conflict_repo("skip");
        rebase_start(p(&dir), "main", false, &[]).unwrap();
        let done = rebase_skip(p(&dir), &[]).unwrap();
        let state = operation_state(p(&dir), &[]).unwrap();
        let head = out(&dir, &["rev-parse", "HEAD"]);
        let main = out(&dir, &["rev-parse", "main"]);
        let not_rebasing = rebase_skip(p(&dir), &[]).unwrap_err();
        let _ = fs::remove_dir_all(&dir);
        assert_eq!(done.state, MergeState::Clean);
        assert_eq!(state, OperationState::Idle);
        assert_eq!(head, main);
        assert_eq!(not_rebasing, NO_REBASE);
    }

    #[test]
    fn rebase_is_refused_with_local_uncommitted_changes_unless_autostash() {
        let dir = repo("rebase-dirty");
        commit_file(&dir, "f.txt", "one\n", "base");
        commit_file(&dir, "g.txt", "g\n", "g");
        sh(&dir, &["checkout", "-q", "-b", "topic", "HEAD~1"]);
        commit_file(&dir, "t.txt", "t\n", "topic");
        fs::write(dir.join("f.txt"), "edited\n").unwrap();
        let before = out(&dir, &["rev-parse", "HEAD"]);
        let refused = rebase_start(p(&dir), "main", false, &[]).unwrap_err();
        let unchanged = out(&dir, &["rev-parse", "HEAD"]) == before;
        let stashed = rebase_start(p(&dir), "main", true, &[]).unwrap();
        let content = fs::read_to_string(dir.join("f.txt")).unwrap();
        let parent = out(&dir, &["rev-parse", "HEAD~1"]);
        let main = out(&dir, &["rev-parse", "main"]);
        let stash_left = out(&dir, &["stash", "list"]);
        let _ = fs::remove_dir_all(&dir);
        assert_eq!(refused, DIRTY_MESSAGE);
        assert!(unchanged);
        assert_eq!(stashed.state, MergeState::Clean);
        assert_eq!(content.replace("\r\n", "\n"), "edited\n", "the local change came back");
        assert_eq!(parent, main);
        assert!(stash_left.is_empty());
    }

    #[test]
    fn untracked_files_do_not_block_a_rebase_and_up_to_date_is_reported() {
        let dir = repo("uptodate");
        commit_file(&dir, "f.txt", "one\n", "base");
        sh(&dir, &["checkout", "-q", "-b", "topic"]);
        commit_file(&dir, "t.txt", "t\n", "topic");
        fs::write(dir.join("untracked.txt"), "u").unwrap();
        let r = rebase_start(p(&dir), "main", false, &[]).unwrap();
        let bad = rebase_start(p(&dir), "no-such-branch", false, &[]).unwrap_err();
        let option = rebase_start(p(&dir), "--root", false, &[]).unwrap_err();
        let _ = fs::remove_dir_all(&dir);
        assert_eq!(r.state, MergeState::UpToDate);
        assert!(bad.contains("does not exist"), "{bad}");
        assert!(!option.is_empty());
    }

    #[test]
    fn rebase_refuses_while_another_operation_is_in_progress() {
        let dir = conflict_repo("busy");
        rebase_start(p(&dir), "main", false, &[]).unwrap();
        let err = rebase_start(p(&dir), "main", false, &[]).unwrap_err();
        let _ = fs::remove_dir_all(&dir);
        assert_eq!(err, IN_PROGRESS_MESSAGE);
    }

    // -- refs -------------------------------------------------------------------------------------------------

    #[test]
    fn graph_nodes_show_branch_remote_and_tag_labels() {
        let root = std::env::temp_dir().join(format!("godothub-blame-refs-{}", std::process::id()));
        let _ = fs::remove_dir_all(&root);
        fs::create_dir_all(&root).unwrap();
        let remote = root.join("remote.git");
        let work = root.join("work");
        sh(&root, &["init", "-q", "--bare", remote.to_str().unwrap()]);
        sh(&root, &["clone", "-q", remote.to_str().unwrap(), work.to_str().unwrap()]);
        sh(&work, &["checkout", "-q", "-b", "main"]);
        commit_file(&work, "a.txt", "a", "one");
        let first = out(&work, &["rev-parse", "HEAD"]);
        sh(&work, &["tag", "light"]);
        commit_file(&work, "b.txt", "b", "two");
        let second = out(&work, &["rev-parse", "HEAD"]);
        sh(&work, &["tag", "-a", "v1.0", "-m", "release"]);
        sh(&work, &["tag", "godothub/pre-4.4-20261202-1530"]);
        sh(&work, &["branch", "side", "HEAD~1"]);
        sh(&work, &["push", "-q", "-u", "origin", "main"]);
        let labels = log_refs(p(&work), &[]).unwrap();
        let _ = fs::remove_dir_all(&root);
        let find = |name: &str| labels.iter().find(|l| l.name == name).unwrap_or_else(|| panic!("{name} in {labels:?}"));
        assert_eq!(labels[0].kind, RefKind::Head);
        assert_eq!(labels[0].hash, second);
        assert_eq!((find("main").kind, find("main").hash.as_str(), find("main").current), (RefKind::Branch, second.as_str(), true));
        assert_eq!((find("side").kind, find("side").hash.as_str(), find("side").current), (RefKind::Branch, first.as_str(), false));
        assert_eq!((find("origin/main").kind, find("origin/main").hash.as_str()), (RefKind::Remote, second.as_str()));
        assert_eq!(find("light").kind, RefKind::Tag);
        assert_eq!(find("light").hash, first);
        assert_eq!(find("v1.0").hash, second, "an annotated tag points at its commit, not the tag object");
        assert!(labels.iter().all(|l| l.name != "origin/HEAD" && !l.name.starts_with("godothub/")), "{labels:?}");
    }

    #[test]
    fn refs_of_an_empty_repository_are_empty() {
        let dir = repo("emptyrefs");
        let labels = log_refs(p(&dir), &[]).unwrap();
        let _ = fs::remove_dir_all(&dir);
        assert!(labels.is_empty());
    }
}
