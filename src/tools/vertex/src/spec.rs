//! Package specifiers (§3.2), dependency string parsing (§4.3), and canonical
//! Git URL normalization (§5 rule 4).

use crate::manifest::{DepSpec, GitRefSpec, validate_module_name};

/// Default GitHub organization for official bare package names.
pub const OFFICIAL_ORG: &str = "vertex-language";

/// Result of parsing a CLI specifier (`vertex add <spec>`).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ParsedCliSpec {
    /// Expected package name if statically determined (e.g. `regex`,
    /// `@alice/regex`, `@acme/auth`); `None` for local paths, subdirectories,
    /// or arbitrary URLs whose name comes from the target `vs.mod`.
    pub inferred_name: Option<String>,
    pub dep: DepSpec,
}

/// Validates a Git URL (only safe schemes, never starting with `-`).
pub fn validate_git_url(url: &str) -> Result<(), String> {
    if url.is_empty() {
        return Err("git URL cannot be empty".to_string());
    }
    if url.starts_with('-') {
        return Err(format!("invalid git URL `{url}`: URL cannot start with `-`"));
    }
    let ok = url.starts_with("https://")
        || url.starts_with("ssh://")
        || url.starts_with("git@")
        || url.starts_with("file://");
    if !ok {
        return Err(format!(
            "unsupported git URL `{url}`: expected `https://`, `ssh://`, `git@`, or `file://`"
        ));
    }
    Ok(())
}

/// Validates a repository subdirectory (`dir`): must be relative, non-empty,
/// and never contain `..` or `\0` or backslashes.
pub fn validate_subdir(sub: &str) -> Result<String, String> {
    if sub.is_empty() {
        return Err("subdirectory path cannot be empty".to_string());
    }
    if sub.starts_with('/') || sub.starts_with('\\') || sub.contains('\0') || sub.contains('\\') {
        return Err(format!("invalid subdirectory `{sub}`: must be a relative path using `/`"));
    }
    let clean = sub.trim_end_matches('/');
    if clean.is_empty() {
        return Err(format!("invalid subdirectory `{sub}`"));
    }
    for seg in clean.split('/') {
        if seg.is_empty() || seg == "." || seg == ".." {
            return Err(format!("invalid subdirectory `{sub}`: cannot contain `.` or `..` segments"));
        }
    }
    Ok(clean.to_string())
}

/// Canonicalizes a Git URL so equivalent URLs compare equal (§5 rule 4):
/// strips trailing `/` and `.git`, and lowercases the host on `https://`/`ssh://`.
pub fn canonical_git_url(raw: &str) -> String {
    let trimmed = raw.trim().trim_end_matches('/');
    let trimmed = trimmed.strip_suffix(".git").unwrap_or(trimmed);
    for scheme in ["https://", "ssh://"] {
        if let Some(rest) = trimmed.strip_prefix(scheme) {
            if let Some((host, path)) = rest.split_once('/') {
                return format!("{scheme}{}/{path}", host.to_ascii_lowercase());
            }
            return format!("{scheme}{}", rest.to_ascii_lowercase());
        }
    }
    if let Some(rest) = trimmed.strip_prefix("git@") {
        if let Some((host, path)) = rest.split_once(':') {
            return format!("git@{}:{path}", host.to_ascii_lowercase());
        }
    }
    trimmed.to_string()
}

/// Formats a canonical Git URL into short `vs.sum` prefix form (`gh:owner/repo`,
/// `gl:owner/repo`, `cb:owner/repo`, or `git+<url>`).
pub fn format_short_repo(url: &str) -> String {
    let canon = canonical_git_url(url);
    for (prefix, short) in [
        ("https://github.com/", "gh:"),
        ("https://gitlab.com/", "gl:"),
        ("https://codeberg.org/", "cb:"),
    ] {
        if let Some(rest) = canon.strip_prefix(prefix) {
            let parts: Vec<&str> = rest.split('/').collect();
            if parts.len() == 2 && !parts[0].is_empty() && !parts[1].is_empty() {
                return format!("{short}{}/{}", parts[0], parts[1]);
            }
        }
    }
    format!("git+{canon}")
}

