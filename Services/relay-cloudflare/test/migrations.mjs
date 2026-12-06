import { readFile, readdir } from "node:fs/promises";

export async function migrate(relay, binding = "ACCOUNT_DB") {
  const db = await relay.getD1Database(binding);
  for (const name of (await readdir("migrations")).sort()) {
    const sql = await readFile("migrations/" + name, "utf8");
    // Trigger bodies also contain semicolons. Keep each top-level DDL statement intact.
    const statements = sql.split(/;\s*(?=CREATE |ALTER |DROP |$)/).map(statement => statement.trim()).filter(Boolean);
    await db.batch(statements.map(statement => db.prepare(statement)));
  }
}
