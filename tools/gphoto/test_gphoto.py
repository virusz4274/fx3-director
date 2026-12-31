"""Offline regression tests for pinned inputs and verification safeguards."""

import contextlib
import hashlib
import io
import json
import shlex
import shutil
import tarfile
import tempfile
import unittest
from pathlib import Path
from unittest import mock

import build
import common
import verify


class LocalFixture(unittest.TestCase):
    def setUp(self):
        common.check_local_paths()
        common.CACHE.mkdir(parents=True, exist_ok=True)
        self.root = Path(tempfile.mkdtemp(prefix="test-", dir=str(common.CACHE)))

    def tearDown(self):
        # Only remove this test's freshly created, checked cache child.
        if (not self.root.is_symlink() and self.root.is_dir() and
                self.root.parent.resolve() == common.CACHE.resolve() and self.root.name.startswith("test-")):
            shutil.rmtree(self.root)


class SourceTests(LocalFixture):
    def test_reviewed_manifest_contains_exact_supported_versions(self):
        records = common.load_sources()
        self.assertEqual({name: item["version"] for name, item in records.items()}, common.VERSIONS)
        self.assertTrue(all(len(item["checksum"]) == 64 for item in records.values()))

    def test_embedded_module_notices_and_pkgconf_authors_are_pinned(self):
        expected = {
            ("libgphoto2", "libgphoto2-2.5.34/camlibs/ax203/tinyjpeg.c"):
                ("59084de22ccc337d8c520a376324554959fa9bf1d19b834d1cd52be7a4737f57",
                 "verification/libgphoto2-ax203-tinyjpeg.c"),
            ("libgphoto2", "libgphoto2-2.5.34/camlibs/ax203/jidctflt.c"):
                ("fe75fade7d26d35d2d6c0902176de49714cdac156b0de40d4e3e9d48fc4062f3",
                 "verification/libgphoto2-ax203-jidctflt.c"),
            ("libgphoto2", "libgphoto2-2.5.34/camlibs/ax203/README.ax203-compression"):
                ("4205cbe44826a6591c326be614ace6bd57b23c8fd1c29c0ebaec890f48e5619b",
                 "verification/libgphoto2-ax203-README.ax203-compression"),
            ("libgphoto2", "libgphoto2-2.5.34/camlibs/pentax/js0n.c"):
                ("9255ff6615a79b241f6a9e064cae3aaf638152d31cb1cef8cb8cb716e5af4234",
                 "verification/libgphoto2-pentax-js0n.c"),
            ("pkgconf", "pkgconf-3.0.11/AUTHORS"):
                ("8b3dbc024558bb120b3db6b6d37bf23e38603165a810013ca3539bc7fbdadcd9",
                 "verification/pkgconf-AUTHORS"),
        }
        for (name, member), (checksum, destination) in expected.items():
            matches = [(digest, copies) for package, source, digest, copies in common.NOTICES
                       if (package, source) == (name, member)]
            self.assertEqual(len(matches), 1, member)
            self.assertEqual(matches[0][0], checksum)
            self.assertIn(destination, matches[0][1])

    def test_manifest_rejects_changed_version_and_duplicate(self):
        records = json.loads(common.SOURCES.read_text(encoding="utf-8"))
        manifest = self.root / "sources.json"
        with mock.patch.object(common, "SOURCES", manifest):
            records[0]["versions"]["stable"] = "99.0"
            manifest.write_text(json.dumps(records), encoding="utf-8")
            with self.assertRaises(common.CheckError):
                common.load_sources()
            records[0]["versions"]["stable"] = common.VERSIONS["pkgconf"]
            records.append(records[0])
            manifest.write_text(json.dumps(records), encoding="utf-8")
            with self.assertRaises(common.CheckError):
                common.load_sources()
            records.pop()
            records[0]["license"] = "unknown"
            manifest.write_text(json.dumps(records), encoding="utf-8")
            with self.assertRaises(common.CheckError):
                common.load_sources()

    def test_archive_hash_fails_closed(self):
        path = self.root / "archive"
        path.write_bytes(b"reviewed input")
        checksum = hashlib.sha256(b"reviewed input").hexdigest()
        common.check_archive(path, checksum)
        with self.assertRaises(common.CheckError):
            common.check_archive(path, "0" * 64)
        with self.assertRaises(common.CheckError):
            common.check_archive(self.root / "missing", checksum)

    def test_seed_validates_all_inputs_before_copying(self):
        inputs = self.root / "inputs"
        cache = self.root / "archive-cache"
        inputs.mkdir()
        (inputs / "one.tar.xz").write_bytes(b"one")
        records = {
            "one": {"filename": "one.tar.xz", "checksum": hashlib.sha256(b"one").hexdigest(), "version": "1"},
            "two": {"filename": "two.tar.xz", "checksum": hashlib.sha256(b"two").hexdigest(), "version": "2"},
        }
        with mock.patch.object(common, "ARCHIVES", cache), contextlib.redirect_stdout(io.StringIO()):
            with self.assertRaises(common.CheckError):
                build.seed_archives(records, inputs)
            self.assertFalse(cache.exists())
            (inputs / "two.tar.xz").write_bytes(b"two")
            build.seed_archives(records, inputs)
            self.assertEqual((cache / "one.tar.xz").read_bytes(), b"one")
            (cache / "one.tar.xz").write_bytes(b"tampered")
            with self.assertRaises(common.CheckError):
                build.seed_archives(records, inputs)

    def test_source_archive_and_notice_copy_reject_symlinks(self):
        inputs = self.root / "inputs"
        inputs.mkdir()
        target = self.root / "actual"
        target.write_bytes(b"data")
        (inputs / "one.tar.xz").symlink_to(target)
        record = {"one": {"filename": "one.tar.xz", "checksum": hashlib.sha256(b"data").hexdigest(), "version": "1"}}
        with mock.patch.object(common, "ARCHIVES", self.root / "cache"):
            with self.assertRaises(common.CheckError):
                build.seed_archives(record, inputs)
        (inputs / "linked-dir").symlink_to(self.root, target_is_directory=True)
        with self.assertRaises(common.CheckError):
            common.reject_symlinks_between(inputs, inputs / "linked-dir" / "actual")

    def test_notice_copy_preserves_matching_and_rejects_conflicts(self):
        sources = self.root / "sources"
        prefix = self.root / "prefix"
        (sources / "package").mkdir(parents=True)
        prefix.mkdir()
        (sources / "package/COPYING").write_bytes(b"notice")
        notices = (("package", "package/COPYING", hashlib.sha256(b"notice").hexdigest(),
                    ("verification/COPYING",)),)
        with mock.patch.object(common, "PREFIX", prefix), mock.patch.object(common, "NOTICES", notices):
            build.install_notices(sources)
            build.install_notices(sources)
            result = prefix / "verification/COPYING"
            self.assertEqual(result.read_bytes(), b"notice")
            result.write_bytes(b"different")
            with self.assertRaises(common.CheckError):
                build.install_notices(sources)


