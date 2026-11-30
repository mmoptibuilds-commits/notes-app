import { describe, expect, it, beforeAll, beforeEach, vi, afterEach } from "vitest";
import { readFile } from "node:fs/promises";
import { PGlite } from "@electric-sql/pglite";
import worker, { type Env } from "../src/worker.js";
import {
  accessToken,
  base64url,
  readState,
  redirectAllowed,
  sha256,
  signedState,
  verifyAccess,
  verifyRefreshToken,
  verifyGoogleIdToken,
} from "../src/auth.js";
import { CoordinatorStore } from "../src/coordinator.js";
import { NeonDatabase, type Database } from "../src/db.js";

const secret = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA";
const id = "11111111-1111-4111-8111-111111111111";
const digest = "a".repeat(64);
class MemoryStorage {
  values = new Map<string, unknown>();
  async get<T>(k: string) {
    return this.values.get(k) as T | undefined;
  }
  async put<T>(k: string, v: T) {
    this.values.set(k, v);
  }
  async delete(k: string) {
    return this.values.delete(k);
  }
  async take<T>(k: string) {
    const v = this.values.get(k) as T | undefined;
    this.values.delete(k);
    return v;
  }
}
const pg = new PGlite();
let databaseQueryCount = 0;
const database: Database = {
  async query(sql, params = []) {
    databaseQueryCount++;
    const r = await pg.query(sql, params as never[]);
    return { rows: r.rows as never[] };
  },
};
const doState = new MemoryStorage();
const fakeNs = {
  idFromName: () => ({}),
  get: () => ({
    fetch: async (input: RequestInfo | URL, init?: RequestInit) => {
      const req = new Request(input, init),
        u = new URL(req.url),
        body = req.method === "POST" ? ((await req.json()) as any) : {};
      if (u.pathname === "/head")
        return Response.json(
          (await doState.get("head")) ?? { libraryId: null, state: "empty", seq: 0 },
        );
      if (u.pathname === "/advance") {
        const current = (await doState.get<any>("head")) ?? {
          libraryId: null,
          state: "empty",
          seq: 0,
        };
        const n = body.head;
        const head = {
          ...n,
          seq: Math.max(current.libraryId === n.libraryId ? current.seq : 0, n.seq),
        };
        await doState.put("head", head);
        return Response.json(head);
      }
      if (u.pathname === "/code") {
        await doState.put("code:" + body.code, body.value);
        return Response.json({ ok: true });
      }
      if (u.pathname === "/take") {
        const value = await doState.get<any>("code:" + body.code);
        await doState.delete("code:" + body.code);
        return Response.json({ value: value && value.exp > Date.now() ? value : null });
      }
      return new Response("", { status: 404 });
    },
  }),
} as unknown as Env["COORDINATOR"];
const env: Env = {
  DATABASE_URL: "postgres://fake.invalid/db",
  SESSION_SECRET: secret,
  OWNER_SUB: "test-owner-sub",
  GOOGLE_CLIENT_ID: "client-test",
  PUBLIC_URL: "https://worker.example.invalid",
  ALLOWED_REDIRECTS: '["com.mmoptibuilds.notes:/cloud-auth","http://127.0.0.1/"]',
  ENVIRONMENT: "test",
  COORDINATOR: fakeNs,
  DB: database,
};
const isolatedFixture = async () => {
  await pg.exec("DELETE FROM records; DELETE FROM blobs; DELETE FROM library; DELETE FROM devices");
  await pg.query("INSERT INTO devices(id,name,refresh_hash) VALUES($1,'synthetic','hash')", [id]);
  await pg.query(
    "INSERT INTO library(id,state,uploader_device_id) VALUES($1,'ready',$1)",
    [id],
  );
  const token = await accessToken(secret, id, Math.floor(Date.now() / 1000) + 60);
  return {
    pg,
    env,
    token,
    clean: async () =>
      pg.exec("DELETE FROM records; DELETE FROM blobs; DELETE FROM library; DELETE FROM devices"),
  };
};

const seedRecords = async (localPg: PGlite, count: number, bodyLength = 32) => {
  await localPg.query("DELETE FROM records");
  await localPg.query("UPDATE library SET seq=$1", [count]);
  for (let seq = 1; seq <= count; seq++) {
    const noteId = `00000000-0000-4000-8000-${seq.toString().padStart(12, "0")}`;
    await localPg.query(
      "INSERT INTO records(kind,id,rev,seq,digest,row) VALUES('note',$1,1,$2,$3,$4::jsonb)",
      [noteId, seq, digest, JSON.stringify({ body: "x".repeat(bodyLength), seq })],
    );
  }
};

const request = (path: string, method = "GET", body?: unknown, token?: string) =>
  new Request("https://worker.example.invalid" + path, {
    method,
    headers: {
      ...(body === undefined ? {} : { "content-type": "application/json" }),
      ...(token ? { authorization: `Bearer ${token}` } : {}),
    },
    body: body === undefined ? undefined : JSON.stringify(body),
  });

beforeAll(async () => {
  await pg.exec(await readFile(new URL("../migrations/0001_initial.sql", import.meta.url), "utf8"));
  await pg.exec(
    await readFile(new URL("../migrations/0002_changes_bytes.sql", import.meta.url), "utf8"),
  );
});

