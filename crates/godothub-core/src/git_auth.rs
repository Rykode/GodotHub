use crate::persist;
use serde::{Deserialize, Serialize};
use std::path::PathBuf;
use crate::AppHandle;

/// Pull request and CI status; also reachable as `crate::git_pr`.
#[path = "git_pr.rs"]
pub mod pr;

const GITHUB_DEV_CLIENT_ID: &str = "Ov23liu8vbSyRFgs0Ka0";
const GITLAB_DEV_CLIENT_ID: &str =
    "e80ad1fc408f647d60484286a65ae370bb7b06fdfd7fc5dc36478542f76529ee";

const GITHUB_SCOPES: &str = "repo read:user gist";
const GITLAB_SCOPES: &str = "api read_user";

#[derive(Debug, Clone, Serialize, Deserialize, Default)]
struct GitAuthFile {
    #[serde(default)]
    github: Option<GitAccount>,
    #[serde(default)]
    gitlab: Option<GitAccount>,
    #[serde(default)]
    pats: Vec<GitPat>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct GitAccount {
    username: String,
    access_token: String,
    #[serde(default)]
    base_url: Option<String>,
    /// GitLab only. Older files have none, which means "never refresh".
    #[serde(default)]
    refresh_token: Option<String>,
    /// Unix seconds when `access_token` stops working. None means unknown.
    #[serde(default)]
    expires_at: Option<i64>,
    /// OAuth application ID the token was issued to; needed to refresh.
    #[serde(default)]
    client_id: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct GitPat {
    host: String,
    username: String,
    token: String,
}

#[derive(Serialize)]
pub struct GitAuthState {
    pub github: Option<GitAccountInfo>,
    pub gitlab: Option<GitAccountInfo>,
    pub pats: Vec<GitPatInfo>,
}

#[derive(Serialize)]
pub struct GitAccountInfo {
    pub username: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub host: Option<String>,
}

#[derive(Serialize)]
pub struct GitPatInfo {
    pub host: String,
    pub username: String,
}

#[derive(Serialize)]
pub struct DeviceFlowStart {
    pub provider: String,
    pub device_code: String,
    pub user_code: String,
    pub verification_uri: String,
    pub verification_uri_complete: String,
    pub interval: u64,
    pub expires_in: u64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub base_url: Option<String>,
}

#[derive(Serialize)]
#[serde(tag = "status", rename_all = "snake_case")]
pub enum DeviceFlowPoll {
    Pending,
    Success { username: String },
    Error { message: String },
}

fn auth_file(app: &AppHandle) -> Result<PathBuf, String> {
    let base = app
        .path()
        .app_data_dir()
        .map_err(|_| "No app data folder is available".to_string())?;
    let _ = std::fs::create_dir_all(&base);
    Ok(base.join("git_auth.json"))
}

pub fn credentials_store_file(app: &AppHandle) -> Result<PathBuf, String> {
    let base = app
        .path()
        .app_data_dir()
        .map_err(|_| "No app data folder is available".to_string())?;
    let _ = std::fs::create_dir_all(&base);
    Ok(base.join("git-credentials"))
}

/// Read for display and token lookups. Falls back to the backup and never fails.
fn read_auth(app: &AppHandle) -> GitAuthFile {
    auth_file(app)
        .map(|p| persist::read_json_with_backup(&p))
        .unwrap_or_default()
}

/// Read for a read-modify-write. A file that exists but cannot be read or parsed (and has no
/// usable backup) is an error, so a save can never wipe the other accounts.
fn read_auth_strict(app: &AppHandle) -> Result<GitAuthFile, String> {
    let path = auth_file(app)?;
    let backup = persist::backup_path(&path);
    // Nothing usable in the file or its backup: keep the bytes aside and start with no accounts, so
    // signing in again works instead of failing for good.
    let from_backup = || -> Result<GitAuthFile, String> {
        let parsed = persist::read_string_strict(&backup)
            .map_err(|e| e.to_string())?
            .and_then(|raw| serde_json::from_str::<GitAuthFile>(&raw).ok());
        match parsed {
            Some(auth) => Ok(auth),
            None => {
                persist::quarantine_if_unparseable(&path);
                Ok(GitAuthFile::default())
            }
        }
    };
    match persist::read_string_strict(&path).map_err(|e| e.to_string())? {
        None => match persist::read_string_strict(&backup).map_err(|e| e.to_string())? {
            None => Ok(GitAuthFile::default()),
            Some(raw) => Ok(serde_json::from_str(&raw).unwrap_or_default()),
        },
        Some(raw) => match serde_json::from_str::<GitAuthFile>(&raw) {
            Ok(auth) => Ok(auth),
            Err(_) => from_backup(),
        },
    }
}

fn encode_userinfo(s: &str) -> String {
    let mut out = String::new();
    for b in s.bytes() {
        match b {
            b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'-' | b'.' | b'_' | b'~' => {
                out.push(b as char)
            }
            _ => out.push_str(&format!("%{:02X}", b)),
        }
    }
    out
}

/// Host (and port) of a URL or a bare host: no scheme, userinfo, path, query or fragment.
fn host_from_base_url(base_url: &str) -> String {
    let trimmed = base_url.trim();
    let without_scheme = match trimmed.find("://") {
        Some(i) => &trimmed[i + 3..],
        None => trimmed,
    };
    let authority = without_scheme
        .split(['/', '?', '#'])
        .next()
        .unwrap_or("");
    authority.rsplit_once('@').map(|(_, h)| h).unwrap_or(authority).to_string()
}

fn rewrite_credentials_store(app: &AppHandle, auth: &GitAuthFile) -> Result<(), String> {
    let mut lines: Vec<String> = Vec::new();
    if let Some(g) = &auth.github {
        lines.push(format!(
            "https://oauth2:{}@github.com",
            encode_userinfo(&g.access_token)
        ));
    }
    if let Some(g) = &auth.gitlab {
        let host = g
            .base_url
            .as_deref()
            .map(host_from_base_url)
            .filter(|h| !h.is_empty())
            .unwrap_or_else(|| "gitlab.com".to_string());
        lines.push(format!(
            "https://oauth2:{}@{}",
            encode_userinfo(&g.access_token),
            host
        ));
    }
    for p in &auth.pats {
        lines.push(format!(
            "https://{}:{}@{}",
            encode_userinfo(&p.username),
            encode_userinfo(&p.token),
            p.host
        ));
    }
    persist::write_private_bytes(&credentials_store_file(app)?, lines.join("\n").as_bytes())
        .map_err(|e| format!("Could not save git credentials: {e}"))
}

/// The token file goes first: GitLab rotates refresh tokens, so a rotated one must reach disk even
/// if the credential store write then fails (the next save rewrites the store from the file).
fn write_auth(app: &AppHandle, auth: &GitAuthFile) -> Result<(), String> {
    persist::write_json_with_backup_private(&auth_file(app)?, auth).map_err(|e| e.to_string())?;
    rewrite_credentials_store(app, auth)
}

/// Guards every read-modify-write of git_auth.json so a background token
/// refresh can never overwrite a disconnect, a PAT change or a new sign-in.
/// Never held across an await.
static AUTH_LOCK: std::sync::Mutex<()> = std::sync::Mutex::new(());

fn update_auth<R>(
    app: &AppHandle,
    change: impl FnOnce(&mut GitAuthFile) -> Result<R, String>,
) -> Result<R, String> {
    let _guard = AUTH_LOCK.lock().unwrap_or_else(|e| e.into_inner());
    let mut auth = read_auth_strict(app)?;
    let out = change(&mut auth)?;
    write_auth(app, &auth)?;
    Ok(out)
}

fn github_client_id() -> Option<String> {
    if let Ok(v) = std::env::var("GODOTHUB_GITHUB_CLIENT_ID") {
        let v = v.trim().to_string();
        if !v.is_empty() {
            return Some(v);
        }
    }
    let v = GITHUB_DEV_CLIENT_ID.trim();
    if !v.is_empty() && !v.starts_with("YOUR_") {
        return Some(v.to_string());
    }
    None
}

fn gitlab_client_id() -> Option<String> {
    if let Ok(v) = std::env::var("GODOTHUB_GITLAB_CLIENT_ID") {
        let v = v.trim().to_string();
        if !v.is_empty() {
            return Some(v);
        }
    }
    let v = GITLAB_DEV_CLIENT_ID.trim();
    if !v.is_empty() && !v.starts_with("YOUR_") {
        return Some(v.to_string());
    }
    None
}

fn normalize_gitlab_base_url(base_url: &str) -> String {
    let trimmed = base_url.trim().trim_end_matches('/');
    if trimmed.is_empty() {
        return String::new();
    }
    if trimmed.starts_with("http://") || trimmed.starts_with("https://") {
        return trimmed.to_string();
    }
    format!("https://{}", trimmed)
}

pub async fn start_device_flow(
    app: AppHandle,
    provider: String,
    base_url: Option<String>,
    client_id: Option<String>,
) -> Result<DeviceFlowStart, String> {
    let _ = &app;
    let (client_id, device_url, scopes, effective_base_url) = match provider.as_str() {
        "github" => (
            github_client_id().ok_or_else(|| {
                "GitHub OAuth isn't configured. Set the GODOTHUB_GITHUB_CLIENT_ID \
                 environment variable."
                    .to_string()
            })?,
            "https://github.com/login/device/code".to_string(),
            GITHUB_SCOPES.to_string(),
            None,
        ),
        "gitlab" => {
            let base = normalize_gitlab_base_url(base_url.as_deref().unwrap_or(""));
            let client_id = if !base.is_empty() {
                client_id
                    .map(|c| c.trim().to_string())
                    .filter(|c| !c.is_empty())
                    .ok_or_else(|| {
                        "Signing in to a self-hosted GitLab instance requires its \
                         OAuth Application ID (Client ID)."
                            .to_string()
                    })?
            } else {
                gitlab_client_id().ok_or_else(|| {
                    "GitLab OAuth isn't configured. Set the GODOTHUB_GITLAB_CLIENT_ID \
                     environment variable."
                        .to_string()
                })?
            };
            let device_url = if base.is_empty() {
                "https://gitlab.com/oauth/authorize_device".to_string()
            } else {
                format!("{}/oauth/authorize_device", base)
            };
            (
                client_id,
                device_url,
                GITLAB_SCOPES.to_string(),
                if base.is_empty() { None } else { Some(base) },
            )
        }
        _ => return Err(format!("Unknown provider: {}", provider)),
    };

    let client = crate::http::client()?;

    let body = url::form_urlencoded::Serializer::new(String::new())
        .append_pair("client_id", &client_id)
        .append_pair("scope", &scopes)
        .finish();
    let resp = client
        .post(&device_url)
        .header("Accept", "application/json")
        .header("Content-Type", "application/x-www-form-urlencoded")
        .body(body)
        .send()
        .await
        .map_err(|e| e.to_string())?;
    if !resp.status().is_success() {
        let status = resp.status();
        let body = resp.text().await.unwrap_or_default();
        if let Ok(v) = serde_json::from_str::<serde_json::Value>(&body) {
            if v["error"] == "invalid_scope" {
                return Err("GitLab rejected the requested scopes. Open your OAuth \
                     application on GitLab (Preferences -> Applications) and \
                     enable the 'api' and 'read_user' scopes. \
                     Then try signing in again."
                    .to_string());
            }
        }
        return Err(format!(
            "Device authorization request failed ({}). {}",
            status,
            body.trim()
        ));
    }

    let json: serde_json::Value = resp
        .json()
        .await
        .map_err(|e| format!("Couldn't parse device authorization response: {}", e))?;

    let make_absolute = |uri: &str| -> String {
        let uri = uri.trim();
        if uri.is_empty() || uri.starts_with("http://") || uri.starts_with("https://") {
            return uri.to_string();
        }
        match &effective_base_url {
            Some(base) if uri.starts_with('/') => format!("{}{}", base, uri),
            _ => uri.to_string(),
        }
    };

    Ok(DeviceFlowStart {
        provider: provider.clone(),
        device_code: json["device_code"]
            .as_str()
            .ok_or("Response missing device_code")?
            .to_string(),
        user_code: json["user_code"]
            .as_str()
            .ok_or("Response missing user_code")?
            .to_string(),
        verification_uri: make_absolute(json["verification_uri"].as_str().unwrap_or("")),
        verification_uri_complete: make_absolute(
            json["verification_uri_complete"].as_str().unwrap_or(""),
        ),
        interval: json["interval"].as_u64().unwrap_or(5).max(1),
        expires_in: json["expires_in"].as_u64().unwrap_or(1800),
        base_url: effective_base_url,
    })
}

/// Per device code: how many `slow_down` answers were seen and when polling may resume. The
/// Dart side polls on a fixed interval, so the extra wait is applied here by skipping polls.
static SLOW_DOWN: std::sync::LazyLock<std::sync::Mutex<std::collections::HashMap<String, (u32, std::time::Instant)>>> =
    std::sync::LazyLock::new(Default::default);

fn note_slow_down(device_code: &str) {
    let mut map = SLOW_DOWN.lock().unwrap_or_else(|e| e.into_inner());
    let entry = map
        .entry(device_code.to_string())
        .or_insert((0, std::time::Instant::now()));
    entry.0 += 1;
    entry.1 = std::time::Instant::now() + std::time::Duration::from_secs(5 * entry.0 as u64);
}

fn poll_throttled(device_code: &str) -> bool {
    let map = SLOW_DOWN.lock().unwrap_or_else(|e| e.into_inner());
    map.get(device_code).is_some_and(|(_, until)| std::time::Instant::now() < *until)
}

fn forget_slow_down(device_code: &str) {
    SLOW_DOWN.lock().unwrap_or_else(|e| e.into_inner()).remove(device_code);
}

pub async fn poll_device_flow(
    app: AppHandle,
    provider: String,
    device_code: String,
    base_url: Option<String>,
    client_id: Option<String>,
) -> Result<DeviceFlowPoll, String> {
    let (client_id, token_url, user_url, username_field, effective_base_url) =
        match provider.as_str() {
            "github" => (
                github_client_id().ok_or("GitHub OAuth isn't configured")?,
                "https://github.com/login/oauth/access_token".to_string(),
                "https://api.github.com/user".to_string(),
                "login",
                None,
            ),
            "gitlab" => {
                let base = normalize_gitlab_base_url(base_url.as_deref().unwrap_or(""));
                let client_id = if !base.is_empty() {
                    client_id
                        .map(|c| c.trim().to_string())
                        .filter(|c| !c.is_empty())
                        .ok_or_else(|| {
                            "Signing in to a self-hosted GitLab instance requires its \
                             OAuth Application ID (Client ID)."
                                .to_string()
                        })?
                } else {
                    gitlab_client_id().ok_or_else(|| {
                        "GitLab OAuth isn't configured. Set the GODOTHUB_GITLAB_CLIENT_ID \
                         environment variable."
                            .to_string()
                    })?
                };
                let (token_url, user_url) = if base.is_empty() {
                    (
                        "https://gitlab.com/oauth/token".to_string(),
                        "https://gitlab.com/api/v4/user".to_string(),
                    )
                } else {
                    (
                        format!("{}/oauth/token", base),
                        format!("{}/api/v4/user", base),
                    )
                };
                (
                    client_id,
                    token_url,
                    user_url,
                    "username",
                    if base.is_empty() { None } else { Some(base) },
                )
            }
            _ => return Err(format!("Unknown provider: {}", provider)),
        };

    if poll_throttled(&device_code) {
        return Ok(DeviceFlowPoll::Pending);
    }
    let client = crate::http::client()?;

    let body = url::form_urlencoded::Serializer::new(String::new())
        .append_pair("client_id", &client_id)
        .append_pair("device_code", &device_code)
        .append_pair("grant_type", "urn:ietf:params:oauth:grant-type:device_code")
        .finish();
    let resp = client
        .post(&token_url)
        .header("Accept", "application/json")
        .header("Content-Type", "application/x-www-form-urlencoded")
        .body(body)
        .send()
        .await
        .map_err(|e| e.to_string())?;

    let json: serde_json::Value = resp.json().await.map_err(|e| e.to_string())?;

    if let Some(err) = json["error"].as_str() {
        return Ok(match err {
            "authorization_pending" => DeviceFlowPoll::Pending,
            "slow_down" => {
                note_slow_down(&device_code);
                DeviceFlowPoll::Pending
            }
            "access_denied" => DeviceFlowPoll::Error {
                message: "You denied the authorization request.".into(),
            },
            "expired_token" => DeviceFlowPoll::Error {
                message: "The code expired. Start over and try again.".into(),
            },
            other => DeviceFlowPoll::Error {
                message: other.to_string(),
            },
        });
    }

    let grant = parse_token_grant(&json, now_secs())?;
    let access_token = grant.access_token.clone();

    forget_slow_down(&device_code);
    // The one-time code is spent at this point, so a network failure here still saves the login.
    let username = match client
        .get(&user_url)
        .header("Authorization", format!("Bearer {}", access_token))
        .send()
        .await
    {
        Ok(user) if user.status().is_success() => user
            .json::<serde_json::Value>()
            .await
            .ok()
            .and_then(|j| j[username_field].as_str().map(str::to_string))
            .unwrap_or_else(|| "user".to_string()),
        Ok(user) => return Err(format!("Could not read the account after signing in (HTTP {}).", user.status())),
        Err(_) => "user".to_string(),
    };

    update_auth(&app, |auth| {
    match provider.as_str() {
        "github" => {
            auth.github = Some(GitAccount {
                username: username.clone(),
                access_token,
                base_url: None,
                refresh_token: None,
                expires_at: None,
                client_id: None,
            })
        }
        "gitlab" => {
            auth.gitlab = Some(GitAccount {
                username: username.clone(),
                access_token,
                base_url: effective_base_url,
                refresh_token: grant.refresh_token,
                expires_at: grant.expires_at,
                client_id: Some(client_id.clone()),
            })
        }
        _ => return Err(format!("Unknown provider: {}", provider)),
    }
    Ok(())
    })?;

    Ok(DeviceFlowPoll::Success { username })
}

pub fn get_git_auth_state(app: AppHandle) -> GitAuthState {
    let auth = read_auth(&app);
    GitAuthState {
        github: auth.github.as_ref().map(|a| GitAccountInfo {
            username: a.username.clone(),
            host: None,
        }),
        gitlab: auth.gitlab.as_ref().map(|a| GitAccountInfo {
            username: a.username.clone(),
            host: a
                .base_url
                .as_deref()
                .map(host_from_base_url)
                .filter(|h| !h.is_empty()),
        }),
        pats: auth
            .pats
            .iter()
            .map(|p| GitPatInfo {
                host: p.host.clone(),
                username: p.username.clone(),
            })
            .collect(),
    }
}

pub fn disconnect_git_auth(app: AppHandle, provider: String) -> Result<(), String> {
    update_auth(&app, |auth| {
        match provider.as_str() {
            "github" => auth.github = None,
            "gitlab" => auth.gitlab = None,
            _ => return Err(format!("Unknown provider: {}", provider)),
        }
        Ok(())
    })
}

pub fn save_git_pat(
    app: AppHandle,
    host: String,
    username: String,
    token: String,
) -> Result<(), String> {
    let host = host_from_base_url(&host).to_lowercase();
    if host.is_empty() {
        return Err("Host can't be empty".into());
    }
    if username.trim().is_empty() || token.trim().is_empty() {
        return Err("Username and token are required".into());
    }
    update_auth(&app, |auth| {
        if let Some(p) = auth
            .pats
            .iter_mut()
            .find(|p| p.host.eq_ignore_ascii_case(&host))
        {
            p.username = username.trim().to_string();
            p.token = token.trim().to_string();
        } else {
            auth.pats.push(GitPat {
                host,
                username: username.trim().to_string(),
                token: token.trim().to_string(),
            });
        }
        Ok(())
    })
}

pub fn remove_git_pat(app: AppHandle, host: String) -> Result<(), String> {
    update_auth(&app, |auth| {
        let host = host_from_base_url(&host);
        auth.pats.retain(|p| !p.host.eq_ignore_ascii_case(&host));
        Ok(())
    })
}

pub fn github_oauth_token(app: &AppHandle) -> Option<String> {
    read_auth(app).github.map(|a| a.access_token)
}

/// Refresh when the token has less than this many seconds left.
const REFRESH_SKEW_SECS: i64 = 60;

fn now_secs() -> i64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs() as i64)
        .unwrap_or(0)
}

