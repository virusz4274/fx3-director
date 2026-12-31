# Connect an assistant on this Mac

Ask an existing Codex or Claude Code conversation “Which camera and lights are connected, and is anything recording?” FX3 Director can answer from the current studio even with **AI off** in Director. Keep FX3 Director open. The helper never opens equipment itself.

## One-time setup

1. In the main window, open **Studio → External assistants (MCP)**. You can also use the **View** menu. Turn on **Allow connections**. It starts off. The normal app remembers this switch.
2. Click **Add to Codex…** or **Add to Claude Code…**. Confirm the user-wide entry for all projects. The app needs the installed client’s command-line tool. **Test connection** checks just the local link from the bundled helper.
3. Restart the client or reload its MCP servers. Ask “What’s connected in my studio?” The first request returns current readings directly. Connect any missing equipment in FX3 Director.

Next time, open the studio and ask your question. If you already added the client, leave its registration in place. **Disconnect** clears that connection’s shared setup, still permission and pending reviews. Clients can reconnect automatically. Locking the Mac pauses readings until you return. Turn off **Allow connections** to stop access.

**Privacy** — While enabled, any local client running the bundled helper under your Mac account can read status, settings and exposure without a pairing prompt. Client labels are self-reported. Your client can send results to its AI provider. Check the client and project before sharing a still. The [Director provider and sharing settings](AI.md) are independent.

## What to ask for

