# Rendre for Mac — Mac-only features

One line each: the feature, and the measured web limit it exceeds.

- Metal intersector (`trace_rt`) — per frame 1.26–1.65× the web's BVH kernel on the same inputs (Dolomite 1.95 vs 2.46 ms at 320×200, 15.35 vs 20.07 at 1280×800), WebGPU has no hardware or driver intersector.
- Lean indexed geometry (`trace_lean`) — Dolomite GPU geometry 470.5 MB vs the web's 737.8 MB (0.64×, −267 MB), process peak 1.37 GB with the structure built in 1M-triangle ranges, first frame 0.76 s after the read vs the web's 8.1 s CPU BVH build alone, per frame 0.97–1.01× the web's BVH kernel (1.28–1.30× on one structure, peak 1.89 GB).
- Batch saves each finished render to a folder chosen at Start, as it lands — the web keeps every finished render as a Blob in the tab until the run ends, then builds one .zip in memory (a queue's whole output resident twice); its ↓ Download all is Show in Finder here.
- Movie frames (Turntable, Film, Batch films) go into the movie as each one renders, nothing held; PNG frames are a folder — the web holds the whole transparent sequence in memory until the zip or movie is built (0.22 B/px/frame estimate: 10 s 1080p at 24 fps ≈ 110 MB, noisy scenes 2×).
- Banded print-size stills (up to 16384 px long edge; 8000 × 4500 renders with +1.26 GB peak) — the web's Render dialog stops at its 4K preset, and rtOfflineRender holds the whole frame at once: accum W·H·16 B in one binding, idBuf W·H·4 B, a W×H rgba8 texture, its readback and a W×H canvas (8000 × 4500: 576 + 144 + 144 + 144 + 144 MB, plus OIDN on the whole frame).
- Many-light AfterImage at full frame — the web keeps a still's per-light layers only while their PNGs total 16 MiB (RT_AI_MAX_BYTES; on a lit floor 5 lights at 1920 × 1080, none at 3840 × 2160, where one light is 22.5 MB and the whole AfterImage is dropped) and its trace holds 4 GiB / (W·H·16) layers (7 at 8000 × 4500); the Mac traces the layers per band and keeps them on disk until the frame is done, embedding all 8 at 3840 × 2160 (70.4 MB, lifetime footprint 1.44 GB) and at 8000 × 4500 (305.6 MB, 2.80 GB), and the retouch window holds them to the GPU's working set (7.45 GB at 8000 × 4500).

- No Lighten imports (the SCENE group goes Import…, Add to scene, Clear scene) — the web's checkbox exists for its cap, min(rt.maxTris 600k–8M, RT_WORK_TRIS 2M), past which it decimates; the Mac has no triangle cap below Metal's working set and no decimator: Dolomite's 4.48M load whole (470.5 MB geometry), a structure past ¼ of the working set builds in 1M-triangle ranges, and orbit holds its frame rate by tracing at reduced resolution while moving.
- The working scene's autosave keeps geometry by reference (the boot object by name, a chosen file by bookmark, a scene Rendre wrote once under its content hash) and journals only the look, 3.4 KB a gesture (append 0.14 ms with fsync, snapshot 2.3 ms, recovery 0.2 ms) — the web's persist snapshot carries the raw geometry up to RT_LOOK_GEOM_MAX_BYTES (160 MB desktop, 45 MB iPad) and past that restores only the look, so the model needs a re-import.

## Where the Mac edition goes further than the web (no performance reason)

- Filigrana stems: a lifted cage's `settings.stems` draws each point's stem (1 viewport point, lineCool at 38%); the web
  r417 draws none, and its Save drops `bodies[].stems` (rtFiliSerialize writes the keys it read).
- The transparent .mov as ProRes 4444 with straight alpha — the web's png-track .mov does not decode on macOS 27 (AVFoundation −12906, so AVFoundation apps cannot open it), a web defect; ProRes is 1.29× the PNGs' size, so no performance case either way.
- USD Crate (binary .usdc / Crate-layer .usdz) — the web reads ASCII layers only; a Crate reader in JS is the work.
- Use Other Computers (Superimpute) — a still also traces on a Windows PC running Rendre's worker, reached over SSH at a remembered address; the web has no way to start or reach a process on another computer (a tab can't open SSH or a raw socket).