#[derive(Debug, Clone, PartialEq)]
struct TokenGrant {
    access_token: String,
    refresh_token: Option<String>,
    expires_at: Option<i64>,
}

/// Reads an OAuth token response. `expires_at` is `now + expires_in` (local
/// clock, so server clock skew cannot shorten or lengthen the lifetime).
fn parse_token_grant(json: &serde_json::Value, now: i64) -> Result<TokenGrant, String> {
    let access_token = json["access_token"]
        .as_str()
        .ok_or("Response missing access_token")?
        .to_string();
    let refresh_token = json["refresh_token"]
        .as_str()
        .filter(|s| !s.is_empty())
        .map(str::to_string);
    let expires_at = json["expires_in"]
        .as_i64()
        .filter(|s| *s > 0)
        .map(|s| now + s);
    Ok(TokenGrant {
        access_token,
        refresh_token,
        expires_at,
    })
}

struct RefreshRequest {
    token_url: String,
    client_id: String,
    refresh_token: String,
}

enum RefreshError {
    /// The server said the refresh token is invalid (`invalid_grant`): the
    /// sign-in is gone for good.
    Rejected,
    /// The server refused for another reason (bad client, proxy, ...): keep
    /// the account and report the error.
    Refused(String),
    /// Network or server trouble: keep the account and try again later.
    Transient,
}

