//! Device modules built beside a host program (`proposed_vertex_gpu.md` §6.1).
//!
//! A program built for a CPU may contain `kernel func`s. The host module
//! leaves them out (`collect_crate_mono_items`); here the same MIR is
//! lowered a second time, from the kernels, into a module for each GPU the
//! host can reach, and the result is embedded in the executable as
//! read-only data, where std's `gpu` runtime finds it
//! (`gpu_kernel_module_metal`, `gpu_kernel_module_cuda`,
//! `gpu_kernel_module_hip`):
//!
//! - macOS and iOS: a `.metallib`;
//! - Linux: PTX for `sm_75`, which the NVIDIA driver compiles for the GPU
//!   it finds (every NVIDIA GPU CUDA 13 supports runs it), and a code object
//!   for each AMD family (`gfx11-generic`, `gfx12-generic`,
//!   `gfx9-4-generic`), machine code the HIP runtime loads as it is
//!   (`proposed_vertex_amd.md`).
//!
//! A kernel that AMD can't run (recursion, `dyn`, inline assembly, or more
//! registers than Obsidian can give it yet) is left out of the AMD modules
//! it can't be in, with a warning, and runs on the CPU on such a GPU.
//!
//! The device module uses the host's types and layouts. The GPU targets
//! share them for everything a kernel may use (scalars, `float16`, SIMD
//! vectors, structs, slices: little-endian, 64-bit pointers, natural
//! alignment), and the device check rejects the rest (`float64` on Metal,
//! the heap) before codegen.

use std::cell::RefCell;
use std::rc::Rc;

use obsidian::ir;
use vsc_middle::middle::codegen_fn_attrs::Linkage;
use vsc_middle::mono::{MonoItem, MonoItemData, Visibility};
use vsc_middle::ty::TyCtxt;
use vsc_monomorphize::device_check;
use vsc_session::gpu_target;

use crate::context::CodegenCx;
use crate::mono_item::codegen_mono_item;

/// The device modules of the crate being compiled, for the host module.
#[derive(Default, Clone)]
pub struct DeviceModules {
    /// The `.metallib` holding every kernel, on an Apple host.
    pub metallib: Option<Rc<[u8]>>,
    /// PTX holding every kernel, NUL-terminated, on Linux.
    pub ptx: Option<Rc<[u8]>>,
    /// The AMD modules, on Linux, in one blob ([`hip_blob`]).
    pub hip: Option<Rc<[u8]>>,
    /// For each kernel (by symbol), the AMD families whose module holds it:
    /// bit `i` for `gpu_target::HIP_FAMILIES[i]`.
    pub hip_families: Rc<std::collections::HashMap<String, u64>>,
    /// Packed table of `(location, message)` for 1-based GPU panic site IDs.
    pub panics: Rc<[u8]>,
    /// Per-kernel CPU fallback `(frame_size, group_bytes)` keyed by mangled symbol name.
    pub cpu_meta: Rc<std::collections::HashMap<String, crate::cpu_kernel::CpuKernelMeta>>,
}

thread_local! {
    static DEVICE: RefCell<DeviceModules> = RefCell::new(DeviceModules::default());
    static CPU_MODULE: RefCell<Option<vsc_codegen_ssa::ModuleCodegen<crate::context::OwnedObsModule>>> = RefCell::new(None);
}

/// The device modules built for the crate (empty until `build`).
pub fn modules() -> DeviceModules {
    DEVICE.with(|d| d.borrow().clone())
}

/// Takes the compiled host-CPU fallback module built by `build`, if the crate
/// had any kernels.
pub fn take_cpu_module() -> Option<vsc_codegen_ssa::ModuleCodegen<crate::context::OwnedObsModule>> {
    CPU_MODULE.with(|m| m.borrow_mut().take())
}

