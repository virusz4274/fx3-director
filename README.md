# FX3 Director

**An AI director for people who film themselves.**

It looks at your shot, adjusts your Sony FX3 or Fujifilm X-S20 and your amaran light, and tells you out loud what to fix. *"Turn on the lamp on your left." "Move your chair a little."*

Built by [Saad (@saadsells)](https://www.instagram.com/saadsells/), a sales trainer who films alone and doesn't know much about cameras. Built with [Claude Code](https://claude.com/claude-code). Free and open source.

![FX3 Director running with its built-in demo camera](docs/screenshot.png)

*This picture uses the built-in demo camera. You can try either camera in the same workspace.*

## What it does

| | |
|---|---|
| **Directs you out loud** | Looks at the live picture, asks for one thing at a time, checks whether you did it, then moves on. |
| **Listens to you** | Say "Director, make it warmer" or "I can't move the chair". It answers and works around it. |
| **[Fujifilm X-S20](docs/USB-CAMERA.md)** | Preview the shot, change movie settings and start or stop recording to the camera card over USB. Requires firmware 3.30. USB preview pauses during camera recording. |
| **Sets the FX3** | ISO, shutter, iris, white balance, picture profile and focus mode, over one USB cable. |
| **Sets the light** | Brightness, white temperature and colour, through the amaran Desktop app. |
| **LEDLYD Integration** | Control multiple connected lights independently. Adjust white temperature or, on compatible lights, hue and saturation. Works without a camera, OBS, amaran or Claude. |
| **One-click looks** | 26 ready looks: 6 for day, 20 for night. Keep four of each on the main screen, or save your own. |
| **Colour** | 7 colour looks, correction sliders, and "match this picture" for a reference you like. |
| **Records through OBS** | Landscape, vertical, sales call and live. Your mic and the other person are saved on separate tracks. |
| **Writes the script** | Tell it what you're making. It plans the shots and shows your lines on a teleprompter. |
| **Reviews the take** | When live frames are available during a directed take, Claude reviews a few stills. An X-S20 card take with USB alone skips this step. |
| **Cleans up skin** | Softens spots on a copy of a local video. Automatic cleanup applies to OBS video and reel files. |

## What you need

**For everything**
- A Mac with macOS 14 or newer
- Apple's free developer tools (`xcode-select --install`)
- [Claude Code](https://claude.com/claude-code), installed and signed in. The director's eyes and brain run on **your** Claude account and count towards your usage.

**For your real setup** (each one is optional)
- Sony FX3 or Fujifilm X-S20 (firmware 3.30) and a USB data cable
- An amaran light, added to the free amaran Desktop app
- [OBS](https://obsproject.com) and an HDMI capture card, to record on the Mac

Without Claude Code you can still use manual camera and light controls, colour correction and recording. Directing, script writing and review require Claude.

## Install

Download or clone this version of the project. Build and open the app from its root folder.

```bash
zsh build.sh
open "FX3 Director.app"
```

No camera yet? Choose **Try demo**. Use the camera menu at the top left to switch models.

For the X-S20, use **USB Tether Shooting Auto** in movie standby. Select **Fujifilm X-S20** and click **Connect in standby**. [USB Camera.command](USB%20Camera.command) opens the same workspace with Fujifilm selected on a fresh launch. No Wi-Fi or Fujifilm SDK is required.

**Check the record button before each take.** On the X-S20, **REC** targets the card by default. Check the camera indicator and play back a test clip. **REC OBS** targets the Mac. Verify the scene and capture input in OBS independently of the Director viewer. See [X-S20 operation and test limits](docs/USB-CAMERA.md) and the [setup guide](docs/SETUP.md).

### LEDLYD Integration

For lighting alone, double-click [LEDLYD Integration.command](LEDLYD%20Integration.command) with FX3 Director closed. If the main app is already running, use **Window → LEDLYD Integration**. Choose **Try demo** to practise with a simulated white key light and colour backlight without Bluetooth.

Connect a lamp, name it, then choose **Add light** for another. Select the light you want to adjust. **Controls are live** and each lamp has its own confirmed reading and status. Colour controls appear after the lamp reports HSI mode during this connection. See [light setup](docs/SETUP.md#ledlyd-integration) for compatibility and hardware checks.

> **Not technical?** Open Claude Code in an empty folder, paste this page's link and say: *"Install this for me and help me set it up."*

## How it works

```
FX3 or X-S20 ──USB──► FX3 Director ──► Claude Code (optional)
     │                    │
     │                    ├──► amaran Desktop ──Bluetooth──► light
     └──HDMI card──► OBS ◄┘
```

When you request direction, the app takes a still, measures brightness and colour, and sends both to Claude with the settings your camera allows right now. It applies supported changes and reads them back. More in [How it works](docs/HOW-IT-WORKS.md).

## Your privacy

- **AI requests can send stills to Claude** through your own account. Directing, look requests, one-click sets, script writing and directed takes can include a live photo, a saved reference or review frames. Manual USB controls and preview work locally.
- **View → Tell me when the light changes** is on by default. After a look is set, a sustained change can send a still for advice at most once every 10 minutes while live frames are available, including during recording. Untick it to turn off automatic requests.
- **Your voice stays on your Mac.** Apple's on-device speech recognition turns it into text. The text of what you ask is sent to Claude.
- Camera recordings stay on the card. OBS recordings stay on the Mac. The app does not send the video files to Claude.
- Recording a call? Tell the other person first. In many places that is the law.

## What has been tested

| Part | Tested with |
|---|---|
| Sony | One FX3 (ILME-FX3A) |
| Fujifilm | X-S20 3.30, USB preview, reversible changes to ISO, shutter, aperture, white balance and Kelvin temperature, and camera timer start/stop with USB preview off |
| Light | One amaran Ray 360c, amaran Desktop 1.3 |
| Computer | One Mac with Apple silicon |

Other Sony cameras and amaran lights may work, but nobody has checked. If you try one, [tell us what happened](CONTRIBUTING.md). This is version 0.1, made for one desk and now shared. Expect rough edges.

## Good to know

- USB control uses model-specific commands. Test a short take before a shoot. Simultaneous HDMI monitoring and X-S20 card recording still need hardware verification.
- It can't hear your sound or confirm perfect focus. Check both yourself.
- The looks were made in one room, so treat them as a starting point.

## Help make it better

Ideas, bug reports and new cameras are welcome. Start with [CONTRIBUTING.md](CONTRIBUTING.md).

## Licence and credits

[MIT](LICENSE): use it, change it, share it, even commercially. Keep the licence note.
Credits are in [ACKNOWLEDGEMENTS.md](ACKNOWLEDGEMENTS.md).

Not made by, connected to or endorsed by Sony, Fujifilm, Aputure/amaran, OBS or Anthropic. Their names belong to them.
