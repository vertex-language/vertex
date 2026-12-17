//! `vs.mod` v2 manifest model (Apple Pkl subset), validation, rendering,
//! comment-preserving patching, and target discovery.

use std::collections::BTreeMap;
use std::fmt::Write as _;
use std::fs;
use std::path::{Path, PathBuf};

use crate::cfg::Cfg;
use crate::pkl::{self, Block, Entry, Value};
use crate::spec;

const TOP_LEVEL_KEYS: &[&str] = &[
    "name",
    "version",
    "vertex",
    "kind",
    "license",
    "description",
    "repository",
    "deps",
    "devDeps",
    "features",
    "defaultFeatures",
    "links",
    "target",
    "patch",
    "workspace",
];

const DEP_BLOCK_KEYS: &[&str] = &[
    "from",
    "git",
    "path",
    "tag",
    "branch",
    "rev",
    "dir",
    "features",
    "defaultFeatures",
    "optional",
];

const PATCH_BLOCK_KEYS: &[&str] = &["from", "git", "path", "tag", "branch", "rev", "dir"];
const TARGET_BLOCK_KEYS: &[&str] = &["deps", "links"];
const WORKSPACE_KEYS: &[&str] = &["members"];

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Manifest {
    pub module: Option<ModuleInfo>,
    pub workspace: Option<WorkspaceInfo>,
    /// Runtime/library dependencies (including target-conditional ones).
    pub deps: BTreeMap<String, DepEntry>,
    /// Test-only dependencies (`devDeps { ... }`).
    pub dev_deps: BTreeMap<String, DepEntry>,
    /// Root-only source overrides (`patch { ... }`).
    pub patches: BTreeMap<String, DepSpec>,
    /// Native libraries to link (universal and target-conditional).
    pub links: Vec<Link>,
    /// Feature definitions (`features { ... }`): name -> items it enables.
    pub features: BTreeMap<String, Feature>,
    /// Original source text (when loaded from disk) for comment-preserving edits.
    pub origin_text: Option<String>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ModuleInfo {
    pub name: String,
    pub version: String,
    pub vertex: Option<String>,
    pub is_macro: bool,
    pub license: Option<String>,
    pub description: Option<String>,
    pub repository: Option<String>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct WorkspaceInfo {
    pub members: Vec<String>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Link {
    pub name: String,
    pub cfg: Option<Cfg>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct DepEntry {
    pub spec: DepSpec,
    pub options: DepOptions,
    /// `None` if unconditional; `Some(cfg)` if declared only under `target { ... }`.
    pub cfg: Option<Cfg>,
}

#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct DepOptions {
    pub optional: bool,
    pub features: Vec<String>,
    pub no_default: bool,
}

impl DepOptions {
    pub fn is_plain(&self) -> bool {
        *self == DepOptions::default()
    }
}

#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Feature {
    pub default: bool,
    pub enables: Vec<String>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum GitRefSpec {
    /// `"*"` — default branch, no ref preference.
    Default,
    /// `"v0.4.0"` or `"main"` — resolved via remote refs (tag if present, else branch).
    TagOrBranch(String),
    /// Explicit `tag = "..."`.
    Tag(String),
    /// Explicit `branch = "..."`.
    Branch(String),
    /// Explicit `rev = "..."` or `"#commit"`.
    Rev(String),
}

impl GitRefSpec {
    pub fn is_default(&self) -> bool {
        matches!(self, GitRefSpec::Default)
    }

    pub fn is_pinned_tag_or_rev(&self) -> bool {
        matches!(self, GitRefSpec::Tag(_) | GitRefSpec::Rev(_))
    }

    pub fn describe(&self) -> String {
        match self {
            GitRefSpec::Default => "*".to_string(),
            GitRefSpec::TagOrBranch(r) => format!("@{r}"),
            GitRefSpec::Tag(t) => format!("tag `{t}`"),
            GitRefSpec::Branch(b) => format!("branch `{b}`"),
            GitRefSpec::Rev(r) => format!("commit `{r}`"),
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum DepSpec {
    Path {
        path: String,
    },
    Git {
        url: String,
        git_ref: GitRefSpec,
        dir: Option<String>,
    },
}

/// What a module builds: a library, programs, or both, and its tests.
#[derive(Clone, Debug, Default)]
pub struct Targets {
    pub lib: Option<PathBuf>,
    pub programs: Vec<Program>,
    pub tests: Option<PathBuf>,
    pub in_src: bool,
}

#[derive(Clone, Debug)]
pub struct Program {
    pub name: String,
    pub dir: PathBuf,
    pub root: PathBuf,
    pub top: bool,
}

/// Validates a module name: a bare name (`http`, `my-app`) or a scoped name
/// (`@acme/web`, `@my-org/my-lib`).
pub fn validate_module_name(name: &str) -> Result<(), String> {
    if name.is_empty() {
        return Err("module name cannot be empty".to_string());
    }
    if let Some(rest) = name.strip_prefix('@') {
        let mut parts = rest.split('/');
        let (Some(scope), Some(pkg), None) = (parts.next(), parts.next(), parts.next()) else {
            return Err(format!(
                "invalid scoped module name `{name}`: expected `@scope/name`"
            ));
        };
        if !valid_segment(scope) || !valid_segment(pkg) {
            return Err(format!(
                "invalid scoped module name `{name}`: scope and name must start with a letter and use lowercase letters, digits, `-` or `_`"
            ));
        }
        return Ok(());
    }
    if !valid_segment(name) {
        return Err(format!(
            "invalid module name `{name}`: must start with a lowercase letter and use lowercase letters, digits, `-` or `_` (or `@scope/name`)"
        ));
    }
    Ok(())
}

fn valid_segment(s: &str) -> bool {
    let mut bytes = s.bytes();
    let Some(first) = bytes.next() else { return false };
    first.is_ascii_lowercase()
        && bytes.all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-' || b == b'_')
}

/// Validates a feature name (e.g. `std`, `preserveOrder`, `my-feature`).
pub fn validate_feature_name(name: &str) -> Result<(), String> {
    if name.is_empty() {
        return Err("feature name cannot be empty".to_string());
    }
    let mut chars = name.chars();
    let first = chars.next().unwrap();
    let ok = (first.is_ascii_alphabetic() || first == '_')
        && chars.all(|c| c.is_ascii_alphanumeric() || c == '_' || c == '-');
    if !ok {
        return Err(format!(
            "invalid feature name `{name}`: must start with a letter or `_` and use letters, digits, `_`, or `-`"
        ));
    }
    Ok(())
}

/// The short binary / metadata-file stem derived from a module name:
/// `"@acme/web"` -> `"web"`, `"hello"` -> `"hello"`.
pub fn binary_stem(name: &str) -> &str {
    name.rsplit('/').next().unwrap_or(name)
}

/// The valid Vertex identifier for a package declaration (`package <ident>`).
pub fn package_ident(name: &str) -> String {
    binary_stem(name).replace('-', "_")
}

/// Parses a `X.Y` or `X.Y.Z` toolchain version string into `(major, minor, patch)`.
fn parse_semver_prefix(s: &str) -> Result<(u64, u64, u64), String> {
    let parts: Vec<&str> = s.split('.').collect();
    if parts.len() < 2 || parts.len() > 3 {
        return Err(format!("invalid version `{s}`: expected `X.Y` or `X.Y.Z`"));
    }
    let major: u64 = parts[0].parse().map_err(|_| format!("invalid version `{s}`"))?;
    let minor: u64 = parts[1].parse().map_err(|_| format!("invalid version `{s}`"))?;
    let patch: u64 = if parts.len() == 3 {
        parts[2].parse().map_err(|_| format!("invalid version `{s}`"))?
    } else {
        0
    };
    Ok((major, minor, patch))
}

/// Checks `vertex = "..."` when the current toolchain is `>= 0.2.0` (§8 item 1).
pub fn check_vertex_requirement(required: &str, current: &str) -> Result<(), String> {
    let req = parse_semver_prefix(required)?;
    let cur = parse_semver_prefix(current).unwrap_or((0, 1, 0));
    if cur >= (0, 2, 0) && cur < req {
        return Err(format!(
            "this module requires Vertex `{required}` or newer, but this toolchain is `{current}`"
        ));
    }
    Ok(())
}

impl Manifest {
    pub fn load(path: &Path) -> Result<Self, String> {
        let text = fs::read_to_string(path)
            .map_err(|e| format!("could not read `{}`: {e}", path.display()))?;
        Self::parse(&text).map_err(|e| format!("in `{}`: {e}", path.display()))
    }

    pub fn parse(text: &str) -> Result<Self, String> {
        let doc = pkl::parse(text)?;

        let mut name: Option<String> = None;
        let mut version: Option<String> = None;
        let mut vertex_req: Option<String> = None;
        let mut is_macro = false;
        let mut license: Option<String> = None;
        let mut description: Option<String> = None;
        let mut repository: Option<String> = None;
        let mut workspace: Option<WorkspaceInfo> = None;
        let mut deps: BTreeMap<String, DepEntry> = BTreeMap::new();
        let mut dev_deps: BTreeMap<String, DepEntry> = BTreeMap::new();
        let mut patches: BTreeMap<String, DepSpec> = BTreeMap::new();
        let mut links: Vec<Link> = Vec::new();
        let mut raw_features: BTreeMap<String, Vec<String>> = BTreeMap::new();
        let mut default_features: Vec<(String, usize)> = Vec::new();

        for (key, val, line) in doc.props()? {
            match key {
                "name" => {
                    let s = expect_str(val, line, "name")?;
                    validate_module_name(s)?;
                    name = Some(s.to_string());
                }
                "version" => {
                    let s = expect_str(val, line, "version")?;
                    parse_semver_prefix(s)?;
                    version = Some(s.to_string());
                }
                "vertex" => {
                    let s = expect_str(val, line, "vertex")?;
                    parse_semver_prefix(s)?;
                    vertex_req = Some(s.to_string());
                }
                "kind" => {
                    let s = expect_str(val, line, "kind")?;
                    match s {
                        "macro" => is_macro = true,
                        other => {
                            return Err(format!(
                                "line {line}: unknown `kind = \"{other}\"` (expected `\"macro\"`)"
                            ));
                        }
                    }
                }
                "license" => license = Some(expect_str(val, line, "license")?.to_string()),
                "description" => description = Some(expect_str(val, line, "description")?.to_string()),
                "repository" => repository = Some(expect_str(val, line, "repository")?.to_string()),
                "links" => {
                    let block = expect_block(val, line, "links")?;
                    for lib in block.as_string_list("links")? {
                        links.push(Link { name: lib, cfg: None });
                    }
                }
                "deps" => {
                    let block = expect_block(val, line, "deps")?;
                    parse_deps_block(block, None, &mut deps)?;
                }
                "devDeps" => {
                    let block = expect_block(val, line, "devDeps")?;
                    parse_deps_block(block, None, &mut dev_deps)?;
                }
                "patch" => {
                    let block = expect_block(val, line, "patch")?;
                    for (pname, pval, pline) in block.props("patch")? {
                        validate_module_name(pname)?;
                        let spec = parse_patch_value(pname, pval, pline)?;
                        patches.insert(pname.to_string(), spec);
                    }
                }
                "features" => {
                    let block = expect_block(val, line, "features")?;
                    for (fname, fval, fline) in block.props("features")? {
                        validate_feature_name(fname)?;
                        let fblock = expect_block(fval, fline, fname)?;
                        let enables = fblock.as_string_list(fname)?;
                        raw_features.insert(fname.to_string(), enables);
                    }
                }
                "defaultFeatures" => {
                    let block = expect_block(val, line, "defaultFeatures")?;
                    for item in block.as_string_list("defaultFeatures")? {
                        validate_feature_name(&item)?;
                        default_features.push((item, line));
                    }
                }
                "target" => {
                    let block = expect_block(val, line, "target")?;
                    for (tkey, tval, tline) in block.props("target")? {
                        let cfg = Cfg::parse(tkey)
                            .map_err(|e| format!("line {tline}: {e}"))?;
                        let tblock = expect_block(tval, tline, tkey)?;
                        for (tk, tv, tl) in tblock.props(tkey)? {
                            match tk {
                                "links" => {
                                    let lblock = expect_block(tv, tl, "links")?;
                                    for lib in lblock.as_string_list("links")? {
                                        links.push(Link { name: lib, cfg: Some(cfg.clone()) });
                                    }
                                }
                                "deps" => {
                                    let dblock = expect_block(tv, tl, "deps")?;
                                    parse_deps_block(dblock, Some(cfg.clone()), &mut deps)?;
                                }
                                other => {
                                    return Err(pkl::unknown_key_err(
                                        tl,
                                        other,
                                        &format!("target `{tkey}`"),
                                        TARGET_BLOCK_KEYS,
                                    ));
                                }
                            }
                        }
                    }
                }
                "workspace" => {
                    let block = expect_block(val, line, "workspace")?;
                    let mut members = Vec::new();
                    for (wk, wv, wl) in block.props("workspace")? {
                        match wk {
                            "members" => {
                                let mb = expect_block(wv, wl, "members")?;
                                members = mb.as_string_list("members")?;
                            }
                            other => {
                                return Err(pkl::unknown_key_err(wl, other, "`workspace`", WORKSPACE_KEYS));
                            }
                        }
                    }
                    workspace = Some(WorkspaceInfo { members });
                }
                other => {
                    return Err(pkl::unknown_key_err(line, other, "`vs.mod`", TOP_LEVEL_KEYS));
                }
            }
        }

        // Build `features` map and validate `defaultFeatures` + feature items.
        let mut features: BTreeMap<String, Feature> = BTreeMap::new();
        for (fname, enables) in raw_features {
            features.insert(fname, Feature { default: false, enables });
        }
        for (df, dline) in default_features {
            let Some(feat) = features.get_mut(&df) else {
                return Err(format!(
                    "line {dline}: `defaultFeatures` lists `{df}`, which is not declared in `features`"
                ));
            };
            feat.default = true;
        }
        // Validate each feature's enable items refer to a declared feature or dependency.
        let feature_names: Vec<String> = features.keys().cloned().collect();
        for fname in &feature_names {
            for item in &features[fname].enables {
                if let Some((dep, feat)) = item.split_once('/') {
                    let dep_name = dep.strip_suffix('?').unwrap_or(dep);
                    if !deps.contains_key(dep_name) {
                        return Err(format!(
                            "feature `{fname}` enables `{item}`, but `{dep_name}` is not in `deps`"
                        ));
                    }
                    validate_feature_name(feat)?;
                } else if !features.contains_key(item) {
                    match deps.get(item) {
                        Some(d) if d.options.optional => {}
                        Some(_) => {
                            return Err(format!(
                                "feature `{fname}` enables `{item}`, which is a non-optional dependency"
                            ));
                        }
                        None => {
                            return Err(format!(
                                "feature `{fname}` enables unknown feature or optional dependency `{item}`"
                            ));
                        }
                    }
                }
            }
        }

        let module = match name {
            Some(n) => {
                let ver = version.unwrap_or_else(|| "0.1.0".to_string());
                Some(ModuleInfo {
                    name: n,
                    version: ver,
                    vertex: vertex_req,
                    is_macro,
                    license,
                    description,
                    repository,
                })
            }
            None if workspace.is_some() => None,
            None => return Err("`vs.mod` must declare `name = \"...\"` or `workspace { ... }`".to_string()),
        };

        Ok(Manifest {
            module,
            workspace,
            deps,
            dev_deps,
            patches,
            links,
            features,
            origin_text: Some(text.to_string()),
        })
    }

    /// Renders a clean, canonical Apple Pkl `vs.mod` from scratch (used by `new` / `init`).
    pub fn render(&self) -> String {
        if let Some(orig) = &self.origin_text {
            return orig.clone();
        }
        let mut out = String::new();
        if let Some(m) = &self.module {
            let _ = writeln!(out, "name = {}", pkl::format_str(&m.name));
            let _ = writeln!(out, "version = {}", pkl::format_str(&m.version));
            if let Some(v) = &m.vertex {
                let _ = writeln!(out, "vertex = {}", pkl::format_str(v));
            }
            if m.is_macro {
                out.push_str("kind = \"macro\"\n");
            }
            if let Some(l) = &m.license {
                let _ = writeln!(out, "license = {}", pkl::format_str(l));
            }
            if let Some(d) = &m.description {
                let _ = writeln!(out, "description = {}", pkl::format_str(d));
            }
            if let Some(r) = &m.repository {
                let _ = writeln!(out, "repository = {}", pkl::format_str(r));
            }
        }
        if let Some(ws) = &self.workspace {
            if !out.is_empty() {
                out.push('\n');
            }
            out.push_str("workspace {\n    members {\n");
            for m in &ws.members {
                let _ = writeln!(out, "        {}", pkl::format_str(m));
            }
            out.push_str("    }\n}\n");
        }
        let plain_links: Vec<&str> = self
            .links
            .iter()
            .filter(|l| l.cfg.is_none())
            .map(|l| l.name.as_str())
            .collect();
        if !plain_links.is_empty() {
            out.push('\n');
            let items: Vec<String> = plain_links.iter().map(|s| pkl::format_str(s)).collect();
            let _ = writeln!(out, "links {{ {} }}", items.join("; "));
        }
        let plain_deps: Vec<(&String, &DepEntry)> = self
            .deps
            .iter()
            .filter(|(_, d)| d.cfg.is_none())
            .collect();
        if !plain_deps.is_empty() {
            out.push_str("\ndeps {\n");
            for (name, entry) in plain_deps {
                let rendered = render_dep_entry(name, &entry.spec, &entry.options);
                for line in rendered.lines() {
                    let _ = writeln!(out, "    {line}");
                }
            }
            out.push_str("}\n");
        }
        if !self.dev_deps.is_empty() {
            out.push_str("\ndevDeps {\n");
            for (name, entry) in &self.dev_deps {
                let rendered = render_dep_entry(name, &entry.spec, &entry.options);
                for line in rendered.lines() {
                    let _ = writeln!(out, "    {line}");
                }
            }
            out.push_str("}\n");
        }
        let defaults: Vec<&String> = self
            .features
            .iter()
            .filter(|(_, f)| f.default)
            .map(|(n, _)| n)
            .collect();
        if !defaults.is_empty() {
            out.push('\n');
            let items: Vec<String> = defaults.iter().map(|s| pkl::format_str(s)).collect();
            let _ = writeln!(out, "defaultFeatures {{ {} }}", items.join("; "));
        }
        if !self.features.is_empty() {
            out.push_str("\nfeatures {\n");
            for (fname, feat) in &self.features {
                let fk = pkl::format_key(fname);
                if feat.enables.is_empty() {
                    let _ = writeln!(out, "    {fk} {{}}");
                } else {
                    let items: Vec<String> = feat.enables.iter().map(|s| pkl::format_str(s)).collect();
                    let _ = writeln!(out, "    {fk} {{ {} }}", items.join("; "));
                }
            }
            out.push_str("}\n");
        }
        out
    }

    /// Comment-preserving add/update of one dependency into `origin_text` (or fresh render).
    pub fn upsert_dep_text(
        &mut self,
        name: &str,
        spec: &DepSpec,
        options: &DepOptions,
        dev: bool,
        target: Option<&Cfg>,
    ) -> Result<(), String> {
        let entry_str = render_dep_entry(name, spec, options);
        let text = self.origin_text.clone().unwrap_or_else(|| self.render());
        let doc = pkl::parse(&text)?;

        let updated = if let Some(cfg) = target {
            let tkey = cfg.to_target_key();
            if let Some(Entry::Prop { value: Value::Block(target_blk), .. }) = doc.find_prop("target") {
                if let Some(Entry::Prop { value: Value::Block(plat_blk), .. }) = target_blk.find_prop(&tkey) {
                    if let Some(Entry::Prop { value: Value::Block(deps_blk), .. }) = plat_blk.find_prop("deps") {
                        pkl::patch_upsert_in_block(&text, deps_blk, name, &entry_str, "            ")
                    } else {
                        let deps_section = format!("deps {{\n    {entry_str}\n}}");
                        pkl::patch_upsert_in_block(&text, plat_blk, "deps", &deps_section, "        ")
                    }
                } else {
                    let plat_section = format!(
                        "{} {{\n    deps {{\n        {entry_str}\n    }}\n}}",
                        pkl::format_key(&tkey)
                    );
                    pkl::patch_upsert_in_block(&text, target_blk, &tkey, &plat_section, "    ")
                }
            } else {
                let target_section = format!(
                    "target {{\n    {} {{\n        deps {{\n            {entry_str}\n        }}\n    }}\n}}",
                    pkl::format_key(&tkey)
                );
                pkl::patch_append_top_block(&text, &target_section)
            }
        } else {
            let section = if dev { "devDeps" } else { "deps" };
            if let Some(Entry::Prop { value: Value::Block(blk), .. }) = doc.find_prop(section) {
                pkl::patch_upsert_in_block(&text, blk, name, &entry_str, "    ")
            } else {
                let mut indented = String::new();
                for line in entry_str.lines() {
                    let _ = writeln!(indented, "    {line}");
                }
                let block = format!("{section} {{\n{indented}}}");
                pkl::patch_append_top_block(&text, &block)
            }
        };

        let reparsed = Manifest::parse(&updated)?;
        *self = reparsed;
        Ok(())
    }

    /// Comment-preserving removal of `name` from `deps`, `devDeps`, and any `target.*.deps`.
    pub fn remove_dep_text(&mut self, name: &str) -> Result<bool, String> {
        let mut text = self.origin_text.clone().unwrap_or_else(|| self.render());
        let mut removed_any = false;

        loop {
            let doc = pkl::parse(&text)?;
            let mut next_text: Option<String> = None;

            for section in ["deps", "devDeps"] {
                if let Some(Entry::Prop { value: Value::Block(blk), .. }) = doc.find_prop(section)
                    && let Some(patched) = pkl::patch_remove_in_block(&text, blk, name)
                {
                    next_text = Some(patched);
                    break;
                }
            }
            if next_text.is_none()
                && let Some(Entry::Prop { value: Value::Block(target_blk), .. }) = doc.find_prop("target")
            {
                for entry in &target_blk.entries {
                    if let Entry::Prop { value: Value::Block(plat_blk), .. } = entry
                        && let Some(Entry::Prop { value: Value::Block(deps_blk), .. }) = plat_blk.find_prop("deps")
                        && let Some(patched) = pkl::patch_remove_in_block(&text, deps_blk, name)
                    {
                        next_text = Some(patched);
                        break;
                    }
                }
            }

            match next_text {
                Some(t) => {
                    removed_any = true;
                    text = t;
                }
                None => break,
            }
        }

        if removed_any {
            *self = Manifest::parse(&text)?;
        }
        Ok(removed_any)
    }

    pub fn save(&self, path: &Path) -> Result<(), String> {
        fs::write(path, self.render())
            .map_err(|e| format!("could not write `{}`: {e}", path.display()))
    }

    /// Walks up from `start` to find the nearest `vs.mod`.
    pub fn find_from(start: &Path) -> Result<(PathBuf, Self), String> {
        let mut cur = start.to_path_buf();
        loop {
            let candidate = cur.join("vs.mod");
            if candidate.is_file() {
                let m = Self::load(&candidate)?;
                return Ok((cur, m));
            }
            if !cur.pop() {
                return Err("could not find `vs.mod` in this directory or any parent directory".to_string());
            }
        }
    }
}

/// Renders one dependency entry in Apple Pkl syntax (`http = "*"`,
/// `json { tag = "v1.0.0"; features { "preserveOrder" }; defaultFeatures = false }`,
/// `log { path = "../log" }`).
pub fn render_dep_entry(name: &str, dep: &DepSpec, opts: &DepOptions) -> String {
    let key = pkl::format_key(name);
    match dep {
        DepSpec::Path { path } => {
            let mut fields = vec![format!("path = {}", pkl::format_str(path))];
            push_opt_fields(opts, &mut fields);
            format_dep_block(&key, &fields)
        }
        DepSpec::Git { url, git_ref, dir } => {
            let default_url = spec::default_url_for_name(name).ok();
            let is_default_repo = default_url.as_deref() == Some(url.as_str()) && dir.is_none();

            // Plain string shorthand when options are default and the source can be expressed cleanly.
            if opts.is_plain() {
                if is_default_repo {
                    match git_ref {
                        GitRefSpec::Default => return format!("{key} = \"*\""),
                        GitRefSpec::TagOrBranch(r) if !r.contains('/') && !r.contains(':') && !spec::looks_like_version(r) => {
                            return format!("{key} = {}", pkl::format_str(r));
                        }
                        GitRefSpec::Rev(r) => return format!("{key} = {}", pkl::format_str(&format!("#{r}"))),
                        _ => {}
                    }
                } else if let Some(short) = compact_specifier_string(url, git_ref, dir.as_deref()) {
                    return format!("{key} = {}", pkl::format_str(&short));
                }
            }

            let mut fields = Vec::new();
            if !is_default_repo {
                if let Some(short_src) = compact_from_source(url, dir.as_deref()) {
                    fields.push(format!("from = {}", pkl::format_str(&short_src)));
                } else {
                    fields.push(format!("git = {}", pkl::format_str(url)));
                    if let Some(d) = dir {
                        fields.push(format!("dir = {}", pkl::format_str(d)));
                    }
                }
            }
            match git_ref {
                GitRefSpec::Default => {}
                GitRefSpec::TagOrBranch(r) => {
                    // Use `tag` / `branch` if explicit; for unresolved TagOrBranch inside a block,
                    // combine into `from` or emit `tag` if needed. Actually `from` already handles it,
                    // or if default repo + options, put `from = "<name>@<ref>"`.
                    if is_default_repo {
                        fields.push(format!("from = {}", pkl::format_str(&format!("{name}@{r}"))));
                    } else if let Some(first) = fields.first_mut()
                        && first.starts_with("from = ")
                    {
                        let inner = first.trim_start_matches("from = ").trim_matches('"').to_string();
                        *first = format!("from = {}", pkl::format_str(&format!("{inner}@{r}")));
                    } else {
                        fields.push(format!("tag = {}", pkl::format_str(r)));
                    }
                }
                GitRefSpec::Tag(t) => fields.push(format!("tag = {}", pkl::format_str(t))),
                GitRefSpec::Branch(b) => fields.push(format!("branch = {}", pkl::format_str(b))),
                GitRefSpec::Rev(r) => fields.push(format!("rev = {}", pkl::format_str(r))),
            }
            push_opt_fields(opts, &mut fields);
            if fields.is_empty() {
                format!("{key} = \"*\"")
            } else {
                format_dep_block(&key, &fields)
            }
        }
    }
}

fn compact_from_source(url: &str, dir: Option<&str>) -> Option<String> {
    let short = spec::format_short_repo(url);
    if let Some(rest) = short.strip_prefix("gh:") {
        let base = if let Some(official) = rest.strip_prefix(&format!("{}/", spec::OFFICIAL_ORG)) {
            official.to_string()
        } else {
            format!("@{rest}")
        };
        return Some(match dir {
            Some(d) => format!("{base}/{d}"),
            None => base,
        });
    }
    if short.starts_with("gl:") || short.starts_with("cb:") {
        return Some(match dir {
            Some(d) => format!("{short}/{d}"),
            None => short,
        });
    }
    None
}

fn compact_specifier_string(url: &str, git_ref: &GitRefSpec, dir: Option<&str>) -> Option<String> {
    let base = compact_from_source(url, dir)?;
    match git_ref {
        GitRefSpec::Default => Some(base),
        GitRefSpec::TagOrBranch(r) => Some(format!("{base}@{r}")),
        GitRefSpec::Rev(r) => Some(format!("{base}#{r}")),
        GitRefSpec::Tag(_) | GitRefSpec::Branch(_) => None,
    }
}

fn push_opt_fields(opts: &DepOptions, fields: &mut Vec<String>) {
    if !opts.features.is_empty() {
        let items: Vec<String> = opts.features.iter().map(|f| pkl::format_str(f)).collect();
        fields.push(format!("features {{ {} }}", items.join("; ")));
    }
    if opts.no_default {
        fields.push("defaultFeatures = false".to_string());
    }
    if opts.optional {
        fields.push("optional = true".to_string());
    }
}

fn format_dep_block(key: &str, fields: &[String]) -> String {
    if fields.len() == 1 {
        format!("{key} {{ {} }}", fields[0])
    } else {
        let mut out = format!("{key} {{\n");
        for f in fields {
            let _ = writeln!(out, "    {f}");
        }
        out.push('}');
        out
    }
}

// --- Parsing helpers ---

fn expect_str<'a>(val: &'a Value, line: usize, field: &str) -> Result<&'a str, String> {
    val.as_str()
        .ok_or_else(|| format!("line {line}: `{field}` must be a string, found {}", val.kind_name()))
}

fn expect_block<'a>(val: &'a Value, line: usize, field: &str) -> Result<&'a Block, String> {
    val.as_block()
        .ok_or_else(|| format!("line {line}: `{field}` must be a block, found {}", val.kind_name()))
}

fn parse_deps_block(
    block: &Block,
    cfg: Option<Cfg>,
    out: &mut BTreeMap<String, DepEntry>,
) -> Result<(), String> {
    for (dep_name, dep_val, dep_line) in block.props("deps")? {
        validate_module_name(dep_name)?;
        let (dep_spec, options) = parse_dep_value(dep_name, dep_val, dep_line)?;
        if let Some(existing) = out.get_mut(dep_name) {
            // §4.4: The same dependency may appear under several targets as long
            // as every entry names the same source and ref.
            if existing.cfg.is_none() || cfg.is_none() {
                return Err(format!(
                    "line {dep_line}: dependency `{dep_name}` is declared both unconditionally and under a `target` block"
                ));
            }
            if existing.spec != dep_spec {
                return Err(format!(
                    "line {dep_line}: target dependency `{dep_name}` specifies a different source or ref than another `target` block"
                ));
            }
            let new_cfg = cfg.clone().unwrap();
            existing.cfg = Some(Cfg::or(existing.cfg.clone().unwrap(), new_cfg));
            // Merge options conservatively.
            existing.options.optional = existing.options.optional && options.optional;
            existing.options.no_default = existing.options.no_default && options.no_default;
            for f in options.features {
                if !existing.options.features.contains(&f) {
                    existing.options.features.push(f);
                }
            }
        } else {
            out.insert(
                dep_name.to_string(),
                DepEntry { spec: dep_spec, options, cfg: cfg.clone() },
            );
        }
    }
    Ok(())
}

fn parse_dep_value(key: &str, val: &Value, line: usize) -> Result<(DepSpec, DepOptions), String> {
    match val {
        Value::Str(s, _) => {
            let dep_spec = spec::parse_dep_string(key, s)
                .map_err(|e| format!("line {line}: {e}"))?;
            Ok((dep_spec, DepOptions::default()))
        }
        Value::Block(blk) => parse_dep_block(key, blk, line, false),
        other => Err(format!(
            "line {line}: dependency `{key}` must be a string or a block, found {}",
            other.kind_name()
        )),
    }
}

fn parse_patch_value(key: &str, val: &Value, line: usize) -> Result<DepSpec, String> {
    match val {
        Value::Str(s, _) => spec::parse_dep_string(key, s).map_err(|e| format!("line {line}: {e}")),
        Value::Block(blk) => Ok(parse_dep_block(key, blk, line, true)?.0),
        other => Err(format!(
            "line {line}: patch `{key}` must be a string or a block, found {}",
            other.kind_name()
        )),
    }
}

fn parse_dep_block(
    key: &str,
    blk: &Block,
    line: usize,
    is_patch: bool,
) -> Result<(DepSpec, DepOptions), String> {
    let allowed = if is_patch { PATCH_BLOCK_KEYS } else { DEP_BLOCK_KEYS };
    let mut from: Option<String> = None;
    let mut git_url: Option<String> = None;
    let mut path: Option<String> = None;
    let mut tag: Option<String> = None;
    let mut branch: Option<String> = None;
    let mut rev: Option<String> = None;
    let mut dir: Option<String> = None;
    let mut options = DepOptions::default();

    for (fk, fv, fl) in blk.props(key)? {
        match fk {
            "from" => from = Some(expect_str(fv, fl, "from")?.to_string()),
            "git" => {
                let u = expect_str(fv, fl, "git")?;
                spec::validate_git_url(u).map_err(|e| format!("line {fl}: {e}"))?;
                git_url = Some(spec::canonical_git_url(u));
            }
            "path" => path = Some(expect_str(fv, fl, "path")?.to_string()),
            "tag" => tag = Some(expect_str(fv, fl, "tag")?.to_string()),
            "branch" => branch = Some(expect_str(fv, fl, "branch")?.to_string()),
            "rev" => rev = Some(expect_str(fv, fl, "rev")?.to_string()),
            "dir" => {
                let d = expect_str(fv, fl, "dir")?;
                dir = Some(spec::validate_subdir(d).map_err(|e| format!("line {fl}: {e}"))?);
            }
            "features" if !is_patch => {
                let fb = expect_block(fv, fl, "features")?;
                for f in fb.as_string_list("features")? {
                    validate_feature_name(&f)?;
                    options.features.push(f);
                }
            }
            "defaultFeatures" if !is_patch => {
                let b = fv.as_bool().ok_or_else(|| {
                    format!("line {fl}: `defaultFeatures` must be `true` or `false`, found {}", fv.kind_name())
                })?;
                options.no_default = !b;
            }
            "optional" if !is_patch => {
                options.optional = fv.as_bool().ok_or_else(|| {
                    format!("line {fl}: `optional` must be `true` or `false`, found {}", fv.kind_name())
                })?;
            }
            other => {
                return Err(pkl::unknown_key_err(fl, other, &format!("`{key}`"), allowed));
            }
        }
    }

    let source_count = usize::from(from.is_some()) + usize::from(git_url.is_some()) + usize::from(path.is_some());
    if source_count > 1 {
        return Err(format!(
            "line {line}: `{key}` may specify at most one of `from`, `git`, or `path`"
        ));
    }
    let ref_count = usize::from(tag.is_some()) + usize::from(branch.is_some()) + usize::from(rev.is_some());
    if ref_count > 1 {
        return Err(format!(
            "line {line}: `{key}` may specify at most one of `tag`, `branch`, or `rev`"
        ));
    }

    let explicit_ref = if let Some(t) = tag {
        Some(GitRefSpec::Tag(t))
    } else if let Some(b) = branch {
        Some(GitRefSpec::Branch(b))
    } else if let Some(r) = rev {
        Some(GitRefSpec::Rev(r))
    } else {
        None
    };

    let dep_spec = if let Some(p) = path {
        if explicit_ref.is_some() || dir.is_some() {
            return Err(format!(
                "line {line}: `tag`, `branch`, `rev`, and `dir` cannot be used with `path` in `{key}`"
            ));
        }
        DepSpec::Path { path: p }
    } else if let Some(u) = git_url {
        DepSpec::Git {
            url: u,
            git_ref: explicit_ref.unwrap_or(GitRefSpec::Default),
            dir,
        }
    } else if let Some(f) = from {
        let parsed = spec::parse_specifier(&f).map_err(|e| format!("line {line}: {e}"))?;
        match parsed.dep {
            DepSpec::Path { path: p } => {
                if explicit_ref.is_some() || dir.is_some() {
                    return Err(format!(
                        "line {line}: `tag`, `branch`, `rev`, and `dir` cannot be used with a path `from` in `{key}`"
                    ));
                }
                DepSpec::Path { path: p }
            }
            DepSpec::Git { url, git_ref, dir: parsed_dir } => {
                let final_ref = match (git_ref, explicit_ref) {
                    (GitRefSpec::Default, Some(r)) => r,
                    (r, None) => r,
                    (_, Some(_)) => {
                        return Err(format!(
                            "line {line}: `{key}` specifies a ref both in `from` and as `tag`/`branch`/`rev`"
                        ));
                    }
                };
                let final_dir = match (parsed_dir, dir) {
                    (Some(_), Some(_)) => {
                        return Err(format!(
                            "line {line}: `{key}` specifies a subfolder both in `from` and as `dir`"
                        ));
                    }
                    (d, None) | (None, d) => d,
                };
                DepSpec::Git { url, git_ref: final_ref, dir: final_dir }
            }
        }
    } else {
        let url = spec::default_url_for_name(key).map_err(|e| format!("line {line}: {e}"))?;
        DepSpec::Git {
            url,
            git_ref: explicit_ref.unwrap_or(GitRefSpec::Default),
            dir,
        }
    };

    Ok((dep_spec, options))
}

// --- Target discovery (unchanged from v1) ---

pub fn discover_targets(dir: &Path, module_name: &str) -> Targets {
    let mut t = Targets {
        tests: vs_files(&dir.join("tests")).into_iter().next(),
        ..Targets::default()
    };
    let mut root_folder = dir.to_path_buf();
    if let Some(root) = package_root(dir) {
        root_folder = root.parent().unwrap_or(dir).to_path_buf();
        t.in_src = root_folder != dir;
        if is_program(&root_folder) {
            t.programs.push(Program {
                name: binary_stem(module_name).to_string(),
                dir: root_folder.clone(),
                root,
                top: true,
            });
        } else {
            t.lib = Some(root);
        }
    }
    find_programs(dir, &root_folder, true, &mut t.programs);
    t
}

fn find_programs(dir: &Path, root_folder: &Path, top: bool, out: &mut Vec<Program>) {
    let mut subdirs: Vec<PathBuf> = fs::read_dir(dir)
        .into_iter()
        .flatten()
        .flatten()
        .map(|e| e.path())
        .filter(|p| p.is_dir())
        .collect();
    subdirs.sort();
    for sub in subdirs {
        let name = sub.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
        if name.starts_with('.') || name == "target" || (top && name == "tests") || sub.join("vs.mod").is_file() {
            continue;
        }
        if sub != root_folder
            && is_program(&sub)
            && let Some(root) = folder_root(&sub)
        {
            out.push(Program { name, dir: sub, root, top: false });
        } else {
            find_programs(&sub, root_folder, false, out);
        }
    }
}

pub fn find_lib_root(dir: &Path) -> Result<PathBuf, String> {
    let root = package_root(dir).ok_or_else(|| {
        format!("dependency directory `{}` has no `.vs` files next to its `vs.mod`", dir.display())
    })?;
    if is_program(root.parent().unwrap_or(dir)) {
        return Err(format!(
            "dependency directory `{}` is a program (`package main`), not a library",
            dir.display()
        ));
    }
    Ok(root)
}

pub fn package_root(dir: &Path) -> Option<PathBuf> {
    folder_root(dir).or_else(|| folder_root(&dir.join("src")))
}

fn folder_root(dir: &Path) -> Option<PathBuf> {
    let files = vs_files(dir);
    files.iter().find(|p| p.file_name().is_some_and(|n| n == "main.vs")).or(files.first()).cloned()
}

fn is_program(folder: &Path) -> bool {
    match folder_package(folder) {
        Some(name) => name == "main",
        None => vs_files(folder).iter().any(|p| p.file_name().is_some_and(|n| n == "main.vs")),
    }
}

pub fn folder_package(folder: &Path) -> Option<String> {
    vs_files(folder).iter().find_map(|p| fs::read_to_string(p).ok().as_deref().and_then(declared_package))
}

fn vs_files(dir: &Path) -> Vec<PathBuf> {
    let mut files: Vec<PathBuf> = fs::read_dir(dir)
        .into_iter()
        .flatten()
        .flatten()
        .map(|e| e.path())
        .filter(|p| p.is_file() && p.extension().is_some_and(|e| e == "vs"))
        .collect();
    files.sort();
    files
}

pub fn declared_package(src: &str) -> Option<String> {
    let mut depth = 0usize;
    for line in src.lines() {
        let mut rest = line.trim_start();
        loop {
            if depth > 0 {
                match (rest.find("/*"), rest.find("*/")) {
                    (Some(o), c) if c.is_none_or(|c| o < c) => {
                        depth += 1;
                        rest = &rest[o + 2..];
                    }
                    (_, Some(c)) => {
                        depth -= 1;
                        rest = rest[c + 2..].trim_start();
                    }
                    _ => {
                        rest = "";
                        break;
                    }
                }
            } else if let Some(after) = rest.strip_prefix("/*") {
                depth = 1;
                rest = after;
            } else {
                break;
            }
        }
        if rest.is_empty() || rest.starts_with("//") || rest.starts_with('@') {
            continue;
        }
        let after = rest.strip_prefix("package")?;
        if !after.starts_with(char::is_whitespace) {
            return None;
        }
        let name = after.trim_start();
        let end = name.find(|c: char| !(c.is_alphanumeric() || c == '_')).unwrap_or(name.len());
        return (end > 0).then(|| name[..end].to_string());
    }
    None
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_full_v2_manifest() {
        let src = r#"
// Window module
name = "window"
version = "0.2.0"
vertex = "0.2"
license = "MIT"
description = "Native windows"

deps {
    url = "*"
    http { optional = true }
    json {
        tag = "v1.0.0"
        features { "preserveOrder" }
        defaultFeatures = false
    }
    ["@alice/image"] = "v0.4.0"
    ["@acme/auth"] = "gl:acme/auth@v2.0"
    ["@alice/net"] {
        from = "@alice/mono/net"
        features { "quic" }
    }
    log { path = "../log" }
}

devDeps {
    testutil = "*"
}

defaultFeatures { "gpu" }

features {
    gpu {}
    telemetry { "http/tracing" }
}

target {
    macos {
        links { "AppKit"; "Metal" }
        deps { darwin = "v0.1.0" }
    }
    windows {
        links { "user32"; "gdi32" }
        deps { windows = "*" }
    }
    ["all(unix, not(macos))"] {
        deps { x11 = "*" }
    }
}

patch {
    json { path = "../json" }
}
"#;
        let m = Manifest::parse(src).unwrap();
        let info = m.module.as_ref().unwrap();
        assert_eq!(info.name, "window");
        assert_eq!(info.version, "0.2.0");
        assert_eq!(m.deps.len(), 10);
        assert_eq!(m.dev_deps.len(), 1);
        assert!(m.features["gpu"].default);
        assert!(!m.features["telemetry"].default);
        assert_eq!(m.patches.len(), 1);
        assert_eq!(m.links.len(), 4);
    }

    #[test]
    fn comment_preserving_upsert_and_remove() {
        let src = "// Top comment\nname = \"app\"\nversion = \"0.1.0\"\n\ndeps {\n    // Keep me\n    http = \"*\"\n}\n";
        let mut m = Manifest::parse(src).unwrap();
        m.upsert_dep_text(
            "regex",
            &DepSpec::Git {
                url: "https://github.com/vertex-language/regex".to_string(),
                git_ref: GitRefSpec::Default,
                dir: None,
            },
            &DepOptions::default(),
            false,
            None,
        )
        .unwrap();
        let after_add = m.render();
        assert!(after_add.contains("// Top comment"));
        assert!(after_add.contains("// Keep me"));
        assert!(after_add.contains("regex = \"*\""));

        assert!(m.remove_dep_text("regex").unwrap());
        assert_eq!(m.render(), src);
    }

    #[test]
    fn allows_same_dep_under_multiple_targets() {
        let src = r#"
name = "app"
version = "0.1.0"
target {
    macos { deps { unix_io = "*" } }
    linux { deps { unix_io = "*" } }
}
"#;
        let m = Manifest::parse(src).unwrap();
        assert!(matches!(m.deps["unix_io"].cfg, Some(Cfg::Any(_))));
    }

    #[test]
    fn package_line_after_comments_and_attributes() {
        assert_eq!(declared_package("package main\n").as_deref(), Some("main"));
        assert_eq!(declared_package("/// Docs.\n@cfg(unix)\npackage http\n").as_deref(), Some("http"));
        assert_eq!(declared_package("func main() {}\n"), None);
    }
}
