# Connect an assistant on this Mac

Ask an existing Codex or Claude Code conversation “Which camera and lights are connected, and is anything recording?” FX3 Director can answer from the current studio even with **AI off** in Director. Keep FX3 Director open. The helper never opens equipment itself.

## First connection

1. In the main window, open **Studio → External assistants (MCP)**. You can also use the **View** menu. Turn on **Allow connections**. It starts off. The normal app remembers this switch.
2. Click **Add to Codex…** or **Add to Claude Code…**. Confirm the user-wide entry for all projects. The app needs the installed client’s command-line tool. **Test connection** checks just the local link from the bundled helper.
3. Restart the client or reload its MCP servers. Ask it to call `get_studio_status` and show you the request code. Open **External assistants** and match the six digits to the request you just made. Client labels are self-reported.
4. Click **Allow status** and ask the client to try again. You can now inspect camera settings, light readings, recording and preview availability, and the active reader. Connect any missing equipment yourself in the app.

Approval lasts for this connection. A client may share a connection across conversations or open a new one per thread. Closing the studio, locking the Mac, disconnecting or choosing **Revoke** ends access. **Disconnect all** clears all approvals. Turn off **Allow connections** to stop listening. Registration stays in place for next time.

**Privacy** — The link between FX3 Director and the client is local. Your client can send any result it receives to its AI provider. Confirm the client and project before sharing a still. The [Director provider and sharing settings](AI.md) are independent. They never authorize an external client.

## What to ask for

| Task | Controls on the Mac |
| --- | --- |
| Check studio readiness | **Allow status** shares observed readings. Unknown recording state means check the device. OBS, camera, phone and prompter state are reported separately. |
| Assess exposure without a picture | Enable **Exposure readings** for this connection. The client can request brightness and clipping statistics from the current graded preview. |
| Check framing | With a fresh preview, choose **Share one still** and have the client request a frame within 30 seconds. The next request consumes the approval. No video stream or audio is shared. A paused USB preview remains paused. |
| Compare with a previous shoot | Use **Share a setup** to choose a scene or the last saved setup. Only the camera and lighting comparison is available. Names, notes, photos, grade and OBS output stay private. |
| Change an exposure setting or a light | Review the device, old value and new value in **External assistants**. Click **Apply** once or **Cancel request**. Each device must also allow [AI adjustments](AI.md#choose-what-the-director-can-adjust). Direct light requests cover brightness and supported white temperature. |
| Load supplied text | Review the text and approve replacement of **Prompter → My script**. End the active reader first. Director shots, microphone, display and playback remain unchanged. |

Use the Mac to record, stop, switch cameras, connect lights and control the prompter. MCP cannot change OBS settings, access media files, read the draft or transcript, or invoke another model. A confirmed change means that a device reported the requested setting. Check your camera indicator and original clip separately.

## Troubleshooting

- **Server listed, studio unavailable.** Discovery works with the app closed. Open the main window, turn on connections, and choose **Test connection**. Check for a second app copy. After moving or rebuilding the app, reopen it and restart the client. For a moved installation, use **Manage → Repair…** to update an entry previously added by this app.
- **No request in Studio.** Ask the client to call the status tool. Discovery and the local connection test request no data. Check the client’s MCP list, settings scope and tool policies. The assistant menu in Director controls only in-app direction.
- **Different or customised entry.** Setup leaves it alone. Inspect that entry in the client. Under **Manual setup and other clients** copy the command or JSON. Use another server name if needed.
- **Request expired or stale.** Pairing requests and pending changes expire after 90 seconds. Read status again after any manual edit, reconnect or profile change. A new proposal needs a new request ID.
- **Partial or uncertain result.** Check the camera and lamp readings before another change. The app never retries an uncertain write. Use [Review restore](SCENES.md) for eligible confirmed changes. Changes to unassigned lights may have their own restore in Lights.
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
| `get_frame_stats`, `get_preview_frame` | No arguments. Return exposure measurements or one inline JPEG, subject to the separate sharing controls. |
| `compare_scene` | Pass `sceneRef`. Returns camera and light differences, omissions and blockers. |
| `propose_adjustments` | Send `snapshotRef`, a unique `requestId`, and arrays `camera` and `lights`. Camera entries contain `setting` and `value`. Lights use `handle` and integer `brightness` in percent or `kelvin` in K, or both. Use an empty array for unchanged equipment. |
| `propose_scene` | Send `snapshotRef`, `sceneRef` and `requestId`. The same device permissions and review apply. |
| `stage_prompter_draft` | Send `requestId` and `text` up to 32 KiB. No existing draft is returned. |
| `get_operation_status` | Pass the returned operation `id` on the same connection. Wait for Mac review before checking. Inspect confirmed, skipped, failed and uncertain values. |

## Build checks

`swift test` exercises schemas, signed local sockets, approval, redaction, readback and interrupted operations. After packaging with `zsh ./build.sh`, run `"./FX3 Director.app/Contents/MacOS/FX3Director" --mcptest` with the demo app closed. This check uses a temporary simulated studio and a child helper. It leaves user registrations alone. It does not verify a model account, a real camera or a lamp.
