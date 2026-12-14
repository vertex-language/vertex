//! Native binary and library linking (`rustc_codegen_ssa::back::link`).

use std::fs;
use std::io;
use std::path::{Path, PathBuf};
use std::process::Command;

use vsc_session::Session;
use vsc_session::config::{
    CrateType, NativeLibKind, OutputFilenames, OutputType, SearchPathKind, Strip,
};
use vsc_target::spec::apple::{OsVersion, deployment_target_env_var};
use vsc_target::spec::{Arch, BinaryFormat, Cc, LinkerFlavor, Os};

use crate::back::archive::create_static_library;
use crate::{CompiledModules, CrateInfo};

pub fn remove_temp_file(path: &Path) {
    if let Err(err) = fs::remove_file(path)
        && err.kind() != io::ErrorKind::NotFound
    {
        let _ = err;
    }
}

/// Links the compiled CGU object files into the target executable(s) or libraries.
pub fn link_binary(
    sess: &Session,
    compiled_modules: CompiledModules,
    crate_info: CrateInfo,
    outputs: &OutputFilenames,
) {
    let keep_objects = outputs.outputs.contains_key(OutputType::Object)
        || sess.opts.cg.save_temps
        || sess.opts.unstable_opts.save_temps;

    let objects = compiled_modules.all_objects();

    if outputs.outputs.should_link() {
        for &crate_type in &crate_info.crate_types {
            let out_path = output_path_for_crate_type(sess, outputs, crate_type);
            if let Some(parent) = out_path.parent()
                && !parent.as_os_str().is_empty()
                && let Err(e) = fs::create_dir_all(parent)
            {
                sess.dcx().fatal(format!(
                    "failed to create output directory `{}`: {e}",
                    parent.display()
                ));
            }
            // A GPU module is one file already (a .metallib, or PTX text):
            // there is nothing to link.
            if matches!(sess.target.binary_format, BinaryFormat::MetalLib | BinaryFormat::Ptx) {
                if let Some(first) = objects.first() {
                    if *first != out_path {
                        if let Err(e) = fs::copy(first, &out_path) {
                            sess.dcx().fatal(format!(
                                "failed to write GPU module `{}`: {e}",
                                out_path.display()
                            ));
                        }
                    }
                }
                continue;
            }
            match crate_type {
                CrateType::Staticlib | CrateType::Lib => {
                    create_static_library(sess, &objects, &out_path);
                }
                CrateType::Executable
                | CrateType::Dylib
                | CrateType::Cdylib
                | CrateType::ProcMacro => {
                    invoke_linker(sess, crate_type, &objects, &crate_info, &out_path);
                }
            }
        }
    }

    if !keep_objects {
        for obj in objects {
            remove_temp_file(&obj);
        }
    }
}

pub fn output_path_for_crate_type(
    sess: &Session,
    outputs: &OutputFilenames,
    crate_type: CrateType,
) -> PathBuf {
    match crate_type {
        CrateType::Executable => outputs.exe_path(&sess.target),
        CrateType::Staticlib => {
            if let Some(ref p) = outputs.single_output_file
                && let Some(path) = p.as_path()
            {
                return path.to_path_buf();
            }
            let name = format!(
                "{}{}{}{}",
                sess.target.staticlib_prefix,
                outputs.filestem,
                outputs.extra,
                sess.target.staticlib_suffix
            );
            outputs.out_directory.join(name)
        }
        CrateType::Lib => {
            if let Some(ref p) = outputs.single_output_file
                && let Some(path) = p.as_path()
            {
                return path.to_path_buf();
            }
            let name = format!("lib{}{}.vlib", outputs.filestem, outputs.extra);
            outputs.out_directory.join(name)
        }
        CrateType::Dylib | CrateType::Cdylib | CrateType::ProcMacro => {
            if let Some(ref p) = outputs.single_output_file
                && let Some(path) = p.as_path()
            {
                return path.to_path_buf();
            }
            let name = format!(
                "{}{}{}{}",
                sess.target.dll_prefix,
                outputs.filestem,
                outputs.extra,
                sess.target.dll_suffix
            );
            outputs.out_directory.join(name)
        }
    }
}

