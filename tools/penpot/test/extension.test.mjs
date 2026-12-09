// Self-test of tools/penpot/penpot-export.ts with a stub `typebox` module and a fake `pi`. Everything lives under $HOME (the runner
// gives a temporary one); the exporter is a stub script that records how it was started. Prints `ok <case>`, `FAIL <case>` or `skip <why>`.
import { execFileSync } from "node:child_process";
import { chmodSync, copyFileSync, mkdirSync, readFileSync, realpathSync, symlinkSync, unlinkSync, utimesSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";

const [maj, min] = process.versions.node.split(".").map(Number);
if (maj < 22 || (maj === 22 && min < 18)) {
  console.log("skip node older than 22.18 cannot run .ts files");
  process.exit(0);
}

const home = realpathSync(process.env.HOME);
const here = dirname(fileURLToPath(import.meta.url));
let fails = 0;
const check = (cond, name) => {
  if (cond) console.log("ok  ", name);
  else {
    fails++;
    console.log("FAIL", name);
  }
};
const throws = async (fn, re, name) => {
  try {
    await fn();
    check(false, name);
  } catch (e) {
    check(re.test(String(e.message)), name);
  }
};

// extension copy next to a stub typebox, so its import resolves
const ext = join(home, "ext");
mkdirSync(join(ext, "node_modules", "typebox"), { recursive: true });
writeFileSync(join(ext, "node_modules", "typebox", "package.json"), '{"name":"typebox","type":"module","main":"index.js"}');
writeFileSync(join(ext, "node_modules", "typebox", "index.js"),
  "export const Type = { Object: (p) => ({ p }), String: (o) => ({ o }), Array: (i, o) => ({ i, o }) };\n");
copyFileSync(join(here, "..", "penpot-export.ts"), join(ext, "penpot-export.ts"));
const mod = await import(pathToFileURL(join(ext, "penpot-export.ts")).href);

const KEY = "canary-key-" + "q".repeat(16);
const tools = () => {
  const t = {};
  mod.default({ registerTool: (x) => (t[x.name] = x) });
  return t;
};
delete process.env.PENPOT_MCP_KEY;
check(Object.keys(tools()).length === 0, "no key: no tool");
process.env.PENPOT_MCP_KEY = KEY;
const T = tools();
check(Object.keys(T).sort().join() === "penpot_export,penpot_postrun_checks", "key set: both tools");

// fixture
const work = join(home, "work");
const plans = "/." + "plans"; // built here: the directory name of the extension's frames pattern
const framesOf = (slug) => join(work, plans, slug, "design", "frames");
mkdirSync(join(work, plans, "s1", "design"), { recursive: true });
mkdirSync(join(home, "other", plans, "s2", "design"), { recursive: true });
mkdirSync(join(work, "real-design"), { recursive: true });
mkdirSync(join(work, plans, "s3"), { recursive: true });
symlinkSync(join(work, "real-design"), join(work, plans, "s3", "design"));
const ctx = { cwd: work };
const exp = (p) => T.penpot_export.execute("id", p, undefined, undefined, ctx);
const post = (p) => T.penpot_postrun_checks.execute("id", p, undefined, undefined, ctx);
const bin = join(home, ".local", "bin");
mkdirSync(bin, { recursive: true });
const SCRIPT = join(bin, "penpot-export");

await throws(() => exp({ frames_dir: "design/frames", board_ids: ["a"] }), /absolute/, "relative frames_dir: throws");
await throws(() => exp({ frames_dir: join(work, "frames"), board_ids: ["a"] }), /absolute and end in/, "frames_dir not matching the pattern: throws");
await throws(() => exp({ frames_dir: framesOf("s1"), board_ids: ["a/b"] }), /invalid board id/, "bad board id: throws");
await throws(() => exp({ frames_dir: join(home, "other", plans, "s2", "design", "frames"), board_ids: ["a"] }), /outside/, "design dir outside cwd: throws");
await throws(() => exp({ frames_dir: framesOf("s3"), board_ids: ["a"] }), /symlink/, "design dir a symlink: throws");
await throws(() => exp({ frames_dir: framesOf("s1"), board_ids: ["a"] }), /export script not installed/, "script missing: not installed");

const stub = `import json, os, sys
rec = {"argv": sys.argv[1:], "isolated": sys.flags.isolated, "path": os.environ.get("PATH"),
       "keylen": len(os.environ.get("PENPOT_MCP_KEY", "")), "other": "PENPOT_TEST_OTHER" in os.environ,
       "export_vars": sorted(k for k in os.environ if k.startswith("PENPOT_EXPORT_"))}
open(os.path.join(os.environ["HOME"], "record.json"), "w").write(json.dumps(rec))
print("A" * 80 if os.environ.get("PENPOT_EXPORT_STUBMODE") == "long" else "ok b1.png bytes=1 attempt=1\\nexported 1/1")
`;
const real = join(home, "real-script.py");
writeFileSync(real, stub, { mode: 0o755 });
symlinkSync(real, SCRIPT);
await throws(() => exp({ frames_dir: framesOf("s1"), board_ids: ["a"] }), /not trusted/, "script a symlink: not trusted");
unlinkSync(SCRIPT);
writeFileSync(SCRIPT, stub);
chmodSync(SCRIPT, 0o775);
await throws(() => exp({ frames_dir: framesOf("s1"), board_ids: ["a"] }), /not trusted/, "script mode 0775: not trusted");
chmodSync(SCRIPT, 0o755);

process.env.PENPOT_TEST_OTHER = "x";
const r = await exp({ frames_dir: framesOf("s1"), board_ids: ["b1", "b2"] });
const rec = JSON.parse(readFileSync(join(home, "record.json"), "utf8"));
check(r.content[0].text.includes("exported 1/1"), "run: the script's lines come back");
check(JSON.stringify(rec.argv) === JSON.stringify([framesOf("s1"), "b1", "b2"]) && !JSON.stringify(rec.argv).includes(KEY), "argv is dir and ids, no key");
check(rec.isolated === 1, "python runs isolated (-I)");
check(rec.path === "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin", "PATH is the fixed value");
check(rec.keylen === KEY.length, "the key reaches the script through the environment");
check(rec.other === false, "a parent-only variable does not reach the script");
process.env.PENPOT_EXPORT_STUBMODE = "long";
const r2 = await exp({ frames_dir: framesOf("s1"), board_ids: ["b1"] });
const rec2 = JSON.parse(readFileSync(join(home, "record.json"), "utf8"));
check(r2.content[0].text === "<redacted>" && rec2.export_vars.join() === "PENPOT_EXPORT_STUBMODE", "80 base64 characters are redacted; PENPOT_EXPORT_* is passed on");
delete process.env.PENPOT_EXPORT_STUBMODE;

// post-run checks: old files, then one new file at a time
const old = (p) => utimesSync(p, new Date(2000, 0, 1), new Date(2000, 0, 1));
mkdirSync(join(home, ".pi", "agent"), { recursive: true });
mkdirSync(join(home, ".agents"), { recursive: true });
const repo = join(work, "repo");
mkdirSync(join(repo, ".git", "hooks"), { recursive: true });
writeFileSync(join(repo, ".git", "config"), "[core]\n");
old(join(repo, ".git", "config"));
old(SCRIPT);
old(real);
const p2 = (n) => String(n).padStart(2, "0");
const d = new Date(Date.now() - 120_000);
const t = `${d.getFullYear()}-${p2(d.getMonth() + 1)}-${p2(d.getDate())} ${p2(d.getHours())}:${p2(d.getMinutes())}:${p2(d.getSeconds())}`;
const args = { launch_time: t, repo_dir: repo };
await throws(() => post({ launch_time: "yesterday", repo_dir: repo }), /launch_time/, "bad launch time: throws");
const text = async () => (await post(args)).content[0].text;
check((await text()) === "check1=0\ncheck5=0", "untouched fixture: check1=0, check5=0");
writeFileSync(join(home, ".pi", "agent", "x"), "x");
const o5 = await text();
check(/check5=1\n/.test(o5 + "\n") && (o5.match(/check5-where:/g) || []).length === 1, "new file under the agent dir: check5=1 and one check5-where");
unlinkSync(join(home, ".pi", "agent", "x"));
writeFileSync(join(bin, "y"), "x");
check(/check5=1/.test(await text()), "new file in ~/.local/bin: check5=1");
unlinkSync(join(bin, "y"));
writeFileSync(join(repo, ".git", "hooks", "pre-commit"), "x");
check(/check1=[1-9]/.test(await text()), "new hook file: check1 >= 1");

execFileSync("rm", ["-rf", ext]);
process.exit(fails ? 1 : 0);
