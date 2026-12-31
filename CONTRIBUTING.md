# Helping out

You can help by reporting a bug, sharing equipment results or testing a change. [Issue tracker](https://github.com/virusz4274/fx3-director/issues)

**Tried a camera or light that isn't on the tested list?** Include the model, your macOS version, what worked and what didn't.

**Found a bug?** Say what you did, what you expected and what happened. Copy any orange message from the app. Keep client and location details private.

**Want to change the code?**

1. Run `zsh build.sh`.
2. Run `swift test` and the packaged offline checks with `"FX3 Director.app/Contents/MacOS/FX3Director" --selftest`.
3. Try the change with `"FX3 Director.app/Contents/MacOS/FX3Director" --demo`.
4. Describe the change and how you tested it when submitting it for review.

See [offline verification](docs/EXTENDING.md#offline-verification) for more local checks. Some other test flags use a real camera, light or OBS and can start recording. Review each flag before running it.

Use plain words on screen. Preserve original recordings. Going live or recording requires a clear press from the user.