describe("cryptography and state", () => {
  it("signs and verifies access tokens, rejects tampering and expiry", async () => {
    const good = await accessToken(secret, "device", Math.floor(Date.now() / 1000) + 60);
    expect(await verifyAccess(secret, good)).toMatchObject({ dev: "device" });
    expect(await verifyAccess(secret, good + "x")).toBeNull();
    const expired = await accessToken(secret, "device", 1);
    expect(await verifyAccess(secret, expired)).toBeNull();
  });
  it("rejects arbitrary refresh strings before querying the database", async () => {
    const before = databaseQueryCount;
    const response = await worker.fetch(
      request("/v1/auth/refresh", "POST", { refresh: "random string" }),
      env,
    );
    expect(response.status).toBe(401);
    expect(databaseQueryCount).toBe(before);
    expect(await verifyRefreshToken(secret, "random string")).toBe(false);
  });
  it("signs state and rejects tampering and expiry", async () => {
    const value = {
      challenge: "c",
      redirect: "com.mmoptibuilds.notes:/cloud-auth",
      appState: "a".repeat(16),
      nonce: "n",
      name: "device",
      exp: Date.now() + 60_000,
    };
    const signed = await signedState(secret, value);
    expect(await readState(secret, signed)).toMatchObject(value);
    expect(await readState(secret, signed + "x")).toBeNull();
    expect(await readState(secret, await signedState(secret, { ...value, exp: 1 }))).toBeNull();
  });
  it("accepts only configured app redirects", () => {
    const allowed =
      '["com.mmoptibuilds.notes:/cloud-auth","com.mmoptibuilds.notes.cloudtest:/cloud-auth","http://127.0.0.1/"]';
    expect(redirectAllowed("com.mmoptibuilds.notes:/cloud-auth", allowed)).toBe(true);
    expect(redirectAllowed("com.mmoptibuilds.notes.cloudtest:/cloud-auth", allowed)).toBe(true);
    expect(redirectAllowed("com.mmoptibuilds.notes:/cloud-auth/elsewhere", allowed)).toBe(false);
    expect(redirectAllowed("https://attacker.example.invalid/", allowed)).toBe(false);
    expect(redirectAllowed("http://127.0.0.1:42342/cb", allowed)).toBe(true);
    expect(redirectAllowed("http://127.0.0.1:42342/elsewhere", allowed)).toBe(false);
    expect(redirectAllowed("http://attacker@127.0.0.1:42342/cb", allowed)).toBe(false);
  });
  it("consumes one-time codes once, rejects expiry and keeps the head monotonic", async () => {
    let now = 1000;
    const storage = new MemoryStorage(),
      store = new CoordinatorStore(storage, () => now);
    await store.putCode("one", { challenge: "c", name: "x", exp: 2000 });
    expect(await store.takeCode("one")).toMatchObject({ challenge: "c" });
    expect(await store.takeCode("one")).toBeUndefined();
    await store.putCode("expired", { challenge: "c", name: "x", exp: 1001 });
    now = 1002;
    expect(await store.takeCode("expired")).toBeUndefined();
    expect(await store.advance({ libraryId: id, state: "ready", seq: 5 })).toMatchObject({
      seq: 5,
    });
    expect(await store.advance({ libraryId: id, state: "ready", seq: 3 })).toMatchObject({
      seq: 5,
    });
  });
  it("uses the Neon HTTP SQL wire shape and parses JSON values", async () => {
    let seen: Request | undefined;
    const client = new NeonDatabase(
      "postgres://user:password@db.example.invalid/app",
      async (input, init) => {
        seen = new Request(input, init);
        return Response.json({
          fields: [{ name: "result", dataTypeID: 3802 }],
          rows: [['{"ok":true}']],
        });
      },
    );
    const result = await client.query("SELECT $1::jsonb", [{ x: 1 }]);
    expect(new URL(seen!.url).href).toBe("https://db.example.invalid/sql");
    expect(seen!.headers.get("Neon-Connection-String")).toContain("postgres://");
    expect(await seen!.json()).toEqual({ query: "SELECT $1::jsonb", params: [{ x: 1 }] });
    expect(result.rows[0]).toEqual({ result: { ok: true } });
  });
  it("turns Neon raw-text booleans into booleans", async () => {
    const client = new NeonDatabase("postgres://user:password@db.example.invalid/app", async () =>
      Response.json({
        fields: [
          { name: "complete", dataTypeID: 16 },
          { name: "incomplete", dataTypeID: 16 },
          { name: "n", dataTypeID: 20 },
        ],
        rows: [["t", "f", "7"]],
      }),
    );
    const { rows } = await client.query<{ complete: boolean; incomplete: boolean; n: string }>(
      "SELECT 1",
    );
    expect(rows[0].complete).toBe(true);
    expect(rows[0].incomplete).toBe(false);
    expect(rows[0].n).toBe("7");
  });
  it("calls the global fetch without a `this` binding (Workers throw Illegal invocation otherwise)", async () => {
    const original = globalThis.fetch;
    const calls: unknown[] = [];
    globalThis.fetch = function (this: unknown, ..._args: Parameters<typeof fetch>) {
      if (this !== undefined && this !== globalThis) throw new TypeError("Illegal invocation");
      calls.push(1);
      return Promise.resolve(Response.json({ fields: [], rows: [] }));
    } as typeof fetch;
    try {
      await new NeonDatabase("postgres://user:password@db.example.invalid/app").query("SELECT 1");
    } finally {
      globalThis.fetch = original;
    }
    expect(calls).toHaveLength(1);
  });
  it("checks every Google ID token claim and its signature independently", async () => {
    const pair = await crypto.subtle.generateKey(
      {
        name: "RSASSA-PKCS1-v1_5",
        modulusLength: 2048,
        publicExponent: new Uint8Array([1, 0, 1]),
        hash: "SHA-256",
      },
      true,
      ["sign", "verify"],
    );
    const jwk = await crypto.subtle.exportKey("jwk", pair.publicKey);
    Object.assign(jwk, { kid: "test-kid", alg: "RS256", use: "sig" });
    const fetcher = async () => Response.json({ keys: [jwk] }) as Response,
      now = Date.now(),
      claims: any = {
        iss: "https://accounts.google.com",
        aud: "client-test",
        exp: Math.floor(now / 1000) + 60,
        iat: Math.floor(now / 1000),
        nonce: "nonce",
        email_verified: true,
        sub: "test-owner-sub",
      };
    const make = async (c: any) => {
      const enc = (v: unknown) => base64url(new TextEncoder().encode(JSON.stringify(v)));
      const head = enc({ alg: "RS256", kid: "test-kid" }),
        payload = enc(c),
        input = `${head}.${payload}`,
        sig = await crypto.subtle.sign(
          "RSASSA-PKCS1-v1_5",
          pair.privateKey,
          new TextEncoder().encode(input),
        );
      return `${input}.${base64url(new Uint8Array(sig))}`;
    };
    const envAuth = { GOOGLE_CLIENT_ID: "client-test", OWNER_SUB: "test-owner-sub" };
    expect(
      (await verifyGoogleIdToken(await make(claims), envAuth, now, fetcher, "nonce")).sub,
    ).toBe("test-owner-sub");
    const bad: [any, string][] = [
      [{ ...claims, iss: "evil" }, "iss"],
      [{ ...claims, aud: "wrong" }, "aud"],
      [{ ...claims, exp: 1 }, "exp"],
      [{ ...claims, iat: Math.floor(now / 1000) - 600 }, "iat"],
      [{ ...claims, nonce: "wrong" }, "nonce"],
      [{ ...claims, email_verified: false }, "email_verified"],
      [{ ...claims, sub: "other" }, "owner"],
    ];
    for (const [c, message] of bad)
      await expect(
        verifyGoogleIdToken(await make(c), envAuth, now, fetcher, "nonce"),
      ).rejects.toThrow(message);
    const noSub = { ...claims };
    delete noSub.sub;
    await expect(
      verifyGoogleIdToken(await make(noSub), envAuth, now, fetcher, "nonce"),
    ).rejects.toThrow("sub");
    const good = await make(claims),
      parts = good.split(".");
    parts[2] = base64url(new Uint8Array(256));
    await expect(
      verifyGoogleIdToken(parts.join("."), envAuth, now, fetcher, "nonce"),
    ).rejects.toThrow("signature");
  });
});

describe("google key rotation", () => {
  it("fetches the key set once more for an unknown key id, but not more than once a minute", async () => {
    const gen = () =>
      crypto.subtle.generateKey(
        {
          name: "RSASSA-PKCS1-v1_5",
          modulusLength: 2048,
          publicExponent: new Uint8Array([1, 0, 1]),
          hash: "SHA-256",
        },
        true,
        ["sign", "verify"],
      );
    const oldPair = await gen(),
      newPair = await gen();
    const publicJwk = async (pair: CryptoKeyPair, kid: string) =>
      Object.assign(await crypto.subtle.exportKey("jwk", pair.publicKey), {
        kid,
        alg: "RS256",
        use: "sig",
      });
    const oldJwk = await publicJwk(oldPair, "old-kid"),
      newJwk = await publicJwk(newPair, "new-kid");
    let served = [oldJwk],
      fetches = 0;
    const fetcher = async () => {
      fetches++;
      return Response.json({ keys: served }) as Response;
    };
    const sign = async (pair: CryptoKeyPair, kid: string, now: number) => {
      const enc = (v: unknown) => base64url(new TextEncoder().encode(JSON.stringify(v)));
      const input = `${enc({ alg: "RS256", kid })}.${enc({
        iss: "https://accounts.google.com",
        aud: "client-test",
        exp: Math.floor(now / 1000) + 60,
        iat: Math.floor(now / 1000),
        nonce: "n",
        email_verified: true,
        sub: "test-owner-sub",
      })}`;
      const sig = await crypto.subtle.sign(
        "RSASSA-PKCS1-v1_5",
        pair.privateKey,
        new TextEncoder().encode(input),
      );
      return `${input}.${base64url(new Uint8Array(sig))}`;
    };
    const envAuth = { GOOGLE_CLIENT_ID: "client-test", OWNER_SUB: "test-owner-sub" };
    // Far in the future so the module-level cache from other tests is stale.
    const t0 = Date.now() + 3 * 60 * 60_000;
    await verifyGoogleIdToken(await sign(oldPair, "old-kid", t0), envAuth, t0, fetcher, "n");
    expect(fetches).toBe(1);
    // Google starts signing with a new key.
    served = [oldJwk, newJwk];
    const t1 = t0 + 70_000;
    await verifyGoogleIdToken(await sign(newPair, "new-kid", t1), envAuth, t1, fetcher, "n");
    expect(fetches).toBe(2);
    // A forged key id right after cannot trigger another fetch.
    const t2 = t1 + 1_000;
    await expect(
      verifyGoogleIdToken(await sign(newPair, "forged-kid", t2), envAuth, t2, fetcher, "n"),
    ).rejects.toThrow("signature");
    expect(fetches).toBe(2);
  });
});

