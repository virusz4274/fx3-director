# FX3 Director

**A macOS studio app for people who film themselves.**

Preview your shot, control cameras and lights, save repeatable setups, and follow a script while recording. Optional AI direction can review your preview, suggest adjustments out loud and apply changes you allow.

![FX3 Director running with its built-in demo camera](docs/screenshot.png)

*The Lights inspector beside the built-in X-S20 demo. Both lights and the camera image are simulated. Run with `--demo --fujifilm` to try this setup without equipment.*

## What it does

| | |
|---|---|
| **Directs you out loud** | Looks at the live picture, asks for one thing at a time, checks whether you did it, then moves on. |
| **Listens to you** | Say "Director, make it warmer" or "I can't move the chair". It answers and works around it. |
| **[Fujifilm X-S20](docs/USB-CAMERA.md)** | Preview the shot, change movie settings and start or stop recording to the camera card over USB. Requires firmware 3.30. USB preview pauses during camera recording. |
| **[Blackmagic Camera on a phone](docs/BLACKMAGIC.md)** | Wi-Fi preview, camera readings, ISO, recording on the phone and one-click reconnect for saved phones. Requires the optional phone-enabled build. |
| **[Experimental USB provider](docs/GPHOTO.md)** | An optional libgphoto2 helper reads recognised settings on additional cameras. No movie or write support. |
| **Sets the FX3** | ISO, shutter, iris, white balance, picture profile and focus mode, over one USB cable. |
| **[Lighting](docs/LIGHTS.md)** | Assign roles to amaran, LEDLYD and WLED lights. Recall mixed scenes and verify changes per light. |
| **[Scenes and equipment profiles](docs/SCENES.md)** | Save named setups, switch rooms, review selected camera and lighting changes, and restore confirmed values. |
| **LEDLYD Integration** | Control multiple connected lights independently. Adjust white temperature or, on compatible lights, hue and saturation. Works without a camera, OBS, amaran or AI. |
| **One-click looks** | Choose from 6 day and 20 night looks. Keep four of each in **Studio → Quick sets**, or save your own. |
| **Colour** | 7 colour looks, correction sliders, and "match this picture" for a reference you like. |
| **Records through OBS** | Landscape, vertical, sales call and live. Your mic and the other person are saved on separate tracks. |
| **Writes the script** | Tell it what you're making. It plans the shots and shows your lines on a teleprompter. |
| **Shot checklist** | Add or edit shots, record attempts locally, flag a take and choose when each shot is done. |
| **[Teleprompter](docs/PROMPTER.md)** | Show the selected shot’s lines over the preview while you record. Keep a Mac window, overlay or phone connected across shots and retakes, or paste your own script. Follow English speech or use timed scrolling. |
| **Reviews the take** | With permission, the selected AI provider reviews up to three stills from a directed take. An X-S20 card take with USB alone skips this step. |
| **Cleans up skin** | Softens spots on a copy of a local video. Automatic cleanup applies to OBS video and reel files. |

## What you need

**For the base app**
- A Mac with macOS 14 or newer
- Apple’s developer tools with a recent Swift 6 toolchain. Check with `swift --version`.

