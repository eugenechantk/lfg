import { test, expect, describe, beforeEach, afterEach } from "bun:test";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { rmSync, mkdtempSync } from "node:fs";

let dir: string;
beforeEach(() => {
  dir = mkdtempSync(join(tmpdir(), "lfg-push-"));
  process.env.LFG_PUSH_STORE = join(dir, "push-devices.json");
});
afterEach(() => {
  delete process.env.LFG_PUSH_STORE;
  rmSync(dir, { recursive: true, force: true });
});

// Import lazily after the env is set so the module reads the temp path.
async function store() {
  return await import("./store.ts");
}

describe("device store (SC4)", () => {
  test("empty store lists nothing", async () => {
    const s = await store();
    expect(await s.listDevices()).toEqual([]);
    expect(await s.deviceCount()).toBe(0);
  });

  test("register persists a device and dedupes by token", async () => {
    const s = await store();
    await s.registerDevice({ token: "tok1", env: "sandbox", owner: "me@x.com" });
    await s.registerDevice({ token: "tok1", env: "production" }); // same token, new env
    const list = await s.listDevices();
    expect(list.length).toBe(1);
    expect(list[0].env).toBe("production");
    expect(list[0].owner).toBe("me@x.com"); // preserved across upsert
  });

  test("registration survives a fresh read (restart)", async () => {
    const s = await store();
    await s.registerDevice({ token: "tok2", env: "sandbox" });
    // Re-read from disk (the module reads the file every call — simulates restart).
    const again = await s.listDevices();
    expect(again.map((d) => d.token)).toContain("tok2");
  });

  test("register stores a normalized hidden set and an omitted one keeps it", async () => {
    const s = await store();
    await s.registerDevice({ token: "h", env: "sandbox", hiddenDirs: ["/Users/e/.gbrain/", "relative", "*/gbrain-cli-*"] });
    expect((await s.listDevices())[0].hiddenDirs).toEqual(["/Users/e/.gbrain", "*/gbrain-cli-*"]);
    // An old app build re-registers without the field: it must not unmute.
    await s.registerDevice({ token: "h", env: "sandbox" });
    expect((await s.listDevices())[0].hiddenDirs).toEqual(["/Users/e/.gbrain", "*/gbrain-cli-*"]);
    // An explicit empty list is a real "show everything".
    await s.registerDevice({ token: "h", env: "sandbox", hiddenDirs: [] });
    expect((await s.listDevices())[0].hiddenDirs).toEqual([]);
  });

  test("unregister removes a device", async () => {
    const s = await store();
    await s.registerDevice({ token: "a", env: "sandbox" });
    await s.registerDevice({ token: "b", env: "sandbox" });
    await s.unregisterDevice("a");
    const list = await s.listDevices();
    expect(list.map((d) => d.token)).toEqual(["b"]);
  });
});

describe("stale device pruning", () => {
  test("drops only devices not seen for 60 days and keeps the rest untouched", async () => {
    const s = await store();
    const day = 86_400_000, now = 1_000 * day;
    const devices = [
      { token: "fresh", platform: "ios", env: "production", owner: null, createdAt: now - 400 * day, lastSeenAt: now - 1 * day },
      { token: "edge", platform: "ios", env: "production", owner: null, createdAt: now - 400 * day, lastSeenAt: now - 59 * day },
      { token: "stale", platform: "ios", env: "sandbox", owner: null, createdAt: now - 400 * day, lastSeenAt: now - 61 * day },
    ];
    await Bun.write(process.env.LFG_PUSH_STORE!, JSON.stringify(devices));
    expect(await s.pruneStaleDevices(s.STALE_DEVICE_MS, now)).toBe(1);
    expect((await s.listDevices()).map((d) => d.token)).toEqual(["fresh", "edge"]);
    expect(await s.pruneStaleDevices(s.STALE_DEVICE_MS, now)).toBe(0);
  });
});
