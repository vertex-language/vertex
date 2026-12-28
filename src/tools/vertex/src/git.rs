//! Git dependency fetching and checkout cache under `$VERTEX_HOME/git`
//! (default `~/.vertex/git`, beside `~/.vertex/bin` from `./x install`).
//! Uses the system `git` binary.

use std::fs;
use std::path::{Path, PathBuf};
use std::process::Command;

use crate::manifest::GitRefSpec;
use crate::sha256;
use crate::spec;

#[derive(Clone, Debug)]
pub struct GitCheckout {
    pub rev: String,
    pub dir: PathBuf,
    pub resolved_tag: Option<String>,
    pub resolved_branch: Option<String>,
}

pub fn vertex_home() -> PathBuf {
    if let Ok(home) = std::env::var("VERTEX_HOME")
        && !home.is_empty()
    {
        return PathBuf::from(home);
    }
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
/// commit SHA), returning the full 40-char commit hash, resolved tag/branch
/// kind, and checkout path.
pub fn fetch_and_checkout(
    url: &str,
    git_ref: &GitRefSpec,
    locked_rev: Option<&str>,
    locked_tag: Option<&str>,
    locked_branch: Option<&str>,
    force_update: bool,
    offline: bool,
) -> Result<GitCheckout, String> {
    spec::validate_git_url(url)?;
    let git_root = vertex_home().join("git");
    let key = &sha256::hash_str(url)[..16];
    let db = git_root.join("db").join(key);

    if !db.exists() {
        if offline {
            return Err(format!(
                "git repository `{url}` is not in the local cache (running with `--offline`)"
            ));
        }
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

    // §7.2: `update` moves `*` and branches; tags and commits stay where they are.
    let should_refresh = force_update && !git_ref.is_pinned_tag_or_rev();

    let (rev, resolved_tag, resolved_branch) = if let Some(sha) = locked_rev
        && !should_refresh
    {
        if !commit_exists(&db, sha) {
            if offline {
                return Err(format!(
                    "commit `{sha}` of `{url}` is not in the local cache (running with `--offline`)"
                ));
            }
            fetch_origin(&db, url)?;
        }
        let full = resolve_commit(&db, sha)?;
        let (rtag, rbranch) = match git_ref {
            GitRefSpec::Tag(t) => (Some(t.clone()), None),
            GitRefSpec::Branch(b) => (None, Some(b.clone())),
            GitRefSpec::TagOrBranch(_) => (
                locked_tag.map(str::to_string),
                locked_branch.map(str::to_string),
            ),
            GitRefSpec::Default | GitRefSpec::Rev(_) => (None, None),
        };
        (full, rtag, rbranch)
    } else {
        if should_refresh || !try_resolve_local(&db, git_ref) {
            if offline {
                return Err(format!(
                    "ref `{}` of `{url}` is not in the local cache (running with `--offline`)",
                    git_ref.describe()
                ));
            }
            fetch_origin(&db, url)?;
        }
        resolve_ref(&db, url, git_ref)?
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

    Ok(GitCheckout {
        rev,
        dir: checkout,
        resolved_tag,
        resolved_branch,
    })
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
        // Not `status()`: git prints `fatal: Not a valid object name` for a commit it lacks.
        .output()
        .is_ok_and(|o| o.status.success())
}

fn try_resolve_local(db: &Path, git_ref: &GitRefSpec) -> bool {
    match git_ref {
        GitRefSpec::Rev(r) => commit_exists(db, r),
        GitRefSpec::Tag(t) => rev_parse(db, &format!("refs/tags/{t}^{{commit}}")).is_ok(),
        // For default HEAD, branches, and unresolved `@ref`, refresh when online
        // unless offline mode is set (handled below).
        GitRefSpec::Default | GitRefSpec::Branch(_) | GitRefSpec::TagOrBranch(_) => false,
    }
}

fn resolve_ref(
    db: &Path,
    url: &str,
    git_ref: &GitRefSpec,
) -> Result<(String, Option<String>, Option<String>), String> {
    match git_ref {
        GitRefSpec::Rev(r) => Ok((resolve_commit(db, r)?, None, None)),
        GitRefSpec::Tag(t) => {
            let rev = rev_parse(db, &format!("refs/tags/{t}^{{commit}}"))?;
            Ok((rev, Some(t.clone()), None))
        }
        GitRefSpec::Branch(b) => {
            let rev = rev_parse(db, &format!("refs/heads/{b}^{{commit}}"))?;
            Ok((rev, None, Some(b.clone())))
        }
        GitRefSpec::TagOrBranch(name) => {
            let tag_rev = rev_parse(db, &format!("refs/tags/{name}^{{commit}}")).ok();
            let branch_rev = rev_parse(db, &format!("refs/heads/{name}^{{commit}}")).ok();
            match (tag_rev, branch_rev) {
                (Some(_), Some(_)) => Err(format!(
                    "ambiguous ref `{name}` in `{url}`: both a tag and a branch named `{name}` exist; write `tag = \"{name}\"` or `branch = \"{name}\"` in `vs.mod`"
                )),
                (Some(rev), None) => Ok((rev, Some(name.clone()), None)),
                (None, Some(rev)) => Ok((rev, None, Some(name.clone()))),
                (None, None) => Err(format!(
                    "could not find tag or branch `{name}` in `{url}`"
                )),
            }
        }
        GitRefSpec::Default => {
            let rev = rev_parse(db, "HEAD^{commit}")?;
            Ok((rev, None, None))
        }
    }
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