class VerificationTests(LocalFixture):
    def test_each_additional_notice_is_installed_and_tampering_fails(self):
        prefix = self.root / "prefix"
        sources = self.root / "sources"
        archives = self.root / "archives"
        (prefix / "verification").mkdir(parents=True)
        (sources / "package").mkdir(parents=True)
        archives.mkdir()
        manifest = self.root / "sources.json"
        manifest.write_text("[]\n", encoding="utf-8")
        (prefix / "verification/sources.json").write_bytes(manifest.read_bytes())
        names = ("tinyjpeg.c", "jidctflt.c", "README.ax203-compression", "js0n.c", "AUTHORS")
        payloads = {name: f"upstream {name}\n".encode() for name in names}
        for name, payload in payloads.items():
            (sources / "package" / name).write_bytes(payload)
        notices = tuple(("package", f"package/{name}", hashlib.sha256(payloads[name]).hexdigest(),
                         (f"verification/{name}",)) for name in names)
        archive_path = archives / "package.tar.bz2"
        with tarfile.open(archive_path, "w:bz2") as archive:
            for name, payload in payloads.items():
                entry = tarfile.TarInfo(f"package/{name}")
                entry.size = len(payload)
                archive.addfile(entry, io.BytesIO(payload))
        records = {"package": {"filename": archive_path.name, "checksum": common.sha256(archive_path)}}
        with (mock.patch.object(common, "PREFIX", prefix), mock.patch.object(common, "ARCHIVES", archives),
              mock.patch.object(common, "SOURCES", manifest), mock.patch.object(common, "NOTICES", notices),
              contextlib.redirect_stdout(io.StringIO())):
            build.install_notices(sources)
            verify.verify_sources_and_notices(records, True)
            for name, payload in payloads.items():
                with self.subTest(name=name):
                    installed = prefix / "verification" / name
                    self.assertEqual(installed.read_bytes(), payload)
                    installed.write_bytes(b"altered")
                    with self.assertRaises(common.CheckError):
                        verify.verify_sources_and_notices(records, True)
                    installed.write_bytes(payload)

    def test_pc_prefix_and_escaped_spaced_flags(self):
        prefix = self.root / "a spaced prefix"
        pc_dir = prefix / "lib/pkgconfig"
        pc_dir.mkdir(parents=True)
        (prefix / "include/gphoto2").mkdir(parents=True)
        for name, version in verify.PC_VERSIONS.items():
            (pc_dir / f"{name}.pc").write_text(f"prefix={prefix}\nVersion: {version}\n", encoding="utf-8")

        style = {"escaped": False}

        def fake_command(args, env, cwd=None):
            option = args[1]
            if option == "--version":
                return "3.0.11"
            if option == "--modversion":
                return verify.PC_VERSIONS[args[2]]
            if option.startswith("--variable="):
                variable, name = option.split("=", 1)[1], args[2]
                if variable == "prefix":
                    return str(prefix)
                if variable in ("libdir", "includedir"):
                    return str(prefix / ("lib" if variable == "libdir" else "include"))
                if variable == "driverdir":
                    return str(prefix / (verify.CAMLIBDIR if name == "libgphoto2" else verify.IOLIBDIR))
            def formatted(path):
                return shlex.quote(str(path)) if style["escaped"] else str(path)
            if option == "--cflags":
                return (f"-I{formatted(prefix / 'include')} -I{formatted(prefix / 'include/gphoto2')} "
                        f"-L{formatted(prefix / 'lib')} -lgphoto2 -lgphoto2_port -lm")
            self.fail(f"Unexpected fake pkg-config invocation: {args}")

        with mock.patch.object(common, "PREFIX", prefix), mock.patch.object(verify, "command", fake_command):
            with contextlib.redirect_stdout(io.StringIO()):
                verify.verify_pkgconfig({})
                style["escaped"] = True
                verify.verify_pkgconfig({})
            bad = pc_dir / "libgphoto2.pc"
            bad.write_text("prefix=/old/location\n", encoding="utf-8")
            with self.assertRaises(common.CheckError):
                verify.verify_pkgconfig({})

    def test_search_flags_reject_unexpected_extra_paths(self):
        expected = ["-I/a prefix/include", "-I/a prefix/include/gphoto2"]
        verify.check_search_flags(" ".join(expected), expected, "include")
        escaped = " ".join("-I" + shlex.quote(value[2:]) for value in expected)
        verify.check_search_flags(escaped, expected, "include")
        with self.assertRaises(common.CheckError):
            verify.check_search_flags(" ".join(expected) + " -I/outside", expected, "include")

    def test_symlink_audit_rejects_escape_and_dangling_links(self):
        prefix = self.root / "prefix"
        prefix.mkdir()
        (prefix / "inside").write_bytes(b"x")
        (prefix / "good").symlink_to("inside")
        with mock.patch.object(common, "PREFIX", prefix), contextlib.redirect_stdout(io.StringIO()):
            files = verify.check_symlinks_and_collect_files()
            self.assertIn(prefix / "inside", files)
            outside = self.root / "outside"
            outside.write_bytes(b"x")
            (prefix / "escape").symlink_to(outside)
            with self.assertRaises(common.CheckError):
                verify.check_symlinks_and_collect_files()

    def test_symlink_audit_rejects_dangling_link(self):
        prefix = self.root / "prefix"
        prefix.mkdir()
        (prefix / "missing-link").symlink_to("missing")
        with mock.patch.object(common, "PREFIX", prefix), contextlib.redirect_stdout(io.StringIO()):
            with self.assertRaises(common.CheckError):
                verify.check_symlinks_and_collect_files()

    def test_local_paths_reject_traversal_and_symlink_escape(self):
        prefix = self.root / "prefix"
        prefix.mkdir()
        (prefix / "lib").mkdir()
        (prefix / "lib/library.dylib").write_bytes(b"x")
        outside = self.root / "outside"
        outside.write_bytes(b"x")
        (prefix / "escape").symlink_to(outside)
        with mock.patch.object(common, "PREFIX", prefix):
            self.assertTrue(verify.local_or_system(str(prefix / "lib/library.dylib")))
            self.assertTrue(verify.local_or_system("/usr/lib/libSystem.B.dylib"))
            self.assertFalse(verify.local_or_system(str(prefix / "escape")))
            self.assertFalse(verify.local_or_system(str(prefix / ".." / "outside")))
            self.assertFalse(verify.local_or_system("@rpath/library.dylib"))
            self.assertFalse(verify.local_or_system("/usr/lib/../../private/file"))

    def test_otool_and_deployment_metadata_parsing(self):
        text = ("/a spaced/prefix/lib/test.dylib:\n"
                "\t/a spaced/prefix/lib/test.dylib (compatibility version 1.0.0, current version 1.0.0)\n"
                "\t/usr/lib/libSystem.B.dylib (compatibility version 1.0.0, current version 1.0.0)")
        self.assertEqual(verify.parse_otool_dependencies(text),
                         ["/a spaced/prefix/lib/test.dylib", "/usr/lib/libSystem.B.dylib"])
        load = "header\nLoad command 1\n      cmd LC_BUILD_VERSION\n platform 1\n minos 14.0\n"
        verify.check_build_version(load, Path("example"))
        with self.assertRaises(common.CheckError):
            verify.check_build_version(load.replace("14.0", "13.0"), Path("example"))
        with self.assertRaises(common.CheckError):
            verify.check_build_version(load.replace("platform 1", "platform 2"), Path("example"))

    def test_installed_notice_and_archive_checked_together(self):
        prefix = self.root / "prefix"
        archives = self.root / "archives"
        (prefix / "verification").mkdir(parents=True)
        archives.mkdir()
        manifest = self.root / "sources.json"
        manifest.write_text("[]\n", encoding="utf-8")
        (prefix / "verification/sources.json").write_bytes(manifest.read_bytes())
        payload = b"upstream notice"
        (prefix / "verification/COPYING").write_bytes(payload)
        archive_path = archives / "package.tar.bz2"
        with tarfile.open(archive_path, "w:bz2") as archive:
            entry = tarfile.TarInfo("package/COPYING")
            entry.size = len(payload)
            archive.addfile(entry, io.BytesIO(payload))
        records = {"package": {"filename": archive_path.name, "checksum": common.sha256(archive_path)}}
        notices = (("package", "package/COPYING", hashlib.sha256(payload).hexdigest(), ("verification/COPYING",)),)
        with (mock.patch.object(common, "PREFIX", prefix), mock.patch.object(common, "ARCHIVES", archives),
              mock.patch.object(common, "SOURCES", manifest), mock.patch.object(common, "NOTICES", notices),
              contextlib.redirect_stdout(io.StringIO())):
            verify.verify_sources_and_notices(records, True)
            (prefix / "verification/COPYING").write_bytes(b"changed")
            with self.assertRaises(common.CheckError):
                verify.verify_sources_and_notices(records, True)

    def test_missing_archives_are_only_optional_without_strict_flag(self):
        prefix = self.root / "prefix"
        archives = self.root / "archives"
        (prefix / "verification").mkdir(parents=True)
        archives.mkdir()
        manifest = self.root / "sources.json"
        manifest.write_text("[]\n", encoding="utf-8")
        (prefix / "verification/sources.json").write_bytes(manifest.read_bytes())
        payload = b"pinned installed notice"
        (prefix / "verification/COPYING").write_bytes(payload)
        records = {"package": {"filename": "absent.tar.xz", "checksum": "0" * 64}}
        notices = (("package", "package/COPYING", hashlib.sha256(payload).hexdigest(), ("verification/COPYING",)),)
        with (mock.patch.object(common, "PREFIX", prefix), mock.patch.object(common, "ARCHIVES", archives),
              mock.patch.object(common, "SOURCES", manifest), mock.patch.object(common, "NOTICES", notices),
              contextlib.redirect_stdout(io.StringIO()) as output):
            verify.verify_sources_and_notices(records, False)
            self.assertIn("absent.tar.xz", output.getvalue())
            with self.assertRaises(common.CheckError):
                verify.verify_sources_and_notices(records, True)

    def test_module_baseline_rejects_missing_and_extra(self):
        prefix = self.root / "prefix"
        tools = self.root / "tools"
        tools.mkdir()
        expected = [f"{verify.CAMLIBDIR.removeprefix('lib/')}/ptp2.so",
                    f"{verify.IOLIBDIR.removeprefix('lib/')}/usb1.so"]
        record = "\n".join(expected) + "\n"
        (tools / "expected-modules.txt").write_text(record, encoding="utf-8")
        (prefix / "verification").mkdir(parents=True)
        (prefix / "verification/expected-modules.txt").write_text(record, encoding="utf-8")
        first = prefix / "lib" / expected[0]
        first.parent.mkdir(parents=True, exist_ok=True)
        first.write_bytes(b"fixture")
        with mock.patch.object(common, "PREFIX", prefix), mock.patch.object(common, "TOOLS", tools):
            with self.assertRaises(common.CheckError):
                verify.verify_module_list()
            second = prefix / "lib" / expected[1]
            second.parent.mkdir(parents=True, exist_ok=True)
            second.write_bytes(b"fixture")
            with contextlib.redirect_stdout(io.StringIO()):
                verify.verify_module_list()
            (prefix / verify.CAMLIBDIR / "extra.so").write_bytes(b"fixture")
            with self.assertRaises(common.CheckError):
                verify.verify_module_list()

    def test_build_only_rejects_whitespace(self):
        root = self.root / "root with space"
        with (mock.patch.object(common, "ROOT", root), mock.patch.object(common, "LOCAL", root / ".local"),
              mock.patch.object(common, "PREFIX", root / ".local/gphoto"),
              mock.patch.object(common, "CACHE", root / ".local/gphoto-build"),
              mock.patch.object(common, "ARCHIVES", root / ".local/gphoto-build/archives")):
            common.check_local_paths()
            with self.assertRaises(common.CheckError):
                common.check_local_paths(reject_whitespace=True)

    def test_build_record_rejects_a_moved_prefix(self):
        prefix = self.root / "prefix"
        (prefix / "verification").mkdir(parents=True)
        path = prefix / "verification/build.json"
        record = {
            "architecture": "arm64", "macos_deployment_target": "14.0", "prefix": str(prefix),
            "versions": common.VERSIONS, "camlibs": "standard,-docupen,-lumix",
            "port_modules": ["disk", "ptpip", "usb1"],
        }
        path.write_text(json.dumps(record), encoding="utf-8")
        with mock.patch.object(common, "PREFIX", prefix), contextlib.redirect_stdout(io.StringIO()):
            verify.verify_build_record()
            record["prefix"] = "/old/prefix"
            path.write_text(json.dumps(record), encoding="utf-8")
            with self.assertRaises(common.CheckError):
                verify.verify_build_record()


if __name__ == "__main__":
    unittest.main()
