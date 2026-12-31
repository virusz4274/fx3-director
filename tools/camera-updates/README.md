# Camera dependency updates and credits

From the repository root, check both CineRemote and libgphoto2 before updating an app or camera helper and before a release build:

```zsh
zsh ./build-studio.zsh --check-updates
```

This explicit check contacts GitHub. It does not open a camera, execute downloaded code, change a helper, or build the app. Regular builds and app launches do not check for updates. The equivalent direct command is `/usr/bin/python3 -B tools/camera-updates/check.py`.

- **Exit 0:** both installed versions match the latest published stable releases and the checks passed.
- **Exit 1:** at least one newer stable release is available; the existing pins still passed verification.
- **Exit 2:** at least one dependency could not be verified, including a failed network request. The checker still attempts the other dependency. Do not treat an unverified result as current.

For **CineRemote**, the single canonical consumer is [Helpers/Blackmagic/vendor](../../Helpers/Blackmagic/vendor). The checker resolves its recorded tag to a GitHub commit, checks that the commit matches the [pin](../../Helpers/Blackmagic/vendor/cineremote.json), obtains that commit's complete Git tree, and compares the Git blob object ID of every approved module, schema and MIT licence with the local file. It rejects a moved tag, an incomplete tree, missing or extra files outside Python caches, symlinks, modified files, and a version different from the pin. This verifies the source copy, not a previously built app bundle.

For **libgphoto2**, the checker reads `.local/gphoto/verification/sources.json`, requires one source record with a stable version, an HTTPS archive URL, a SHA-256 checksum and the expected library licence, and checks the version against `.local/gphoto/lib/pkgconfig/libgphoto2.pc`. The archived and installed `COPYING` notices must be nonempty and identical. This does not establish the terms of every camera or port module. The checker validates the source record's format; it does **not** download or hash the archive or establish the integrity of the installed binaries. Use the [gPhoto build and verification tools](../gphoto/README.md) for archive checks, module loading and the final-prefix build. The staged app build separately compares the helper's reported version with pkg-config.

## Review a CineRemote update

1. Read the [upstream release notes](https://github.com/jimmyvegas29/cineremote/releases). Fetch an isolated candidate only when requested:

   ```zsh
   zsh ./build-studio.zsh --check-updates --stage-cineremote
   ```

   The checker prints a new `tools/camera-updates/.checks/review-...` directory. It resolves the release to a commit and validates every downloaded file, including upstream `requirements.txt`, against that commit's Git objects. It writes `cineremote/`, `upstream-requirements.txt` and, only after verification succeeds, `cineremote.json`. A failed download may leave an **incomplete** review directory without a pin; do not use it. Staging never changes the app's vendor folder. Exit 1 still means an update is available; exit 2 means some part of the check failed.

2. Substitute the printed path for `REVIEW_DIRECTORY` and compare it with the current app helper:

   ```zsh
   diff -ru -x __pycache__ Helpers/Blackmagic/vendor/cineremote REVIEW_DIRECTORY/cineremote
   ```

   Review the licence, upstream requirements, pairing, control replies, audio, frame rate and teardown. Review any change to the approved file list in [check.py](check.py) before adding modules. Keep the upstream desktop UI, credential storage, updater and OBS dependencies out of the helper.

3. Test the candidate in an isolated working area under `.local/`, leaving the canonical vendor files and pin unchanged and available for rollback. Review [requirements-mac.lock](../../Helpers/Blackmagic/requirements-mac.lock) and validate any dependency changes in an isolated compatible Python environment. Do not promote the candidate until the adapter, protocol and licence changes have been reviewed.

4. Promote the reviewed `cineremote/` directory and matching `cineremote.json` together. Keep the complete MIT notice and update the version links and credits. Run the offline tests below, repeat the update check, rebuild the staged app and verify its packaged helper and notices. Record the exact revisions, test results and any deferrals.

## Review a libgphoto2 update

1. Review the [stable release](https://github.com/gphoto/libgphoto2/releases/latest), particularly USB transport, PTP and camera module changes. Independently verify the archive checksum against reviewed upstream or distribution metadata, and retain the source URL, checksum, version, authors and applicable notices.
2. Follow the [gPhoto tools](../gphoto/README.md) to test the new library, port modules and camera drivers in an isolated prefix first. Final libraries use absolute paths, so a final-prefix rebuild requires a coordinated switch and a rollback plan. Never replace a runtime used by a running app without coordinating it. Verify module loading without camera enumeration and review dependency notices.
3. Run the offline tests, rebuild the staged app and compare its helper's reported version with the local pkg-config version. Verify packaged credits and notices, then repeat the update check. A source update and offline checks do not constitute physical camera verification; authorize hardware and recording tests separately.

## Offline tests

These commands do not contact a camera. The checker tests use temporary fixtures and mocked network responses; the bridge tests require the prepared local Python environment.

```zsh
/usr/bin/python3 -B -m unittest discover -s tools/camera-updates
.local/blackmagic/bin/python -I -B Helpers/Blackmagic/bridge.py --check
.local/blackmagic/bin/python -I -B Helpers/Blackmagic/test_bridge.py
swift test
```

## Credits and notices

| Component | Credit and scope | Local notice |
| --- | --- | --- |
| [FX3 Director](https://github.com/saadsells/fx3-director) | Saad Sells, original Mac app | [MIT licence](../../LICENSE) and [acknowledgements](../../ACKNOWLEDGEMENTS.md) |
| [CineRemote](https://github.com/jimmyvegas29/cineremote) | jimmyvegas29 and CineRemote contributors, protocol and schemas used by the [Blackmagic bridge](../../Helpers/Blackmagic/bridge.py) | [Pin](../../Helpers/Blackmagic/vendor/cineremote.json) and [MIT licence](../../Helpers/Blackmagic/vendor/cineremote/LICENSE) |
| [libgphoto2](https://github.com/gphoto/libgphoto2) | The gPhoto project and contributors, USB library and modules used by [StudioGPhoto](../../docs/GPHOTO.md) | `.local/gphoto/verification/sources.json` and `.local/gphoto/verification/libgphoto2-COPYING` |

Preserve CineRemote's complete MIT notice with the source and packaged bridge, the app's MIT licence and credits, and libgphoto2's GNU LGPL notice with builds that use it. Review module-specific terms and dependency notices as well: the standard module set includes the GPL-2-or-later `dimagev` driver, and the port library has a GNU Library GPL v2 notice. Retain applicable source and notices, and review distribution obligations before sharing a build.
