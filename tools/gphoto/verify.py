#!/usr/bin/env python3
"""Check the local gPhoto installation offline, without enumerating devices."""

import argparse
import hashlib
import json
import os
import platform
import re
import shlex
import shutil
import subprocess
import sys
import tarfile
import tempfile
from pathlib import Path

import common

PC_VERSIONS = {
    "libpkgconf": "3.0.11",
    "libusb-1.0": "1.0.30",
    "libgphoto2": "2.5.34",
    "libgphoto2_port": "0.12.2",
}
CAMLIBDIR = "lib/libgphoto2/2.5.34"
IOLIBDIR = "lib/libgphoto2_port/0.12.2"
MACHO_MAGICS = {
    b"\xce\xfa\xed\xfe", b"\xcf\xfa\xed\xfe", b"\xfe\xed\xfa\xce", b"\xfe\xed\xfa\xcf",
    b"\xca\xfe\xba\xbe", b"\xbe\xba\xfe\xca", b"\xca\xfe\xba\xbf", b"\xbf\xba\xfe\xca",
}
STALE_MARKERS = (b"/Studio-Mac/", b"/fx3-director-local/")


def command(args, env, cwd=None):
    try:
        return subprocess.check_output(args, env=env, cwd=cwd, text=True,
                                       stderr=subprocess.STDOUT).strip()
    except (OSError, subprocess.CalledProcessError) as exc:
        output = getattr(exc, "output", "") or ""
        raise common.CheckError(f"Command failed: {' '.join(map(str, args))}\n{output}") from exc


def verify_sources_and_notices(records, require_archives):
    installed_record = common.PREFIX / "verification/sources.json"
    if not installed_record.is_file() or installed_record.read_bytes() != common.SOURCES.read_bytes():
        raise common.CheckError("Installed source record differs from the reviewed pinned record")
    present = {}
    missing = []
    for name, record in records.items():
        archive = common.ARCHIVES / record["filename"]
        if archive.is_symlink():
            raise common.CheckError(f"Refusing archive cache symlink: {archive}")
        if archive.exists():
            common.check_archive(archive, record["checksum"])
            present[name] = archive
        else:
            missing.append(record["filename"])
    if missing and require_archives:
        raise common.CheckError("Missing pinned archives: " + ", ".join(missing))
    if missing:
        print("Archive hashes not checked for absent cache files: " + ", ".join(missing))
    print(f"Verified {len(present)} cached source archive SHA-256 hashes")

    for name, member, checksum, copies in common.NOTICES:
        for relative in copies:
            notice = common.PREFIX / relative
            if not notice.is_file() or common.sha256(notice) != checksum:
                raise common.CheckError(f"Missing or altered pinned notice/attribution: {notice}")
        if name in present:
            try:
                with tarfile.open(present[name], "r:*") as archive:
                    entry = archive.getmember(member)
                    stream = archive.extractfile(entry) if entry.isfile() else None
                    if stream is None or hashlib.sha256(stream.read()).hexdigest() != checksum:
                        raise common.CheckError(f"Notice does not match pinned archive: {member}")
            except (OSError, tarfile.TarError, KeyError) as exc:
                raise common.CheckError(f"Cannot inspect pinned notice {member}: {exc}") from exc
    print(f"Verified {len(common.NOTICES)} pinned notice/attribution sources and installed copies")


def check_symlinks_and_collect_files():
    prefix = common.PREFIX.resolve(strict=True)
    files = []
    links = 0
    for directory, dirnames, filenames in os.walk(prefix, followlinks=False):
        for name in dirnames + filenames:
            path = Path(directory) / name
            if path.is_symlink():
                links += 1
                try:
                    target = path.resolve(strict=True)
                    target.relative_to(prefix)
                except (OSError, ValueError, RuntimeError) as exc:
                    raise common.CheckError(f"Dangling or outside-prefix symlink: {path}") from exc
            elif path.is_file():
                files.append(path)
    print(f"Verified {links} installed symlinks resolve within the final prefix")
    return sorted(files)


