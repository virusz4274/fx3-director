"""Offline tests: fake GitHub responses and disposable installation fixtures only."""

import copy
import json
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest
from unittest.mock import patch

import check


class FixtureTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.here = self.root / "tools/camera-updates"
        self.here.mkdir(parents=True)
        self.vendor = self.root / "Helpers/Blackmagic/vendor"
        self.folder = self.vendor / "cineremote"
        self.gphoto = self.root / ".local/gphoto"
        self.commit = "a" * 40
        self.tree_id = "b" * 40
        self.pin = dict(project=check.CINE, tag="v1.1.12", commit=self.commit)

        self.contents = {name: ("fixture " + name + "\n").encode() for name in check.FILES}
        self.contents["__init__.py"] = b'__version__ = "1.1.12"\n'
        self.contents["LICENSE"] = b"fixture CineRemote MIT notice\n"
        for name, data in self.contents.items():
            path = self.folder / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(data)
        (self.vendor / "cineremote.json").write_text(json.dumps(self.pin))

        self.requirements = b"fixture-dependency==1.0\n"
        self.entries = {check.source_path(name): check.blob_id(data)
                        for name, data in self.contents.items()}
        self.entries["requirements.txt"] = check.blob_id(self.requirements)
        api_root = "https://api.github.com/repos/"
        self.cine_release = api_root + check.CINE + "/releases/latest"
        self.usb_release = api_root + check.USB + "/releases/latest"
        self.revision = api_root + check.CINE + "/commits/v1.1.12"
        self.tree = api_root + check.CINE + "/git/trees/" + self.tree_id + "?recursive=1"
        self.responses = {
            self.cine_release: dict(tag_name="v1.1.12", draft=False, prerelease=False),
            self.usb_release: dict(tag_name="v2.5.34", draft=False, prerelease=False),
            self.revision: {"sha": self.commit, "commit": {"tree": {"sha": self.tree_id}}},
            self.tree: {"sha": self.tree_id, "truncated": False, "tree": []},
        }
        self.refresh_tree()
        self.raw_root = "https://raw.githubusercontent.com/" + check.CINE + "/" + self.commit + "/"
        self.raw = {self.raw_root + check.source_path(name): data for name, data in self.contents.items()}
        self.raw[self.raw_root + "requirements.txt"] = self.requirements

        self.records = [
            {"name": "another dependency"},
            {"name": "libgphoto2", "versions": {"stable": "2.5.34"},
             "license": "LGPL-2.1-or-later",
             "source": {"url": "https://example.org/libgphoto2-2.5.34.tar.bz2",
                        "checksum": "c" * 64}},
        ]
        self.record_file = self.gphoto / "verification/sources.json"
        self.record_file.parent.mkdir(parents=True)
        self.write_records()
        self.pc = self.gphoto / "lib/pkgconfig/libgphoto2.pc"
        self.pc.parent.mkdir(parents=True)
        self.pc.write_text("Name: libgphoto2\nVersion: 2.5.34\n")
        self.archived_notice = self.gphoto / "verification/libgphoto2-COPYING"
        self.installed_notice = self.gphoto / "share/doc/libgphoto2/COPYING"
        self.installed_notice.parent.mkdir(parents=True)
        self.archived_notice.write_bytes(b"fixture LGPL notice\n")
        self.installed_notice.write_bytes(b"fixture LGPL notice\n")

        for name, value in (("ROOT", self.root), ("HERE", self.here),
                            ("APP_VENDOR", self.vendor), ("GPHOTO", self.gphoto)):
            mocked = patch.object(check, name, value)
            mocked.start()
            self.addCleanup(mocked.stop)
        no_network = patch("check.subprocess.check_output", side_effect=AssertionError("network is disabled in tests"))
        no_network.start()
        self.addCleanup(no_network.stop)
        mocked_fetch = patch("check.fetch", side_effect=self.fake_fetch)
        self.fetch = mocked_fetch.start()
        self.addCleanup(mocked_fetch.stop)

    def refresh_tree(self):
        self.responses[self.tree]["tree"] = [
            dict(path=path, sha=sha, type="blob", mode="100644") for path, sha in self.entries.items()
        ]

    def write_records(self):
        self.record_file.write_text(json.dumps(self.records))

    def fake_fetch(self, url):
        if url in self.responses:
            return json.dumps(self.responses[url]).encode()
        if url in self.raw:
            return self.raw[url]
        raise AssertionError("Unexpected network request: " + url)

    @patch("builtins.print")
    def test_current_end_to_end_resolves_commit_then_tree(self, output):
        self.assertEqual(check.main([]), 0)
        urls = [call.args[0] for call in self.fetch.call_args_list]
        self.assertEqual(urls, [self.cine_release, self.revision, self.tree, self.usb_release])
        self.assertIn("Verified 12 CineRemote files", str(output.call_args_list))
        self.assertFalse((self.here / ".checks").exists())

    @patch("builtins.print")
    def test_update_available_and_one_failure_still_checks_both(self, output):
        self.responses[self.cine_release]["tag_name"] = "v1.1.13"
        self.assertEqual(check.main([]), 1)
        self.fetch.reset_mock()
        self.pc.write_text("Version: 2.5.340\n")
        self.assertEqual(check.main([]), 2)
        self.assertIn(self.cine_release, [call.args[0] for call in self.fetch.call_args_list])
        self.assertIn(self.usb_release, [call.args[0] for call in self.fetch.call_args_list])
        self.assertIn("UNVERIFIED", str(output.call_args_list))

    @patch("builtins.print")
    def test_failed_network_check_still_checks_other_project(self, output):
        def offline_cine(url):
            if url == self.cine_release:
                raise subprocess.CalledProcessError(22, "curl")
            return self.fake_fetch(url)
        self.fetch.side_effect = offline_cine
        self.assertEqual(check.main([]), 2)
        urls = [call.args[0] for call in self.fetch.call_args_list]
        self.assertIn(self.usb_release, urls)
        self.assertIn("UNVERIFIED", str(output.call_args_list))

    @patch("builtins.print")
    def test_malformed_tree_response_still_checks_other_project(self, output):
        self.responses[self.tree] = ["not a tree"]
        self.assertEqual(check.main([]), 2)
        self.assertIn("Invalid CineRemote source tree response", str(output.call_args_list))
        self.assertIn(self.usb_release, [call.args[0] for call in self.fetch.call_args_list])

    @patch("builtins.print")
    def test_local_drift_fails_main_without_staging(self, output):
        (self.folder / "LICENSE").write_text("altered")
        self.assertEqual(check.main(["--stage-cineremote"]), 2)
        self.assertFalse((self.here / ".checks").exists())
        self.assertIn("LICENSE", str(output.call_args_list))
        self.assertIn(self.usb_release, [call.args[0] for call in self.fetch.call_args_list])

    @patch("builtins.print")
    def test_numeric_release_comparison(self, _):
        with patch("check.stable", return_value="v1.1.12"):
            self.assertEqual(check.check(check.CINE, lambda: "1.1.12")[1], 0)
            self.assertEqual(check.check(check.CINE, lambda: "v1.1.9")[1], 1)
            with self.assertRaisesRegex(ValueError, "ahead"):
                check.check(check.CINE, lambda: "v1.1.13")

    def test_rejects_draft_prerelease_and_unsafe_versions(self):
        for release in (
            dict(tag_name="v1.1.13", draft=True, prerelease=False),
            dict(tag_name="v1.1.13", draft=False, prerelease=True),
            dict(tag_name="v1.1.13-beta", draft=False, prerelease=False),
            dict(tag_name="../v1.1.13", draft=False, prerelease=False),
            dict(tag_name="v１.1.13", draft=False, prerelease=False),
        ):
            with self.subTest(release=release), patch("check.api", return_value=release):
                with self.assertRaises(ValueError):
                    check.stable(check.CINE)
        with self.assertRaises(ValueError):
            check.version("v" + "1" * 65 + ".1.1")

    def test_tree_must_be_complete_consistent_and_unambiguous(self):
        original = copy.deepcopy(self.responses[self.tree])
        mutations = (
            lambda tree: tree.update(truncated=True),
            lambda tree: tree.update(sha="0" * 40),
            lambda tree: tree.update(tree="not a list"),
            lambda tree: tree["tree"].append(copy.deepcopy(tree["tree"][0])),
            lambda tree: tree["tree"][0].update(sha="not a git object"),
            lambda tree: tree["tree"][0].update(mode="120000"),
        )
        for mutate in mutations:
            with self.subTest(mutation=mutate):
                self.responses[self.tree] = copy.deepcopy(original)
                mutate(self.responses[self.tree])
                with self.assertRaises(ValueError):
                    check.files_at(self.pin["tag"])

    def test_ref_must_resolve_to_recorded_commit(self):
        self.responses[self.revision]["sha"] = "d" * 40
        with self.assertRaisesRegex(ValueError, "recorded commit"):
            check.cine_pin()

    def test_missing_upstream_object_is_unverified(self):
        del self.entries["LICENSE"]
        self.refresh_tree()
        with self.assertRaisesRegex(ValueError, "upstream.*LICENSE"):
            check.cine_pin()

    def test_invalid_pin_fails_before_upstream_lookup(self):
        self.pin["project"] = "someone/else"
        (self.vendor / "cineremote.json").write_text(json.dumps(self.pin))
        with self.assertRaisesRegex(ValueError, "pin"):
            check.cine_pin()
        self.fetch.assert_not_called()

    def test_changed_missing_extra_and_linked_files_are_rejected(self):
        for change in ("changed", "missing", "extra", "symlink"):
            with self.subTest(change=change), tempfile.TemporaryDirectory(dir=self.root) as temporary:
                vendor = Path(temporary) / "vendor"
                ignored = shutil.ignore_patterns("LICENSE") if change in ("missing", "symlink") else None
                shutil.copytree(self.vendor, vendor, ignore=ignored)
                folder = vendor / "cineremote"
                if change == "changed":
                    (folder / "LICENSE").write_text("different notice")
                elif change == "extra":
                    (folder / "unreviewed.py").write_text("unreviewed")
                elif change == "symlink":
                    (folder / "LICENSE").symlink_to(self.folder / "LICENSE")
                with patch.object(check, "APP_VENDOR", vendor):
                    with self.assertRaisesRegex(ValueError, "FX3 Director:.*(LICENSE|unreviewed|symlink)"):
                        check.cine_pin()

    def test_vendor_parent_symlink_is_rejected_before_lookup(self):
        alias = self.root / "alias"
        alias.symlink_to(self.vendor.parent, target_is_directory=True)
        with patch.object(check, "APP_VENDOR", alias / "vendor"):
            with self.assertRaisesRegex(ValueError, "vendor path contains a symlink"):
                check.cine_pin()
        self.fetch.assert_not_called()

    def test_version_mismatch_fails_even_if_upstream_object_matches(self):
        self.contents["__init__.py"] = b'__version__ = "1.1.99"\n'
        (self.folder / "__init__.py").write_bytes(self.contents["__init__.py"])
        self.entries[check.source_path("__init__.py")] = check.blob_id(self.contents["__init__.py"])
        self.refresh_tree()
        with self.assertRaisesRegex(ValueError, "version and pin disagree"):
            check.cine_pin()

    @patch("builtins.print")
    def test_python_cache_is_ignored(self, _):
        cache = self.folder / "__pycache__"
        cache.mkdir()
        (cache / "module.pyc").write_bytes(b"cache")
        self.assertEqual(check.cine_pin(), self.pin["tag"])

    def test_libgphoto_record_version_and_notices(self):
        self.assertEqual(check.usb_pin(), "2.5.34")
        self.pc.write_text("Version: 2.5.34\nVersion: 2.5.35\n")
        with self.assertRaisesRegex(ValueError, "source record disagree"):
            check.usb_pin()
        self.pc.write_text("Version: 2.5.34\n")
        self.installed_notice.write_bytes(b"different notice")
        with self.assertRaisesRegex(ValueError, "notices"):
            check.usb_pin()
        self.installed_notice.write_bytes(b"")
        self.archived_notice.write_bytes(b"")
        with self.assertRaisesRegex(ValueError, "notices"):
            check.usb_pin()

    @patch("builtins.print")
    def test_missing_libgphoto_notice_fails_the_full_check(self, output):
        with tempfile.TemporaryDirectory(dir=self.root) as temporary:
            gphoto = Path(temporary) / "gphoto"
            shutil.copytree(self.gphoto, gphoto, ignore=shutil.ignore_patterns("COPYING"))
            with patch.object(check, "GPHOTO", gphoto):
                self.assertEqual(check.main([]), 2)
        self.assertIn("UNVERIFIED", str(output.call_args_list))

    def test_libgphoto_requires_one_valid_source_pin_and_licence(self):
        original = copy.deepcopy(self.records)
        mutations = (
            lambda records: records.pop(),
            lambda records: records.append(copy.deepcopy(records[-1])),
            lambda records: records[-1]["source"].update(checksum="bad"),
            lambda records: records[-1]["source"].update(url="http://example.org/archive"),
            lambda records: records[-1]["source"].update(url="https://user@example.org/archive"),
            lambda records: records[-1].update(license="unknown"),
            lambda records: records[-1]["versions"].update(stable="2.5.34-beta"),
        )
        for mutate in mutations:
            with self.subTest(mutation=mutate):
                self.records = copy.deepcopy(original)
                mutate(self.records)
                self.write_records()
                with self.assertRaises(ValueError):
                    check.usb_pin()

    @patch("builtins.print")
    def test_staging_is_isolated_and_checks_downloaded_objects(self, _):
        before = {name: (self.folder / name).read_bytes() for name in check.FILES}
        self.assertEqual(check.main(["--stage-cineremote"]), 0)
        candidates = list((self.here / ".checks").iterdir())
        self.assertEqual(len(candidates), 1)
        candidate = candidates[0]
        self.assertEqual(json.loads((candidate / "cineremote.json").read_bytes()), self.pin)
        self.assertEqual((candidate / "upstream-requirements.txt").read_bytes(), self.requirements)
        for name, data in before.items():
            self.assertEqual((candidate / "cineremote" / name).read_bytes(), data)
            self.assertEqual((self.folder / name).read_bytes(), data)

    @patch("builtins.print")
    def test_staging_uses_latest_release_not_the_installed_commit(self, _):
        self.responses[self.cine_release]["tag_name"] = "v1.1.13"
        commit, tree_id = "d" * 40, "e" * 40
        contents = dict(self.contents)
        contents["__init__.py"] = b'__version__ = "1.1.13"\n'
        entries = {check.source_path(name): check.blob_id(data) for name, data in contents.items()}
        entries["requirements.txt"] = check.blob_id(self.requirements)
        api_root = "https://api.github.com/repos/" + check.CINE + "/"
        self.responses[api_root + "commits/v1.1.13"] = {
            "sha": commit, "commit": {"tree": {"sha": tree_id}},
        }
        self.responses[api_root + "git/trees/" + tree_id + "?recursive=1"] = {
            "sha": tree_id, "truncated": False,
            "tree": [dict(path=path, sha=sha, type="blob", mode="100644")
                     for path, sha in entries.items()],
        }
        raw_root = "https://raw.githubusercontent.com/" + check.CINE + "/" + commit + "/"
        self.raw.update({raw_root + check.source_path(name): data for name, data in contents.items()})
        self.raw[raw_root + "requirements.txt"] = self.requirements

        self.assertEqual(check.main(["--stage-cineremote"]), 1)
        candidate, = (self.here / ".checks").iterdir()
        self.assertEqual(json.loads((candidate / "cineremote.json").read_bytes()),
                         dict(project=check.CINE, tag="v1.1.13", commit=commit))
        self.assertEqual((candidate / "cineremote/__init__.py").read_bytes(), contents["__init__.py"])
        self.assertEqual((self.folder / "__init__.py").read_bytes(), self.contents["__init__.py"])

    @patch("builtins.print")
    def test_failed_stage_is_not_promoted_and_other_project_is_checked(self, _):
        self.raw[self.raw_root + "LICENSE"] = b"tampered upstream response"
        self.assertEqual(check.main(["--stage-cineremote"]), 2)
        candidate, = (self.here / ".checks").iterdir()
        self.assertFalse((candidate / "cineremote.json").exists())
        self.assertEqual((self.folder / "LICENSE").read_bytes(), self.contents["LICENSE"])
        self.assertIn(self.usb_release, [call.args[0] for call in self.fetch.call_args_list])

    def test_unsafe_tag_and_symlinked_review_directory_are_rejected(self):
        with self.assertRaisesRegex(ValueError, "stable version"):
            check.stage("../../outside")
        self.fetch.assert_not_called()
        self.assertFalse((self.here / ".checks").exists())
        outside = self.root / "outside"
        outside.mkdir()
        (self.here / ".checks").symlink_to(outside, target_is_directory=True)
        with self.assertRaisesRegex(ValueError, "symlink"):
            check.stage("v1.1.12")
        self.assertEqual(list(outside.iterdir()), [])

    def test_unsafe_approved_source_path_cannot_escape_staging(self):
        with patch.object(check, "FILES", (*check.FILES, "../../outside.py")):
            with self.assertRaisesRegex(ValueError, "Unsafe CineRemote source path"):
                check.stage("v1.1.12")
        self.assertFalse((self.here / ".checks").exists())
        self.assertFalse((self.root / "outside.py").exists())

    def test_staging_requires_pinned_upstream_requirements(self):
        del self.entries["requirements.txt"]
        self.refresh_tree()
        with self.assertRaisesRegex(ValueError, "requirements.txt"):
            check.stage("v1.1.12")
        self.assertFalse((self.here / ".checks").exists())


