import { spawnSync } from "node:child_process";
import { readFileSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { resolve } from "node:path";
import { deepStrictEqual } from "node:assert";

const root = fileURLToPath(new URL("../", import.meta.url));
const python = process.env.ANDROMEDA_BACKEND_PYTHON || resolve(root,
  process.platform === "win32" ? "../backend/.venv/Scripts/python.exe" : "../backend/.venv/bin/python");
const generator = JSON.parse(readFileSync(resolve(root, "node_modules/openapi-typescript/package.json"), "utf8")).bin;
const executable = resolve(root, "node_modules/openapi-typescript", typeof generator === "string" ? generator : generator["openapi-typescript"]);
const check = process.argv.includes("--generate") ? [] : ["--check"];

function run(mode, command, args) {
  const result = spawnSync(command, args, {
    cwd: root, windowsHide: true, stdio: "inherit",
    env: { ...process.env, ANDROMEDA_DATA_MODE: mode, PYTHONDONTWRITEBYTECODE: "1" },
  });
  if (result.error) throw result.error;
  if (result.status !== 0) process.exit(result.status ?? 1);
}

for (const [mode, suffix] of [["db1", ""], ["db2", ".db2"]]) {
  const flags = mode === "db1" ? ["--check"] : check;
  const file = "openapi" + suffix + ".json";
  run(mode, python, ["scripts/export_openapi.py", "--output", file, ...flags]);
  run(mode, process.execPath, [executable, file, "--output", "src/shared/api/schema" + suffix + ".d.ts", ...flags]);
}
const load = name => JSON.parse(readFileSync(resolve(root, name), "utf8"));
const current = load("openapi.db2.json");
const legacy = load("openapi.json");
for (const [path, route] of Object.entries(legacy.paths)) {
  deepStrictEqual(current.paths[path], route, "v1 route changed: " + path);
}
for (const [name, type] of Object.entries(legacy.components.schemas)) {
  deepStrictEqual(current.components.schemas[name], type, "v1 schema changed: " + name);
}
console.log("DB2 contract retains all v1 operations and schemas.");