def check_pc_file(path, expected_prefix, expected_version):
    try:
        lines = path.read_text(encoding="utf-8").splitlines()
    except (OSError, UnicodeError) as exc:
        raise common.CheckError(f"Cannot read pkg-config metadata {path}: {exc}") from exc
    prefixes = [line for line in lines if line.startswith("prefix=")]
    if prefixes != [f"prefix={expected_prefix}"]:
        raise common.CheckError(f"pkg-config prefix is not the final prefix: {path}")
    versions = [line for line in lines if line.startswith("Version:")]
    if versions != [f"Version: {expected_version}"]:
        raise common.CheckError(f"pkg-config version record differs from its pin: {path}")
    if any(marker.decode() in "\n".join(lines) for marker in STALE_MARKERS):
        raise common.CheckError(f"Old workspace reference in pkg-config metadata: {path}")


def check_search_flags(output, expected, label):
    # pkgconf 3.0.11 can emit *unescaped* whitespace in -I/-L paths. Compare
    # the known exact output first; also accept properly shell-escaped output.
    if output in (" ".join(expected), " ".join(reversed(expected))):
        return
    try:
        parsed = shlex.split(output)
    except ValueError as exc:
        raise common.CheckError(f"Invalid pkg-config {label} flags: {output}") from exc
    if sorted(parsed) != sorted(expected):
        raise common.CheckError(f"Unexpected pkg-config {label} flags: {output}")


def verify_pkgconfig(env):
    pc_dir = common.PREFIX / "lib/pkgconfig"
    pc_files = sorted(pc_dir.glob("*.pc"))
    if {path.stem for path in pc_files} != set(PC_VERSIONS):
        raise common.CheckError(f"Unexpected pkg-config file set in {pc_dir}")
    for path in pc_files:
        check_pc_file(path, common.PREFIX, PC_VERSIONS[path.stem])
    pc = common.PREFIX / "bin/pkg-config"
    if command([str(pc), "--version"], env) != "3.0.11":
        raise common.CheckError("Unexpected pkgconf version")
    pc_env = dict(env)
    pc_env["PKG_CONFIG_PATH"] = str(pc_dir)
    pc_env["PKG_CONFIG_LIBDIR"] = str(pc_dir)
    for name, version in PC_VERSIONS.items():
        if command([str(pc), "--modversion", name], pc_env) != version:
            raise common.CheckError(f"Unexpected pkg-config version for {name}")
        if command([str(pc), "--variable=prefix", name], pc_env) != str(common.PREFIX):
            raise common.CheckError(f"Unexpected resolved pkg-config prefix for {name}")
        for variable, relative in (("libdir", "lib"), ("includedir", "include")):
            if command([str(pc), f"--variable={variable}", name], pc_env) != str(common.PREFIX / relative):
                raise common.CheckError(f"Unexpected pkg-config {variable} for {name}")
    for name, relative in (("libgphoto2", CAMLIBDIR), ("libgphoto2_port", IOLIBDIR)):
        if command([str(pc), "--variable=driverdir", name], pc_env) != str(common.PREFIX / relative):
            raise common.CheckError(f"Unexpected pkg-config driverdir for {name}")
    expected_flags = [f"-I{common.PREFIX}/include", f"-I{common.PREFIX}/include/gphoto2",
                      f"-L{common.PREFIX}/lib", "-lgphoto2", "-lgphoto2_port", "-lm"]
    # The --*-only-I/-L filters themselves truncate unescaped spaced paths in
    # pkgconf 3.0.11. Inspect the complete, known flag sequence instead.
    check_search_flags(command([str(pc), "--cflags", "--libs", "libgphoto2"], pc_env),
                       expected_flags, "compiler/linker")
    for relative in ("include", "include/gphoto2", "lib"):
        if not local_or_system(str(common.PREFIX / relative), include_headers=True):
            raise common.CheckError(f"Outside-prefix pkg-config search directory: {relative}")
    print("Verified pkgconf and all four pkg-config versions, prefixes and driver directories")


def verify_module_list():
    expected_file = common.TOOLS / "expected-modules.txt"
    installed_file = common.PREFIX / "verification/expected-modules.txt"
    if not installed_file.is_file() or installed_file.read_bytes() != expected_file.read_bytes():
        raise common.CheckError("Installed expected-module record differs from the reviewed baseline")
    expected = expected_file.read_text(encoding="utf-8").splitlines()
    lib = common.PREFIX / "lib"
    actual = sorted(str(path.relative_to(lib)) for directory in (CAMLIBDIR, IOLIBDIR)
                    for path in (common.PREFIX / directory).glob("*.so"))
    if actual != expected:
        missing = sorted(set(expected) - set(actual))
        extra = sorted(set(actual) - set(expected))
        raise common.CheckError(f"Camera/port module baseline differs: missing={missing}, extra={extra}")
    print(f"Verified the complete baseline of {len(actual)} camera and port modules")


