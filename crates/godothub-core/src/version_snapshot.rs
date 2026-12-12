//! Safety snapshot taken before a project is opened with a different Godot version, and the way back.
//!
//! The snapshot is an annotated tag `godothub/pre-<to>-<yyyymmdd-hhmm>` on HEAD. Uncommitted work is saved with
//! `git_ops::snapshot_before` (a discard snapshot under `refs/godothub/discard/`), and the tag message records its id.
//! Nothing is committed and no branch moves. A project that is not a git repository (or has no commit yet) is skipped
//! without an error.
//!
//! Rolling back first saves whatever is in the tree now as another discard snapshot, puts the project folder back
//! to the tagged commit's files (a tracked file the upgrade added is removed; untracked files it created stay, and
//! the safety snapshot has them) and re-applies the work that was uncommitted at the time of the snapshot.

use crate::git_helpers;
use crate::git_ops::{
    bad_name, commit_env, git_env, git_io, has_head, head_hash, is_repo, operation_in_progress, restore_snapshot,
    snapshot_before_env, snapshot_before_noted,
};
use serde::{Deserialize, Serialize};

const TAG_PREFIX: &str = "godothub/pre-";
const TAG_NAMESPACE: &str = "refs/tags/godothub/pre-*";
const MAX_VERSION_CHARS: usize = 40;

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct SnapshotInfo {
    /// True when nothing was saved (not a git repository, or no commit yet). `reason` says why.
    pub skipped: bool,
    pub reason: String,
    /// The tag name. Pass it to `git_rollback_upgrade`. Empty when skipped.
    pub id: String,
    pub from_version: String,
    pub to_version: String,
    /// The full hash of the commit the tag points at.
    pub commit: String,
    /// Unix seconds when the snapshot was taken.
    pub timestamp: i64,
    /// True when uncommitted work was saved too.
    pub had_changes: bool,
    /// The discard snapshot that holds that work (empty when the tree was clean).
    pub dirty_snapshot_id: String,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct RollbackResult {
    /// The discard snapshot of what was in the tree before the rollback (empty when it was clean).
    pub safety_snapshot_id: String,
    /// The uncommitted work from the time of the snapshot was put back.
    pub dirty_restored: bool,
    /// Plain English, empty when everything went as planned.
    pub note: String,
}

/// A version string made safe for a tag name: letters, digits, `.`, `_` and `-` only.
pub(crate) fn sanitize_version(version: &str) -> String {
    let mut out = String::new();
    for c in version.trim().chars() {
        let c = if c.is_ascii_alphanumeric() || c == '.' || c == '_' { c } else { '-' };
        if c == '-' && out.ends_with('-') {
            continue;
        }
        out.push(c);
        if out.len() >= MAX_VERSION_CHARS {
            break;
        }
    }
    while out.contains("..") {
        out = out.replace("..", ".");
    }
    let out = out.trim_matches(|c| c == '-' || c == '.').to_string();
    let out = out.trim_end_matches(".lock").trim_matches(|c| c == '-' || c == '.').to_string();
    if out.is_empty() {
        "unknown".into()
    } else {
        out
    }
}

fn skipped(reason: &str, from: &str, to: &str) -> SnapshotInfo {
    SnapshotInfo {
        skipped: true,
        reason: reason.into(),
        from_version: from.into(),
        to_version: to.into(),
        ..Default::default()
    }
}

fn tag_exists(path: &str, name: &str, env: &[(&str, &str)]) -> bool {
    crate::git_ops::rev_ok(path, &format!("refs/tags/{name}"), env)
}

pub(crate) fn snapshot_for_upgrade_env(
    path: &str,
    from: &str,
    to: &str,
    stamp: &str,
    env: &[(&str, &str)],
) -> Result<SnapshotInfo, String> {
    if !is_repo(path, env) {
        return Ok(skipped("This project is not a git repository.", from, to));
    }
    if !has_head(path, env) {
        return Ok(skipped("This repository has no commits yet.", from, to));
    }
    if operation_in_progress(path, env) {
        return Err("A merge, cherry-pick, revert or rebase is in progress. Finish or abort it first.".into());
    }
    let commit = head_hash(path, env);
    let to_clean = sanitize_version(to);
    let base = format!("{TAG_PREFIX}{to_clean}-{stamp}");
    let mut name = base.clone();
    let mut n = 1;
    while tag_exists(path, &name, env) {
        n += 1;
        name = format!("{base}-{n}");
        if n > 1000 {
            return Err("Couldn't name the snapshot.".into());
        }
    }
    let label = format!("Before changing the Godot version from {} to {}", from.trim(), to.trim());
    let label = label.replace(['\n', '\r'], " ");
    let (dirty, left_out) = snapshot_before_noted(path, &label, env)?;
    let dirty = dirty.unwrap_or_default();
    let note = if left_out.is_empty() {
        String::new()
    } else {
        format!("{} untracked file(s) were not saved (very large files or the .godot cache).", left_out.len())
    };
    let message = format!(
        "{label}\n\nfrom: {}\nto: {}\ndirty: {dirty}\n",
        from.trim().replace(['\n', '\r'], " "),
        to.trim().replace(['\n', '\r'], " "),
    );
    let cenv = commit_env(env);
    let out = git_io(
        path,
        &["-c", "tag.gpgsign=false", "tag", "-a", &name, "-F", "-", &commit],
        &cenv,
        Some(message.as_bytes()),
    )?;
    if !out.status.success() {
        return Err(crate::git_ops::failure(&out, "Couldn't create the snapshot tag"));
    }
    Ok(SnapshotInfo {
        skipped: false,
        reason: note,
        id: name,
        from_version: from.trim().into(),
        to_version: to.trim().into(),
        commit,
        timestamp: crate::git_ops::now_secs(),
        had_changes: !dirty.is_empty(),
        dirty_snapshot_id: dirty,
    })
}

fn parse_snapshot_record(record: &str) -> Option<SnapshotInfo> {
    let mut fields = record.trim_start_matches('\n').splitn(4, '\u{1f}');
    let id = fields.next()?.trim().to_string();
    let timestamp = fields.next()?.trim().parse::<i64>().unwrap_or(0);
    let commit = fields.next()?.trim().to_string();
    let body = fields.next().unwrap_or("");
    if !id.starts_with(TAG_PREFIX) || commit.is_empty() {
        return None;
    }
    let value = |key: &str| {
        body.lines()
            .find_map(|l| l.strip_prefix(key))
            .map(|v| v.trim().to_string())
            .unwrap_or_default()
    };
    let dirty = value("dirty:");
    Some(SnapshotInfo {
        skipped: false,
        reason: String::new(),
        id,
        from_version: value("from:"),
        to_version: value("to:"),
        commit,
        timestamp,
        had_changes: !dirty.is_empty(),
        dirty_snapshot_id: dirty,
    })
}

pub(crate) fn list_upgrade_snapshots_env(path: &str, env: &[(&str, &str)]) -> Result<Vec<SnapshotInfo>, String> {
    if !is_repo(path, env) {
        return Ok(Vec::new());
    }
    let out = git_env(
        path,
        &[
            "for-each-ref",
            "--sort=-creatordate",
            "--format=%(refname:short)%1f%(creatordate:unix)%1f%(*objectname)%1f%(contents)%1e",
            TAG_NAMESPACE,
        ],
        env,
    )?;
    if !out.status.success() {
        return Err(crate::git_ops::failure(&out, "Couldn't list the snapshots"));
    }
    let text = git_helpers::output_stdout(&out);
    Ok(text.split('\u{1e}').filter_map(parse_snapshot_record).collect())
}

pub(crate) fn rollback_upgrade_env(path: &str, snapshot_id: &str, env: &[(&str, &str)]) -> Result<RollbackResult, String> {
    if !is_repo(path, env) {
        return Err("This project is not a git repository.".into());
    }
    let snapshot = list_upgrade_snapshots_env(path, env)?
        .into_iter()
        .find(|s| s.id == snapshot_id && !bad_name(snapshot_id))
        .ok_or("That snapshot no longer exists.")?;
    if operation_in_progress(path, env) {
        return Err("A merge, cherry-pick, revert or rebase is in progress. Finish or abort it first.".into());
    }
    // What is in the tree now is saved first, so the rollback itself can be taken back.
    let safety = snapshot_before_env(path, &format!("Before rolling back to {snapshot_id}"), env)?.unwrap_or_default();
    let literal = [env, &[("GIT_LITERAL_PATHSPECS", "1")]].concat();
    let source = format!("--source={}", snapshot.commit);
    let out = git_env(path, &["restore", &source, "--staged", "--worktree", "--", "."], &literal)?;
    if !out.status.success() {
        return Err(crate::git_ops::failure(&out, "Couldn't roll the project back"));
    }
    // The files are the tagged ones; the index goes back to matching HEAD so nothing looks half staged.
    let out = git_env(path, &["reset", "-q", "--", "."], &literal)?;
    if !out.status.success() {
        return Err(crate::git_ops::failure(&out, "Couldn't roll the project back"));
    }
    let mut result = RollbackResult {
        safety_snapshot_id: safety,
        ..Default::default()
    };
    if head_hash(path, env) != snapshot.commit {
        result.note = "The branch has moved since the snapshot, so the restored files show as changes against it. Review them before committing.".into();
    }
    if snapshot.dirty_snapshot_id.is_empty() {
        return Ok(result);
    }
    match restore_snapshot(path, &snapshot.dirty_snapshot_id, env) {
        Ok(_) => result.dirty_restored = true,
        Err(e) => {
            result.note = format!(
                "The changes that were not committed at the time could not be put back ({e}). They are still saved as snapshot {}.",
                snapshot.dirty_snapshot_id
            );
        }
    }
    Ok(result)
}

fn stamp_now() -> String {
    chrono::Local::now().format("%Y%m%d-%H%M").to_string()
}

/// Tags HEAD and saves uncommitted changes before the project is opened with another Godot version. A project that
/// is not a git repository is skipped (`skipped` is true), never an error.
pub async fn git_snapshot_for_upgrade(path: String, from: String, to: String) -> Result<SnapshotInfo, String> {
    crate::git_ops::blocking(move || snapshot_for_upgrade_env(&path, &from, &to, &stamp_now(), &[])).await
}

/// The version snapshots of this project, newest first.
pub async fn git_list_upgrade_snapshots(path: String) -> Result<Vec<SnapshotInfo>, String> {
    crate::git_ops::blocking(move || list_upgrade_snapshots_env(&path, &[])).await
}

/// Puts the project back to a version snapshot (see the module docs). The tree as it is now is saved first.
pub async fn git_rollback_upgrade(path: String, snapshot_id: String) -> Result<RollbackResult, String> {
    crate::git_ops::blocking(move || rollback_upgrade_env(&path, &snapshot_id, &[])).await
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

    fn repo(name: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("godothub-vsnap-{name}-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();
        sh(&dir, &["init", "-q"]);
        fs::write(
            dir.join("project.godot"),
            "config_version=5\n[application]\nconfig/features=PackedStringArray(\"4.3\")\n",
        )
        .unwrap();
        fs::write(dir.join("main.gd"), "extends Node\n").unwrap();
        sh(&dir, &["add", "."]);
        sh(&dir, &["commit", "-q", "-m", "init"]);
        dir
    }

    fn p(dir: &Path) -> &str {
        dir.to_str().unwrap()
    }

    #[test]
    fn snapshot_tags_head_and_captures_dirty_changes() {
        let dir = repo("tag");
        fs::write(dir.join("main.gd"), "extends Node2D\n").unwrap();
        fs::write(dir.join("new.gd"), "x\n").unwrap();
        let info = snapshot_for_upgrade_env(p(&dir), "4.3", "4.4", "20261202-1530", &[]).unwrap();
        let head = head_hash(p(&dir), &[]);
        let tag_target =
            git_helpers::git_cmd(p(&dir), ["rev-parse", "godothub/pre-4.4-20261202-1530^{commit}"]).unwrap();
        let listed = list_upgrade_snapshots_env(p(&dir), &[]).unwrap();
        let status = git_helpers::git_cmd(p(&dir), ["status", "--short"]).unwrap();
        let log_count = git_helpers::git_cmd(p(&dir), ["rev-list", "--count", "HEAD"]).unwrap();
        let _ = fs::remove_dir_all(&dir);
        assert!(!info.skipped, "{info:?}");
        assert_eq!(info.id, "godothub/pre-4.4-20261202-1530");
        assert_eq!(info.commit, head);
        assert_eq!(tag_target, head);
        assert!(info.had_changes && !info.dirty_snapshot_id.is_empty());
        assert_eq!(listed.len(), 1);
        assert_eq!(listed[0].id, info.id);
        assert_eq!(listed[0].from_version, "4.3");
        assert_eq!(listed[0].to_version, "4.4");
        assert_eq!(listed[0].dirty_snapshot_id, info.dirty_snapshot_id);
        assert!(listed[0].timestamp > 1_500_000_000);
        assert!(status.contains("main.gd") && status.contains("new.gd"), "work left untouched: {status}");
        assert_eq!(log_count, "1", "nothing was committed");
    }

    #[test]
    fn clean_tree_has_no_dirty_snapshot_and_same_minute_gets_a_suffix() {
        let dir = repo("clean");
        let a = snapshot_for_upgrade_env(p(&dir), "4.3", "4.4", "20261202-1530", &[]).unwrap();
        let b = snapshot_for_upgrade_env(p(&dir), "4.3", "4.4", "20261202-1530", &[]).unwrap();
        let _ = fs::remove_dir_all(&dir);
        assert!(!a.had_changes && a.dirty_snapshot_id.is_empty());
        assert_eq!(b.id, "godothub/pre-4.4-20261202-1530-2");
    }

    #[test]
    fn rollback_restores_the_tree_and_the_features_line() {
        let dir = repo("rollback");
        // Work in progress before the upgrade.
        fs::write(dir.join("main.gd"), "extends Node2D\n").unwrap();
        let info = snapshot_for_upgrade_env(p(&dir), "4.3", "4.4", "20261202-1530", &[]).unwrap();
        // The upgrade rewrites project.godot, adds a file and changes a script.
        fs::write(
            dir.join("project.godot"),
            "config_version=5\n[application]\nconfig/features=PackedStringArray(\"4.4\")\n",
        )
        .unwrap();
        fs::write(dir.join("added_by_upgrade.import"), "x").unwrap();
        fs::write(dir.join("main.gd"), "extends Node3D\n").unwrap();
        sh(&dir, &["add", "added_by_upgrade.import"]);
        let result = rollback_upgrade_env(p(&dir), &info.id, &[]).unwrap();
        let project = fs::read_to_string(dir.join("project.godot")).unwrap();
        let script = fs::read_to_string(dir.join("main.gd")).unwrap();
        let added = dir.join("added_by_upgrade.import").exists();
        let safety = result.safety_snapshot_id.clone();
        let restorable = restore_snapshot(p(&dir), &safety, &[]).is_ok();
        let after_restore = fs::read_to_string(dir.join("project.godot")).unwrap();
        let _ = fs::remove_dir_all(&dir);
        assert!(project.contains("\"4.3\"") && !project.contains("\"4.4\""), "{project}");
        assert_eq!(script, "extends Node2D\n");
        assert!(!added, "a file the upgrade added is removed");
        assert!(result.dirty_restored, "{result:?}");
        assert!(!safety.is_empty());
        assert!(restorable && after_restore.contains("\"4.4\""), "the rollback can be taken back");
    }

    #[test]
    fn rollback_of_an_unknown_snapshot_is_an_error() {
        let dir = repo("unknown");
        let err = rollback_upgrade_env(p(&dir), "godothub/pre-9-nope", &[]).unwrap_err();
        let _ = fs::remove_dir_all(&dir);
        assert!(err.contains("no longer exists"), "{err}");
    }

    #[test]
    fn non_git_project_is_skipped_without_error() {
        let dir = std::env::temp_dir().join(format!("godothub-vsnap-nogit-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();
        let info = snapshot_for_upgrade_env(p(&dir), "4.3", "4.4", "20261202-1530", &[]).unwrap();
        let listed = list_upgrade_snapshots_env(p(&dir), &[]).unwrap();
        let _ = fs::remove_dir_all(&dir);
        assert!(info.skipped && info.id.is_empty() && !info.reason.is_empty());
        assert!(listed.is_empty());
    }

    #[test]
    fn repository_without_commits_is_skipped() {
        let dir = std::env::temp_dir().join(format!("godothub-vsnap-empty-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();
        sh(&dir, &["init", "-q"]);
        let info = snapshot_for_upgrade_env(p(&dir), "4.3", "4.4", "20261202-1530", &[]).unwrap();
        let _ = fs::remove_dir_all(&dir);
        assert!(info.skipped);
    }

    #[test]
    fn version_strings_are_sanitised_for_tag_names() {
        assert_eq!(sanitize_version("4.4.1-stable"), "4.4.1-stable");
        assert_eq!(sanitize_version("4.4 beta/2 .."), "4.4-beta-2");
        assert_eq!(sanitize_version("../../x~^:?*[\\"), "x");
        assert_eq!(sanitize_version("-evil"), "evil");
        assert_eq!(sanitize_version("a.lock"), "a");
        assert_eq!(sanitize_version("  "), "unknown");
        assert_eq!(sanitize_version("h\u{e9}llo"), "h-llo");
        assert!(sanitize_version(&"9".repeat(200)).len() <= MAX_VERSION_CHARS);
        let dir = repo("weird");
        let info = snapshot_for_upgrade_env(p(&dir), "4.3", "4.4 beta/../x:y", "20261202-1530", &[]).unwrap();
        let _ = fs::remove_dir_all(&dir);
        assert!(!info.skipped && info.id.starts_with("godothub/pre-4.4-beta"), "{info:?}");
    }
}
