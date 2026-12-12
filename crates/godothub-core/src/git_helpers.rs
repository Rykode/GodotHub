use std::ffi::OsStr;
use std::path::PathBuf;
use std::process::Command;
use std::sync::OnceLock;

#[cfg(target_os = "windows")]
use std::os::windows::process::CommandExt;

#[cfg(target_os = "windows")]
use crate::terminal::CREATE_NO_WINDOW;

use crate::error::{AppError, AppResult};

static CREDENTIAL_STORE: OnceLock<Option<PathBuf>> = OnceLock::new();

pub fn set_credential_store(path: PathBuf) {
    let _ = CREDENTIAL_STORE.set(Some(path));
}

fn credential_store_arg() -> Option<String> {
    let path = CREDENTIAL_STORE.get().and_then(|o| o.as_ref())?;
    if !path.exists() {
        return None;
    }
    let escaped = path
        .display()
        .to_string()
        .replace('\\', "\\\\")
        .replace('\"', "\\\"");
    Some(format!("store --file=\"{}\"", escaped))
}

pub fn git_command() -> Command {
    #[allow(unused_mut)]
    let mut cmd = Command::new("git");
    crate::terminal::sanitize_child_env(&mut cmd);
    cmd.env("GIT_TERMINAL_PROMPT", "0");
    cmd.env("LC_ALL", "C");
    #[cfg(target_os = "windows")]
    cmd.creation_flags(CREATE_NO_WINDOW);
    if let Some(helper) = credential_store_arg() {
        cmd.arg("-c");
        cmd.arg(format!("credential.helper={}", helper));
    }
    cmd
}

/// A git command whose path arguments are taken literally (no `*`, `[`, `:(...)` magic), so a file named `a [1].tscn`
/// means that file. `check-ignore` is the exception: it refuses to run with literal pathspecs.
fn literal_command<I, S>(args: I) -> Command
where
    I: IntoIterator<Item = S>,
    S: AsRef<OsStr>,
{
    let mut cmd = git_command();
    let mut any_ignore_check = false;
    let mut runs_hooks = false;
    let mut skip_next = false;
    let mut seen_subcommand = false;
    for a in args {
        any_ignore_check |= a.as_ref() == "check-ignore";
        // The first word that is not an option (or the value of `-c`) is the git command. User hooks inherit
        // our environment, so commands that run them must not get a variable that changes how hooks use paths.
        if !seen_subcommand {
            let word = a.as_ref().to_string_lossy();
            if skip_next {
                skip_next = false;
            } else if word == "-c" || word == "-C" {
                skip_next = true;
            } else if !word.starts_with('-') {
                seen_subcommand = true;
                runs_hooks = matches!(word.as_ref(), "commit" | "push" | "pull" | "merge" | "rebase" | "cherry-pick" | "revert" | "checkout" | "switch");
            }
        }
        cmd.arg(a);
    }
    if !any_ignore_check && !runs_hooks {
        cmd.env("GIT_LITERAL_PATHSPECS", "1");
    }
    cmd
}

pub fn git_cmd<I, S>(working_dir: &str, args: I) -> AppResult<String>
where
    I: IntoIterator<Item = S>,
    S: AsRef<OsStr>,
{
    let output = literal_command(args).current_dir(working_dir).output()?;

    if !output.status.success() {
        let stderr = String::from_utf8_lossy(&output.stderr).trim().to_string();
        return Err(AppError::Message(stderr));
    }

    Ok(String::from_utf8_lossy(&output.stdout)
        .trim_end()
        .to_string())
}

pub fn git_raw<I, S>(working_dir: &str, args: I) -> AppResult<std::process::Output>
where
    I: IntoIterator<Item = S>,
    S: AsRef<OsStr>,
{
    literal_command(args)
        .current_dir(working_dir)
        .output()
        .map_err(AppError::from)
}

pub fn output_stdout(output: &std::process::Output) -> String {
    String::from_utf8_lossy(&output.stdout).to_string()
}

pub fn output_stderr(output: &std::process::Output) -> String {
    String::from_utf8_lossy(&output.stderr).to_string()
}
