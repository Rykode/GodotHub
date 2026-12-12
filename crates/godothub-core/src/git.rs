use crate::git_helpers;
use serde::{Deserialize, Serialize};
use std::collections::{HashMap, HashSet};
use std::fs;
use std::path::{Path, PathBuf};

#[cfg(any(target_os = "windows", target_os = "macos"))]
use std::process::Command;

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct GitStatus {
    pub branch: Option<String>,
    pub has_uncommitted: bool,
    pub is_repo: bool,
    pub ahead: Option<u32>,
    pub behind: Option<u32>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct GitLogEntry {
    pub hash: String,
    pub parents: Vec<String>,
    pub message: String,
    pub author: String,
    pub date: String,
}

/// A commit's own time (committer date, unix seconds) and its parents, in the order git lists them.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct CommitTime {
    pub hash: String,
    pub timestamp: i64,
    pub parents: Vec<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct GitBranchInfo {
    pub name: String,
    pub is_current: bool,
    pub has_upstream: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct GitStashEntry {
    pub index: usize,
    pub message: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct GitChangedFile {
    pub path: String,
    pub status: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct GitRemoteInfo {
    pub name: String,
    pub web_url: String,
    pub repo_name: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct GitAheadBehind {
    pub ahead: usize,
    pub behind: usize,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct GitCommitFile {
    pub path: String,
    pub status: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct GitCommitDetails {
    pub hash: String,
    pub message: String,
    pub author: String,
    pub date: String,
    pub files: Vec<GitCommitFile>,
    pub diff: GitDiffResult,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct GitInitOutcome {
    pub initialized: bool,
    pub committed: bool,
    pub branch: Option<String>,
    pub warning: Option<String>,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct GitInitOptions {
    #[serde(default = "default_true")]
    pub gitignore: bool,
    #[serde(default = "default_true")]
    pub gitattributes: bool,
    #[serde(default)]
    pub readme: bool,
    #[serde(default)]
    pub license: Option<String>,
}

fn default_true() -> bool {
    true
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct GitWorktree {
    pub path: String,
    pub branch: Option<String>,
    pub head: String,
    pub has_uncommitted: bool,
    pub is_main: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct GitDiffResult {
    pub hunks: Vec<GitDiffHunk>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct GitDiffHunk {
    pub old_start: u32,
    pub old_lines: u32,
    pub new_start: u32,
    pub new_lines: u32,
    pub lines: Vec<GitDiffLine>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct GitDiffLine {
    pub kind: String,
    pub content: String,
}

fn check_is_repo(path: &str) -> bool {
    let dir = PathBuf::from(path);
    let mut current = Some(dir.as_path());
    while let Some(p) = current {
        if p.join(".git").exists() {
            return true;
        }
        current = p.parent();
    }
    false
}

fn parent_repo(path: &str) -> Option<PathBuf> {
    let dir = PathBuf::from(path);
    let parent = dir.parent()?;
    if parent.as_os_str().is_empty() {
        return None;
    }
    if parent.join(".git").exists() {
        Some(parent.to_path_buf())
    } else {
        None
    }
}

fn friendly_git_error(stderr: &str, path: &str) -> String {
    let lower = stderr.to_lowercase();

    if lower.contains("xcode-select")
        || lower.contains("no developer tools")
        || lower.contains("command line developer tools")
    {
        return format!(
            concat!(
                "macOS needs the Xcode Command Line Tools before Git will run.\n\n",
                "Install them, then initialize the repository from the Git panel:\n",
                "  xcode-select --install\n\n",
                "Raw error:\n{}",
            ),
            stderr.trim()
        );
    }
    if lower.contains("please tell me who you are")
        || (lower.contains("user.email") && lower.contains("user.name"))
    {
        return format!(
            concat!(
                "Git doesn't know who you are yet, so it couldn't commit.\n\n",
                "Set your identity, then commit from the Git panel:\n",
                "  git config --global user.name \"Your Name\"\n",
                "  git config --global user.email \"you@example.com\"\n\n",
                "Raw error:\n{}",
            ),
            stderr.trim()
        );
    }

    if lower.contains("host key verification failed") {
        return format!(
            concat!(
                "SSH host key not verified.\n\n",
                "This happens when connecting to a server for the first time.\n",
                "To fix it, open a terminal and run:\n",
                "  ssh -T git@github.com\n",
                "(or your hosting provider). Type 'yes' to accept the key.\n\n",
                "Raw error:\n{}",
            ),
            stderr.trim()
        );
    }
    if lower.contains("publickey") || (lower.contains("permission denied") && lower.contains("could not read from remote")) {
        return format!(
            concat!(
                "SSH authentication failed.\n\n",
                "Your SSH key isn't set up correctly. To fix it:\n",
                "  1. Generate a key: ssh-keygen -t ed25519\n",
                "  2. Add it to your SSH agent: ssh-add ~/.ssh/id_ed25519\n",
                "  3. Add the public key to your Git hosting account\n\n",
                "Raw error:\n{}",
            ),
            stderr.trim()
        );
    }
    if lower.contains("connection refused") {
        return format!(
            concat!(
                "Connection refused.\n\n",
                "The remote server is not reachable.\n\n",
                "Raw error:\n{}",
            ),
            stderr.trim()
        );
    }
    if lower.contains("could not resolve host") {
        return format!(
            concat!(
                "Could not resolve hostname.\n\n",
                "The remote server address couldn't be found.\n\n",
                "Raw error:\n{}",
            ),
            stderr.trim()
        );
    }
    if lower.contains("timed out") || lower.contains("timeout") {
        return format!(
            concat!(
                "Connection timed out.\n\n",
                "The server took too long to respond.\n\n",
                "Raw error:\n{}",
            ),
            stderr.trim()
        );
    }
    if lower.contains("could not read from remote") || lower.contains("repository not found") {
        return format!(
            concat!(
                "Remote repository not found.\n\n",
                "The remote URL may be wrong or you don't have access.\n",
                "Check the URL with: git remote -v\n\n",
                "Raw error:\n{}",
            ),
            stderr.trim()
        );
    }
    if lower.contains("authentication failed") {
        return format!(
            concat!(
                "Authentication failed.\n\n",
                "If you're using HTTPS, your credentials may be wrong or expired.\n",
                "To switch to SSH, run:\n",
                "  git remote set-url origin git@github.com:user/repo.git\n\n",
                "Raw error:\n{}",
            ),
            stderr.trim()
        );
    }
    if lower.contains("merge conflict")
        || (lower.contains("conflict") && lower.contains("merge"))
        || lower.contains("automatic merge failed")
    {
        let conflicted = get_merge_conflict_files_for_path_internal(path).unwrap_or_default();
        if !conflicted.is_empty() {
            let files_list = conflicted.join("\n  · ");
            return format!(
                concat!(
                    "Merge conflicts detected.\n\n",
                    "The following files have conflicts:\n",
                    "  · {}\n\n",
                    "You can resolve them using the conflict resolver below,\n",
                    "or by opening a terminal and editing each file manually.\n",
                    "After resolving, stage and commit the changes.\n\n",
                    "Raw error:\n{}",
                ),
                files_list,
                stderr.trim()
            );
        }
        return format!(
            concat!(
                "Merge conflicts detected.\n\n",
                "There are conflicts that need to be resolved before the merge can complete.\n",
                "Open a terminal in the project folder and use 'git status' to see them.\n\n",
                "Raw error:\n{}",
            ),
            stderr.trim()
        );
    }
    if lower.contains("non-fast-forward")
        || lower.contains("[rejected]")
        || (lower.contains("failed to push") && lower.contains("fetch first"))
    {
        return format!(
            concat!(
                "Push rejected, your local branch is behind the remote.\n\n",
                "Use the Pull button first to get the latest changes, then try pushing again.\n\n",
                "Raw error:\n{}",
            ),
            stderr.trim()
        );
    }
    format!(
        concat!("Git operation failed.\n\n", "Raw error:\n{}",),
        stderr.trim()
    )
}

fn friendly_cmd(path: &str, args: &[&str]) -> Result<String, String> {
    let output = git_helpers::git_raw(path, args).map_err(|e| e.to_string())?;
    if !output.status.success() {
        let mut text = git_helpers::output_stderr(&output);
        let out = git_helpers::output_stdout(&output);
        if !out.trim().is_empty() {
            text.push('\n');
            text.push_str(&out);
        }
        return Err(friendly_git_error(&text, path));
    }
    Ok(git_helpers::output_stdout(&output).trim().to_string())
}

fn get_merge_conflict_files_for_path_internal(path: &str) -> Result<Vec<String>, String> {
    if !check_is_repo(path) {
        return Err("Not a git repository".into());
    }
    crate::git_ops::unmerged_files(path, &[])
}

fn repo_base_name(url: &str) -> String {
    let trimmed = url.trim().trim_end_matches(['/', '\\']).trim_end_matches(".git");
    // scp style `git@host:repo.git` has no slash, so the colon ends the host part too.
    let last = trimmed.rsplit(['/', '\\', ':']).next().unwrap_or("");
    let name: String = last.chars().filter(|c| !"<>:\"|?*".contains(*c) && !c.is_control()).collect();
    let name = name.trim().trim_end_matches('.');
    if name.is_empty() { "repo".to_string() } else { name.to_string() }
}

fn get_git_status_for_path(path: &str) -> GitStatus {
    if !check_is_repo(path) {
        return GitStatus {
            branch: None,
            has_uncommitted: false,
            is_repo: false,
            ahead: None,
            behind: None,
        };
    }

    let output = git_helpers::git_raw(path, ["--no-optional-locks", "status", "--porcelain", "--branch"]).ok();

    match output {
        Some(out) => {
            let stdout = git_helpers::output_stdout(&out);
            let mut branch: Option<String> = None;
            let mut has_uncommitted = false;
            let mut tracking = (None, None);

            for (i, line) in stdout.lines().enumerate() {
                let trimmed = line.trim();
                if trimmed.is_empty() {
                    continue;
                }
                if i == 0 && trimmed.starts_with("## ") {
                    let branch_info = &trimmed[3..];
                    tracking = parse_branch_tracking(trimmed);
                    branch = parse_branch_name(branch_info);
                } else {
                    has_uncommitted = true;
                }
            }
            GitStatus {
                branch,
                has_uncommitted,
                is_repo: true,
                ahead: tracking.0,
                behind: tracking.1,
            }
        }
        None => GitStatus {
            branch: None,
            has_uncommitted: false,
            is_repo: true,
            ahead: None,
            behind: None,
        },
    }
}

/// The branch name from the part after `## ` in `git status --porcelain --branch`. None for a detached HEAD.
/// An unborn repo reports `No commits yet on <name>` (older git: `Initial commit on <name>`), which still names the branch.
fn parse_branch_name(branch_info: &str) -> Option<String> {
    let info = branch_info.trim();
    if info.is_empty() || info.starts_with("HEAD (no branch)") {
        return None;
    }
    let info = info
        .strip_prefix("No commits yet on ")
        .or_else(|| info.strip_prefix("Initial commit on "))
        .unwrap_or(info);
    let name = info.split("...").next().unwrap_or(info).split('[').next().unwrap_or(info).trim();
    (!name.is_empty()).then(|| name.to_string())
}

/// Ahead/behind counts from the `## branch...upstream [ahead 2, behind 1]` line of
/// `git status --porcelain --branch`. None when there is no upstream or it is gone.
fn parse_branch_tracking(line: &str) -> (Option<u32>, Option<u32>) {
    let info = line.trim();
    let info = info.strip_prefix("## ").unwrap_or(info);
    let Some((_, upstream)) = info.split_once("...") else {
        return (None, None);
    };
    let Some(start) = upstream.find('[') else {
        return (Some(0), Some(0));
    };
    let inner = upstream[start + 1..].trim_end().trim_end_matches(']');
    if inner.trim() == "gone" {
        return (None, None);
    }
    let (mut ahead, mut behind) = (0, 0);
    for part in inner.split(',').map(str::trim) {
        if let Some(n) = part.strip_prefix("ahead ") {
            ahead = n.trim().parse().unwrap_or(0);
        } else if let Some(n) = part.strip_prefix("behind ") {
            behind = n.trim().parse().unwrap_or(0);
        }
    }
    (Some(ahead), Some(behind))
}

pub async fn get_git_status(path: String) -> GitStatus {
    tokio::task::spawn_blocking(move || get_git_status_for_path(&path))
        .await
        .unwrap_or_else(|_| GitStatus {
            branch: None,
            has_uncommitted: false,
            is_repo: false,
            ahead: None,
            behind: None,
        })
}

pub async fn batch_git_status(paths: Vec<String>) -> HashMap<String, GitStatus> {
    const MAX_CONCURRENT: usize = 10;
    tokio::task::spawn_blocking(move || {
        let results = std::sync::Mutex::new(HashMap::with_capacity(paths.len()));
        for chunk in paths.chunks(MAX_CONCURRENT) {
            std::thread::scope(|s| {
                for p in chunk {
                    s.spawn(|| {
                        results
                            .lock()
                            .unwrap()
                            .insert(p.clone(), get_git_status_for_path(p));
                    });
                }
            });
        }
        results.into_inner().unwrap()
    })
    .await
    .unwrap_or_default()
}

pub async fn git_pull(path: String) -> Result<String, String> {
    tokio::task::spawn_blocking(move || {
        if !check_is_repo(&path) {
            return Err("Not a git repository".into());
        }
        friendly_cmd(&path, &["pull"])
    })
    .await
    .map_err(|e| e.to_string())?
}

pub async fn git_push(path: String, force: Option<bool>) -> Result<String, String> {
    tokio::task::spawn_blocking(move || {
        if !check_is_repo(&path) {
            return Err("Not a git repository".into());
        }
        let mut args = vec!["push"];
        if force.unwrap_or(false) {
            args.push("--force-with-lease");
        }
        friendly_cmd(&path, &args)
    })
    .await
    .map_err(|e| e.to_string())?
}

pub async fn git_log_entries(path: String) -> Result<Vec<GitLogEntry>, String> {
    tokio::task::spawn_blocking(move || log_entries(&path))
        .await
        .map_err(|e| e.to_string())?
}

pub(crate) fn log_entries(path: &str) -> Result<Vec<GitLogEntry>, String> {
    {
        let path = path.to_string();
        if !check_is_repo(&path) {
            return Err("Not a git repository".into());
        }
        let stdout = git_helpers::git_cmd(
            &path,
            [
                "log",
                "--max-count=100",
                "--topo-order",
                "--format=%H|||%P|||%an|||%ar|||%s",
                // GodotHub's own snapshot refs are not history.
                "--exclude=refs/godothub/*",
                "--all",
            ],
        )
        .map_err(|e| e.to_string())?;

        let entries: Vec<GitLogEntry> = stdout
            .lines()
            .filter(|l| !l.trim().is_empty())
            .filter_map(|line| {
                let parts: Vec<&str> = line.splitn(5, "|||").collect();
                if parts.len() < 5 {
                    return None;
                }
                Some(GitLogEntry {
                    hash: parts[0].to_string(),
                    parents: parts[1].split_whitespace().map(|p| p.to_string()).collect(),
                    author: parts[2].to_string(),
                    date: parts[3].to_string(),
                    message: parts[4].to_string(),
                })
            })
            .collect();

        Ok(entries)
    }
}

/// The time and parents of each of [`hashes`], found in one git call per 200. Anything that is not a hex object name, or that
/// the repository does not have, is left out of the answer.
pub async fn git_commit_times(path: String, hashes: Vec<String>) -> Result<Vec<CommitTime>, String> {
    tokio::task::spawn_blocking(move || commit_times(&path, &hashes))
        .await
        .map_err(|e| e.to_string())?
}

pub(crate) fn commit_times(path: &str, hashes: &[String]) -> Result<Vec<CommitTime>, String> {
    if !check_is_repo(path) {
        return Err("Not a git repository".into());
    }
    let valid: Vec<&String> = hashes
        .iter()
        .filter(|h| (4..=64).contains(&h.len()) && h.bytes().all(|b| b.is_ascii_hexdigit()))
        .collect();
    let mut out = Vec::with_capacity(valid.len());
    for chunk in valid.chunks(200) {
        let mut args: Vec<&str> = vec!["log", "--no-walk=unsorted", "--ignore-missing", "--format=%H %ct %P"];
        args.extend(chunk.iter().map(|h| h.as_str()));
        let stdout = git_helpers::git_cmd(path, args).map_err(|e| e.to_string())?;
        for line in stdout.lines() {
            let mut parts = line.split_whitespace();
            let (Some(hash), Some(time)) = (parts.next(), parts.next()) else {
                continue;
            };
            let Ok(timestamp) = time.parse::<i64>() else {
                continue;
            };
            out.push(CommitTime {
                hash: hash.to_string(),
                timestamp,
                parents: parts.map(|p| p.to_string()).collect(),
            });
        }
    }
    Ok(out)
}

pub(crate) fn to_web_url(url: &str) -> String {
    let url = url.trim_end_matches('/').trim_end_matches(".git").trim_end_matches('/');
    if let Some(rest) = url.strip_prefix("ssh://") {
        // The port is the ssh port, which means nothing for the web address.
        if let Some((authority, path)) = rest.split_once('/') {
            let authority = authority.rsplit_once('@').map(|(_, h)| h).unwrap_or(authority);
            let host = authority.split(':').next().unwrap_or(authority);
            return format!("https://{}/{}", host, path.trim_start_matches('/'));
        }
    }
    if !url.contains("://") {
        // scp style: `user@host:path`
        if let Some((user_host, path)) = url.split_once(':') {
            if let Some((_, host)) = user_host.rsplit_once('@') {
                if !host.is_empty() && !host.contains('/') && !host.contains('\\') {
                    return format!("https://{}/{}", host, path.trim_start_matches('/'));
                }
            }
        }
    }
    if let Some((scheme, rest)) = url.split_once("://").filter(|(s, _)| s.eq_ignore_ascii_case("https") || s.eq_ignore_ascii_case("http")) {
        // `user:token@host` must never reach the screen or the browser.
        let (authority, path) = rest.split_once('/').map(|(a, p)| (a, format!("/{p}"))).unwrap_or((rest, String::new()));
        let host = authority.rsplit_once('@').map(|(_, h)| h).unwrap_or(authority);
        return format!("{}://{}{}", scheme.to_ascii_lowercase(), host, path);
    }
    if let Some(rest) = url.strip_prefix("git://") {
        return format!("https://{}", rest);
    }
    url.to_string()
}

fn repo_label(url: &str) -> String {
    let web = to_web_url(url);
    let path = web.split("://").nth(1).unwrap_or(&web);
    let segments: Vec<&str> = path.split('/').skip(1).filter(|s| !s.is_empty()).collect();
    match segments.last() {
        Some(last) => last.to_string(),
        None => repo_base_name(url),
    }
}

pub async fn git_ahead_behind(path: String) -> Result<Option<GitAheadBehind>, String> {
    tokio::task::spawn_blocking(move || {
        if !check_is_repo(&path) {
            return Err("Not a git repository".into());
        }
        let upstream = git_helpers::git_cmd(&path, ["rev-parse", "--abbrev-ref", "@{upstream}"])
            .ok()
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty() && s != "@{upstream}");
        let Some(upstream) = upstream else {
            return Ok(None);
        };
        let out = git_helpers::git_cmd(
            &path,
            [
                "rev-list",
                "--left-right",
                "--count",
                &format!("{}...HEAD", upstream),
                "--",
            ],
        )
        .map_err(|e| e.to_string())?;
        let parts: Vec<&str> = out.split_whitespace().collect();
        if parts.len() < 2 {
            return Ok(None);
        }
        Ok(Some(GitAheadBehind {
            behind: parts[0].parse().unwrap_or(0),
            ahead: parts[1].parse().unwrap_or(0),
        }))
    })
    .await
    .map_err(|e| e.to_string())?
}

pub async fn git_show_commit(path: String, hash: String) -> Result<GitCommitDetails, String> {
    tokio::task::spawn_blocking(move || {
        if !check_is_repo(&path) {
            return Err("Not a git repository".into());
        }
        check_ref_name(&hash)?;
        let meta =
            git_helpers::git_cmd(&path, ["show", "-s", "--format=%H|||%an|||%ar|||%s", &hash, "--"])
                .map_err(|e| e.to_string())?;
        let mut parts = meta.splitn(4, "|||");
        let hash = parts.next().unwrap_or(&hash).to_string();
        let author = parts.next().unwrap_or("").to_string();
        let date = parts.next().unwrap_or("").to_string();
        let message = parts.next().unwrap_or("").to_string();

        let files_out = git_helpers::git_cmd(&path, ["-c", "core.quotepath=false", "show", "--name-status", "--format=", &hash, "--"])
            .map_err(|e| e.to_string())?;
        let files: Vec<GitCommitFile> = files_out
            .lines()
            .filter(|l| !l.trim().is_empty())
            .filter_map(|l| {
                let mut it = l.split('\t');
                let status = it.next()?.to_string();
                let path = it.next_back()?.to_string();
                Some(GitCommitFile { path, status })
            })
            .collect();

        let out = git_helpers::git_raw(&path, ["show", "--no-color", &hash, "--"])
            .map_err(|e| e.to_string())?;
        let stdout = git_helpers::output_stdout(&out);

        Ok(GitCommitDetails {
            hash,
            message,
            author,
            date,
            files,
            diff: parse_diff_text(&stdout),
        })
    })
    .await
    .map_err(|e| e.to_string())?
}

pub async fn git_list_remotes(path: String) -> Result<Vec<GitRemoteInfo>, String> {
    tokio::task::spawn_blocking(move || {
        if !check_is_repo(&path) {
            return Err("Not a git repository".into());
        }
        let stdout = git_helpers::git_cmd(&path, ["remote", "-v"]).map_err(|e| e.to_string())?;
        let mut seen = HashSet::new();
        let mut remotes = Vec::new();
        for line in stdout.lines() {
            // `name<TAB>url (fetch)`: the url may hold spaces, so only the trailing `(fetch)` is cut off.
            let Some((name, rest)) = line.split_once('\t') else {
                continue;
            };
            let url = rest.rsplit_once(" (").map(|(u, _)| u).unwrap_or(rest).trim();
            if name.is_empty() || url.is_empty() {
                continue;
            }
            if !seen.insert(name.to_string()) {
                continue;
            }
            let url = url.to_string();
            remotes.push(GitRemoteInfo {
                web_url: to_web_url(&url),
                repo_name: repo_label(&url),
                name: name.to_string(),
            });
        }
        Ok(remotes)
    })
    .await
    .map_err(|e| e.to_string())?
}

pub async fn git_fetch(path: String) -> Result<String, String> {
    tokio::task::spawn_blocking(move || {
        if !check_is_repo(&path) {
            return Err("Not a git repository".into());
        }
        git_helpers::git_cmd(&path, ["fetch"]).map_err(|e| e.to_string())
    })
    .await
    .map_err(|e| e.to_string())?
}

pub async fn git_list_branches(path: String) -> Result<Vec<GitBranchInfo>, String> {
    tokio::task::spawn_blocking(move || {
        if !check_is_repo(&path) {
            return Err("Not a git repository".into());
        }
        let stdout = git_helpers::git_cmd(
            &path,
            [
                "branch",
                "--format=%(refname:short)|||%(HEAD)|||%(upstream:short)",
            ],
        )
        .map_err(|e| e.to_string())?;

        let branches: Vec<GitBranchInfo> = stdout
            .lines()
            .filter(|l| !l.trim().is_empty())
            .filter_map(|line| {
                let parts: Vec<&str> = line.splitn(3, "|||").collect();
                if parts.len() < 3 {
                    return None;
                }
                if parts[0].starts_with('(') {
                    return None;
                }
                Some(GitBranchInfo {
                    name: parts[0].to_string(),
                    is_current: parts[1].trim() == "*",
                    has_upstream: !parts[2].trim().is_empty(),
                })
            })
            .collect();

        Ok(branches)
    })
    .await
    .map_err(|e| e.to_string())?
}

fn check_ref_name(name: &str) -> Result<(), String> {
    if crate::git_ops::bad_name(name) {
        return Err(format!("Not a valid name: {name}"));
    }
    Ok(())
}

fn default_publish_remote(path: &str) -> Result<String, String> {
    let out = git_helpers::git_cmd(path, ["remote"]).map_err(|e| e.to_string())?;
    let remotes: Vec<String> = out
        .lines()
        .map(|line| line.trim().to_string())
        .filter(|line| !line.is_empty())
        .collect();
    if let Some(origin) = remotes.iter().find(|r| r.as_str() == "origin") {
        return Ok(origin.clone());
    }
    remotes
        .into_iter()
        .next()
        .ok_or_else(|| "No git remote is configured for this project".to_string())
}

pub async fn git_branch_publish(path: String, name: String) -> Result<(), String> {
    tokio::task::spawn_blocking(move || {
        if !check_is_repo(&path) {
            return Err("Not a git repository".into());
        }
        check_ref_name(&name)?;
        let remote = default_publish_remote(&path)?;
        git_helpers::git_cmd(&path, ["push", "-u", &remote, "--", &name]).map_err(|e| e.to_string())?;
        Ok(())
    })
    .await
    .map_err(|e| e.to_string())?
}

pub async fn git_switch_branch(path: String, name: String) -> Result<(), String> {
    tokio::task::spawn_blocking(move || {
        if !check_is_repo(&path) {
            return Err("Not a git repository".into());
        }
        check_ref_name(&name)?;
        git_helpers::git_cmd(&path, ["switch", &name]).map_err(|e| e.to_string())?;
        Ok(())
    })
    .await
    .map_err(|e| e.to_string())?
}

pub async fn git_create_branch(path: String, name: String) -> Result<(), String> {
    tokio::task::spawn_blocking(move || {
        if !check_is_repo(&path) {
            return Err("Not a git repository".into());
        }
        check_ref_name(&name)?;
        git_helpers::git_cmd(&path, ["branch", "--", &name]).map_err(|e| e.to_string())?;
        Ok(())
    })
    .await
    .map_err(|e| e.to_string())?
}

pub async fn git_delete_branch(path: String, name: String) -> Result<(), String> {
    tokio::task::spawn_blocking(move || {
        if !check_is_repo(&path) {
            return Err("Not a git repository".into());
        }
        check_ref_name(&name)?;
        git_helpers::git_cmd(&path, ["branch", "-d", "--", &name]).map_err(|e| e.to_string())?;
        Ok(())
    })
    .await
    .map_err(|e| e.to_string())?
}

pub async fn git_stash_push(path: String, paths: Option<Vec<String>>) -> Result<String, String> {
    tokio::task::spawn_blocking(move || {
        if !check_is_repo(&path) {
            return Err("Not a git repository".into());
        }
        let mut args: Vec<&str> = vec!["stash", "push", "--include-untracked"];
        if let Some(files) = &paths {
            if files.is_empty() {
                return Err("No files selected to stash".into());
            }
            args.push("--");
            for file in files {
                args.push(file.as_str());
            }
        }
        git_helpers::git_cmd(&path, &args).map_err(|e| e.to_string())
    })
    .await
    .map_err(|e| e.to_string())?
}

pub async fn git_stash_list(path: String) -> Result<Vec<GitStashEntry>, String> {
    tokio::task::spawn_blocking(move || {
        if !check_is_repo(&path) {
            return Err("Not a git repository".into());
        }
        let stdout = git_helpers::git_cmd(&path, ["stash", "list"]).map_err(|e| e.to_string())?;

        let stashes: Vec<GitStashEntry> = stdout
            .lines()
            .filter(|l| !l.trim().is_empty())
            .filter_map(|line| {
                if let Some(rest) = line.strip_prefix("stash@{") {
                    let parts: Vec<&str> = rest.splitn(2, '}').collect();
                    if parts.len() == 2 {
                        let index = parts[0].parse::<usize>().ok()?;
                        let message = parts[1].trim_start_matches(": ").to_string();
                        return Some(GitStashEntry { index, message });
                    }
                }
                None
            })
            .collect();

        Ok(stashes)
    })
    .await
    .map_err(|e| e.to_string())?
}

pub async fn git_stash_apply(path: String, index: usize) -> Result<(), String> {
    tokio::task::spawn_blocking(move || {
        if !check_is_repo(&path) {
            return Err("Not a git repository".into());
        }
        git_helpers::git_cmd(&path, ["stash", "apply", &format!("stash@{{{}}}", index)])
            .map_err(|e| e.to_string())?;
        Ok(())
    })
    .await
    .map_err(|e| e.to_string())?
}

pub async fn git_stash_show(path: String, index: usize) -> Result<GitDiffResult, String> {
    tokio::task::spawn_blocking(move || {
        if !check_is_repo(&path) {
            return Err("Not a git repository".into());
        }
        let output = git_helpers::git_raw(
            &path,
            ["stash", "show", "-p", "--no-color", &format!("stash@{{{}}}", index)],
        )
        .map_err(|e| e.to_string())?;
        let stdout = git_helpers::output_stdout(&output);
        if stdout.trim().is_empty() {
            return Err(format!("No diff available for stash@{{{}}}", index));
        }
        Ok(parse_diff_text(&stdout))
    })
    .await
    .map_err(|e| e.to_string())?
}

pub async fn git_stash_pop(path: String, index: usize) -> Result<(), String> {
    tokio::task::spawn_blocking(move || {
        if !check_is_repo(&path) {
            return Err("Not a git repository".into());
        }
        git_helpers::git_cmd(&path, ["stash", "pop", &format!("stash@{{{}}}", index)])
            .map_err(|e| e.to_string())?;
        Ok(())
    })
    .await
    .map_err(|e| e.to_string())?
}

pub async fn git_stash_drop(path: String, index: usize) -> Result<(), String> {
    tokio::task::spawn_blocking(move || {
        if !check_is_repo(&path) {
            return Err("Not a git repository".into());
        }
        git_helpers::git_cmd(&path, ["stash", "drop", &format!("stash@{{{}}}", index)])
            .map_err(|e| e.to_string())?;
        Ok(())
    })
    .await
    .map_err(|e| e.to_string())?
}

/// Parses `git status --porcelain=v1 -z`: records are NUL separated and paths are raw (no C-style quoting, so
/// non-ASCII, quoted and tab names arrive as they are). A rename or copy is `XY new\0old`; the new path is kept.
fn parse_changed_files(stdout: &str) -> Vec<GitChangedFile> {
    crate::git_ops::parse_status(stdout)
        .into_iter()
        .map(|e| GitChangedFile {
            path: e.path,
            status: format!("{}{}", e.x, e.y),
        })
        .collect()
}

fn reroot_to_project(
    files: Vec<GitChangedFile>,
    project: &Path,
    top: &Path,
) -> Vec<GitChangedFile> {
    let Ok(prefix) = project.strip_prefix(top) else {
        return files;
    };
    if prefix.as_os_str().is_empty() {
        return files;
    }
    files
        .into_iter()
        .filter_map(|f| {
            let rel = Path::new(&f.path).strip_prefix(prefix).ok()?;
            let path = if rel.as_os_str().is_empty() {
                project.file_name()?.to_string_lossy().to_string()
            } else {
                rel.to_string_lossy().to_string()
            };
            Some(GitChangedFile {
                path,
                status: f.status,
            })
        })
        .collect()
}

fn check_ignored_files(path: &str, files: &[GitChangedFile]) -> HashSet<String> {
    use std::io::Write;
    use std::process::Stdio;
    // The names go in and come out NUL separated on stdin/stdout, so no name is ever quoted or escaped by git.
    let spawned = git_helpers::git_command()
        .args(["check-ignore", "-z", "--stdin", "--no-index"])
        .current_dir(path)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn();
    let Ok(mut child) = spawned else {
        return HashSet::new();
    };
    let writer = child.stdin.take().map(|mut stdin| {
        let mut input = Vec::new();
        for f in files {
            input.extend_from_slice(f.path.as_bytes());
            input.push(0);
        }
        // Written on a thread so a long list cannot fill git's stdout pipe while we are still writing.
        std::thread::spawn(move || {
            let _ = stdin.write_all(&input);
        })
    });
    let result = child.wait_with_output();
    if let Some(w) = writer {
        let _ = w.join();
    }
    match result {
        Ok(out) if out.status.success() => String::from_utf8_lossy(&out.stdout)
            .split('\0')
            .filter(|p| !p.is_empty())
            .map(str::to_string)
            .collect(),
        _ => HashSet::new(),
    }
}

fn status_args(nested: bool) -> &'static [&'static str] {
    if nested {
        &["status", "--porcelain=v1", "-z", "-uall", "--", "."]
    } else {
        &["status", "--porcelain=v1", "-z", "-uall"]
    }
}

pub async fn git_changed_files(path: String) -> Result<Vec<GitChangedFile>, String> {
    tokio::task::spawn_blocking(move || changed_files_blocking(&path))
        .await
        .map_err(|e| e.to_string())?
}

fn changed_files_blocking(path: &str) -> Result<Vec<GitChangedFile>, String> {
    if !check_is_repo(path) {
        return Err("Not a git repository".into());
    }
    let project = fs::canonicalize(path).unwrap_or_else(|_| PathBuf::from(path));
    let top = if project.join(".git").exists() {
        Some(project.clone())
    } else {
        git_helpers::git_cmd(path, ["rev-parse", "--show-toplevel"])
            .ok()
            .map(|s| {
                let top = PathBuf::from(s.trim());
                fs::canonicalize(&top).unwrap_or(top)
            })
    };
    let nested = matches!(&top, Some(t) if *t != project);

    let stdout = git_helpers::git_cmd(path, status_args(nested)).map_err(|e| e.to_string())?;

    let mut files = parse_changed_files(&stdout);
    if nested {
        if let Some(top) = &top {
            files = reroot_to_project(files, &project, top);
        }
    }
    if !files.is_empty() {
        let ignored = check_ignored_files(path, &files);
        files.retain(|f| !ignored.contains(&f.path));
    }

    // A rename or copy is reported as `old -> new` so the app can stage and unstage both halves.
    let prefix = match (&top, nested) {
        (Some(top), true) => project.strip_prefix(top).ok().map(Path::to_path_buf),
        _ => None,
    };
    let origins: std::collections::HashMap<String, String> = crate::git_ops::parse_status(&stdout)
        .into_iter()
        .filter_map(|e| {
            let orig = e.orig?;
            match &prefix {
                Some(prefix) => {
                    let new = Path::new(&e.path).strip_prefix(prefix).ok()?;
                    let old = Path::new(&orig).strip_prefix(prefix).ok()?;
                    Some((new.to_string_lossy().replace('\\', "/"), old.to_string_lossy().replace('\\', "/")))
                }
                None => Some((e.path, orig)),
            }
        })
        .collect();
    for f in &mut files {
        if f.status.contains('R') || f.status.contains('C') {
            if let Some(old) = origins.get(&f.path) {
                f.path = format!("{old} -> {}", f.path);
            }
        }
    }

    Ok(files)
}

pub async fn git_discard_changes(path: String, remove_untracked: bool) -> Result<(), String> {
    tokio::task::spawn_blocking(move || {
        if !check_is_repo(&path) {
            return Err("Not a git repository".into());
        }
        // Revert tracked files (staged and unstaged) to HEAD. Fall back to a
        // worktree-only restore when there is no HEAD yet (unborn branch).
        if let Err(first) = git_helpers::git_cmd(&path, ["restore", "--staged", "--worktree", "."]) {
            if git_helpers::git_cmd(&path, ["rev-parse", "--verify", "-q", "HEAD"]).is_ok() {
                return Err(first.to_string());
            }
            git_helpers::git_cmd(&path, ["restore", "."]).map_err(|e| e.to_string())?;
        }
        if remove_untracked {
            git_helpers::git_cmd(&path, ["clean", "-fd"]).map_err(|e| e.to_string())?;
        }
        Ok(())
    })
    .await
    .map_err(|e| e.to_string())?
}

pub async fn git_discard_file(path: String, file_path: String) -> Result<(), String> {
    tokio::task::spawn_blocking(move || {
        if !check_is_repo(&path) {
            return Err("Not a git repository".into());
        }
        // Untracked, staged-new and renamed files have nothing in HEAD to restore from, so they are removed instead.
        crate::git_ops::discard_without_snapshot(&path, &file_path)
    })
    .await
    .map_err(|e| e.to_string())?
}

const GODOT_GITIGNORE: &str = "\
# Godot 4+ specific ignores
.godot/
/android/

# Godot-specific ignores
.import/
export.cfg
export_presets.cfg

# Imported translations (automatically generated from CSV files)
*.translation

# Mono-specific ignores
.mono/
data_*/
mono_crash.*.json

# Editor and export output
.vscode/
/build/
/builds/

# OS-generated files
.DS_Store
Thumbs.db

# GodotHub project metadata
.godothub.json
.godothub/
";

const GODOT_GITATTRIBUTES: &str = "\
# Normalize line endings for every file Git considers text.
* text=auto eol=lf
";

#[cfg(unix)]
fn is_executable(path: &Path) -> bool {
    use std::os::unix::fs::PermissionsExt;
    fs::metadata(path)
        .map(|m| m.is_file() && m.permissions().mode() & 0o111 != 0)
        .unwrap_or(false)
}

#[cfg(not(unix))]
fn is_executable(path: &Path) -> bool {
    path.is_file()
}

#[cfg(target_os = "windows")]
fn executable_names(name: &str) -> Vec<String> {
    std::env::var("PATHEXT")
        .unwrap_or_else(|_| ".EXE;.CMD;.BAT;.COM".to_string())
        .split(';')
        .map(|ext| ext.trim())
        .filter(|ext| !ext.is_empty())
        .map(|ext| format!("{name}{}", ext.to_lowercase()))
        .collect()
}

#[cfg(not(target_os = "windows"))]
fn executable_names(name: &str) -> Vec<String> {
    vec![name.to_string()]
}

fn git_is_available_sync() -> bool {
    let Some(path_var) = std::env::var_os("PATH") else {
        return false;
    };
    let names = executable_names("git");
    std::env::split_paths(&path_var)
        .any(|dir| names.iter().any(|name| is_executable(&dir.join(name))))
}

pub async fn git_is_available() -> bool {
    tokio::task::spawn_blocking(git_is_available_sync)
        .await
        .unwrap_or(false)
}

pub async fn git_init_project(
    path: String,
    options: Option<GitInitOptions>,
) -> Result<GitInitOutcome, String> {
    tokio::task::spawn_blocking(move || {
        let dir = PathBuf::from(&path);
        if !dir.is_dir() {
            return Err("Path does not exist".into());
        }

        if dir.join(".git").exists() {
            return Ok(GitInitOutcome {
                initialized: false,
                committed: false,
                branch: None,
                warning: None,
            });
        }

        if let Some(parent) = parent_repo(&path) {
            return Ok(GitInitOutcome {
                initialized: false,
                committed: false,
                branch: None,
                warning: Some(format!(
                    "No repository was created: the folder above this one is already a Git repository ({}). Commit the project from there instead.",
                    parent.display()
                )),
            });
        }

        if !git_is_available_sync() {
            return Err("Git isn't installed, or it isn't on your PATH.".into());
        }

        if let Err(e) = git_helpers::git_cmd(&path, ["init"]) {
            return Err(friendly_git_error(&e.to_string(), &path));
        }

        let opts = options.unwrap_or_default();

        if opts.gitignore {
            crate::project_metadata::ensure_gitignore(&dir, GODOT_GITIGNORE)
                .map_err(|e| format!("Failed to write .gitignore: {e}"))?;
        }
        if opts.gitattributes {
            let file = dir.join(".gitattributes");
            if !file.exists() {
                fs::write(&file, GODOT_GITATTRIBUTES)
                    .map_err(|e| format!("Failed to write .gitattributes: {e}"))?;
            }
        }
        if opts.readme {
            let file = dir.join("README.md");
            if !file.exists() {
                let project_name = dir
                    .file_name()
                    .map(|n| n.to_string_lossy().to_string())
                    .unwrap_or_else(|| "My Project".to_string());
                let readme = format!("# {}\n\nA Godot project\n", project_name);
                fs::write(&file, readme).map_err(|e| format!("Failed to write README.md: {e}"))?;
            }
        }
        if let Some(license_id) = &opts.license {
            let project_name = dir
                .file_name()
                .map(|n| n.to_string_lossy().to_string())
                .unwrap_or_default();
            if let Some(text) = crate::licenses::license_text(license_id, &project_name) {
                let file = dir.join("LICENSE");
                if !file.exists() {
                    fs::write(&file, text)
                        .map_err(|e| format!("Failed to write LICENSE: {e}"))?;
                }
            }
        }

        if let Err(e) = git_helpers::git_cmd(&path, ["add", "."]) {
            return Ok(GitInitOutcome {
                initialized: true,
                committed: false,
                branch: None,
                warning: Some(friendly_git_error(&e.to_string(), &path)),
            });
        }

        let commit = git_helpers::git_raw(&path, ["commit", "-m", "Initial commit"])
            .map_err(|e| e.to_string())?;
        if !commit.status.success() {
            let stderr = git_helpers::output_stderr(&commit);
            let detail = if stderr.trim().is_empty() {
                git_helpers::output_stdout(&commit)
            } else {
                stderr
            };
            return Ok(GitInitOutcome {
                initialized: true,
                committed: false,
                branch: None,
                warning: Some(friendly_git_error(&detail, &path)),
            });
        }

        let mut branch = git_helpers::git_cmd(&path, ["rev-parse", "--abbrev-ref", "HEAD"]).ok();
        if branch.as_deref() == Some("master")
            && git_helpers::git_cmd(&path, ["branch", "-M", "main"]).is_ok()
        {
            branch = Some("main".to_string());
        }

        Ok(GitInitOutcome {
            initialized: true,
            committed: true,
            branch,
            warning: None,
        })
    })
    .await
    .map_err(|e| e.to_string())?
}

pub async fn git_stage_file(path: String, file_path: String) -> Result<(), String> {
    tokio::task::spawn_blocking(move || {
        if !check_is_repo(&path) {
            return Err("Not a git repository".into());
        }
        git_helpers::git_cmd(&path, ["add", "--", &file_path]).map_err(|e| e.to_string())?;
        Ok(())
    })
    .await
    .map_err(|e| e.to_string())?
}

/// For a staged rename or copy whose new path is `file` (relative to the project folder): the repo top and both paths
/// relative to it.
fn staged_rename(path: &str, file: &str) -> Option<(String, String, String)> {
    let prefix = git_helpers::git_cmd(path, ["rev-parse", "--show-prefix"]).ok()?;
    let top = git_helpers::git_cmd(path, ["rev-parse", "--show-toplevel"]).ok()?;
    let out = git_helpers::git_raw(path, ["status", "--porcelain=v1", "-z", "-uno"]).ok()?;
    if !out.status.success() {
        return None;
    }
    let want = format!("{}{}", prefix.trim(), file.replace('\\', "/"));
    crate::git_ops::parse_status(&git_helpers::output_stdout(&out))
        .into_iter()
        .find(|e| e.path == want)
        .and_then(|e| e.orig.map(|old| (top.trim().to_string(), e.path, old)))
}

pub async fn git_unstage_file(path: String, file_path: String) -> Result<(), String> {
    tokio::task::spawn_blocking(move || {
        if !check_is_repo(&path) {
            return Err("Not a git repository".into());
        }
        // `reset -q` also works before the first commit, where `restore --staged` cannot resolve HEAD.
        // A staged rename is two index changes, so both paths are reset together.
        match staged_rename(&path, &file_path) {
            Some((top, new, old)) => git_helpers::git_cmd(&top, ["reset", "-q", "--", &new, &old]),
            None => git_helpers::git_cmd(&path, ["reset", "-q", "--", &file_path]),
        }
        .map_err(|e| e.to_string())?;
        Ok(())
    })
    .await
    .map_err(|e| e.to_string())?
}

pub async fn git_commit(path: String, message: String, amend: bool) -> Result<String, String> {
    tokio::task::spawn_blocking(move || {
        if !check_is_repo(&path) {
            return Err("Not a git repository".into());
        }

        let mut args = vec!["commit", "-m", &message];
        if amend {
            args.push("--amend");
        }

        let output = git_helpers::git_raw(&path, &args).map_err(|e| e.to_string())?;

        if !output.status.success() {
            let stderr = git_helpers::output_stderr(&output).trim().to_string();
            let stdout = git_helpers::output_stdout(&output).trim().to_string();
            let detail = if !stderr.is_empty() {
                stderr
            } else if !stdout.is_empty() {
                stdout
            } else {
                "Unknown error, run 'git commit' in a terminal for more details.".to_string()
            };
            return Err(format!("Commit failed: {detail}"));
        }

        Ok(git_helpers::output_stdout(&output).trim().to_string())
    })
    .await
    .map_err(|e| e.to_string())?
}
pub async fn git_undo_commit(path: String) -> Result<(), String> {
    tokio::task::spawn_blocking(move || {
        if !check_is_repo(&path) {
            return Err("Not a git repository".into());
        }
        git_helpers::git_cmd(&path, ["reset", "--soft", "HEAD~1"]).map_err(|e| e.to_string())?;
        Ok(())
    })
    .await
    .map_err(|e| e.to_string())?
}

pub async fn git_undo_pull(path: String) -> Result<(), String> {
    tokio::task::spawn_blocking(move || {
        if !check_is_repo(&path) {
            return Err("Not a git repository".into());
        }
        // ORIG_HEAD is overwritten by amend, reset, rebase and more, so it only counts when the newest
        // reflog entry is the pull (or merge) itself.
        let subject = git_helpers::git_cmd(&path, ["reflog", "-n", "1", "--format=%gs", "HEAD"]).map_err(|e| e.to_string())?;
        let subject = subject.trim();
        if !(subject.starts_with("pull") || subject.starts_with("merge") || subject.starts_with("commit (merge)")) {
            return Err("The last change to this branch was not a pull, so there is nothing to undo.".into());
        }
        git_helpers::git_cmd(&path, ["reset", "--keep", "ORIG_HEAD"]).map_err(|e| e.to_string())?;
        Ok(())
    })
    .await
    .map_err(|e| e.to_string())?
}

pub async fn git_abort_merge(path: String) -> Result<(), String> {
    tokio::task::spawn_blocking(move || {
        if !check_is_repo(&path) {
            return Err("Not a git repository".into());
        }
        crate::git_ops::abort_operation(&path, &[])
    })
    .await
    .map_err(|e| e.to_string())?
}

pub async fn git_is_merging(path: String) -> Result<bool, String> {
    tokio::task::spawn_blocking(move || {
        if !check_is_repo(&path) {
            return Err("Not a git repository".into());
        }

        let state = crate::git_ops::operation_state(&path, &[])?;
        Ok(state != crate::git_ops::OperationState::Idle)
    })
    .await
    .map_err(|e| e.to_string())?
}

pub async fn git_merge_conflict_files(path: String) -> Result<Vec<String>, String> {
    tokio::task::spawn_blocking(move || get_merge_conflict_files_for_path_internal(&path))
        .await
        .map_err(|e| e.to_string())?
}

pub async fn git_resolve_conflict_ours(path: String, file_path: String) -> Result<(), String> {
    tokio::task::spawn_blocking(move || {
        if !check_is_repo(&path) {
            return Err("Not a git repository".into());
        }
        git_helpers::git_cmd(&path, ["checkout", "--ours", "--", &file_path])
            .map_err(|e| e.to_string())?;
        git_helpers::git_cmd(&path, ["add", "--", &file_path]).map_err(|e| e.to_string())?;
        Ok(())
    })
    .await
    .map_err(|e| e.to_string())?
}

pub async fn git_resolve_conflict_theirs(path: String, file_path: String) -> Result<(), String> {
    tokio::task::spawn_blocking(move || {
        if !check_is_repo(&path) {
            return Err("Not a git repository".into());
        }
        git_helpers::git_cmd(&path, ["checkout", "--theirs", "--", &file_path])
            .map_err(|e| e.to_string())?;
        git_helpers::git_cmd(&path, ["add", "--", &file_path]).map_err(|e| e.to_string())?;
        Ok(())
    })
    .await
    .map_err(|e| e.to_string())?
}

pub async fn git_resolve_conflict_manual(path: String, file_path: String) -> Result<(), String> {
    tokio::task::spawn_blocking(move || {
        if !check_is_repo(&path) {
            return Err("Not a git repository".into());
        }
        git_helpers::git_cmd(&path, ["add", "--", &file_path]).map_err(|e| e.to_string())?;
        Ok(())
    })
    .await
    .map_err(|e| e.to_string())?
}

pub async fn clone_repo(
    app: crate::AppHandle,
    url: String,
    dest: String,
) -> Result<String, String> {
    tokio::task::spawn_blocking(move || {
        let url = url.trim().to_string();
        if !url.contains("://") && !url.contains('@') {
            return Err("Not a valid git URL".into());
        }
        crate::git_ops::valid_remote_url(&url).map_err(|_| "Not a valid git URL".to_string())?;

        let dest_path = PathBuf::from(&dest);
        let settings = crate::settings::read_settings(&app);
        let folder_name = crate::projects::apply_naming_convention(
            &repo_base_name(&url),
            &settings.directory_naming_convention,
        );

        let clone_target = dest_path.join(&folder_name);
        if clone_target.exists() {
            return Err(format!(
                "Folder '{folder_name}' already exists at this location"
            ));
        }

        let output = git_helpers::git_command()
            .arg("clone")
            .arg("--")
            .arg(&url)
            .arg(&clone_target)
            .output()
            .map_err(|e| format!("Failed to run git: {e}"))?;

        if !output.status.success() {
            let stderr = String::from_utf8_lossy(&output.stderr).trim().to_string();
            return Err(format!("Git clone failed: {stderr}"));
        }

        Ok(clone_target.to_string_lossy().to_string())
    })
    .await
    .map_err(|e| e.to_string())?
}

pub async fn open_terminal(_app: crate::AppHandle, path: String) -> Result<(), String> {
    tokio::task::spawn_blocking(move || {
        let dir = PathBuf::from(&path);
        if !dir.exists() {
            return Err("Path does not exist".into());
        }

        #[cfg(target_os = "windows")]
        {
            let result = Command::new("wt").arg("-d").arg(&path).spawn();
            if result.is_err() {
                Command::new("cmd")
                    .args(["/C", "start", "", "cmd"])
                    .current_dir(&dir)
                    .spawn()
                    .map_err(|e| e.to_string())?;
            }
        }

        #[cfg(target_os = "macos")]
        {
            Command::new("open")
                .args(["-a", "Terminal", &path])
                .spawn()
                .map_err(|e| e.to_string())?;
        }

        #[cfg(all(unix, not(target_os = "macos")))]
        {
            let script = format!(
                "#!/bin/sh\ncd '{}' && exec ${{SHELL:-bash}}\n",
                path.replace('\'', "'\\''")
            );
            crate::terminal::spawn_shell_script_in_terminal(&_app, &script)?;
        }

        Ok(())
    })
    .await
    .map_err(|e| e.to_string())?
}

pub async fn git_file_diff(path: String, file_path: String) -> Result<GitDiffResult, String> {
    tokio::task::spawn_blocking(move || {
        if !check_is_repo(&path) {
            return Err("Not a git repository".into());
        }

        let output = git_helpers::git_raw(&path, ["diff", "--no-color", "--", &file_path])
            .map_err(|e| e.to_string())?;
        let stdout = git_helpers::output_stdout(&output);

        let diff_text = if stdout.trim().is_empty() {
            let cached =
                git_helpers::git_raw(&path, ["diff", "--cached", "--no-color", "--", &file_path])
                    .ok();
            match cached {
                Some(c) => git_helpers::output_stdout(&c),
                None => stdout,
            }
        } else {
            stdout
        };

        if diff_text.trim().is_empty() {
            // A file git does not track yet has no diff against anything: show its content as added lines. Anything else
            // that is empty (a mode change, a file that went back to its committed state) is a diff with no hunks, not an error.
            return Ok(untracked_file_diff(&path, &file_path).unwrap_or(GitDiffResult { hunks: Vec::new() }));
        }

        Ok(parse_diff_text(&diff_text))
    })
    .await
    .map_err(|e| e.to_string())?
}

/// The diff of a file git does not track yet, against nothing: every line is an addition. `None` when the file is tracked,
/// missing or unreadable.
fn untracked_file_diff(path: &str, file_path: &str) -> Option<GitDiffResult> {
    let listed = git_helpers::git_raw(
        path,
        ["ls-files", "--others", "--exclude-standard", "-z", "--", file_path],
    )
    .ok()?;
    if git_helpers::output_stdout(&listed).trim_matches('\u{0}').is_empty() {
        return None;
    }
    // `--no-index` exits with 1 when the files differ, so only the output counts.
    let out = git_helpers::git_raw(
        path,
        ["diff", "--no-index", "--no-color", "--", "/dev/null", file_path],
    )
    .ok()?;
    let text = git_helpers::output_stdout(&out);
    if text.trim().is_empty() {
        return Some(GitDiffResult { hunks: Vec::new() });
    }
    Some(parse_diff_text(&text))
}

fn parse_diff_text(diff_text: &str) -> GitDiffResult {
    parse_diff_lines(diff_text, false)
}

/// Like [`parse_diff_text`] but byte exact, for building a patch from the result: a line keeps its `\r`, and a
/// `\ No newline at end of file` marker is kept as a line of kind `no_newline` (the full marker text as content).
pub(crate) fn parse_diff_exact(diff_text: &str) -> GitDiffResult {
    parse_diff_lines(diff_text, true)
}

fn parse_diff_lines(diff_text: &str, exact: bool) -> GitDiffResult {
    let mut result = GitDiffResult { hunks: Vec::new() };
    let mut current_hunk: Option<GitDiffHunk> = None;

    let lines: Box<dyn Iterator<Item = &str>> = if exact {
        Box::new(diff_text.split('\n'))
    } else {
        Box::new(diff_text.lines())
    };
    for line in lines {
        if line.starts_with("diff --git ") || line.starts_with("diff --cc ") || line.starts_with("diff --combined ") {
            // A new file starts: its `---`/`+++` headers must not land in the previous file's last hunk.
            if let Some(hunk) = current_hunk.take() {
                result.hunks.push(hunk);
            }
            continue;
        }
        if let Some(header) = line.strip_prefix("@@ ") {
            let Some((old_range, new_range)) =
                header.split(" @@").next().and_then(|r| r.split_once(' '))
            else {
                continue;
            };

            let old_parts: Vec<&str> = old_range.split(',').collect();
            let new_parts: Vec<&str> = new_range.split(',').collect();
            let old_start = old_parts[0]
                .trim_start_matches('-')
                .parse::<u32>()
                .unwrap_or(1);
            let old_lines = old_parts
                .get(1)
                .and_then(|s| s.parse::<u32>().ok())
                .unwrap_or(1);
            let new_start = new_parts[0]
                .trim_start_matches('+')
                .parse::<u32>()
                .unwrap_or(1);
            let new_lines = new_parts
                .get(1)
                .and_then(|s| s.parse::<u32>().ok())
                .unwrap_or(1);

            if let Some(hunk) = current_hunk.take() {
                result.hunks.push(hunk);
            }
            current_hunk = Some(GitDiffHunk {
                old_start,
                old_lines,
                new_start,
                new_lines,
                lines: Vec::new(),
            });
        } else if let Some(hunk) = &mut current_hunk {
            if line.starts_with('+') {
                hunk.lines.push(GitDiffLine {
                    kind: "add".into(),
                    content: line.strip_prefix('+').unwrap().to_string(),
                });
            } else if line.starts_with('-') {
                hunk.lines.push(GitDiffLine {
                    kind: "delete".into(),
                    content: line.strip_prefix('-').unwrap().to_string(),
                });
            } else if line.starts_with(' ') {
                hunk.lines.push(GitDiffLine {
                    kind: "context".into(),
                    content: line.strip_prefix(' ').unwrap().to_string(),
                });
            } else if exact && line.starts_with('\\') {
                hunk.lines.push(GitDiffLine {
                    kind: "no_newline".into(),
                    content: line.to_string(),
                });
            }
        }
    }

    if let Some(hunk) = current_hunk.take() {
        result.hunks.push(hunk);
    }
    result
}

fn worktree_has_uncommitted(wt_path: &str) -> bool {
    let output = git_helpers::git_raw(wt_path, ["status", "--porcelain"]);
    match output {
        Ok(out) => {
            let stdout = git_helpers::output_stdout(&out);
            !stdout.trim().is_empty()
        }
        Err(_) => false,
    }
}

pub async fn git_worktree_list(path: String) -> Result<Vec<GitWorktree>, String> {
    tokio::task::spawn_blocking(move || {
        if !check_is_repo(&path) {
            return Err("Not a git repository".into());
        }
        let stdout = git_helpers::git_cmd(&path, ["worktree", "list", "--porcelain", "-z"])
            .map_err(|e| e.to_string())?;

        let mut worktrees: Vec<GitWorktree> = Vec::new();
        let mut current_path: Option<String> = None;
        let mut current_head: Option<String> = None;
        let mut current_branch: Option<String> = None;

        for trimmed in stdout.split('\0') {
            if trimmed.starts_with("worktree ") {
                if let Some(p) = current_path.take() {
                    let has_uncommitted = worktree_has_uncommitted(&p);
                    worktrees.push(GitWorktree {
                        is_main: worktrees.is_empty(),
                        path: p,
                        branch: current_branch.take(),
                        head: current_head.take().unwrap_or_default(),
                        has_uncommitted,
                    });
                }
                current_path = Some(trimmed["worktree ".len()..].to_string());
            } else if trimmed.starts_with("HEAD ") {
                current_head = Some(trimmed["HEAD ".len()..].to_string());
            } else if trimmed.starts_with("branch ") {
                let branch_ref = &trimmed["branch ".len()..];
                current_branch = Some(
                    branch_ref
                        .strip_prefix("refs/heads/")
                        .unwrap_or(branch_ref)
                        .to_string(),
                );
            } else if trimmed == "detached" {
                current_branch = None;
            }
        }
        if let Some(p) = current_path.take() {
            let has_uncommitted = worktree_has_uncommitted(&p);
            worktrees.push(GitWorktree {
                is_main: worktrees.is_empty(),
                path: p,
                branch: current_branch.take(),
                head: current_head.take().unwrap_or_default(),
                has_uncommitted,
            });
        }

        Ok(worktrees)
    })
    .await
    .map_err(|e| e.to_string())?
}

pub async fn git_worktree_switch(path: String, worktree_path: String) -> Result<(), String> {
    tokio::task::spawn_blocking(move || {
        if !check_is_repo(&path) {
            return Err("Not a git repository".into());
        }
        let wt_dir = PathBuf::from(&worktree_path);
        if !wt_dir.is_dir() {
            return Err(format!(
                "Worktree directory does not exist: {}",
                worktree_path
            ));
        }
        let common_dir = |repo: &str| -> Result<PathBuf, String> {
            let dir = git_helpers::git_cmd(repo, ["rev-parse", "--git-common-dir"])
                .map_err(|e| e.to_string())?;
            fs::canonicalize(Path::new(repo).join(dir.trim())).map_err(|e| e.to_string())
        };
        if common_dir(&path)? != common_dir(&worktree_path)? {
            return Err("Worktree belongs to a different repository".into());
        }
        Ok(())
    })
    .await
    .map_err(|e| e.to_string())?
}

pub async fn git_worktree_add(
    path: String,
    worktree_path: String,
    branch: Option<String>,
) -> Result<(), String> {
    tokio::task::spawn_blocking(move || {
        if !check_is_repo(&path) {
            return Err("Not a git repository".into());
        }
        let requested_dir = PathBuf::from(&worktree_path);
        let wt_dir = if requested_dir.is_absolute() {
            requested_dir
        } else {
            Path::new(&path).join(requested_dir)
        };
        if wt_dir.exists() {
            return Err(format!("Directory already exists: {}", worktree_path));
        }
        if let Some(parent) = wt_dir.parent() {
            if !parent.exists() {
                fs::create_dir_all(parent)
                    .map_err(|e| format!("Failed to create parent directory: {e}"))?;
            }
        }
        let mut args = vec!["worktree", "add"];
        if let Some(ref b) = branch {
            args.push("-b");
            args.push(b.as_str());
        }
        let resolved_path = wt_dir.to_string_lossy().into_owned();
        args.push("--");
        args.push(resolved_path.as_str());
        git_helpers::git_cmd(&path, &args).map_err(|e| e.to_string())?;
        Ok(())
    })
    .await
    .map_err(|e| e.to_string())?
}

pub async fn git_worktree_remove(
    path: String,
    worktree_path: String,
    force: Option<bool>,
) -> Result<(), String> {
    tokio::task::spawn_blocking(move || {
        if !check_is_repo(&path) {
            return Err("Not a git repository".into());
        }
        let wt_dir = PathBuf::from(&worktree_path);
        if !wt_dir.exists() {
            return Err(format!("Worktree does not exist: {}", worktree_path));
        }
        let current_root = git_helpers::git_cmd(&path, ["rev-parse", "--show-toplevel"])
            .map_err(|e| e.to_string())?;
        if fs::canonicalize(&wt_dir).map_err(|e| e.to_string())?
            == fs::canonicalize(current_root.trim()).map_err(|e| e.to_string())?
        {
            return Err("Cannot remove the current worktree".into());
        }
        let mut args = vec!["worktree", "remove"];
        if force.unwrap_or(false) {
            args.push("--force");
        }
        args.push("--");
        args.push(worktree_path.as_str());
        git_helpers::git_cmd(&path, &args).map_err(|e| e.to_string())?;
        Ok(())
    })
    .await
    .map_err(|e| e.to_string())?
}

#[cfg(test)]
mod changed_files_tests {
    use super::*;

    fn temp_repo(name: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("godothub-git-test-{}-{}", name, std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();
        git_helpers::git_cmd(dir.to_str().unwrap(), ["init"]).unwrap();
        dir
    }

    #[test]
    fn status_args_list_every_untracked_file() {
        assert!(status_args(false).contains(&"-uall"));
        assert!(status_args(true).contains(&"-uall"));
    }

    #[test]
    fn untracked_folders_list_their_files_not_just_the_folder() {
        let dir = temp_repo("untracked");
        fs::create_dir_all(dir.join("newdir/sub")).unwrap();
        fs::write(dir.join("newdir/a.txt"), "a").unwrap();
        fs::write(dir.join("newdir/sub/b.txt"), "b").unwrap();
        let stdout = git_helpers::git_cmd(dir.to_str().unwrap(), status_args(false)).unwrap();
        let paths: Vec<String> = parse_changed_files(&stdout).into_iter().map(|f| f.path).collect();
        let _ = fs::remove_dir_all(&dir);
        assert!(paths.contains(&"newdir/a.txt".to_string()), "got {paths:?}");
        assert!(paths.contains(&"newdir/sub/b.txt".to_string()), "got {paths:?}");
        assert!(!paths.iter().any(|p| p.ends_with('/')), "got {paths:?}");
    }

    fn file_diff(dir: &Path, file: &str) -> Result<GitDiffResult, String> {
        tokio::runtime::Builder::new_current_thread()
            .build()
            .unwrap()
            .block_on(git_file_diff(dir.to_str().unwrap().to_string(), file.to_string()))
    }

    #[test]
    fn a_new_file_in_a_new_folder_diffs_as_all_added_lines() {
        let dir = temp_repo("untracked-diff");
        fs::create_dir_all(dir.join("addons/ide/outline")).unwrap();
        fs::write(dir.join("addons/ide/outline/button.gd"), "extends Node
var a = 1
").unwrap();
        let diff = file_diff(&dir, "addons/ide/outline/button.gd");
        let _ = fs::remove_dir_all(&dir);
        let diff = diff.expect("a new file must not be an error");
        assert_eq!(diff.hunks.len(), 1);
        assert_eq!(diff.hunks[0].new_lines, 2);
        assert!(diff.hunks[0].lines.iter().all(|l| l.kind == "add"), "got {:?}", diff.hunks[0].lines);
    }

    #[test]
    fn an_empty_new_file_and_a_clean_file_are_diffs_with_no_hunks_not_errors() {
        let dir = temp_repo("empty-diff");
        fs::write(dir.join("empty.txt"), "").unwrap();
        fs::write(dir.join("kept.txt"), "x
").unwrap();
        git_helpers::git_cmd(dir.to_str().unwrap(), ["add", "kept.txt"]).unwrap();
        git_helpers::git_cmd(
            dir.to_str().unwrap(),
            ["-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "-m", "k"],
        )
        .unwrap();
        let empty = file_diff(&dir, "empty.txt");
        let clean = file_diff(&dir, "kept.txt");
        let _ = fs::remove_dir_all(&dir);
        assert!(empty.expect("empty new file").hunks.is_empty());
        assert!(clean.expect("clean file").hunks.is_empty());
    }

    fn files(raw: &str) -> Vec<(String, String)> {
        parse_changed_files(raw).into_iter().map(|f| (f.status, f.path)).collect()
    }

    #[test]
    fn status_records_keep_raw_paths_with_quotes_tabs_and_unicode() {
        let raw = " M caf\u{e9}.txt\0?? my file.txt\0 M say \"hi\".txt\0A  a\tb.txt\0 M back\\slash.txt\0";
        let got = files(raw);
        let want: Vec<(String, String)> = [
            (" M", "caf\u{e9}.txt"),
            ("??", "my file.txt"),
            (" M", "say \"hi\".txt"),
            ("A ", "a\tb.txt"),
            (" M", "back\\slash.txt"),
        ]
        .iter()
        .map(|(s, p)| (s.to_string(), p.to_string()))
        .collect();
        assert_eq!(got, want);
    }

    #[test]
    fn a_rename_record_keeps_the_new_path_and_skips_the_old_one() {
        let raw = "R  new name.txt\0old name.txt\0 M other.txt\0RM caf\u{e9}2.txt\0caf\u{e9}1.txt\0";
        let got = files(raw);
        assert_eq!(
            got,
            vec![
                ("R ".to_string(), "new name.txt".to_string()),
                (" M".to_string(), "other.txt".to_string()),
                ("RM".to_string(), "caf\u{e9}2.txt".to_string()),
            ]
        );
    }

    #[test]
    fn real_status_returns_unicode_and_spaced_names_unquoted() {
        let dir = temp_repo("unicode");
        let p = dir.to_str().unwrap();
        fs::write(dir.join("caf\u{e9}.txt"), "a").unwrap();
        fs::write(dir.join("my file.txt"), "b").unwrap();
        fs::write(dir.join("\u{65e5}\u{672c}.txt"), "c").unwrap();
        git_helpers::git_cmd(p, ["add", "."]).unwrap();
        git_helpers::git_cmd(
            p,
            ["-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false", "commit", "-q", "-m", "x"],
        )
        .unwrap();
        fs::write(dir.join("caf\u{e9}.txt"), "a2").unwrap();
        fs::write(dir.join("new \u{e9}.txt"), "n").unwrap();
        git_helpers::git_cmd(p, ["mv", "my file.txt", "moved \u{e9}.txt"]).unwrap();
        let mut got = changed_files_blocking(p).unwrap();
        got.sort_by(|a, b| a.path.cmp(&b.path));
        let _ = fs::remove_dir_all(&dir);
        let pairs: Vec<(String, String)> = got.into_iter().map(|f| (f.status, f.path)).collect();
        assert_eq!(
            pairs,
            vec![
                (" M".to_string(), "caf\u{e9}.txt".to_string()),
                ("R ".to_string(), "my file.txt -> moved \u{e9}.txt".to_string()),
                ("??".to_string(), "new \u{e9}.txt".to_string()),
            ]
        );
    }

    #[test]
    fn ignored_unicode_names_are_filtered_out() {
        let dir = temp_repo("ignored-unicode");
        let p = dir.to_str().unwrap();
        fs::write(dir.join(".gitignore"), "caf\u{e9}*\n").unwrap();
        fs::write(dir.join("caf\u{e9}.log"), "x").unwrap();
        fs::write(dir.join("keep.txt"), "x").unwrap();
        // A tracked file that matches the ignore rule still shows up in status, so it must be dropped by the filter.
        git_helpers::git_cmd(p, ["add", "-f", "caf\u{e9}.log"]).unwrap();
        let got = changed_files_blocking(p).unwrap();
        let _ = fs::remove_dir_all(&dir);
        let paths: Vec<String> = got.into_iter().map(|f| f.path).collect();
        assert!(!paths.contains(&"caf\u{e9}.log".to_string()), "got {paths:?}");
        assert!(paths.contains(&"keep.txt".to_string()), "got {paths:?}");
    }

    #[test]
    fn a_subfolder_project_reroots_unicode_paths() {
        let dir = temp_repo("sub-unicode");
        let sub = dir.join("proj");
        fs::create_dir_all(&sub).unwrap();
        fs::write(sub.join("caf\u{e9} 1.txt"), "x").unwrap();
        let got = changed_files_blocking(sub.to_str().unwrap()).unwrap();
        let _ = fs::remove_dir_all(&dir);
        let paths: Vec<String> = got.into_iter().map(|f| f.path).collect();
        assert_eq!(paths, vec!["caf\u{e9} 1.txt".to_string()]);
    }
}

#[cfg(test)]
mod status_tracking_tests {
    use super::*;

    #[test]
    fn parses_every_branch_line_shape() {
        let cases: &[(&str, (Option<u32>, Option<u32>))] = &[
            ("## main...origin/main", (Some(0), Some(0))),
            ("## main...origin/main [ahead 2]", (Some(2), Some(0))),
            ("## main...origin/main [behind 1]", (Some(0), Some(1))),
            ("## main...origin/main [ahead 2, behind 1]", (Some(2), Some(1))),
            ("## main...origin/main [ahead 12, behind 3]", (Some(12), Some(3))),
            ("## main...origin/main [gone]", (None, None)),
            ("## main", (None, None)),
            ("## feature/x", (None, None)),
            ("## feature/x...origin/feature/x [ahead 4]", (Some(4), Some(0))),
            ("## HEAD (no branch)", (None, None)),
            ("## No commits yet on main", (None, None)),
        ];
        for (line, expected) in cases {
            assert_eq!(parse_branch_tracking(line), *expected, "line {line:?}");
        }
    }

    #[test]
    fn parses_the_branch_name_including_unborn_repos() {
        let cases: &[(&str, Option<&str>)] = &[
            ("main", Some("main")),
            ("main...origin/main [ahead 2]", Some("main")),
            ("feature/x...origin/feature/x [gone]", Some("feature/x")),
            ("No commits yet on main", Some("main")),
            ("No commits yet on main...origin/main [gone]", Some("main")),
            ("Initial commit on dev", Some("dev")),
            ("HEAD (no branch)", None),
            ("", None),
        ];
        for (info, expected) in cases {
            assert_eq!(parse_branch_name(info).as_deref(), *expected, "info {info:?}");
        }
    }

    fn git(dir: &Path, args: &[&str]) {
        let base = ["-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false"];
        git_helpers::git_cmd(dir.to_str().unwrap(), base.iter().chain(args)).unwrap();
    }

    fn commit(dir: &Path, file: &str) {
        fs::write(dir.join(file), file).unwrap();
        git(dir, &["add", "."]);
        git(dir, &["commit", "-m", file]);
    }

    #[test]
    fn status_counts_commits_ahead_and_behind_a_real_upstream() {
        let root = std::env::temp_dir().join(format!("godothub-git-tracking-{}", std::process::id()));
        let _ = fs::remove_dir_all(&root);
        fs::create_dir_all(&root).unwrap();
        let remote = root.join("remote.git");
        let (a, b) = (root.join("a"), root.join("b"));
        git(&root, &["init", "--bare", remote.to_str().unwrap()]);
        git(&root, &["clone", remote.to_str().unwrap(), a.to_str().unwrap()]);
        commit(&a, "one.txt");
        git(&a, &["push", "-u", "origin", "HEAD"]);

        let synced = get_git_status_for_path(a.to_str().unwrap());
        commit(&a, "two.txt");
        let ahead = get_git_status_for_path(a.to_str().unwrap());

        git(&root, &["clone", remote.to_str().unwrap(), b.to_str().unwrap()]);
        commit(&b, "three.txt");
        git(&b, &["push", "origin", "HEAD"]);
        git(&a, &["fetch"]);
        let diverged = get_git_status_for_path(a.to_str().unwrap());
        git(&a, &["reset", "--hard", "@{u}"]);
        let behind_after_reset = get_git_status_for_path(a.to_str().unwrap());
        git(&a, &["reset", "--hard", "HEAD~1"]);
        let behind = get_git_status_for_path(a.to_str().unwrap());
        let _ = fs::remove_dir_all(&root);

        assert_eq!((synced.ahead, synced.behind), (Some(0), Some(0)));
        assert_eq!((ahead.ahead, ahead.behind), (Some(1), Some(0)));
        assert_eq!((diverged.ahead, diverged.behind), (Some(1), Some(1)));
        assert_eq!((behind_after_reset.ahead, behind_after_reset.behind), (Some(0), Some(0)));
        assert_eq!((behind.ahead, behind.behind), (Some(0), Some(1)));
        assert!(!behind.has_uncommitted);
    }
}

#[cfg(test)]
mod commit_time_tests {
    use super::*;

    fn git(dir: &Path, args: &[&str]) -> String {
        let base = ["-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false"];
        git_helpers::git_cmd(dir.to_str().unwrap(), base.iter().chain(args)).unwrap()
    }

    fn commit(dir: &Path, file: &str) -> String {
        fs::write(dir.join(file), file).unwrap();
        git(dir, &["add", "."]);
        git(dir, &["commit", "-m", file]);
        git(dir, &["rev-parse", "HEAD"]).trim().to_string()
    }

    fn repo(name: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("godothub-commit-times-{name}-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();
        git(&dir, &["init", "-q", "-b", "main"]);
        dir
    }

    fn at(dir: &Path, hashes: &[&str]) -> Vec<CommitTime> {
        let hashes: Vec<String> = hashes.iter().map(|h| h.to_string()).collect();
        commit_times(dir.to_str().unwrap(), &hashes).unwrap()
    }

    #[test]
    fn a_root_commit_has_its_time_and_no_parents() {
        let dir = repo("root");
        let root = commit(&dir, "a.txt");
        let expected: i64 = git(&dir, &["show", "-s", "--format=%ct", &root]).trim().parse().unwrap();
        let times = at(&dir, &[&root]);
        assert_eq!(times, vec![CommitTime { hash: root, timestamp: expected, parents: vec![] }]);
        assert!(times[0].timestamp > 1_500_000_000);
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn a_merge_commit_lists_both_parents_first_parent_first() {
        let dir = repo("merge");
        let base = commit(&dir, "a.txt");
        git(&dir, &["checkout", "-q", "-b", "side"]);
        let side = commit(&dir, "side.txt");
        git(&dir, &["checkout", "-q", "main"]);
        let main = commit(&dir, "main.txt");
        git(&dir, &["merge", "--no-ff", "-q", "-m", "merge", "side"]);
        let merge = git(&dir, &["rev-parse", "HEAD"]).trim().to_string();
        let times = at(&dir, &[&merge, &base]);
        assert_eq!(times.len(), 2);
        assert_eq!(times[0].hash, merge);
        assert_eq!(times[0].parents, vec![main, side]);
        assert_eq!(times[1].hash, base);
        assert!(times[1].parents.is_empty());
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn unknown_and_malformed_names_are_left_out() {
        let dir = repo("unknown");
        let one = commit(&dir, "a.txt");
        let times = at(&dir, &["0123456789abcdef0123456789abcdef01234567", "--all", "main", "", &one]);
        assert_eq!(times.iter().map(|t| t.hash.as_str()).collect::<Vec<_>>(), vec![one.as_str()]);
        assert!(at(&dir, &[]).is_empty());
        let _ = fs::remove_dir_all(&dir);
    }
}

#[cfg(test)]
mod fix_round_tests {
    use super::*;

    fn temp_repo(name: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("godothub-gitfix-{name}-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();
        git(&dir, &["init", "-q"]);
        dir
    }

    fn git(dir: &Path, args: &[&str]) -> String {
        let base = ["-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false", "-c", "core.autocrlf=false"];
        git_helpers::git_cmd(dir.to_str().unwrap(), base.iter().chain(args)).unwrap()
    }

    fn block<T>(f: impl std::future::Future<Output = T>) -> T {
        tokio::runtime::Builder::new_current_thread().build().unwrap().block_on(f)
    }

    #[test]
    fn a_two_file_diff_keeps_each_files_headers_out_of_the_lines() {
        let diff = "diff --git a/a.txt b/a.txt\nindex 1..2 100644\n--- a/a.txt\n+++ b/a.txt\n@@ -1,2 +1,2 @@\n keep\n-old a\n+new a\n\
                    diff --git a/b.txt b/b.txt\nindex 3..4 100644\n--- a/b.txt\n+++ b/b.txt\n@@ -1 +1 @@\n-old b\n+new b\n";
        let parsed = parse_diff_text(diff);
        assert_eq!(parsed.hunks.len(), 2);
        for hunk in &parsed.hunks {
            assert!(hunk.lines.iter().all(|l| !l.content.starts_with("- a/") && !l.content.starts_with("+ b/")));
            assert!(hunk.lines.iter().all(|l| !l.content.starts_with("-- ") && !l.content.starts_with("++ ")));
        }
        let first: Vec<(&str, &str)> = parsed.hunks[0].lines.iter().map(|l| (l.kind.as_str(), l.content.as_str())).collect();
        assert_eq!(first, vec![("context", "keep"), ("delete", "old a"), ("add", "new a")]);
        let second: Vec<(&str, &str)> = parsed.hunks[1].lines.iter().map(|l| (l.kind.as_str(), l.content.as_str())).collect();
        assert_eq!(second, vec![("delete", "old b"), ("add", "new b")]);
    }

    #[test]
    fn show_commit_and_stash_show_split_a_two_file_change() {
        let dir = temp_repo("twofile");
        fs::write(dir.join("a.txt"), "a\n").unwrap();
        fs::write(dir.join("b.txt"), "b\n").unwrap();
        git(&dir, &["add", "."]);
        git(&dir, &["commit", "-q", "-m", "one"]);
        fs::write(dir.join("a.txt"), "a2\n").unwrap();
        fs::write(dir.join("b.txt"), "b2\n").unwrap();
        git(&dir, &["commit", "-q", "-am", "two"]);
        let hash = git(&dir, &["rev-parse", "HEAD"]);
        let details = block(git_show_commit(dir.to_str().unwrap().to_string(), hash)).unwrap();
        let _ = fs::remove_dir_all(&dir);
        assert_eq!(details.diff.hunks.len(), 2);
        let all: Vec<&str> = details.diff.hunks.iter().flat_map(|h| h.lines.iter().map(|l| l.content.as_str())).collect();
        assert!(!all.iter().any(|c| c.contains("a/a.txt") || c.contains("b/b.txt")), "{all:?}");
    }

    #[test]
    fn unstage_works_before_the_first_commit() {
        let dir = temp_repo("unborn");
        fs::write(dir.join("a.txt"), "a\n").unwrap();
        git(&dir, &["add", "a.txt"]);
        block(git_unstage_file(dir.to_str().unwrap().to_string(), "a.txt".into())).unwrap();
        let status = git(&dir, &["status", "--porcelain"]);
        let _ = fs::remove_dir_all(&dir);
        assert_eq!(status.trim(), "?? a.txt");
    }

    #[test]
    fn a_staged_rename_is_listed_as_old_to_new() {
        let dir = temp_repo("renamelist");
        fs::write(dir.join("old.txt"), "some content that is long enough\n").unwrap();
        git(&dir, &["add", "."]);
        git(&dir, &["commit", "-q", "-m", "init"]);
        git(&dir, &["mv", "old.txt", "new.txt"]);
        let files = block(git_changed_files(dir.to_str().unwrap().to_string())).unwrap();
        let _ = fs::remove_dir_all(&dir);
        assert_eq!(files.len(), 1);
        assert_eq!(files[0].path, "old.txt -> new.txt");
        assert!(files[0].status.starts_with('R'));
    }

    #[test]
    fn unstaging_a_renamed_file_resets_both_paths() {
        let dir = temp_repo("rename");
        fs::write(dir.join("old.txt"), "some content that is long enough\n").unwrap();
        git(&dir, &["add", "."]);
        git(&dir, &["commit", "-q", "-m", "init"]);
        git(&dir, &["mv", "old.txt", "new.txt"]);
        block(git_unstage_file(dir.to_str().unwrap().to_string(), "new.txt".into())).unwrap();
        let status = git(&dir, &["status", "--porcelain"]);
        let _ = fs::remove_dir_all(&dir);
        let mut lines: Vec<&str> = status.lines().map(str::trim).collect();
        lines.sort();
        assert_eq!(lines, vec!["?? new.txt", "D old.txt"]);
    }

    #[test]
    fn a_list_of_files_to_stash_must_not_be_empty() {
        let dir = temp_repo("stashempty");
        fs::write(dir.join("a.txt"), "a\n").unwrap();
        git(&dir, &["add", "."]);
        git(&dir, &["commit", "-q", "-m", "init"]);
        fs::write(dir.join("a.txt"), "changed\n").unwrap();
        let result = block(git_stash_push(dir.to_str().unwrap().to_string(), Some(vec![])));
        let status = git(&dir, &["status", "--porcelain"]);
        let _ = fs::remove_dir_all(&dir);
        assert!(result.is_err());
        assert_eq!(status.trim(), "M a.txt");
    }

    #[test]
    fn branch_names_that_look_like_options_are_refused() {
        let dir = temp_repo("badname");
        let p = dir.to_str().unwrap().to_string();
        assert!(block(git_create_branch(p.clone(), "--orphan=x".into())).is_err());
        assert!(block(git_switch_branch(p.clone(), "-c".into())).is_err());
        assert!(block(git_delete_branch(p.clone(), "-D".into())).is_err());
        assert!(block(git_show_commit(p, "--output=pwned.txt".into())).is_err());
        let wrote = dir.join("pwned.txt").exists();
        let _ = fs::remove_dir_all(&dir);
        assert!(!wrote);
    }

    #[test]
    fn repo_names_are_safe_folder_names() {
        assert_eq!(repo_base_name("git@github.com:user/repo.git"), "repo");
        assert_eq!(repo_base_name("git@host:repo.git"), "repo");
        assert_eq!(repo_base_name("https://github.com/user/my-game.git/"), "my-game");
        assert_eq!(repo_base_name("ssh://git@host:2222/team/game"), "game");
    }

    #[test]
    fn web_urls_never_carry_credentials() {
        assert_eq!(to_web_url("https://user:ghp_secret@github.com/o/r.git"), "https://github.com/o/r");
        assert_eq!(to_web_url("https://token@github.com/o/r"), "https://github.com/o/r");
        assert_eq!(to_web_url("ssh://git@github.com:22/o/r.git"), "https://github.com/o/r");
        assert_eq!(to_web_url("git@github.com:o/r.git"), "https://github.com/o/r");
    }

    #[test]
    fn friendly_errors_do_not_mistake_network_failures_for_a_missing_repo() {
        let dns = friendly_git_error("ssh: Could not resolve hostname nope: Name or service not known\nfatal: Could not read from remote repository.", ".");
        assert!(dns.starts_with("Could not resolve hostname"), "{dns}");
        let timeout = friendly_git_error("ssh: connect to host x port 22: Connection timed out\nfatal: Could not read from remote repository.", ".");
        assert!(timeout.starts_with("Connection timed out"), "{timeout}");
        let local = friendly_git_error("error: unable to create file a: Permission denied", ".");
        assert!(!local.starts_with("SSH authentication failed"), "{local}");
        let key = friendly_git_error("git@github.com: Permission denied (publickey).\nfatal: Could not read from remote repository.", ".");
        assert!(key.starts_with("SSH authentication failed"), "{key}");
    }

    #[test]
    fn undoing_a_pull_needs_the_pull_to_be_the_last_change() {
        let dir = temp_repo("undopull");
        fs::write(dir.join("a.txt"), "a\n").unwrap();
        git(&dir, &["add", "."]);
        git(&dir, &["commit", "-q", "-m", "one"]);
        fs::write(dir.join("a.txt"), "b\n").unwrap();
        git(&dir, &["commit", "-q", "-am", "two"]);
        let result = block(git_undo_pull(dir.to_str().unwrap().to_string()));
        let _ = fs::remove_dir_all(&dir);
        assert!(result.is_err());
    }

    #[test]
    fn the_detached_head_entry_is_not_a_branch() {
        let dir = temp_repo("detached");
        fs::write(dir.join("a.txt"), "a\n").unwrap();
        git(&dir, &["add", "."]);
        git(&dir, &["commit", "-q", "-m", "one"]);
        git(&dir, &["checkout", "-q", "--detach"]);
        let branches = block(git_list_branches(dir.to_str().unwrap().to_string())).unwrap();
        let _ = fs::remove_dir_all(&dir);
        assert!(branches.iter().all(|b| !b.is_current && !b.name.starts_with('(')), "{branches:?}");
    }

    #[test]
    fn a_long_list_of_files_does_not_stall_the_ignore_check() {
        let dir = temp_repo("ignorebig");
        fs::write(dir.join(".gitignore"), "*.tmp\n").unwrap();
        let files: Vec<GitChangedFile> = (0..60000)
            .map(|i| GitChangedFile { path: format!("some/long/folder/name/to/fill/the/pipe/file_{i}.tmp"), status: "??".into() })
            .collect();
        let ignored = check_ignored_files(dir.to_str().unwrap(), &files);
        let _ = fs::remove_dir_all(&dir);
        assert_eq!(ignored.len(), 60000);
    }
}