describe("SQL contract", () => {
  it("pushes atomically, retries identical digests and returns current rows on CAS conflict", async () => {
    await pg.query("INSERT INTO devices(id,name,refresh_hash) VALUES($1,'test','x')", [id]);
    await pg.query("INSERT INTO library(id,state,uploader_device_id) VALUES($1,'ready',$1)", [id]);
    const row = { title: "synthetic only" },
      first = await database.query<any>("SELECT sync_push($1::uuid,$2::uuid,$3::jsonb) AS result", [
        id,
        id,
        JSON.stringify([{ kind: "note", id, baseRev: 0, digest, row }]),
      ]);
    expect(first.rows[0].result.results[0]).toMatchObject({ rev: 1, seq: 1, unchanged: false });
    const retry = await database.query<any>(
      "SELECT sync_push($1::uuid,$2::uuid,$3::jsonb) AS result",
      [id, id, JSON.stringify([{ kind: "note", id, baseRev: 0, digest, row }])],
    );
    expect(retry.rows[0].result.results[0].unchanged).toBe(true);
    const conflict = await database.query<any>(
      "SELECT sync_push($1::uuid,$2::uuid,$3::jsonb) AS result",
      [
        id,
        id,
        JSON.stringify([
          { kind: "note", id, baseRev: 0, digest: "b".repeat(64), row },
          { kind: "folder", id: "22222222-2222-4222-8222-222222222222", baseRev: 0, digest, row },
        ]),
      ],
    );
    expect(conflict.rows[0].result.conflicts).toHaveLength(1);
    const count = await pg.query("SELECT count(*)::int AS n FROM records");
    expect((count.rows[0] as any).n).toBe(1);
  });
  it("serializes concurrent pushes into consecutive sequence values and pages changes", async () => {
    const ids = ["33333333-3333-4333-8333-333333333333", "44444444-4444-4444-8444-444444444444"];
    const push = (noteId: string) =>
      database.query<any>("SELECT sync_push($1::uuid,$2::uuid,$3::jsonb) AS result", [
        id,
        id,
        JSON.stringify([
          { kind: "note", id: noteId, baseRev: 0, digest, row: { body: "synthetic" } },
        ]),
      ]);
    const values = await Promise.all(ids.map(push));
    const seqs = values.map((x) => Number(x.rows[0].result.results[0].seq)).sort((a, b) => a - b);
    expect(seqs[1]).toBe(seqs[0] + 1);
    const page = await database.query<any>("SELECT sync_changes(0,2) AS result");
    const rows = page.rows[0].result.rows;
    expect(rows.map((x: any) => Number(x.seq))).toEqual(
      [...rows.map((x: any) => Number(x.seq))].sort((a: number, b: number) => a - b),
    );
  });
  it("appends blobs at exact offsets and removes a mismatched completed digest", async () => {
    const bytes = "aGk=",
      correct = "8f434346648f6b96df89dda901c5176b10a6d83961dd3c1ac88b59b2dc327aa4";
    const wrong = await database.query<any>(
      "SELECT sync_blob_append($1,0,2,$2,$3,$4::uuid) AS result",
      ["c".repeat(64), "text/plain", bytes, id],
    );
    expect(wrong.rows[0].result.error).toBe("hash");
    const part = await database.query<any>(
      "SELECT sync_blob_append($1,0,3,$2,$3,$4::uuid) AS result",
      [correct, "text/plain", "aGk=", id],
    );
    expect(part.rows[0].result.offset).toBe(2);
    const mismatch = await database.query<any>(
      "SELECT sync_blob_append($1,0,2,$2,$3,$4::uuid) AS result",
      [correct, "text/plain", bytes, id],
    );
    expect(mismatch.rows[0].result.offset).toBe(2);
    const resumable = "e086b1b9f0b678f455968e6ddea3ad75cd67fc629b46922bd2f839b84e64e145";
    await database.query<any>("SELECT sync_blob_append($1,0,3,$2,$3,$4::uuid) AS result", [
      resumable,
      "text/plain",
      "aGk=",
      id,
    ]);
    const completed = await database.query<any>(
      "SELECT sync_blob_append($1,2,3,$2,$3,$4::uuid) AS result",
      [resumable, "text/plain", "WA==", id],
    );
    expect(completed.rows[0].result).toMatchObject({ offset: 3, complete: true });
    const blobOther = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa";
    await pg.query(
      "INSERT INTO devices(id,name,refresh_hash) VALUES($1,'synthetic other','hash')",
      [blobOther],
    );
    await pg.query("UPDATE library SET state='uploading'");
    const blocked = await database.query<any>(
      "SELECT sync_blob_append($1,0,2,$2,$3,$4::uuid) AS result",
      ["f".repeat(64), "text/plain", bytes, blobOther],
    );
    expect(blocked.rows[0].result.error).toBe("uploading");
    await pg.query("UPDATE library SET state='ready'");
    const capped = await database.query<any>(
      "SELECT sync_blob_append($1,0,20971521,$2,$3,$4::uuid) AS result",
      ["f".repeat(64), "text/plain", "", id],
    );
    expect(capped.rows[0].result.error).toBe("size");
  });
});