def verify_build_record():
    path = common.PREFIX / "verification/build.json"
    try:
        record = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError) as exc:
        raise common.CheckError(f"Cannot read installed build record {path}: {exc}") from exc
    expected = {
        "architecture": "arm64",
        "macos_deployment_target": "14.0",
        "prefix": str(common.PREFIX),
        "versions": common.VERSIONS,
        "camlibs": "standard,-docupen,-lumix",
        "port_modules": ["disk", "ptpip", "usb1"],
    }
    if not isinstance(record, dict) or any(record.get(key) != value for key, value in expected.items()):
        raise common.CheckError(f"Installed build record does not match this final prefix and recipe: {path}")
    print("Verified installed build record and final-prefix configuration")


def parse_otool_dependencies(text):
    return [line.strip().split(" (compatibility version", 1)[0]
            for line in text.splitlines()[1:] if line.strip()]


def local_or_system(path, include_headers=False):
    candidate = Path(path)
    if not candidate.is_absolute() or ".." in candidate.parts:
        return False
    system_paths = ("/usr/lib", "/System/Library") + (("/usr/include",) if include_headers else ())
    if any(path == base or path.startswith(base + "/") for base in system_paths):
        return True
    try:
        candidate.resolve(strict=True).relative_to(common.PREFIX.resolve(strict=True))
        return True
    except (OSError, ValueError, RuntimeError):
        return False


def check_build_version(load_commands, path):
    for block in re.split(r"\nLoad command \d+\n", load_commands):
        if re.search(r"\bcmd LC_BUILD_VERSION\b", block):
            platform_match = re.search(r"^\s*platform\s+(\S+)", block, re.MULTILINE)
            version_match = re.search(r"^\s*minos\s+(\S+)", block, re.MULTILINE)
            if not platform_match or platform_match.group(1) not in ("1", "MACOS") or not version_match:
                raise common.CheckError(f"Unexpected Mach-O platform metadata: {path}")
            version = version_match.group(1)
            break
        if re.search(r"\bcmd LC_VERSION_MIN_MACOSX\b", block):
            version_match = re.search(r"^\s*version\s+(\S+)", block, re.MULTILINE)
            if not version_match:
                raise common.CheckError(f"Missing Mach-O deployment version: {path}")
            version = version_match.group(1)
            break
    else:
        raise common.CheckError(f"Missing Mach-O macOS deployment metadata: {path}")
    try:
        parts = tuple(int(part) for part in version.split("."))
    except ValueError as exc:
        raise common.CheckError(f"Invalid Mach-O deployment version {version}: {path}") from exc
    if parts not in ((14, 0), (14, 0, 0)):
        raise common.CheckError(f"Expected macOS deployment target 14.0, got {version}: {path}")


