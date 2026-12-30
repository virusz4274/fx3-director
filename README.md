# FX3 Director

**An AI director for people who film themselves.**

It looks at your shot, sets your Sony FX3 and your amaran light for you, and tells you out loud what to fix: *"Turn on the lamp on your left." "Move your chair a little." "You're set. Press the red button and go."*

Built by [Saad (@saadsells)](https://www.instagram.com/saadsells/), a sales trainer who films alone and doesn't know much about cameras. Built with [Claude Code](https://claude.com/claude-code). Free and open source.

![FX3 Director running with its built-in demo camera](docs/screenshot.png)

*This picture uses the built-in demo camera. You can try the app without an FX3.*

## What it does

| | |
|---|---|
| **Directs you out loud** | Looks at the live picture, asks for one thing at a time, checks whether you did it, then moves on. |
| **Listens to you** | Say "Director, make it warmer" or "I can't move the chair". It answers and works around it. |
| **[USB Camera](docs/USB-CAMERA.md)** | Preview live video, read seven movie settings and set ISO on the Fujifilm X-S20 over USB. Works without OBS or Claude. |
| **Sets the FX3** | ISO, shutter, iris, white balance, picture profile and focus mode, over one USB cable. |
| **Sets the light** | Brightness, white temperature and colour, through the amaran Desktop app. |
| **LEDLYD Integration** | Control multiple connected lights independently. Adjust white temperature or, on compatible lights, hue and saturation. Works without a camera, OBS, amaran or Claude. |
| **One-click looks** | 26 ready looks: 6 for day, 20 for night. Keep four of each on the main screen, or save your own. |
| **Colour** | 7 colour looks, correction sliders, and "match this picture" for a reference you like. |
| **Records through OBS** | Landscape, vertical, sales call and live. Your mic and the other person are saved on separate tracks. |
| **Writes the script** | Tell it what you're making. It plans the shots and shows your lines on a teleprompter. |
| **Reviews the take** | Looks at stills from the take, then says keep it or go again, and why. |
| **Cleans up skin** | Softens spots on a copy of the video. The original is never changed. On by default for videos and reels; untick it to save disk space. |

## What you need

**For everything**
- A Mac with macOS 14 or newer
- Apple's free developer tools (`xcode-select --install`)
- [Claude Code](https://claude.com/claude-code), installed and signed in. The director's eyes and brain run on **your** Claude account and count towards your usage.

**For your real setup** (each one is optional)
- Sony FX3 and a USB-C data cable
- An amaran light, added to the free amaran Desktop app
- [OBS](https://obsproject.com) and an HDMI capture card, to record on the Mac

Without Claude Code you can still use the camera controls, light controls, looks and recording. You lose the directing, script and review.

## Install

```bash
git clone https://github.com/saadsells/fx3-director.git
```

```bash
cd fx3-director && zsh build.sh
```

```bash
open "FX3 Director.app"
```

No camera yet? Choose **Try the demo camera** when it opens.

Then follow [the setup guide](docs/SETUP.md). It covers the camera menu, the light, OBS and telling the app about your room.

### LEDLYD Integration

For lighting alone, double-click [LEDLYD Integration.command](LEDLYD%20Integration.command) with FX3 Director closed. If the main app is already running, use **Window → LEDLYD Integration**. Choose **Try demo** to practise with a simulated white key light and colour backlight without Bluetooth.

Connect a lamp, name it, then choose **Add light** for another. Select the light you want to adjust. **Controls are live** and each lamp has its own confirmed reading and status. Colour controls appear after the lamp reports HSI mode during this connection. See [light setup](docs/SETUP.md#ledlyd-integration) for compatibility and hardware checks.

> **Not technical?** Open Claude Code in an empty folder, paste this page's link and say: *"Install this for me and help me set it up."*

## How it works

```
Sony FX3 ──USB──►  FX3 Director  ──►  Claude Code (looks and decides)
   │                    │
   │                    ├──►  amaran Desktop  ──Bluetooth──►  your light
   └──HDMI card──►  OBS ◄┘  (records with the same colour look)
```

It takes a still, measures brightness and colour, and sends both to Claude with the settings your camera allows right now. Claude picks from those. The app makes each change and reads it back, so it reports what really happened. More in [How it works](docs/HOW-IT-WORKS.md).

## Your privacy

- **Stills from your camera are sent to Claude** when you ask it to direct, set a look, run a shot, or write a script. They go through your own Claude account.
- After you set a look, it also watches for the light changing, even while you record. If it changes a lot, the app sends one still and suggests a fix, at most once every 10 minutes. To turn this off, open the **View** menu at the top of the window and untick **Tell me when the light changes**.
- **Your voice stays on your Mac.** Apple's on-device speech recognition turns it into text. The text of what you ask is sent to Claude.
- Recordings stay on your Mac. There are no analytics and no accounts to create here.
- Recording a call? Tell the other person first. In many places that is the law.

## What has been tested

| Part | Tested with |
|---|---|
| Camera | One Sony FX3 (the ILME-FX3A version) |
| Light | One amaran Ray 360c, amaran Desktop 1.3 |
| Computer | One Mac with Apple silicon |

Other Sony cameras and amaran lights may work, but nobody has checked. If you try one, [tell us what happened](CONTRIBUTING.md). This is version 0.1, made for one desk and now shared. Expect rough edges.

## Good to know

- It controls the camera over USB in ways Sony doesn't officially support for this app. Use it at your own risk.
- It can't hear your sound or confirm perfect focus. Check both yourself.
- The looks were made in one room, so treat them as a starting point.

## Help make it better

Ideas, bug reports and new cameras are welcome. Start with [CONTRIBUTING.md](CONTRIBUTING.md).

## Licence and credits

[MIT](LICENSE): use it, change it, share it, even commercially. Keep the licence note.
Credits are in [ACKNOWLEDGEMENTS.md](ACKNOWLEDGEMENTS.md).

Not made by, connected to or endorsed by Sony, Aputure/amaran, OBS or Anthropic. Their names belong to them.
