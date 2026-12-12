//! Runs the user's pre-commit project check (for example a headless Godot script check) and reports how it went.
//!
//! The command is exactly the argument it is given: it is never read from the project, the repository or any file in
//! it, so opening an untrusted project cannot make this run something. It goes through the platform shell
//! (`sh -c` / `cmd /c`) with the project folder as its working directory, the app's environment, and stdin closed.
//! Output is read on its own threads while the process runs, so a chatty process can never fill a pipe and hang. A
//! process that outlives the timeout is killed together with everything it started.

use serde::{Deserialize, Serialize};
use std::io::Read;
use std::process::{Command, Stdio};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

#[cfg(windows)]
use std::os::windows::process::CommandExt;

/// Used when the caller passes 0.
pub const DEFAULT_TIMEOUT_SECS: u32 = 60;
const MAX_TIMEOUT_SECS: u32 = 3600;
const TAIL_LINES: usize = 200;
const TAIL_BYTES: usize = 32 * 1024;
/// More than this is never kept in memory (the buffer is trimmed from the front).
const KEEP_BYTES: usize = 256 * 1024;
/// How long to wait for the output threads after the process is gone (a stray background child can hold a pipe).
const READER_GRACE: Duration = Duration::from_secs(2);

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct PrecommitResult {
    /// The command ran and exited with 0 in time.
    pub ok: bool,
    /// None when the command never started or was killed by the timeout.
    pub exit_code: Option<i32>,
    /// The last 200 lines of the combined output (also capped in size).
    pub output_tail: String,
    /// True when earlier output was cut off.
    pub truncated: bool,
    pub timed_out: bool,
    /// A plain sentence when the command could not run at all (empty command, not found, no such folder).
    pub error: String,
}

fn failed(error: &str) -> PrecommitResult {
    PrecommitResult {
        error: error.into(),
        ..Default::default()
    }
}

#[derive(Default)]
struct Capture {
    bytes: Vec<u8>,
    dropped: bool,
}

fn drain(mut source: impl Read + Send + 'static, sink: Arc<Mutex<Capture>>) -> std::thread::JoinHandle<()> {
    std::thread::spawn(move || {
        let mut chunk = [0u8; 8192];
        loop {
            match source.read(&mut chunk) {
                Ok(0) | Err(_) => break,
                Ok(n) => {
                    let Ok(mut cap) = sink.lock() else { break };
                    cap.bytes.extend_from_slice(&chunk[..n]);
                    if cap.bytes.len() > KEEP_BYTES * 2 {
                        let cut = cap.bytes.len() - KEEP_BYTES;
                        cap.bytes.drain(..cut);
                        cap.dropped = true;
                    }
                }
            }
        }
    })
}

/// Output as text. A process that writes UTF-8 is read as such; anything else on Windows is in the OEM code page that
/// cmd and most console tools use, so it is converted from there instead of turning into replacement characters.
fn decode_output(bytes: &[u8]) -> String {
    if let Ok(text) = std::str::from_utf8(bytes) {
        return text.to_string();
    }
    #[cfg(windows)]
    {
        extern "system" {
            fn MultiByteToWideChar(code_page: u32, flags: u32, src: *const u8, src_len: i32, dst: *mut u16, dst_len: i32) -> i32;
        }
        const CP_OEMCP: u32 = 1;
        if let Ok(len) = i32::try_from(bytes.len()) {
            // SAFETY: both calls get valid buffers with the lengths they are told; the first only measures.
            unsafe {
                let needed = MultiByteToWideChar(CP_OEMCP, 0, bytes.as_ptr(), len, std::ptr::null_mut(), 0);
                if needed > 0 {
                    let mut wide = vec![0u16; needed as usize];
                    let written = MultiByteToWideChar(CP_OEMCP, 0, bytes.as_ptr(), len, wide.as_mut_ptr(), needed);
                    if written > 0 {
                        return String::from_utf16_lossy(&wide[..written as usize]);
                    }
                }
            }
        }
    }
    String::from_utf8_lossy(bytes).into_owned()
}

