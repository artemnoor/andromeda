import { get } from "node:http";
import type { Connect } from "vite";
import { db2Defaults as defaults } from "./src/shared/site-content/db2-defaults";

const resource = "/data/site-content.json";

function validDocument(data: string): boolean {
  try {
    const doc = JSON.parse(data);
    return doc?.version === defaults.version
      && Object.keys(defaults.home).every(key => typeof doc.home?.[key] === "string")
      && Object.keys(defaults.footer).every(key => typeof doc.footer?.[key] === "string")
      && Array.isArray(doc.sections)
      && doc.sections.every((key: string) => [...defaults.sections, "custom"].includes(key))
      && [doc.menu, doc.footerLinks].every(links => Array.isArray(links) && links.length > 0
        && links.every(link => typeof link?.label === "string" && defaults.menu.some(item => item.to === link.to)));
  } catch {
    return false;
  }
}

// Only fetch the public document. Never forward a browser's headers, URL or body
// to Studio, and never relay its redirects, cookies or administrative endpoints.
export function siteContent(port?: string): Connect.NextHandleFunction {
  if (port !== undefined && (!/^[1-9]\d{3,4}$/.test(port) || +port < 1024 || +port > 65535)) {
    throw new Error("ANDROMEDA_DB2_STUDIO_PORT must be a local port (1024–65535)");
  }
  return (req, res, next) => {
    if (req.url?.split("?")[0] !== resource) return next();
    res.setHeader("Cache-Control", "no-store");
    if (req.method !== "GET" && req.method !== "HEAD") {
      res.writeHead(405, { Allow: "GET, HEAD" });
      return res.end();
    }
    const send = (source: string, data: string) => {
      res.writeHead(200, { "Content-Type": "application/json", "X-Site-Content": source });
      res.end(data);
    };
    if (!port) return send("defaults", JSON.stringify(defaults));
    const unavailable = () => {
      if (res.writableEnded) return;
      res.writeHead(503);
      res.end();
    };
    if (req.socket.localPort === +port) return unavailable();
    const upstream = get({
      hostname: "127.0.0.1", port, path: resource, headers: { Host: "localhost" },
      agent: false, signal: AbortSignal.timeout(3000),
    }, response => {
      if (response.statusCode !== 200 || response.headers["x-site-content"] !== "studio-db2"
        || response.headers["content-type"]?.split(";")[0] !== "application/json") {
        response.destroy();
        return unavailable();
      }
      let data = "";
      response.setEncoding("utf8");
      response.on("error", unavailable);
      response.on("data", chunk => {
        data += chunk;
        if (data.length > 65536) response.destroy(new Error("Oversized Studio response"));
      });
      response.on("end", () => {
        if (res.writableEnded) return;
        if (!validDocument(data)) return unavailable();
        send("studio-db2", data);
      });
    });
    upstream.on("error", unavailable);
  };
}
