# Helping out

You can help by reporting a bug, sharing equipment results or testing a change. [Issue tracker](https://github.com/virusz4274/fx3-director/issues)

**Tried a camera or light that isn't on the tested list?** Include the model, your macOS version, what worked and what didn't.

**Found a bug?** Say what you did, what you expected and what happened. Copy any orange message from the app. Keep client and location details private.

## Build and verify a change

Run commands from the repository root. The full-feature build uses local dependencies and stages a candidate at `.local/build/FX3 Director.app`; it does not replace the existing root-level app or launch the app GUI. It does run packaged helper checks. This is a local build, not a portable distribution.

Prepare the pinned [Blackmagic Python environment](docs/BLACKMAGIC.md#build-a-phone-enabled-mac-app) at `.local/blackmagic`, the [libgphoto2 installation](docs/GPHOTO.md#local-development-build) at `.local/gphoto`, and the exact pinned Gemma GGUF files at `.local/models`. The filenames, sizes and SHA-256 digests are in [PrompterModels.swift](Sources/FX3Director/PrompterModels.swift); the Gemma packager also needs the reviewed host packages listed in [the prompter guide](docs/PROMPTER.md#optional-gemma-build). Keep those dependencies available at their absolute paths for this local candidate.

For a fresh model directory, copy the reviewed files instead of moving or overwriting the originals. The staged build requires regular files, not symlinks. Replace the example source paths with your copies of the exact pinned files:

```zsh
mkdir -p .local/models
cp -n "/path/to/reviewed/gemma-4-E2B_q4_0-it.gguf" .local/models/
cp -n "/path/to/reviewed/gemma-4-E4B_q4_0-it.gguf" .local/models/
(cd .local/models && shasum -a 256 -c <<'SHA256'
fa401b55b07ee70a54c6dae3903c783a6e65064312529ea57175cb5f8dec6634  gemma-4-E2B_q4_0-it.gguf
676c35070db6dbe52f93e9c864ee0fba4eddea94b9c875d9cb10daff453fbaee  gemma-4-E4B_q4_0-it.gguf
SHA256
)
```

Check the pinned upstream model terms before obtaining or distributing weights. If a hash check fails, do not use that file. The build preflight checks the pinned model sizes and hashes as well as the prepared runtimes; it does not install them.

Before an app or helper update and before a release build, run the online check and follow the [camera dependency procedure](tools/camera-updates/README.md):

```zsh
zsh ./build-studio.zsh --check-updates
```

It checks both CineRemote and libgphoto2. Exit status `0` means current, `1` means an update is available for review, and `2` means verification could not be completed. Do not treat an unverified result as current. The check does not update the app or connect to cameras.

After preparing the dependencies and reviewing the check, build the staged candidate:

```zsh
zsh ./build-studio.zsh
```

The default target must not already exist; the wrapper never replaces a staged candidate. For a repeat build, choose an unused canonical absolute path directly under the real `.local/build` directory, with a nonempty name ending in `.app`. Existing paths and dangling symlinks are rejected. From the real repository root, for example:

```zsh
STUDIO_APP_PATH="$PWD/.local/build/FX3 Director-next.app" zsh ./build-studio.zsh
```

For a native-only build, `zsh ./build.sh` targets the root-level app by default. Keep that app and its helpers stopped throughout a direct build: the running-process checks cannot prevent a concurrent launch. A replacement retains the previous stopped bundle in a reported `.fx3-previous.*` sibling directory. The script refuses to omit an existing optional provider unless `STUDIO_ALLOW_COMPONENT_REMOVAL=1` is explicitly set. To avoid changing the root app, set `STUDIO_APP_PATH` to a new absolute `.app` path in an existing directory instead.

Run the relevant offline checks, investigate any failure, and describe what you tested when submitting a change:

```zsh
/usr/bin/python3 -B -m unittest discover -s tools/camera-updates
.local/blackmagic/bin/python -I -B Helpers/Blackmagic/test_bridge.py
# Set app to the candidate you built, including any alternate name.
app="$PWD/.local/build/FX3 Director.app"
BLACKMAGIC_TEST_BUNDLE="$app" swift test --skip 'LocalSocketTests|MCPSelfTestIsolationTests|privateSelfTestArgumentIsExplicitDemoOnlyAndFailsClosed|GemmaRuntimeTests'
binary="$app/Contents/MacOS/FX3Director"
"$binary" --selftest
```

The bundle-specific Swift check starts and closes the disconnected phone helper without pairing. The packaged checks use simulated equipment; `--demo` is available for a manual rehearsal. The packaged `--mcptest` is temporarily disabled: a same-user process could replace its test socket path between validation and use, potentially redirecting the check to an ordinary studio socket. It exits unsuccessfully before opening a socket or launching a helper. The command above also skips pathname-based socket fixtures, so it is a partial Swift test run, not a complete socket integration check. See [offline verification](docs/EXTENDING.md#offline-verification) for more checks; this checkout may also have a local plan at `studio-next-plan/05-verification.md`. Other flags can open real devices, reconfigure OBS, start recording or send AI requests. Review each flag first; physical tests and equipment changes require authorisation.

To place the Swift tests' explicit file fixtures under the project, set `FX3_TEST_TMPDIR` to an existing canonical, owner-only `0700` directory. An unsafe supplied path fails the tests closed. This is not a sandbox: some OS-managed temporary files, preferences and excluded test transports use other locations.

Keep reusable checks and tools in this repository: camera updates under `tools/camera-updates/`, gPhoto tooling under `tools/gphoto/`, and any future runtime preparation tooling under `tools/runtime/`. The ignored `.local/` tree holds generated builds, caches and local runtime data; do not commit model weights, credentials, original media or unreviewed evidence. Ignore rules are not a privacy boundary: review files before sharing. Preserve the MIT licence and applicable upstream notices. Use plain words on screen, and require a clear press from the user before going live or recording.
