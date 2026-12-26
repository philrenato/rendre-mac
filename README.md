# Rendre for Mac

The Mac edition of Rendre, a path-traced product renderer. Swift, AppKit and Metal; it renders the same picture as the
web edition ([renato.design/rendre](https://renato.design/rendre)) and adds what a Mac has room for: large imports,
print-size stills, many-light AfterImage at full frame, hardware ray tracing on Apple silicon. See [MAC_ONLY.md](MAC_ONLY.md).

## Requirements

- macOS 14 or later, Apple silicon or Intel
- Swift 6 toolchain (Xcode 16 or the Command Line Tools)
- `cmake`, `git`, `curl`
- about 10 GB of free disk; OpenCascade is a long first build

## Build

Apple silicon:

```sh
scripts/build_vendor_slices.sh    # openNURBS and OpenCascade (arm64)
scripts/fetch_oidn.sh             # Open Image Denoise, checksum-pinned
scripts/build_universal.sh        # puts the libraries where Package.swift links them
scripts/make_app.sh               # builds build/Rendre.app, ad-hoc signed
```

Intel (x86_64 only, nothing is cross-built):

```sh
ARCHS=x86_64 scripts/build_vendor_slices.sh
scripts/fetch_oidn.sh x86_64
ARCHS=x86_64 scripts/build_universal.sh
ARCHS=x86_64 scripts/make_app.sh
```

`ARCHS` defaults to the architecture of the Mac you run on, so on an Intel Mac the variable can be left out.
`ARCHS="arm64 x86_64"` (or `UNIVERSAL=1` for `make_app.sh`) builds both and joins them with `lipo`.

A downloaded copy of the app may need `xattr -cr build/Rendre.app` before it opens. The app carries no update feed;
`RENDRE_UPDATE_FEED=1 scripts/make_app.sh` adds one (see the header of the script).

`assets/` holds what the app bundles besides code: the boot object, the environments, the wordmark font, the icon master
and `VERSION`, the web build the app matches. Two sample scenes (a torch and a light meter) are not included; the app
leaves their entries out.

## Intel check

`scripts/make_check_app.sh` builds a small app that times the Metal kernels, renders fixed scenes, runs the denoiser and
reads a .3dm and a STEP file, then writes one report zip. `tools/intel_check_report.py REPORT.zip` turns that zip into a
pass/fail summary against `tools/intel_check_reference.zip`, a run on an Apple-silicon Mac.

## Licence

MIT, see [LICENSE](LICENSE); third-party components and their licences are in [NOTICES.txt](NOTICES.txt). This is
research software, offered as is, with no warranty and no support ([DISCLAIMER.txt](DISCLAIMER.txt)).