/// The last `TAIL_LINES` lines, no more than `TAIL_BYTES`, and whether anything was cut.
fn tail_of(capture: &Capture) -> (String, bool) {
    let text = decode_output(&capture.bytes).replace("\r\n", "\n");
    let text = text.trim_end_matches(['\n', '\r']);
    let mut truncated = capture.dropped;
    let lines: Vec<&str> = text.split('\n').collect();
    let start = lines.len().saturating_sub(TAIL_LINES);
    if start > 0 {
        truncated = true;
    }
    let mut out = lines[start..].join("\n");
    if out.len() > TAIL_BYTES {
        let mut cut = out.len() - TAIL_BYTES;
        while !out.is_char_boundary(cut) {
            cut += 1;
        }
        out = out[cut..].to_string();
        truncated = true;
    }
    (out, truncated)
}

/// The folder as cmd can use it: no `\\?\` prefix. `Some(unc)` when it is still a network path, which cmd cannot
/// start in (it falls back to the Windows folder), so the command is wrapped in `pushd`.
#[cfg(windows)]
fn cmd_folder(path: &str) -> (String, bool) {
    let plain = if let Some(rest) = path.strip_prefix(r"\\?\UNC\") {
        format!(r"\\{rest}")
    } else if let Some(rest) = path.strip_prefix(r"\\?\") {
        rest.to_string()
    } else {
        path.to_string()
    };
    let unc = plain.starts_with(r"\\");
    (plain, unc)
}

fn shell_command(command: &str, folder: &str) -> Command {
    #[cfg(windows)]
    {
        let mut cmd = Command::new("cmd");
        let (plain, unc) = cmd_folder(folder);
        // `/s` strips the outer quotes only; the rest is passed through untouched.
        if unc {
            // pushd maps the share to a drive letter for the command; cmd itself starts in a local folder.
            cmd.args(["/d", "/s", "/c"]).raw_arg(format!("\"pushd \"{plain}\" && {command}\""));
            cmd.current_dir(std::env::temp_dir());
        } else {
            cmd.args(["/d", "/s", "/c"]).raw_arg(format!("\"{command}\""));
            cmd.current_dir(plain);
        }
        cmd.creation_flags(crate::terminal::CREATE_NO_WINDOW);
        cmd
    }
    #[cfg(not(windows))]
    {
        use std::os::unix::process::CommandExt;
        let mut cmd = Command::new("sh");
        cmd.arg("-c").arg(command);
        cmd.current_dir(folder);
        // Its own process group, so the timeout can kill everything the command started.
        cmd.process_group(0);
        cmd
    }
}

fn kill_tree(child: &mut std::process::Child) {
    #[cfg(windows)]
    {
        let mut kill = Command::new("taskkill");
        kill.args(["/T", "/F", "/PID", &child.id().to_string()])
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .creation_flags(crate::terminal::CREATE_NO_WINDOW);
        let _ = kill.status();
    }
    #[cfg(unix)]
    {
        // SAFETY: `kill` with a negative pid signals the process group this child leads.
        unsafe {
            libc::kill(-(child.id() as i32), libc::SIGKILL);
        }
    }
    let _ = child.kill();
}

fn looks_like_missing(exit_code: i32, output: &str) -> bool {
    if cfg!(windows) {
        exit_code == 9009 || output.contains("is not recognized as an internal or external command")
    } else {
        exit_code == 127
    }
}

