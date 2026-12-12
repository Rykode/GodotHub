//! Reads one version of a (binary) file for the asset preview: a commit-ish, `:0` for the index, `WORKTREE` for the
//! file on disk, or an empty string for "does not exist" (the same revision conventions as `scene_diff`).
//!
//! The size is checked first (`git cat-file -s`, `fs::metadata`), so a file above the cap is never loaded into memory.
//! A Git LFS pointer file is reported as such (with the real size from the pointer) instead of being shown as a
//! 130-byte binary. Also finds staged files too big for a normal commit.

use crate::error::{AppError, AppResult};
use crate::git_helpers::{git_command, git_raw};
use serde::{Deserialize, Serialize};
use std::io::Write;
use std::process::Stdio;

/// Largest file whose bytes are returned.
pub const BLOB_CAP: u64 = 25 * 1024 * 1024;

/// A Git LFS pointer is at most this many bytes (the spec says < 1024).
const LFS_POINTER_MAX: u64 = 1024;

const REV_INDEX: &str = ":0";
const REV_WORKTREE: &str = "WORKTREE";

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct BlobInfo {
    /// The file content. `None` when the file is above the cap, an LFS pointer, or does not exist.
    pub bytes: Option<Vec<u8>>,
    /// Size in bytes. For an LFS pointer this is the real file's size, read from the pointer.
    pub size: u64,
    /// False when the file is absent on that side (also an empty `rev`, or no parent of a root commit).
    pub exists: bool,
    /// The file is a Git LFS pointer: the real content is not in the repository.
    pub is_lfs_pointer: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct LargeStagedFile {
    pub path: String,
    pub size: u64,
}

/// Parses a Git LFS pointer file and returns the size of the real file.
pub fn parse_lfs_pointer(bytes: &[u8]) -> Option<u64> {
    if bytes.len() as u64 > LFS_POINTER_MAX {
        return None;
    }
    let text = std::str::from_utf8(bytes).ok()?;
    let mut lines = text.lines();
    let first = lines.next()?.trim();
    if !first.starts_with("version https://git-lfs.github.com/spec/") {
        return None;
    }
    let mut has_oid = false;
    let mut size = None;
    for line in lines {
        if let Some(v) = line.strip_prefix("oid ") {
            has_oid = v.contains(':');
        } else if let Some(v) = line.strip_prefix("size ") {
            size = v.trim().parse::<u64>().ok();
        }
    }
    if has_oid {
        size
    } else {
        None
    }
}

/// `rev:./file` (relative to the project folder, like the disk read), or `:0:./file` for the index.
fn spec(rev: &str, file: &str) -> String {
    if rev == REV_INDEX {
        format!(":0:./{file}")
    } else {
        format!("{rev}:./{file}")
    }
}

/// Whether a git error means "the file is not there" rather than a real failure.
fn is_absent(rev: &str, err: &str) -> bool {
    let err = err.to_lowercase();
    let absent = err.contains("does not exist")
        || err.contains("exists on disk, but not in")
        || err.contains("not in the index");
    // `<commit>^` of a root commit has no parent, and a repository without commits has no HEAD: no file there.
    let no_commit = (rev.ends_with('^') || rev == "HEAD")
        && (err.contains("unknown revision")
            || err.contains("bad revision")
            || err.contains("invalid object name")
            || err.contains("ambiguous argument")
            || err.contains("not a valid object name"));
    absent || no_commit
}

fn absent() -> BlobInfo {
    BlobInfo::default()
}

/// Core of [`git_blob_at`] with the cap as a parameter.
pub fn read_blob(project: &str, file: &str, rev: &str, cap: u64) -> AppResult<BlobInfo> {
    if rev.is_empty() {
        return Ok(absent());
    }
    if rev.starts_with('-') || rev.chars().any(char::is_control) {
        return Err(AppError::Message("That is not a valid revision.".into()));
    }
    let (size, read): (u64, Box<dyn Fn() -> AppResult<Vec<u8>>>) = if rev == REV_WORKTREE {
        let p = std::path::Path::new(project).join(file);
        match std::fs::metadata(&p) {
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(absent()),
            Err(e) => return Err(e.into()),
            Ok(m) if !m.is_file() => return Ok(absent()),
            Ok(m) => (m.len(), Box::new(move || std::fs::read(&p).map_err(AppError::from))),
        }
    } else {
        let spec = spec(rev, file);
        let out = git_raw(project, ["cat-file", "-s", &spec])?;
        if !out.status.success() {
            let err = String::from_utf8_lossy(&out.stderr).to_string();
            return if is_absent(rev, &err) {
                Ok(absent())
            } else {
                Err(AppError::Message(err.trim().to_string()))
            };
        }
        let size: u64 = String::from_utf8_lossy(&out.stdout)
            .trim()
            .parse()
            .map_err(|_| AppError::Message("unexpected git cat-file output".into()))?;
        let project = project.to_string();
        (
            size,
            Box::new(move || {
                let out = git_raw(&project, ["cat-file", "blob", &spec])?;
                if out.status.success() {
                    Ok(out.stdout)
                } else {
                    Err(AppError::Message(String::from_utf8_lossy(&out.stderr).trim().to_string()))
                }
            }),
        )
    };

    // Only a small file can be a pointer, so only a small file is read just to look.
    if size <= LFS_POINTER_MAX {
        let bytes = read()?;
        if let Some(real) = parse_lfs_pointer(&bytes) {
            return Ok(BlobInfo { bytes: None, size: real, exists: true, is_lfs_pointer: true });
        }
        return Ok(BlobInfo { size: bytes.len() as u64, bytes: Some(bytes), exists: true, is_lfs_pointer: false });
    }
    if size > cap {
        return Ok(BlobInfo { bytes: None, size, exists: true, is_lfs_pointer: false });
    }
    let bytes = read()?;
    Ok(BlobInfo { size: bytes.len() as u64, bytes: Some(bytes), exists: true, is_lfs_pointer: false })
}

/// One version of `file`: see the module docs for the `rev` values. Never loads more than 25 MB.
pub async fn git_blob_at(path: String, file: String, rev: String) -> Result<BlobInfo, String> {
    tokio::task::spawn_blocking(move || read_blob(&path, &file, &rev, BLOB_CAP).map_err(|e| e.to_string()))
        .await
        .map_err(|e| e.to_string())?
}

/// Staged files whose staged content is at least `threshold` bytes. A file that Git LFS tracks is staged as a
/// pointer, so it never shows up here: what does show up is a big file that would go into the history as it is.
pub fn large_staged(project: &str, threshold: u64) -> AppResult<Vec<LargeStagedFile>> {
    let out = git_raw(project, ["diff", "--cached", "--raw", "-z", "--no-renames", "--no-abbrev", "--diff-filter=AMT"])?;
    if !out.status.success() {
        // No HEAD yet: compare against the empty tree.
        let out = git_raw(
            project,
            ["diff", "--cached", "--raw", "-z", "--no-renames", "--no-abbrev", "--diff-filter=AMT", "4b825dc642cb6eb9a060e54bf8d69288fbee4904"],
        )?;
        if !out.status.success() {
            return Err(AppError::Message(String::from_utf8_lossy(&out.stderr).trim().to_string()));
        }
        return sizes_of(project, &out.stdout, threshold);
    }
    sizes_of(project, &out.stdout, threshold)
}

fn sizes_of(project: &str, raw: &[u8], threshold: u64) -> AppResult<Vec<LargeStagedFile>> {
    // `:<mode> <mode> <old> <new> <status>\0<path>\0` per entry.
    let text = String::from_utf8_lossy(raw);
    let mut parts = text.split('\0');
    let mut entries: Vec<(String, String)> = Vec::new();
    while let Some(meta) = parts.next() {
        if !meta.starts_with(':') {
            continue;
        }
        let Some(path) = parts.next() else { break };
        let f: Vec<&str> = meta.split(' ').collect();
        if f.len() >= 4 {
            entries.push((f[3].to_string(), path.to_string()));
        }
    }
    if entries.is_empty() {
        return Ok(Vec::new());
    }
    let mut child = git_command()
        .args(["cat-file", "--batch-check=%(objectsize) %(rest)"])
        .current_dir(project)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()?;
    let mut stdin = child.stdin.take().ok_or_else(|| AppError::Message("no stdin".into()))?;
    let input: String = entries.iter().map(|(oid, path)| format!("{oid} {}\n", path.replace('\n', " "))).collect();
    // A thread writes so a long list cannot fill the pipe both ways and stall.
    let writer = std::thread::spawn(move || {
        let _ = stdin.write_all(input.as_bytes());
    });
    let output = child.wait_with_output()?;
    let _ = writer.join();
    let mut found = Vec::new();
    for line in String::from_utf8_lossy(&output.stdout).lines() {
        let Some((size, path)) = line.split_once(' ') else { continue };
        if let Ok(size) = size.parse::<u64>() {
            if size >= threshold {
                found.push(LargeStagedFile { path: path.to_string(), size });
            }
        }
    }
    found.sort_by(|a, b| b.size.cmp(&a.size).then_with(|| a.path.cmp(&b.path)));
    Ok(found)
}

/// Staged files of at least `threshold` bytes, biggest first.
pub async fn git_large_staged(path: String, threshold: u64) -> Result<Vec<LargeStagedFile>, String> {
    tokio::task::spawn_blocking(move || large_staged(&path, threshold).map_err(|e| e.to_string()))
        .await
        .map_err(|e| e.to_string())?
}

/// Changed files of at least `threshold` bytes that a commit of everything (`git add -A`) would put into the history:
/// the work-tree size, with files that Git LFS filters left out. Used when nothing is staged and Commit stages it all.
pub fn large_pending(project: &str, threshold: u64) -> AppResult<Vec<LargeStagedFile>> {
    let status = git_raw(project, ["status", "--porcelain=v1", "-z", "-uall"])?;
    if !status.status.success() {
        return Err(AppError::Message(String::from_utf8_lossy(&status.stderr).trim().to_string()));
    }
    let top = git_raw(project, ["rev-parse", "--show-toplevel"])?;
    let top = String::from_utf8_lossy(&top.stdout).trim().to_string();
    let top = if top.is_empty() { project.to_string() } else { top };
    let text = String::from_utf8_lossy(&status.stdout).into_owned();
    let mut parts = text.split('\0');
    let mut big: Vec<LargeStagedFile> = Vec::new();
    while let Some(entry) = parts.next() {
        if entry.len() < 4 {
            continue;
        }
        let (code, path) = entry.split_at(3);
        if code.starts_with('R') || code.starts_with('C') || code[1..2] == *"R" || code[1..2] == *"C" {
            // The next field is the old name.
            parts.next();
        }
        let Ok(meta) = std::fs::symlink_metadata(std::path::Path::new(&top).join(path)) else { continue };
        if meta.is_file() && meta.len() >= threshold {
            big.push(LargeStagedFile { path: path.to_string(), size: meta.len() });
        }
    }
    if big.is_empty() {
        return Ok(big);
    }
    // The paths from `status` are relative to the repository top, so check-attr runs from there.
    let mut child = git_command()
        .args(["check-attr", "-z", "--stdin", "filter"])
        .current_dir(&top)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()?;
    let mut stdin = child.stdin.take().ok_or_else(|| AppError::Message("no stdin".into()))?;
    let input: Vec<u8> = big.iter().flat_map(|f| f.path.bytes().chain(std::iter::once(0))).collect();
    let writer = std::thread::spawn(move || {
        let _ = stdin.write_all(&input);
    });
    let output = child.wait_with_output()?;
    let _ = writer.join();
    // `<path>\0filter\0<value>\0` per file.
    let raw = String::from_utf8_lossy(&output.stdout).into_owned();
    let mut fields = raw.split('\0');
    let mut lfs = std::collections::HashSet::new();
    while let (Some(path), Some(_attr), Some(value)) = (fields.next(), fields.next(), fields.next()) {
        if value == "lfs" {
            lfs.insert(path.to_string());
        }
    }
    big.retain(|f| !lfs.contains(&f.path));
    big.sort_by(|a, b| b.size.cmp(&a.size).then_with(|| a.path.cmp(&b.path)));
    Ok(big)
}

/// Files a commit of everything would add that are at least `threshold` bytes, biggest first.
pub async fn git_large_pending(path: String, threshold: u64) -> Result<Vec<LargeStagedFile>, String> {
    tokio::task::spawn_blocking(move || large_pending(&path, threshold).map_err(|e| e.to_string()))
        .await
        .map_err(|e| e.to_string())?
}

#[cfg(test)]
mod git_blob_tests {
    use super::*;
    use std::fs;
    use std::path::{Path, PathBuf};

    fn sh(dir: &Path, args: &[&str]) -> String {
        let base = ["-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false", "-c", "core.autocrlf=false"];
        let all: Vec<&str> = base.iter().copied().chain(args.iter().copied()).collect();
        crate::git_helpers::git_cmd(dir.to_str().unwrap(), all).unwrap()
    }

    struct Repo {
        root: PathBuf,
        dir: PathBuf,
    }

    impl Repo {
        fn new(name: &str) -> Repo {
            let root = std::env::temp_dir().join(format!("godothub-gitblob-{name}-{}", std::process::id()));
            let _ = fs::remove_dir_all(&root);
            let dir = root.join("repo");
            fs::create_dir_all(&dir).unwrap();
            sh(&dir, &["init", "-q"]);
            Repo { root, dir }
        }
        fn p(&self) -> String {
            self.dir.to_str().unwrap().to_string()
        }
        fn write(&self, file: &str, body: &[u8]) {
            let t = self.dir.join(file);
            fs::create_dir_all(t.parent().unwrap()).unwrap();
            fs::write(t, body).unwrap();
        }
        fn blob(&self, file: &str, rev: &str) -> BlobInfo {
            read_blob(&self.p(), file, rev, BLOB_CAP).unwrap()
        }
    }

    impl Drop for Repo {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.root);
        }
    }

    fn png() -> Vec<u8> {
        let mut v = vec![0x89, b'P', b'N', b'G', 0x0d, 0x0a, 0x1a, 0x0a];
        v.extend((0..2000u32).map(|i| (i % 251) as u8));
        v
    }

    #[test]
    fn git_blob_reads_worktree_index_and_commit() {
        let r = Repo::new("revs");
        let old = png();
        r.write("a.png", &old);
        sh(&r.dir, &["add", "."]);
        sh(&r.dir, &["commit", "-q", "-m", "one"]);
        let mut new = old.clone();
        new.extend([1, 2, 3]);
        r.write("a.png", &new);
        let head = r.blob("a.png", "HEAD");
        assert!(head.exists && !head.is_lfs_pointer);
        assert_eq!(head.bytes.as_deref(), Some(old.as_slice()));
        assert_eq!(head.size, old.len() as u64);
        let idx = r.blob("a.png", ":0");
        assert_eq!(idx.bytes.as_deref(), Some(old.as_slice()));
        let wt = r.blob("a.png", "WORKTREE");
        assert_eq!(wt.bytes.as_deref(), Some(new.as_slice()));
        assert_eq!(wt.size, new.len() as u64);
    }

    #[test]
    fn git_blob_absent_sides_do_not_exist() {
        let r = Repo::new("absent");
        // No commits at all, file untracked.
        r.write("a.png", &png());
        assert!(!r.blob("a.png", "").exists);
        assert!(!r.blob("a.png", "HEAD").exists);
        assert!(!r.blob("a.png", ":0").exists);
        assert!(r.blob("a.png", "WORKTREE").exists);
        assert!(!r.blob("missing.png", "WORKTREE").exists);
        sh(&r.dir, &["add", "."]);
        sh(&r.dir, &["commit", "-q", "-m", "one"]);
        // Parent of the root commit, a file that is not in that commit, a file deleted from the disk.
        assert!(!r.blob("a.png", "HEAD^").exists);
        assert!(!r.blob("nope.png", "HEAD").exists);
        fs::remove_file(r.dir.join("a.png")).unwrap();
        assert!(!r.blob("a.png", "WORKTREE").exists);
        assert!(r.blob("a.png", "HEAD").exists);
    }

    #[test]
    fn git_blob_over_the_cap_returns_the_size_without_bytes() {
        let r = Repo::new("cap");
        r.write("big.bin", &vec![7u8; 5000]);
        sh(&r.dir, &["add", "."]);
        let idx = read_blob(&r.p(), "big.bin", ":0", 4000).unwrap();
        assert!(idx.exists && idx.bytes.is_none());
        assert_eq!(idx.size, 5000);
        let wt = read_blob(&r.p(), "big.bin", "WORKTREE", 4000).unwrap();
        assert!(wt.bytes.is_none());
        assert_eq!(wt.size, 5000);
        let ok = read_blob(&r.p(), "big.bin", "WORKTREE", 5000).unwrap();
        assert_eq!(ok.bytes.map(|b| b.len()), Some(5000));
    }

    const POINTER: &str = "version https://git-lfs.github.com/spec/v1\noid sha256:4d7a214614ab2935c943f9e0ff69d22eadbb8f32b1258daaa5e2ca24d17e2393\nsize 12345678\n";

    #[test]
    fn git_blob_lfs_pointer_is_reported_with_the_real_size() {
        let r = Repo::new("lfs");
        r.write("big.psd", POINTER.as_bytes());
        sh(&r.dir, &["add", "."]);
        sh(&r.dir, &["commit", "-q", "-m", "p"]);
        for rev in ["HEAD", ":0", "WORKTREE"] {
            let b = r.blob("big.psd", rev);
            assert!(b.exists && b.is_lfs_pointer, "{rev}");
            assert!(b.bytes.is_none());
            assert_eq!(b.size, 12_345_678);
        }
    }

    #[test]
    fn git_blob_pointer_parser_is_strict() {
        assert_eq!(parse_lfs_pointer(POINTER.as_bytes()), Some(12_345_678));
        assert_eq!(parse_lfs_pointer(b"version https://git-lfs.github.com/spec/v1\nsize 5\n"), None);
        assert_eq!(parse_lfs_pointer(b"hello\noid sha256:aa\nsize 5\n"), None);
        assert_eq!(parse_lfs_pointer(&png()), None);
        assert_eq!(parse_lfs_pointer(b""), None);
    }

    #[test]
    fn git_blob_bad_revision_is_an_error() {
        let r = Repo::new("bad");
        r.write("a.png", &png());
        sh(&r.dir, &["add", "."]);
        sh(&r.dir, &["commit", "-q", "-m", "one"]);
        assert!(read_blob(&r.p(), "a.png", "no-such-branch", BLOB_CAP).is_err());
    }

    #[test]
    fn git_blob_large_staged_lists_only_staged_files_over_the_threshold() {
        let r = Repo::new("large");
        // No commits yet: the empty tree is the base.
        r.write("big.bin", &vec![1u8; 3000]);
        r.write("small.bin", &vec![2u8; 100]);
        r.write("unstaged.bin", &vec![3u8; 9000]);
        sh(&r.dir, &["add", "big.bin", "small.bin"]);
        let found = large_staged(&r.p(), 2000).unwrap();
        assert_eq!(found, vec![LargeStagedFile { path: "big.bin".into(), size: 3000 }]);
        sh(&r.dir, &["commit", "-q", "-m", "one"]);
        assert!(large_staged(&r.p(), 2000).unwrap().is_empty());
        // A staged LFS pointer is small, whatever the real file weighs.
        r.write("pointed.psd", POINTER.as_bytes());
        r.write("bigger.bin", &vec![4u8; 4000]);
        sh(&r.dir, &["add", "."]);
        let found = large_staged(&r.p(), 2000).unwrap();
        assert_eq!(found.iter().map(|f| f.path.as_str()).collect::<Vec<_>>(), vec!["unstaged.bin", "bigger.bin"]);
    }

    #[test]
    fn git_blob_large_pending_measures_what_a_commit_of_everything_adds() {
        let r = Repo::new("pending");
        r.write("small.txt", b"hi");
        sh(&r.dir, &["add", "."]);
        sh(&r.dir, &["commit", "-q", "-m", "one"]);
        r.write("big.bin", &vec![1u8; 3000]);
        r.write("sub dir/bigger.bin", &vec![2u8; 5000]);
        r.write("small.txt", b"changed");
        r.write("tracked.psd", &vec![3u8; 7000]);
        r.write(".gitattributes", b"*.psd filter=lfs diff=lfs merge=lfs -text\n");
        let found = large_pending(&r.p(), 2000).unwrap();
        let names: Vec<&str> = found.iter().map(|f| f.path.as_str()).collect();
        assert_eq!(names, vec!["sub dir/bigger.bin", "big.bin"]);
        assert_eq!(found[0].size, 5000);
        assert!(large_pending(&r.p(), 100_000).unwrap().is_empty());
        // A deleted file is not measured.
        fs::remove_file(r.dir.join("big.bin")).unwrap();
        let names: Vec<String> = large_pending(&r.p(), 2000).unwrap().into_iter().map(|f| f.path).collect();
        assert_eq!(names, vec!["sub dir/bigger.bin".to_string()]);
    }
}
