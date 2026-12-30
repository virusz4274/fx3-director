import assert from "node:assert/strict";
import test from "node:test";
import { catalog } from "./claude-catalog.mjs";

test("model enumeration sends no message and closes on both success and error", async () => {
  for (const failure of [false, true]) {
    let closed = 0;
    let firstItem;
    const query = ({prompt, options}) => {
      assert.equal(options.pathToClaudeCodeExecutable, "/synthetic/claude");
      assert.deepEqual(options.tools, []);
      assert.equal(options.strictMcpConfig, true);
      assert.equal(options.persistSession, false);
      firstItem = prompt.next();
      return {
        async supportedModels() {
          if (failure) throw new Error("offline");
          return [{value: "alias", displayName: "Test", supportedEffortLevels: ["future"], privateField: true}];
        },
        close() { closed += 1; }
      };
    };
    const result = catalog(query, "/synthetic/claude");
    if (failure) await assert.rejects(result, /offline/);
    else {
      const metadata = JSON.parse(JSON.stringify(await result));
      assert.deepEqual(metadata, {
        version: 1,
        models: [{value: "alias", displayName: "Test", supportedEffortLevels: ["future"]}]
      });
    }
    assert.equal((await firstItem).done, true);
    assert.equal(closed, 1);
  }
});
