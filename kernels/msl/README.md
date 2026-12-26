# kernels/msl — naga-translated MSL 3.0, generated; do not edit

Each file is regenerated from kernels/web/ (run from the repo root); gate `msl` fails if any differs from a fresh translation.

- aov_mix.metal — `tools/wgsl2msl.sh kernels/web/aov_mix.wgsl kernels/msl/aov_mix.metal` (entry `main` is `main_`)
- cmf_test.metal — `tools/wgsl2msl.sh kernels/web/cmf_test.wgsl kernels/msl/cmf_test.metal`
- present, present_ca, present_alpha, present_alpha_ca, present_matte — `scripts/make_present.sh`
- sdf_probe.metal — `tools/wgsl2msl.sh kernels/web/sdf_probe.wgsl kernels/msl/sdf_probe.metal`
- trace.metal — `tools/wgsl2msl.sh kernels/web/trace.wgsl kernels/msl/trace.metal`
- trace_photo, present_photo (and kernels/native/trace_photo_rt, trace_photo_lean) — `python3 scripts/make_photo.py`; gate `photo` checks them
