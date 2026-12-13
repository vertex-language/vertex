//! Linking in-process with Obsidian's linker (`-C link-self-contained`),
//! instead of running the system linker.

use std::fs;
use std::path::{Path, PathBuf};

use obsidian::ar::{self, ArchiveKind, ArchiveMember};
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

/// Self-contained linking is on, and the outputs are ones this linker can
/// write: macOS or Windows executables and static archives.
fn applies(sess: &Session, crate_info: &CrateInfo) -> bool {
    sess.opts.cg.link_self_contained.unwrap_or(sess.target.self_contained_linker)
        && matches!(sess.target.binary_format, BinaryFormat::MachO | BinaryFormat::Coff)
        && matches!(sess.target.arch, Arch::AArch64 | Arch::X86_64)
        && crate_info
            .crate_types
            .iter()
            .all(|t| matches!(t, CrateType::Executable | CrateType::Lib | CrateType::Staticlib))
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

/// A Windows program's entry point. `std` defines it: it runs `main` and
/// exits the process with its result, as the C runtime's `mainCRTStartup`
/// does in a program linked with it.
pub(crate) const WINDOWS_ENTRY: &str = "mainCRTStartup";

/// The DLLs every Windows program may import from, after the crate's own
/// `@link` libraries, in the order imports are looked up: the first that
/// exports a name supplies it. `ucrtbase` is the C runtime Windows 10 and
/// later ship, ahead of `kernelbase`, which exports a few C runtime names
/// too (`exit`); `kernelbase` has `WaitOnAddress`, which `kernel32` doesn't;
/// `iphlpapi` has `if_nametoindex`. A DLL is imported only if it supplies
/// something.
const WINDOWS_DEFAULT_DLLS: &[&str] =
    &["kernel32", "ucrtbase", "kernelbase", "ws2_32", "advapi32", "bcryptprimitives", "iphlpapi", "ntdll"];

/// POSIX names the C runtime exports only with a leading underscore
/// (`_write`). MSVC programs reach them through `oldnames.lib`, which maps
/// each to its `_` name; these are the ones `ucrtbase` has.
const WINDOWS_OLD_NAMES: &[&str] = &[
    "access", "chdir", "chmod", "close", "creat", "dup", "dup2", "fdopen", "fileno", "getcwd",
    "getpid", "isatty", "lseek", "mkdir", "open", "putenv", "read", "rmdir", "setmode", "strdup",
    "stricmp", "strnicmp", "umask", "unlink", "wcsdup", "write",
];

/// Points the program's references to the [`WINDOWS_OLD_NAMES`] at their
/// `_` names, as `oldnames.lib` does, unless the program defines them.
fn windows_old_names(artifacts: &mut [obsidian::obj::Artifact]) {
    let defined: std::collections::HashSet<String> = artifacts
        .iter()
        .flat_map(|a| a.symbols.iter())
        .filter(|s| s.section.is_some() || s.custom_section.is_some())
        .map(|s| s.name.clone())
        .collect();
    for art in artifacts.iter_mut() {
        for s in &mut art.symbols {
            if s.section.is_none()
                && s.custom_section.is_none()
                && WINDOWS_OLD_NAMES.contains(&s.name.as_str())
                && !defined.contains(&s.name)
            {
                s.name.insert(0, '_');
            }
        }
    }
}

/// The DLLs to import from, each with the imports it supplies: the symbols
/// no unit defines, looked up in each DLL's export table.
fn windows_dlls(sess: &Session, crate_info: &CrateInfo, artifacts: &[obsidian::obj::Artifact]) -> Vec<ld::DynamicLib> {
    use obsidian::sysroot::windows;
    let mut defined: std::collections::HashSet<&str> = std::collections::HashSet::new();
    for art in artifacts {
        for s in &art.symbols {
            if s.section.is_some() || s.custom_section.is_some() {
                defined.insert(&s.name);
            }
        }
    }
    let mut imports: std::collections::BTreeSet<&str> = std::collections::BTreeSet::new();
    for art in artifacts {
        for s in &art.symbols {
            if s.section.is_none() && s.custom_section.is_none() && !s.name.is_empty()
                && s.name != "_tls_index" && !defined.contains(s.name.as_str())
            {
                imports.insert(&s.name);
            }
        }
    }
    let dirs: Vec<PathBuf> = sess.opts.search_paths.iter().map(|sp| sp.dir.clone()).collect();
    if windows::system_dir().is_none() {
        sess.dcx().fatal(
            "linking a Windows program on another OS needs a copy of a Windows system folder in `OBSIDIAN_WINDOWS_SYSTEM_DIR`, or `-C link-self-contained=no`",
        );
    }
    let mut names: Vec<(String, bool)> = Vec::new();
    for lib in &crate_info.used_libraries {
        if !matches!(lib.kind, NativeLibKind::Static { .. }) {
            names.push((lib.name.to_string(), true));
        }
    }
    names.extend(WINDOWS_DEFAULT_DLLS.iter().map(|n| (n.to_string(), false)));
    let mut out: Vec<(String, Vec<&str>)> = Vec::new();
    let mut seen: Vec<String> = Vec::new();
    for (name, required) in names {
        let file = windows::file_name(&name).to_ascii_lowercase();
        if seen.contains(&file) {
            continue;
        }
        seen.push(file.clone());
        let Some(path) = windows::find(&name, &dirs) else {
            if required {
                sess.dcx().fatal(format!("couldn't find the DLL `{file}`"));
            }
            continue;
        };
        let dll = match windows::load(&path) {
            Ok(d) => d,
            Err(e) => sess.dcx().fatal(format!("couldn't read `{}`: {e}", path.display())),
        };
        let mine: Vec<&str> = imports
            .iter()
            .copied()
            .filter(|s| dll.exports.binary_search_by(|e| e.as_str().cmp(s)).is_ok())
            .collect();
        for s in &mine {
            imports.remove(s);
        }
        if !mine.is_empty() {
            out.push((file, mine));
        }
    }
    if !imports.is_empty() {
        let list: Vec<String> = imports.iter().map(|s| format!("`{s}`")).collect();
        sess.dcx().fatal(format!(
            "linking failed: no DLL exports {} (looked in the crate's `@link` libraries and {})",
            list.join(", "),
            WINDOWS_DEFAULT_DLLS.join(", ")
        ));
    }
    out.iter().map(|(name, syms)| ld::DynamicLib::with_symbols(name, syms)).collect()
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
        for &crate_type in &crate_info.crate_types {
            if matches!(crate_type, CrateType::Lib | CrateType::Staticlib) {
                let out_path = vsc_codegen_ssa::back::link::output_path_for_crate_type(sess, outputs, crate_type);
                sess.time("link: write the archive", || write_archive(sess, &out_path, &artifacts));
            }
        }
    }
    let link_executable = outputs.outputs.should_link() && crate_info.crate_types.contains(&CrateType::Executable);
    if link_executable && sess.target.binary_format == BinaryFormat::Coff {
        let out_path =
            vsc_codegen_ssa::back::link::output_path_for_crate_type(sess, outputs, CrateType::Executable);
        windows_old_names(&mut artifacts);
        let libs = sess.time("link: read the DLLs' export tables", || windows_dlls(sess, &crate_info, &artifacts));
        let bytes = match sess.time("link: obsidian-ld", || {
            ld::link_dynamic_executable(&artifacts, WINDOWS_ENTRY, &libs)
        }) {
            Ok(b) => b,
            Err(e) => sess.dcx().fatal(describe(&e)),
        };
        sess.time("link: write the executable", || write_executable(sess, &out_path, &bytes));
    } else if link_executable {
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

/// Writes `artifacts` as a static archive with a symbol index: COFF on
/// Windows, BSD on macOS, as each platform's own tools write them.
fn write_archive(sess: &Session, path: &Path, artifacts: &[obsidian::obj::Artifact]) {
    let kind = if sess.target.binary_format == BinaryFormat::Coff { ArchiveKind::Coff } else { ArchiveKind::Bsd };
    let ext = if kind == ArchiveKind::Coff { "obj" } else { "o" };
    let stem = path.file_stem().map(|s| s.to_string_lossy().into_owned()).unwrap_or_default();
    let names: Vec<String> = (0..artifacts.len()).map(|i| format!("{stem}.{i}.{ext}")).collect();
    let bytes: Vec<Vec<u8>> = artifacts.iter().map(obsidian::emit_object_bytes).collect();
    let members: Vec<ArchiveMember<'_>> = artifacts
        .iter()
        .zip(&names)
        .zip(&bytes)
        .map(|((art, name), bytes)| ArchiveMember {
            name,
            bytes,
            exported_symbols: ar::exported_symbols_for_artifact(art),
        })
        .collect();
    if let Some(parent) = path.parent()
        && !parent.as_os_str().is_empty()
    {
        let _ = fs::create_dir_all(parent);
    }
    // Remove the old archive so no stale member lingers.
    let _ = fs::remove_file(path);
    if let Err(e) = fs::write(path, ar::emit_archive(kind, &members)) {
        sess.dcx().fatal(format!("couldn't write `{}`: {e}", path.display()));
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
