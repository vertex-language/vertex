//! Linking in-process with Obsidian's linker (`-C link-self-contained`),
//! instead of running the system linker.

use std::fs;
use std::path::{Path, PathBuf};

use obsidian::ld::{self, LinkError};
use obsidian::macho::{ImageDylib, ImageOptions};
use vsc_codegen_ssa::{CompiledModules, CrateInfo};
use vsc_session::Session;
use vsc_session::config::{CrateType, NativeLibKind, OutputFilenames, OutputType, SearchPathKind};
use vsc_target::spec::apple::{OsVersion, deployment_target_env_var};
use vsc_target::spec::{Arch, BinaryFormat};

/// Whether this compile links in-process: on (the target's default, or
/// `-C link-self-contained`), something this linker can do, and nothing asks
/// for the system linker.
pub fn wanted(sess: &Session, crate_info: &CrateInfo) -> bool {
    applies(sess, crate_info) && system_linker_reason(sess, crate_info).is_none()
}

/// When the in-process linker would apply but something sends the link to
/// the system linker instead, says so, so that the slower path (and any
/// difference in its output) isn't a surprise.
pub fn note_fallback(sess: &Session, crate_info: &CrateInfo) {
    if applies(sess, crate_info)
        && let Some(reason) = system_linker_reason(sess, crate_info)
    {
        sess.dcx()
            .struct_note(format!(
                "linking with the system linker instead of the built-in one: {reason}"
            ))
            .with_help(
                "`-C link-self-contained=no` always uses the system linker, without this note",
            )
            .emit();
    }
}

/// Self-contained linking is on, and the output is one this linker can
/// write: a macOS executable.
fn applies(sess: &Session, crate_info: &CrateInfo) -> bool {
    sess.opts.cg.link_self_contained.unwrap_or(sess.target.self_contained_linker)
        && sess.target.binary_format == BinaryFormat::MachO
        && matches!(sess.target.arch, Arch::AArch64 | Arch::X86_64)
        && crate_info.crate_types.iter().all(|t| *t == CrateType::Executable)
}

/// What sends a link this linker could do to the system linker: a static
/// library (it holds C objects, which this linker can't read yet),
/// `-C linker`, or `-C link-arg`s (meant for another linker).
fn system_linker_reason(sess: &Session, crate_info: &CrateInfo) -> Option<String> {
    if let Some(lib) =
        crate_info.used_libraries.iter().find(|l| matches!(l.kind, NativeLibKind::Static { .. }))
    {
        return Some(format!("the static library `{}` can't be linked in-process yet", lib.name));
    }
    if let Some(linker) = &sess.opts.cg.linker {
        return Some(format!("`-C linker={}` was given", linker.display()));
    }
    if !sess.opts.cg.link_args.is_empty() {
        return Some("`-C link-arg` was given".to_string());
    }
    None
}

/// The dylibs to import from: the crate's `@link` libraries and frameworks in
/// order, then libSystem, each with what it exports (from the SDK's stubs).
/// Without an SDK, libSystem takes every import and other libraries are an
/// error.
fn dylibs(sess: &Session, crate_info: &CrateInfo, artifacts: &[obsidian::obj::Artifact]) -> Vec<(String, Option<Vec<String>>)> {
    use obsidian::sysroot::darwin::{LibKind, Sdk};
    let arch = artifacts.first().map_or(obsidian::ir::Arch::AArch64, |a| a.target.arch);
    // What the program imports, Darwin-spelled: the symbols no unit defines
    // (a superset across units, which is harmless), and the thread-local
    // descriptors' thunk.
    let mut imports: std::collections::HashSet<String> = std::collections::HashSet::new();
    imports.insert(String::from("__tlv_bootstrap"));
    for art in artifacts {
        for s in &art.symbols {
            if s.section.is_none() && s.custom_section.is_none() && !s.name.is_empty() {
                imports.insert(format!("_{}", s.name));
            }
        }
    }
    let wanted: Vec<&str> = imports.iter().map(String::as_str).collect();
    let sdk = vsc_codegen_ssa::back::link::darwin_sdk().map(|(root, _)| Sdk { root });
    let cache = std::env::temp_dir().join("vsc-tbd-v1");
    let load = |name: &str, kind: LibKind| -> (String, Option<Vec<String>>) {
        let Some(sdk) = &sdk else {
            sess.dcx().fatal(format!(
                "linking `{name}` needs the macOS SDK (`xcode-select --install`), or `-C link-self-contained=no`"
            ))
        };
        let dirs: Vec<PathBuf> = sess
            .opts
            .search_paths
            .iter()
            .filter(|sp| match kind {
                LibKind::Framework => matches!(sp.kind, SearchPathKind::Framework | SearchPathKind::All),
                LibKind::Dylib => !matches!(sp.kind, SearchPathKind::Framework),
            })
            .map(|sp| sp.dir.clone())
            .collect();
        let Some(stub) = sdk.find(name, kind, &dirs) else {
            let what = if kind == LibKind::Framework { "framework" } else { "library" };
            sess.dcx().fatal(format!("couldn't find the {what} `{name}` in the macOS SDK"))
        };
        match sdk.load(&stub, arch, &cache, &wanted) {
            Ok(d) => (d.install_name, Some(d.exports)),
            Err(e) => sess.dcx().fatal(format!("couldn't read `{}`: {e}", stub.display())),
        }
    };
    let mut out: Vec<(String, Option<Vec<String>>)> = Vec::new();
    let mut seen: Vec<&str> = Vec::new();
    for lib in &crate_info.used_libraries {
        if seen.contains(&lib.name.as_str()) || lib.name == "System" || lib.name == "c" {
            continue;
        }
        seen.push(&lib.name);
        let kind = if lib.kind == NativeLibKind::Framework { LibKind::Framework } else { LibKind::Dylib };
        out.push(load(&lib.name, kind));
    }
    out.push(match &sdk {
        Some(_) => load("System", LibKind::Dylib),
        None => ("/usr/lib/libSystem.B.dylib".to_string(), None),
    });
    out
}

