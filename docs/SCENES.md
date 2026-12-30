# Scenes and equipment profiles

Choose **Scenes** in the toolbar or press **Shift-Command-S**. A profile assigns real equipment to roles. A scene stores the settings for those roles. You can keep several scenes for the same room and reuse a scene with compatible equipment in another room. Neither collection has a fixed number of slots.

## Set up a room

1. Connect the camera in standby and connect the [lights](LIGHTS.md) you want to use. A light must report its current settings before you can capture them.
2. Open **Equipment profiles**. **My studio** inherits the previous light assignments on first launch. Select **New** and enter a name such as “Desk”. Use **Include current camera** to limit scene camera changes to that camera. If the camera has no stable identifier, the app can check only the model. An unpinned profile can work with lights alone or with the currently connected camera.
3. Assign a light or segment to each role. You can remove an assignment while a device is disconnected. A light can fill one role in the active profile. Edits are saved in that profile on this Mac.
4. Choose a profile to make it active. Changing profiles does not connect hardware or send settings. Reconnect your equipment, including WLED, when needed. **New** copies the active light assignments. **Duplicate** also copies the saved camera choice. Both start with AI adjustment permissions off. To delete a profile, select another one first.

## Save and recall a scene

- Choose **New scene from setup**. The app takes a snapshot at that moment. Give it a unique name and select the camera settings, individual light controls and colour look you want to keep. Including temperature also selects Kelvin white balance when needed. A reference picture is optional and stays local.
- Check any omissions before saving. An unassigned lamp or a lamp without a valid reading cannot be captured. Mark a light **Optional** if the scene should still work when that light is absent or incompatible.
- Select the scene in the library. Uncheck settings to leave them alone for this recall. Choose **Review changes…** and compare the current and requested values. A missing required light, unavailable camera choice or camera mismatch blocks the change. Connect the equipment, choose another profile or exclude that setting. Use **Refresh** after the app receives new readings.
- Choose **Apply scene**. The app rechecks the review before sending commands. Camera changes run first, then lights and finally the look. A look also updates the managed output if OBS is connected. The scene never starts recording, changes the recording destination or selects an OBS profile. No AI service is needed.
- Check the results. If something fails, earlier changes can remain. **Review restore…** offers a separate one-level restore for confirmed changes with known prior values while the same equipment and readings are available. Applying an already matching scene again keeps the previous restore if it is still valid. Unchanged lights are left out of the restore. It does not retry uncertain commands or restore after a relaunch.

## Manage a library

Use **Manage** to rename, duplicate, export or delete a scene. **Edit included settings…** removes settings or changes which lights are optional. **Update from current setup…** captures a fresh snapshot and initially selects the saved fields that are still available. Check the omissions before replacing a scene. The original reference picture stays unless you choose a new one.

**Copy from slot** copies the settings from a Day or Night slot. The eight slots and their existing pictures stay separate. For immediate recall, open **Studio → Quick sets**, choose **Day** or **Night** and click **Apply** beside a set. Its ellipsis menu lets you choose a different look or save the current setup to that slot. Named scenes use the review step.

When the app warns that lights or settings will be left out, choose **Cancel** to keep the previous setup. Reconnect the equipment, assign missing roles in **Lights** and capture again. Updating a scene with unavailable settings asks for confirmation. Quick Sets also ask before dropping an existing reference picture or replacing a custom setup with a built-in look. If a new Quick Set picture or its archive fails to save, the previous pair stays in place.

Quick Sets initially follow the time of day. Once you choose **Day** or **Night**, that group reopens on this Mac. If the saved slots cannot be read, Quick Sets stay unavailable, including voice recall and **Copy from slot**. If a library has changed in another window, a warning stops the older copy from overwriting it. Reopen the app to load the newer file.

**Export…** saves a JSON file with the scene name, selected camera settings and model type, light roles and settings, and any included look. Check the name before sharing. Device assignments, local identifiers, pictures, AI permissions and notes stay on the Mac. **Import…** adds a new scene and resolves name collisions. It never applies settings. Profiles remain local so someone else's hardware cannot be assigned by an imported scene.

The library lives in `~/Library/Application Support/FX3 Director/scenes.v1.json`, with optional JPEGs in `Scene Images`. Profiles live in app preferences. The app leaves unrecognised archives untouched. Launching with `--demo` uses a temporary library and temporary profiles.

## What physical verification means

Offline tests simulate device responses. For a real check, connect the intended equipment in standby, record its starting readings and save a test scene. Change a reversible value on each device, recall the scene and compare the actual camera display and lamp readings with the requested values. Check the picture against the reference for framing and how the light falls. Try restore and check the original readings again. A camera setting or light reporting success cannot confirm where a lamp is pointing. This check needs no recording. Video and audio playback are separate tests.