/// Expands a short `vs.sum` source prefix (`gh:a/b`, `gl:a/b`, `cb:a/b`, `git+...`)
/// back to a canonical Git URL.
pub fn expand_short_repo(short: &str) -> Option<String> {
    if let Some(rest) = short.strip_prefix("gh:") {
        return Some(format!("https://github.com/{rest}"));
    }
    if let Some(rest) = short.strip_prefix("gl:") {
        return Some(format!("https://gitlab.com/{rest}"));
    }
    if let Some(rest) = short.strip_prefix("cb:") {
        return Some(format!("https://codeberg.org/{rest}"));
    }
    if let Some(rest) = short.strip_prefix("git+") {
        return Some(canonical_git_url(rest));
    }
    None
}

/// Returns the default canonical Git URL implied by a package key:
/// - `regex` -> `https://github.com/vertex-language/regex`
/// - `@alice/regex` -> `https://github.com/alice/regex`
pub fn default_url_for_name(name: &str) -> Result<String, String> {
    validate_module_name(name)?;
    if let Some(rest) = name.strip_prefix('@') {
        Ok(format!("https://github.com/{rest}"))
    } else {
        Ok(format!("https://github.com/{OFFICIAL_ORG}/{name}"))
    }
}

/// Splits optional trailing `@<ref>` or `#<rev>` off a specifier (ignoring a
/// leading `@` for `@owner/repo` or `git@host:...`).
fn split_at_ref(s: &str) -> Result<(&str, GitRefSpec), String> {
    // Check `#commit` first.
    if let Some((base, rev)) = s.rsplit_once('#') {
        if rev.is_empty() {
            return Err(format!("empty commit ref after `#` in `{s}`"));
        }
        if rev.starts_with('-') {
            return Err(format!("invalid commit ref `{rev}` in `{s}`"));
        }
        return Ok((base, GitRefSpec::Rev(rev.to_string())));
    }
    // Check `@ref`, skipping any leading `@` (scoped name) or `git@` prefix.
    let search_from = if s.starts_with('@') {
        1
    } else if s.starts_with("git@") {
        4
    } else {
        0
    };
    if let Some(rel_idx) = s[search_from..].rfind('@') {
        let idx = search_from + rel_idx;
        let base = &s[..idx];
        let r = &s[idx + 1..];
        if r.is_empty() {
            return Err(format!("empty ref after `@` in `{s}`"));
        }
        if r.starts_with('-') {
            return Err(format!("invalid ref `{r}` in `{s}`"));
        }
        return Ok((base, GitRefSpec::TagOrBranch(r.to_string())));
    }
    Ok((s, GitRefSpec::Default))
}

