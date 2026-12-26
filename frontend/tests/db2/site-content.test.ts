// @vitest-environment node
import { createServer, type RequestListener } from "node:http";
import { once } from "node:events";
import { afterEach, expect, it } from "vitest";
import { siteContent } from "../../vite.site-content";
import { db2Defaults as defaults } from "../../src/shared/site-content/db2-defaults";

const servers: ReturnType<typeof createServer>[] = [];
afterEach(async () => {
  for (const server of servers.splice(0)) {
    server.close();
    server.closeAllConnections();
    await once(server, "close");
  }
});

async function listen(handler: RequestListener) {
  const server = createServer(handler);
  servers.push(server);
  server.listen(0, "127.0.0.1");
  await once(server, "listening");
  const address = server.address();
  if (!address || typeof address === "string") throw Error("Need a TCP address");
  return String(address.port);
}

async function endpoint(port?: string) {
  const handle = siteContent(port);
  const web = await listen((req, res) => handle(req, res, () => res.writeHead(404).end()));
  return "http://127.0.0.1:" + web + "/data/site-content.json";
}

it("uses explicit text defaults when Studio is disabled", async () => {
  const response = await fetch(await endpoint());
  expect(response.headers.get("x-site-content")).toBe("defaults");
  expect(defaults.footer.description).toBe("Навигатор образовательных программ университетов");
  expect(await response.json()).toEqual(defaults);
});

it("refuses arbitrary destinations and invalid ports", () => {
  for (const port of ["", "http://localhost:9000", "127.0.0.1:8000", "80", "65536", "1e04", "8000/path"]) {
    expect(() => siteContent(port)).toThrow();
  }
});

it("refuses a Studio port pointing back to the same web listener", async () => {
  const port = await listen((req, res) => {
    siteContent(String(req.socket.localPort))(req, res, () => res.writeHead(404).end());
  });
  const reply = await fetch("http://127.0.0.1:" + port + "/data/site-content.json");
  expect(reply.status).toBe(503);
});

it("exposes only the public GET without relaying browser credentials or parameters", async () => {
  const seen: unknown[] = [];
  const url = await endpoint(await listen((req, res) => {
    seen.push([req.method, req.url, req.headers.host, req.headers.cookie, req.headers.authorization]);
    res.writeHead(200, {
      "X-Site-Content": "studio-db2", "Content-Type": "application/json", "Set-Cookie": "ignored",
    }).end(JSON.stringify(defaults));
  }));
  expect((await fetch(url, { method: "POST" })).status).toBe(405);
  expect((await fetch(url + "/content")).status).toBe(404);
  const response = await fetch(url + "?query", { headers: { Cookie: "ignored", Authorization: "ignored" } });
  expect(response.status).toBe(200);
  expect(response.headers.get("set-cookie")).toBeNull();
  expect(response.headers.get("cache-control")).toBe("no-store");
  expect(seen).toEqual([["GET", "/data/site-content.json", "localhost", undefined, undefined]]);
});

it("does not follow redirects or accept an unrelated service", async () => {
  let count = 0;
  const url = await endpoint(await listen((_req, res) => {
    if (++count === 1) res.writeHead(302, { Location: "/content" }).end();
    else res.writeHead(200, { "Content-Type": "application/json" }).end(JSON.stringify(defaults));
  }));
  expect((await fetch(url)).status).toBe(503);
  expect((await fetch(url)).status).toBe(503);
  expect(count).toBe(2);
});

it("rejects malformed or incomplete publications and unknown menu destinations", async () => {
  const values = ["{", '{"version":1}', JSON.stringify({
    ...defaults, menu: [{ label: "Unknown", to: "https://example.invalid" }],
  })];
  const url = await endpoint(await listen((_req, res) => {
    res.writeHead(200, { "Content-Type": "application/json", "X-Site-Content": "studio-db2" })
      .end(values.shift());
  }));
  for (let i = 0; i < 3; i++) expect((await fetch(url)).status).toBe(503);
});