describe("request boundary", () => {
  it("returns the documented empty-library response for an authenticated device", async () => {
    const token = await accessToken(secret, id, Math.floor(Date.now() / 1000) + 60);
    const emptyDatabase: Database = {
      // The device is active; the library table has no row.
      query: async <T,>(sql: string) => ({ rows: (sql.includes("FROM devices") ? [{ id }] : []) as T[] }),
    };
    const response = await worker.fetch(request("/v1/library", "GET", undefined, token), {
      ...env,
      DB: emptyDatabase,
    });
    expect(response.status).toBe(404);
    expect(await response.json()).toEqual({ error: "library", message: "No library" });
  });

  it("rejects missing and invalid access tokens before touching the database", async () => {
    const untouched: Database = {
      query: async () => {
        throw new Error("database must not be touched");
      },
    };
    const unauthenticated = await worker.fetch(request("/v1/library"), { ...env, DB: untouched });
    const invalid = await worker.fetch(request("/v1/library", "GET", undefined, "not-signed"), {
      ...env,
      DB: untouched,
    });
    expect(unauthenticated.status).toBe(401);
    expect(invalid.status).toBe(401);
  });
  it("checks library ownership, uploading uploader, record count, body size and manifest paging", async () => {
    const token = await accessToken(secret, id, Math.floor(Date.now() / 1000) + 60),
      other = "66666666-6666-4666-8666-666666666666";
    await pg.query(
      "INSERT INTO devices(id,name,refresh_hash) VALUES($1,'other synthetic','other')",
      [other],
    );
    const otherToken = await accessToken(secret, other, Math.floor(Date.now() / 1000) + 60);
    const invalid = await worker.fetch(
      request(
        "/v1/push",
        "POST",
        { batchId: "x", libraryId: "77777777-7777-4777-8777-777777777777", rows: [] },
        token,
      ),
      env,
    );
    expect(invalid.status).toBe(409);
    await pg.query("UPDATE library SET state='uploading'");
    const blocked = await worker.fetch(
      request("/v1/push", "POST", { batchId: "x", libraryId: id, rows: [] }, otherToken),
      env,
    );
    expect(blocked.status).toBe(409);
    await pg.query("UPDATE library SET state='ready'");
    const tooMany = await worker.fetch(
      request(
        "/v1/push",
        "POST",
        { batchId: "x", libraryId: id, rows: Array.from({ length: 51 }, () => ({})) },
        token,
      ),
      env,
    );
    expect(tooMany.status).toBe(400);
    const largeBody = JSON.stringify({
        batchId: "x",
        libraryId: id,
        rows: [],
        padding: "x".repeat(270000),
      }),
      large = await worker.fetch(
        new Request("https://worker.example.invalid/v1/push", {
          method: "POST",
          headers: { authorization: `Bearer ${token}`, "content-type": "application/json" },
          body: largeBody,
        }),
        env,
      );
    expect(large.status).toBe(413);
    const manifest = await worker.fetch(
      request("/v1/manifest?limit=1", "GET", undefined, token),
      env,
    );
    const page = (await manifest.json()) as any;
    expect(manifest.status).toBe(200);
    expect(page.items.length).toBe(1);
    expect(page.more).toBe(true);
  });
  it("refuses another account, issues owner codes once, and enforces PKCE", async () => {
    const verifier = "v".repeat(43),
      state = await signedState(secret, {
        challenge: await sha256(verifier),
        redirect: "com.mmoptibuilds.notes:/cloud-auth",
        appState: "a".repeat(32),
        nonce: "test-nonce",
        name: "Synthetic device",
        exp: Date.now() + 60_000,
      });
    const other = await worker.fetch(
      new Request(
        `https://worker.example.invalid/v1/test/signin?state=${encodeURIComponent(state)}&account=other`,
      ),
      env,
    );
    expect(other.status).toBe(403);
    expect([...doState.values.keys()].some((k) => k.startsWith("code:"))).toBe(false);
    const owner = await worker.fetch(
      new Request(
        `https://worker.example.invalid/v1/test/signin?state=${encodeURIComponent(state)}&account=owner`,
      ),
      env,
    );
    expect(owner.status).toBe(200);
    const ownerHtml = await owner.text(),
      code = ownerHtml.match(/code=([A-Za-z0-9_-]+)/)?.[1] ?? "";
    expect(code.length).toBeGreaterThan(10);
    const mismatch = await worker.fetch(
      request("/v1/auth/token", "POST", { code, verifier: "w".repeat(43) }),
      env,
    );
    expect(mismatch.status).toBe(401);
    const replay = await worker.fetch(request("/v1/auth/token", "POST", { code, verifier }), env);
    expect(replay.status).toBe(401);
  });
  it("registers devices, rotates refresh tokens with a retry window, and caps active devices at five", async () => {
    const verifier = "s".repeat(43),
      code = "one-time-register-code";
    await doState.put("code:" + code, {
      challenge: await sha256(verifier),
      name: "Synthetic device",
      exp: Date.now() + 60_000,
    });
    const issued = await worker.fetch(request("/v1/auth/token", "POST", { code, verifier }), env),
      credentials = (await issued.json()) as any;
    expect(issued.status).toBe(200);
    expect(credentials.refresh).toMatch(/^r1\.[A-Za-z0-9_-]{43}\.[A-Za-z0-9_-]{43}$/);
    expect(await verifyRefreshToken(secret, credentials.refresh)).toBe(true);
    const first = await worker.fetch(
        request("/v1/auth/refresh", "POST", { refresh: credentials.refresh }),
        env,
      ),
      rotated = (await first.json()) as any;
    expect(first.status).toBe(200);
    expect(rotated.refresh).not.toBe(credentials.refresh);
    const retry = await worker.fetch(
        request("/v1/auth/refresh", "POST", { refresh: credentials.refresh }),
        env,
      ),
      retried = (await retry.json()) as any;
    expect(retry.status).toBe(200);
    expect(retried.refresh).toBe(credentials.refresh);
    for (const device of [
      "77777777-7777-4777-8777-777777777777",
      "88888888-8888-4888-8888-888888888888",
      "99999999-9999-4999-8999-999999999999",
    ])
      await pg.query("INSERT INTO devices(id,name,refresh_hash) VALUES($1,'synthetic','hash')", [
        device,
      ]);
    const sixth = "sixth-device-code";
    await doState.put("code:" + sixth, {
      challenge: await sha256(verifier),
      name: "Synthetic device",
      exp: Date.now() + 60_000,
    });
    const refused = await worker.fetch(
      request("/v1/auth/token", "POST", { code: sixth, verifier }),
      env,
    );
    expect(refused.status).toBe(409);
  });
  it("adds database byte counts to change records and rejects oversized pushed rows", async () => {
    const token = await accessToken(secret, id, Math.floor(Date.now() / 1000) + 60);
    const pageResponse = await worker.fetch(
      request("/v1/changes?since=0", "GET", undefined, token),
      env,
    );
    expect(pageResponse.status).toBe(200);
    const page = (await pageResponse.json()) as any;
    for (const row of page.rows) {
      const expected = await pg.query<{ bytes: number }>(
        "SELECT octet_length(row::text) AS bytes FROM records WHERE kind=$1 AND id=$2",
        [row.kind, row.id],
      );
      expect(row.bytes).toBe(Number(expected.rows[0].bytes));
    }
    const oversized = await worker.fetch(
      request(
        "/v1/push",
        "POST",
        {
          libraryId: id,
          batchId: "oversized-row",
          rows: [
            { kind: "note", id, baseRev: 0, digest, row: { id, body: "x".repeat(181 * 1024) } },
          ],
        },
        token,
      ),
      env,
    );
    expect(oversized.status).toBe(413);
    expect(((await oversized.json()) as any).error).toBe("row_too_large");
  });
  it("uploads a multi-chunk blob and serves ranges with plain base64 (no line breaks)", async () => {
    const token = await accessToken(secret, id, Math.floor(Date.now() / 1000) + 60);
    await pg.query("UPDATE library SET state='ready'");
    const bytes = new Uint8Array(300);
    for (let i = 0; i < bytes.length; i++) bytes[i] = (i * 7 + 3) % 256;
    const hex = Array.from(new Uint8Array(await crypto.subtle.digest("SHA-256", bytes)))
      .map((b) => b.toString(16).padStart(2, "0"))
      .join("");
    const b64 = (a: Uint8Array) => btoa(String.fromCharCode(...a));
    const put = (offset: number, chunk: Uint8Array) =>
      worker.fetch(
        request(
          `/v1/blobs/${hex}`,
          "PUT",
          { offset, size: bytes.length, mime: "application/octet-stream", data: b64(chunk) },
          token,
        ),
        env,
      );
    expect((await put(0, bytes.slice(0, 150))).status).toBe(200);
    const done = await put(150, bytes.slice(150));
    expect(done.status).toBe(200);
    expect(((await done.json()) as { complete: boolean }).complete).toBe(true);
    const range = await worker.fetch(
      request(`/v1/blobs/${hex}?offset=100&limit=200`, "GET", undefined, token),
      env,
    );
    expect(range.status).toBe(200);
    const body = (await range.json()) as { data: string; size: number; offset: number };
    expect(body.data).not.toMatch(/\s/);
    expect(body.offset).toBe(100);
    expect(body.size).toBe(300);
    expect(Uint8Array.from(atob(body.data), (c) => c.charCodeAt(0))).toEqual(bytes.slice(100, 300));
  });
  it("rejects malformed JSON, wrong methods and does not enable CORS", async () => {
    const token = await accessToken(secret, id, Math.floor(Date.now() / 1000) + 60);
    const malformed = await worker.fetch(
      new Request("https://x/v1/push", {
        method: "POST",
        headers: { authorization: `Bearer ${token}`, "content-type": "application/json" },
        body: "{",
      }),
      env,
    );
    expect(malformed.status).toBe(400);
    const wrong = await worker.fetch(request("/v1/health", "PUT"), env);
    expect(wrong.status).toBe(405);
    expect(wrong.headers.has("access-control-allow-origin")).toBe(false);
  });
  it("does not expose note text, tokens or IDs in request logs", async () => {
    const lines: string[] = [];
    const old = console.log;
    console.log = (line: string) => lines.push(line);
    try {
      const token = await accessToken(secret, id, Math.floor(Date.now() / 1000) + 60);
      const marker = "SYNTHETIC_PRIVATE_NOTE_MARKER";
      const response = await worker.fetch(
        request(
          "/v1/push",
          "POST",
          {
            batchId: "batch",
            libraryId: id,
            rows: [
              {
                kind: "note",
                id: "55555555-5555-4555-8555-555555555555",
                baseRev: 0,
                digest: "d".repeat(64),
                row: { body: marker },
              },
            ],
          },
          token,
        ),
        env,
      );
      expect(response.status).toBe(200);
      const revoked = await worker.fetch(
        request("/v1/devices/66666666-6666-4666-8666-666666666666", "DELETE", undefined, token),
        env,
      );
      expect(revoked.status).toBe(200);
      expect(lines).toHaveLength(2);
      expect(lines[0]).toContain('"rows":1');
      expect(lines[0]).not.toContain(marker);
      expect(lines[0]).not.toContain(token);
      expect(lines[0]).not.toContain("55555555-5555-4555-8555-555555555555");
      expect(lines[1]).toContain("/v1/devices/:id");
      expect(lines[1]).not.toContain("66666666-6666-4666-8666-666666666666");
    } finally {
      console.log = old;
    }
  });
  it("keeps production-only output free of fake sign-in routes", async () => {
    const built = await readFile(
      new URL("../dist/worker.production.js", import.meta.url),
      "utf8",
    ).catch(() => "");
    if (built) expect(built).not.toContain("/v1/test/");
  });
});

