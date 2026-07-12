// Ensure a mod-list.json enables base + the Space Age expansion mods + the
// given mod, identically for server and client (the starter world was created
// with the expansion enabled, and MP requires exact mod-set matches).
import fs from "node:fs";

const [listPath, modName] = process.argv.slice(2);
if (!listPath || !modName) {
  console.error("usage: enable-mod.mjs <mod-list.json> <mod-name>");
  process.exit(1);
}

let list = { mods: [] };
try {
  list = JSON.parse(fs.readFileSync(listPath, "utf8"));
} catch {
  /* fresh file */
}
if (!Array.isArray(list.mods)) list.mods = [];

const want = new Map([
  ["base", true],
  [modName, true],
  ["space-age", true],
  ["quality", true],
  ["elevated-rails", true],
]);

for (const mod of list.mods) {
  if (want.has(mod.name)) {
    mod.enabled = want.get(mod.name);
    want.delete(mod.name);
  }
}
for (const [name, enabled] of want) list.mods.push({ name, enabled });

fs.writeFileSync(listPath, JSON.stringify(list, null, 2) + "\n");
console.log(`updated ${listPath}`);