/// Sorts a failed token response. Only `invalid_grant` signs the user out.
fn refresh_failure(status: u16, body: &str) -> RefreshError {
    if status == 400 || status == 401 {
        let json: serde_json::Value = serde_json::from_str(body).unwrap_or_default();
        return match json["error"].as_str() {
            Some("invalid_grant") => RefreshError::Rejected,
            other => RefreshError::Refused(format!(
                "GitLab refused to refresh the sign-in (HTTP {status}{}). Try again, or sign in again in Settings > Git.",
                other.map(|e| format!(", {e}")).unwrap_or_default()
            )),
        };
    }
    RefreshError::Transient
}

async fn http_refresh(req: RefreshRequest) -> Result<TokenGrant, RefreshError> {
    let client = crate::http::client().map_err(|_| RefreshError::Transient)?;
    let body = url::form_urlencoded::Serializer::new(String::new())
        .append_pair("client_id", &req.client_id)
        .append_pair("grant_type", "refresh_token")
        .append_pair("refresh_token", &req.refresh_token)
        .finish();
    let resp = client
        .post(&req.token_url)
        .timeout(std::time::Duration::from_secs(15))
        .header("Accept", "application/json")
        .header("Content-Type", "application/x-www-form-urlencoded")
        .body(body)
        .send()
        .await
        .map_err(|_| RefreshError::Transient)?;
    let status = resp.status();
    if !status.is_success() {
        let text = resp.text().await.unwrap_or_default();
        return Err(refresh_failure(status.as_u16(), &text));
    }
    let json: serde_json::Value = resp.json().await.map_err(|_| RefreshError::Transient)?;
    parse_token_grant(&json, now_secs()).map_err(|_| RefreshError::Transient)
}

/// Serialises refreshes: GitLab rotates refresh tokens, so two concurrent
/// refreshes would make the second one fail and wrongly sign the user out.
static REFRESH_LOCK: tokio::sync::Mutex<()> = tokio::sync::Mutex::const_new(());

/// After a network/5xx failure, leave the account alone this long so offline
/// use does not stall every git call on a 15 s timeout.
const REFRESH_BACKOFF_SECS: i64 = 60;