/// Parses a full specifier (used both on the CLI and as `from = "..."` or
/// specifier strings in `vs.mod`).
pub fn parse_specifier(raw: &str) -> Result<ParsedCliSpec, String> {
    if raw.is_empty() {
        return Err("package specifier cannot be empty".to_string());
    }
    if raw.starts_with('-') {
        return Err(format!("invalid package specifier `{raw}`: cannot start with `-`"));
    }

    // 1. Local path: `./...`, `../...`, `/...`
    if raw.starts_with("./") || raw.starts_with("../") || raw.starts_with('/') {
        return Ok(ParsedCliSpec {
            inferred_name: None,
            dep: DepSpec::Path { path: raw.to_string() },
        });
    }

    // 2. Explicit Git URL: `https://`, `ssh://`, `git@`, `file://`
    if raw.starts_with("https://")
        || raw.starts_with("ssh://")
        || raw.starts_with("git@")
        || raw.starts_with("file://")
    {
        let (base, git_ref) = split_at_ref(raw)?;
        validate_git_url(base)?;
        let url = canonical_git_url(base);
        return Ok(ParsedCliSpec {
            inferred_name: None,
            dep: DepSpec::Git { url, git_ref, dir: None },
        });
    }

    // 3. Forge prefix: `gh:`, `gl:`, `cb:`
    for (prefix, host) in [
        ("gh:", "https://github.com"),
        ("gl:", "https://gitlab.com"),
        ("cb:", "https://codeberg.org"),
    ] {
        if let Some(rest) = raw.strip_prefix(prefix) {
            let (base, git_ref) = split_at_ref(rest)?;
            let mut parts = base.splitn(3, '/');
            let owner = parts.next().unwrap_or("");
            let repo = parts.next().unwrap_or("");
            let subdir = parts.next();
            if owner.is_empty() || repo.is_empty() {
                return Err(format!(
                    "invalid specifier `{raw}`: expected `{prefix}<owner>/<repo>[/<subdir>]`"
                ));
            }
            let dir = match subdir {
                Some(s) => Some(validate_subdir(s)?),
                None => None,
            };
            let url = canonical_git_url(&format!("{host}/{owner}/{repo}"));
            let inferred_name = if dir.is_none() {
                if prefix == "gh:" && owner == OFFICIAL_ORG {
                    Some(repo.to_string())
                } else {
                    Some(format!("@{owner}/{repo}"))
                }
            } else {
                None
            };
            return Ok(ParsedCliSpec {
                inferred_name,
                dep: DepSpec::Git { url, git_ref, dir },
            });
        }
    }

    // 4. Scoped GitHub package: `@<owner>/<repo>[/<subdir>][@<ref>|#<rev>]`
    if let Some(rest) = raw.strip_prefix('@') {
        let (base, git_ref) = split_at_ref(rest)?;
        let mut parts = base.splitn(3, '/');
        let owner = parts.next().unwrap_or("");
        let repo = parts.next().unwrap_or("");
        let subdir = parts.next();
        if owner.is_empty() || repo.is_empty() {
            return Err(format!(
                "invalid scoped specifier `{raw}`: expected `@<owner>/<repo>[/<subdir>]`"
            ));
        }
        let dir = match subdir {
            Some(s) => Some(validate_subdir(s)?),
            None => None,
        };
        let url = canonical_git_url(&format!("https://github.com/{owner}/{repo}"));
        let inferred_name = if dir.is_none() {
            Some(format!("@{owner}/{repo}"))
        } else {
            None
        };
        return Ok(ParsedCliSpec {
            inferred_name,
            dep: DepSpec::Git { url, git_ref, dir },
        });
    }

    // 5. Reject unknown URL schemes like `http://` or `ftp://`
    if raw.contains(':') {
        return Err(format!(
            "unsupported specifier `{raw}`: use `gh:`, `gl:`, `cb:`, `https://`, `ssh://`, `git@`, or `file://`"
        ));
    }

    // 6. Official bare package: `<name>[/<subdir>][@<ref>|#<rev>]`
    let (base, git_ref) = split_at_ref(raw)?;
    let (name, dir) = match base.split_once('/') {
        Some((n, sub)) => (n, Some(validate_subdir(sub)?)),
        None => (base, None),
    };
    validate_module_name(name)?;
    let url = canonical_git_url(&format!("https://github.com/{OFFICIAL_ORG}/{name}"));
    let inferred_name = if dir.is_none() { Some(name.to_string()) } else { None };
    Ok(ParsedCliSpec {
        inferred_name,
        dep: DepSpec::Git { url, git_ref, dir },
    })
}

/// Checks if a dependency string looks like a semver requirement reserved for
/// the future registry (`1.0.0`, `^0.2`, `~1.0`, `>=0.1`).
pub fn looks_like_version(s: &str) -> bool {
    let trimmed = s
        .strip_prefix('^')
        .or_else(|| s.strip_prefix('~'))
        .or_else(|| s.strip_prefix(">="))
        .or_else(|| s.strip_prefix("<="))
        .or_else(|| s.strip_prefix('>'))
        .or_else(|| s.strip_prefix('<'))
        .or_else(|| s.strip_prefix('='))
        .unwrap_or(s);
    if trimmed.is_empty() {
        return false;
    }
    let parts: Vec<&str> = trimmed.split('.').collect();
    // Require at least `X.Y` of digits (or prefixed `^`/`~`/`>=` + digits).
    let has_op = trimmed.len() != s.len();
    if parts.len() == 1 {
        return has_op && parts[0].bytes().all(|b| b.is_ascii_digit());
    }
    parts.len() <= 3 && parts.iter().all(|p| !p.is_empty() && p.bytes().all(|b| b.is_ascii_digit()))
}