/// Builds the crate's device modules, when it is built for a CPU and has
/// kernels: a `.metallib` on macOS and iOS, PTX on Linux. Errors from the
/// device check stop the build here.
pub fn build<'tcx>(tcx: TyCtxt<'tcx>, cgus: &[vsc_middle::mono::CodegenUnit<'tcx>]) {
    let mut out = DeviceModules::default();
    let mut cpu_mod = None;
    if device_check::is_host_target(tcx) {
        let kernels = kernels(tcx, cgus);
        let os = tcx.target_spec.options.os.as_str();
        let mut panic_sites: Vec<(String, String)> = Vec::new();
        if !kernels.is_empty() && matches!(os, "macos" | "ios") {
            device_check::check_kernel_instances(tcx, "air64", &kernels);
            tcx.dcx().abort_if_errors();
            let target = if os == "ios" { ir::Target::air64_ios(16, 0) } else { ir::Target::air64_macos(14, 0) };
            let (module, sites) = lower(tcx, &kernels, target, gpu_target::METAL, false);
            let bytes = obsidian::codegen_air::compile_metallib(&module, &Default::default())
                .unwrap_or_else(|e| tcx.dcx().fatal(format!("building the kernels for Metal failed: {e}")));
            dump(tcx, &module, "metallib", &bytes);
            out.metallib = Some(bytes.into());
            panic_sites = sites;
        }
        if !kernels.is_empty() && os == "linux" {
            device_check::check_kernel_instances(tcx, "nvptx64", &kernels);
            tcx.dcx().abort_if_errors();
            let target = ir::Target::nvptx64_cuda(80, (0, 0));
            let (module, sites) = lower(tcx, &kernels, target, gpu_target::CUDA, false);
            let ptx_opts = obsidian::codegen_nvptx::PtxOptions {
                fast_math: !matches!(tcx.options.cg.opt_level, vsc_session::config::OptLevel::No),
            };
            let text = obsidian::codegen_nvptx::compile_ptx(&module, &ptx_opts)
                .unwrap_or_else(|e| tcx.dcx().fatal(format!("building the kernels for CUDA (PTX) failed: {e}")));
            dump(tcx, &module, "ptx", text.as_bytes());
            // `cuModuleLoadData` reads PTX as a C string.
            let mut bytes = text.into_bytes();
            bytes.push(0);
            out.ptx = Some(bytes.into());
            panic_sites = sites;
            let (blob, families) = build_hip(tcx, &kernels);
            out.hip = Some(blob.into());
            out.hip_families = Rc::new(families);
        }
        if !kernels.is_empty() {
            if !matches!(os, "macos" | "ios" | "linux") {
                for &k in &kernels {
                    vsc_monomorphize::uniformity::check_kernel(tcx, k);
                }
                tcx.dcx().abort_if_errors();
            }
            let (cm, meta) = crate::cpu_kernel::build_cpu_module(tcx, &kernels, &mut panic_sites);
            cpu_mod = Some(cm);
            out.cpu_meta = Rc::new(meta);
            out.panics = encode_panic_table(&panic_sites).into();
        }
    }
    DEVICE.with(|d| *d.borrow_mut() = out);
    CPU_MODULE.with(|m| *m.borrow_mut() = cpu_mod);
}

