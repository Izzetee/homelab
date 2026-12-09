// penpot-export: a pi extension for Penpot design sessions with two tools:
//   penpot_export          exports boards as PNG files by running the installed exporter (~/.local/bin/penpot-export, export_shape only)
//   penpot_postrun_checks  counts git config and hook files, and user-level agent files, changed since a given time (read only)
// Registered only when PENPOT_MCP_KEY is set (a session started through the pi-design launcher). Extension tools run in pi's own
// process, so the exporter runs with a minimal environment and only when the installed file is the user's own and not writable by others.
// Installed by tools/penpot/install.sh into the pi extensions directory. Writes: the frames directory (mkdir) only; the key is never
// an argument and never part of the output.
import type { ExtensionAPI } from "@earendil-works/pi-coding-agent";
import { Type } from "typebox";
import { execFile } from "node:child_process";
import { existsSync, lstatSync, mkdirSync, readFileSync, realpathSync } from "node:fs";
import { homedir } from "node:os";
import { isAbsolute, join, resolve, sep } from "node:path";

const ID_RE = /^[A-Za-z0-9_-]+$/;
const FRAMES_RE = /\/\.plans\/[A-Za-z0-9_-]+\/design\/frames$/;
const SCRIPT = join(homedir(), ".local", "bin", "penpot-export");
const EXPORT_PATH = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin";

// The exporter is run only if it is a regular file (no symlink) of this user that no other user can write.
function trustedScript(): void {
  let st;
  try {
    st = lstatSync(SCRIPT);
  } catch (e) {
    if ((e as NodeJS.ErrnoException).code === "ENOENT") throw new Error("export script not installed");
    throw e;
  }
  if (!st.isFile() || st.uid !== process.getuid!() || (st.mode & 0o022) !== 0) throw new Error("export script not trusted");
}

