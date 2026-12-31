"""Hardware-free regression tests for the staged and direct build scripts.

All app bundles, runtimes, model files and executables here are synthetic and
live in one TemporaryDirectory. Swift, signing, gPhoto and Gemma are stubbed;
these tests do not establish a real signature or hardware compatibility.
"""

import hashlib
import json
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import sys
import tempfile
import time
import unittest


PROJECT = Path(__file__).resolve().parents[2]
PACKAGER = PROJECT / "tools/gphoto/package-notices.py"
MACOS = sys.platform == "darwin" and Path("/bin/zsh").is_file()


@unittest.skipUnless(MACOS, "the production scripts require macOS and zsh")
class BuildScriptsTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory(prefix="fx3 build tests ")
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name).resolve() / "repository with spaces"
        self.root.mkdir()
        self.output = self.root / ".local/build"
        self.prefix = self.root / ".local/gphoto"
        self.models = self.root / ".local/models"
        self.python = self.root / ".local/blackmagic/bin/python"
        self.stubs = self.root / "stubs"
        self.sdk = self.root / "fake sdk"
        self.main_bin = self.root / "main binaries"
        self.photo_bin = self.root / "photo binaries"
        self.brew = self.root / "fake homebrew/opt"
        self.events = self.root / "events.log"
        for directory in (self.output, self.prefix / "bin", self.prefix / "lib/pkgconfig",
                          self.models, self.python.parent, self.stubs, self.sdk,
                          self.main_bin, self.photo_bin, self.brew):
            directory.mkdir(parents=True, exist_ok=True)
        for name in ("Credits.html", "LICENSE", "ACKNOWLEDGEMENTS.md"):
            self.write(name, f"synthetic {name}\n")
        self.setup_notice_fixture()
        self.setup_tools()
        self.setup_gemma()
        self.setup_phone()
        self.setup_scripts_and_models()
        self.environment = dict(os.environ)
        for key in (
            "STUDIO_APP_PATH", "STUDIO_ALLOW_COMPONENT_REMOVAL", "WITH_GPHOTO", "WITH_GEMMA",
            "BLACKMAGIC_PYTHON", "STUDIO_GEMMA_MODELS", "TEST_FAIL_SWIFT", "TEST_FAIL_CODESIGN",
            "TEST_BAD_LINK", "TEST_TAMPER_NOTICE", "TEST_RACE_PATH", "TEST_CHECK_CODE",
        ):
            self.environment.pop(key, None)
        self.environment.update({
            "PATH": str(self.stubs) + ":/usr/bin:/bin:/usr/sbin:/sbin",
            "TEST_ROOT": str(self.root),
            "TEST_BUILD_DIR": str(self.output),
            "TEST_SDK": str(self.sdk),
            "TEST_MAIN_BIN": str(self.main_bin),
            "TEST_PHOTO_BIN": str(self.photo_bin),
            "TEST_PKG_PREFIX": str(self.prefix),
            "TEST_BREW_OPT": str(self.brew),
            "TEST_EVENTS": str(self.events),
        })

    def write(self, relative, text, executable=False):
        path = self.root / relative
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text, encoding="utf-8")
        if executable:
            path.chmod(0o755)
        return path

    def setup_notice_fixture(self):
        # Synthetic bytes and hashes exercise the real packager without relying
        # on the user's local runtime, source archives or model weights.
        names = (
            "verification/pkgconf-COPYING", "verification/pkgconf-AUTHORS",
            "share/doc/pkgconf/AUTHORS", "verification/libtool-COPYING",
            "verification/libtool-COPYING.LIB", "share/libtool/ltdl.c",
            "verification/libusb-COPYING", "verification/libgphoto2-COPYING",
            "share/doc/libgphoto2/COPYING", "verification/libgphoto2-port-COPYING.LIB",
            "verification/libgphoto2-dimagev-COPYING", "share/doc/libgphoto2/AUTHORS",
            "share/doc/libgphoto2_port/AUTHORS", "verification/libgphoto2-ax203-tinyjpeg.c",
            "verification/libgphoto2-ax203-jidctflt.c",
            "verification/libgphoto2-ax203-README.ax203-compression",
            "share/doc/libgphoto2/camlibs/README.ax203-compression",
            "verification/libgphoto2-pentax-js0n.c",
        )
        records = []
        self.notice_bytes = {}
        for name in names:
            # The legacy root-level copy and canonical verification copy match.
            key = "gphoto-copying" if name in ("verification/libgphoto2-COPYING",
                                               "share/doc/libgphoto2/COPYING") else name
            data = ("synthetic notice: " + key + "\n").encode()
            path = self.prefix / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(data)
            self.notice_bytes[name] = data
            records.append(("fixture", name, hashlib.sha256(data).hexdigest(), (name,)))
        common = (
            "from pathlib import Path\n"
            "TOOLS = Path(__file__).resolve().parent\n"
            "ROOT = TOOLS.parent.parent\n"
            "LOCAL = ROOT / '.local'\n"
            "PREFIX = LOCAL / 'gphoto'\n"
            "NOTICES = " + repr(tuple(records)) + "\n"
        )
        self.write("tools/gphoto/common.py", common)
        self.write("tools/gphoto/verify.zsh", "#!/bin/zsh\nexit 0\n", executable=True)
        shutil.copyfile(PACKAGER, self.root / "tools/gphoto/package-notices.py")
        for name, content in (("sources.json", "[]\n"), ("expected-modules.txt", "fixture.so\n")):
            self.write("tools/gphoto/" + name, content)
            self.write(".local/gphoto/verification/" + name, content)
        self.write(".local/gphoto/lib/pkgconfig/libgphoto2.pc", "synthetic pc file\n")

    def setup_tools(self):
        self.write("stubs/xcrun", "#!/bin/sh\n"
                   "if [ \"$3\" = --show-sdk-version ]; then echo 15.0; "
                   "else printf '%s\\n' \"$TEST_SDK\"; fi\n", executable=True)
        self.write("stubs/swift", "#!/bin/sh\n"
                   "photo=0; show=0\n"
                   "for arg in \"$@\"; do\n"
                   "  [ \"$arg\" != --package-path ] || photo=1\n"
                   "  [ \"$arg\" != --show-bin-path ] || show=1\n"
                   "done\n"
                   "if [ \"$show\" = 1 ]; then\n"
                   "  if [ \"$photo\" = 1 ]; then printf '%s\\n' \"$TEST_PHOTO_BIN\"; "
                   "else printf '%s\\n' \"$TEST_MAIN_BIN\"; fi\n"
                   "  exit 0\n"
                   "fi\n"
                   "printf 'swift-build\\n' >> \"$TEST_EVENTS\"\n"
                   "[ \"${TEST_FAIL_SWIFT:-0}\" != 1 ] || exit 7\n"
                   "if [ -n \"${TEST_RACE_PATH:-}\" ] && [ ! -e \"$TEST_RACE_PATH\" ]; then\n"
                   "  case \"$TEST_RACE_PATH\" in \"$TEST_BUILD_DIR\"/*.app) ;; *) exit 21;; esac\n"
                   "  /bin/mkdir \"$TEST_RACE_PATH\"\n"
                   "  printf 'do not replace' > \"$TEST_RACE_PATH/sentinel\"\n"
                   "fi\n", executable=True)
        self.write("stubs/codesign", "#!/bin/sh\n"
                   "printf 'codesign %s\\n' \"$1\" >> \"$TEST_EVENTS\"\n"
                   "[ \"${TEST_FAIL_CODESIGN:-0}\" != 1 ] || exit 9\n"
                   "if [ \"${TEST_TAMPER_NOTICE:-0}\" = 1 ] && [ \"$1\" = --verify ]; then\n"
                   "  for last in \"$@\"; do :; done\n"
                   "  file=\"$last/Contents/Resources/GPhoto/verification/libusb-COPYING\"\n"
                   "  if [ -f \"$file\" ]; then printf 'tamper' >> \"$file\"; fi\n"
                   "fi\n", executable=True)
        pkg = ("#!/bin/sh\n"
               "case \"$1\" in\n"
               "  --exists) exit 0;;\n"
               "  --variable=prefix) printf '%s\\n' \"$TEST_PKG_PREFIX\";;\n"
               "  --modversion) echo 2.5.34;;\n"
               "  *) exit 1;;\n"
               "esac\n")
        self.write("stubs/pkg-config", pkg, executable=True)
        self.write(".local/gphoto/bin/pkg-config", pkg, executable=True)
        self.write("stubs/otool", "#!/bin/sh\n"
                   "if [ \"${TEST_BAD_LINK:-0}\" = 1 ]; then prefix='/old/Studio-Mac/.studio-gphoto'; "
                   "else prefix=\"$TEST_PKG_PREFIX\"; fi\n"
                   "printf '%s:\\n\\t%s/lib/libgphoto2.6.dylib (compatibility version 1, current version 1)\\n' \"$2\" \"$prefix\"\n"
                   "printf '\\t%s/lib/libgphoto2_port.12.dylib (compatibility version 1, current version 1)\\n' \"$prefix\"\n"
                   "printf '\\t/usr/lib/libSystem.B.dylib (compatibility version 1, current version 1)\\n'\n", executable=True)
        self.write("main binaries/FX3Director", "#!/bin/sh\nexit 0\n", executable=True)
        self.write("main binaries/StudioMCP", "#!/bin/sh\necho 'StudioMCP 1.0.0'\n", executable=True)
        self.write("photo binaries/StudioGPhoto", "#!/bin/sh\necho 2.5.34\n", executable=True)
        self.write(".local/blackmagic/bin/python", "#!/bin/sh\nexec /usr/bin/python3 \"$@\"\n", executable=True)

    def setup_gemma(self):
        packages = {
            "llama.cpp": ("1.2.0", "LICENSE", ["bin/llama-server"]),
            "ggml": ("1.3.0", "LICENSE", []),
            "libomp": ("23.1.8", "LICENSE.TXT", []),
            "openssl@4": ("4.1.1", "LICENSE.txt", []),
        }
        cellar = self.root / "fake homebrew/Cellar"
        for name, (version, notice, paths) in packages.items():
            version_dir = cellar / name / version
            version_dir.mkdir(parents=True)
            (version_dir / notice).write_text("synthetic notice " + name + "\n")
            for relative in paths:
                binary = version_dir / relative
                binary.parent.mkdir(parents=True, exist_ok=True)
                binary.write_text("#!/bin/sh\nexit 0\n")
                binary.chmod(0o755)
            (self.brew / name).symlink_to(version_dir, target_is_directory=True)
        package = (
            "import os\nfrom pathlib import Path\nimport shutil\nimport sys\n"
            "PACKAGES = " + repr(packages) + "\n"
            "if __name__ == '__main__':\n"
            "    contents = Path(sys.argv[1]) / 'Contents'\n"
            "    (contents / 'Frameworks').mkdir(parents=True, exist_ok=True)\n"
            "    notices = contents / 'Resources/Gemma'\n"
            "    notices.mkdir(parents=True, exist_ok=True)\n"
            "    for name, (_, notice, _) in PACKAGES.items():\n"
            "        shutil.copyfile(Path(os.environ['TEST_BREW_OPT']) / name / notice, notices / (name + '-LICENSE.txt'))\n"
            "    helper = contents / 'Helpers/StudioGemma'\n"
            "    helper.write_text('#!/bin/sh\\nif [ \"$1\" = --version ]; then echo \"build 13368, commit 7b923e60a\"; else echo \"MTL0: libggml-cpu-apple_m1.so\"; fi\\n')\n"
            "    helper.chmod(0o755)\n"
        )
        self.write("Helpers/Gemma/package.py", package)

    def setup_phone(self):
        modules = (
            "requirements-mac.lock", "vendor/cineremote.json", "vendor/cineremote/LICENSE",
            "vendor/cineremote/__init__.py", "vendor/cineremote/proto_msgs.py",
            "vendor/cineremote/rtc_compat.py", "vendor/cineremote/session.py",
            "vendor/cineremote/signaling.py", "vendor/cineremote/proto/camera_control.proto",
            "vendor/cineremote/proto/common.proto", "vendor/cineremote/proto/main_messages.proto",
            "vendor/cineremote/proto/media_sync.proto", "vendor/cineremote/proto/settings.proto",
            "vendor/cineremote/proto/schema.pb",
        )
        for name in modules:
            self.write("Helpers/Blackmagic/" + name, "synthetic " + name + "\n")
        self.write("Helpers/Blackmagic/bridge.py", "import sys\n"
                   "assert sys.argv[1:] == ['--check']\nprint('synthetic bridge ready')\n")
        self.write("Sources/StudioMCP/MCPServer.swift", 'static let version = "1.0.0"\n')

    def setup_scripts_and_models(self):
        direct = (PROJECT / "build.sh").read_text().replace("/opt/homebrew/opt", str(self.brew))
        wrapper = (PROJECT / "build-studio.zsh").read_text().replace("/opt/homebrew/opt", str(self.brew))
        wrapper = wrapper.replace('"/usr/bin/otool"', json.dumps(str(self.stubs / "otool")))
        pins = (
            ("gemma-4-E2B_q4_0-it.gguf", b"fake E2B", "3349516256",
             "fa401b55b07ee70a54c6dae3903c783a6e65064312529ea57175cb5f8dec6634"),
            ("gemma-4-E4B_q4_0-it.gguf", b"fake E4B", "5154941280",
             "676c35070db6dbe52f93e9c864ee0fba4eddea94b9c875d9cb10daff453fbaee"),
        )
        source = []
        for name, data, size, digest in pins:
            new_digest = hashlib.sha256(data).hexdigest()
            self.assertEqual(wrapper.count(size), 1)
            self.assertEqual(wrapper.count(digest), 1)
            wrapper = wrapper.replace(size, str(len(data))).replace(digest, new_digest)
            (self.models / name).write_bytes(data)
            source.extend((name, new_digest))
        self.write("Sources/FX3Director/PrompterModels.swift", "\n".join(source))
        self.write("build.sh", direct)
        self.write("build-studio.zsh", wrapper)
        self.write("tools/camera-updates/check.py", "import os, sys\n"
                   "print('checker', *sys.argv[1:])\nraise SystemExit(int(os.environ.get('TEST_CHECK_CODE', '0')))\n")

    def run_script(self, name, *args, **extra):
        return subprocess.run(["/bin/zsh", str(self.root / name), *args], cwd=self.root,
                              env=dict(self.environment, **extra), stdout=subprocess.PIPE,
                              stderr=subprocess.STDOUT, text=True, timeout=40)

    def run_packager(self, *args):
        return subprocess.run(["/usr/bin/python3", "-B", str(self.root / "tools/gphoto/package-notices.py"),
                               *map(str, args)], cwd=self.root, env=self.environment,
                              stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, timeout=20)

    def assert_scratch_removed(self):
        self.assertEqual(list(self.output.glob(".fx3-studio.*")), [])
        self.assertEqual(list(self.output.glob(".fx3-build.*")), [])

    def existing_app(self, name="Existing.app"):
        app = self.output / name
        (app / "Contents/Resources").mkdir(parents=True)
        (app / "Contents/Info.plist").write_bytes(plistlib.dumps({"CFBundleExecutable": "FX3Director"}))
        (app / "Contents/Resources/sentinel").write_text("preserve")
        return app

    def test_update_dispatch_and_existing_output_are_non_destructive(self):
        for code in (0, 1, 2):
            result = self.run_script("build-studio.zsh", "--check-updates", "--stage-cineremote",
                                     TEST_CHECK_CODE=str(code))
            self.assertEqual(result.returncode, code, result.stdout)
            self.assertIn("checker --stage-cineremote", result.stdout)
        self.assertEqual(self.run_script("build-studio.zsh", "--stage-cineremote").returncode, 2)
        existing = self.existing_app("FX3 Director.app")
        result = self.run_script("build-studio.zsh")
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual((existing / "Contents/Resources/sentinel").read_text(), "preserve")
        self.assertFalse(self.events.exists())
        link = self.output / "Linked.app"
        link.symlink_to(existing, target_is_directory=True)
        result = self.run_script("build-studio.zsh", STUDIO_APP_PATH=str(link))
        self.assertNotEqual(result.returncode, 0)
        self.assertTrue(link.is_symlink())

    def test_direct_native_rebuild_keeps_previous_bundle(self):
        app = self.output / "FX3 Director.app"
        first = self.run_script("build.sh", STUDIO_APP_PATH=str(app))
        self.assertEqual(first.returncode, 0, first.stdout)
        sentinel = app / "Contents/Resources/sentinel"
        sentinel.write_text("old contents")
        second = self.run_script("build.sh", STUDIO_APP_PATH=str(app))
        self.assertEqual(second.returncode, 0, second.stdout)
        backups = list(self.output.glob(".fx3-previous.*/FX3 Director.app"))
        self.assertEqual(len(backups), 1)
        self.assertEqual((backups[0] / "Contents/Resources/sentinel").read_text(), "old contents")
        self.assertFalse(sentinel.exists())
        self.assert_scratch_removed()

    def test_optional_removal_requires_opt_in_and_keeps_rollback(self):
        app = self.existing_app()
        for name in ("Helpers/StudioGPhoto", "Helpers/StudioGemma", "Resources/Blackmagic/bridge.py"):
            path = app / "Contents" / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text("existing optional component")
        blocked = self.run_script("build.sh", STUDIO_APP_PATH=str(app))
        self.assertNotEqual(blocked.returncode, 0)
        self.assertIn("STUDIO_ALLOW_COMPONENT_REMOVAL=1", blocked.stdout)
        self.assertFalse(self.events.exists())
        allowed = self.run_script("build.sh", STUDIO_APP_PATH=str(app), STUDIO_ALLOW_COMPONENT_REMOVAL="1")
        self.assertEqual(allowed.returncode, 0, allowed.stdout)
        backup, = self.output.glob(".fx3-previous.*/Existing.app")
        self.assertTrue((backup / "Contents/Helpers/StudioGemma").is_file())
        self.assertTrue((backup / "Contents/Resources/Blackmagic/bridge.py").is_file())
        self.assert_scratch_removed()

    def test_running_output_is_rejected(self):
        app = self.existing_app()
        binary = app / "Contents/MacOS/FX3Director"
        binary.parent.mkdir()
        subprocess.run(["/usr/bin/clang", "-x", "c", "-o", str(binary), "-"],
                       input="#include <unistd.h>\nint main(void) { sleep(30); return 0; }\n",
                       text=True, check=True, timeout=30, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        process = subprocess.Popen([str(binary)])
        try:
            time.sleep(0.15)
            self.assertIsNone(process.poll(), "synthetic sleeper exited unexpectedly")
            blocked = self.run_script("build.sh", STUDIO_APP_PATH=str(app))
            self.assertNotEqual(blocked.returncode, 0)
            self.assertIn("process", blocked.stdout.lower())
            self.assertFalse(self.events.exists())
        finally:
            if process.poll() is None:
                process.terminate()
            process.wait(timeout=10)

    def test_symlinked_outputs_are_rejected(self):
        # Keep these fixtures separate from the executed synthetic binary: on
        # some hosts the OS restricts modifications to a recently run bundle.
        app = self.existing_app()
        link = self.output / "Link.app"
        link.symlink_to(app, target_is_directory=True)
        self.assertNotEqual(self.run_script("build.sh", STUDIO_APP_PATH=str(link)).returncode, 0)
        parent_link = self.root / "linked output"
        parent_link.symlink_to(self.output, target_is_directory=True)
        self.assertNotEqual(self.run_script("build.sh", STUDIO_APP_PATH=str(parent_link / "Other.app")).returncode, 0)
        internal = app / "Contents/Resources/link"
        internal.symlink_to(self.root / "LICENSE")
        blocked = self.run_script("build.sh", STUDIO_APP_PATH=str(app))
        self.assertNotEqual(blocked.returncode, 0)
        self.assertIn("symlink", blocked.stdout.lower())

    def test_build_and_sign_failures_preserve_existing_output(self):
        app = self.existing_app()
        for variable in ("TEST_FAIL_SWIFT", "TEST_FAIL_CODESIGN"):
            with self.subTest(variable=variable):
                result = self.run_script("build.sh", STUDIO_APP_PATH=str(app), **{variable: "1"})
                self.assertNotEqual(result.returncode, 0)
                self.assertEqual((app / "Contents/Resources/sentinel").read_text(), "preserve")
                self.assertEqual(list(self.output.glob(".fx3-previous.*")), [])
                self.assert_scratch_removed()

    def test_generic_gphoto_without_installed_copying_still_builds(self):
        generic = self.root / "generic system prefix"
        generic.mkdir()
        app = self.output / "Generic.app"
        result = self.run_script("build.sh", STUDIO_APP_PATH=str(app), WITH_GPHOTO="1",
                                 TEST_PKG_PREFIX=str(generic))
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertIn("Warning:", result.stdout)
        self.assertTrue((app / "Contents/Helpers/StudioGPhoto").is_file())
        self.assertFalse((app / "Contents/Resources/GPhoto").exists())
        self.assertFalse((app / "Contents/Resources/libgphoto2-COPYING").exists())
        notice = generic / "share/doc/libgphoto2/COPYING"
        notice.parent.mkdir(parents=True)
        notice.write_text("generic library notice\n")
        with_notice = self.output / "Generic with notice.app"
        result = self.run_script("build.sh", STUDIO_APP_PATH=str(with_notice), WITH_GPHOTO="1",
                                 TEST_PKG_PREFIX=str(generic))
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertEqual((with_notice / "Contents/Resources/libgphoto2-COPYING").read_text(),
                         "generic library notice\n")

    def test_local_notices_are_packaged_and_tampering_fails_preflight(self):
        app = self.output / "Local.app"
        result = self.run_script("build.sh", STUDIO_APP_PATH=str(app), WITH_GPHOTO="1")
        self.assertEqual(result.returncode, 0, result.stdout)
        notices = app / "Contents/Resources/GPhoto"
        for name, data in self.notice_bytes.items():
            self.assertEqual((notices / name).read_bytes(), data, name)
        self.assertEqual((app / "Contents/Resources/libgphoto2-COPYING").read_bytes(),
                         self.notice_bytes["verification/libgphoto2-COPYING"])
        self.assertIn("this software is based in part on the work of the Independent JPEG Group",
                      (notices / "NOTICE.txt").read_text())
        before = self.events.read_text()
        (self.prefix / "verification/libusb-COPYING").write_text("tampered")
        other = self.output / "Should not exist.app"
        result = self.run_script("build.sh", STUDIO_APP_PATH=str(other), WITH_GPHOTO="1")
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse(other.exists())
        self.assertEqual(self.events.read_text(), before)
        self.assert_scratch_removed()

    def test_notice_tool_rejects_replacement_and_packaged_tampering(self):
        parent = self.root / "notice destination with spaces"
        parent.mkdir()
        destination = parent / "GPhoto"
        result = self.run_packager("copy", destination)
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertEqual(self.run_packager("verify", destination).returncode, 0)
        self.assertNotEqual(self.run_packager("copy", destination).returncode, 0)
        notice = destination / "verification/libgphoto2-dimagev-COPYING"
        notice.write_text("modified")
        self.assertNotEqual(self.run_packager("verify", destination).returncode, 0)
        installed = self.prefix / "verification/libusb-COPYING"
        self.assertEqual(installed.parent.resolve(), (self.root / ".local/gphoto/verification").resolve())
        self.assertFalse(installed.is_symlink())
        installed.unlink()
        installed.symlink_to(self.root / "LICENSE")
        other = self.root / "second notice destination"
        other.mkdir()
        result = self.run_packager("copy", other / "GPhoto")
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse((other / "GPhoto").exists())

    def test_wrapper_publishes_full_synthetic_candidate_and_never_clobbers(self):
        result = self.run_script("build-studio.zsh")
        self.assertEqual(result.returncode, 0, result.stdout)
        app = self.output / "FX3 Director.app"
        self.assertTrue((app / "Contents/Resources/GPhoto/verification/libgphoto2-dimagev-COPYING").is_file())
        self.assertTrue((app / "Contents/Resources/GPhoto/verification/libgphoto2-ax203-tinyjpeg.c").is_file())
        self.assertTrue((app / "Contents/Resources/GPhoto/verification/libgphoto2-ax203-jidctflt.c").is_file())
        self.assertTrue((app / "Contents/Resources/GPhoto/verification/libgphoto2-pentax-js0n.c").is_file())
        self.assertGreaterEqual(self.events.read_text().count("codesign --verify"), 3)
        self.assertNotEqual(self.run_script("build-studio.zsh").returncode, 0)
        race = self.output / "Race candidate.app"
        raced = self.run_script("build-studio.zsh", STUDIO_APP_PATH=str(race), TEST_RACE_PATH=str(race))
        self.assertNotEqual(raced.returncode, 0)
        self.assertEqual((race / "sentinel").read_text(), "do not replace")
        self.assert_scratch_removed()

    def test_wrapper_rejects_old_links_and_altered_notice_before_publish(self):
        for variable in ("TEST_BAD_LINK", "TEST_TAMPER_NOTICE"):
            with self.subTest(variable=variable):
                target = self.output / (variable + ".app")
                result = self.run_script("build-studio.zsh", STUDIO_APP_PATH=str(target), **{variable: "1"})
                self.assertNotEqual(result.returncode, 0)
                self.assertFalse(target.exists())
                self.assert_scratch_removed()


if __name__ == "__main__":
    unittest.main()