describe("v1 change page contract", () => {
  it.each([
    { total: 49, limit: 50 },
    { total: 50, limit: 50 },
    { total: 51, limit: 50 },
    { total: 100, limit: 100 },
    { total: 101, limit: 100 },
  ])("returns at most $limit rows from $total changes and resumes exactly", async ({
    total,
    limit,
  }) => {
    const fixture = await isolatedFixture();
    try {
      await seedRecords(fixture.pg, total);
      const response = await worker.fetch(
        request(`/v1/changes?since=0&limit=${limit}`, "GET", undefined, fixture.token),
        fixture.env,
      );
      expect(response.status).toBe(200);
      const page = (await response.json()) as any;
      expect(Object.keys(page).sort()).toEqual(["head", "libraryId", "more", "next", "rows"]);
      expect(page.libraryId).toBe(id);
      expect(page.head).toBe(total);
      expect(page.rows.map((row: any) => row.seq)).toEqual(
        Array.from({ length: Math.min(total, limit) }, (_, index) => index + 1),
      );
      expect(page.rows.length).toBeLessThanOrEqual(limit);
      expect(page.next).toBe(Math.min(total, limit));
      expect(page.more).toBe(total > limit);
      expect(Object.keys(page.rows[0]).sort()).toEqual([
        "bytes",
        "digest",
        "id",
        "kind",
        "rev",
        "row",
        "seq",
      ]);

      const received = [...page.rows.map((row: any) => row.seq)];
      if (page.more) {
        const resumedResponse = await worker.fetch(
          request(
            `/v1/changes?since=${page.next}&limit=${limit}`,
            "GET",
            undefined,
            fixture.token,
          ),
          fixture.env,
        );
        expect(resumedResponse.status).toBe(200);
        const resumed = (await resumedResponse.json()) as any;
        expect(resumed.rows.map((row: any) => row.seq)).toEqual([limit + 1]);
        expect(resumed.next).toBe(total);
        expect(resumed.more).toBe(false);
        received.push(...resumed.rows.map((row: any) => row.seq));
      }
      expect(received).toEqual(Array.from({ length: total }, (_, index) => index + 1));

      const exhaustedResponse = await worker.fetch(
        request(`/v1/changes?since=${total}&limit=${limit}`, "GET", undefined, fixture.token),
        fixture.env,
      );
      const exhausted = (await exhaustedResponse.json()) as any;
      expect(exhausted.rows).toEqual([]);
      expect(exhausted.next).toBe(total);
      expect(exhausted.more).toBe(false);
      expect(exhausted.head).toBe(total);
    } finally {
      await fixture.clean();
    }
  });

  it("keeps byte-limited pages ordered when the head moves between requests", async () => {
    const fixture = await isolatedFixture();
    try {
      const initialTotal = 11;
      await seedRecords(fixture.pg, initialTotal, 350);
      await fixture.pg.query(
        "UPDATE records SET seq=14 WHERE id='00000000-0000-4000-8000-000000000004'",
      );
      await fixture.pg.query("UPDATE library SET seq=14");
      const maxBytes = 2048;
      const received: number[] = [];
      const pageHeads: number[] = [];
      let cursor = 0;
      let previousHead = 0;
      let addedAfterFirstPage = false;
      let pageCount = 0;
      while (true) {
        const previousCursor = cursor;
        const response = await worker.fetch(
          request(
            `/v1/changes?since=${cursor}&limit=100&maxBytes=${maxBytes}`,
            "GET",
            undefined,
            fixture.token,
          ),
          fixture.env,
        );
        expect(response.status).toBe(200);
        const payload = await response.text();
        expect(new TextEncoder().encode(payload).byteLength).toBeLessThanOrEqual(maxBytes);
        const page = JSON.parse(payload) as any;
        pageCount++;
        expect(page.head).toBeGreaterThanOrEqual(previousHead);
        expect(page.head).toBeGreaterThanOrEqual(page.next);
        expect(page.rows.length).toBeGreaterThan(0);
        expect(page.rows.length).toBeLessThanOrEqual(100);
        expect(page.rows.map((row: any) => row.seq)).toEqual(
          [...page.rows.map((row: any) => row.seq)].sort((a: number, b: number) => a - b),
        );
        expect(page.next).toBe(page.rows[page.rows.length - 1].seq);
        expect(page.next).toBeGreaterThan(previousCursor);
        received.push(...page.rows.map((row: any) => row.seq));
        pageHeads.push(page.head);
        previousHead = page.head;
        cursor = page.next;

        if (!addedAfterFirstPage) {
          const noteId = "00000000-0000-4000-8000-000000000015";
          await fixture.pg.query(
            "INSERT INTO records(kind,id,rev,seq,digest,row) VALUES('note',$1,1,15,$2,$3::jsonb)",
            [noteId, digest, JSON.stringify({ body: "new head", seq: 15 })],
          );
          await fixture.pg.query("UPDATE library SET seq=15");
          addedAfterFirstPage = true;
        }
        if (!page.more) break;
        expect(page.next).toBeLessThan(page.head);
      }
      expect(pageCount).toBeGreaterThan(1);
      expect(pageHeads).toContain(14);
      expect(pageHeads).toContain(15);
      expect(received).toEqual([1, 2, 3, 5, 6, 7, 8, 9, 10, 11, 14, 15]);

      const exhaustedResponse = await worker.fetch(
        request(
          `/v1/changes?since=${cursor}&limit=100&maxBytes=${maxBytes}`,
          "GET",
          undefined,
          fixture.token,
        ),
        fixture.env,
      );
      const exhausted = (await exhaustedResponse.json()) as any;
      expect(exhausted.rows).toEqual([]);
      expect(exhausted.next).toBe(cursor);
      expect(exhausted.more).toBe(false);
    } finally {
      await fixture.clean();
    }
  });
});

