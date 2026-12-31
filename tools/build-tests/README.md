# Build script regression tests

Run from the repository root on macOS with the Apple Command Line Tools and
`zsh`:

```zsh
/usr/bin/python3 -B -m unittest discover -s tools/build-tests -p 'test_*.py' -v
```

The tests create a disposable repository, synthetic bundles and tiny fake
models under a unique system temporary directory whose path contains spaces.
They exercise preflight failures, optional-provider safeguards, stopped-bundle
rollback, running-process and symlink guards, notice packaging and tampering,
update dispatch, candidate verification, and no-replace publication races.
One harmless compiled sleeper is started and stopped to test process detection.
No real camera, client configuration, app bundle, local runtime, or model file
is modified or used. Temporary files are removed after each test.

Swift, codesign, gPhoto, Gemma, and the update checker are mocked, and model
pins are replaced **only in the disposable copy** of the wrapper. These tests
do not establish that an actual app signature, linked library, runtime, device,
or redistribution package is valid. Run the separate real dependency and
packaged-app checks described in the contribution guide before relying on a
build. The full gPhoto build recipe's canonical-prefix whitespace limitation
is unaffected by these script-level spaced-path tests.
