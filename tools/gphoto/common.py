"""Shared pins and path checks for the local, offline gPhoto build."""

import hashlib
import json
import re
from pathlib import Path
from urllib.parse import urlsplit

TOOLS = Path(__file__).resolve().parent
ROOT = TOOLS.parent.parent
LOCAL = ROOT / ".local"
PREFIX = LOCAL / "gphoto"
CACHE = LOCAL / "gphoto-build"
ARCHIVES = CACHE / "archives"
SOURCES = TOOLS / "sources.json"

VERSIONS = {
    "pkgconf": "3.0.11",
    "libtool": "2.6.2",
    "libusb": "1.0.30",
    "libgphoto2": "2.5.34",
}
LICENSES = {
    "pkgconf": "ISC",
    "libtool": "GPL-2.0-or-later",
    "libusb": "LGPL-2.1-or-later",
    "libgphoto2": "LGPL-2.1-or-later",
}

# Hashes are for the actual notice/source files inside the pinned archives,
# not just a generic copy of the corresponding license text.  Libltdl's
# source header contains its additional distribution exception.
NOTICES = (
    ("pkgconf", "pkgconf-3.0.11/COPYING",
     "055a265b839672a62f590869b0a1f8e4f5147e8f073c9ba77b17b8d7ad653966",
     ("verification/pkgconf-COPYING", "share/doc/pkgconf/COPYING")),
    ("pkgconf", "pkgconf-3.0.11/AUTHORS",
     "8b3dbc024558bb120b3db6b6d37bf23e38603165a810013ca3539bc7fbdadcd9",
     ("verification/pkgconf-AUTHORS", "share/doc/pkgconf/AUTHORS")),
    ("libtool", "libtool-2.6.2/COPYING",
     "edaef632cbb643e4e7a221717a6c441a4c1a7c918e6e4d56debc3d8739b233f6",
     ("verification/libtool-COPYING",)),
    ("libtool", "libtool-2.6.2/libltdl/COPYING.LIB",
     "20e50fe7aae3e56378ebf0417d9de904f55a0e61e4df315333e632a4d3555d95",
     ("verification/libtool-COPYING.LIB", "share/libtool/COPYING.LIB")),
    ("libtool", "libtool-2.6.2/libltdl/ltdl.c",
     "7bd76ba2bb784c8e2750d239c307a6d61256993802e4c3d1c3db13b9450d6e7c",
     ("share/libtool/ltdl.c",)),
    ("libusb", "libusb-1.0.30/COPYING",
     "5df07007198989c622f5d41de8d703e7bef3d0e79d62e24332ee739a452af62a",
     ("verification/libusb-COPYING",)),
    ("libgphoto2", "libgphoto2-2.5.34/COPYING",
     "530128f45fc02d92d4dae04d9c1e1f28a078a9b0d32c0ab254c406ba8fba43ec",
     ("verification/libgphoto2-COPYING", "share/doc/libgphoto2/COPYING")),
    ("libgphoto2", "libgphoto2-2.5.34/libgphoto2_port/COPYING.LIB",
     "ff65e99cfac2900c30cd6ddf591664d126f0b0180a0ec6a0afcbf8fab2ae9e4b",
     ("verification/libgphoto2-port-COPYING.LIB",)),
    ("libgphoto2", "libgphoto2-2.5.34/camlibs/minolta/dimagev/COPYING",
     "e9b1fa54934c2e5d820e7c5196ea07cb28e49aeef6e698bf0c5169fae674fd84",
     ("verification/libgphoto2-dimagev-COPYING",)),
    ("libgphoto2", "libgphoto2-2.5.34/camlibs/ax203/tinyjpeg.c",
     "59084de22ccc337d8c520a376324554959fa9bf1d19b834d1cd52be7a4737f57",
     ("verification/libgphoto2-ax203-tinyjpeg.c",)),
    ("libgphoto2", "libgphoto2-2.5.34/camlibs/ax203/jidctflt.c",
     "fe75fade7d26d35d2d6c0902176de49714cdac156b0de40d4e3e9d48fc4062f3",
     ("verification/libgphoto2-ax203-jidctflt.c",)),
    ("libgphoto2", "libgphoto2-2.5.34/camlibs/ax203/README.ax203-compression",
     "4205cbe44826a6591c326be614ace6bd57b23c8fd1c29c0ebaec890f48e5619b",
     ("verification/libgphoto2-ax203-README.ax203-compression",
      "share/doc/libgphoto2/camlibs/README.ax203-compression")),
    ("libgphoto2", "libgphoto2-2.5.34/camlibs/pentax/js0n.c",
     "9255ff6615a79b241f6a9e064cae3aaf638152d31cb1cef8cb8cb716e5af4234",
     ("verification/libgphoto2-pentax-js0n.c",)),
    ("libgphoto2", "libgphoto2-2.5.34/AUTHORS",
     "08c3781105ec1332bda24c864089e2ae54a621e0bd356d10e018d81f048abd23",
     ("share/doc/libgphoto2/AUTHORS",)),
    ("libgphoto2", "libgphoto2-2.5.34/libgphoto2_port/AUTHORS",
     "23d57d125d4460148dc5f3d8250ffb65ed4b19facf6842bf48444fb7b40b2f6e",
     ("share/doc/libgphoto2_port/AUTHORS",)),
)


