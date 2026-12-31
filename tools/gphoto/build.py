#!/usr/bin/env python3
"""Build pinned camera libraries in their final project-local prefix, offline."""

import argparse
import json
import platform
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

import common


def run_logged(command, cwd, env, log):
    print("  " + " ".join(command), flush=True)
    with log.open("a", encoding="utf-8") as output:
        output.write("\n$ " + " ".join(command) + "\n")
        output.flush()
        result = subprocess.run(command, cwd=str(cwd), env=env,
                                stdout=output, stderr=subprocess.STDOUT)
    if result.returncode:
        raise common.CheckError(
            f"Command failed ({result.returncode}); see {log}: {' '.join(command)}"
        )


def seed_archives(records, source_dir):
    # Validate every input before copying any of them.  Only archive files,
    # never the old extracted trees or their symlinks, are copied.
    for record in records.values():
        source = source_dir / record["filename"]
        if source.is_symlink():
            raise common.CheckError(f"Refusing source archive symlink: {source}")
        common.check_archive(source, record["checksum"])
    common.ARCHIVES.mkdir(parents=True, exist_ok=True)
    for name, record in records.items():
        source = source_dir / record["filename"]
        destination = common.ARCHIVES / record["filename"]
        if destination.is_symlink():
            raise common.CheckError(f"Refusing archive cache symlink: {destination}")
        if destination.exists():
            common.check_archive(destination, record["checksum"])
        else:
            with source.open("rb") as src, destination.open("xb") as dst:
                shutil.copyfileobj(src, dst, length=1024 * 1024)
            common.check_archive(destination, record["checksum"])
        print(f"Verified {name} {record['version']}: {record['checksum']}", flush=True)