class RepositoryTests(unittest.TestCase):
    def test_git_blob_id_known_vector(self):
        self.assertEqual(check.blob_id(b"hello\n"), "ce013625030ba8dba906f756967f9e9ca394464a")

    def test_fetch_uses_bounded_https_without_shell(self):
        with patch("check.subprocess.check_output", return_value=b"response") as curl:
            self.assertEqual(check.fetch("https://example.org/file"), b"response")
        args = curl.call_args.args[0]
        self.assertEqual(args[:3], ["/usr/bin/curl", "-q", "-fsSL"])
        self.assertEqual(args[args.index("--proto") + 1], "=https")
        self.assertEqual(args[args.index("--proto-redir") + 1], "=https")
        self.assertIn("--max-time", args)
        self.assertIn("--max-filesize", args)
        self.assertFalse(curl.call_args.kwargs.get("shell", False))

    @patch("builtins.print")
    def test_canonical_vendor_and_pin_are_consistent_with_mocked_tree(self, _):
        root = Path(__file__).resolve().parents[2]
        self.assertEqual(check.ROOT, root)
        self.assertEqual(check.APP_VENDOR, root / "Helpers/Blackmagic/vendor")
        self.assertEqual(check.GPHOTO, root / ".local/gphoto")
        pin = json.loads((check.APP_VENDOR / "cineremote.json").read_bytes())
        folder = check.APP_VENDOR / "cineremote"
        entries = {check.source_path(name): check.blob_id((folder / name).read_bytes())
                   for name in check.FILES}
        with patch("check.files_at", return_value=(pin["commit"], entries)) as tree, \
                patch("check.subprocess.check_output", side_effect=AssertionError("network is disabled")):
            self.assertEqual(check.cine_pin(), pin["tag"])
            tree.assert_called_once_with(pin["tag"])


if __name__ == "__main__":
    unittest.main()