pub fn link(
    sess: &Session,
    compiled: CompiledModules,
    mut artifacts: Vec<obsidian::obj::Artifact>,
    crate_info: CrateInfo,
    outputs: &OutputFilenames,
) {
    // Modules written to files (when objects were asked for too) are read back.
    let objects = compiled.all_objects();
    for path in &objects {
        let bytes = fs::read(path)
            .unwrap_or_else(|e| sess.dcx().fatal(format!("couldn't read `{}`: {e}", path.display())));
        let Some(art) = ld::read_relocatable_object(&bytes) else {
            sess.dcx().fatal(format!("couldn't read the object `{}`", path.display()))
        };
        artifacts.push(art);
    }
    if outputs.outputs.should_link() {
        let out_path =
            vsc_codegen_ssa::back::link::output_path_for_crate_type(sess, outputs, CrateType::Executable);
        let min = std::env::var(deployment_target_env_var(&sess.target.os))
            .ok()
            .and_then(|v| v.parse::<OsVersion>().ok())
            .unwrap_or_else(|| OsVersion::minimum_deployment_target(&sess.target));
        let ident = out_path.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
        let libs = sess.time("link: read the SDK's library stubs", || dylibs(sess, &crate_info, &artifacts));
        let dylibs: Vec<ImageDylib<'_>> = libs
            .iter()
            .map(|(name, exports)| ImageDylib { install_name: name, exports: exports.as_deref() })
            .collect();
        let opts = ImageOptions {
            entry: "main",
            dylibs: &dylibs,
            rpaths: &[],
            min_os: encode_version(min),
            sdk: vsc_codegen_ssa::back::link::darwin_sdk()
                .and_then(|(_, v)| v.parse::<OsVersion>().ok())
                .map(encode_version)
                .or_else(host_os_version)
                .unwrap_or(encode_version(min)),
            ident: &ident,
        };
        let bytes = match sess.time("link: obsidian-ld", || ld::link_macho_executable(&artifacts, &opts)) {
            Ok(b) => b,
            Err(e) => sess.dcx().fatal(describe(&e)),
        };
        sess.time("link: write the executable", || write_executable(sess, &out_path, &bytes));
    }
    let keep = outputs.outputs.contains_key(OutputType::Object)
        || sess.opts.cg.save_temps
        || sess.opts.unstable_opts.save_temps;
    if !keep {
        for obj in objects {
            vsc_codegen_ssa::back::link::remove_temp_file(&obj);
        }
    }
}

/// `major.minor.patch` as Mach-O load commands spell a version: `xxxx.yy.zz`.
fn encode_version(v: OsVersion) -> u32 {
    (u32::from(v.major) << 16) | (u32::from(v.minor) << 8) | u32::from(v.patch)
}

/// The running macOS's version, for `LC_BUILD_VERSION`'s SDK field: frameworks
/// enable newer behaviour (dark mode, for one) only for programs built
/// against a recent SDK.
fn host_os_version() -> Option<u32> {
    let plist = fs::read_to_string("/System/Library/CoreServices/SystemVersion.plist").ok()?;
    let at = plist.find("<key>ProductVersion</key>")?;
    let rest = &plist[at..];
    let v = &rest[rest.find("<string>")? + 8..];
    let v = &v[..v.find('<')?];
    v.parse::<OsVersion>().ok().map(encode_version)
}

fn describe(e: &LinkError) -> String {
    match e {
        LinkError::UndefinedSymbol(s) => format!("linking failed: undefined symbol `{s}`"),
        LinkError::DuplicateSymbol(s) => format!("linking failed: symbol `{s}` is defined more than once"),
        LinkError::MissingEntryPoint(s) => format!("linking failed: no entry point `{s}`"),
        LinkError::Overflow(s) => format!("linking failed: a reference to `{s}` is out of range"),
        LinkError::Unsupported(s) => format!("linking failed: {s} isn't supported by the built-in linker"),
        other => format!("linking failed: {other:?}"),
    }
}

fn write_executable(sess: &Session, path: &Path, bytes: &[u8]) {
    if let Some(parent) = path.parent()
        && !parent.as_os_str().is_empty()
    {
        let _ = fs::create_dir_all(parent);
    }
    // A fresh file: overwriting one the kernel has cached a signature for
    // makes it kill the new binary.
    let _ = fs::remove_file(path);
    if let Err(e) = fs::write(path, bytes) {
        sess.dcx().fatal(format!("couldn't write `{}`: {e}", path.display()));
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = fs::set_permissions(path, fs::Permissions::from_mode(0o755));
    }
}