def install_notices(source_dir):
    """Install complete, hash-pinned notice sources without replacing conflicts."""
    for _, member, checksum, copies in common.NOTICES:
        source = source_dir / member
        common.reject_symlinks_between(source_dir, source)
        if not source.is_file() or common.sha256(source) != checksum:
            raise common.CheckError(f"Pinned source notice did not match: {source}")
        for relative in copies:
            destination = common.PREFIX / relative
            common.reject_symlinks_between(common.PREFIX, destination)
            destination.parent.mkdir(parents=True, exist_ok=True)
            if destination.exists():
                if not destination.is_file() or common.sha256(destination) != checksum:
                    raise common.CheckError(f"Installed notice conflicts with pinned source: {destination}")
            else:
                shutil.copyfile(source, destination)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--archives", type=Path, default=common.ARCHIVES,
                        help="directory of reviewed pinned archives (default: local cache)")
    parser.add_argument("--jobs", type=int, default=4, help="make parallelism (1–32; default 4)")
    args = parser.parse_args()
    if not 1 <= args.jobs <= 32:
        raise common.CheckError("--jobs must be between 1 and 32")
    common.check_local_paths(reject_whitespace=True)
    if platform.system() != "Darwin" or platform.machine() != "arm64":
        raise common.CheckError("This recipe requires an Apple Silicon macOS host and Apple CLT")
    if common.PREFIX.exists():
        raise common.CheckError(
            f"Refusing to overwrite {common.PREFIX}. Stop dependent processes and move the "
            "existing prefix to a safe backup before rebuilding; see tools/gphoto/README.md."
        )

    records = common.load_sources()
    source_dir = args.archives.expanduser().resolve()
    seed_archives(records, source_dir)
    common.check_local_paths(reject_whitespace=True)
    work = Path(tempfile.mkdtemp(prefix="build-", dir=str(common.CACHE)))
    sources = work / "sources"
    logs = work / "logs"
    home = work / "home"
    tmp = work / "tmp"
    for directory in (sources, logs, home, tmp):
        directory.mkdir()
    env = common.clean_env(home, tmp)
    try:
        sdk = subprocess.check_output(
            ["/usr/bin/xcrun", "--sdk", "macosx", "--show-sdk-path"],
            env=env, text=True, stderr=subprocess.STDOUT,
        ).strip()
    except (OSError, subprocess.CalledProcessError) as exc:
        raise common.CheckError(f"Cannot find the macOS SDK using xcrun: {exc}") from exc
    if not sdk or any(character.isspace() for character in sdk):
        raise common.CheckError("The macOS SDK path is missing or contains unsupported whitespace")
    if not (Path(sdk) / "usr/include/libxml2/libxml/parser.h").is_file():
        raise common.CheckError(f"The macOS SDK is missing libxml2 headers: {sdk}")

    print(f"Build cache: {work}\nFinal prefix: {common.PREFIX}", flush=True)
    for name, record in records.items():
        run_logged(["/usr/bin/tar", "-xf", str(common.ARCHIVES / record["filename"]),
                    "-C", str(sources)], work, env, logs / "extract.log")
        if not (sources / f"{name}-{record['version']}" / "configure").is_file():
            raise common.CheckError(f"Archive has no expected configure script: {name}")

    # Configure with the *final* absolute prefix; a staged-prefix rename leaves
    # Mach-O install names and default module directories pointing at staging.
    common.PREFIX.mkdir()
    try:
        for name, extra in (
            # pkgconf otherwise treats its own prefix as a system path and
            # suppresses the -I/-L flags that downstream builds need.
            ("pkgconf", ["--with-system-libdir=/usr/lib", "--with-system-includedir=/usr/include"]),
            ("libtool", ["--enable-ltdl-install"]),
            ("libusb", ["--disable-udev"]),
        ):
            source = sources / f"{name}-{records[name]['version']}"
            log = logs / f"{name}.log"
            print(f"Building {name} {records[name]['version']} (log: {log})", flush=True)
            run_logged(["./configure", f"--prefix={common.PREFIX}", "--disable-static", *extra],
                       source, env, log)
            run_logged(["/usr/bin/make", f"-j{args.jobs}"], source, env, log)
            run_logged(["/usr/bin/make", "install"], source, env, log)

        pkg_config = common.PREFIX / "bin/pkg-config"
        if not pkg_config.exists():
            pkg_config.symlink_to("pkgconf")
        gp_env = dict(env)
        gp_env.update({
            "PATH": f"{common.PREFIX}/bin:{env['PATH']}",
            "PKG_CONFIG": str(pkg_config),
            "PKG_CONFIG_PATH": str(common.PREFIX / "lib/pkgconfig"),
            "PKG_CONFIG_LIBDIR": str(common.PREFIX / "lib/pkgconfig"),
            "LTDLINCL": f"-I{common.PREFIX}/include",
            "LIBLTDL": f"-L{common.PREFIX}/lib -lltdl",
            "LIBXML2_CFLAGS": f"-I{sdk}/usr/include/libxml2",
            "LIBXML2_LIBS": "-lxml2",
            "LIBUSB1_CFLAGS": f"-I{common.PREFIX}/include/libusb-1.0",
            "LIBUSB1_LIBS": f"-L{common.PREFIX}/lib -lusb-1.0",
        })
        source = sources / f"libgphoto2-{records['libgphoto2']['version']}"
        log = logs / "libgphoto2.log"
        print(f"Building libgphoto2 {records['libgphoto2']['version']} (log: {log})", flush=True)
        configure = [
            "./configure", f"--prefix={common.PREFIX}", "--disable-static", "--disable-serial",
            "--disable-nls", "--without-jpeg", "--without-libexif", "--without-gdlib",
            "--without-libtiff-4", "--without-libcurl", "--with-camlibs=standard,-docupen,-lumix",
            "--with-libusb-1.0=auto", "--without-libusb",
        ]
        run_logged(configure, source, gp_env, log)
        run_logged(["/usr/bin/make", f"-j{args.jobs}"], source, gp_env, log)
        run_logged(["/usr/bin/make", "install"], source, gp_env, log)

        install_notices(sources)
        verification = common.PREFIX / "verification"
        for filename in ("sources.json", "expected-modules.txt", "check-modules.c"):
            shutil.copyfile(common.TOOLS / filename, verification / filename)
        record = {
            "architecture": "arm64",
            "macos_deployment_target": "14.0",
            "prefix": str(common.PREFIX),
            "sdk": sdk,
            "versions": common.VERSIONS,
            "camlibs": "standard,-docupen,-lumix",
            "port_modules": ["disk", "ptpip", "usb1"],
            "optional_dependencies": "system libxml2; no JPEG, EXIF, GD, TIFF or curl",
        }
        (verification / "build.json").write_text(json.dumps(record, indent=2) + "\n", encoding="utf-8")
        print("Running the offline installed-prefix verification", flush=True)
        result = subprocess.run(["/usr/bin/python3", "-B", str(common.TOOLS / "verify.py"),
                                 "--require-archives"], env=env)
        if result.returncode:
            raise common.CheckError(f"Offline verification failed ({result.returncode})")
    except BaseException:
        print(f"Build did not complete; partial prefix remains at {common.PREFIX}. "
              f"Logs and source copies remain at {work}.", file=sys.stderr, flush=True)
        raise
    print(f"Built and verified {common.PREFIX}; logs: {logs}", flush=True)


if __name__ == "__main__":
    try:
        main()
    except (common.CheckError, OSError) as exc:
        print(f"gPhoto build: {exc}", file=sys.stderr)
        sys.exit(1)
