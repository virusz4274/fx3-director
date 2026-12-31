# AI providers

To let an existing chat ask the running Mac app for studio readings or propose changes, use [External assistants (MCP)](MCP.md). This page covers requests started inside Director.

AI starts **off**. Preview, manual camera and light controls, saved looks and timed takes work locally. Choose a provider only when you want help with a script, a look, live direction, take review or lighting advice.

## Choose a model

1. Sign in using your own [Codex CLI](https://developers.openai.com/codex/cli/) or [Claude Code](https://code.claude.com/docs/en/cli-reference). The app starts the selected executable directly. It does not install a runtime, prompt for secrets or copy login tokens.
2. In **Director**, click **AI off** or the current provider and choose **Codex** or **Claude Code**. The first successful account and model check for a new provider enables **Text & preview**. Existing sharing choices stay in place. The check can use the network but sends no prompt or image.
3. Under **Model**, follow the provider default or choose a specific catalogue entry. Use **Refresh models** after an account or configuration change. The menu shows the model ID beside its label. The **Effort** menu appears when the provider offers effort levels. Leave it at **Provider default** to omit the override.

## Voice commands and spoken notes

In **Director**, click the current provider or **AI off** to find **Voice**. Enable **Listen for “Director”** for this session or change **Speak notes**. The app remembers the spoken notes preference. Voice commands pause during prompting and microphone tests. Select the input for **Follow my voice** in [Prompter](PROMPTER.md).

## Choose what to share

In **Director**, click the current provider to open **AI sharing** below the model menu. The button shows the current sharing level. A bell indicates that lighting alerts are enabled. The app saves your choices separately for each provider and verifies the provider when needed. Connecting equipment alone never captures a still for AI or sends a request.

- **Off** blocks requests to this provider. You can turn sharing off while offline.
- **Text only** lets you request a script using your brief and production context.
- **Text & preview** also lets you request a look, live direction or take review using stills. **Enable direction** selects this level when sharing is limited.

Two optional switches are available with **Text & preview**. Both start off and turn off again if you limit sharing.

- **Include a preview when writing scripts** adds a still to script requests.
- **Alert me when lighting changes** can automatically send a still for advice, even during a take. Alerts never adjust equipment. Earlier alerts carry over only if both the lighting notification and the provider’s automatic advice permission were on.

The app stores the model, effort, sharing choices and an opaque fingerprint of the reported account and runtime locally. If it detects a different account or runtime, it clears sharing for that provider. Verify the account and choose a sharing level again. Some login methods cannot distinguish between two keys, so turn sharing off before switching accounts. Choosing **AI off** in the provider picker pauses requests and keeps saved choices. If another window changes the saved preferences, the app pauses sharing here. Reopen the app to load the latest choices.

A job keeps its model and effort through follow-ups and review. A removed model or unsupported effort blocks the request until you change the selection. The last response shows the requested and reported model, or **unknown** when the runtime supplies no evidence. A detected reroute discards the answer. Model lists expire after five minutes. Availability, cost and access limits depend on your provider.

## Choose what the Director can adjust

Before asking for a look or direction, check **Allow AI adjustments** in **Studio** for the camera and **Lights** for each light or segment. It starts on for new supported equipment, including lights without a scene role. Existing off choices stay off. Connecting equipment does not trigger AI adjustments.

The active [equipment profile](SCENES.md) remembers the switch for each camera source and each light or segment. All phones using the Blackmagic Camera source share one camera switch in that profile. Changing a light’s role keeps its choice. Turning a switch off blocks future AI commands for that device. Commands already sent can still take effect. Manual controls and local scene recall remain available.

## What leaves the Mac

| Task | Shared material |
| --- | --- |
| Script | Your brief and production context. A live image is optional. |
| Look | A fresh graded frame, local measurements, the request and available controls. |
| Live direction | Up to three ordered stills, including any reference and previous frame, plus dialogue and permitted controls. |
| Take review | One to three fresh samples from the take. A missing preview skips review. |
| Lighting advice | When enabled, a sustained local change can send a still and measurements, including during recording. The answer can contain advice only. |

Context can include the rig description, format, current script line, shot details, light roles and speech transcribed on the Mac. Keep sensitive information out of those fields. Requests send JPEG stills. No recorded movie or microphone audio is attached. A cancelled request may have already reached the provider. Check the selected provider's data policies before using client material.

## Runtime details

- The app checks common installation directories and its own PATH. The optional user-default keys `advisor.codex.executable`, `advisor.claude.executable` and `advisor.node.executable` take absolute paths to trusted executables. An invalid override blocks that executable.
- **Codex** uses the [App Server stdio protocol](https://developers.openai.com/codex/app-server/), the OpenAI backend and visible pages of `model/list`. It requests an ephemeral thread only for an authorised query. The adapter checks effective tool settings, disables configured MCP servers for its own process, and requires a read-only sandbox with network access off for commands. Incompatible configurations stop the request. It accepts a final answer only after the matching turn completes. See the [configuration reference](https://developers.openai.com/codex/config-reference/).
- **Claude Code** checks login status and required CLI flags. It uses structured stream JSON with safe mode, empty tools, strict MCP configuration and session persistence disabled. The CLI default remains available if the optional catalogue bridge cannot load. In this mode no effort overrides are offered. A pinned model cannot silently fall back to the default. The [SDK catalogue](https://code.claude.com/docs/en/agent-sdk/typescript#modelinfo) does not establish image support for every alias. The adapter uses Claude Code's image-message format and an application limit of three stills. Verify compatibility on synthetic material first.
- The adapters use a temporary working directory and bounded process I/O. They request tool restrictions and reject unexpected operations. These measures depend on trusted CLI installations and managed settings. They do not constitute a separate OS security boundary. The app validates structured responses locally before applying a proposal.

### Optional Claude catalogue bridge

The base app works without Node or the Claude Agent SDK. For live Claude model and effort discovery, use a Node installation with a compatible `@anthropic-ai/claude-agent-sdk`. Copy [claude-catalog.mjs](../tools/claude-catalog.mjs) beside that project's `node_modules` and set `advisor.claude.bridge` to the absolute script path. The default location is `~/Library/Application Support/FX3 Director/AI/claude-catalog.mjs`. With the standard app bundle identifier, an example override is

```zsh
defaults write com.saadsells.fx3director advisor.claude.bridge -string "/absolute/path/to/claude-catalog.mjs"
```

Restart the app, select Claude Code and refresh. The bridge calls [supportedModels()](https://code.claude.com/docs/en/agent-sdk/typescript#query) with the selected Claude executable, then closes the stream without sending a user message. Use provider-supported authentication. Review [Anthropic's authentication guidance](https://code.claude.com/docs/en/legal-and-compliance#authentication-and-credential-use) before distributing an SDK integration.

## Verification status

Codex CLI 0.167.0 on macOS passed catalogue discovery and tool configuration checks. A live **Set the look** request with a generated frame adjusted a simulated camera and one permitted simulated light. The Swift tests use synthetic streams for both providers, including ordered images, model changes, cancellation, quota-independent errors and permission checks. Run `node --test tools/claude-catalog.test.mjs` for the optional bridge test without a real SDK or account. Demo mode uses local fixtures.

Claude Code catalogue discovery and inference with a signed-in account, along with AI adjustments on physical equipment, still need verification. CLI options and response formats can change. Use **AI off** to keep working locally when a provider fails.
