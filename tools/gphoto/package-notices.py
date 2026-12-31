#!/usr/bin/env python3
"""Check, copy or verify the project-local gPhoto notices; never overwrite a tree."""

import argparse
import hashlib
import os
from pathlib import Path
import stat
import sys

import common


# Fail closed if a future manifest accidentally drops a known notice for the
# selected runtime/modules. Additional entries in common.NOTICES are included
# automatically, so notice updates have one source of truth.
REQUIRED = {
    "verification/pkgconf-COPYING",
    "verification/pkgconf-AUTHORS",
    "share/doc/pkgconf/AUTHORS",
    "verification/libtool-COPYING",
    "verification/libtool-COPYING.LIB",
    "share/libtool/ltdl.c",
    "verification/libusb-COPYING",
    "verification/libgphoto2-COPYING",
    "verification/libgphoto2-port-COPYING.LIB",
    "verification/libgphoto2-dimagev-COPYING",
    "share/doc/libgphoto2/AUTHORS",
    "share/doc/libgphoto2_port/AUTHORS",
    "verification/libgphoto2-ax203-tinyjpeg.c",
    "verification/libgphoto2-ax203-jidctflt.c",
    "verification/libgphoto2-ax203-README.ax203-compression",
    "share/doc/libgphoto2/camlibs/README.ax203-compression",
    "verification/libgphoto2-pentax-js0n.c",
}

INDEX = (
    "Project-local gPhoto runtime and module notices\n"
    "\n"
    "These files accompany the externally installed project-local gPhoto "
    "libraries and selected modules. Paths below mirror the verified local "
    "prefix; sources.json and expected-modules.txt record the reviewed inputs "
    "and module baseline.\n"
    "\n"
    "The ax203 module includes TinyJPEG; this software is based in part on "
    "the work of the Independent JPEG Group. The retained js0n source states "
    "its original public-domain-or-MIT alternative; review those terms "
    "independently. The libltdl source header contains its additional "
    "exception.\n"
    "\n"
    "This local build is not a complete redistribution package. Review all "
    "applicable component terms, corresponding-source requirements, and "
    "distribution obligations before sharing it.\n"
).encode("utf-8")


def safe_relative(value):
    path = Path(value)
    if path.is_absolute() or not path.parts or any(part in ("", ".", "..") for part in path.parts):
        raise ValueError(f"invalid notice path: {value}")
    return path


def read_prefix_file(relative):
    """Read an installed regular file without following a notice-tree symlink."""
    path = common.PREFIX
    for part in relative.parts:
        path = path / part
        if path.is_symlink():
            raise ValueError(f"notice path contains a symlink: {path}")
    before = path.stat()
    if not stat.S_ISREG(before.st_mode):
        raise ValueError(f"notice is not a regular file: {path}")
    data = path.read_bytes()
    after = path.stat()
    identity = lambda item: (item.st_dev, item.st_ino, item.st_size, item.st_mtime_ns)
    if identity(before) != identity(after) or len(data) != before.st_size:
        raise ValueError(f"notice changed while reading: {path}")
    return data


def notice_snapshot():
    """Validate every installed notice before creating a destination."""
    if (common.LOCAL.is_symlink() or common.PREFIX.is_symlink() or
            not common.PREFIX.is_dir() or common.PREFIX.resolve() != common.PREFIX):
        raise ValueError(f"missing or redirected gPhoto prefix: {common.PREFIX}")
    files = {}
    for _, _, digest, copies in common.NOTICES:
        if not copies:
            raise ValueError("notice record has no installed copies")
        for value in copies:
            relative = safe_relative(value)
            data = read_prefix_file(relative)
            if hashlib.sha256(data).hexdigest() != digest:
                raise ValueError(f"installed notice does not match its pin: {relative}")
            if relative in files and files[relative] != data:
                raise ValueError(f"conflicting notice records: {relative}")
            files[relative] = data
    missing = REQUIRED - {item.as_posix() for item in files}
    if missing:
        raise ValueError("missing required notice records: " + ", ".join(sorted(missing)))
    for name in ("sources.json", "expected-modules.txt"):
        relative = Path("verification") / name
        data = read_prefix_file(relative)
        if data != (common.TOOLS / name).read_bytes():
            raise ValueError(f"installed {name} differs from the reviewed record")
        files[relative] = data
    files[Path("NOTICE.txt")] = INDEX
    return files


def check_destination_parent(destination):
    if not destination.is_absolute() or Path(os.path.normpath(str(destination))) != destination:
        raise ValueError("destination must be a canonical absolute path")
    if destination.name != "GPhoto":
        raise ValueError("destination must be a GPhoto directory")
    parent = destination.parent
    if parent.is_symlink() or not parent.is_dir() or parent.resolve() != parent:
        raise ValueError(f"destination parent must be a real directory: {parent}")


def copy_notices(destination, files):
    check_destination_parent(destination)
    if destination.exists() or destination.is_symlink():
        raise ValueError(f"refusing to replace an existing notice tree: {destination}")
    destination.mkdir()
    for relative, data in sorted(files.items()):
        target = destination / relative
        target.parent.mkdir(parents=True, exist_ok=True)
        with target.open("xb") as stream:
            stream.write(data)


def verify_notices(destination, files):
    check_destination_parent(destination)
    if destination.is_symlink() or not destination.is_dir():
        raise ValueError(f"missing or symlinked notice tree: {destination}")
    found = set()
    for path in destination.rglob("*"):
        if path.is_symlink():
            raise ValueError(f"packaged notice path is a symlink: {path}")
        if path.is_file():
            found.add(path.relative_to(destination))
        elif not path.is_dir():
            raise ValueError(f"unexpected packaged notice entry: {path}")
    if found != set(files):
        missing = sorted(str(path) for path in set(files) - found)
        extra = sorted(str(path) for path in found - set(files))
        raise ValueError(f"packaged notice set differs: missing={missing}, extra={extra}")
    for relative, expected in files.items():
        if (destination / relative).read_bytes() != expected:
            raise ValueError(f"packaged notice differs from its verified source: {relative}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("operation", choices=("check", "copy", "verify"))
    parser.add_argument("destination", nargs="?", type=Path)
    args = parser.parse_args()
    if (args.operation == "check") != (args.destination is None):
        parser.error("check takes no destination; copy and verify require one")
    files = notice_snapshot()
    if args.operation == "copy":
        copy_notices(args.destination, files)
    elif args.operation == "verify":
        verify_notices(args.destination, files)
    print(f"gPhoto notices {args.operation}: {len(files)} verified files")


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, TypeError) as exc:
        print(f"gPhoto notices: {exc}", file=sys.stderr)
        sys.exit(1)