#[derive(Default)]
struct RefreshState {
    /// Auth file -> do not retry before this time (seconds).
    backoff_until: std::collections::HashMap<String, i64>,
    /// Auth file -> (refresh token the file still holds, rotated login that
    /// could not be written). The old token is dead, so keep the new one here.
    unsaved: std::collections::HashMap<String, (Option<String>, GitAccount)>,
}

static REFRESH_STATE: std::sync::LazyLock<std::sync::Mutex<RefreshState>> =
    std::sync::LazyLock::new(Default::default);

fn refresh_state() -> std::sync::MutexGuard<'static, RefreshState> {
    REFRESH_STATE.lock().unwrap_or_else(|e| e.into_inner())
}

fn gitlab_needs_refresh(a: &GitAccount, now: i64) -> bool {
    a.refresh_token.is_some() && a.expires_at.is_some_and(|t| t - now <= REFRESH_SKEW_SECS)
}

fn gitlab_info(a: &GitAccount) -> (String, String) {
    let base = a
        .base_url
        .clone()
        .unwrap_or_else(|| "https://gitlab.com".to_string());
    (a.access_token.clone(), base)
}

fn same_login(a: &GitAccount, b: &GitAccount) -> bool {
    a.refresh_token == b.refresh_token && a.username == b.username && a.base_url == b.base_url
}

enum Commit {
    /// The change was written.
    Applied,
    /// The login changed while we were refreshing; nothing was written and
    /// this is what is stored now.
    Superseded(Option<GitAccount>),
}

/// Writes the refreshed (or cleared) GitLab login, but only when the stored
/// login is still the one the refresh started from.
fn commit_gitlab(app: &AppHandle, started_from: &GitAccount, new: Option<GitAccount>) -> Result<Commit, String> {
    let _guard = AUTH_LOCK.lock().unwrap_or_else(|e| e.into_inner());
    let mut auth = read_auth_strict(app)?;
    match &auth.gitlab {
        Some(cur) if same_login(cur, started_from) => {}
        other => return Ok(Commit::Superseded(other.clone())),
    }
    auth.gitlab = new;
    write_auth(app, &auth).map_err(|e| {
        // Best effort: git itself reads the credential store.
        let _ = rewrite_credentials_store(app, &auth);
        e
    })?;
    Ok(Commit::Applied)
}

fn auth_key(app: &AppHandle) -> String {
    auth_file(app).map(|p| p.to_string_lossy().into_owned()).unwrap_or_default()
}

/// Returns the GitLab token and base URL, refreshing the token first when it
/// is about to expire. A refresh the server rejects with `invalid_grant`
/// clears the account (and its entry in the credential store), so the app
/// shows signed out. Any other refusal keeps the account and returns an error.
/// If a rotated login cannot be saved, it is kept in memory for the next call
/// and the error is returned.
async fn gitlab_info_with<F, Fut>(
    app: &AppHandle,
    now: i64,
    refresh: F,
) -> Result<Option<(String, String)>, String>
where
    F: Fn(RefreshRequest) -> Fut,
    Fut: std::future::Future<Output = Result<TokenGrant, RefreshError>>,
{
    let Some(account) = read_auth(app).gitlab else {
        return Ok(None);
    };
    if !gitlab_needs_refresh(&account, now) {
        return Ok(Some(gitlab_info(&account)));
    }

    let _guard = REFRESH_LOCK.lock().await;
    let key = auth_key(app);
    // Another task may have refreshed (or signed out) while we waited.
    let Some(started_from) = read_auth(app).gitlab else {
        return Ok(None);
    };
    let mut account = started_from.clone();
    let stashed = refresh_state()
        .unsaved
        .get(&key)
        .filter(|(old, _)| *old == started_from.refresh_token)
        .map(|(_, a)| a.clone());
    let from_stash = stashed.is_some();
    if let Some(a) = stashed {
        account = a;
    }
    if !gitlab_needs_refresh(&account, now) {
        if !from_stash {
            return Ok(Some(gitlab_info(&account)));
        }
        // The rotated login is still fresh: just try to save it again.
        let commit = commit_gitlab(app, &started_from, Some(account.clone()))?;
        refresh_state().unsaved.remove(&key);
        return Ok(match commit {
            Commit::Applied => Some(gitlab_info(&account)),
            Commit::Superseded(cur) => cur.as_ref().map(gitlab_info),
        });
    }
    if refresh_state().backoff_until.get(&key).is_some_and(|t| *t > now) {
        return Ok(Some(gitlab_info(&account)));
    }

    let base = account.base_url.clone().unwrap_or_default();
    let client_id = account
        .client_id
        .clone()
        .filter(|c| !c.is_empty())
        .or_else(|| if base.is_empty() { gitlab_client_id() } else { None });
    let Some(client_id) = client_id else {
        return Ok(Some(gitlab_info(&account)));
    };
    let token_url = if base.is_empty() {
        "https://gitlab.com/oauth/token".to_string()
    } else {
        format!("{}/oauth/token", base.trim_end_matches('/'))
    };
    let refresh_token = account.refresh_token.clone().unwrap_or_default();
    let outcome = if refresh_token.is_empty() {
        // Nothing to refresh with: the sign-in cannot be recovered.
        Err(RefreshError::Rejected)
    } else {
        refresh(RefreshRequest { token_url, client_id, refresh_token }).await
    };

    // commit_gitlab re-reads git_auth.json under the auth lock: the account
    // may have been disconnected, replaced or a PAT edited while the request
    // was in flight, and that must win over this result.
    match outcome {
        Ok(grant) => {
            refresh_state().backoff_until.remove(&key);
            let mut updated = account.clone();
            updated.access_token = grant.access_token;
            if grant.refresh_token.is_some() {
                updated.refresh_token = grant.refresh_token;
            }
            updated.expires_at = grant.expires_at;
            match commit_gitlab(app, &started_from, Some(updated.clone())) {
                Ok(Commit::Applied) => {
                    refresh_state().unsaved.remove(&key);
                    Ok(Some(gitlab_info(&updated)))
                }
                Ok(Commit::Superseded(cur)) => {
                    refresh_state().unsaved.remove(&key);
                    Ok(cur.as_ref().map(gitlab_info))
                }
                Err(e) => {
                    refresh_state()
                        .unsaved
                        .insert(key, (started_from.refresh_token.clone(), updated));
                    Err(format!("GitLab sign-in was refreshed but could not be saved: {e}"))
                }
            }
        }
        Err(RefreshError::Rejected) => {
            refresh_state().unsaved.remove(&key);
            match commit_gitlab(app, &started_from, None)? {
                Commit::Applied => Ok(None),
                Commit::Superseded(cur) => Ok(cur.as_ref().map(gitlab_info)),
            }
        }
        Err(RefreshError::Refused(message)) => {
            refresh_state().backoff_until.insert(key, now + REFRESH_BACKOFF_SECS);
            Err(message)
        }
        Err(RefreshError::Transient) => {
            refresh_state().backoff_until.insert(key, now + REFRESH_BACKOFF_SECS);
            Ok(Some(gitlab_info(&account)))
        }
    }
}

pub async fn gitlab_oauth_info(app: &AppHandle) -> Result<Option<(String, String)>, String> {
    gitlab_info_with(app, now_secs(), http_refresh).await
}

/// Call before any git network operation so the credential store holds a
/// live GitLab token. Cheap when nothing is expiring.
pub async fn ensure_gitlab_fresh(app: &AppHandle) {
    if let Err(e) = gitlab_oauth_info(app).await {
        eprintln!("GitLab token refresh: {e}");
    }
}

fn repo_slug(name: &str) -> String {
    let mut out = String::new();
    let mut prev_dash = false;
    for c in name.trim().to_lowercase().chars() {
        let ok = c.is_ascii_alphanumeric() || matches!(c, '-' | '_' | '.');
        if ok {
            out.push(c);
            prev_dash = false;
        } else if !prev_dash && !out.is_empty() {
            out.push('-');
            prev_dash = true;
        }
    }
    out.trim_end_matches('-').to_string()
}

#[derive(Serialize)]
pub struct CreateRepoResult {
    pub url: String,
    pub slug: String,
}

