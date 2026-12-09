//! MIR optimization and lowering passes (rustc's `rustc_mir_transform`),
//! providing [`optimized_mir`] and [`coroutine_layout`].

mod add_storage_markers;
mod coroutine;
mod elaborate_drops;
mod simplify;

#[cfg(test)]
mod tests;

use vsc_hir::def::DefKind;
use vsc_middle::mir::{Body, CoroutineLayout};
use vsc_middle::query::Providers;
use vsc_middle::ty::TyCtxt;
use vsc_span::def_id::DefId;
use vsc_trait_selection::ParamEnv;

pub fn provide(providers: &mut Providers) {
    providers.optimized_mir = optimized_mir;
    providers.coroutine_layout = coroutine_layout;
}

/// Checks every coroutine in the root crate for blocking `sync` lock guards
/// held across `.await` points (`lockAcrossAwait` lint).
pub fn check_crate_coroutines(tcx: TyCtxt<'_>) {
    use vsc_span::def_id::CRATE_DEF_ID;

    for (local, info) in tcx.defs.iter_enumerated() {
        if info.kind != DefKind::Coroutine {
            continue;
        }
        let def_id = local.to_def_id();
        let mut root = def_id;
        while let Some(p) = tcx.opt_parent(root) {
            root = p;
        }
        if root != CRATE_DEF_ID.to_def_id() {
            continue;
        }
        if tcx.is_lint_allowed(def_id, vsc_span::sym::lockAcrossAwait) {
            continue;
        }
        let mut body = tcx.mir_built(def_id).clone();
        let param_env = ParamEnv::for_item(tcx, def_id);
        elaborate_drops::run(tcx, &param_env, &mut body);
        coroutine::check_lock_across_await(tcx, def_id, &body);
    }
}

fn coroutine_layout<'tcx>(tcx: TyCtxt<'tcx>, def_id: DefId) -> CoroutineLayout<'tcx> {
    if tcx.def_kind(def_id) != DefKind::Coroutine {
        return CoroutineLayout::default();
    }
    let mut body = tcx.mir_built(def_id).clone();
    let param_env = ParamEnv::for_item(tcx, def_id);
    elaborate_drops::run(tcx, &param_env, &mut body);
    coroutine::compute_layout(tcx, def_id, &body)
}

fn optimized_mir<'tcx>(tcx: TyCtxt<'tcx>, def_id: DefId) -> Body<'tcx> {
    let mut body = tcx.mir_built(def_id).clone();
    let param_env = ParamEnv::for_item(tcx, def_id);

    elaborate_drops::run(tcx, &param_env, &mut body);
    if tcx.def_kind(def_id) == DefKind::Coroutine {
        coroutine::transform(tcx, def_id, &mut body);
    }
    add_storage_markers::run(&mut body);
    simplify::remove_redundant_copies(&mut body);
    simplify::simplify_cfg(&mut body);

    body
}