def verify_macho(files, env):
    binaries = []
    for path in files:
        data = path.read_bytes()
        for marker in STALE_MARKERS:
            if marker in data:
                raise common.CheckError(f"Old workspace reference found in installed file: {path}")
        if data[:4] in MACHO_MAGICS:
            if str(common.CACHE).encode() in data:
                raise common.CheckError(f"Build-cache path embedded in Mach-O: {path}")
            binaries.append(path)
    required = (
        "bin/pkgconf", "lib/libpkgconf.8.dylib", "lib/libltdl.7.dylib",
        "lib/libusb-1.0.0.dylib", "lib/libgphoto2.6.dylib", "lib/libgphoto2_port.12.dylib",
        f"{CAMLIBDIR}/ptp2.so", f"{IOLIBDIR}/usb1.so",
    )
    if any(common.PREFIX / relative not in binaries for relative in required):
        raise common.CheckError("Missing an expected executable, library, or USB/PTP Mach-O module")
    for path in binaries:
        if command(["/usr/bin/lipo", "-archs", str(path)], env) != "arm64":
            raise common.CheckError(f"Expected arm64-only Mach-O: {path}")
        dependencies = parse_otool_dependencies(command(["/usr/bin/otool", "-L", str(path)], env))
        for dependency in dependencies:
            if not local_or_system(dependency):
                raise common.CheckError(f"Outside-prefix Mach-O ID/dependency: {path}: {dependency}")
            if dependency.startswith(str(common.PREFIX) + "/") and not Path(dependency).is_file():
                raise common.CheckError(f"Missing local Mach-O ID/dependency: {path}: {dependency}")
        if path.suffix == ".dylib":
            ids = command(["/usr/bin/otool", "-D", str(path)], env).splitlines()[1:]
            if ids != [str(path)]:
                raise common.CheckError(f"Unexpected dylib install ID: {path}: {ids}")
        load_commands = command(["/usr/bin/otool", "-l", str(path)], env)
        check_build_version(load_commands, path)
        for block in re.split(r"\nLoad command \d+\n", load_commands):
            if re.search(r"\bcmd LC_RPATH\b", block):
                match = re.search(r"^\s*path (.*?) \(offset \d+\)", block, re.MULTILINE)
                if not match or not local_or_system(match.group(1)):
                    raise common.CheckError(f"Outside-prefix Mach-O RPATH: {path}")
    print(f"Verified architecture, deployment target, IDs, dependencies and RPATHs of {len(binaries)} Mach-O files")

    for library, directory in (("lib/libgphoto2.6.dylib", CAMLIBDIR),
                               ("lib/libgphoto2_port.12.dylib", IOLIBDIR)):
        embedded = command(["/usr/bin/strings", str(common.PREFIX / library)], env).splitlines()
        if str(common.PREFIX / directory) not in embedded:
            raise common.CheckError(f"Wrong compiled-in module directory: {library}")
    pkgconf_strings = command(["/usr/bin/strings", str(common.PREFIX / "lib/libpkgconf.8.dylib")], env)
    default_pc = f"{common.PREFIX}/lib/pkgconfig:{common.PREFIX}/share/pkgconfig"
    if default_pc not in pkgconf_strings.splitlines():
        raise common.CheckError("Wrong compiled-in pkgconf search path")
    print("Verified compiled-in camera, port and pkgconf search paths use the final prefix")


def run_module_probe(env, scratch):
    source = common.TOOLS / "check-modules.c"
    installed_source = common.PREFIX / "verification/check-modules.c"
    if not installed_source.is_file() or installed_source.read_bytes() != source.read_bytes():
        raise common.CheckError("Installed hardware-free module probe differs from the reviewed source")
    binary = scratch / "check-modules"
    command(["/usr/bin/clang", "-arch", "arm64", "-mmacosx-version-min=14.0",
             f"-I{common.PREFIX}/include", f"-L{common.PREFIX}/lib", str(source),
             "-lgphoto2", "-o", str(binary)], env)
    output = command([str(binary), str(common.PREFIX / IOLIBDIR / "usb1.so"),
                      str(common.PREFIX / CAMLIBDIR / "ptp2.so")], env)
    print(output)
    print("Module verification did not enumerate ports or open cameras")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--require-archives", action="store_true",
                        help="fail if any pinned archive is absent from the local build cache")
    args = parser.parse_args()
    common.check_local_paths()
    if platform.system() != "Darwin" or platform.machine() != "arm64":
        raise common.CheckError("This verification requires an Apple Silicon macOS host")
    if not common.PREFIX.is_dir():
        raise common.CheckError(f"Missing final prefix: {common.PREFIX}")
    records = common.load_sources()
    common.CACHE.mkdir(parents=True, exist_ok=True)
    scratch = Path(tempfile.mkdtemp(prefix="verify-", dir=str(common.CACHE)))
    try:
        env = common.clean_env(scratch, scratch)
        verify_sources_and_notices(records, args.require_archives)
        verify_build_record()
        files = check_symlinks_and_collect_files()
        verify_pkgconfig(env)
        verify_module_list()
        verify_macho(files, env)
        run_module_probe(env, scratch)
    finally:
        # Delete only the unique directory just created under the checked cache.
        if (not scratch.is_symlink() and scratch.is_dir() and
                scratch.parent.resolve() == common.CACHE.resolve() and scratch.name.startswith("verify-")):
            shutil.rmtree(scratch)
    print(f"Offline gPhoto verification passed: {common.PREFIX}")


if __name__ == "__main__":
    try:
        main()
    except (common.CheckError, OSError) as exc:
        print(f"gPhoto verification: {exc}", file=sys.stderr)
        sys.exit(1)
