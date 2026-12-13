//! Git dependency fetching and checkout cache under `$VERTEX_HOME/git`
//! (default `~/.vertex/git`, beside `~/.vertex/bin` from `./x install`).
//! Uses the system `git` binary.

use std::fs;
use std::path::{Path, PathBuf};
use std::process::Command;

use crate::sha256;

#[derive(Clone, Copy, Debug)]
pub struct GitRef<'a> {
    pub rev: Option<&'a str>,
    pub tag: Option<&'a str>,
    pub branch: Option<&'a str>,
}

#[derive(Clone, Debug)]
pub struct GitCheckout {
    pub rev: String,
    pub dir: PathBuf,
}

pub fn vertex_home() -> PathBuf {
    if let Ok(home) = std::env::var("VERTEX_HOME")
        && !home.is_empty()
    {
        return PathBuf::from(home);
    }
    // `USERPROFILE` is Windows' home folder, where `HOME` is usually unset.
    for var in ["HOME", "USERPROFILE"] {
        if let Ok(home) = std::env::var(var)
            && !home.is_empty()
        {
            return PathBuf::from(home).join(".vertex");
        }
    }
    std::env::temp_dir().join(".vertex")
}

/// Ensures `url` is cloned and checked out at the requested ref (or locked
/// commit SHA), returning the full 40-char commit hash and checkout path.
pub fn fetch_and_checkout(
    url: &str,
    git_ref: GitRef<'_>,
    locked_rev: Option<&str>,
    force_update: bool,
) -> Result<GitCheckout, String> {
    let git_root = vertex_home().join("git");
    let key = &sha256::hash_str(url)[..16];
    let db = git_root.join("db").join(key);

    if !db.exists() {
        fs::create_dir_all(db.parent().unwrap())
            .map_err(|e| format!("could not create git cache dir: {e}"))?;
        let tmp_db = git_root.join("db").join(format!("{key}.tmp.{}", std::process::id()));
        let _ = fs::remove_dir_all(&tmp_db);
        run_git(&["clone", "--bare", "--quiet", url, tmp_db.to_str().unwrap()], None)?;
        if let Err(e) = fs::rename(&tmp_db, &db) {
            let _ = fs::remove_dir_all(&tmp_db);
            if !db.exists() {
                return Err(format!("could not move cloned git cache into place: {e}"));
            }
        }
    }

    let rev = if let Some(sha) = locked_rev
        && !force_update
    {
        if !commit_exists(&db, sha) {
            fetch_origin(&db, url)?;
        }
        resolve_commit(&db, sha)?
    } else {
        if force_update || !try_resolve_ref(&db, git_ref).is_some() {
            fetch_origin(&db, url)?;
        }
        resolve_ref(&db, git_ref)?
    };

    let short = &rev[..rev.len().min(16)];
    let checkout = git_root.join("checkouts").join(key).join(short);
    if !checkout.exists() {
        fs::create_dir_all(checkout.parent().unwrap())
            .map_err(|e| format!("could not create checkout dir: {e}"))?;
        let tmp = git_root
            .join("checkouts")
            .join(key)
            .join(format!("{short}.tmp.{}", std::process::id()));
        let _ = fs::remove_dir_all(&tmp);
        run_git(
            &["clone", "--no-checkout", "--quiet", db.to_str().unwrap(), tmp.to_str().unwrap()],
            None,
        )?;
        run_git(&["checkout", "--detach", "--quiet", &rev], Some(&tmp))?;
        if let Err(e) = fs::rename(&tmp, &checkout) {
            let _ = fs::remove_dir_all(&tmp);
            if !checkout.exists() {
                return Err(format!("could not move checkout into place: {e}"));
            }
        }
    }

    Ok(GitCheckout { rev, dir: checkout })
}

fn fetch_origin(db: &Path, url: &str) -> Result<(), String> {
    run_git(
        &[
            "fetch",
            "--quiet",
            "--force",
            "--tags",
            url,
            "+refs/heads/*:refs/heads/*",
            "+refs/tags/*:refs/tags/*",
        ],
        Some(db),
    )
}

fn commit_exists(db: &Path, sha: &str) -> bool {
    let spec = format!("{sha}^{{commit}}");
    Command::new("git")
        .args(["cat-file", "-e", &spec])
        .current_dir(db)
        .status()
        .is_ok_and(|s| s.success())
}

fn try_resolve_ref(db: &Path, git_ref: GitRef<'_>) -> Option<String> {
    // For branch or default HEAD, always prefer fetching on first unresolved
    // lookup so we don't serve a stale cached branch; only pinned rev/tag
    // short-circuits without a fetch.
    if git_ref.rev.is_some() || git_ref.tag.is_some() {
        resolve_ref(db, git_ref).ok()
    } else {
        None
    }
}

fn resolve_ref(db: &Path, git_ref: GitRef<'_>) -> Result<String, String> {
    if let Some(r) = git_ref.rev {
        return resolve_commit(db, r);
    }
    if let Some(t) = git_ref.tag {
        let spec = format!("refs/tags/{t}^{{commit}}");
        return rev_parse(db, &spec);
    }
    if let Some(b) = git_ref.branch {
        let spec = format!("refs/heads/{b}^{{commit}}");
        return rev_parse(db, &spec);
    }
    rev_parse(db, "HEAD^{commit}")
}

fn resolve_commit(db: &Path, rev: &str) -> Result<String, String> {
    let spec = format!("{rev}^{{commit}}");
    rev_parse(db, &spec)
}

fn rev_parse(db: &Path, spec: &str) -> Result<String, String> {
    let out = Command::new("git")
        .args(["rev-parse", "--verify", spec])
        .current_dir(db)
        .output()
        .map_err(|e| format!("failed to run `git`: {e}"))?;
    if !out.status.success() {
        let err = String::from_utf8_lossy(&out.stderr);
        return Err(format!("git could not resolve `{spec}`: {}", err.trim()));
    }
    Ok(String::from_utf8_lossy(&out.stdout).trim().to_string())
}

fn run_git(args: &[&str], cwd: Option<&Path>) -> Result<(), String> {
    let mut cmd = Command::new("git");
    // Check sources out byte for byte as committed: Git for Windows turns
    // LF into CRLF by default, which would change every checksum in `vs.sum`.
    // (`clone -c` keeps the setting in the new checkout for its `checkout`.)
    cmd.args(["-c", "core.autocrlf=false"]);
    cmd.args(args);
    cmd.env("GIT_TERMINAL_PROMPT", "0");
    if let Some(dir) = cwd {
        cmd.current_dir(dir);
    }
    let out = cmd.output().map_err(|e| format!("failed to run `git`: {e}"))?;
    if !out.status.success() {
        let err = String::from_utf8_lossy(&out.stderr);
        return Err(format!("`git {}` failed: {}", args.join(" "), err.trim()));
    }
    Ok(())
}
