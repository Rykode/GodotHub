//! Tests for the nested-project, pending-conflict, path-safety and tag-hiding fixes (included from `git_ops.rs`).

use super::*;
use std::fs;
use std::path::{Path, PathBuf};

fn sh(dir: &Path, args: &[&str]) {
    let base = ["-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false", "-c", "core.autocrlf=false"];
    let all: Vec<&str> = base.iter().copied().chain(args.iter().copied()).collect();
    git_helpers::git_cmd(dir.to_str().unwrap(), all).unwrap();
}

fn repo(name: &str) -> PathBuf {
    let dir = std::env::temp_dir().join(format!("godothub-fix2-{name}-{}", std::process::id()));
    let _ = fs::remove_dir_all(&dir);
    fs::create_dir_all(&dir).unwrap();
    sh(&dir, &["init", "-q"]);
    dir
}

fn p(dir: &Path) -> &str {
    dir.to_str().unwrap()
}

fn commit(dir: &Path, file: &str, body: &str) {
    let full = dir.join(file);
    fs::create_dir_all(full.parent().unwrap()).unwrap();
    fs::write(full, body).unwrap();
    sh(dir, &["add", "."]);
    sh(dir, &["commit", "-q", "-m", file]);
}

fn branch(dir: &Path) -> String {
    git_helpers::git_cmd(p(dir), ["rev-parse", "--abbrev-ref", "HEAD"]).unwrap()
}

/// A repo whose project folder `game/` conflicts on `game/a.txt`; the merge has been started and failed.
fn conflicted_nested(name: &str) -> PathBuf {
    let dir = repo(name);
    commit(&dir, "game/a.txt", "base\n");
    let main = branch(&dir);
    sh(&dir, &["checkout", "-q", "-b", "side"]);
    commit(&dir, "game/a.txt", "side\n");
    sh(&dir, &["checkout", "-q", &main]);
    commit(&dir, "game/a.txt", "main\n");
    let identity = ["-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false"];
    let _ = git_helpers::git_raw(p(&dir), identity.iter().copied().chain(["merge", "side"]));
    dir
}

#[test]
fn unmerged_files_of_a_nested_project_are_relative_to_the_project_folder() {
    let dir = conflicted_nested("nested");
    let project = dir.join("game");
    let found = unmerged_files(p(&project), &[]).unwrap();
    let anywhere = unmerged_anywhere(p(&project), &[]).unwrap();
    let _ = fs::remove_dir_all(&dir);
    assert_eq!(found, vec!["a.txt".to_string()]);
    assert_eq!(anywhere, vec!["game/a.txt".to_string()]);
}

#[test]
fn unmerged_files_reports_a_git_failure_as_an_error() {
    let dir = std::env::temp_dir().join(format!("godothub-fix2-missing-{}", std::process::id()));
    assert!(unmerged_files(p(&dir), &[]).is_err());
}

#[test]
fn a_merge_is_refused_while_conflicts_are_pending_even_without_merge_head() {
    let dir = conflicted_nested("pending");
    // What a stash pop conflict leaves: unmerged paths and no MERGE_HEAD.
    let merge_head = dir.join(".git").join("MERGE_HEAD");
    fs::remove_file(&merge_head).unwrap();
    let before = fs::read_to_string(dir.join("game/a.txt")).unwrap();
    let result = merge_branch(p(&dir), "side", MergeStrategy::Squash, &[]);
    let after = fs::read_to_string(dir.join("game/a.txt")).unwrap();
    let _ = fs::remove_dir_all(&dir);
    assert!(result.unwrap_err().contains("pending conflicts"));
    assert_eq!(before, after, "the half resolved file is not touched");
}

#[test]
fn restoring_never_writes_through_a_symlinked_folder() {
    #[cfg(unix)]
    {
        let dir = repo("symlink");
        let outside = std::env::temp_dir().join(format!("godothub-fix2-outside-{}", std::process::id()));
        fs::create_dir_all(&outside).unwrap();
        std::os::unix::fs::symlink(&outside, dir.join("link")).unwrap();
        let result = write_restored_file(p(&dir), "link/x.txt", "100644", b"data");
        let leaked = outside.join("x.txt").exists();
        let _ = fs::remove_dir_all(&dir);
        let _ = fs::remove_dir_all(&outside);
        assert!(result.is_err());
        assert!(!leaked);
    }
}

#[test]
fn snapshot_paths_with_stream_or_short_name_forms_are_refused_on_windows_only() {
    assert!(!safe_relative_path(".git"));
    assert!(!safe_relative_path("a/../b"));
    assert!(safe_relative_path("src/a.gd"));
    let colon = safe_relative_path("notes: draft.txt");
    let stream = safe_relative_path(".git::$INDEX_ALLOCATION/config");
    let short = safe_relative_path("PROGRA~1/x");
    if cfg!(windows) {
        assert!(!colon && !stream && !short);
    } else {
        assert!(colon, "a colon is a normal character on Linux");
    }
}

#[test]
fn an_escaped_leading_space_stays_and_the_duplicate_check_skips_a_bom() {
    assert_eq!(normalize_ignore_pattern("\\ lead").unwrap(), "\\ lead");
    assert!(normalize_ignore_pattern("   ").is_err());
    let dir = repo("ignorebom");
    fs::write(dir.join(".gitignore"), "\u{feff}build/\n").unwrap();
    let result = ignore_add(p(&dir), "build/", IgnoreScope::Repo, &[]).unwrap();
    let _ = fs::remove_dir_all(&dir);
    assert!(!result.added);
}

#[test]
fn the_internal_upgrade_tags_are_not_listed_or_pushed() {
    let dir = repo("hidetags");
    commit(&dir, "a.txt", "a");
    sh(&dir, &["tag", "v1"]);
    sh(&dir, &["tag", "godothub/pre-4.4-20261202-1530"]);
    let tags = list_tags(p(&dir), &[]).unwrap();
    let push = push_tag(p(&dir), "origin", "godothub/pre-4.4-20261202-1530", &[]);
    let _ = fs::remove_dir_all(&dir);
    let names: Vec<&str> = tags.iter().map(|t| t.name.as_str()).collect();
    assert_eq!(names, vec!["v1"]);
    assert!(push.is_err());
}

#[test]
fn removing_a_file_never_removes_the_project_folder_it_was_in() {
    let dir = repo("projroot");
    let project = dir.join("game");
    fs::create_dir_all(project.join("sub")).unwrap();
    fs::write(project.join("sub/x.txt"), "x").unwrap();
    let done = remove_below(p(&dir), p(&project), "game/sub/x.txt").unwrap();
    let project_exists = project.exists();
    let sub_exists = project.join("sub").exists();
    let _ = fs::remove_dir_all(&dir);
    assert!(done);
    assert!(project_exists, "the project folder stays");
    assert!(!sub_exists, "the folder it emptied goes");
}

#[test]
fn a_snapshot_includes_conflicted_files_and_leaves_out_the_godot_cache() {
    let dir = conflicted_nested("snapconflict");
    fs::create_dir_all(dir.join("game/.godot")).unwrap();
    fs::write(dir.join("game/.godot/cache.bin"), "x").unwrap();
    let (id, left_out) = snapshot_before_noted(p(&dir), "test", &[]).unwrap();
    let id = id.expect("the conflicted file is saved");
    let files = snapshot_files(&repo_ctx(p(&dir), &[]).unwrap(), &id, &[]).unwrap();
    let _ = fs::remove_dir_all(&dir);
    assert!(files.contains(&"game/a.txt".to_string()), "{files:?}");
    assert_eq!(left_out, vec!["game/.godot/cache.bin".to_string()]);
}
