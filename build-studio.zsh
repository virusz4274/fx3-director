#!/bin/zsh
# Full-feature local build. Existing candidate paths are never replaced.
set -eu
ROOT="${0:A:h}"
cd "$ROOT"

usage() {
    print -u2 'Usage: zsh ./build-studio.zsh [--check-updates [--stage-cineremote]]'
}
fail() { print -u2 -- "build-studio.zsh: $*"; exit 1; }

if (( $# )); then
    if [[ "$1" == --check-updates ]] && { (( $# == 1 )) || { (( $# == 2 )) && [[ "$2" == --stage-cineremote ]]; }; }; then
        shift
        [[ -f "$ROOT/tools/camera-updates/check.py" ]] || { print -u2 'Camera update checker is missing.'; exit 2; }
        exec /usr/bin/python3 -B "$ROOT/tools/camera-updates/check.py" "$@"
    fi
    usage
    exit 2
fi

local_dir="$ROOT/.local"
build_dir="$local_dir/build"
requested="${STUDIO_APP_PATH:-$build_dir/FX3 Director.app}"
[[ "$requested" == /* && "$requested" == *.app ]] || fail 'STUDIO_APP_PATH must be an absolute .app path.'
output="${requested:a}"
[[ "$output" == "$requested" && "${output:h}" == "$build_dir" && "${output:t}" != .app ]] || \
    fail 'Choose a canonical .app path directly inside .local/build.'
for directory in "$local_dir" "$build_dir"; do
    [[ ! -L "$directory" ]] || fail "Refusing symlinked build path: $directory"
    [[ ! -e "$directory" || -d "$directory" ]] || fail "Expected a directory: $directory"
done
[[ ! -e "$output" && ! -L "$output" ]] || fail "Output already exists; choose a new STUDIO_APP_PATH or move the stopped candidate aside: $output"

prefix="$local_dir/gphoto"
blackmagic_python="$local_dir/blackmagic/bin/python"
model_dir="$local_dir/models"
for directory in "$local_dir" "$prefix" "$local_dir/blackmagic" "$model_dir"; do
    [[ -d "$directory" && ! -L "$directory" ]] || fail "Missing or symlinked local dependency directory: $directory"
done
[[ -x "$prefix/bin/pkg-config" && -f "$prefix/lib/pkgconfig/libgphoto2.pc" ]] || \
    fail 'The project-local gPhoto installation is missing. See tools/gphoto.'
[[ -x "$blackmagic_python" ]] || fail 'The project-local Blackmagic Python environment is missing.'
[[ -f "$ROOT/tools/gphoto/verify.zsh" ]] || fail 'The offline gPhoto verifier is missing.'

# The installation has absolute final-prefix paths. Keep pkg-config and SwiftPM
# from picking up any host or previous-workspace .pc files or dylib overrides.
export PATH="$prefix/bin:$PATH"
export PKG_CONFIG="$prefix/bin/pkg-config"
export PKG_CONFIG_PATH="$prefix/lib/pkgconfig"
export PKG_CONFIG_LIBDIR="$prefix/lib/pkgconfig"
export PKG_CONFIG_ALLOW_SYSTEM_CFLAGS=1
export PKG_CONFIG_ALLOW_SYSTEM_LIBS=1
unset PKG_CONFIG_SYSROOT_DIR PKG_CONFIG_TOP_BUILD_DIR
unset DYLD_LIBRARY_PATH DYLD_FALLBACK_LIBRARY_PATH DYLD_INSERT_LIBRARIES DYLD_FRAMEWORK_PATH DYLD_FALLBACK_FRAMEWORK_PATH
unset DYLD_ROOT_PATH DYLD_IMAGE_SUFFIX DYLD_VERSIONED_LIBRARY_PATH DYLD_VERSIONED_FRAMEWORK_PATH
unset CAMLIBS IOLIBS LTDL_LIBRARY_PATH
export MACOSX_DEPLOYMENT_TARGET=14.0
export WITH_GPHOTO=1 WITH_GEMMA=1
export BLACKMAGIC_PYTHON="$blackmagic_python"
export STUDIO_GEMMA_MODELS="$model_dir"
export STUDIO_ALLOW_COMPONENT_REMOVAL=0

for package in libgphoto2 libgphoto2_port libusb-1.0; do
    "$prefix/bin/pkg-config" --exists "$package" || fail "Missing project-local pkg-config package: $package"
    [[ "$("$prefix/bin/pkg-config" --variable=prefix "$package")" == "$prefix" ]] || \
        fail "The $package pkg-config prefix is not $prefix. Rebuild it at the final path."
done
expected_gphoto="$("$prefix/bin/pkg-config" --modversion libgphoto2)"
[[ -n "$expected_gphoto" ]] || fail 'Cannot determine the installed libgphoto2 version.'

# These pins mirror Sources/FX3Director/PrompterModels.swift. The models remain
# outside the app; read them in chunks and reject changes during verification.
/usr/bin/python3 -B - "$model_dir" "$ROOT/Sources/FX3Director/PrompterModels.swift" <<'PY'
import hashlib
import os
from pathlib import Path
import stat
import sys

models = Path(sys.argv[1])
try:
    source = Path(sys.argv[2]).read_text(encoding="utf-8")
    pins = (
        ("gemma-4-E2B_q4_0-it.gguf", 3349516256, "fa401b55b07ee70a54c6dae3903c783a6e65064312529ea57175cb5f8dec6634"),
        ("gemma-4-E4B_q4_0-it.gguf", 5154941280, "676c35070db6dbe52f93e9c864ee0fba4eddea94b9c875d9cb10daff453fbaee"),
    )
    for name, size, expected in pins:
        if name not in source or expected not in source:
            raise ValueError("model pins differ from PrompterModels.swift; review the build wrapper")
        path = models / name
        if path.is_symlink():
            raise ValueError(f"model must be a regular file, not a symlink: {path}")
        digest = hashlib.sha256()
        with path.open("rb") as stream:
            before = os.fstat(stream.fileno())
            if not stat.S_ISREG(before.st_mode) or before.st_size != size:
                raise ValueError(f"model has an unexpected type or size: {path}")
            for block in iter(lambda: stream.read(4 * 1024 * 1024), b""):
                digest.update(block)
            after = os.fstat(stream.fileno())
        current = path.stat()
        stamp = lambda item: (item.st_dev, item.st_ino, item.st_size, item.st_mtime_ns)
        if stamp(before) != stamp(after) or stamp(before) != stamp(current) or digest.hexdigest() != expected:
            raise ValueError(f"model changed or failed SHA-256 verification: {path}")
        print(f"Verified model {name}")
except (OSError, ValueError) as error:
    raise SystemExit(f"build-studio.zsh: {error}")
PY

# The gPhoto verifier checks its pinned records, notices, install names, modules
# and a hardware-free catalogue probe. build.sh checks the SDK, local Python
# lock/imports and the reviewed Gemma packaging inputs without creating an app.
/bin/zsh "$ROOT/tools/gphoto/verify.zsh"
/bin/zsh "$ROOT/build.sh" --preflight

# Only after preflight, create a fresh candidate and build it in isolation.
mkdir -p "$build_dir"
[[ -d "$build_dir" && ! -L "$build_dir" && "$(cd "$build_dir" && pwd -P)" == "$build_dir" ]] || \
    fail 'The build directory changed or resolves through a symlink.'
[[ ! -e "$output" && ! -L "$output" ]] || fail "Output appeared during preflight; nothing was replaced: $output"
stage="$(mktemp -d "$build_dir/.fx3-studio.XXXXXXXX")"
[[ "${stage:h}" == "$build_dir" && "${stage:t}" == .fx3-studio.* && -d "$stage" && ! -L "$stage" ]] || \
    fail 'Cannot safely create a candidate directory.'
stage_identity="$(/usr/bin/stat -f '%d:%i' "$stage")"
cleanup() {
    local exit_code=$?
    if [[ -n "$stage" && "${stage:h}" == "$build_dir" && "${stage:t}" == .fx3-studio.* &&
          -d "$build_dir" && ! -L "$build_dir" && "$(cd "$build_dir" 2>/dev/null && pwd -P)" == "$build_dir" &&
          -d "$stage" && ! -L "$stage" && "$(/usr/bin/stat -f '%d:%i' "$stage" 2>/dev/null)" == "$stage_identity" ]]; then
        rm -rf -- "${stage:?}"
    else
        print -u2 -- "Candidate scratch changed or could not be checked; inspect it manually: $stage"
    fi
    return "$exit_code"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
candidate="$stage/FX3 Director.app"
STUDIO_APP_PATH="$candidate" /bin/zsh "$ROOT/build.sh"

# Verify the signed artifact and its actual links, rather than trusting SwiftPM
# cache state or only comparing a library's reported version.
codesign --verify --deep --strict "$candidate"
plist="$candidate/Contents/Info.plist"
plutil -lint "$plist"
/usr/bin/python3 -B - "$plist" "$model_dir" "$blackmagic_python" <<'PY'
from pathlib import Path
import plistlib
import sys

try:
    with Path(sys.argv[1]).open("rb") as stream:
        info = plistlib.load(stream)
    required = {
        "CFBundleExecutable": "FX3Director",
        "CFBundleIdentifier": "com.saadsells.fx3director",
        "CFBundlePackageType": "APPL",
        "StudioGemmaModels": sys.argv[2],
        "StudioBlackmagicPython": sys.argv[3],
    }
    if any(info.get(key) != value for key, value in required.items()):
        raise ValueError("bundle identity or local runtime paths do not match")
    services = info.get("NSBonjourServices")
    if not isinstance(services, list) or "_bmd-cam-control._tcp" not in services:
        raise ValueError("Blackmagic Bonjour service is missing")
except (OSError, ValueError, TypeError, plistlib.InvalidFileException) as error:
    raise SystemExit(f"build-studio.zsh: Invalid candidate Info.plist: {error}")
PY

photo="$candidate/Contents/Helpers/StudioGPhoto"
/usr/bin/python3 -B - "$photo" "$prefix" <<'PY'
from pathlib import Path
import subprocess
import sys

helper, prefix = Path(sys.argv[1]), Path(sys.argv[2])
required = {str(prefix / "lib/libgphoto2.6.dylib"), str(prefix / "lib/libgphoto2_port.12.dylib")}
try:
    output = subprocess.check_output(["/usr/bin/otool", "-L", str(helper)], text=True, stderr=subprocess.STDOUT)
    dependencies = [line.strip().split(" (compatibility version", 1)[0]
                    for line in output.splitlines()[1:] if line.strip()]
    if not required.issubset(dependencies):
        raise ValueError("StudioGPhoto is not linked to both final-prefix libraries")
    for dependency in dependencies:
        if dependency not in required and not dependency.startswith(("/usr/lib/", "/System/Library/")):
            raise ValueError(f"unreviewed StudioGPhoto dependency: {dependency}")
except (OSError, subprocess.SubprocessError, ValueError) as error:
    raise SystemExit(f"build-studio.zsh: gPhoto link verification failed: {error}")
PY
actual_gphoto="$("$photo" --version)"
[[ "$actual_gphoto" == "$expected_gphoto" ]] || fail "StudioGPhoto loaded $actual_gphoto, expected $expected_gphoto."
mcp_expected="$(/usr/bin/python3 -B - "$ROOT/Sources/StudioMCP/MCPServer.swift" <<'PY'
from pathlib import Path
import re
import sys
match = re.search(r'^\s*static let version = "([^"\n]+)"', Path(sys.argv[1]).read_text(), re.M)
if not match:
    raise SystemExit("Cannot determine the StudioMCP source version")
print(match.group(1))
PY
)"
mcp_actual="$("$candidate/Contents/Helpers/StudioMCP" --version)"
[[ "$mcp_actual" == "StudioMCP $mcp_expected" ]] || fail "Unexpected StudioMCP version: $mcp_actual"

for credit in Credits.html ACKNOWLEDGEMENTS.md LICENSE; do
    cmp "$ROOT/$credit" "$candidate/Contents/Resources/$credit"
done
cmp "$prefix/verification/libgphoto2-COPYING" "$candidate/Contents/Resources/libgphoto2-COPYING"
/usr/bin/python3 -B "$ROOT/tools/gphoto/package-notices.py" verify "$candidate/Contents/Resources/GPhoto"
/usr/bin/python3 -B - "$ROOT/Helpers/Gemma/package.py" "$candidate/Contents/Resources/Gemma" <<'PY'
from pathlib import Path
import runpy
import sys
try:
    packages = runpy.run_path(sys.argv[1], run_name="gemma_notices")["PACKAGES"]
    for name, (_, notice, _) in packages.items():
        source = Path("/opt/homebrew/opt") / name / notice
        packaged = Path(sys.argv[2]) / (name + "-LICENSE.txt")
        if not source.stat().st_size or source.read_bytes() != packaged.read_bytes():
            raise ValueError(f"Gemma notice differs: {name}")
except (OSError, ValueError, KeyError) as error:
    raise SystemExit(f"build-studio.zsh: {error}")
PY

frameworks="$candidate/Contents/Frameworks"
gemma_version="$(cd "$frameworks" && env -i DYLD_PRINT_LIBRARIES=1 ../Helpers/StudioGemma --version 2>&1)"
gemma_devices="$(cd "$frameworks" && env -i DYLD_PRINT_LIBRARIES=1 ../Helpers/StudioGemma --list-devices 2>&1)"
[[ "$gemma_version" == *'build 13368, commit 7b923e60a'* && "$gemma_version" != *'/opt/homebrew/'* ]] || \
    fail 'Unexpected Gemma helper build or external library.'
[[ "$gemma_devices" == *'MTL0:'* && "$gemma_devices" == *'libggml-cpu-apple_'* && "$gemma_devices" != *'/opt/homebrew/'* ]] || \
    fail 'The packaged Gemma CPU and Metal backends did not verify.'

phone="$candidate/Contents/Resources/Blackmagic"
/usr/bin/python3 -B - "$ROOT/Helpers/Blackmagic" "$phone" <<'PY'
from pathlib import Path
import sys

source, target = map(Path, sys.argv[1:])
try:
    names = {Path("bridge.py"), Path("requirements-mac.lock"), Path("vendor/cineremote.json")}
    for path in (source / "vendor/cineremote").rglob("*"):
        relative = path.relative_to(source)
        if "__pycache__" in relative.parts:
            continue
        if path.is_symlink():
            raise ValueError(f"unexpected source symlink: {relative}")
        if path.is_file():
            names.add(relative)
    actual = {path.relative_to(target) for path in target.rglob("*") if path.is_file()}
    if actual != names:
        raise ValueError("packaged Blackmagic file set differs from the reviewed source")
    for name in names:
        if (source / name).read_bytes() != (target / name).read_bytes():
            raise ValueError(f"packaged Blackmagic file differs: {name}")
except (OSError, ValueError) as error:
    raise SystemExit(f"build-studio.zsh: {error}")
PY
"$blackmagic_python" -I -B "$phone/bridge.py" --check

# RENAME_EXCL publishes the complete verified app atomically and never replaces
# a path that appeared after the initial check (including an empty directory).
[[ -d "$build_dir" && ! -L "$build_dir" && "$(cd "$build_dir" && pwd -P)" == "$build_dir" &&
   -d "$stage" && ! -L "$stage" && "$(/usr/bin/stat -f '%d:%i' "$stage")" == "$stage_identity" &&
   -d "$candidate" && ! -L "$candidate" ]] || fail 'The candidate path changed before publication.'
/usr/bin/python3 -B - "$candidate" "$output" <<'PY'
import ctypes
import os
import sys

libc = ctypes.CDLL(None, use_errno=True)
try:
    rename = libc.renamex_np
except AttributeError:
    raise SystemExit("build-studio.zsh: Exclusive rename is unavailable; candidate not published.")
rename.argtypes = (ctypes.c_char_p, ctypes.c_char_p, ctypes.c_uint)
rename.restype = ctypes.c_int
if rename(os.fsencode(sys.argv[1]), os.fsencode(sys.argv[2]), 0x00000004):  # RENAME_EXCL
    error = ctypes.get_errno()
    raise SystemExit(f"build-studio.zsh: Candidate not published; output was not replaced: {os.strerror(error)}")
PY
codesign --verify --deep --strict "$output" || fail "Published candidate failed signature verification; it has been left at $output for inspection."
print -- "Verified and staged $output"
print -- "Verified StudioMCP $mcp_expected, libgphoto2 $actual_gphoto, Gemma, Blackmagic Camera and notices."
print 'For camera update requests: zsh ./build-studio.zsh --check-updates'
