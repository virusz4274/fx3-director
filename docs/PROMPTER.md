# Teleprompter

## Read the selected shot

Choose a shot with dialogue in **Director** and record as usual. Its lines appear over the camera or HDMI preview, stay still during the countdown and scroll with the take. The pace uses the shot length and word count. Short lines stay in place. Stopping returns you to the first line for a retake.

**Automatic shot lines** starts on. You can switch it off in **Director** or **Prompter**. The app remembers your choice. Opening **Prompter** also lets you switch shots without starting a separate reader. With macOS **Reduce Motion** enabled, scroll the lines manually.

When you choose **Record in OBS** in the app, the lines follow that take. **Mark timed section** starts the lines again for each section while the OBS file keeps recording. Always check the recording indicator for your chosen destination.

## Read a separate script

For rehearsals, a phone display or voice tracking, open **Prompter** in the toolbar. Starting a separate reader hides automatic shot lines until you choose **End Prompter**. The reader’s playback is independent of recording. A timed take can end while the text is paused.

1. Choose **Mac → Window** to rehearse without a camera, **Mac → Camera overlay** to read over the preview, or **Browser** for a phone or tablet.
2. Paste your script or choose **Copy shot lines** when available. Selecting a different shot leaves this copy unchanged. The draft lasts until you quit.
3. Adjust **Text size** and enable **Mirror for glass** for a beamsplitter. The Mac remembers both settings per view. Use **Presets** to save named layouts.
4. Choose **Start Prompter**, then **Play** when ready. **End Prompter** returns to setup so you can edit the draft or change displays.

## Read from a phone or tablet

**The page uses unencrypted HTTP with no password or pairing.** Anyone who can reach the address can be the first reader and see your text before playback starts.

Join the same trusted Wi-Fi and scan the QR code or enter the address shown on the Mac. Check the phone’s screen timeout before mounting it. Control playback from the Mac once you see **Display connected**. A second browser sees **Display in use**.

Keep the reader tab visible. Hiding the tab clears its text and disconnects it. A brief Wi-Fi interruption holds the last phrase for up to six seconds. When the Mac detects a disconnect, it pauses playback. Return to the tab, wait for **Display connected** and press **Resume**. If the Mac’s address changes, scan the new QR code. **End Prompter** stops sharing.

## Follow your voice

While paused, enable **Follow my voice**, choose a microphone and use **Test Microphone** to check the level. The Mac remembers this input separately from OBS. Director voice commands pause during testing and prompting.

With **Follow my voice** on, press **Play** and wait for **Listening**. The Mac and browser readers guide you one word ahead of the last match and adjust the speed of line changes to your pace. The slider stays on the matched word. Silence holds your place. Clearly restarting a nearby sentence can rewind the text. Pausing or moving by hand returns the guide to the actual position. With voice following off, **Play** scrolls at a steady pace.

English recognition runs on the Mac. On macOS 26 or later, **Listening with Dictation** means the reader is using Apple’s live dictation model. Names, model numbers and longer terms from scripted passages help it recognise your vocabulary. Cue notes are excluded. The reader can use Apple’s Speech Transcriber if Dictation is unavailable. Older systems use local speech recognition. First use may require a language download. The prompter does not save microphone audio or send it to the phone.

## Markers and manual controls

Put each optional marker on its own line.

- `[SCRIPT]` begins prepared lines. Unmarked text starts in this mode.
- `[CUE]` shows a talking point. Use **Next section** between cards. With voice following on, read the opening words of the next scripted section to resume automatically.
- `[PAUSE]` holds until you press **Resume** on the Mac.

Use the word arrows, slider or section buttons to find your place. In the reader window, Space toggles playback, ↑ and ↓ move by word, and ← and → move by section.

Live microphone tracking, phone displays and reading through glass still need hardware checks.
