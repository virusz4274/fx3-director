#!/bin/zsh
# Native build by default. Set STUDIO_APP_PATH to an absolute output path.
# Existing stopped bundles are kept as a sibling rollback copy; see CONTRIBUTING.md.
set -eu
ROOT="${0:A:h}"
cd "$ROOT"

fail() { print -u2 -- "build.sh: $*"; exit 1; }

preflight_only=0
if (( $# == 1 )) && [[ "$1" == --preflight ]]; then
    preflight_only=1
elif (( $# )); then
    print -u2 'Usage: zsh ./build.sh [--preflight]'
    exit 2
fi

with_gphoto="${WITH_GPHOTO:-0}"
with_gemma="${WITH_GEMMA:-0}"
allow_removal="${STUDIO_ALLOW_COMPONENT_REMOVAL:-0}"
blackmagic_python="${BLACKMAGIC_PYTHON:-}"
model_dir="${STUDIO_GEMMA_MODELS:-}"
for value in "$with_gphoto" "$with_gemma" "$allow_removal"; do
    [[ "$value" == 0 || "$value" == 1 ]] || fail 'WITH_GPHOTO, WITH_GEMMA and STUDIO_ALLOW_COMPONENT_REMOVAL must be 0 or 1.'
done
[[ -z "$model_dir" || "$model_dir" == /* ]] || fail 'Set STUDIO_GEMMA_MODELS to an absolute model directory.'

# Refuse to discard optional providers or follow symlinks inside an existing
# output. A malformed plist is not enough evidence that the bundle is native-only.
inspect_existing() {
    /usr/bin/python3 -B - "$1" "$with_gphoto" "$with_gemma" "$blackmagic_python" "$model_dir" "$allow_removal" <<'PY'
import os
from pathlib import Path
import plistlib
import sys

app = Path(sys.argv[1])
gphoto, gemma, python, models, allow = sys.argv[2:]

def die(message):
    raise SystemExit("build.sh: " + message)

def walk_error(error):
    raise error

try:
    for root, directories, files in os.walk(app, followlinks=False, onerror=walk_error):
        for name in directories + files:
            if (Path(root) / name).is_symlink():
                die("Existing output contains a symlink; move it aside manually after stopping it.")
    with (app / "Contents/Info.plist").open("rb") as handle:
        plist = plistlib.load(handle)
    if not isinstance(plist, dict):
        raise ValueError("plist is not a dictionary")
except (OSError, ValueError, plistlib.InvalidFileException) as error:
    die(f"Cannot safely inspect the existing bundle: {error}")

contents = app / "Contents"
removed = []
if gphoto != "1" and any((contents / path).exists() for path in (
    "Helpers/StudioGPhoto", "Resources/libgphoto2-COPYING", "Resources/GPhoto"
)):
    removed.append("gPhoto")
frameworks = contents / "Frameworks"
gemma_files = any((contents / path).exists() for path in (
    "Helpers/StudioGemma", "Resources/Gemma"
)) or (frameworks.is_dir() and any(frameworks.glob("libggml*")))
if gemma != "1" and (gemma_files or "StudioGemmaModels" in plist):
    removed.append("Gemma")
elif not models and "StudioGemmaModels" in plist:
    removed.append("Gemma model location")
if not python and ((contents / "Resources/Blackmagic").exists() or "StudioBlackmagicPython" in plist):
    removed.append("Blackmagic Camera")
if removed and allow != "1":
    die("This build would omit existing " + ", ".join(removed) +
        ". Set STUDIO_ALLOW_COMPONENT_REMOVAL=1 only if that is intended.")
PY
}

# ps checks executable paths and helper arguments; lsof also catches open bundle
# files. Do not print process command lines, which may contain private data.
require_idle() {
    /usr/bin/python3 -B - "$1" <<'PY'
import os
from pathlib import Path
import subprocess
import sys

app = str(Path(sys.argv[1]).resolve())

def die(message):
    raise SystemExit("build.sh: " + message)

def listing(column):
    try:
        result = subprocess.run(["/bin/ps", "-axww", "-o", "pid=", "-o", column + "="],
                                check=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    except (OSError, subprocess.SubprocessError) as error:
        die(f"Cannot check running processes: {error}")
    if not result.stdout.strip() or result.stderr.strip():
        die("Cannot reliably check running processes; leave the bundle untouched.")
    return result.stdout.splitlines()

for row in listing("comm"):
    fields = row.strip().split(None, 1)
    if len(fields) != 2 or not fields[0].isdigit():
        die("Unexpected process-list format; leave the bundle untouched.")
    executable = fields[1]
    if executable.startswith("/") and os.path.realpath(executable).startswith(app + os.sep):
        die(f"A process is using this bundle (PID {fields[0]}). Stop it and its helpers first.")
for row in listing("command"):
    fields = row.strip().split(None, 1)
    if len(fields) != 2 or not fields[0].isdigit():
        die("Unexpected process-list format; leave the bundle untouched.")
    if app + os.sep in fields[1]:
        die(f"A process references this bundle (PID {fields[0]}). Stop it and its helpers first.")
try:
    result = subprocess.run(["/usr/sbin/lsof", "-nP", "-t", "+D", app],
                            stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
except OSError as error:
    die(f"Cannot check open bundle files: {error}")
if result.stdout.strip():
    die("A process has files open in this bundle. Stop it and its helpers first.")
# lsof returns 1 when no matching files are open.
if result.returncode not in (0, 1) or result.stderr.strip():
    die("Cannot reliably check open bundle files; leave the bundle untouched.")
PY
}

# macOS's exclusive rename prevents a race from replacing a newly appeared
# destination. Moving a whole signed bundle does not change its seal.
rename_exclusive() {
    /usr/bin/python3 -B - "$1" "$2" <<'PY'
import ctypes
import os
import sys

libc = ctypes.CDLL(None, use_errno=True)
try:
    rename = libc.renamex_np
except AttributeError:
    raise SystemExit("build.sh: Exclusive rename is unavailable; no output was replaced.")
rename.argtypes = (ctypes.c_char_p, ctypes.c_char_p, ctypes.c_uint)
rename.restype = ctypes.c_int
if rename(os.fsencode(sys.argv[1]), os.fsencode(sys.argv[2]), 0x00000004):  # RENAME_EXCL
    error = ctypes.get_errno()
    raise SystemExit(f"build.sh: Cannot publish without replacing an existing path: {os.strerror(error)}")
PY
}

app=''
parent=''
had_existing=0
old_identity=''
if (( ! preflight_only )); then
    requested="${STUDIO_APP_PATH:-$ROOT/FX3 Director.app}"
    [[ "$requested" == /* && "$requested" == *.app ]] || fail 'STUDIO_APP_PATH must be an absolute .app path.'
    app="${requested:a}"
    [[ "$app" == "$requested" && "${app:t}" != .app ]] || fail 'Use a canonical absolute .app path without . or .. components.'
    parent="${app:h}"
    [[ -d "$parent" && ! -L "$parent" ]] || fail 'The output parent must already be a real directory, not a symlink.'
    physical_parent="$(cd "$parent" && pwd -P)"
    [[ "$physical_parent" == "$parent" ]] || fail 'The output path must not pass through a symlink.'
    [[ ! -L "$app" ]] || fail 'The output bundle must not be a symlink.'
    if [[ -e "$app" ]]; then
        [[ -d "$app" ]] || fail 'The existing output is not a directory.'
        had_existing=1
        inspect_existing "$app"
        require_idle "$app"
        old_identity="$(/usr/bin/stat -f '%d:%i' "$app")"
    fi
fi

phone_modules=(
    bridge.py requirements-mac.lock vendor/cineremote.json
    vendor/cineremote/LICENSE vendor/cineremote/__init__.py
    vendor/cineremote/proto_msgs.py vendor/cineremote/rtc_compat.py
    vendor/cineremote/session.py vendor/cineremote/signaling.py
    vendor/cineremote/proto/camera_control.proto vendor/cineremote/proto/common.proto
    vendor/cineremote/proto/main_messages.proto vendor/cineremote/proto/media_sync.proto
    vendor/cineremote/proto/settings.proto vendor/cineremote/proto/schema.pb
)

# Check all selected dependencies before creating or modifying any app bundle.
for tool in swift xcrun codesign plutil; do
    command -v "$tool" >/dev/null || fail "Missing required tool: $tool"
done
for source in Credits.html LICENSE ACKNOWLEDGEMENTS.md; do
    [[ -s "$source" ]] || fail "Missing required build input: $source"
done
sdk="$(xcrun --sdk macosx --show-sdk-version)"
sdk_path="$(xcrun --sdk macosx --show-sdk-path)"
[[ -n "$sdk" && -d "$sdk_path" ]] || fail 'A usable macOS SDK is required.'

copying=''
project_gphoto=0
if [[ "$with_gphoto" == 1 ]]; then
    command -v pkg-config >/dev/null || fail 'The camera helper requires pkg-config. See docs/GPHOTO.md.'
    pkg-config --exists libgphoto2 || fail 'The camera helper requires libgphoto2. See docs/GPHOTO.md.'
    gphoto_prefix="$(pkg-config --variable=prefix libgphoto2)"
    [[ -z "$gphoto_prefix" ]] || copying="$gphoto_prefix/share/doc/libgphoto2/COPYING"
    if [[ "$gphoto_prefix" == "$ROOT/.local/gphoto" ]] || \
       { [[ "$gphoto_prefix" == /* ]] && [[ "${gphoto_prefix:A}" == "$ROOT/.local/gphoto" ]]; }; then
        project_gphoto=1
        [[ -f tools/gphoto/package-notices.py ]] || fail 'The project-local gPhoto notice packager is missing.'
        /usr/bin/python3 -B tools/gphoto/package-notices.py check
        [[ -s "$copying" ]] || fail "The libgphoto2 licence notice is missing: $copying"
    elif [[ -z "$copying" || ! -s "$copying" ]]; then
        # Generic installations do not all provide this path. Preserve the
        # ordinary optional build while making the missing notice explicit.
        print -u2 'Warning: this libgphoto2 installation did not provide a COPYING file; review its notices before distribution.'
        copying=''
    fi
fi
if [[ -n "$blackmagic_python" ]]; then
    [[ "$blackmagic_python" == /* && -x "$blackmagic_python" ]] || fail 'BLACKMAGIC_PYTHON must be the absolute path of the prepared interpreter.'
    for module in "${phone_modules[@]}"; do
        [[ -s "Helpers/Blackmagic/$module" ]] || fail "Missing Blackmagic build input: $module"
    done
    "$blackmagic_python" -I -B Helpers/Blackmagic/bridge.py --check
fi
if [[ "$with_gemma" == 1 ]]; then
    for tool in otool install_name_tool; do
        command -v "$tool" >/dev/null || fail "Missing required Gemma tool: $tool"
    done
    [[ -f Helpers/Gemma/package.py ]] || fail 'Missing Gemma packaging script.'
    /usr/bin/python3 -B - <<'PY'
import os
from pathlib import Path
import runpy

packages = runpy.run_path("Helpers/Gemma/package.py", run_name="gemma_preflight")["PACKAGES"]
for name, (version, notice, paths) in packages.items():
    root = Path("/opt/homebrew/opt") / name
    try:
        if root.resolve(strict=True).name != version:
            raise ValueError(f"expected version {version}")
        for relative in [notice, *paths]:
            source = root / relative
            if not source.is_file() or not os.access(source, os.R_OK) or not source.stat().st_size:
                raise ValueError(f"missing or unreadable {source}")
        if name == "llama.cpp" and not os.access(root / "bin/llama-server", os.X_OK):
            raise ValueError("llama-server is not executable")
    except (OSError, ValueError) as error:
        raise SystemExit(f"build.sh: WITH_GEMMA requires reviewed {name} {version}: {error}")
PY
fi
if (( preflight_only )); then
    print 'Build dependencies are ready.'
    exit 0
fi

# All temporary build products are private to this invocation. In particular,
# neither SwiftPM package can reuse a cache linked to an old workspace prefix.
work="$(mktemp -d "$parent/.fx3-build.XXXXXXXX")"
[[ "${work:h}" == "$parent" && "${work:t}" == .fx3-build.* && -d "$work" && ! -L "$work" ]] || fail 'Cannot safely create a build scratch directory.'
work_identity="$(/usr/bin/stat -f '%d:%i' "$work")"
backup_dir=''
backup_app=''
restore_pending=0
cleanup() {
    local exit_code=$?
    if [[ "$restore_pending" == 1 ]]; then
        if [[ -d "$parent" && ! -L "$parent" && "$(cd "$parent" 2>/dev/null && pwd -P)" == "$parent" &&
              -d "$backup_app" && ! -L "$backup_app" && "$(/usr/bin/stat -f '%d:%i' "$backup_app" 2>/dev/null)" == "$old_identity" ]] &&
           rename_exclusive "$backup_app" "$app"; then
            rmdir -- "$backup_dir" 2>/dev/null || true
        else
            print -u2 -- "The previous bundle remains at $backup_app; restore it manually after checking the output path."
        fi
    fi
    if [[ -n "$work" && "${work:h}" == "$parent" && "${work:t}" == .fx3-build.* &&
          -d "$parent" && ! -L "$parent" && "$(cd "$parent" 2>/dev/null && pwd -P)" == "$parent" &&
          -d "$work" && ! -L "$work" && "$(/usr/bin/stat -f '%d:%i' "$work" 2>/dev/null)" == "$work_identity" ]]; then
        rm -rf -- "${work:?}"
    else
        print -u2 -- "Build scratch changed or could not be checked; inspect it manually: $work"
    fi
    return "$exit_code"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
candidate="$work/${app:t}"

main_args=(--scratch-path "$work/swiftpm-main" -c release --sdk "$sdk_path"
    -Xlinker -platform_version -Xlinker macos -Xlinker 14.0 -Xlinker "$sdk")
swift build "${main_args[@]}"
main_bin="$(swift build "${main_args[@]}" --show-bin-path)"
[[ -x "$main_bin/FX3Director" && -x "$main_bin/StudioMCP" ]] || fail 'Swift did not produce both app executables.'
if [[ "$with_gphoto" == 1 ]]; then
    photo_args=(--package-path "$ROOT/Helpers/GPhoto" --scratch-path "$work/swiftpm-gphoto" -c release)
    swift build "${photo_args[@]}"
    photo_bin="$(swift build "${photo_args[@]}" --show-bin-path)"
    helper="$photo_bin/StudioGPhoto"
    [[ -x "$helper" ]] || fail 'Swift did not produce StudioGPhoto.'
    actual="$("$helper" --version)"
    expected="$(pkg-config --modversion libgphoto2)"
    [[ "$actual" == "$expected" ]] || fail "StudioGPhoto loaded $actual, expected $expected."
fi

mkdir -p "$candidate/Contents/MacOS" "$candidate/Contents/Resources" "$candidate/Contents/Helpers"
if [[ "$with_gemma" == 1 ]]; then
    /usr/bin/python3 -B Helpers/Gemma/package.py "$candidate"
fi
if [[ "$with_gphoto" == 1 ]]; then
    cp "$helper" "$candidate/Contents/Helpers/StudioGPhoto"
    codesign --force -s - "$candidate/Contents/Helpers/StudioGPhoto"
    if [[ -n "$copying" ]]; then
        cp "$copying" "$candidate/Contents/Resources/libgphoto2-COPYING"
    fi
    if [[ "$project_gphoto" == 1 ]]; then
        /usr/bin/python3 -B tools/gphoto/package-notices.py copy "$candidate/Contents/Resources/GPhoto"
    fi
fi
cp "$main_bin/StudioMCP" "$candidate/Contents/Helpers/StudioMCP"
codesign --force -s - "$candidate/Contents/Helpers/StudioMCP"
"$candidate/Contents/Helpers/StudioMCP" --version
cp Credits.html LICENSE ACKNOWLEDGEMENTS.md "$candidate/Contents/Resources/"
cp "$main_bin/FX3Director" "$candidate/Contents/MacOS/FX3Director"
cat > "$candidate/Contents/Info.plist" <<'P'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>FX3Director</string>
<key>CFBundleIdentifier</key><string>com.saadsells.fx3director</string>
<key>CFBundleName</key><string>FX3 Director</string>
<key>NSHumanReadableCopyright</key><string>Copyright © 2026 Saad Sells</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>0.1.0</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>NSLocalNetworkUsageDescription</key><string>Show your prompter in a local browser when you choose Browser, and read and adjust WLED controllers you select.</string>
<key>NSBluetoothAlwaysUsageDescription</key><string>Find and connect to LEDLYD lights you select. Adjust brightness, white temperature and supported colours live.</string>
<key>NSCameraUsageDescription</key><string>Connect to your camera to read settings and show the live picture.</string>
<key>NSMicrophoneUsageDescription</key><string>Test your prompter microphone, follow your voice while reading or talk to the Director. Audio is processed on this Mac.</string>
<key>NSSpeechRecognitionUsageDescription</key><string>Follow your script as you speak or recognise Director commands on this Mac.</string>
<key>NSAppTransportSecurity</key><dict><key>NSAllowsLocalNetworking</key><true/></dict>
<key>NSHighResolutionCapable</key><true/>
</dict></plist>
P
plist="$candidate/Contents/Info.plist"
if [[ -n "$model_dir" ]]; then
    plutil -insert StudioGemmaModels -string "$model_dir" "$plist"
fi
if [[ -n "$blackmagic_python" ]]; then
    phone="$candidate/Contents/Resources/Blackmagic"
    for module in "${phone_modules[@]}"; do
        mkdir -p "$phone/${module:h}"
        cp "Helpers/Blackmagic/$module" "$phone/$module"
    done
    plutil -insert StudioBlackmagicPython -string "$blackmagic_python" "$plist"
    plutil -insert NSBonjourServices -json '["_bmd-cam-control._tcp"]' "$plist"
    plutil -replace NSLocalNetworkUsageDescription -string 'Show the prompter in a local browser when selected, connect to Blackmagic Camera phones and adjust WLED controllers.' "$plist"
fi
plutil -lint "$plist"
codesign --force -s - "$candidate"
codesign --verify --deep --strict "$candidate"

# Recheck immediately before publication. Existing output is retained as a
# rollback, and a concurrently created destination is never replaced.
[[ "$(cd "$parent" && pwd -P)" == "$parent" && ! -L "$app" ]] || fail 'Output path changed while building.'
if (( had_existing )); then
    [[ -d "$app" && "$(/usr/bin/stat -f '%d:%i' "$app")" == "$old_identity" ]] || fail 'Existing output changed while building.'
    inspect_existing "$app"
    require_idle "$app"
    backup_dir="$(mktemp -d "$parent/.fx3-previous.XXXXXXXX")"
    [[ "${backup_dir:h}" == "$parent" && "${backup_dir:t}" == .fx3-previous.* && -d "$backup_dir" && ! -L "$backup_dir" ]] || fail 'Cannot safely create a rollback directory.'
    backup_app="$backup_dir/${app:t}"
    print -- "Keeping the previous bundle at $backup_app"
    [[ "$(cd "$parent" && pwd -P)" == "$parent" && ! -L "$app" &&
       "$(/usr/bin/stat -f '%d:%i' "$app")" == "$old_identity" ]] || fail 'Existing output changed before rollback.'
    if ! rename_exclusive "$app" "$backup_app"; then
        rmdir -- "$backup_dir" 2>/dev/null || true
        fail 'Could not preserve the previous bundle.'
    fi
    restore_pending=1
fi
rename_exclusive "$candidate" "$app" || fail 'The candidate was not published.'
restore_pending=0
print -- "Built $app"