**For your real setup** (each one is optional)
- Sony FX3 or Fujifilm X-S20 (firmware 3.30) and a USB data cable
- An amaran light in amaran Desktop, an LEDLYD lamp or a WLED controller on a trusted local network
- [OBS](https://obsproject.com) and an HDMI capture card, to record on the Mac

**For optional AI direction, scripts and review**, choose [Codex CLI](https://developers.openai.com/codex/cli/) or [Claude Code](https://code.claude.com/docs/en/cli-reference) with your own account. Provider usage limits and charges may apply. See [AI setup and testing limits](docs/AI.md), including the optional Claude model catalogue bridge. Manual controls, saved looks, colour correction and recording work locally.

**To use the studio from an existing chat**, open **Studio → External assistants (MCP)**. [Connect Codex, Claude Code or another local MCP client](docs/MCP.md) to check readings, share one preview, or review a proposed shot plan or equipment changes on the Mac. External access starts off and works independently of in-app direction.

**To follow a script in your own words**, choose **Prompter → Follow my voice → Hybrid intelligence**. [Local voice tracking and optional models](docs/PROMPTER.md#follow-paraphrases) cover Apple Intelligence and the Gemma-enabled build. Ordinary voice tracking remains the default.

## Install

Download or clone the [FX3 Director repository](https://github.com/virusz4274/fx3-director). Prepare the local dependencies and run the camera update check as described in the [build guide](CONTRIBUTING.md#build-and-verify-a-change). Then stage and open the full-feature app:

```bash
zsh ./build-studio.zsh
open ".local/build/FX3 Director.app"
```

The build leaves any existing app untouched. Close another open copy before opening the candidate. For a repeat build, choose an unused output path as shown in the build guide.

No camera yet? Choose **Try demo**, then **Simulate take** to practise without saving video. Use the camera menu at the top left to switch models.

Choose your camera above the setup instructions. USB discovery is passive. Choose **Connect** for Sony. If you already have an HDMI picture, use the connection button below it to add controls for the selected camera. Microphone listening and OBS setup require separate actions. **Timed take** uses the selected shot length or a default duration and skips AI.

For the X-S20, use **USB Tether Shooting Auto** in movie standby. Select **Fujifilm X-S20** and click **Connect in standby**. [USB Camera.command](USB%20Camera.command) opens the same workspace with Fujifilm selected on a fresh launch. No Wi-Fi or Fujifilm SDK is required.

### Frame and record

- **Monitor** in the toolbar chooses the USB or HDMI preview. Choose **Guides** for a rule-of-thirds grid or a centred 9:16 guide. Both are preview overlays.
- **Option-Command-I** shows or hides the inspector. Choose **Studio** for camera settings, colour and quick sets, **Lights** for lamps, **Director** for shots, **Prompter** for the reader, or **Output** for OBS and video cleanup.
- **Studio → Save this setup…** captures camera settings, lights and the monitor look. Check the suggested light roles and choose **Save scene**. Next time, reconnect your equipment and choose **Review last setup…**. **Scenes** opens the full library and equipment profiles. Quick sets apply immediately.
- In **Director**, add a shot or review a plan from an assistant. **Retake** prepares the same shot; **Done & next** marks it done and selects the next. Recording still requires a separate action.
- See [what survives a restart](docs/SETUP.md#what-survives-a-restart) for saved lights, framing, script progress and output preferences.

**Check Destination below the picture.** The X-S20 defaults to **Record to card**. Check the camera indicator and play back a test clip. With OBS connected, choose **Destination → OBS** for **Record in OBS**. With the FX3, connecting OBS automatically selects it as the destination. Verify the scene and inputs in OBS. See [X-S20 recording limits](docs/USB-CAMERA.md) and [setup and shortcuts](docs/SETUP.md).

### LEDLYD Integration

For lighting alone, double-click [LEDLYD Integration.command](LEDLYD%20Integration.command) with FX3 Director closed. In the main app, choose **Lights → Add LEDLYD light** or **Window → LEDLYD Integration**. Choose **Try demo** to practise with a simulated white key light and colour backlight without Bluetooth.

Connect a lamp, name it, then choose **Add light** for another. Select the light you want to adjust. **Controls are live** and each lamp has its own confirmed reading and status. Colour controls appear after the lamp reports HSI mode during this connection. See [light setup](docs/SETUP.md#ledlyd-integration) for compatibility and hardware checks.

> **Need setup help?** Open Codex or Claude Code in an empty folder, paste this page's link and ask it to help you install the app.

## How it works

```
FX3 or X-S20 ──USB──► FX3 Director ──► Codex or Claude Code (optional)
     │                    │
     │                    ├──► amaran Desktop, LEDLYD or local WLED
     └──HDMI card──► OBS ◄┘
```

With sharing enabled, a direction request sends the selected provider a still, local measurements and the settings currently available. The app checks proposed changes against the current devices and permissions. More in [How it works](docs/HOW-IT-WORKS.md).

## Your privacy

- **AI starts off.** In **Director → AI off**, choose Codex or Claude Code. The first successful check for a new provider enables **Text & preview**. The check sends no prompt or image. Click the provider name to change [**AI sharing**](docs/AI.md#choose-what-to-share), model or voice settings. Applying a saved set stays local.
- **Allow AI adjustments** starts on for new supported cameras and lights. To exclude a device from AI changes, turn off its switch in **Studio** for the camera or **Lights** for individual lights. Connecting equipment alone never starts AI direction.
- **Script previews and lighting alerts are optional.** Both start off under **AI sharing**. If you turn on **Alert me when lighting changes**, a sustained change can send a still for advice at most once every ten minutes, even during recording. Alerts never change equipment settings.
- Apple's on-device speech recognition turns voice into text on the Mac. AI requests can share that text, the brief, shot lines and rig context.
- Camera recordings stay on the card or phone. OBS recordings stay on the Mac. The app does not attach recorded movies or microphone audio to AI requests.
- **Save & Connect** stores a Blackmagic phone’s name, address, identifiers and plain-text Remote Camera password in this Mac’s app preferences. **Connect Once** skips saving. Use [Saved phones](docs/BLACKMAGIC.md#reconnect-a-saved-phone) to update or forget a phone.
- Recording a call? Tell the other person first. In many places that is the law.

## What has been tested

| Part | Tested with |
|---|---|
| Sony | One FX3 (ILME-FX3A) |
| Fujifilm | X-S20 3.30, USB preview, reversible changes to ISO, shutter, aperture, white balance and Kelvin temperature, and camera timer start/stop with USB preview off |
| amaran | One Ray 360c with amaran Desktop 1.3 |
| LEDLYD | Operation confirmed on Mac with physical LEDLYD lamps. Simultaneous control, HSI and reconnect recovery still need hardware verification. |
| Computer | One Mac with Apple silicon |

If you try another camera or light, [share your results](CONTRIBUTING.md).

## Good to know

- USB control uses model-specific commands. Test a short take before a shoot. Simultaneous HDMI monitoring and X-S20 card recording still need hardware verification.
- Some local saves run on the app’s UI thread. If storage stalls, controls including Stop can become unresponsive; stop recording directly on the camera, phone or in OBS if needed.
- Play back a short recording to check sound and focus.
- Use the built-in looks as a starting point and adjust for your room.

## Help make it better

See [Extending the studio](docs/EXTENDING.md) for registration examples, capability boundaries and offline tests. Ideas, bug reports and new cameras are welcome. Start with [CONTRIBUTING.md](CONTRIBUTING.md).

## Licence and credits

[MIT](LICENSE): use it, change it, share it, even commercially. Keep the licence note.
Credits are in [ACKNOWLEDGEMENTS.md](ACKNOWLEDGEMENTS.md).

Not made by, connected to or endorsed by Sony, Fujifilm, Aputure/amaran, OBS, OpenAI or Anthropic. Their names belong to them.
