// Optional model metadata bridge, used only by explicitly configured installations.
import { isAbsolute } from "node:path";
import { pathToFileURL } from "node:url";

export async function catalog(query, pathToClaudeCodeExecutable) {
  if (!pathToClaudeCodeExecutable || !isAbsolute(pathToClaudeCodeExecutable)) {
    throw new Error("Expected an absolute Claude Code executable path.");
  }
  // The streaming input must remain open through initialization. It never yields a user message.
  let finish;
  const done = new Promise(resolve => { finish = resolve; });
  const session = query({
    prompt: (async function* () { await done; })(),
    options: {
      pathToClaudeCodeExecutable,
      tools: [],
      strictMcpConfig: true,
      mcpServers: {},
      persistSession: false,
      permissionMode: "dontAsk",
      settingSources: [],
      extraArgs: { "safe-mode": null, "disable-slash-commands": null }
    }
  });
  let closed = false;
  function close() {
    if (closed) return;
    closed = true;
    finish();
    session.close();
  }
  process.once("SIGTERM", close);
  try {
    const models = (await session.supportedModels()).map(({
      value, displayName, resolvedModel, supportsEffort, supportedEffortLevels
    }) => ({ value, displayName, resolvedModel, supportsEffort, supportedEffortLevels }));
    return { version: 1, models };
  } finally {
    process.removeListener("SIGTERM", close);
    close();
  }
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  const { query } = await import("@anthropic-ai/claude-agent-sdk");
  process.stdout.write(JSON.stringify(await catalog(query, process.argv[2])) + "\n");
}