describe("v1 blob range contract", () => {
  it.each([192 * 1024, 192 * 1024 + 1, 2 * 192 * 1024 + 137])(
    "downloads %i bytes through final-range completion without omissions",
    async (size) => {
      const fixture = await isolatedFixture();
      try {
        const original = Uint8Array.from({ length: size }, (_, index) => (index * 31 + 7) % 256);
        const hash = Array.from(
          new Uint8Array(await crypto.subtle.digest("SHA-256", original)),
        )
          .map((value) => value.toString(16).padStart(2, "0"))
          .join("");
        await fixture.pg.query(
          "INSERT INTO blobs(hash,mime,size,data,complete) VALUES($1,$2,$3,decode($4,'base64'),true)",
          [hash, "application/octet-stream", size, Buffer.from(original).toString("base64")],
        );
        const partialHash = "f".repeat(64);
        await fixture.pg.query(
          "INSERT INTO blobs(hash,mime,size,data,complete) VALUES($1,$2,3,decode($3,'base64'),false)",
          [partialHash, "application/octet-stream", "aGk="],
        );
        const incomplete = await worker.fetch(
          request(`/v1/blobs/${partialHash}`, "GET", undefined, fixture.token),
          fixture.env,
        );
        expect(incomplete.status).toBe(404);

        const firstResponse = await worker.fetch(
          request(`/v1/blobs/${hash}`, "GET", undefined, fixture.token),
          fixture.env,
        );
        expect(firstResponse.status).toBe(200);
        const first = (await firstResponse.json()) as any;
        expect(Object.keys(first).sort()).toEqual(["complete", "data", "mime", "offset", "size"]);
        expect(typeof first.offset).toBe("number");
        expect(typeof first.size).toBe("number");
        expect(first.offset).toBe(0);
        expect(first.size).toBe(size);
        expect(first.mime).toBe("application/octet-stream");
        expect(first.data).not.toMatch(/\s/);
        expect(Buffer.from(first.data, "base64").length).toBe(Math.min(size, 192 * 1024));
        expect(first.complete).toBe(size <= 192 * 1024);

        const nonzeroResponse = await worker.fetch(
          request(`/v1/blobs/${hash}?offset=17&limit=512`, "GET", undefined, fixture.token),
          fixture.env,
        );
        const nonzero = (await nonzeroResponse.json()) as any;
        expect(nonzero.offset).toBe(17);
        expect(nonzero.complete).toBe(false);
        expect(Buffer.from(nonzero.data, "base64")).toEqual(Buffer.from(original.slice(17, 529)));

        const assembled = new Uint8Array(size);
        const offsets: number[] = [];
        let offset = 0;
        let complete = false;
        while (!complete) {
          offsets.push(offset);
          const response = await worker.fetch(
            request(`/v1/blobs/${hash}?offset=${offset}`, "GET", undefined, fixture.token),
            fixture.env,
          );
          expect(response.status).toBe(200);
          const part = (await response.json()) as any;
          const data = Buffer.from(part.data, "base64");
          expect(part.data).not.toMatch(/\s/);
          expect(part.offset).toBe(offset);
          expect(data.length).toBeLessThanOrEqual(192 * 1024);
          expect(part.complete).toBe(offset + data.length >= size);
          expect(data.length > 0 || part.complete).toBe(true);
          assembled.set(data, offset);
          offset += data.length;
          complete = part.complete;
        }
        expect(offset).toBe(size);
        expect(offsets).toEqual(
          Array.from({ length: Math.ceil(size / (192 * 1024)) }, (_, index) => index * 192 * 1024),
        );
        expect(
          Array.from(new Uint8Array(await crypto.subtle.digest("SHA-256", assembled)))
            .map((value) => value.toString(16).padStart(2, "0"))
            .join(""),
        ).toBe(hash);
      } finally {
        await fixture.clean();
      }
    },
  );
});

describe("account authorization (production sign-in path)", () => {
  afterEach(() => {
    vi.useRealTimers();
    vi.unstubAllGlobals();
  });

  // Drives the real /v1/auth/callback route as production runs it: a Google
  // ID token with a valid signature but a different account ID must not get a
  // sign-in code, a device, or any database access.
  it("refuses a valid Google identity with a different account ID and forged tokens", async () => {
    const pair = await crypto.subtle.generateKey(
      {
        name: "RSASSA-PKCS1-v1_5",
        modulusLength: 2048,
        publicExponent: new Uint8Array([1, 0, 1]),
        hash: "SHA-256",
      },
      true,
      ["sign", "verify"],
    );
    const attacker = await crypto.subtle.generateKey(
      {
        name: "RSASSA-PKCS1-v1_5",
        modulusLength: 2048,
        publicExponent: new Uint8Array([1, 0, 1]),
        hash: "SHA-256",
      },
      true,
      ["sign", "verify"],
    );
    const jwk = await crypto.subtle.exportKey("jwk", pair.publicKey);
    Object.assign(jwk, { kid: "authz-kid", alg: "RS256", use: "sig" });
    // Jump a day ahead, past the one-hour key cache that earlier tests filled
    // (the rotation test uses times a few hours out), so this key set is fetched.
    vi.useFakeTimers({ toFake: ["Date"] });
    vi.setSystemTime(Date.now() + 24 * 3600_000);
    vi.stubGlobal("fetch", async () => Response.json({ keys: [jwk] }));
    const nowSeconds = Math.floor(Date.now() / 1000);
    const sign = async (key: CryptoKey, claims: Record<string, unknown>) => {
      const enc = (v: unknown) => base64url(new TextEncoder().encode(JSON.stringify(v)));
      const input = `${enc({ alg: "RS256", kid: "authz-kid" })}.${enc(claims)}`;
      const sig = await crypto.subtle.sign(
        "RSASSA-PKCS1-v1_5",
        key,
        new TextEncoder().encode(input),
      );
      return `${input}.${base64url(new Uint8Array(sig))}`;
    };
    const claims = (sub: string, extra: Record<string, unknown> = {}) => ({
      iss: "https://accounts.google.com",
      aud: "client-test",
      exp: nowSeconds + 300,
      iat: nowSeconds,
      nonce: "authz-nonce",
      email_verified: true,
      sub,
      ...extra,
    });
    const untouched: Database = {
      query: async () => {
        throw new Error("database must not be touched during sign-in");
      },
    };
    const production = {
      ...env,
      ENVIRONMENT: "production",
      DB: untouched,
      JWKS_URL: "https://keys.example.invalid/certs",
    } as unknown as Env;
    const state = await signedState(secret, {
      challenge: await sha256("v".repeat(43)),
      redirect: "com.mmoptibuilds.notes:/cloud-auth",
      appState: "a".repeat(32),
      nonce: "authz-nonce",
      name: "Synthetic device",
      exp: Date.now() + 60_000,
    });
    const callback = (idToken: string) =>
      worker.fetch(
        new Request("https://worker.example.invalid/v1/auth/callback", {
          method: "POST",
          headers: { "content-type": "application/x-www-form-urlencoded" },
          body: new URLSearchParams({ id_token: idToken, state }).toString(),
        }),
        production,
      );
    const codes = () => [...doState.values.keys()].filter((k) => k.startsWith("code:")).length;
    const before = codes();

    // Different account ID, otherwise a perfect Google token.
    const other = await callback(await sign(pair.privateKey, claims("some-other-google-account")));
    const otherText = await other.text();
    expect([other.status, otherText]).toEqual([403, expect.stringContaining("private")]);
    // Same account ID but signed by a key Google does not publish.
    expect((await callback(await sign(attacker.privateKey, claims("test-owner-sub")))).status).toBe(
      401,
    );
    // Right account, but a nonce that does not belong to this sign-in.
    expect(
      (await callback(await sign(pair.privateKey, claims("test-owner-sub", { nonce: "other" }))))
        .status,
    ).toBe(401);
    // Right account, unverified email.
    expect(
      (
        await callback(
          await sign(pair.privateKey, claims("test-owner-sub", { email_verified: false })),
        )
      ).status,
    ).toBe(401);
    expect(codes()).toBe(before);

    // Control: the same harness signs the owner in, proving the denials above
    // come from the account check and not from a broken test setup.
    const owner = await callback(await sign(pair.privateKey, claims("test-owner-sub")));
    expect(owner.status).toBe(200);
    expect(codes()).toBe(before + 1);
  });

  it("serves no sync data to any request without a device token, whoever the caller is", async () => {
    const production = { ...env, ENVIRONMENT: "production" } as Env;
    for (const [method, path] of [
      ["GET", "/v1/library"],
      ["GET", "/v1/manifest"],
      ["GET", "/v1/changes?library=" + id + "&after=0"],
      ["POST", "/v1/push"],
      ["GET", "/v1/devices"],
    ] as const) {
      const response = await worker.fetch(
        request(path, method, method === "POST" ? {} : undefined),
        production,
      );
      expect(response.status, `${method} ${path}`).toBe(401);
    }
  });
});