/// Parses a string value on the RHS of a `deps` entry (`key = "..."`) per §4.3:
/// 1. `"*"` -> default branch of key's repo
/// 2. Starts with `#` -> commit of key's repo
/// 3. Contains `/` or `:` -> full specifier (§3.2)
/// 4. Looks like a version (`1.0.0`, `^0.2`) -> reserved for registry (error)
/// 5. Anything else -> tag or branch of key's repo
pub fn parse_dep_string(key: &str, value: &str) -> Result<DepSpec, String> {
    if value == "*" {
        let url = default_url_for_name(key)?;
        return Ok(DepSpec::Git { url, git_ref: GitRefSpec::Default, dir: None });
    }
    if let Some(rev) = value.strip_prefix('#') {
        if rev.is_empty() || rev.starts_with('-') {
            return Err(format!("invalid commit `{value}` for dependency `{key}`"));
        }
        let url = default_url_for_name(key)?;
        return Ok(DepSpec::Git { url, git_ref: GitRefSpec::Rev(rev.to_string()), dir: None });
    }
    if value.contains('/') || value.contains(':') {
        return Ok(parse_specifier(value)?.dep);
    }
    if looks_like_version(value) {
        return Err(format!(
            "dependency `{key} = \"{value}\"` looks like a registry version, which is reserved for the future registry; use `\"*\"`, a tag like `\"v{value}\"`, or `{key} {{ tag = \"{value}\" }}`"
        ));
    }
    if value.is_empty() || value.starts_with('-') {
        return Err(format!("invalid ref `{value}` for dependency `{key}`"));
    }
    let url = default_url_for_name(key)?;
    Ok(DepSpec::Git {
        url,
        git_ref: GitRefSpec::TagOrBranch(value.to_string()),
        dir: None,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_cli_specifiers() {
        let s = parse_specifier("regex").unwrap();
        assert_eq!(s.inferred_name.as_deref(), Some("regex"));
        assert_eq!(
            s.dep,
            DepSpec::Git {
                url: "https://github.com/vertex-language/regex".to_string(),
                git_ref: GitRefSpec::Default,
                dir: None,
            }
        );

        let s = parse_specifier("regex@v0.1.0").unwrap();
        assert_eq!(
            s.dep,
            DepSpec::Git {
                url: "https://github.com/vertex-language/regex".to_string(),
                git_ref: GitRefSpec::TagOrBranch("v0.1.0".to_string()),
                dir: None,
            }
        );

        let s = parse_specifier("serial/derive#abc123").unwrap();
        assert_eq!(s.inferred_name, None);
        assert_eq!(
            s.dep,
            DepSpec::Git {
                url: "https://github.com/vertex-language/serial".to_string(),
                git_ref: GitRefSpec::Rev("abc123".to_string()),
                dir: Some("derive".to_string()),
            }
        );

        let s = parse_specifier("@alice/regex@v1.2").unwrap();
        assert_eq!(s.inferred_name.as_deref(), Some("@alice/regex"));
        assert_eq!(
            s.dep,
            DepSpec::Git {
                url: "https://github.com/alice/regex".to_string(),
                git_ref: GitRefSpec::TagOrBranch("v1.2".to_string()),
                dir: None,
            }
        );

        let s = parse_specifier("gl:acme/auth@v2.0").unwrap();
        assert_eq!(s.inferred_name.as_deref(), Some("@acme/auth"));
        assert_eq!(
            s.dep,
            DepSpec::Git {
                url: "https://gitlab.com/acme/auth".to_string(),
                git_ref: GitRefSpec::TagOrBranch("v2.0".to_string()),
                dir: None,
            }
        );

        let s = parse_specifier("../log").unwrap();
        assert_eq!(s.dep, DepSpec::Path { path: "../log".to_string() });
    }

    #[test]
    fn canonicalizes_urls_and_short_sources() {
        assert_eq!(
            canonical_git_url("https://GitHub.com/vertex-language/json.git/"),
            "https://github.com/vertex-language/json"
        );
        assert_eq!(
            format_short_repo("https://github.com/vertex-language/json.git"),
            "gh:vertex-language/json"
        );
        assert_eq!(
            expand_short_repo("gh:vertex-language/json").as_deref(),
            Some("https://github.com/vertex-language/json")
        );
    }

    #[test]
    fn rejects_unsafe_specs_and_versions() {
        assert!(parse_specifier("--upload-pack=evil").is_err());
        assert!(parse_specifier("http://insecure.example/repo").is_err());
        assert!(parse_specifier("serial/../escape").is_err());
        assert!(parse_dep_string("json", "1.0.0").is_err());
        assert!(parse_dep_string("json", "^0.2").is_err());
        assert!(parse_dep_string("json", "v1.0.0").is_ok());
    }
}