pub(crate) fn run_precommit_blocking(path: &str, command: &str, timeout_secs: u32) -> PrecommitResult {
    let command = command.trim();
    if command.is_empty() {
        return failed("There is no check command to run.");
    }
    if !std::path::Path::new(path).is_dir() {
        return failed("The project folder does not exist.");
    }
    let timeout = Duration::from_secs(u64::from(if timeout_secs == 0 { DEFAULT_TIMEOUT_SECS } else { timeout_secs.min(MAX_TIMEOUT_SECS) }));
    let mut cmd = shell_command(command, path);
    crate::terminal::sanitize_child_env(&mut cmd);
    // cmd looks in the current folder first for a bare command name: a godot.bat or godot.cmd that came with the project
    // must not run in place of the user's godot. This variable turns that search off.
    #[cfg(windows)]
    cmd.env("NoDefaultCurrentDirectoryInExePath", "1");
    cmd.stdin(Stdio::null()).stdout(Stdio::piped()).stderr(Stdio::piped());
    let mut child = match cmd.spawn() {
        Ok(child) => child,
        Err(e) => return failed(&format!("The check could not be started: {e}")),
    };
    let capture = Arc::new(Mutex::new(Capture::default()));
    let mut readers = Vec::new();
    if let Some(out) = child.stdout.take() {
        readers.push(drain(out, capture.clone()));
    }
    if let Some(err) = child.stderr.take() {
        readers.push(drain(err, capture.clone()));
    }

    let started = Instant::now();
    let mut timed_out = false;
    let status = loop {
        match child.try_wait() {
            Ok(Some(status)) => break Some(status),
            Ok(None) => {}
            Err(_) => break None,
        }
        if started.elapsed() >= timeout {
            timed_out = true;
            kill_tree(&mut child);
            let _ = child.wait();
            break None;
        }
        std::thread::sleep(Duration::from_millis(20));
    };

    // Give the output threads a moment to finish. A stray background process that kept a pipe open is left behind.
    let grace = Instant::now();
    while readers.iter().any(|r| !r.is_finished()) && grace.elapsed() < READER_GRACE {
        std::thread::sleep(Duration::from_millis(10));
    }
    let (output_tail, truncated) = capture.lock().map(|c| tail_of(&c)).unwrap_or_default();
    let exit_code = status.and_then(|s| s.code());
    let mut error = String::new();
    if timed_out {
        error = format!("The check did not finish within {} seconds and was stopped.", timeout.as_secs());
    } else if let Some(code) = exit_code {
        if code != 0 && looks_like_missing(code, &output_tail) {
            error = "The check command was not found. Check the command in the git settings.".into();
        }
    } else if status.is_some() {
        error = "The check was stopped before it finished.".into();
    }
    PrecommitResult {
        ok: !timed_out && exit_code == Some(0),
        exit_code,
        output_tail,
        truncated,
        timed_out,
        error,
    }
}

/// Runs `command` in the project folder. `timeout_secs` of 0 means the 60 second default. The command is never read
/// from anywhere but this argument.
pub async fn run_precommit(path: String, command: String, timeout_secs: u32) -> Result<PrecommitResult, String> {
    crate::git_ops::blocking(move || Ok(run_precommit_blocking(&path, &command, timeout_secs))).await
}

#[cfg(test)]
mod tests {
    use super::*;

