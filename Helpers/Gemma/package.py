"""Bundle a reviewed local Apple silicon llama.cpp installation. No network or model weights."""
import argparse
import os
from pathlib import Path
import shutil
import subprocess
import tempfile

# Pin the same ARM64 runtime and plugins used in the prompter replay.
PACKAGES = {
    "llama.cpp": ("1.2.0", "LICENSE", [
        "bin/llama-server", "lib/libllama-server-impl.dylib", "lib/libllama-common.1.dylib",
        "lib/libmtmd.1.dylib", "lib/libllama.1.dylib",
    ]),
    "ggml": ("1.3.0", "LICENSE", [
        "lib/libggml.1.dylib", "lib/libggml-base.1.dylib", "libexec/libggml-metal.so",
        "libexec/libggml-blas.so", "libexec/libggml-cpu-apple_m1.so",
        "libexec/libggml-cpu-apple_m2_m3.so", "libexec/libggml-cpu-apple_m4.so",
    ]),
    "libomp": ("23.1.8", "LICENSE.TXT", ["lib/libomp.dylib"]),
    "openssl@4": ("4.1.1", "LICENSE.txt", ["lib/libssl.4.dylib", "lib/libcrypto.4.dylib"]),
}
HELPER = Path("Helpers/StudioGemma")
LIBS = Path("Frameworks")
NOTICES = Path("Resources/Gemma")


def run(*command, **options):
    return subprocess.check_output(command, text=True, **options)


def relocate(binary, libraries):
    # Make every non-system load explicit, including dlopen'ed ggml backends.
    args = []
    if binary.suffix == ".dylib":
        args += ["-id", "@rpath/" + binary.name]
    if "path @loader_path/../lib " in run("/usr/bin/otool", "-l", binary):
        args += ["-delete_rpath", "@loader_path/../lib"]
    for row in run("/usr/bin/otool", "-L", binary).splitlines()[1:]:
        dep = row.strip().split(" (compatibility")[0]
        name = Path(dep).name
        if name == binary.name or dep.startswith(("/System/Library/", "/usr/lib/")):
            continue
        if name not in libraries:
            raise SystemExit(f"Unreviewed Gemma dependency {dep}")
        base = "@loader_path/../Frameworks/" if binary.name == HELPER.name else "@loader_path/"
        args += ["-change", dep, base + name]
    if args:
        run("/usr/bin/install_name_tool", *args, binary)
    run("/usr/bin/codesign", "--force", "-s", "-", binary)
    run("/usr/bin/codesign", "--verify", "--strict", binary)


def verify(contents):
    helper = contents / HELPER
    environment = {"DYLD_PRINT_LIBRARIES": "1"}
    for option in ["--version", "--list-devices"]:
        check = run(helper, option, env=environment, cwd=contents / LIBS, stderr=subprocess.STDOUT, timeout=20)
        if "/opt/homebrew/" in check:
            raise SystemExit("Packaged Gemma runtime still loads external libraries.")
        if option == "--version" and "build 13368, commit 7b923e60a" not in check:
            raise SystemExit("Unexpected llama.cpp build.")
        if option == "--list-devices" and ("MTL0:" not in check or "libggml-cpu-apple_" not in check):
            raise SystemExit("Packaged Gemma runtime cannot load CPU and Metal backends.")


def package(app, remove):
    target = app.resolve() / "Contents"
    files = {}
    for package_name, (version, notice, paths) in PACKAGES.items():
        root = Path("/opt/homebrew/opt") / package_name
        if not remove and root.resolve().name != version:
            raise SystemExit(f"WITH_GEMMA requires reviewed {package_name} {version} in {root}.")
        files[NOTICES / (package_name + "-LICENSE.txt")] = root / notice
        for path in paths:
            relative = HELPER if path == "bin/llama-server" else LIBS / Path(path).name
            files[relative] = root / path
    if remove:
        for relative in files:
            (target / relative).unlink(missing_ok=True)
        return
    # Validate an independent copy before replacing any code in an existing app.
    with tempfile.TemporaryDirectory(dir=target.parent.parent) as tmp:
        stage = Path(tmp).resolve()
        libraries = {f.name for f in files if f.parent == LIBS}
        for relative, source in files.items():
            out = stage / relative
            out.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(source, out)
            if relative.parent == NOTICES:
                continue
            out.chmod(0o755)
            run("/usr/bin/codesign", "--remove-signature", out)
            if out.name == "libggml.1.dylib":
                # GGML_BACKEND_DIR is compiled into the library with a fixed length.
                # Relocate to the helper's Frameworks working directory. An equal
                # length relative path avoids embedded NULs in plugin file names.
                prefix = bytes(source.resolve().parent.parent / "libexec") + b"\0"
                data = out.read_bytes()
                if data.count(prefix) != 1:
                    raise SystemExit("Unexpected ggml backend directory. Review the runtime before packaging.")
                out.write_bytes(data.replace(prefix, b".".ljust(len(prefix) - 2, b"/") + b".\0"))
            relocate(out, libraries)
        verify(stage)
        for relative in sorted(files, key=lambda item: item == HELPER):
            (target / relative).parent.mkdir(parents=True, exist_ok=True)
            os.replace(stage / relative, target / relative)
        print("Bundled llama.cpp 1.2.0 with CPU and Metal backends.")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("app", type=Path)
    parser.add_argument("--remove", action="store_true")
    options = parser.parse_args()
    package(options.app, options.remove)