fn resolve_linker(sess: &Session) -> PathBuf {
    if let Some(ref custom) = sess.opts.cg.linker {
        return custom.clone();
    }
    if let Some(ref target_linker) = sess.target.linker {
        return PathBuf::from(target_linker);
    }
    match sess.target.linker_flavor {
        LinkerFlavor::Darwin(Cc::Yes, _)
        | LinkerFlavor::Gnu(Cc::Yes, _)
        | LinkerFlavor::WasmLld(Cc::Yes) => PathBuf::from("cc"),
        LinkerFlavor::Darwin(Cc::No, _) | LinkerFlavor::Gnu(Cc::No, _) => PathBuf::from("ld"),
        LinkerFlavor::WasmLld(Cc::No) => PathBuf::from("wasm-ld"),
        LinkerFlavor::Msvc(_) => PathBuf::from("link.exe"),
    }
}

/// The Xcode pieces `ld` needs when vsc runs it itself rather than through
/// `cc`, which spends about 10ms working them out on every link.
struct DarwinToolchain {
    ld: PathBuf,
    sdk: PathBuf,
    sdk_version: String,
    /// `libclang_rt.osx.a`, which `cc` links too.
    clang_rt: Option<PathBuf>,
}

impl DarwinToolchain {
    /// From the cache file, or else from `xcrun` (then cached). The cache is
    /// keyed by `DEVELOPER_DIR` and checked against the files still being
    /// there, so `xcode-select -s` to another Xcode needs `VSC_LINK_WITH_CC=1`
    /// once, or the cache file deleted.
    fn find() -> Option<DarwinToolchain> {
        let key = std::env::var("DEVELOPER_DIR").unwrap_or_default();
        let cache = std::env::temp_dir().join("vsc-darwin-toolchain-v1");
        if let Ok(text) = fs::read_to_string(&cache) {
            let lines: Vec<&str> = text.lines().collect();
            if let [k, ld, sdk, version, rt] = lines[..]
                && k == key
                && Path::new(ld).is_file()
                && Path::new(sdk).is_dir()
            {
                return Some(DarwinToolchain {
                    ld: PathBuf::from(ld),
                    sdk: PathBuf::from(sdk),
                    sdk_version: version.to_string(),
                    clang_rt: (!rt.is_empty()).then(|| PathBuf::from(rt)),
                });
            }
        }
        let xcrun = |args: &[&str]| -> Option<String> {
            let out = Command::new("xcrun").args(args).output().ok()?;
            if !out.status.success() {
                return None;
            }
            let s = String::from_utf8(out.stdout).ok()?.trim().to_string();
            (!s.is_empty()).then_some(s)
        };
        let sdk = PathBuf::from(xcrun(&["--sdk", "macosx", "--show-sdk-path"])?);
        let ld = PathBuf::from(xcrun(&["--sdk", "macosx", "--find", "ld"])?);
        let settings = fs::read_to_string(sdk.join("SDKSettings.json")).ok()?;
        let sdk_version = json_string_field(&settings, "Version")?;
        // `<toolchain>/usr/bin/ld` → `<toolchain>/usr/lib/clang/<n>/lib/darwin/`.
        let clang_rt = ld
            .parent()
            .and_then(|bin| bin.parent())
            .and_then(|usr| fs::read_dir(usr.join("lib/clang")).ok())
            .and_then(|dirs| {
                dirs.flatten()
                    .map(|d| d.path().join("lib/darwin/libclang_rt.osx.a"))
                    .find(|p| p.is_file())
            });
        let tc = DarwinToolchain { ld, sdk, sdk_version, clang_rt };
        let text = format!(
            "{key}\n{}\n{}\n{}\n{}\n",
            tc.ld.display(),
            tc.sdk.display(),
            tc.sdk_version,
            tc.clang_rt.as_ref().map(|p| p.display().to_string()).unwrap_or_default()
        );
        let tmp = cache.with_extension(format!("tmp{}", std::process::id()));
        if fs::write(&tmp, text).is_ok() && fs::rename(&tmp, &cache).is_err() {
            let _ = fs::remove_file(&tmp);
        }
        Some(tc)
    }
}