#[derive(Serialize, Deserialize)]
pub struct UserRepoInfo {
    pub name: String,
    pub full_name: String,
    pub description: Option<String>,
    pub clone_url: String,
    pub html_url: String,
    pub private: bool,
    pub language: Option<String>,
    pub default_branch: Option<String>,
}

#[derive(Serialize)]
pub struct UserRepoPage {
    pub repos: Vec<UserRepoInfo>,
    pub has_more: bool,
}

const REPOS_PER_PAGE: u32 = 30;

pub async fn list_user_repos(
    app: AppHandle,
    provider: String,
    page: u32,
) -> Result<UserRepoPage, String> {
    let client = crate::http::client()?;

    match provider.as_str() {
        "github" => {
            let token =
                github_oauth_token(&app).ok_or("Sign in with GitHub first (Settings > Git)")?;
            let url = format!(
                "https://api.github.com/user/repos?per_page={}&sort=updated&page={}&type=all",
                REPOS_PER_PAGE, page
            );
            let resp = client
                .get(&url)
                .header("Accept", "application/vnd.github+json")
                .header("Authorization", format!("Bearer {}", token))
                .send()
                .await
                .map_err(|e| e.to_string())?;
            if !resp.status().is_success() {
                return Err(format!("GitHub API error ({}).", resp.status()));
            }
            let repos: Vec<serde_json::Value> = resp.json().await.map_err(|e| e.to_string())?;
            let has_more = repos.len() >= REPOS_PER_PAGE as usize;
            let items: Vec<UserRepoInfo> = repos
                .iter()
                .map(|r| UserRepoInfo {
                    name: r["name"].as_str().unwrap_or("").to_string(),
                    full_name: r["full_name"].as_str().unwrap_or("").to_string(),
                    description: r["description"].as_str().map(|s| s.to_string()),
                    clone_url: r["clone_url"].as_str().unwrap_or("").to_string(),
                    html_url: r["html_url"].as_str().unwrap_or("").to_string(),
                    private: r["private"].as_bool().unwrap_or(false),
                    language: r["language"].as_str().map(|s| s.to_string()),
                    default_branch: r["default_branch"].as_str().map(|s| s.to_string()),
                })
                .collect();
            Ok(UserRepoPage {
                repos: items,
                has_more,
            })
        }
        "gitlab" => {
            let (token, base) = gitlab_oauth_info(&app)
                .await?
                .ok_or("Sign in with GitLab first (Settings > Git)")?;
            let api_base = base.trim_end_matches('/');
            let url = format!(
                "{}/api/v4/projects?membership=true&order_by=updated_at&sort=desc&per_page={}&page={}",
                api_base, REPOS_PER_PAGE, page
            );
            let resp = client
                .get(&url)
                .header("Authorization", format!("Bearer {}", token))
                .send()
                .await
                .map_err(|e| e.to_string())?;
            if !resp.status().is_success() {
                return Err(format!("GitLab API error ({}).", resp.status()));
            }
            let repos: Vec<serde_json::Value> = resp.json().await.map_err(|e| e.to_string())?;
            let has_more = repos.len() >= REPOS_PER_PAGE as usize;
            let items: Vec<UserRepoInfo> = repos
                .iter()
                .map(|r| {
                    let path = r["path_with_namespace"].as_str().unwrap_or("");
                    let clone_url = r["http_url_to_repo"].as_str().unwrap_or("").to_string();
                    let web_url = r["web_url"].as_str().unwrap_or("").to_string();
                    let is_private = r["visibility"].as_str() == Some("private")
                        || r["visibility"].as_str() == Some("internal");
                    UserRepoInfo {
                        name: r["name"].as_str().unwrap_or("").to_string(),
                        full_name: path.to_string(),
                        description: r["description"]
                            .as_str()
                            .filter(|s| !s.is_empty())
                            .map(|s| s.to_string()),
                        clone_url,
                        html_url: web_url,
                        private: is_private,
                        language: r["language"].as_str().map(|s| s.to_string()),
                        default_branch: r["default_branch"].as_str().map(|s| s.to_string()),
                    }
                })
                .collect();
            Ok(UserRepoPage {
                repos: items,
                has_more,
            })
        }
        _ => Err(format!("Unknown provider: {}", provider)),
    }
}

pub async fn create_remote_repo(
    app: AppHandle,
    provider: String,
    name: String,
    private_repo: bool,
    path: String,
) -> Result<CreateRepoResult, String> {
    let slug = repo_slug(&name);
    if slug.is_empty() {
        return Err("Repository name is empty after cleaning".into());
    }

    // Check there is something to push before creating the remote, or a failed push leaves an empty repo behind.
    {
        let check_path = path.clone();
        tokio::task::spawn_blocking(move || {
            let has_commit = crate::git_helpers::git_cmd(&check_path, ["rev-parse", "--verify", "HEAD"]).is_ok();
            let branch = crate::git_helpers::git_cmd(&check_path, ["symbolic-ref", "--short", "HEAD"]);
            if !has_commit {
                return Err("Make a first commit before publishing this project.".to_string());
            }
            if branch.is_err() {
                return Err("Switch to a branch before publishing; HEAD is detached.".to_string());
            }
            Ok(())
        })
        .await
        .map_err(|e| e.to_string())??;
    }

    let client = crate::http::client()?;

    let (repo_url, token, api_base) = match provider.as_str() {
        "github" => {
            let token =
                github_oauth_token(&app).ok_or("Sign in with GitHub first (Settings > Git)")?;
            let body = serde_json::json!({
                "name": slug,
                "private": private_repo,
                "description": "Created with GodotHub",
            });
            let resp = client
                .post("https://api.github.com/user/repos")
                .header("Accept", "application/vnd.github+json")
                .header("Authorization", format!("Bearer {}", token))
                .header("Content-Type", "application/json")
                .body(body.to_string())
                .send()
                .await
                .map_err(|e| e.to_string())?;
            let status = resp.status();
            let text = resp.text().await.unwrap_or_default();
            if !status.is_success() {
                return Err(format!(
                    "GitHub failed to create the repository ({}). {}",
                    status,
                    text.trim()
                ));
            }
            let json: serde_json::Value = serde_json::from_str(&text).map_err(|e| e.to_string())?;
            let url = json["clone_url"]
                .as_str()
                .ok_or("GitHub response missing clone_url")?
                .to_string();
            (url, token, String::new())
        }
        "gitlab" => {
            let (token, base) = gitlab_oauth_info(&app)
                .await?
                .ok_or("Sign in with GitLab first (Settings > Git)")?;
            let visibility = if private_repo { "private" } else { "public" };
            let body = url::form_urlencoded::Serializer::new(String::new())
                .append_pair("name", &slug)
                .append_pair("path", &slug)
                .append_pair("visibility", visibility)
                .append_pair("initialize_with_readme", "false")
                .finish();
            let api = format!("{}/api/v4/projects", base.trim_end_matches('/'));
            let resp = client
                .post(&api)
                .header("Authorization", format!("Bearer {}", token))
                .header("Content-Type", "application/x-www-form-urlencoded")
                .body(body)
                .send()
                .await
                .map_err(|e| e.to_string())?;
            let status = resp.status();
            let text = resp.text().await.unwrap_or_default();
            if !status.is_success() {
                return Err(format!(
                    "GitLab failed to create the project ({}). {}",
                    status,
                    text.trim()
                ));
            }
            let json: serde_json::Value = serde_json::from_str(&text).map_err(|e| e.to_string())?;
            let url = json["http_url_to_repo"]
                .as_str()
                .ok_or("GitLab response missing http_url_to_repo")?
                .to_string();
            (url, token, base)
        }
        _ => return Err(format!("Unknown provider: {}", provider)),
    };

    let _ = token;
    let _ = api_base;
    let path2 = path.clone();
    let repo_url2 = repo_url.clone();
    tokio::task::spawn_blocking(move || {
        let remotes = crate::git_helpers::git_cmd(&path2, ["remote"]).unwrap_or_default();
        let has_origin = remotes.lines().any(|l| l.trim() == "origin");
        let verb = if has_origin { "set-url" } else { "add" };
        crate::git_helpers::git_cmd(&path2, ["remote", verb, "origin", &repo_url2])
            .map_err(|e| e.to_string())?;

        let branch = crate::git_helpers::git_cmd(&path2, ["rev-parse", "--abbrev-ref", "HEAD"])
            .unwrap_or_else(|_| "main".to_string())
            .trim()
            .to_string();
        crate::git_helpers::git_cmd(&path2, ["push", "-u", "origin", &branch])
            .map_err(|e| e.to_string())
    })
    .await
    .map_err(|e| e.to_string())??;

    Ok(CreateRepoResult {
        url: repo_url,
        slug,
    })
}

