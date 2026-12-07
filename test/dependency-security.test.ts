import assert from "node:assert/strict"
import { mkdir, mkdtemp, readFile, rm, writeFile } from "node:fs/promises"
import { createRequire } from "node:module"
import { tmpdir } from "node:os"
import { join } from "node:path"
import test from "node:test"

test("patched archive dependency supports the existing downloader extraction contract", async (t) => {
  const require = createRequire(import.meta.url)
  const consumerRequire = createRequire(import.meta.resolve("cloakbrowser"))
  assert.equal(consumerRequire.resolve("tar"), require.resolve("tar"))
  // This integration test intentionally loads the actual transitive dependency.
  const { create, extract } = await import(import.meta.resolve("tar"))
  const root = await mkdtemp(join(tmpdir(), "openchatx-archive-"))
  t.after(() => rm(root, { recursive: true, force: true }))
  const input = join(root, "input")
  const output = join(root, "output")
  const archive = join(root, "fixture.tar.gz")
  await mkdir(input)
  await mkdir(output)
  await writeFile(join(input, "include.txt"), "fixture")
  await writeFile(join(input, "skip.txt"), "excluded")
  await create({ file: archive, cwd: input, gzip: true }, ["include.txt", "skip.txt"])
  await extract({
    file: archive,
    cwd: output,
    strip: 0,
    filter: (entryPath: string) => entryPath === "include.txt",
  })
  assert.equal(await readFile(join(output, "include.txt"), "utf8"), "fixture")
  await assert.rejects(readFile(join(output, "skip.txt")), { code: "ENOENT" })
})
