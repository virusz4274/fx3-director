"""Check camera dependency updates without running upstream code or opening a camera."""

import argparse
import ast
from concurrent.futures import ThreadPoolExecutor
import hashlib
import json
from pathlib import Path
import re
import subprocess
import tempfile
from urllib.parse import urlsplit


HERE = Path(__file__).resolve().parent
ROOT = HERE.parent.parent
APP_VENDOR = ROOT / "Helpers/Blackmagic/vendor"
GPHOTO = ROOT / ".local/gphoto"
CINE = "jimmyvegas29/cineremote"
USB = "gphoto/libgphoto2"
FILES = (
    "__init__.py", "proto_msgs.py", "rtc_compat.py", "session.py", "signaling.py",
    "proto/camera_control.proto", "proto/common.proto", "proto/main_messages.proto",
    "proto/media_sync.proto", "proto/schema.pb", "proto/settings.proto", "LICENSE",
)


def fetch(url):
    # Ignore a user's curl configuration, restrict redirects to HTTPS, and bound requests.
    return subprocess.check_output([
        "/usr/bin/curl", "-q", "-fsSL", "--proto", "=https", "--proto-redir", "=https",
        "--max-time", "20", "--max-filesize", "4194304", url,
    ])


def api(project, path):
    return json.loads(fetch(f"https://api.github.com/repos/{project}/{path}"))


def version(tag):
    # Besides accepting only stable numeric versions, this keeps tags safe in URLs and paths.
    if (not isinstance(tag, str) or len(tag) > 64 or
            not re.fullmatch(r"v?[0-9]+\.[0-9]+\.[0-9]+", tag)):
        raise ValueError(f"Unrecognised stable version {tag!r}")
    return tuple(map(int, tag.lstrip("v").split(".")))


def stable(project):
    release = api(project, "releases/latest")
    if release["draft"] or release["prerelease"]:
        raise ValueError("Expected a published stable release")
    tag = release["tag_name"]
    version(tag)
    return tag


def git_id(value):
    return isinstance(value, str) and re.fullmatch(r"[a-f0-9]{40}", value) is not None


def files_at(tag):
    """Resolve a tag to its commit, then get that commit's complete Git tree."""
    version(tag)
    revision = api(CINE, f"commits/{tag}")
    try:
        commit = revision["sha"]
        tree_id = revision["commit"]["tree"]["sha"]
    except (KeyError, TypeError) as exc:
        raise ValueError("Incomplete CineRemote commit response") from exc
    if not git_id(commit) or not git_id(tree_id):
        raise ValueError("Invalid CineRemote commit or tree object ID")

    tree = api(CINE, f"git/trees/{tree_id}?recursive=1")
    if not isinstance(tree, dict):
        raise ValueError("Invalid CineRemote source tree response")
    if tree.get("truncated") is not False or tree.get("sha") != tree_id:
        raise ValueError("Incomplete or mismatched CineRemote source tree")
    if not isinstance(tree.get("tree"), list):
        raise ValueError("Invalid CineRemote source tree entries")
    entries = {}
    approved = {source_path(name) for name in FILES} | {"requirements.txt"}
    for item in tree["tree"]:
        if not isinstance(item, dict) or item.get("type") not in ("blob", "tree", "commit"):
            raise ValueError("Invalid CineRemote source tree entry")
        if item["type"] != "blob":
            continue
        path, sha = item.get("path"), item.get("sha")
        if not isinstance(path, str) or not path or not git_id(sha) or path in entries:
            raise ValueError("Invalid or duplicate CineRemote source tree entry")
        if path in approved and item.get("mode") not in ("100644", "100755"):
            raise ValueError(f"CineRemote upstream file is not a regular blob: {path}")
        entries[path] = sha
    return commit, entries


def source_path(name):
    if (not isinstance(name, str) or
            not re.fullmatch(r"[A-Za-z0-9_.-]+(?:/[A-Za-z0-9_.-]+)*", name) or
            any(part in (".", "..") for part in name.split("/"))):
        raise ValueError(f"Unsafe CineRemote source path: {name!r}")
    return "LICENSE" if name == "LICENSE" else "cineremote/" + name


def blob_id(data):
    # GitHub's Git tree API identifies each source file by its Git object ID.
    return hashlib.sha1(b"blob %d\0" % len(data) + data).hexdigest()