| Task | Controls on the Mac |
| --- | --- |
| Check studio readiness | Ask directly about camera settings, lights or recording. OBS, camera, phone and prompter state are reported separately. Check the device if recording state is unknown. |
| Assess exposure without a picture | Ask for brightness and clipping statistics from the current graded preview. The app returns numbers only. |
| Check framing | With a fresh preview, choose **Share one still** and have the client request a frame within 30 seconds. The next request consumes the approval. No video stream or audio is shared. A paused USB preview remains paused. |
| Compare with a previous shoot | Use **Share a setup** to choose a scene or the last saved setup. Only the camera and lighting comparison is available. Names, notes, photos, grade and OBS output stay private. |
| Change an exposure setting or a light | Open **Review assistant request** and review the device, old value and new value. Click **Apply settings** once or **Cancel request**. Each device must also allow [AI adjustments](AI.md#choose-what-the-director-can-adjust). Direct light requests cover brightness and supported white temperature. |
| Load supplied text | Review the text and approve replacement of **Prompter → My script**. End the active reader first. Director shots, microphone, display and playback remain unchanged. |
| Prepare a Director shot plan | Ask the assistant to stage a plan, then review every title, line, framing cue, light cue and duration on the Mac. **Load shot plan** loads a first plan; **Replace shot plan** replaces the current plan and its checklist progress. **Cancel request** keeps them. End the reader and microphone test first. The separate My script draft and existing recordings are not replaced. |

Use the Mac to record, stop, switch cameras, connect lights and control the prompter. MCP cannot change OBS settings, access media files, read the draft or transcript, or invoke another model. A confirmed change means that a device reported the requested setting. Check your camera indicator and original clip separately.

## Troubleshooting

- **Server listed, studio unavailable.** Discovery works with the app closed. Open the main window, turn on connections, and choose **Test connection**. Check for a second app copy. After moving or rebuilding the app, reopen it and restart the client. For a moved installation, use **Manage → Repair…** to update an entry previously added by this app.
- **No request in Studio.** Ask the client to call the status tool. Discovery and the local connection test request no data. Check the client’s MCP list, settings scope and tool policies. The assistant menu in Director controls only in-app direction.
- **Different or customised entry.** Setup leaves it alone. Inspect that entry in the client. Under **Manual setup and other clients** copy the command or JSON. Use another server name if needed.
- **Request expired or stale.** Pending changes expire after 90 seconds. Read status again after any manual edit, reconnect or profile change. A new proposal needs a new request ID.
- **Partial or uncertain result.** Check the camera and lamp readings before another change. The app never retries an uncertain write. Use [Review restore](SCENES.md) for eligible confirmed changes. Changes to unassigned lights may have their own restore in Lights.
- **Shot plan save could not be verified.** The saved plan may have changed even if the on-screen plan did not. Reopen FX3 Director and inspect the plan before continuing; do not automatically retry the request. While this window considers the saved plan unreadable, new plan requests cannot be reviewed. A failed cleanup may leave a private temporary recovery file; follow the local save warning.
- **Remove access.** Turn off connections and use **Manage → Remove…** for each client. Restart the client. If the CLI is unavailable, delete only the corresponding studio entry in that client’s MCP settings.

## Other clients and project scope

The signed executable is inside `FX3 Director.app/Contents/Helpers/StudioMCP`. The client starts it over standard input and output. No network port or additional runtime is needed. The app checks the helper and the helper checks the running app before exchanging studio data. Use a trusted macOS account. Anyone able to control the Mac can also operate its approval UI.

For another local client use **Manual setup and other clients → Copy JSON** or enter the absolute command shown there with transport `stdio`. If you prefer to enable the tools in just one trusted project, skip the user-wide buttons. Use a [project-scoped Codex configuration](https://developers.openai.com/codex/mcp/) or [Claude Code local scope](https://code.claude.com/docs/en/mcp) in that project. Keep personal paths out of version control.

For a hardware-free rehearsal launch the packaged app from its containing directory with the command below. Use the demo registration from that window. The demo helper has its own socket and never falls back to live equipment. The camera-only **Try demo** menu item pauses the live bridge because the rest of that studio can still contain real equipment.

```sh
"./FX3 Director.app/Contents/MacOS/FX3Director" --demo --fujifilm
```

## Tool reference

| Tool | Input and result |
| --- | --- |
| `get_studio_status` | No arguments. Returns state, a temporary `snapshotRef` and, if shared, a `sceneRef`. |
| `get_camera_settings`, `get_lights` | Pass an optional `snapshotRef` to read the same observation. Use the exact offered setting values and temporary light handles. |
| `get_frame_stats`, `get_preview_frame` | No arguments. Exposure measurements are available directly. An inline JPEG requires **Share one still**. |
| `compare_scene` | Pass `sceneRef`. Returns camera and light differences, omissions and blockers. |
| `propose_adjustments` | Send `snapshotRef`, a unique `requestId`, and arrays `camera` and `lights`. Camera entries contain `setting` and `value`. Lights use `handle` and integer `brightness` in percent or `kelvin` in K, or both. Use an empty array for unchanged equipment. |
| `propose_scene` | Send `snapshotRef`, `sceneRef` and `requestId`. The same device permissions and review apply. |
| `stage_prompter_draft` | Send `requestId` and `text` up to 32 KiB. No existing draft is returned. This is separate from the Director shot plan. |
| `stage_shot_plan` | Send `requestId`, `title`, `look`, and `shots` as specified below. The exact plan is staged for review; only approval loads it, and it does not start a recording. |
| `get_operation_status` | Pass the returned operation `id` on the same connection. Wait for Mac review before checking. Inspect confirmed, skipped, failed and uncertain values. |

### Shot plan input and review

For example, send the following arguments to `stage_shot_plan`:

```json
{
  "requestId": "plan-1",
  "title": "A short introduction",
  "look": "Soft daylight",
  "shots": [
    {"title": "Opening", "line": "Hello there.", "framing": "Medium", "light": "Window", "seconds": 8},
    {"title": "Cutaway", "line": "", "framing": "", "light": "", "seconds": 3}
  ]
}
```

All shown fields are required. `requestId` must be 1–80 Unicode scalar values. The plan and shot titles must contain a non-whitespace character; `look`, `line`, `framing` and `light` may be empty, including for silent shots. There must be 1–50 shots. Limits are 250 Unicode scalar values per title, 2,000 for `look`, 5,000 per `line`, and 1,000 each for `framing` and `light`. `seconds` is an integer from 1 to 600. As in Director, each shot's effective duration must be at most 600 seconds and the total at most 3,600 seconds; longer spoken lines can increase the effective duration. All string values together, including `requestId`, are limited to 64 KiB of UTF-8, and the serialized argument object to 128 KiB. The helper and socket also enforce their transport limits.

Unknown fields are rejected, including caller-supplied shot IDs, selected shot, take counts or completion flags. Fresh local shot IDs and empty progress are created only when the operator approves the plan. No plan text or existing draft is returned to the client. To change a proposal, cancel it and submit a new request ID. A pending review expires after 90 seconds and is tied to the connection. Before replacing a plan, the app rechecks the review, expiry, connection and studio state. A detected conflict, unreadable archive or failure before installation does not publish the proposed plan. If installation cannot be verified, the operation reports `outcome_unknown` with reason `archive_unverified`: the saved plan may have changed, so reopen the app and inspect it before continuing. While this window considers the saved plan unreadable, an otherwise eligible new plan request returns `archive_unavailable` before review; the separate text-draft tool is unaffected. Repeating the request ID of a staged proposal with identical arguments on the same connection returns its earlier outcome, not another save; a request rejected before staging is not recorded. A successfully committed plan remains available if the client disconnects afterward; in the demo it stays in memory only. Loading does not start a take, reader or equipment action.

Replacing a plan also replaces its checklist progress. The old plan cannot be reopened from the checklist, and attempts linked to its shots will no longer appear in the new checklist. Previously saved take logs, flags and original recordings are not deleted. Review these consequences before approving a replacement.

The app coordinates writes with other cooperating FX3 Director windows and detects an archive changed before its final check. An editor that does not use macOS file coordination can still race the final replacement, so avoid editing the same archive externally while the app is saving. If a conflict is reported, reopen the studio and request a new review. Saving currently runs on the UI thread: slow storage can delay Stop and delivery of cancellation, lock and disconnect events. An expiry or physical event can also occur after the last review check; it is not atomic with the filesystem replacement and cannot undo a completed save. If the app stops responding during a recording, stop directly on the recorder or in OBS and check the plan when it responds again.

## Build checks

The Swift suite contains tests for schemas, direct reads, sharing, redaction, readback and interrupted operations, as well as signed local socket fixtures. The [in-process workflow tests](../Tests/FX3DirectorTests/InProcessMCPWorkflowTests.swift) feed fragmented JSON lines through the actual MCP input and protocol handler into a simulated or disconnected test workspace. Some use an injected memory connection; others send tool requests through the real client and server framing over an anonymous socket pair, without a socket pathname. They exercise a hand-authored three-shot plan, review, cancellation, retry, new sessions and a reviewed fake-light change with readback and opt-out. The socket fixture also checks rejection of an unexpected peer and routes the plan's final connection check to the real peer-health probe. Review actions are invoked directly by the tests; this is not a model-generated plan or a native UI test.

The [anonymous socket-pair tests](../Tests/StudioBridgeTests/AnonymousSocketTests.swift) separately exercise the client and server frame readers and writers, size limits, peer-health checks and cancellation without a socket pathname. They also check the real UID, audit-token and expected-executable verification against the same signed test process and an unexpected executable. The client uses a debug-only preconnected stream that verifies its peer and cannot reconnect by path. These tests do not cover normal client acquisition or reconnection, a pathname listener, or authentication between the packaged app and helper.

The socket workflow also tests an isolated synthetic archive with disconnected fake equipment and private test preferences. It checks a successful save and reopen, a close before the final health probe, and a close immediately after a successful probe. The latter can still commit, because the probe and filesystem replacement are not atomic. It also exercises a late uncoordinated synthetic edit and debug-only injected failures before installation and after installation or coordination, checking the reported outcome and whether a new review is allowed. The injected post-install cases happen to leave a changed archive; an unverified real save may have a different outcome. Small synthetic archive fixtures remain under the test temporary parent (`FX3_TEST_TMPDIR` when set) rather than recursively deleting folders whose contents may have changed.

The filtered safe command in the [build guide](../CONTRIBUTING.md#build-and-verify-a-change) skips the pathname-based socket fixtures. The in-process socket workflow directly connects the workspace to its test peer; it does not start the production listener, exercise its running-state checks, or launch the packaged app and helper. Both ends authenticate the same signed test process, not each other across processes. The packaged `--mcptest` is temporarily disabled and exits unsuccessfully before creating a socket or starting a helper. Its proposed private pathname cannot yet be protected against same-user replacement between validation and bind or connect, so it cannot guarantee that an ordinary studio socket is untouched. None of these checks qualifies an external MCP host or model, a real camera or a lamp.