describe("v1 upload recovery", () => {
  const recoveryPath = "/v1/library/recover-upload";
  const recipient = "22222222-2222-4222-8222-222222222222";
  const other = "33333333-3333-4333-8333-333333333333";
  const expected = { libraryId: id, expectedSeq: 0, previousUploaderDeviceId: id };
  let fixture: Awaited<ReturnType<typeof isolatedFixture>>;
  let recipientToken: string;

  const tokenFor = (device: string) =>
    accessToken(secret, device, Math.floor(Date.now() / 1000) + 60);
  const recover = (token?: string, body: unknown = expected, targetEnv = env) =>
    worker.fetch(request(recoveryPath, "POST", body, token), targetEnv);
  const libraryRow = async () =>
    (await pg.query<Record<string, unknown>>("SELECT * FROM library")).rows[0];
  const revokePredecessor = async () => {
    const response = await worker.fetch(
      request(`/v1/devices/${id}`, "DELETE", undefined, recipientToken),
      fixture.env,
    );
    expect(response.status).toBe(200);
  };

  beforeEach(async () => {
    fixture = await isolatedFixture();
    await pg.query("UPDATE library SET state='uploading'");
    await pg.query("INSERT INTO devices(id,name,refresh_hash) VALUES($1,'recipient','hash')", [
      recipient,
    ]);
    recipientToken = await tokenFor(recipient);
  });
  afterEach(async () => {
    await fixture.clean();
  });

  it("recovers an upload whose predecessor device row is absent", async () => {
    await pg.query("DELETE FROM devices WHERE id=$1", [id]);
    const original = await libraryRow();
    const response = await recover(recipientToken);
    expect(response.status).toBe(200);
    expect(await response.json()).toEqual({ libraryId: id, deviceId: recipient });
    expect(await libraryRow()).toEqual({ ...original, uploader_device_id: recipient });
  });

  it("requires a valid token for an active registered device", async () => {
    await revokePredecessor();
    const original = await libraryRow();
    const before = databaseQueryCount;
    expect((await recover()).status).toBe(401);
    expect((await recover("not-signed")).status).toBe(401);
    expect(databaseQueryCount).toBe(before);
    expect((await recover(fixture.token)).status).toBe(401);
    expect((await recover(await tokenFor(other))).status).toBe(401);
    expect(await libraryRow()).toEqual(original);
  });

  it("rejects a requester revoked after the initial active-device check", async () => {
    await revokePredecessor();
    const original = await libraryRow();
    const revokingDatabase: Database = {
      async query<T>(sql: string, params: unknown[] = []) {
        const result = await database.query<T>(sql, params);
        if (sql.startsWith("SELECT id FROM devices WHERE") && params[0] === recipient) {
          await pg.query("UPDATE devices SET revoked_at=now() WHERE id=$1", [recipient]);
        }
        return result;
      },
    };
    expect((await recover(recipientToken, expected, { ...env, DB: revokingDatabase })).status).toBe(
      401,
    );
    expect(await libraryRow()).toEqual(original);
  });

  it("validates both v1 UUIDs and a nonnegative safe integer sequence", async () => {
    const original = await libraryRow();
    for (const body of [
      null,
      {},
      { ...expected, libraryId: "not-a-uuid" },
      { ...expected, previousUploaderDeviceId: "22222222-2222-0222-8222-222222222222" },
      ...[-1, 0.5, Number.MAX_SAFE_INTEGER + 1, "0", null].map((expectedSeq) => ({
        ...expected,
        expectedSeq,
      })),
    ]) {
      const response = await recover(recipientToken, body);
      expect(response.status, JSON.stringify(body)).toBe(400);
      expect(await response.json()).toMatchObject({ error: "input" });
    }
    expect(await libraryRow()).toEqual(original);
  });

  it("rejects an active predecessor and preserves the init conflict contract", async () => {
    const original = await libraryRow();
    for (const token of [recipientToken, fixture.token]) {
      const recovery = await recover(token);
      expect(recovery.status).toBe(409);
      expect(await recovery.json()).toMatchObject({ error: "library" });
    }
    const init = await worker.fetch(
      request("/v1/library/init", "POST", undefined, recipientToken),
      fixture.env,
    );
    expect(init.status).toBe(409);
    expect(await init.json()).toEqual({
      error: "exists",
      library: { libraryId: id, state: "uploading", seq: 0 },
    });
    expect(await libraryRow()).toEqual(original);
  });

  it("rejects mismatched library, sequence, predecessor, and state without resetting the upload", async () => {
    await revokePredecessor();
    await seedRecords(pg, 2);
    const original = await libraryRow();
    const records = () => pg.query("SELECT * FROM records ORDER BY seq");
    const before = await records();
    for (const body of [
      { ...expected, expectedSeq: 2, libraryId: other },
      { ...expected, expectedSeq: 1 },
      { ...expected, expectedSeq: 3 },
      { ...expected, expectedSeq: Number.MAX_SAFE_INTEGER },
      { ...expected, expectedSeq: 2, previousUploaderDeviceId: other },
    ]) {
      expect((await recover(recipientToken, body)).status, JSON.stringify(body)).toBe(409);
      expect(await libraryRow()).toEqual(original);
      expect((await records()).rows).toEqual(before.rows);
    }
    await pg.query("UPDATE library SET state='ready'");
    expect((await recover(recipientToken, { ...expected, expectedSeq: 2 })).status).toBe(409);
    expect(await libraryRow()).toEqual({ ...original, state: "ready" });
    expect((await records()).rows).toEqual(before.rows);
    await pg.query("DELETE FROM library");
    expect((await recover(recipientToken, { ...expected, expectedSeq: 2 })).status).toBe(409);
    expect(await libraryRow()).toBeUndefined();
    expect((await records()).rows).toEqual(before.rows);
  });

  it("rejects recovery when the upload advances after the caller reads the library", async () => {
    const libraryResponse = await worker.fetch(
      request("/v1/library", "GET", undefined, recipientToken),
      fixture.env,
    );
    expect(libraryResponse.status).toBe(200);
    const observed = (await libraryResponse.json()) as { libraryId: string; seq: number };
    expect(observed).toMatchObject({ libraryId: id, seq: 0 });

    const push = await worker.fetch(
      request(
        "/v1/push",
        "POST",
        {
          libraryId: id,
          batchId: "race-fixture",
          rows: [
            {
              kind: "note",
              id: other,
              baseRev: 0,
              digest,
              row: { title: "synthetic race note", hlc: "synthetic clock", vv: { fixture: 1 } },
            },
          ],
        },
        fixture.token,
      ),
      fixture.env,
    );
    expect(push.status).toBe(200);
    expect(await push.json()).toMatchObject({ head: { seq: 1 } });

    const completedHash = "8f434346648f6b96df89dda901c5176b10a6d83961dd3c1ac88b59b2dc327aa4";
    const partialHash = "e086b1b9f0b678f455968e6ddea3ad75cd67fc629b46922bd2f839b84e64e145";
    for (const [hash, size, data] of [
      [completedHash, 2, "aGk="],
      [partialHash, 3, "aGk="],
    ] as const) {
      const blob = await worker.fetch(
        request(
          `/v1/blobs/${hash}`,
          "PUT",
          { size, offset: 0, data, mime: "text/plain" },
          fixture.token,
        ),
        fixture.env,
      );
      expect(blob.status).toBe(200);
    }
    await revokePredecessor();

    const snapshot = async () => ({
      library: await libraryRow(),
      records: (await pg.query("SELECT * FROM records ORDER BY seq")).rows,
      blobs: (await pg.query("SELECT * FROM blobs ORDER BY hash")).rows,
    });
    const before = await snapshot();
    expect(before.library).toMatchObject({ uploader_device_id: id, seq: 1, state: "uploading" });
    expect(before.records).toHaveLength(1);
    expect(before.blobs).toHaveLength(2);

    const recovery = await recover(recipientToken, { ...expected, expectedSeq: observed.seq });
    expect(recovery.status).toBe(409);
    expect(await recovery.json()).toMatchObject({ error: "library" });
    expect(await snapshot()).toEqual(before);
  });

  it("preserves uploaded records and blobs and lets the recipient finish the upload", async () => {
    const record = { title: "synthetic", hlc: "synthetic clock", vv: { fixture: 2 } };
    const push = (token: string, noteId: string) =>
      worker.fetch(
        request(
          "/v1/push",
          "POST",
          {
            libraryId: id,
            batchId: "fixture",
            rows: [{ kind: "note", id: noteId, baseRev: 0, digest, row: record }],
          },
          token,
        ),
        fixture.env,
      );
    const completedHash = "8f434346648f6b96df89dda901c5176b10a6d83961dd3c1ac88b59b2dc327aa4";
    const partialHash = "e086b1b9f0b678f455968e6ddea3ad75cd67fc629b46922bd2f839b84e64e145";
    const putBlob = (token: string, hash: string, size: number, offset: number, data: string) =>
      worker.fetch(
        request(`/v1/blobs/${hash}`, "PUT", { size, offset, data, mime: "text/plain" }, token),
        fixture.env,
      );
    const firstPush = await push(fixture.token, id);
    expect(firstPush.status).toBe(200);
    expect(await firstPush.json()).toMatchObject({ head: { seq: 1 } });
    const complete = await putBlob(fixture.token, completedHash, 2, 0, "aGk=");
    expect(await complete.json()).toEqual({ offset: 2, complete: true });
    const partial = await putBlob(fixture.token, partialHash, 3, 0, "aGk=");
    expect(await partial.json()).toEqual({ offset: 2, complete: false });
    await revokePredecessor();

    const snapshot = async () => ({
      library: await libraryRow(),
      records: (await pg.query("SELECT * FROM records ORDER BY seq")).rows,
      blobs: (await pg.query("SELECT * FROM blobs ORDER BY hash")).rows,
    });
    const before = await snapshot();
    const body = { ...expected, expectedSeq: 1 };
    const response = await recover(recipientToken, body);
    expect(response.status).toBe(200);
    expect(await response.json()).toEqual({ libraryId: id, deviceId: recipient });
    expect(await snapshot()).toEqual({
      ...before,
      library: { ...before.library, uploader_device_id: recipient },
    });
    expect((await push(fixture.token, other)).status).toBe(401);
    expect((await putBlob(fixture.token, partialHash, 3, 2, "WA==")).status).toBe(401);
    const resumedBlob = await putBlob(recipientToken, partialHash, 3, 2, "WA==");
    expect(resumedBlob.status).toBe(200);
    expect(await resumedBlob.json()).toEqual({ offset: 3, complete: true });
    const resumedPush = await push(recipientToken, other);
    expect(resumedPush.status).toBe(200);
    expect(await resumedPush.json()).toMatchObject({ head: { seq: 2 } });
    expect((await recover(recipientToken, body)).status).toBe(409);
    const ready = await worker.fetch(
      request("/v1/library/ready", "POST", { libraryId: id }, recipientToken),
      fixture.env,
    );
    expect(ready.status).toBe(200);
    expect(await ready.json()).toEqual({ libraryId: id });
    expect((await recover(recipientToken, { ...body, expectedSeq: 2 })).status).toBe(409);
  });

  it("gives competing recipients one winner and accepts only the winner's exact-revision replay", async () => {
    await revokePredecessor();
    await pg.query("INSERT INTO devices(id,name,refresh_hash) VALUES($1,'other','hash')", [other]);
    const tokens = [recipientToken, await tokenFor(other)];
    const responses = await Promise.all(tokens.map((token) => recover(token)));
    expect(responses.map((response) => response.status).sort()).toEqual([200, 409]);
    const winner = responses.findIndex((response) => response.status === 200);
    const winnerId = [recipient, other][winner];
    const winnerBody = { libraryId: id, deviceId: winnerId };
    expect(await responses[winner].json()).toEqual(winnerBody);
    const transferred = await libraryRow();
    expect(transferred).toMatchObject({ uploader_device_id: winnerId, seq: 0, state: "uploading" });
    const loserToken = tokens[1 - winner];
    expect((await recover(loserToken)).status).toBe(409);
    expect((await recover(tokens[winner], { ...expected, expectedSeq: 1 })).status).toBe(409);
    const activePredecessor = {
      ...expected,
      previousUploaderDeviceId: [recipient, other][1 - winner],
    };
    expect((await recover(tokens[winner], activePredecessor)).status).toBe(409);
    const replay = await recover(tokens[winner]);
    expect(replay.status).toBe(200);
    expect(await replay.json()).toEqual(winnerBody);
    const blockedPush = await worker.fetch(
      request("/v1/push", "POST", { libraryId: id, batchId: "fixture", rows: [] }, loserToken),
      fixture.env,
    );
    expect(blockedPush.status).toBe(409);
    const blockedReady = await worker.fetch(
      request("/v1/library/ready", "POST", { libraryId: id }, loserToken),
      fixture.env,
    );
    expect(blockedReady.status).toBe(409);
    expect(await libraryRow()).toEqual(transferred);
  });
});