def require_entries(entries, paths):
    missing = sorted(path for path in paths if path not in entries or not git_id(entries[path]))
    if missing:
        raise ValueError("Missing or invalid upstream source objects: " + ", ".join(missing))


def check_copy(directory, entries):
    if directory.is_symlink() or not directory.is_dir():
        raise ValueError(f"CineRemote directory is missing or a symlink: {directory}")
    files = set()
    for path in directory.rglob("*"):
        relative = path.relative_to(directory)
        if path.is_symlink():
            raise ValueError(f"CineRemote symlink is not allowed: {relative.as_posix()}")
        if "__pycache__" in relative.parts:
            continue
        if path.is_file():
            files.add(relative.as_posix())
        elif not path.is_dir():
            raise ValueError(f"Unexpected CineRemote filesystem entry: {relative.as_posix()}")
    differences = files.symmetric_difference(FILES)
    if differences:
        raise ValueError("Unexpected or missing CineRemote files: " + ", ".join(sorted(differences)))
    require_entries(entries, (source_path(name) for name in FILES))
    for name in FILES:
        if blob_id((directory / name).read_bytes()) != entries[source_path(name)]:
            raise ValueError(f"Local file differs from the pinned source: {name}")


def check_cine_version(directory, tag):
    try:
        module = ast.parse((directory / "__init__.py").read_text())
    except SyntaxError as exc:
        raise ValueError("Invalid CineRemote version module") from exc
    assignments = [
        statement.value for statement in module.body
        if isinstance(statement, ast.Assign) and len(statement.targets) == 1
        and isinstance(statement.targets[0], ast.Name)
        and statement.targets[0].id == "__version__"
    ]
    stores = [
        node for node in ast.walk(module)
        if isinstance(node, ast.Name) and node.id == "__version__"
        and isinstance(node.ctx, (ast.Store, ast.Del))
    ]
    expected = tag.lstrip("v")
    if (len(assignments) != 1 or len(stores) != 1 or
            not isinstance(assignments[0], ast.Constant) or assignments[0].value != expected):
        raise ValueError("CineRemote version and pin disagree")


def cine_pin():
    pin_file = APP_VENDOR / "cineremote.json"
    try:
        relative = pin_file.relative_to(ROOT)
    except ValueError as exc:
        raise ValueError("CineRemote vendor path is outside the repository") from exc
    if ".." in relative.parts:
        raise ValueError("CineRemote vendor path is outside the repository")
    component = ROOT
    for part in relative.parts:
        component = component / part
        if component.is_symlink():
            raise ValueError(f"CineRemote vendor path contains a symlink: {component}")
    pin = json.loads(pin_file.read_bytes())
    if not isinstance(pin, dict) or pin.get("project") != CINE or not git_id(pin.get("commit")):
        raise ValueError("Unexpected CineRemote pin")
    tag = pin.get("tag")
    version(tag)
    commit, entries = files_at(tag)
    if commit != pin["commit"]:
        raise ValueError("CineRemote tag does not resolve to the recorded commit")
    directory = APP_VENDOR / "cineremote"
    try:
        check_copy(directory, entries)
        check_cine_version(directory, tag)
    except ValueError as exc:
        raise ValueError(f"FX3 Director: {exc}") from exc
    print(f"Verified {len(FILES)} CineRemote files for the FX3 Director helper.")
    return tag


