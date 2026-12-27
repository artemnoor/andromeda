import { reactRouter } from "@react-router/dev/vite";
import { defineConfig } from "vite";
import { existsSync } from "node:fs";
import { resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { siteContent } from "./vite.site-content";

const db2 = process.env.VITE_ANDROMEDA_DB2 === "1";
const studio = db2 ? siteContent(process.env.ANDROMEDA_DB2_STUDIO_PORT) : undefined;
const apiTarget = process.env.API_PROXY_TARGET || (db2 ? "" : "http://localhost:8000");
if (db2 && apiTarget && !/^http:\/\/(127\.0\.0\.1|localhost):[0-9]+$/.test(apiTarget)) {
  throw new Error("DB2 needs a loopback API_PROXY_TARGET");
}
const sourceDirectory = fileURLToPath(new URL("./src", import.meta.url));
const appDirectory = fileURLToPath(new URL("./app", import.meta.url));
const profilingBuild = process.env.ANDROMEDA_REACT_PROFILE_BUILD === "1";

export default defineConfig({
  build: { copyPublicDir: !db2 },
  plugins: [
    reactRouter(),
    {
      name: "andromeda-prerendered-routes",
      configResolved(config) {
        if (db2 && config.command === "serve" && !apiTarget) {
          throw new Error("DB2 needs an explicit loopback API_PROXY_TARGET");
        }
      },
      configureServer(server) {
        if (!db2) return;
        if (studio) server.middlewares.use(studio);
        server.middlewares.use((request, response, next) => {
          const path = request.url?.split("?")[0];
          if (path === "/robots.txt") return response.end("User-agent: *\nDisallow: /\n");
          if (path === "/sitemap.xml" || path === "/data/prof-test-profile-snapshot.json") {
            response.statusCode = 404;
            return response.end();
          }
          next();
        });
      },
      configurePreviewServer(server) {
        if (studio) server.middlewares.use(studio);
        // Serve the built route document for canonical URLs without a trailing slash.
        // Otherwise Vite falls back to the home page and React replaces its markup.
        const client = resolve(server.config.root, server.config.build.outDir);
        if (db2 !== existsSync(resolve(client, ".andromeda-db2"))) {
          throw new Error("The frontend build and VITE_ANDROMEDA_DB2 must use the same mode");
        }
        server.middlewares.use((request, _response, next) => {
          const url = request.url ?? "";
          const path = url.split("?")[0] ?? "";
          if ((request.method === "GET" || request.method === "HEAD")
            && /^\/(?:programs(?:\/[\w.-]+)?|discover|compare|feedback|404)$/.test(path)
            && !path.includes("..")
            && existsSync(resolve(client, path.slice(1), "index.html"))) {
            request.url = path + "/index.html" + url.slice(path.length);
          }
          next();
        });
      },
    },
  ],
  define: {
    "import.meta.env.VITE_ANDROMEDA_DB2": JSON.stringify(db2 ? "1" : "0"),
    __ANDROMEDA_REACT_PROFILE__: JSON.stringify(profilingBuild),
  },
  resolve: {
    alias: [
      ...(profilingBuild
        ? [{ find: /^react-dom\/client$/, replacement: "react-dom/profiling" }]
        : []),
      { find: "@", replacement: sourceDirectory },
      { find: "~", replacement: appDirectory },
    ],
  },
  // Keep the isolated POC independent from PostCSS configs in parent directories.
  css: {
    postcss: {
      plugins: [],
    },
  },
  server: {
    host: "127.0.0.1",
    port: 4180,
    strictPort: true,
    proxy: {
      "/api": {
        target: apiTarget,
        changeOrigin: true,
      },
      "/openapi.json": {
        target: apiTarget,
        changeOrigin: true,
      },
    },
  },
  preview: {
    host: "127.0.0.1",
    port: 4181,
    strictPort: true,
    proxy: {
      "/api": {
        target: apiTarget,
        changeOrigin: true,
      },
      "/openapi.json": {
        target: apiTarget,
        changeOrigin: true,
      },
    },
  },
});
