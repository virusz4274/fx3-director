# Project-local gPhoto build

These tools build the reviewed USB camera libraries into `.local/gphoto` and
keep source archives, extracted sources, logs and temporary checks in
`.local/gphoto-build`. They do not use Homebrew, modify the previous workspace,
download updates, enumerate USB devices or open a camera. The recipe is
repeatable from the pinned inputs; it does not claim bit-for-bit identical
binaries across Apple toolchain or SDK versions.

## Prerequisites and inputs

Use Apple Silicon macOS with the Apple Command Line Tools, the macOS SDK
(including its libxml2 headers), `/usr/bin/python3` 3.9 or newer, `zsh`,
`make` and `tar`. The target is arm64 with a macOS 14.0 deployment target.
The build recipe currently rejects whitespace in the canonical repository and
SDK paths: an isolated pkgconf 3.0.11 build with spaces in its prefix failed
when generated Makefile paths split into separate compiler arguments. The
verifier does not reject whitespace and tests both raw and escaped pkg-config
flags, but a real spaced-prefix installation or downstream build has not been
qualified.

Place these exact, previously reviewed release archives together in a directory.
The source URLs and original metadata are also recorded in
[`sources.json`](sources.json). The prior review matched these SHA-256 pins
against stable formula metadata; this offline build does not check for newer
versions or establish that an update is available.

| Archive | SHA-256 |
| --- | --- |
| [pkgconf-3.0.11.tar.xz](https://distfiles.ariadne.space/pkgconf/pkgconf-3.0.11.tar.xz) | `d0cd841bc8e55b9da888106c00dc256d05b7d1d8e5a46f4be4eb4c5125bd2dc4` |
| [libtool-2.6.2.tar.xz](https://ftpmirror.gnu.org/libtool/libtool-2.6.2.tar.xz) | `2ef1067c16c97db930fd740cc9bc3d3ba9a583804ae5ac42cc3e8719e49e191e` |
| [libusb-1.0.30.tar.bz2](https://github.com/libusb/libusb/releases/download/v1.0.30/libusb-1.0.30.tar.bz2) | `fea36f34f9156400209595e300840767ab1a385ede1dc7ee893015aea9c6dbaf` |
| [libgphoto2-2.5.34.tar.bz2](https://downloads.sourceforge.net/project/gphoto/libgphoto/2.5.34/libgphoto2-2.5.34.tar.bz2) | `5df9e774eb4ab6087a193afff84dcafe9f666e3443fe29e73e6779f659ff7f28` |

The archives are checked before copying and again in the local cache. Only the
four archive files are copied; an extracted source tree is never reused. If an
input is missing or has a different hash, the build stops. Obtain or review the
exact pinned archive independently; do not substitute a newer release.

## Build and verify

From the repository root, with no existing `.local/gphoto` prefix:

```zsh
zsh tools/gphoto/build.zsh --archives /path/to/reviewed-archive-directory
zsh tools/gphoto/verify.zsh --require-archives
/usr/bin/python3 -B -m unittest discover -s tools/gphoto -p 'test_*.py'
```

After the archives have been seeded, `zsh tools/gphoto/build.zsh` uses the
cached copies. `--jobs N` selects 1–32 parallel make jobs (default 4). The
build runs with a clean environment and uses the final absolute prefix from
the outset. It leaves per-package logs and fresh extracted source copies in a
uniquely named `build-*` directory in the cache.

The build **refuses to overwrite an existing prefix**. Before rebuilding, stop
any app or helper that depends on it and deliberately move the existing prefix
to a safe, nonexisting backup location. A backup contains absolute paths for
the original prefix and is usable only after being restored there. A failed
build leaves its partial prefix and logs in place for diagnosis; it will not be
silently treated as complete or overwritten by the next run. Keep the previous
installation until the replacement has passed verification.

`verify.zsh` checks the recorded source metadata, installed notice hashes,
pkg-config versions and paths, the exact module baseline, symlinks, compiled-in
search paths, and all installed Mach-O architectures, deployment targets,
IDs, dependencies and RPATHs. It compiles a temporary probe under the build
cache, loads the USB and PTP module interfaces and reads the driver catalogue;
it does **not** enumerate ports or open devices. It does not change the prefix.
Without `--require-archives`, it still verifies every archive present and all
installed notice hashes, but reports absent archives instead of claiming their
hashes were checked. The verification requires write access only to its unique,
short-lived scratch directory under `.local/gphoto-build`.

The selected libgphoto2 configuration uses the standard camera drivers except
DocuPen and Lumix, plus the `disk`, `ptpip` and USB 1.0 port modules. Serial,
old libusb, external libjpeg, EXIF, GD, TIFF, curl and translations are disabled;
libxml2 comes from the macOS SDK/system. The `ax203` driver still includes its
own TinyJPEG and IJG-derived code. The baseline includes PTP2. This is an
offline software check, **not** physical-camera qualification.

## Paths, credits and distribution

The installation includes `bin/pkg-config`, `lib/pkgconfig`, the gPhoto and
port dylibs, and `lib/libgphoto2/2.5.34` and
`lib/libgphoto2_port/0.12.2` module directories. Their Mach-O IDs and default
module paths are absolute. Moving the repository or prefix requires rebuilding
the libraries and dependent helper; copying this folder is not relocation.

The gPhoto project and contributors provide libgphoto2. The source record and
upstream notices are installed under `.local/gphoto/verification`; AUTHORS
files are under `share/doc/libgphoto2` and `share/doc/libgphoto2_port`. The
recorded packages include pkgconf (ISC), GNU libtool (GPL) and libltdl
(LGPL with a source-header exception), libusb (LGPL), and libgphoto2 and its
modules (several licenses). In particular, the standard `dimagev` module has
GPL-2-or-later source headers; its GPL text and the port library's Library GPL
text are preserved separately alongside the general libgphoto2 notice. Retain
the archive-exact TinyJPEG, IJG-derived `jidctflt.c`, their upstream AX203
compression README, Pentax `js0n.c` and pkgconf AUTHORS files in `verification`
too. The IJG header asks executable
documentation to state: "this software is based in part on the work of the
Independent JPEG Group". The js0n header states "public domain or MIT license";
retain that wording. Keep the pinned archives and review each included
component's notices and source obligations before distributing anything. This
local external-prefix build is not a self-contained distributable app;
packaging, signing, clean-Mac testing and license compliance require separate
work.