pub(crate) enum RemoteHost {
    GitHub,
    GitLab { api_base: String, token: Option<String> },
    Other,
}

pub(crate) struct RemoteRepo {
    pub(crate) web_url: String,
    pub(crate) repo_path: String,
    pub(crate) branch: String,
}

pub(crate) fn encode_component(s: &str) -> String {
    url::form_urlencoded::byte_serialize(s.as_bytes()).collect()
}

pub(crate) fn resolve_remote_repo(path: &str, local_branch: Option<&str>) -> Option<RemoteRepo> {
    let git = |args: &[&str]| {
        crate::git_helpers::git_cmd(path, args)
            .ok()
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty())
    };
    let branch = match local_branch {
        Some(b) => b.to_string(),
        None => git(&["rev-parse", "--abbrev-ref", "HEAD"]).filter(|b| b != "HEAD")?,
    };
    let remote = git(&["config", &format!("branch.{branch}.remote")]).filter(|r| r != ".").or_else(|| {
        let remotes = git(&["remote"])?;
        let names: Vec<&str> = remotes.lines().map(str::trim).collect();
        names
            .iter()
            .find(|r| **r == "origin")
            .or_else(|| names.first())
            .map(|r| r.to_string())
    })?;
    let url = git(&["remote", "get-url", &remote])?;
    let remote_branch = git(&["config", &format!("branch.{branch}.merge")])
        .and_then(|m| m.strip_prefix("refs/heads/").map(str::to_string))
        .unwrap_or(branch);
    let web_url = crate::git::to_web_url(&url);
    let (scheme, rest) = web_url.split_once("://")?;
    let (authority, repo_path) = rest.split_once('/')?;
    let host = authority.rsplit_once('@').map(|(_, h)| h).unwrap_or(authority);
    let repo_path = repo_path.trim_matches('/').to_string();
    Some(RemoteRepo {
        web_url: format!("{scheme}://{host}/{repo_path}"),
        repo_path,
        branch: remote_branch,
    })
}

pub(crate) async fn remote_host(app: &AppHandle, web_url: &str) -> RemoteHost {
    let host = host_from_base_url(web_url).to_ascii_lowercase();
    if host == "github.com" {
        return RemoteHost::GitHub;
    }
    if let Ok(Some((token, base))) = gitlab_oauth_info(app).await {
        if host_from_base_url(&base).eq_ignore_ascii_case(&host) {
            return RemoteHost::GitLab {
                api_base: base.trim_end_matches('/').to_string(),
                token: Some(token),
            };
        }
    }
    if host == "gitlab.com" {
        return RemoteHost::GitLab {
            api_base: "https://gitlab.com".to_string(),
            token: None,
        };
    }
    RemoteHost::Other
}

fn api_client() -> Result<reqwest::Client, String> {
    crate::http::client()
}

const API_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(10);

async fn get_json(
    client: &reqwest::Client,
    url: &str,
    token: Option<&str>,
) -> Result<Option<serde_json::Value>, String> {
    let mut req = client
        .get(url)
        .timeout(API_TIMEOUT)
        .header("Accept", "application/vnd.github+json");
    if let Some(t) = token {
        req = req.header("Authorization", format!("Bearer {t}"));
    }
    let resp = req.send().await.map_err(|e| e.to_string())?;
    let status = resp.status();
    if status == reqwest::StatusCode::NOT_FOUND {
        return Ok(None);
    }
    if !status.is_success() {
        return Err(format!("The git host answered {status}"));
    }
    resp.json().await.map(Some).map_err(|e| e.to_string())
}

async fn post_json(
    client: &reqwest::Client,
    url: &str,
    token: &str,
    body: serde_json::Value,
    provider: &str,
) -> Result<serde_json::Value, String> {
    let resp = client
        .post(url)
        .timeout(API_TIMEOUT)
        .header("Accept", "application/vnd.github+json")
        .header("Authorization", format!("Bearer {token}"))
        .json(&body)
        .send()
        .await
        .map_err(|e| e.to_string())?;
    let status = resp.status();
    let text = resp.text().await.unwrap_or_default();
    if !status.is_success() {
        return Err(format!(
            "{provider} could not open the pull request ({status}). {}",
            text.trim()
        ));
    }
    serde_json::from_str(&text).map_err(|e| e.to_string())
}

fn compare_url(repo: &RemoteRepo, base: &str) -> String {
    format!(
        "{}/compare/{}...{}?expand=1",
        repo.web_url,
        encode_component(base),
        encode_component(&repo.branch)
    )
}

pub async fn git_branch_protection(app: AppHandle, path: String) -> Result<bool, String> {
    let Some(repo) = tokio::task::spawn_blocking(move || resolve_remote_repo(&path, None))
        .await
        .map_err(|e| e.to_string())?
    else {
        return Ok(false);
    };
    let client = api_client()?;
    match remote_host(&app, &repo.web_url).await {
        RemoteHost::GitHub => {
            let token = github_oauth_token(&app);
            let base = format!("https://api.github.com/repos/{}", repo.repo_path);
            let branch = encode_component(&repo.branch).replace("%2F", "/");
            let protected = get_json(&client, &format!("{base}/branches/{branch}"), token.as_deref())
                .await?
                .and_then(|b| b["protected"].as_bool())
                .unwrap_or(false);
            if protected {
                return Ok(true);
            }
            let rules = get_json(&client, &format!("{base}/rules/branches/{branch}"), token.as_deref())
                .await?
                .and_then(|r| r.as_array().cloned())
                .unwrap_or_default();
            Ok(rules
                .iter()
                .any(|r| matches!(r["type"].as_str(), Some("pull_request" | "update"))))
        }
        RemoteHost::GitLab { api_base, token } => {
            let url = format!(
                "{}/api/v4/projects/{}/repository/branches/{}",
                api_base,
                encode_component(&repo.repo_path),
                encode_component(&repo.branch)
            );
            Ok(get_json(&client, &url, token.as_deref())
                .await?
                .and_then(|b| b["protected"].as_bool())
                .unwrap_or(false))
        }
        RemoteHost::Other => Ok(false),
    }
}

