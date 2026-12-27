import { cp, readdir, writeFile } from "node:fs/promises";

// Live catalogs are intentionally never embedded in the SPA build.
if (process.env.VITE_ANDROMEDA_DB2 === "1") {
  await cp("public", "build/client", {
    recursive: true,
    filter: path => !["prof-test-profile-snapshot.json", "robots.txt", "sitemap.xml"].some(name => path.endsWith(name)),
  });
  await writeFile("build/client/robots.txt", "User-agent: *\nDisallow: /\n");
  await writeFile("build/client/.andromeda-db2", "1\n");
  process.exit(0);
}

const origin = "https://andromedabmstu.ru";
const programs = (await readdir("build/client/programs", { withFileTypes: true }))
  .filter((entry) => entry.isDirectory() && /^[\w.-]+$/.test(entry.name))
  .map((entry) => `/programs/${entry.name}`).sort();
if (!programs.length) throw new Error("No prerendered program pages found");
const paths = ["/", "/programs", "/discover", "/compare", "/feedback", ...programs];
await writeFile("build/client/sitemap.xml", `<?xml version="1.0" encoding="UTF-8"?>\n<urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9">\n${paths.map((path) => `  <url><loc>${origin}${path}</loc></url>`).join("\n")}\n</urlset>\n`);
console.log(`Sitemap: ${programs.length} program pages and 5 main pages`);