/// The macOS SDK and its version (`26.2`): `SDKROOT`'s, else the one `xcrun`
/// finds (cached, as for running `ld` directly). `None` without Xcode or the
/// Command Line Tools.
pub fn darwin_sdk() -> Option<(PathBuf, String)> {
    if let Some(root) = std::env::var_os("SDKROOT").map(PathBuf::from)
        && let Ok(settings) = fs::read_to_string(root.join("SDKSettings.json"))
        && let Some(version) = json_string_field(&settings, "Version")
    {
        return Some((root, version));
    }
    DarwinToolchain::find().map(|tc| (tc.sdk, tc.sdk_version))
}

/// The string value of `"field": "..."` in a small JSON file.
fn json_string_field(json: &str, field: &str) -> Option<String> {
    let at = json.find(&format!("\"{field}\""))? + field.len() + 2;
    let rest = json[at..].trim_start().strip_prefix(':')?.trim_start().strip_prefix('"')?;
    Some(rest[..rest.find('"')?].to_string())
}

/// Whether to run `ld` directly for this link: a macOS target that would
/// go through `cc`, with no linker or `cc`-style link arguments of the
/// user's or the target's to honour.
fn use_direct_ld(sess: &Session, crate_type: CrateType) -> bool {
    let flavor = sess.target.linker_flavor;
    sess.target.os == Os::MacOs
        && matches!(flavor, LinkerFlavor::Darwin(Cc::Yes, _))
        && matches!(sess.target.arch, Arch::AArch64 | Arch::X86_64)
        && matches!(crate_type, CrateType::Executable | CrateType::Dylib | CrateType::Cdylib)
        && sess.opts.cg.linker.is_none()
        && sess.target.linker.is_none()
        && sess.opts.cg.link_args.is_empty()
        && !sess.target.pre_link_args.iter().chain(&sess.target.post_link_args).any(|(f, _)| *f == flavor)
        && std::env::var_os("VSC_LINK_WITH_CC").is_none()
}

/// Links with `ld` itself, passing what `cc` would have worked out.
fn invoke_darwin_ld(
    sess: &Session,
    crate_type: CrateType,
    objects: &[PathBuf],
    crate_info: &CrateInfo,
    out_path: &Path,
    tc: &DarwinToolchain,
) {
    let mut cmd = Command::new(&tc.ld);
    let arch = if sess.target.arch == Arch::AArch64 { "arm64" } else { "x86_64" };
    let min = std::env::var(deployment_target_env_var(&sess.target.os))
        .ok()
        .and_then(|v| v.parse::<OsVersion>().ok())
        .unwrap_or_else(|| OsVersion::minimum_deployment_target(&sess.target));
    cmd.arg("-arch").arg(arch);
    cmd.arg("-platform_version").arg("macos").arg(min.to_string()).arg(&tc.sdk_version);
    cmd.arg("-syslibroot").arg(&tc.sdk);
    if crate_type != CrateType::Executable {
        cmd.arg("-dylib");
    }
    cmd.args(objects);
    cmd.arg("-o").arg(out_path);
    for sp in &sess.opts.search_paths {
        match sp.kind {
            SearchPathKind::Framework => cmd.arg(format!("-F{}", sp.dir.display())),
            _ => cmd.arg(format!("-L{}", sp.dir.display())),
        };
    }
    for lib in &crate_info.used_libraries {
        match lib.kind {
            NativeLibKind::Framework => cmd.arg("-framework").arg(&lib.name),
            _ => cmd.arg(format!("-l{}", lib.name)),
        };
    }
    cmd.arg("-lSystem");
    if let Some(rt) = &tc.clang_rt {
        cmd.arg(rt);
    }
    match sess.opts.cg.strip {
        Strip::None => {}
        Strip::Debuginfo => {
            cmd.arg("-S");
        }
        Strip::Symbols => {
            cmd.arg("-x");
        }
    }
    for key in &sess.target.link_env_remove {
        cmd.env_remove(key);
    }
    for (k, v) in &sess.target.link_env {
        cmd.env(k, v);
    }
    run_linker(sess, &tc.ld, cmd);
}