class CheckError(Exception):
    """A precondition or verification failed, with a user-facing reason."""


def check_local_paths(reject_whitespace=False):
    """Reject redirected local paths; the build additionally rejects whitespace."""
    if reject_whitespace and any(character.isspace() for character in str(ROOT)):
        raise CheckError(
            "The canonical repository path contains whitespace. This pinned "
            "Autotools recipe does not yet support whitespace in its prefix."
        )
    for path in (LOCAL, PREFIX, CACHE, ARCHIVES):
        if path.is_symlink():
            raise CheckError("Refusing symlink for local build path: " + str(path))
        if path.exists() and not path.is_dir():
            raise CheckError("Expected a directory: " + str(path))


def sha256(path):
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(block)
    return digest.hexdigest()


def reject_symlinks_between(root, path):
    """Do not follow source or destination tree links during notice copying."""
    try:
        relative = path.relative_to(root)
    except ValueError as exc:
        raise CheckError(f"Path is outside expected tree: {path}") from exc
    current = root
    for part in relative.parts:
        current = current / part
        if current.is_symlink():
            raise CheckError(f"Refusing symlink in copy path: {current}")


def load_sources():
    try:
        records = json.loads(SOURCES.read_text(encoding="utf-8"))
        if not isinstance(records, list):
            raise ValueError("expected an array")
        by_name = {}
        for record in records:
            name = record["name"]
            version = record["versions"]["stable"]
            source = record["source"]
            parts = urlsplit(source["url"])
            filename = parts.path.rsplit("/", 1)[-1]
            if name in by_name or name not in VERSIONS or version != VERSIONS[name]:
                raise ValueError("unexpected or duplicate package/version: " + str(name))
            if record["license"] != LICENSES[name]:
                raise ValueError("unexpected source-record license: " + str(name))
            if parts.scheme != "https" or not parts.netloc or parts.query or parts.fragment:
                raise ValueError("expected a pinned HTTPS archive URL: " + str(name))
            if not (filename == f"{name}-{version}.tar.xz" or
                    filename == f"{name}-{version}.tar.bz2"):
                raise ValueError("unexpected archive filename: " + filename)
            checksum = source["checksum"]
            if not isinstance(checksum, str) or not re.fullmatch(r"[0-9a-f]{64}", checksum):
                raise ValueError("invalid SHA-256 pin: " + str(name))
            by_name[name] = {"version": version, "filename": filename,
                             "checksum": checksum, "url": source["url"]}
        if set(by_name) != set(VERSIONS):
            raise ValueError("source record must contain all four pinned packages")
        return by_name
    except (OSError, ValueError, KeyError, TypeError) as exc:
        raise CheckError(f"Invalid source record {SOURCES}: {exc}") from exc


def check_archive(path, checksum):
    if not path.is_file():
        raise CheckError(f"Missing pinned archive: {path}")
    actual = sha256(path)
    if actual != checksum:
        raise CheckError(f"SHA-256 mismatch for {path}: expected {checksum}, got {actual}")


def clean_env(home, tmp):
    return {
        "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
        "HOME": str(home),
        "TMPDIR": str(tmp) + "/",
        "LC_ALL": "C",
        "MACOSX_DEPLOYMENT_TARGET": "14.0",
        "CONFIG_SITE": "/dev/null",
        "CC": "/usr/bin/clang",
        "CXX": "/usr/bin/clang++",
        "CFLAGS": "-O2 -arch arm64",
        "CXXFLAGS": "-O2 -arch arm64",
        "LDFLAGS": "-arch arm64",
    }