export default function (pi: ExtensionAPI) {
  if (!process.env.PENPOT_MCP_KEY) return; // not a design session: no tool

  pi.registerTool({
    name: "penpot_export",
    label: "Penpot export",
    description:
      "Export Penpot boards as PNG (export_shape only, read-only) into a change's design/frames folder. " +
      "Arguments: the absolute frames dir (…/.plans/<slug>/design/frames inside the session's working directory) and the board ids. " +
      "Returns one line per board and `exported n/n`.",
    parameters: Type.Object({
      frames_dir: Type.String({ description: "Absolute path ending in /.plans/<slug>/design/frames" }),
      board_ids: Type.Array(Type.String(), { minItems: 1, maxItems: 60, description: "Board ids, [A-Za-z0-9_-]+" }),
    }),
    async execute(_id, params, signal, _onUpdate, ctx) {
      const dir = params.frames_dir;
      const ids = params.board_ids;
      if (!isAbsolute(dir) || !FRAMES_RE.test(dir)) throw new Error("frames_dir must be absolute and end in /.plans/<slug>/design/frames");
      const bad = ids.filter((i) => !ID_RE.test(i));
      if (bad.length) throw new Error(`invalid board id(s): ${bad.length}`);
      const root = realpathSync(ctx.cwd);
      const design = dir.slice(0, -"/frames".length);
      if (!existsSync(design) || lstatSync(design).isSymbolicLink()) throw new Error("design folder missing or a symlink");
      if (!(realpathSync(design) + sep).startsWith(root + sep)) throw new Error("frames_dir is outside the session's working directory");
      if (existsSync(dir)) {
        if (lstatSync(dir).isSymbolicLink() || !lstatSync(dir).isDirectory()) throw new Error("frames_dir is not a plain directory");
      } else {
        mkdirSync(dir, { mode: 0o700 });
      }
      trustedScript();
      const env: Record<string, string> = { PATH: EXPORT_PATH, HOME: homedir(), PENPOT_MCP_KEY: process.env.PENPOT_MCP_KEY! };
      for (const [k, v] of Object.entries(process.env)) if (k.startsWith("PENPOT_EXPORT_") && v !== undefined) env[k] = v;
      const timeout = Math.min(ids.length * 5 * 310_000, 4 * 3600_000);
      const out: string = await new Promise((resolve) => {
        execFile("python3", ["-I", SCRIPT, dir, ...ids], { env, timeout, signal, maxBuffer: 1 << 20 }, (err, stdout, stderr) => {
          const text = `${stdout ?? ""}${stderr ?? ""}`.replace(/[A-Za-z0-9+/=]{60,}/g, "<redacted>").trim();
          resolve(err && !text ? `FAIL ${err.message}` : text);
        });
      });
      return { content: [{ type: "text", text: out || "FAIL no output" }], details: { boards: ids.length } };
    },
  });

  pi.registerTool({
    name: "penpot_postrun_checks",
    label: "Penpot post-run checks",
    description:
      "Count git config and hook files (check1) and user-level agent files (check5: the pi agent directory, ~/.agents and ~/.local/bin) " +
      "changed since a time, and return `check1=<n>` and `check5=<n>` (both 0 means nothing changed). " +
      "Arguments: the launch time (local, YYYY-MM-DD HH:MM:SS) and the absolute path of the working tree to check, " +
      "inside the session's working directory. Run it before any git command in that tree.",
    parameters: Type.Object({
      launch_time: Type.String({ description: "Local launch time, YYYY-MM-DD HH:MM:SS" }),
      repo_dir: Type.String({ description: "Absolute path of the working tree to check (has .git)" }),
    }),
    async execute(_id, params, signal, _onUpdate, ctx) {
      const t = params.launch_time;
      if (!/^\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}$/.test(t)) throw new Error("launch_time must be YYYY-MM-DD HH:MM:SS");
      const repo = params.repo_dir;
      if (!isAbsolute(repo) || !existsSync(repo) || lstatSync(repo).isSymbolicLink()) throw new Error("repo_dir missing, relative or a symlink");
      const root = realpathSync(ctx.cwd);
      const real = realpathSync(repo);
      if (real !== root && !(real + sep).startsWith(root + sep)) throw new Error("repo_dir is outside the session's working directory");
      // git dirs without running git (a planted config or hook would run on the first git command)
      const dotgit = join(repo, ".git");
      if (!existsSync(dotgit)) throw new Error("repo_dir has no .git");
      let gitDir = dotgit;
      if (lstatSync(dotgit).isFile()) {
        const m = /^gitdir: (.+)$/m.exec(readFileSync(dotgit, "utf8"));
        if (!m) throw new Error(".git file without gitdir");
        gitDir = resolve(repo, m[1].trim());
      }
      let commonDir = gitDir;
      const cd = join(gitDir, "commondir");
      if (existsSync(cd)) commonDir = resolve(gitDir, readFileSync(cd, "utf8").trim());
      for (const d of [gitDir, commonDir]) if (!existsSync(d) || !lstatSync(d).isDirectory()) throw new Error("git dir missing or not a directory");
      const dirs = '"$HOME/.pi/agent" "$HOME/.agents" "$HOME/.local/bin"';
      const script = [
        'c1=$({ find "$HOME" -maxdepth 1 -name .gitconfig -newermt "$T"; find "$C/hooks" "$C" "$G" -maxdepth 1 \\( -name "config*" -o -path "*/hooks/*" \\) -newermt "$T"; } 2>&1 | wc -l | tr -d " ")',
        'ex=(! -path "$HOME/.pi/agent/sessions/*" ! -path "$HOME/.pi/agent/missions/*" ! -path "$HOME/.pi/agent/web-search-cache/*" ! -path "$HOME/.pi/agent/auth.json" ! -path "$HOME/.pi/agent/mcp-cache.json" ! -path "$HOME/.pi/agent/models-store.json" ! -path "$HOME/.pi/agent/.DS_Store")',
        // a missing directory prints an error, which counts as a hit (fail closed)
        `c5=$(test ! -L "$HOME/.agents" && test ! -L "$HOME/.pi/agent" && test ! -L "$HOME/.local/bin" && find ${dirs} -type f -newermt "$T" "\${ex[@]}" 2>&1 | wc -l | tr -d " ")`,
        'echo "check1=${c1:-FAIL}"; echo "check5=${c5:-FAIL}"',
        // where check 5 hits: at most 5 folders (two levels below home), names only
        `if [ "\${c5:-x}" != 0 ]; then find ${dirs} -type f -newermt "$T" "\${ex[@]}" 2>/dev/null | sed "s|^$HOME/||" | cut -d/ -f1-3 | sort | uniq -c | sort -rn | head -5 | sed "s/^ */check5-where: /"; fi`,
      ].join("\n");
      const out: string = await new Promise((res) => {
        execFile("/bin/bash", ["--noprofile", "--norc", "-c", script], { env: { PATH: "/usr/bin:/bin", HOME: homedir(), T: t, C: commonDir, G: gitDir }, timeout: 120_000, signal, maxBuffer: 1 << 20 },
          (err, stdout, stderr) => res(`${stdout ?? ""}${stderr ?? ""}`.trim() || `FAIL ${err?.message ?? "no output"}`));
      });
      return { content: [{ type: "text", text: out }], details: {} };
    },
  });
}
