# Teleprompter

## Read the selected shot

Choose a shot with dialogue in **Director** and record as usual. Its lines appear over the camera or HDMI preview, stay still during the countdown and scroll with the take. The pace uses the shot length and word count. Short lines stay in place. Stopping returns you to the first line for a retake.

**Automatic shot lines** starts on. You can switch it off in **Director** or under **Prompter → Director shots → Camera overlay**. The app remembers your choice. With macOS **Reduce Motion** enabled, scroll these preview lines manually.

When you choose **Record in OBS** in the app, the lines follow that take. **Mark timed section** starts the lines again for each section while the OBS file keeps recording. Always check the recording indicator for your chosen destination.

## Keep one reader open across shots

1. Open **Prompter** and choose **Director shots**. Pick the first shot.
2. Choose a display. For **Mac window**, click **Open shot reader**. For **Phone or tablet**, click **Connect phone or tablet** and scan the QR code. For **Camera overlay**, click **Open shot controls** to rehearse or enable **Follow my voice** and click **Start voice prompter**.
3. Press **Play** to rehearse, or start a take as usual. Each take starts at the first word. With **Follow my voice** off, the reader uses the shot duration. **Pause** and **Restart** affect the text only. A timed take still ends on its timer.
4. Select another shot in **Director** or **Prompter**, or choose **Done & next** in Director. The same reader follows the selected shot; a shot without dialogue clears the previous lines. **Retake** resets the linked reader without starting a recording.

Open **Prompter** from the toolbar even when the inspector is hidden, or choose the **Prompter** tab in the inspector. Switch tabs while the reader runs. The toolbar shows a return action named for the tab you came from, such as **Back to Lights**.

Choose **End Prompter** to stop the reader, change displays or switch scripts. The automatic preview lines return if enabled. Under **Text and layout**, change the text size, choose **Mirror for glass** for a beamsplitter or save a preset. The Mac remembers the display, layout per display, voice preference and microphone. Launching the app leaves the microphone and browser sharing off.

Prompter preferences save in the background. Rapid adjustments can be combined, so intermediate values may never be written. Keep the app open while its saving warning is visible. If a save fails or cannot be verified, the latest preferences remain in memory but may not be on disk; open **Prompter** to review the warning and inspect the original file or folder before reopening. The app stops saving further prompter changes in that session rather than overwriting a conflict or an uncertain result. An ordinary quit asks before discarding pending or unsaved preferences; a forced quit or crash can still lose them. Demo changes are temporary, and returning from the in-app demo retains the live preferences and any save failure warning. If the camera changes mode just as you act, review Prompter and repeat the action. Changes made to the settings file elsewhere during demo are not automatically reloaded; a later save can report a conflict.

## Read a separate script

Choose **Prompter → My script**. Paste your text or choose **Copy shot lines** with an empty draft. Click **Start Prompter** on the Mac or **Connect phone or tablet**, then **Play**. This script keeps its place when you change shots or start a take. Choose **End Prompter** to edit the draft. It lasts until you quit. If a Director shot is available, it is the initial source until you explicitly choose **My script**; switching sources does not erase the draft.

## Read from a phone or tablet

**The page uses unencrypted HTTP with no password or pairing.** Anyone who can reach the address can be the first reader and see your text before playback starts.

Join the same trusted Wi-Fi and scan the QR code or enter the address shown on the Mac. Check the phone’s screen timeout before mounting it. When you see **Display connected**, the QR code disappears. Control playback from the Mac. A second browser sees **Display in use**.

Keep the reader tab visible. Hiding the tab clears its text and disconnects it. A brief Wi-Fi interruption holds the last phrase for up to six seconds. When the Mac detects a disconnect, it pauses playback. Return to the tab, wait for **Display connected** and press **Resume**. If the Mac’s address changes, scan the new QR code. **End Prompter** stops sharing.

## Follow your voice

Choose **Prompter → Microphone** before you start or while paused. Use **Test mic** to check the level, then enable **Follow my voice**. Switching inputs keeps your reading position, connected display and OBS audio settings. Director voice commands pause during testing and prompting.

If the microphone disconnects, the reader pauses. Choose a different input, reconnect and select **Retry voice**, or choose **Use timer**. Press **Resume** to continue. Recording is unaffected.