fn invoke_linker(
    sess: &Session,
    crate_type: CrateType,
    objects: &[PathBuf],
    crate_info: &CrateInfo,
    out_path: &Path,
) {
    if use_direct_ld(sess, crate_type)
        && let Some(tc) = DarwinToolchain::find()
    {
        return invoke_darwin_ld(sess, crate_type, objects, crate_info, out_path, &tc);
    }
    let linker = resolve_linker(sess);
    let mut cmd = Command::new(&linker);
    let uses_cc = sess.target.linker_flavor.uses_cc();

    if sess.target.is_like_darwin && uses_cc {
        let arch_flag = match sess.target.arch {
            Arch::AArch64 => Some("arm64"),
            Arch::X86_64 => Some("x86_64"),
            _ => None,
        };
        if let Some(arch) = arch_flag {
            cmd.arg("-arch").arg(arch);
        }
        let env_var = deployment_target_env_var(&sess.target.os);
        if std::env::var_os(env_var).is_none() {
            let min = OsVersion::minimum_deployment_target(&sess.target);
            cmd.env(env_var, min.to_string());
        }
    }

    for (flavor, args) in &sess.target.pre_link_args {
        if *flavor == sess.target.linker_flavor {
            cmd.args(args);
        }
    }

    match crate_type {
        CrateType::Dylib | CrateType::Cdylib | CrateType::ProcMacro => {
            if sess.target.is_like_darwin {
                if uses_cc {
                    cmd.arg("-dynamiclib");
                } else {
                    cmd.arg("-dylib");
                }
            } else {
                cmd.arg("-shared");
            }
        }
        CrateType::Executable => {
            if !uses_cc
                && sess.target.position_independent_executables
                && !sess.target.is_like_darwin
            {
                cmd.arg("-pie");
            }
        }
        CrateType::Staticlib | CrateType::Lib => unreachable!(),
    }

    for obj in objects {
        cmd.arg(obj);
    }

    cmd.arg("-o").arg(out_path);

    for sp in &sess.opts.search_paths {
        match sp.kind {
            SearchPathKind::Framework => {
                if sess.target.is_like_darwin {
                    cmd.arg(format!("-F{}", sp.dir.display()));
                }
            }
            SearchPathKind::Native | SearchPathKind::All | SearchPathKind::Crate | SearchPathKind::Dependency => {
                cmd.arg(format!("-L{}", sp.dir.display()));
            }
        }
    }

    for lib in &crate_info.used_libraries {
        match lib.kind {
            NativeLibKind::Framework => {
                if sess.target.is_like_darwin {
                    cmd.arg("-framework").arg(&lib.name);
                }
            }
            NativeLibKind::Dylib | NativeLibKind::Static { .. } | NativeLibKind::Unspecified => {
                cmd.arg(format!("-l{}", lib.name));
            }
        }
    }

    if sess.target.is_like_darwin && uses_cc {
        cmd.arg("-lSystem");
    }

    match sess.opts.cg.strip {
        Strip::None => {}
        Strip::Debuginfo => {
            if uses_cc && !sess.target.is_like_darwin {
                cmd.arg("-Wl,-S");
            } else if sess.target.is_like_darwin {
                cmd.arg("-Wl,-S");
            }
        }
        Strip::Symbols => {
            if sess.target.is_like_darwin {
                cmd.arg("-Wl,-x");
            } else {
                cmd.arg("-s");
            }
        }
    }

    for (flavor, args) in &sess.target.post_link_args {
        if *flavor == sess.target.linker_flavor {
            cmd.args(args);
        }
    }

    for arg in &sess.opts.cg.link_args {
        cmd.arg(arg);
    }

    for key in &sess.target.link_env_remove {
        cmd.env_remove(key);
    }
    for (k, v) in &sess.target.link_env {
        cmd.env(k, v);
    }
    run_linker(sess, &linker, cmd);
}

fn run_linker(sess: &Session, linker: &Path, mut cmd: Command) {
    match cmd.output() {
        Ok(res) if res.status.success() => {}
        Ok(res) => {
            let stdout = String::from_utf8_lossy(&res.stdout);
            let stderr = String::from_utf8_lossy(&res.stderr);
            sess.dcx().fatal(format!(
                "linking with `{}` failed: {}\nstdout: {}\nstderr: {}",
                linker.display(),
                res.status,
                stdout.trim(),
                stderr.trim()
            ));
        }
        Err(err) => {
            sess.dcx().fatal(format!(
                "failed to invoke linker `{}`: {err}",
                linker.display()
            ));
        }
    }
}
