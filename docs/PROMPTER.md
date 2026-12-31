# Teleprompter

## Read the selected shot

Choose a shot with dialogue in **Director** and record as usual. Its lines appear over the camera or HDMI preview, stay still during the countdown and scroll with the take. The pace uses the shot length and word count. Short lines stay in place. Stopping returns you to the first line for a retake.

**Automatic shot lines** starts on. You can switch it off in **Director** or under **Prompter → Director shots → Camera overlay**. The app remembers your choice. With macOS **Reduce Motion** enabled, scroll these preview lines manually.

When you choose **Record in OBS** in the app, the lines follow that take. **Mark timed section** starts the lines again for each section while the OBS file keeps recording. Always check the recording indicator for your chosen destination.

## Keep one reader open across shots

1. Open **Prompter** and choose **Director shots**. Pick the first shot.
2. Choose a display. For **Mac window**, click **Open shot reader**. For **Phone or tablet**, click **Connect phone or tablet** and scan the QR code. For **Camera overlay**, click **Open shot controls** to rehearse or enable **Follow my voice** and click **Start voice prompter**.
3. Press **Play** to rehearse, or start a take as usual. Each take starts at the first word. With **Follow my voice** off, the reader uses the shot duration. **Pause** and **Restart** affect the text only. A timed take still ends on its timer.
4. Select another shot in **Director** or **Prompter**. The same reader updates when you change shots or a review moves you forward. A shot without dialogue clears the previous lines. You can return to **Studio** and leave the reader running.

Choose **End Prompter** to stop the reader, change displays or switch scripts. The automatic preview lines return if enabled. Under **Text and layout**, change the text size, choose **Mirror for glass** for a beamsplitter or save a preset. The Mac remembers the display, layout per display, voice preference and microphone. Launching the app leaves the microphone and browser sharing off.

## Read a separate script

Choose **Prompter → My script**. Paste your text or choose **Copy shot lines** with an empty draft. Click **Start Prompter** on the Mac or **Connect phone or tablet**, then **Play**. This script keeps its place when you change shots or start a take. Choose **End Prompter** to edit the draft. It lasts until you quit.

## Read from a phone or tablet

**The page uses unencrypted HTTP with no password or pairing.** Anyone who can reach the address can be the first reader and see your text before playback starts.

Join the same trusted Wi-Fi and scan the QR code or enter the address shown on the Mac. Check the phone’s screen timeout before mounting it. When you see **Display connected**, the QR code disappears. Control playback from the Mac. A second browser sees **Display in use**.

Keep the reader tab visible. Hiding the tab clears its text and disconnects it. A brief Wi-Fi interruption holds the last phrase for up to six seconds. When the Mac detects a disconnect, it pauses playback. Return to the tab, wait for **Display connected** and press **Resume**. If the Mac’s address changes, scan the new QR code. **End Prompter** stops sharing.

## Follow your voice

Choose **Prompter → Microphone** before you start or while paused. Use **Test mic** to check the level, then enable **Follow my voice**. Switching inputs keeps your reading position, connected display and OBS audio settings. Director voice commands pause during testing and prompting.

If the microphone disconnects, the reader pauses. Choose a different input, reconnect and select **Retry voice**, or choose **Use timer**. Press **Resume** to continue. Recording is unaffected.

With **Follow my voice** on, press **Play** or start a linked take and wait for **Listening**. The Mac and browser readers guide you one word ahead of the last match and adjust the speed of line changes to your pace. The slider stays on the matched word. Silence holds your place. Clearly restarting a nearby sentence can rewind the text. Pausing or moving by hand returns the guide to the actual position. With voice following off, **Play** scrolls at a steady pace.

English recognition runs on the Mac. On macOS 26 or later, **Listening with Dictation** means the reader is using Apple’s live dictation model. Names, model numbers and longer terms from scripted passages help it recognise your vocabulary. Cue notes are excluded. The reader can use Apple’s Speech Transcriber if Dictation is unavailable. Older systems use local speech recognition. First use may require a language download. The prompter does not save microphone audio or send it to the phone.

## Markers and manual controls

In **My script**, put each optional marker on its own line. Director shots display dialogue literally.

- `[SCRIPT]` begins prepared lines. Unmarked text starts in this mode.
- `[CUE]` shows a talking point. Use **Next section** between cards. With voice following on, read the opening words of the next scripted section to resume automatically.
- `[PAUSE]` holds until you press **Resume** on the Mac.

Use the word arrows, slider or section buttons to find your place. In the reader window, Space toggles playback, ↑ and ↓ move by word, and ← and → move by section.

Live microphone tracking, phone displays and reading through glass still need hardware checks.