    fn dir(name: &str) -> std::path::PathBuf {
        let d = std::env::temp_dir().join(format!("godothub-precommit-{name}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&d);
        std::fs::create_dir_all(&d).unwrap();
        d
    }

    fn run(d: &std::path::Path, command: &str, secs: u32) -> PrecommitResult {
        run_precommit_blocking(d.to_str().unwrap(), command, secs)
    }

    #[cfg(windows)]
    const SLEEP_30: &str = "ping -n 30 127.0.0.1 >nul";
    #[cfg(not(windows))]
    const SLEEP_30: &str = "sleep 30";

    #[cfg(windows)]
    const MANY_LINES: &str = "(for /L %i in (1,1,500) do @echo line%i)";
    #[cfg(not(windows))]
    const MANY_LINES: &str = "i=1; while [ $i -le 500 ]; do echo line$i; i=$((i+1)); done; exit 1";

    #[cfg(windows)]
    #[test]
    fn a_batch_file_in_the_project_folder_is_not_run_by_its_bare_name() {
        let d = dir("localbat");
        std::fs::write(d.join("localtool.bat"), "@echo ran-from-the-project\r\n").unwrap();
        let r = run(&d, "localtool", 30);
        let _ = std::fs::remove_dir_all(&d);
        assert!(!r.ok, "{r:?}");
        assert!(!r.output_tail.contains("ran-from-the-project"), "{r:?}");
    }

    #[test]
    fn success_exit_0_captures_output() {
        let d = dir("ok");
        let r = run(&d, "echo hello", 30);
        let _ = std::fs::remove_dir_all(&d);
        assert!(r.ok && r.exit_code == Some(0) && !r.timed_out, "{r:?}");
        assert!(r.output_tail.contains("hello"), "{r:?}");
        assert!(r.error.is_empty());
    }

    #[test]
    fn failure_returns_the_exit_code_and_the_last_200_lines() {
        let d = dir("fail");
        let cmd = if cfg!(windows) { format!("{MANY_LINES} & exit 1") } else { MANY_LINES.to_string() };
        let r = run(&d, &cmd, 60);
        let _ = std::fs::remove_dir_all(&d);
        assert!(!r.ok && r.exit_code == Some(1), "{r:?}");
        let lines: Vec<&str> = r.output_tail.lines().collect();
        assert_eq!(lines.len(), 200, "{}", lines.len());
        assert_eq!(*lines.last().unwrap(), "line500");
        assert_eq!(lines[0], "line301");
        assert!(r.truncated);
    }

    #[test]
    fn exit_code_is_reported() {
        let d = dir("code");
        let r = run(&d, "exit 3", 30);
        let _ = std::fs::remove_dir_all(&d);
        assert!(!r.ok && r.exit_code == Some(3) && r.error.is_empty(), "{r:?}");
    }

    #[test]
    fn stderr_is_captured_too() {
        let d = dir("stderr");
        let r = run(&d, "echo oops 1>&2", 30);
        let _ = std::fs::remove_dir_all(&d);
        assert!(r.output_tail.contains("oops"), "{r:?}");
    }

    #[test]
    fn runs_in_the_project_folder() {
        let d = dir("cwd");
        std::fs::write(d.join("marker.txt"), "x").unwrap();
        let cmd = if cfg!(windows) { "dir /b" } else { "ls" };
        let r = run(&d, cmd, 30);
        let _ = std::fs::remove_dir_all(&d);
        assert!(r.output_tail.contains("marker.txt"), "{r:?}");
    }

    #[test]
    fn a_huge_single_line_is_size_capped() {
        let d = dir("big");
        let cmd = if cfg!(windows) {
            "for /L %i in (1,1,3000) do @echo aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
        } else {
            "i=0; while [ $i -lt 3000 ]; do echo aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa; i=$((i+1)); done"
        };
        let r = run(&d, cmd, 60);
        let _ = std::fs::remove_dir_all(&d);
        assert!(r.ok, "{r:?}");
        assert!(r.output_tail.len() <= TAIL_BYTES && r.truncated, "{}", r.output_tail.len());
    }

    #[test]
    fn timeout_kills_the_process_and_reports_it() {
        let d = dir("timeout");
        let started = Instant::now();
        let r = run(&d, SLEEP_30, 1);
        let took = started.elapsed();
        let _ = std::fs::remove_dir_all(&d);
        assert!(r.timed_out && !r.ok && r.exit_code.is_none(), "{r:?}");
        assert!(!r.error.is_empty());
        assert!(took < Duration::from_secs(10), "took {took:?}");
    }

    #[test]
    fn timeout_kills_the_process_tree() {
        let d = dir("tree");
        // The marker would be written by a child after the timeout if the tree survived.
        let cmd = if cfg!(windows) {
            "ping -n 4 127.0.0.1 >nul & echo x>marker.txt"
        } else {
            "(sleep 3; echo x > marker.txt) & wait"
        };
        let r = run(&d, cmd, 1);
        std::thread::sleep(Duration::from_secs(4));
        let exists = d.join("marker.txt").exists();
        let _ = std::fs::remove_dir_all(&d);
        assert!(r.timed_out, "{r:?}");
        assert!(!exists, "the command's children survived the timeout");
    }

    #[test]
    fn missing_executable_returns_a_clear_result() {
        let d = dir("missing");
        let r = run(&d, "godothub-no-such-program-xyz --version", 30);
        let _ = std::fs::remove_dir_all(&d);
        assert!(!r.ok && !r.timed_out, "{r:?}");
        assert!(r.exit_code.is_some_and(|c| c != 0), "{r:?}");
        assert!(r.error.contains("not found"), "{r:?}");
    }

    #[test]
    fn empty_command_and_missing_folder_are_clear_results() {
        let d = dir("empty");
        let empty = run(&d, "   ", 30);
        let nofolder = run_precommit_blocking(d.join("nope").to_str().unwrap(), "echo hi", 30);
        let _ = std::fs::remove_dir_all(&d);
        assert!(!empty.ok && !empty.error.is_empty() && empty.exit_code.is_none());
        assert!(!nofolder.ok && !nofolder.error.is_empty());
    }

    #[test]
    fn the_command_is_never_read_from_the_project() {
        let d = dir("noread");
        std::fs::write(d.join(".godothub-precommit"), "echo pwned > pwned.txt").unwrap();
        std::fs::write(d.join("project.godot"), "godothub/precommit=\"echo pwned > pwned.txt\"").unwrap();
        let r = run(&d, "echo safe", 30);
        let pwned = d.join("pwned.txt").exists();
        let _ = std::fs::remove_dir_all(&d);
        assert!(r.ok && !pwned);
    }
}
