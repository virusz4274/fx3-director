# Setup guide

Start with the app and your camera. Skip AI, lights or OBS if you only need manual USB control and camera recording.

## 1. Build and open
Run `zsh build.sh`, then open **FX3 Director.app**. Discovery leaves OBS and microphone listening off. For voice commands, open **Director**, click **AI off** or the current provider, then enable **Listen for “Director”**. Allow the macOS permissions for the features you use.

Press **Try demo** to look around first. **Simulate take** runs the camera timer without saving a video. Use the top-left camera menu to switch models or leave the demo.

## 2. Optional AI direction
1. Sign in to the CLI installed on your Mac. In **Director → AI off**, choose **Codex** or **Claude Code**. The first successful check for a new provider enables **Text & preview** without sending a prompt or image.
2. Click the provider name any time to change these settings. Under **Model**, keep the provider default or pick a model and effort. Use **Refresh models** after changing accounts. The [AI guide](AI.md) covers the optional Claude catalogue bridge and testing limits.
3. Check **AI sharing** below the model menu. Choose **Off**, **Text only** for scripts, or **Text & preview** for visual tasks. If sharing is limited, **Enable direction** selects **Text & preview** and verifies the provider when needed.
4. Check [**Allow AI adjustments**](AI.md#choose-what-the-director-can-adjust) in **Studio** for the camera and **Lights** for each light. New supported devices start with this switch on. Turn it off for any device you want to adjust yourself.

With **Text & preview**, **Include a preview when writing scripts** and **Alert me when lighting changes** are separate options under **AI sharing**. Both start off. Alerts can send a still during recording for [advice only](AI.md#what-leaves-the-mac).

## 3. Camera

Choose your camera above the instructions or in the top-left camera menu. Selecting a model leaves it disconnected until you click its connection button. If you already see an HDMI picture, the button below it connects the selected camera for control and keeps the HDMI preview.

### Fujifilm X-S20

1. Check for **firmware 3.30**. Select the movie dial position, **Network/USB Setting → Connection Mode → USB Tether Shooting Auto** and **USB Power Supply/Comm Setting → Auto**.
2. Close other camera control apps. Connect one powered-off X-S20 to the Mac with a USB data cable. Turn it on, close its menus and leave recording stopped. This is movie standby. No Wi-Fi connection is needed.
3. Choose **Fujifilm X-S20**, then **Connect in standby**. Allow removable volume access if prompted. The [USB Camera.command](../USB%20Camera.command) shortcut opens this same workspace with Fujifilm selected when the app is closed.
4. Check the preview and readings against the body. Menu selections change camera settings immediately. Select **White balance → Kelvin** before choosing a temperature. See [the X-S20 guide](USB-CAMERA.md) for verified settings and recording limits.

### Sony FX3

1. On the FX3, turn on **Remote Shooting (PC Remote)** and choose **USB**.
2. Plug a USB-C **data** cable into the camera and the Mac. A charge-only cable won't work.
3. If the camera asks, choose Remote Shooting.
4. Quit Imaging Edge and Photos. They can hold on to the camera.
5. Press **Connect**. Check for **Standby** above the picture and confirm the preview is live.

### Blackmagic Camera on a phone

In a [phone-enabled build](BLACKMAGIC.md), open Blackmagic Camera on the same trusted Wi-Fi network. Choose **Blackmagic Camera → Connect phone…**, select your phone and enter its Remote Camera password. **Save & Connect** remembers the phone and saves its password in plain text in app preferences on this Mac. Choose **Reconnect** after a drop or restart. **Connect Once** leaves saved details unchanged.

### Other cameras

Choose an HDMI input in the toolbar’s **Monitor** menu to preview it independently of USB control. If the picture freezes, check the cable and camera output, choose **Monitor → Rescan inputs** and select the input again when available. If the capture device disconnects, the app requests USB preview without changing the recording destination. On an X-S20 card take, USB preview waits for a confirmed stop.

The optional [libgphoto2 provider](GPHOTO.md) reads selected settings on additional cameras. It requires a separate build and explicit camera selection.

## 4. Light

Open **Lights**, connect each lamp and confirm its reading. On later visits use **Studio → Reconnect saved lights** for disconnected LEDLYD lamps and WLED controllers. Check [Lights](LIGHTS.md) for individual connections and recovery.

Choose **Studio → Save this setup…**. Check the name, included lights and suggested roles, then choose **Save scene**. Next time choose **Review last setup…** before applying changes. For Day and Night quick sets, use **Assign role** in **Lights** first. See the [scene guide](SCENES.md) for profiles and selective recall.

### WLED

Choose **Lights → WLED controllers…** and enter the controller’s private IPv4 address. Grant local network permission if prompted. Check the master and segment readings before making any changes. Start with a solid, isolated linear segment, with outgoing sync, playlists and realtime input off.

### LEDLYD Integration

Choose **Lights → Add LEDLYD light** or **Window → LEDLYD Integration**. For just the light, quit FX3 Director and double-click [LEDLYD Integration.command](../LEDLYD%20Integration.command). This opens the standalone window without starting camera, microphone, amaran, AI or OBS services. Quit and reopen the main app to return to the full director.

**Try demo** simulates a white key light and an HSI colour backlight in memory. For the same demo from Terminal, run `"./FX3 Director.app/Contents/MacOS/FX3Director" --ledlyd --demo`.

1. Choose white (CCT) or colour (HSI) on the lamp or in the phone app. Disconnect the phone app and any other controller before connecting from the Mac.
2. Click **Find lamps** and grant Bluetooth access if prompted. Select a lamp. The search recognises `LTF_MWRGB`, `LYD_MWRGB` and `Bough_Systems` names. Check the reading against the lamp before adjusting it.
3. Look for **Saved on this Mac** after the first reading. Name the lamp and choose **Add light** to connect another. Select a lamp to see its own controls, confirmed reading and status. Each connection stays independent.
4. **Adjustments are live.** Sliders, step buttons, quick presets, colour swatches and **Use preset** set the selected lamp’s target immediately. During a fast drag the app groups nearby changes and sends the latest target.
5. While **Updating**, the lamp’s last confirmed reading appears separately from the target. Once the update finishes, check **Last reading** before using **Save reading**. You can recall only presets compatible with the selected lamp. Demo presets disappear when you end the demo.
6. Use **Disconnect** for one light or **Disconnect all** before switching the whole setup to another controller. The [saved lights](LIGHTS.md#ledlyd) stay listed. After restarting, choose **Reconnect** for a fresh reading.

**White controls** appear when the lamp reports a valid stored colour temperature. Adjust brightness and temperature or pick a quick temperature preset. The controls allow 1–100% brightness and 2500–9900 K in 100 K steps. Your lamp may support a narrower range.

If the light moves down and stops at 2600 or 2700 K when you ask for a lower temperature, the slider may use that minimum for this connection. **At minimum** means live adjustments are still available. To save a minimum across connections, choose **Use 2700 K as minimum for this light** when offered. **Reset range** restores the full slider. Setting or resetting the minimum leaves the lamp unchanged. Presets below the minimum are hidden until the range allows them again.

**Colour controls** appear only after a valid HSI report during this connection. If you change the mode on the lamp, click the refresh arrow. Adjust brightness, hue and saturation or choose a colour swatch. An RGB name alone cannot confirm colour support.

Finding, connecting, refreshing and saving a reading leave the light unchanged. You can move the temperature slider while the lamp is updating brightness. The app waits for confirmation before sending the latest setting.

**From light** means the controls have picked up the lamp’s current values. You can keep adjusting immediately. If the lamp reports a different setting after several checks, the app drops pending edits. No manual refresh is needed.

**Reconnecting** means the app is trying to reach the same light again. It reads the light before enabling adjustments and never replays an interrupted command. If all three attempts fail, check the light’s power and range, then click **Reconnect**. Other lights remain independent.

This integration requires connected mode. Broadcast-only lamps, power and effects are unsupported. A matching name does not guarantee compatibility.

### amaran

1. Install and open **amaran Desktop**, and add your light there.
2. Leave it open. Your light appears in FX3 Director within a few seconds.

## 5. OBS (to record on the Mac)
1. Install [OBS](https://obsproject.com) and open it once, then quit it.
2. Plug your HDMI capture card into the camera and the Mac.
3. Open **Output** in the inspector and press **Connect and set up OBS**. It turns on OBS's remote control and makes its own setup called "FX3 Director". Your other OBS setups are left alone.

OBS recordings go to **Movies > FX3 Director**. For Google Meet and similar, choose **OBS Virtual Camera** as your camera.

Setup can enable remote control and leave it on after you quit. It can launch OBS, create and select the app’s own profile and scenes, install colour filters and start the virtual camera. Discovery alone leaves OBS untouched. With the FX3, connecting OBS makes it the recording destination. The X-S20 defaults to its camera card. To record on the Mac, choose **Destination → OBS** below the picture.

Verify the scene and capture input in OBS itself. Selecting an HDMI view in FX3 Director only changes the preview. Test HDMI monitoring with your setup before relying on it during an X-S20 card take.

On calls, wear headphones. Otherwise the other person is recorded twice.

## 6. Tell it about your room
This is the step that makes the advice good. Copy the example file:

```bash
mkdir -p ~/Library/Application\ Support/FX3\ Director && cp -n rig.example.json ~/Library/Application\ Support/FX3\ Director/rig.json
```

Open it and change it to match your desk:

| Setting | What to write |
|---|---|
| `captureCard` | A unique part of the capture card name. An empty hint requires exactly one eligible external input |
| `microphone` | Part of your microphone's name. Leave empty for the Mac's own choice |
| `captureID` | Optional exact macOS capture device unique ID. Takes precedence over the name |
| `microphoneID` | Optional exact macOS audio device unique ID for speech and OBS. Takes precedence over the name |
| `light` | Where your light is and what is on it, in plain words |

Quit and reopen the app. If two inputs share a name, use their platform identifiers or disconnect the unused device. Missing pins never fall back to the first device. Verify both inputs in OBS before filming.

## 7. First shoot
1. Check framing, focus, sound, battery and card space. For immediate changes, use **Studio → Quick sets**, choose **Day** or **Night** and click **Apply**. To review changes first, choose **Scenes**. For optional AI coaching, choose **Director → Direct me**.
2. Check **Destination** below the picture. Click **Record to card** for a camera test or **Record in OBS** for a Mac recording. On X-S20 card takes, the app pauses USB preview automatically because concurrent preview interfered with stopping the recording in testing.
3. Press **Stop camera** or **Stop OBS** and check the selected destination. For camera takes, confirm the camera has stopped and play back the card clip. An OBS timer only reports OBS activity.

**Timed take** runs a five-second countdown and uses the current shot duration plus two seconds, or 17 seconds without a shot. **Director → Run this shot** adds AI setup and review when available. A camera take started by the job stops at the end. OBS keeps recording until you press **Stop OBS**. Use **Mark timed section** to mark another take in a running OBS recording. Look below the monitor for the result or open **Director → Notes** to read it again.

**Streaming** has its own controls in **Output**. To end a stream, choose **End stream** and confirm. If the OBS session or output changes during confirmation, check OBS and choose the action again. After a disconnect, check recording and streaming directly in OBS before continuing.

To read your lines, choose a shot with dialogue in **Director** and record. **Automatic shot lines** is on by default. Long lines scroll over the preview when the take starts. With **Reduce Motion** enabled in macOS, scroll manually.

Open [**Prompter**](PROMPTER.md) and choose **Director shots** to follow each take on a Mac window, camera overlay or phone browser on trusted Wi-Fi. Choose **My script** to read independently. The **Microphone** picker is beside the voice controls. Switch inputs before you start or while paused.

**Local files.** Under `~/Library/Application Support/FX3 Director/`, `sets.v2.json` keeps role-based scenes alongside the untouched `sets.json`. The first successful migration keeps existing slots and references. `Takes/` holds one JSON file per take, including its shot ID when known, outcome, observed times, optional OBS offset, available file path and optional review. Earlier take notes are preserved. An entry marked starting or recording after a crash needs a physical check. Keep these files private. To roll back, quit the app and use the previous build with the original files. Back up new sets before moving or removing the v2 archive.

To keep a look, open the ellipsis menu beside a quick set and choose **Save current setup as** for that slot.

### What survives a restart

| On this Mac | When you reopen FX3 Director |
| --- | --- |
| Lights | [LEDLYD and WLED](LIGHTS.md) entries return after a successful first reading. Use **Reconnect saved lights** or **Reconnect** beside a device to read current settings. amaran Desktop manages its own paired lights. |
| Lighting and camera settings | Use **Save reading…** for an LEDLYD preset or **Save this setup…** for a [scene](SCENES.md). The active equipment profile remembers roles and AI adjustment choices. Reopening the app never sends the last slider values to hardware. |
| Layout and colour | The most recent settings tab and inspector visibility return, along with framing guides, shot preview visibility and your Day or Night Quick Set choice. Each camera source has its own saved monitor look and colour correction. |
| Prompter | The preferred display, voice setting, microphone, text size and mirroring for each view, and named layouts are in `prompter.v1.json`. The draft clears on quit. Starting a reader, microphone or browser session requires a new action. |
| Director | The generated script, selected shot, take counts and keep marks are in `script.json`. The app remembers **Speak notes** and each provider’s model, effort and sharing choices. A detected account or runtime change clears that provider’s sharing permissions. The brief, unsent prompts and on-screen conversation are temporary. Take records have their own files. |
| Output | The selected OBS format and automatic cleanup preference return. Confirm the destination before each shoot. OBS setup, microphone listening and recording require a new action. |

The full offline demo uses temporary settings. **Leave demo** in the camera menu brings back the saved display and colour choices. The standalone LEDLYD demo also keeps changes in memory. If a saved file fails to load, read the warning before making changes. Keep a backup of the original file before repairing it.

**Monitor colour** flags unreadable values and leaves those preferences alone until you choose **Replace unreadable settings…**. Check the current look and sliders for the selected camera before confirming.

A manual take stopped and confirmed through the app counts toward the shot selected when recording started. A continuous OBS file with completed timed sections counts those sections once. Replacing the saved script asks for confirmation because it also replaces shot progress. Individual take logs and recordings stay in place.

Use one copy of FX3 Director at a time. If you see a warning that saved data changed elsewhere, reopen the app to load the latest data. Check any edits you made after the warning.

### Shortcuts

- **Option-Command-I** shows or hides the inspector. **Option-Command-1** through **Option-Command-5** open **Studio**, **Lights**, **Director**, **Output** and **Prompter**, respectively.
- **Shift-Command-S** opens **Scenes** when the controls are unlocked.
- **Shift-Command-R** starts or stops the recording shown in the bar. Check the destination first.
- **Shift-Command-T** starts **Timed take** or **Mark timed section** when OBS is already recording.
- Press **Return** in the Director message field to send a request or answer a question. A look request can send a photo and change camera settings.
- Press **Esc** while **Cancel task** is visible to cancel the current job. This also requests a stop for a camera take started by that job. Check the body. Stop manual takes and OBS recordings separately.

## If something goes wrong
| You see | Try |
|---|---|
| FX3 isn't accepting control | Set the Sony USB mode to Remote Shooting, then press Connect |
| X-S20 missing | Check USB Tether Shooting Auto, movie standby and macOS removable volume access. Click Connect in standby |
| X-S20 stop or connection error | Check the body immediately. Stop there if needed and confirm standby before reconnecting |
| The amaran light isn't listed | Open amaran Desktop and check the light is on and added there |
| "OBS is open, but its remote control is off" | Quit OBS, then press Connect and set up OBS |
| It can't hear you | Turn on Dictation in System Settings > Keyboard |
| AI unavailable | Check the selected CLI's sign-in, choose **Refresh models** and review [sharing permissions](AI.md). |
| The picture is squeezed in a call | Choose OBS Virtual Camera in the call app, not the capture card |
