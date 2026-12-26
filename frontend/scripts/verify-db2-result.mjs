/**
 * Server-side replay of a DB2 result. Only the local, pinned application
 * modules are bundled. The request travels on stdin and is never code.
 */
import { createHash } from "node:crypto";
import { readFileSync } from "node:fs";
import { dirname, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { isDeepStrictEqual } from "node:util";
import { buildSync } from "esbuild";

const root = dirname(dirname(fileURLToPath(import.meta.url)));
const bundle = buildSync({
  absWorkingDir: root,
  stdin: {
    contents: [
      'export { buildProgramProfilesFromSnapshot, rankPrograms, NO_AVOID, UNKNOWN_INTEREST } from "./src/features/prof-test/model";',
      'export { buildResultSnapshot } from "./src/features/prof-test/result-share";',
      'export { mapCategories } from "./src/features/prof-test/api";',
      'export { normalizeCatalogProgram } from "./src/features/catalog/model";',
    ].join("\n"),
    resolveDir: root,
  },
  alias: { "@": resolve(root, "src") },
  define: { "import.meta.env": '{"VITE_ANDROMEDA_DB2":"1"}' },
  bundle: true, write: false, platform: "node", format: "esm", metafile: true,
  outfile: "replay.mjs", jsx: "automatic", logLevel: "silent",
});

// CRLF checkouts and LF checkouts have the same identity. Include the
// projection adapter, titles, serializer, lockfile and replay driver too.
const sources = Object.keys(bundle.metafile.inputs)
  .filter(path => path.startsWith("src/"))
  .concat(["scripts/verify-db2-result.mjs", "package-lock.json"])
  .sort();
const identity = createHash("sha256");
for (const name of sources) {
  const body = readFileSync(resolve(root, name), "utf8").replaceAll("\r\n", "\n");
  identity.update(name).update("\0").update(body).update("\0");
}
const checksum = identity.digest("hex");
if (process.argv[2] === "--identity") {
  process.stdout.write(JSON.stringify({ checksum, sources }));
  process.exit(0);
}

const input = JSON.parse(readFileSync(0, "utf8"));
if (input.verifier !== checksum) process.exit(11);
const api = await import("data:text/javascript;base64," +
  Buffer.from(bundle.outputFiles[0].contents).toString("base64"));

function verify({ release, records, snapshot }) {
  const { answers } = snapshot;
  const byKey = rows => new Map(rows.map(row => [row.external_key, row]));
  const directions = byKey(records.directions);
  const departments = byKey(records.departments);
  const programs = records.programs.map(row => api.normalizeCatalogProgram(row, directions, departments));
  const taxonomy = records.taxonomy[0];
  const source = records.profiles[0];
  const categories = api.mapCategories(taxonomy);
  const index = new Map(categories.map(item => [item.code, item]));
  const valid = (values, placeholder) => new Set(values).size === values.length &&
    values.every(code => index.has(code) || (code === placeholder && values.length === 1));
  if (!valid(answers.interests, api.UNKNOWN_INTEREST) || !valid(answers.avoid, api.NO_AVOID)
      || !valid(answers.comparisons.flatMap(pair => [pair.left, pair.right]))) return false;
  const { profiles } = api.buildProgramProfilesFromSnapshot({
    programs, plans: records.plans, taxonomy, snapshots: source.profiles,
  });
  const expected = api.buildResultSnapshot({
    data: { releaseKey: release, programs }, answers, categories: index,
    ranked: api.rankPrograms(profiles, answers),
  });
  return isDeepStrictEqual(snapshot, JSON.parse(JSON.stringify(expected)));
}

if (!verify(input)) process.exit(10);
process.stdout.write("match\n");