With **Follow my voice** on, press **Play** or start a linked take and wait for **Listening**. The Mac and browser readers guide you one word ahead of the last match and adjust the speed of line changes to your pace. The slider stays on the matched word. Silence holds your place. Clearly restarting a nearby sentence can rewind the text. Pausing or moving by hand returns the guide to the actual position. With voice following off, **Play** scrolls at a steady pace.

English recognition runs on the Mac. On macOS 26 or later, **Listening with Dictation** means the reader is using Apple’s live dictation model. Names, model numbers and longer terms from scripted passages help it recognise your vocabulary. Cue notes are excluded. The reader can use Apple’s Speech Transcriber if Dictation is unavailable. Older systems use local speech recognition. First use may require a language download. The prompter does not save microphone audio or send it to the phone.

## Follow paraphrases

In **Prompter**, turn on **Follow my voice** and choose **Hybrid intelligence** before starting the reader or while paused. This works with **My script** and **Director shots** on all three displays. The Mac remembers your choice. The microphone only starts when you test it or begin voice playback.

| Choice | When to use it |
| --- | --- |
| Regular voice tracking | Default. Follow the written words using the Mac’s on-device speech recognition. |
| Apple Intelligence | Use the on-device Apple language model when macOS makes it available. |
| Gemma 4 E2B | Use the smaller local model. The optional download is 3.35 GB. |
| Gemma 4 E4B | Recommended for paraphrases. The optional download is 5.15 GB. |

Give each thought its own sentence or line. Read as usual, say a point in your own words or take a detour. The Mac keeps tracking exact words while it checks the meaning of recent speech against nearby lines. Two matching predictions on fresh speech can return you to the next idea. For a larger jump, say a distinctive phrase from that line. If the reader holds, repeat the opening words or use the Mac controls. A match never skips a cue, releases a marked pause or changes recording.

For a rehearsal, start the reader and wait for **Ready to follow paraphrases** before pressing **Play**. Regular tracking continues while the selected model loads or if it becomes unavailable. Pause to switch models. **End Prompter** releases the local model. A model can miss a return or choose the wrong line, especially in repetitive scripts. Rehearse with your own microphone before a take.

### Gemma files

The app checks for the exact 4-bit model on this Mac. **Found on this Mac** means it can use a shared file in place. Hover over the label for its location. It checks the configured shared folder, `~/Models` and known llama.cpp, LM Studio, Hugging Face and Ollama cache paths. Only the pinned Google GGUF files with matching size and SHA-256 digest can load. Other formats and quantizations need a separate download.

If needed, choose **Download** to get the selected weights from Google on Hugging Face. You can cancel and retry. The app stores verified downloads in `~/Library/Application Support/FX3 Director/Models`. **Delete** removes only the selected app-managed copy. Shared files remain untouched. The app uses one model at a time. Speech, recent transcripts and script excerpts stay on this Mac during matching. No assistant account or MCP connection is required.

### Optional Gemma build

The native build supports the existing speech engines and Apple Intelligence where available. For Gemma on Apple silicon with macOS 27 or later, prepare the local dependencies and use the [full-feature staged build](../CONTRIBUTING.md#build-and-verify-a-change). The packager checks the reviewed Homebrew installations of llama.cpp 1.2.0 (build 13368), ggml 1.3.0, libomp 23.1.8 and openssl@4 4.1.1 in `/opt/homebrew/opt`. It bundles and signs the helper, libraries, Metal plugins and notices. The wrapper points the app to the verified weights in `.local/models`; the weights remain outside the app. This is a local build, not a portable distribution.

## Markers and manual controls

In **My script**, put each optional marker on its own line. Director shots display dialogue literally.

- `[SCRIPT]` begins prepared lines. Unmarked text starts in this mode.
- `[CUE]` shows a talking point. Use **Next section** between cards. With voice following on, read the opening words of the next scripted section to resume automatically.
- `[PAUSE]` holds until you press **Resume** on the Mac.

Use the word arrows, slider or section buttons to find your place. In the reader window, Space toggles playback, ↑ and ↓ move by word, and ← and → move by section.

The phone reader has been checked over Wi-Fi, and a MacBook Air microphone test followed a short synthetic English sample played through its speakers. Test a normal reading session with your voice, phone and glass before a shoot.