def usb_pin():
    records = json.loads((GPHOTO / "verification/sources.json").read_bytes())
    if not isinstance(records, list) or not all(isinstance(item, dict) for item in records):
        raise ValueError("Invalid gPhoto source records")
    matches = [item for item in records if item.get("name") == "libgphoto2"]
    if len(matches) != 1:
        raise ValueError("Expected exactly one libgphoto2 source record")
    source = matches[0]
    try:
        pin = source["versions"]["stable"]
        licence = source["license"]
        url = source["source"]["url"]
        checksum = source["source"]["checksum"]
    except (KeyError, TypeError) as exc:
        raise ValueError("Incomplete libgphoto2 source record") from exc
    version(pin)
    if licence != "LGPL-2.1-or-later":
        raise ValueError("Unexpected libgphoto2 source licence; review the notice")
    if (not isinstance(url, str) or
            any(char.isspace() or ord(char) < 32 or ord(char) == 127 for char in url)):
        raise ValueError("Invalid libgphoto2 source URL")
    parsed = urlsplit(url)
    if (parsed.scheme != "https" or not parsed.hostname or parsed.username is not None
            or parsed.password is not None or not parsed.path or parsed.fragment):
        raise ValueError("Invalid libgphoto2 source URL")
    if not isinstance(checksum, str) or not re.fullmatch(r"[a-f0-9]{64}", checksum):
        raise ValueError("Invalid libgphoto2 source checksum")
    pc = (GPHOTO / "lib/pkgconfig/libgphoto2.pc").read_text()
    versions = [line for line in pc.splitlines() if line.startswith("Version:")]
    if versions != [f"Version: {pin}"]:
        raise ValueError("Installed libgphoto2 and source record disagree")
    archived = (GPHOTO / "verification/libgphoto2-COPYING").read_bytes()
    installed = (GPHOTO / "share/doc/libgphoto2/COPYING").read_bytes()
    if not archived.strip() or archived != installed:
        raise ValueError("Installed and archived libgphoto2 notices are empty or differ")
    return pin


def stage(tag):
    """Fetch a verified review candidate into a new isolated directory."""
    version(tag)
    commit, entries = files_at(tag)
    require_entries(entries, [*(source_path(name) for name in FILES), "requirements.txt"])
    base = HERE / ".checks"
    if base.is_symlink():
        raise ValueError("Review directory must not be a symlink")
    base.mkdir(exist_ok=True)
    if not base.is_dir() or base.resolve().parent != HERE.resolve():
        raise ValueError("Review directory is not inside the camera update tools")
    dest = Path(tempfile.mkdtemp(prefix=f"review-{tag}-", dir=base))
    if dest.resolve().parent != base.resolve():
        raise ValueError("Review candidate is outside the review directory")
    print(f"Review directory {dest}")

    def copy(name):
        path = "requirements.txt" if name == "requirements.txt" else source_path(name)
        data = fetch(f"https://raw.githubusercontent.com/{CINE}/{commit}/{path}")
        if blob_id(data) != entries[path]:
            raise ValueError(f"Source mismatch for {path}")
        out = dest / ("upstream-requirements.txt" if name == "requirements.txt" else "cineremote/" + name)
        if not out.resolve().is_relative_to(dest.resolve()):
            raise ValueError(f"Review file is outside its candidate directory: {name}")
        out.parent.mkdir(parents=True, exist_ok=True)
        if out.is_symlink() or not out.resolve().is_relative_to(dest.resolve()):
            raise ValueError(f"Review file is outside its candidate directory: {name}")
        with out.open("xb") as output:
            output.write(data)

    with ThreadPoolExecutor(max_workers=4) as pool:
        list(pool.map(copy, (*FILES, "requirements.txt")))
    check_copy(dest / "cineremote", entries)
    check_cine_version(dest / "cineremote", tag)
    pin = dict(project=CINE, tag=tag, commit=commit)
    with (dest / "cineremote.json").open("x", encoding="utf-8") as output:
        output.write(json.dumps(pin, indent=2) + "\n")
    print(f"Staged {tag} at {commit}. Review and test this pin in the app helper.")


def check(project, installed):
    tag = stable(project)
    local = installed()
    comparison = version(local), version(tag)
    if comparison[0] > comparison[1]:
        raise ValueError(f"Local {local} is ahead of published {tag}. Review before changing it.")
    outdated = comparison[0] < comparison[1]
    print(f"{project}  local {local}  upstream {tag}  " + ("update available" if outdated else "current"))
    print(f"  https://github.com/{project}/releases/tag/{tag}")
    return tag, int(outdated)


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--stage-cineremote", action="store_true",
                        help="Fetch an isolated review copy of the latest stable protocol modules")
    args = parser.parse_args(argv)
    result = 0
    for project, installed in ((CINE, cine_pin), (USB, usb_pin)):
        try:
            tag, code = check(project, installed)
            result = max(result, code)
            if project == CINE and args.stage_cineremote:
                stage(tag)
        except (OSError, subprocess.SubprocessError, ValueError, KeyError, TypeError, RuntimeError) as exc:
            print(f"{project}  UNVERIFIED  {exc}")
            result = 2
    return result


if __name__ == "__main__":
    raise SystemExit(main())