pub async fn git_open_pull_request(
    app: AppHandle,
    path: String,
    branch: String,
    base: String,
    title: String,
) -> Result<String, String> {
    let repo = tokio::task::spawn_blocking(move || resolve_remote_repo(&path, Some(&branch)))
        .await
        .map_err(|e| e.to_string())?
        .ok_or("No git remote is configured for this project")?;
    let client = api_client()?;
    match remote_host(&app, &repo.web_url).await {
        RemoteHost::GitHub => {
            let Some(token) = github_oauth_token(&app) else {
                return Ok(compare_url(&repo, &base));
            };
            let json = post_json(
                &client,
                &format!("https://api.github.com/repos/{}/pulls", repo.repo_path),
                &token,
                serde_json::json!({ "title": title, "head": repo.branch, "base": base }),
                "GitHub",
            )
            .await?;
            json["html_url"]
                .as_str()
                .map(str::to_string)
                .ok_or_else(|| "GitHub response missing html_url".to_string())
        }
        RemoteHost::GitLab {
            api_base,
            token: Some(token),
        } => {
            let json = post_json(
                &client,
                &format!(
                    "{}/api/v4/projects/{}/merge_requests",
                    api_base,
                    encode_component(&repo.repo_path)
                ),
                &token,
                serde_json::json!({
                    "source_branch": repo.branch,
                    "target_branch": base,
                    "title": title,
                }),
                "GitLab",
            )
            .await?;
            json["web_url"]
                .as_str()
                .map(str::to_string)
                .ok_or_else(|| "GitLab response missing web_url".to_string())
        }
        RemoteHost::GitLab { token: None, .. } => Ok(format!(
            "{}/-/merge_requests/new?merge_request%5Bsource_branch%5D={}&merge_request%5Btarget_branch%5D={}",
            repo.web_url,
            encode_component(&repo.branch),
            encode_component(&base)
        )),
        RemoteHost::Other => Ok(compare_url(&repo, &base)),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{EventSink, Host, Paths};
    use std::sync::atomic::{AtomicUsize, Ordering};
    use std::sync::Arc;

    struct NoEvents;
    impl EventSink for NoEvents {
        fn emit(&self, _event: &str, _payload: &serde_json::value::RawValue) {}
    }

    struct NoHost;
    impl Host for NoHost {
        fn show_main_window(&self) {}
        fn hide_main_window(&self) {}
        fn exit(&self, _code: i32) {}
        fn refresh_menus(&self) {}
    }

    static DIR_COUNTER: AtomicUsize = AtomicUsize::new(0);

    #[test]
    fn host_parsing_drops_scheme_path_and_userinfo() {
        assert_eq!(host_from_base_url("HTTPS://Git.Example.com/some/path?x=1"), "Git.Example.com");
        assert_eq!(host_from_base_url("git.example.com:8443/"), "git.example.com:8443");
        assert_eq!(host_from_base_url("https://me:tok@host.dev/x"), "host.dev");
    }

    #[test]
    fn saving_over_an_unreadable_auth_file_keeps_the_bytes_aside() {
        let app = test_app();
        let path = auth_file(&app).unwrap();
        std::fs::write(&path, "{ not json").unwrap();
        save_git_pat(app.clone(), "h.dev".into(), "u".into(), "t".into()).unwrap();
        let kept = std::fs::read_to_string(path.with_file_name(format!("{}.corrupt", path.file_name().unwrap().to_string_lossy()))).unwrap();
        assert_eq!(kept, "{ not json");
        assert_eq!(read_auth(&app).pats.len(), 1);
    }

    #[test]
    fn saving_falls_back_to_the_backup_when_the_file_is_damaged() {
        let app = test_app();
        save_git_pat(app.clone(), "a.dev".into(), "u".into(), "t".into()).unwrap();
        save_git_pat(app.clone(), "b.dev".into(), "u".into(), "t".into()).unwrap();
        std::fs::write(auth_file(&app).unwrap(), "{ broken").unwrap();
        save_git_pat(app.clone(), "c.dev".into(), "u".into(), "t".into()).unwrap();
        let hosts: Vec<String> = read_auth(&app).pats.into_iter().map(|p| p.host).collect();
        assert!(hosts.contains(&"a.dev".to_string()));
    }

    fn test_app() -> AppHandle {
        let root = std::env::temp_dir().join(format!(
            "godothub-git-auth-test-{}-{}",
            std::process::id(),
            DIR_COUNTER.fetch_add(1, Ordering::SeqCst)
        ));
        let _ = std::fs::remove_dir_all(&root);
        AppHandle::new(
            Paths::at(root.join("data"), root.join("config"), root.join("cache")),
            Arc::new(NoEvents),
            Arc::new(NoHost),
        )
    }

    fn gitlab_account(expires_at: Option<i64>, refresh: Option<&str>) -> GitAccount {
        GitAccount {
            username: "u".into(),
            access_token: "old-access".into(),
            base_url: None,
            refresh_token: refresh.map(str::to_string),
            expires_at,
            client_id: Some("cid".into()),
        }
    }

    fn store(app: &AppHandle, acc: GitAccount) {
        let mut auth = GitAuthFile::default();
        auth.gitlab = Some(acc);
        write_auth(app, &auth).unwrap();
    }

    const NOW: i64 = 1_000_000;

    #[test]
    fn old_git_auth_json_without_refresh_fields_still_loads() {
        let app = test_app();
        let old = r#"{"gitlab":{"username":"u","access_token":"tok","base_url":"https://git.example.com"},"pats":[]}"#;
        std::fs::write(auth_file(&app).unwrap(), old).unwrap();
        let acc = read_auth(&app).gitlab.expect("account loads");
        assert_eq!(acc.access_token, "tok");
        assert!(acc.refresh_token.is_none() && acc.expires_at.is_none() && acc.client_id.is_none());
    }

    #[tokio::test]
    async fn old_account_without_expiry_is_never_refreshed() {
        let app = test_app();
        store(&app, gitlab_account(None, None));
        let calls = AtomicUsize::new(0);
        let got = gitlab_info_with(&app, NOW, |_| async {
            calls.fetch_add(1, Ordering::SeqCst);
            Err(RefreshError::Transient)
        })
        .await
        .unwrap();
        assert_eq!(got.unwrap().0, "old-access");
        assert_eq!(calls.load(Ordering::SeqCst), 0);
    }

    #[tokio::test]
    async fn fresh_token_is_not_refreshed() {
        let app = test_app();
        store(&app, gitlab_account(Some(NOW + 3600), Some("r1")));
        let calls = AtomicUsize::new(0);
        let got = gitlab_info_with(&app, NOW, |_| async {
            calls.fetch_add(1, Ordering::SeqCst);
            Err(RefreshError::Transient)
        })
        .await
        .unwrap();
        assert_eq!(got.unwrap().0, "old-access");
        assert_eq!(calls.load(Ordering::SeqCst), 0);
    }

    #[tokio::test]
    async fn token_expiring_in_30s_is_refreshed_before_use() {
        let app = test_app();
        store(&app, gitlab_account(Some(NOW + 30), Some("r1")));
        let seen = std::sync::Mutex::new(Vec::new());
        let got = gitlab_info_with(&app, NOW, |req| {
            seen.lock().unwrap().push((req.token_url.clone(), req.client_id.clone(), req.refresh_token.clone()));
            async {
                Ok(TokenGrant {
                    access_token: "new-access".into(),
                    refresh_token: Some("r2".into()),
                    expires_at: Some(NOW + 7200),
                })
            }
        })
        .await
        .unwrap();
        let (token, base) = got.unwrap();
        assert_eq!(token, "new-access");
        assert_eq!(base, "https://gitlab.com");
        assert_eq!(
            seen.lock().unwrap().as_slice(),
            &[("https://gitlab.com/oauth/token".to_string(), "cid".to_string(), "r1".to_string())]
        );
        let saved = read_auth(&app).gitlab.unwrap();
        assert_eq!(saved.access_token, "new-access");
        assert_eq!(saved.refresh_token.as_deref(), Some("r2"));
        assert_eq!(saved.expires_at, Some(NOW + 7200));
        let creds = std::fs::read_to_string(credentials_store_file(&app).unwrap()).unwrap();
        assert!(creds.contains("new-access") && !creds.contains("old-access"));
    }

    #[tokio::test]
    async fn self_hosted_refresh_uses_its_own_token_url() {
        let app = test_app();
        let mut acc = gitlab_account(Some(NOW - 5), Some("r1"));
        acc.base_url = Some("https://git.example.com/".into());
        store(&app, acc);
        let url = std::sync::Mutex::new(String::new());
        gitlab_info_with(&app, NOW, |req| {
            *url.lock().unwrap() = req.token_url.clone();
            async {
                Ok(TokenGrant { access_token: "n".into(), refresh_token: None, expires_at: None })
            }
        })
        .await
        .unwrap()
        .unwrap();
        assert_eq!(url.lock().unwrap().as_str(), "https://git.example.com/oauth/token");
        // Response without a new refresh token keeps the old one.
        assert_eq!(read_auth(&app).gitlab.unwrap().refresh_token.as_deref(), Some("r1"));
    }

    #[tokio::test]
    async fn rejected_refresh_clears_the_account_and_reports_signed_out() {
        let app = test_app();
        store(&app, gitlab_account(Some(NOW + 30), Some("r1")));
        let got = gitlab_info_with(&app, NOW, |_| async { Err(RefreshError::Rejected) }).await.unwrap();
        assert!(got.is_none());
        assert!(read_auth(&app).gitlab.is_none());
        assert!(get_git_auth_state(app.clone()).gitlab.is_none());
        let creds = std::fs::read_to_string(credentials_store_file(&app).unwrap()).unwrap();
        assert!(!creds.contains("old-access"));
    }

    #[tokio::test]
    async fn transient_refresh_failure_keeps_the_account() {
        let app = test_app();
        store(&app, gitlab_account(Some(NOW + 30), Some("r1")));
        let got = gitlab_info_with(&app, NOW, |_| async { Err(RefreshError::Transient) }).await.unwrap();
        assert_eq!(got.unwrap().0, "old-access");
        assert!(read_auth(&app).gitlab.is_some());
    }

    fn grant(access: &str, refresh: &str) -> TokenGrant {
        TokenGrant {
            access_token: access.into(),
            refresh_token: Some(refresh.into()),
            expires_at: Some(NOW + 7200),
        }
    }

    #[tokio::test]
    async fn disconnect_during_a_slow_refresh_stays_disconnected() {
        let app = test_app();
        store(&app, gitlab_account(Some(NOW + 30), Some("r1")));
        let started = tokio::sync::Notify::new();
        let release = tokio::sync::Notify::new();
        let (got, ()) = tokio::join!(
            gitlab_info_with(&app, NOW, |_| async {
                started.notify_one();
                release.notified().await;
                Ok(grant("new-access", "r2"))
            }),
            async {
                started.notified().await;
                disconnect_git_auth(app.clone(), "gitlab".into()).unwrap();
                release.notify_one();
            }
        );
        assert!(got.unwrap().is_none());
        assert!(read_auth(&app).gitlab.is_none());
        let creds = std::fs::read_to_string(credentials_store_file(&app).unwrap()).unwrap();
        assert!(!creds.contains("new-access") && !creds.contains("old-access"));
    }

    #[tokio::test]
    async fn pat_added_during_a_refresh_survives() {
        let app = test_app();
        store(&app, gitlab_account(Some(NOW + 30), Some("r1")));
        let started = tokio::sync::Notify::new();
        let release = tokio::sync::Notify::new();
        let (got, ()) = tokio::join!(
            gitlab_info_with(&app, NOW, |_| async {
                started.notify_one();
                release.notified().await;
                Ok(grant("new-access", "r2"))
            }),
            async {
                started.notified().await;
                save_git_pat(app.clone(), "git.example.com".into(), "me".into(), "pat-secret".into()).unwrap();
                release.notify_one();
            }
        );
        assert_eq!(got.unwrap().unwrap().0, "new-access");
        let auth = read_auth(&app);
        assert_eq!(auth.pats.len(), 1);
        assert_eq!(auth.gitlab.unwrap().refresh_token.as_deref(), Some("r2"));
    }

    #[tokio::test]
    async fn new_sign_in_during_a_refresh_is_not_overwritten() {
        let app = test_app();
        store(&app, gitlab_account(Some(NOW + 30), Some("r1")));
        let started = tokio::sync::Notify::new();
        let release = tokio::sync::Notify::new();
        let (got, ()) = tokio::join!(
            gitlab_info_with(&app, NOW, |_| async {
                started.notify_one();
                release.notified().await;
                Ok(grant("stale-refresh-result", "r2"))
            }),
            async {
                started.notified().await;
                let mut other = gitlab_account(Some(NOW + 9000), Some("fresh-r"));
                other.access_token = "signed-in-again".into();
                store(&app, other);
                release.notify_one();
            }
        );
        assert_eq!(got.unwrap().unwrap().0, "signed-in-again");
        assert_eq!(read_auth(&app).gitlab.unwrap().access_token, "signed-in-again");
    }

    #[test]
    fn only_invalid_grant_signs_the_user_out() {
        assert!(matches!(
            refresh_failure(400, r#"{"error":"invalid_grant","error_description":"x"}"#),
            RefreshError::Rejected
        ));
        assert!(matches!(refresh_failure(401, r#"{"error":"invalid_grant"}"#), RefreshError::Rejected));
        assert!(matches!(refresh_failure(401, r#"{"error":"invalid_client"}"#), RefreshError::Refused(_)));
        assert!(matches!(refresh_failure(400, "<html>proxy</html>"), RefreshError::Refused(_)));
        assert!(matches!(refresh_failure(502, ""), RefreshError::Transient));
        assert!(matches!(refresh_failure(500, r#"{"error":"invalid_grant"}"#), RefreshError::Transient));
    }

    #[tokio::test]
    async fn refused_refresh_keeps_the_account_and_returns_an_error() {
        let app = test_app();
        store(&app, gitlab_account(Some(NOW + 30), Some("r1")));
        let got = gitlab_info_with(&app, NOW, |_| async {
            Err(refresh_failure(401, r#"{"error":"invalid_client"}"#))
        })
        .await;
        assert!(got.unwrap_err().contains("invalid_client"));
        assert_eq!(read_auth(&app).gitlab.unwrap().refresh_token.as_deref(), Some("r1"));
    }

    #[tokio::test]
    async fn empty_refresh_token_signs_out_without_a_request() {
        let app = test_app();
        store(&app, gitlab_account(Some(NOW - 5), Some("")));
        let calls = AtomicUsize::new(0);
        let got = gitlab_info_with(&app, NOW, |_| async {
            calls.fetch_add(1, Ordering::SeqCst);
            Err(RefreshError::Transient)
        })
        .await
        .unwrap();
        assert!(got.is_none());
        assert_eq!(calls.load(Ordering::SeqCst), 0);
        assert!(read_auth(&app).gitlab.is_none());
    }

    #[tokio::test]
    async fn transient_failure_backs_off_for_a_minute() {
        let app = test_app();
        store(&app, gitlab_account(Some(NOW + 30), Some("r1")));
        let calls = AtomicUsize::new(0);
        let call = |_| async {
            calls.fetch_add(1, Ordering::SeqCst);
            Err(RefreshError::Transient)
        };
        gitlab_info_with(&app, NOW, call).await.unwrap();
        assert_eq!(calls.load(Ordering::SeqCst), 1);
        let got = gitlab_info_with(&app, NOW + 10, call).await.unwrap();
        assert_eq!(got.unwrap().0, "old-access");
        assert_eq!(calls.load(Ordering::SeqCst), 1, "no retry inside the backoff window");
        gitlab_info_with(&app, NOW + REFRESH_BACKOFF_SECS + 1, call).await.unwrap();
        assert_eq!(calls.load(Ordering::SeqCst), 2, "retries after the window");
    }

    #[tokio::test]
    async fn failing_to_save_a_rotated_login_reports_it_and_keeps_the_token() {
        let app = test_app();
        store(&app, gitlab_account(Some(NOW + 30), Some("r1")));
        // A directory where the credential store file goes makes the second half of the save fail.
        let creds = credentials_store_file(&app).unwrap();
        let _ = std::fs::remove_file(&creds);
        std::fs::create_dir_all(&creds).unwrap();
        let got = gitlab_info_with(&app, NOW, |_| async { Ok(grant("new-access", "r2")) }).await;
        assert!(got.unwrap_err().contains("could not be saved"));
        // git_auth.json was written before the failure, so the rotated token is not lost.
        assert_eq!(read_auth(&app).gitlab.unwrap().refresh_token.as_deref(), Some("r2"));
    }

    #[test]
    fn token_response_maps_to_expiry() {
        let json = serde_json::json!({
            "access_token": "a", "refresh_token": "r", "expires_in": 7200, "created_at": 5
        });
        let g = parse_token_grant(&json, NOW).unwrap();
        assert_eq!(g.refresh_token.as_deref(), Some("r"));
        assert_eq!(g.expires_at, Some(NOW + 7200));
        let bare = parse_token_grant(&serde_json::json!({"access_token": "a"}), NOW).unwrap();
        assert!(bare.refresh_token.is_none() && bare.expires_at.is_none());
        assert!(parse_token_grant(&serde_json::json!({}), NOW).is_err());
    }
}