/// What the device modules hold: every kernel without generic parameters,
/// and each instance of a generic kernel the host program launches (an
/// instance whose generic arguments name it, as `Kernel.launchBlocking`'s
/// do), sorted by symbol.
fn kernels<'tcx>(tcx: TyCtxt<'tcx>, cgus: &[vsc_middle::mono::CodegenUnit<'tcx>]) -> Vec<vsc_middle::ty::Instance<'tcx>> {
    use vsc_middle::middle::codegen_fn_attrs::CodegenFnAttrFlags;
    use vsc_middle::ty::{GenericArg, Instance, TyKind};
    let mut kernels = device_check::crate_kernels(tcx);
    for cgu in cgus {
        for item in cgu.items().keys() {
            let MonoItem::Fn(inst) = item else { continue };
            for arg in inst.args.iter() {
                let GenericArg::Type(t) = arg else { continue };
                let TyKind::FnDef(def, args) = *t.kind() else { continue };
                if !tcx.codegen_fn_attrs(def).flags.contains(CodegenFnAttrFlags::GPU_KERNEL) {
                    continue;
                }
                if let Some(k) = Instance::try_resolve(tcx, def, args)
                    && !kernels.contains(&k)
                {
                    kernels.push(k);
                }
            }
        }
    }
    kernels.sort_by_cached_key(|k| tcx.symbol_name(*k).name.to_string());
    kernels
}

/// The AMD modules: for each family, the kernels it can run, compiled, with
/// the table of their panic sites (each module numbers its own), packed by
/// [`hip_blob`]; and for each kernel the families that hold it.
fn build_hip<'tcx>(tcx: TyCtxt<'tcx>, kernels: &[vsc_middle::ty::Instance<'tcx>]) -> (Vec<u8>, std::collections::HashMap<String, u64>) {
    let name = |k: &vsc_middle::ty::Instance<'tcx>| device_check::instance_name(tcx, *k);
    let mut families = std::collections::HashMap::new();
    let mut entries = Vec::new();
    // What the device check finds is the same for every family: report it once.
    let mut problems = Vec::new();
    let mut fine = Vec::new();
    for &k in kernels {
        let found = device_check::kernel_problems(tcx, gpu_target::HIP_FAMILIES[0].1, k);
        if found.is_empty() {
            fine.push(k);
        } else {
            problems.push((k, found));
        }
    }
    // On a GPU without the kernel, a launch runs it on the CPU, as without
    // a GPU; but not with `Buffer`s, whose memory is the GPU's.
    let where_ = "on one, it runs on the CPU when launched with host memory, and a launch with `gpu.Buffer`s fails";
    for (k, found) in &problems {
        let mut diag = tcx.dcx().struct_warn(format!("kernel `{}` isn't built for AMD GPUs", name(k)));
        for p in found {
            diag.note(p.clone());
        }
        diag.note(where_);
        diag.emit();
    }
    // Kernels a family's back end refused, for one warning each.
    let mut refused: Vec<(vsc_middle::ty::Instance<'tcx>, Vec<&str>, String)> = Vec::new();
    for (i, (target, triple)) in gpu_target::HIP_FAMILIES.iter().enumerate() {
        let family = target.arch.unwrap_or("");
        let ir_target = ir::parse_amdgpu_triple(triple).expect("an AMD target Obsidian knows");
        let compile = |ks: &[vsc_middle::ty::Instance<'tcx>], full_opt: bool| {
            let (module, sites) = lower(tcx, ks, ir_target.clone(), *target, full_opt);
            obsidian::codegen_amdgpu::compile(&module, &Default::default()).map(|c| (module, c, sites))
        };
        let mut included = fine.clone();
        // Without `-O`, a kernel can need more registers than the back end
        // has without spilling: the module is then optimized as with `-O`.
        let mut full_opt = false;
        let built = loop {
            if included.is_empty() {
                break None;
            }
            match compile(&included, full_opt) {
                Ok(done) => break Some(done),
                Err(_) if !full_opt => full_opt = true,
                Err(e) => {
                    // Find the kernels at fault: each alone.
                    let bad: Vec<_> = included.iter().copied().filter(|k| compile(&[*k], true).is_err()).collect();
                    let bad = if bad.is_empty() { included.clone() } else { bad };
                    for k in &bad {
                        let why = compile(&[*k], true).err().map_or_else(|| e.to_string(), |e| e.to_string());
                        match refused.iter_mut().find(|(r, _, w)| r == k && *w == why) {
                            Some((_, families, _)) => families.push(family),
                            None => refused.push((*k, vec![family], why)),
                        }
                    }
                    included.retain(|k| !bad.contains(k));
                }
            }
        };
        let Some((module, code, sites)) = built else { continue };
        dump(tcx, &module, &format!("{family}.hsaco"), &code.bytes);
        for k in &included {
            *families.entry(tcx.symbol_name(*k).name.to_string()).or_insert(0) |= 1 << i;
        }
        entries.push((i as u32, code.bytes, encode_panic_table(&sites)));
    }
    for (k, fams, why) in refused {
        tcx.dcx()
            .struct_warn(format!("kernel `{}` isn't built for AMD {} GPUs", name(&k), fams.join(", ")))
            .with_note(why)
            .with_note(where_)
            .emit();
    }
    (hip_blob(&entries), families)
}

/// The AMD modules as std's `hip.vs` reads them, all integers `u32` little
/// endian: `"VXH1"`, the count, then for each its family (an index into
/// `gpu_target::HIP_FAMILIES`), and the offset and size of its code object
/// and of its panic table; then the bytes.
fn hip_blob(entries: &[(u32, Vec<u8>, Vec<u8>)]) -> Vec<u8> {
    let mut head = b"VXH1".to_vec();
    head.extend((entries.len() as u32).to_le_bytes());
    let mut at = (8 + 20 * entries.len()) as u32;
    let mut body = Vec::new();
    for (family, code, panics) in entries {
        head.extend(family.to_le_bytes());
        for part in [code, panics] {
            head.extend(at.to_le_bytes());
            head.extend((part.len() as u32).to_le_bytes());
            at += part.len() as u32;
            body.extend_from_slice(part);
        }
    }
    head.extend(body);
    head
}

/// `-Z dump-device-modules`: `<crate>.<arch>.obs` and `<crate>.<ext>` in
/// the current folder.
fn dump(tcx: TyCtxt<'_>, module: &ir::Module, ext: &str, bytes: &[u8]) {
    if !tcx.options.unstable_opts.dump_device_modules {
        return;
    }
    // (One `.obs` for each AMD family.)
    let stem = match ext.strip_suffix(".hsaco") {
        Some(family) => format!("{}.{}-{family}", tcx.crate_name, module.target.arch.as_str()),
        None => format!("{}.{}", tcx.crate_name, module.target.arch.as_str()),
    };
    let written = std::fs::write(format!("{stem}.obs"), module.to_string())
        .and_then(|()| std::fs::write(format!("{}.{ext}", tcx.crate_name), bytes));
    if let Err(e) = written {
        tcx.dcx().err(format!("couldn't write the device modules: {e}"));
    }
}

/// `kernels` and what they reach, lowered into one optimized module for
/// `target` (`gpu`, for `gpuTargetIn`), together with the table of panic
/// sites recorded in it. `full_opt` optimizes it as `-O` would whatever the
/// build's level.
fn lower<'tcx>(
    tcx: TyCtxt<'tcx>,
    kernels: &[vsc_middle::ty::Instance<'tcx>],
    target: ir::Target,
    gpu: gpu_target::GpuTarget,
    full_opt: bool,
) -> (ir::Module, Vec<(String, String)>) {
    let items = vsc_monomorphize::collector::collect_device_mono_items_for_backend(tcx, kernels, gpu);
    let mut sorted: Vec<(String, MonoItem<'tcx>)> =
        items.into_iter().map(|item| (item.symbol_name(tcx).name.to_string(), item)).collect();
    sorted.sort_by(|a, b| a.0.cmp(&b.0));

    let name = format!("{}.{}", tcx.crate_name, target.arch.as_str());
    let mut cx = CodegenCx::new_for_target(tcx, &name, target);
    cx.gpu_error_reporting = true;
    cx.gpu_target = Some(gpu);
    let data = |item: &MonoItem<'tcx>| MonoItemData {
        inlined: false,
        // The kernels are the module's entry points; `declare` exports them.
        linkage: match item {
            MonoItem::Fn(i) if kernels.contains(i) => Linkage::External,
            _ => Linkage::Internal,
        },
        visibility: Visibility::Default,
        size_estimate: 0,
    };
    for (_, item) in sorted.iter().filter(|(_, i)| matches!(i, MonoItem::Static(_))) {
        codegen_mono_item(&cx, *item, &data(item));
    }
    for (_, item) in sorted.iter().filter(|(_, i)| !matches!(i, MonoItem::Static(_))) {
        codegen_mono_item(&cx, *item, &data(item));
    }
    let panic_sites = cx.gpu_panic_sites.borrow().clone();
    let mut module = cx.into_module().module;
    // As for a GPU target: at least the basic passes, so parameter slots
    // become SSA values and pointer address spaces stay clean.
    let level = match tcx.options.cg.opt_level {
        vsc_session::config::OptLevel::No if !full_opt => obsidian::opt::OptLevel::Basic,
        _ => obsidian::opt::OptLevel::Default,
    };
    obsidian::opt::optimize_module(&mut module, level);
    // Inline small GPU helpers (e.g. `gpu.index`, `simd` lane indexing, pointer
    // helpers, and `air64` panic-exit paths) into kernels so GPU inner loops
    // keep accumulators in registers without device calls or `.local` spills.
    // (The AMD back end inlines every call itself.)
    if matches!(target.arch, ir::Arch::Air64 | ir::Arch::NvPtx64) {
        for _ in 0..4 {
            if obsidian::opt::inline::inline_small_functions(&mut module, 256) == 0 {
                break;
            }
        }
        obsidian::opt::optimize_module(&mut module, level);
    }
    (module, panic_sites)
}

/// Packs `(location, message)` pairs as `[loc_len: u32][loc][msg_len: u32][msg]...`
/// for the runtime's `decodePanic`.
fn encode_panic_table(sites: &[(String, String)]) -> Vec<u8> {
    let mut out = Vec::new();
    for (loc, msg) in sites {
        out.extend_from_slice(&(loc.len() as u32).to_le_bytes());
        out.extend_from_slice(loc.as_bytes());
        out.extend_from_slice(&(msg.len() as u32).to_le_bytes());
        out.extend_from_slice(msg.as_bytes());
    }
    out
}

/// How the runtime passes one kernel parameter (`core/gpu`'s
/// `ParamKind`): the first of each triple `gpu_kernel_params` returns.
#[derive(Clone, Copy)]
#[repr(u64)]
enum ParamKind {
    /// Copied into the argument table (`setBytes`): a scalar or a struct.
    Bytes = 0,
    /// `&[T]`: a buffer, then its length as a 64-bit value.
    Slice = 1,
    /// `&mut [T]`: the same, copied back after the launch.
    MutSlice = 2,
    /// `&T`: a buffer holding one value.
    Ref = 3,
    /// `&mut T`: the same, copied back.
    MutRef = 4,
    /// A zero-sized value: no argument at all.
    Nothing = 5,
    /// A struct the Rust ABI passes by reference: a read-only buffer
    /// holding its bytes (`setBytes` on Metal, device memory on CUDA).
    Indirect = 6,
}

/// The device module `bytes` as the read-only symbol `name`: one copy in
/// the program, however many `launchBlocking` instances (and codegen
/// units) name it, as a weak, hidden definition in each unit that the
/// linker merges. The runtime knows a module by its address.
fn module_global(cx: &CodegenCx<'_>, name: &str, bytes: &[u8]) -> crate::value::ObsVal {
    let mut m = cx.module.borrow_mut();
    let sym = match m.find_symbol(name) {
        Some(sym) => sym,
        None => {
            let stored: &[u8] = if bytes.is_empty() { &[0u8] } else { bytes };
            let sym = m.declare_static(name, 16);
            m.define_static(sym, stored, 16, &[], ir::Linkage::Weak, true);
            if let ir::SymKind::Global(i) = m.symbols[sym.index()].1 {
                m.globals[i].attrs.visibility = ir::Visibility::Hidden;
            }
            sym
        }
    };
    crate::value::ObsVal::sym_addr(sym, true)
}

impl<'a, 'tcx> crate::builder::Builder<'a, 'tcx> {
    /// `gpu_group_alloc<T>() -> &mut T`, for a `group var`: a new
    /// `space(group)` global the size of `T`, one for each call codegen
    /// sees (each declaration in each kernel instance). Off a GPU, the
    /// intrinsic's body runs, and panics.
    pub fn codegen_group_alloc(
        &mut self,
        fn_args: vsc_middle::ty::GenericArgsRef<'tcx>,
        dest: vsc_codegen_ssa::mir::PlaceRef<'tcx, crate::value::ObsVal>,
    ) -> bool {
        use vsc_codegen_ssa::mir::OperandValue;
        let cx = self.cx;
        if cx.cpu_kernel_mode {
            let Some(vsc_middle::ty::GenericArg::Type(t)) = fn_args.first() else { return false };
            let layout = cx.layout_of(*t);
            let size = layout.size.bytes().max(1);
            let align = layout.align.bytes().max(8);
            let cur = cx.cpu_group_bytes.get();
            let offset = (cur + align - 1) & !(align - 1);
            cx.cpu_group_bytes.set(offset + size);
            let ptr = self.call_cpu_group_mem(offset);
            self.store_operand(OperandValue::Immediate(ptr), dest);
            return true;
        }
        if !cx.target.arch.is_gpu() {
            return false;
        }
        let Some(vsc_middle::ty::GenericArg::Type(t)) = fn_args.first() else { return false };
        let layout = cx.layout_of(*t);
        let size = layout.size.bytes().max(1) as usize;
        let align = layout.align.bytes().max(4) as u32;
        let name = cx.fresh_const_name("__vsc_group");
        let mut m = cx.module.borrow_mut();
        let sym = m.declare_static(&name, align);
        m.define_static(sym, &vec![0u8; size], align, &[], ir::Linkage::Local, false);
        if let ir::SymKind::Global(i) = m.symbols[sym.index()].1 {
            m.globals[i].attrs.space = ir::MemSpace::Group;
        }
        drop(m);
        self.store_operand(OperandValue::Immediate(crate::value::ObsVal::sym_addr(sym, true)), dest);
        true
    }

    /// `core/gpu`'s kernel descriptions, for a `kernel func` item type `K`:
    ///
    /// - `gpu_kernel_name<K>() -> &string`: its entry point's name;
    /// - `gpu_kernel_params<K>() -> &[uint]`: `(kind, offset, size)` for
    ///   each parameter, `offset` within the argument tuple and `size` the
    ///   value's (a slice's element's) size in bytes;
    /// - `gpu_kernel_module_metal() -> &[uint8]`: the crate's `.metallib`,
    ///   empty if it has none;
    /// - `gpu_kernel_module_cuda() -> &[uint8]`: its PTX, NUL-terminated,
    ///   or empty;
    /// - `gpu_kernel_module_hip() -> &[uint8]`: its AMD modules
    ///   ([`hip_blob`]), or empty;
    /// - `gpu_kernel_hip_families<K>() -> uint`: the AMD families whose
    ///   module holds `K`, a bit for each.
    pub fn codegen_kernel_info_intrinsic(
        &mut self,
        name: &str,
        fn_args: vsc_middle::ty::GenericArgsRef<'tcx>,
        dest: vsc_codegen_ssa::mir::PlaceRef<'tcx, crate::value::ObsVal>,
    ) -> bool {
        use vsc_codegen_ssa::mir::OperandValue;
        use vsc_middle::ty::{GenericArg, Instance, TyKind};
        use vsc_target::callconv::PassMode;
        let cx = self.cx;
        let tcx = cx.tcx;
        if name == "gpu_kernel_group_size" {
            let Some(GenericArg::Type(k)) = fn_args.first() else { return false };
            let TyKind::FnDef(def, _) = *k.kind() else { return false };
            let n = cx.const_u64(tcx.codegen_fn_attrs(def).group_size as u64);
            self.store_operand(OperandValue::Immediate(n), dest);
            return true;
        }
        if name == "gpu_kernel_hip_families" {
            let Some(GenericArg::Type(k)) = fn_args.first() else { return false };
            let TyKind::FnDef(def, args) = *k.kind() else { return false };
            let Some(inst) = Instance::try_resolve(tcx, def, args) else { return false };
            let bits = modules().hip_families.get(tcx.symbol_name(inst).name).copied().unwrap_or(0);
            self.store_operand(OperandValue::Immediate(cx.const_u64(bits)), dest);
            return true;
        }
        if matches!(name, "gpu_kernel_cpu_entry" | "gpu_kernel_cpu_frame_size" | "gpu_kernel_cpu_group_bytes") {
            let Some(GenericArg::Type(k)) = fn_args.first() else { return false };
            let TyKind::FnDef(def, args) = *k.kind() else { return false };
            let Some(inst) = Instance::try_resolve(tcx, def, args) else { return false };
            if name == "gpu_kernel_cpu_entry" {
                let sym = crate::cpu_kernel::cpu_entry_symbol(tcx, inst);
                let ptr = cx.type_ptr();
                let i32_ty = cx.type_i32();
                let fn_ty = cx.type_func(&[ptr, ptr, i32_ty], i32_ty, false);
                let llfn = cx.declare_raw_fn(&sym, ir::CallConv::C, fn_ty);
                self.store_operand(OperandValue::Immediate(llfn), dest);
            } else {
                let sym_name = tcx.symbol_name(inst).name.to_string();
                let meta = modules().cpu_meta.get(&sym_name).copied().unwrap_or_default();
                let val = if name == "gpu_kernel_cpu_frame_size" { meta.frame_size } else { meta.group_bytes };
                self.store_operand(OperandValue::Immediate(cx.const_u64(val)), dest);
            }
            return true;
        }
        let (ptr, len) = match name {
            "gpu_kernel_module_metal" | "gpu_kernel_module_cuda" | "gpu_kernel_module_hip" | "gpu_kernel_panics" => {
                let (symbol, bytes) = match name {
                    "gpu_kernel_module_metal" => ("__vertex_gpu_module_metal", modules().metallib),
                    "gpu_kernel_module_cuda" => ("__vertex_gpu_module_cuda", modules().ptx),
                    "gpu_kernel_module_hip" => ("__vertex_gpu_module_hip", modules().hip),
                    _ => ("__vertex_gpu_panics", Some(modules().panics)),
                };
                let bytes = bytes.unwrap_or_else(|| Rc::from(&[][..]));
                (module_global(cx, symbol, &bytes), bytes.len() as u64)
            }
            "gpu_kernel_name" | "gpu_kernel_params" => {
                let Some(GenericArg::Type(k)) = fn_args.first() else { return false };
                let TyKind::FnDef(def, args) = *k.kind() else {
                    tcx.dcx().fatal(format!("`{}` is not a `kernel func`", tcx.ty_to_string(*k)));
                };
                let Some(inst) = Instance::try_resolve(tcx, def, args) else { return false };
                if name == "gpu_kernel_name" {
                    let (p, l) = cx.const_bytes_global(tcx.symbol_name(inst).name.as_bytes());
                    (p, l as u64)
                } else {
                    let fn_abi = cx.fn_abi_of_instance(inst);
                    let inputs: Vec<_> = fn_abi.args.iter().map(|a| a.layout.ty).collect();
                    let tuple = cx.layout_of(tcx.mk_tup(&inputs));
                    let mut words: Vec<u64> = Vec::new();
                    for (i, arg) in fn_abi.args.iter().enumerate() {
                        let offset = tuple.fields.offset(i).bytes();
                        let (kind, size) = match (&arg.mode, *arg.layout.ty.kind()) {
                            (PassMode::Ignore, _) => (ParamKind::Nothing, 0),
                            (PassMode::Pair(..), TyKind::Ref(_, inner, m)) => {
                                let elem = match *inner.kind() {
                                    TyKind::Slice(e) => cx.layout_of(e).size.bytes(),
                                    _ => 1,
                                };
                                (if m.is_mut() { ParamKind::MutSlice } else { ParamKind::Slice }, elem)
                            }
                            (PassMode::Direct(_), TyKind::Ref(_, inner, m)) => {
                                (if m.is_mut() { ParamKind::MutRef } else { ParamKind::Ref }, cx.layout_of(inner).size.bytes())
                            }
                            (PassMode::Indirect { .. }, _) => (ParamKind::Indirect, arg.layout.size.bytes()),
                            _ => (ParamKind::Bytes, arg.layout.size.bytes()),
                        };
                        words.extend([kind as u64, offset, size]);
                    }
                    let bytes: Vec<u8> = words.iter().flat_map(|w| w.to_le_bytes()).collect();
                    (cx.const_data_global(&bytes, 8), words.len() as u64)
                }
            }
            _ => return false,
        };
        let len = cx.const_u64(len);
        self.store_operand(OperandValue::Pair(ptr, len), dest);
        true
    }
}
