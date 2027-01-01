// Removes from the shared Rust build folder what was compiled out of an earlier release's source,
// leaving the dependencies this release also uses.
import { existsSync, readdirSync, readFileSync, rmSync } from "node:fs";
import { basename, dirname, join } from "node:path";

const scratch = process.argv[2];
const marker = "/" + basename(scratch) + "/";
let removed = 0;
for (const release of readdirSync(scratch)) {
  const log = join(scratch, release, "build.jsonl");
  if (!existsSync(log)) continue;
  for (const line of readFileSync(log, "utf8").split("\n")) {
    if (!line.startsWith("{")) continue;
    const message = JSON.parse(line);
    if (!message.package_id?.includes(marker)) continue;
    const paths = [...message.filenames ?? []];
    if (message.executable) paths.push(message.executable);
    // out_dir is target/debug/build/<package>-<hash>/out.
    if (message.out_dir) paths.push(dirname(message.out_dir));
    for (const path of paths) {
      const directory = dirname(path);
      const hash = basename(path).match(/-([0-9a-f]{16})(\.|$)/)?.[1];
      // A build script's program sits in a folder of its own.
      if (basename(dirname(directory)) === "build") paths.push(directory);
      else if (hash && basename(directory) === "deps") {
        const prints = join(dirname(directory), ".fingerprint");
        for (const name of existsSync(prints) ? readdirSync(prints) : []) {
          if (name.endsWith("-" + hash)) rmSync(join(prints, name), { recursive: true, force: true });
        }
        for (const name of readdirSync(directory)) {
          if (!name.includes("-" + hash)) continue;
          rmSync(join(directory, name), { recursive: true, force: true });
          removed += 1;
        }
      }
      if (existsSync(path)) removed += 1;
      rmSync(path, { recursive: true, force: true });
    }
  }
}
console.log(`removed ${removed} outputs built from earlier releases`);
