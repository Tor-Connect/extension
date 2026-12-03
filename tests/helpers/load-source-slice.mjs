import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import vm from "node:vm";

export async function loadSourceSlice(sourceUrl, startMarker, endMarker, globals = {}) {
  const source = await readFile(sourceUrl, "utf8");
  const start = source.indexOf(startMarker);
  const end = source.indexOf(endMarker, start);
  assert.notEqual(start, -1, `missing source marker: ${startMarker}`);
  assert.notEqual(end, -1, `missing source marker: ${endMarker}`);
  const context = vm.createContext(globals);
  vm.runInContext(source.slice(start, end), context);
  return context;
}
