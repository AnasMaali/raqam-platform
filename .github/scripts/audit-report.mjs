#!/usr/bin/env node
// The dependency audit's report (.github/scripts/audit.sh): reads the JSON answer of `composer audit --format=json` or
// `npm audit --json` and writes one Markdown table of every advisory, its severity and whether it fails the job, to
// the job's summary ($GITHUB_STEP_SUMMARY) and to AUDIT_REPORT_FILE when that is set (the weekly issue).
//
//   node audit-report.mjs <composer|npm> <answer.json> <title> [npm audit level]
//
// Exit status: 0 when the answer was read (whatever it holds: the tool's own status is the gate), 2 when it was not
// (no JSON, or not an audit's answer): a broken audit must never pass for a clean one.
import { appendFileSync, readFileSync } from "node:fs";

const [tool, file, title, level = "high"] = process.argv.slice(2);
const ranks = { info: 0, low: 1, moderate: 2, medium: 2, high: 3, critical: 4 };

function unreadable(reason) {
  const text = `### ${title}\n\nThe audit gave no readable answer (${reason}): the job fails.\n\n`;
  write(text);
  console.error(`audit-report: ${title}: ${reason}`);
  process.exit(2);
}

function write(text) {
  for (const target of [process.env.GITHUB_STEP_SUMMARY, process.env.AUDIT_REPORT_FILE]) {
    if (target) appendFileSync(target, text);
  }
  if (!process.env.GITHUB_STEP_SUMMARY) process.stdout.write(text);
}

// Text that goes into a table cell: one line, no pipe that would end the cell.
const cell = (value) => String(value ?? "").replace(/[\r\n]+/g, " ").replace(/\|/g, "\\|").trim();

let answer;
try {
  answer = JSON.parse(readFileSync(file, "utf8"));
} catch (error) {
  unreadable(error.code === "ENOENT" ? "no answer" : "not JSON");
}
if (!answer || typeof answer !== "object" || Array.isArray(answer)) unreadable("not an audit's answer");

/** @type {{severity: string, pkg: string, title: string, link: string, fails: boolean}[]} */
const rows = [];
const notes = [];

if (tool === "composer") {
  if (!("advisories" in answer)) unreadable("not an audit's answer");
  // Composer itself sorts them: what --ignore-severity leaves in "advisories" fails, what it ignored is listed only.
  const groups = [
    [answer.advisories, true],
    [answer["ignored-advisories"], false],
  ];
  for (const [group, fails] of groups) {
    if (!group || typeof group !== "object") continue;
    for (const [pkg, list] of Object.entries(group)) {
      for (const advisory of Array.isArray(list) ? list : []) {
        rows.push({ severity: advisory.severity ?? "unrated", pkg, title: advisory.title, link: advisory.link, fails });
      }
    }
  }
  for (const [pkg, replacement] of Object.entries(answer.abandoned ?? {})) {
    notes.push(`Abandoned: ${pkg}${replacement ? ` (use ${replacement})` : ""}.`);
  }
} else if (tool === "npm") {
  if (!answer.vulnerabilities || typeof answer.vulnerabilities !== "object") {
    unreadable(answer.error ? `npm: ${cell(answer.error.summary ?? answer.error.code)}` : "not an audit's answer");
  }
  const seen = new Set();
  for (const [pkg, entry] of Object.entries(answer.vulnerabilities)) {
    // An entry's "via" holds its own advisories (objects) and the names of the packages it is vulnerable through.
    for (const via of entry.via ?? []) {
      if (typeof via !== "object" || seen.has(`${pkg} ${via.url}`)) continue;
      seen.add(`${pkg} ${via.url}`);
      rows.push({ severity: via.severity, pkg, title: via.title, link: via.url, fails: (ranks[via.severity] ?? 99) >= ranks[level] });
    }
  }
} else {
  unreadable(`unknown tool ${tool}`);
}

rows.sort((a, b) => (ranks[b.severity] ?? 99) - (ranks[a.severity] ?? 99) || a.pkg.localeCompare(b.pkg));
const failing = rows.filter((r) => r.fails).length;

// AUDIT_GATE=off (the weekly list): no job fails on them, so the table has no such column.
const gate = process.env.AUDIT_GATE !== "off";
let text = `### ${title}\n\n`;
if (rows.length === 0) {
  text += "No known advisory.\n";
} else {
  const count = `${rows.length} known ${rows.length === 1 ? "advisory" : "advisories"}`;
  text += gate ? `${count}; ${failing} fail${failing === 1 ? "s" : ""} the job.\n\n` : `${count}.\n\n`;
  text += gate ? "| Severity | Package | Advisory | Fails the job |\n|---|---|---|---|\n" : "| Severity | Package | Advisory |\n|---|---|---|\n";
  for (const r of rows) {
    const name = cell(r.title) || "(no title)";
    text += `| ${cell(r.severity)} | ${cell(r.pkg)} | ${r.link ? `[${name}](${cell(r.link)})` : name} |${gate ? ` ${r.fails ? "yes" : "no"} |` : ""}\n`;
  }
}
for (const note of notes) text += `\n${note}\n`;
write(`${text}\n`);
