/**
 * Output naming and browser downloads. The naming rules are a port of the
 * desktop app's `save.rs`: `report.pdf` becomes `report.md`; when that name is
 * already taken earlier in the same batch, `report (1).md`, `report (2).md`,
 * and so on (case-insensitive). Only the batch is considered: the browser
 * decides where downloads go and how to handle names already on disk.
 */
import { zipSync, type Zippable } from "fflate";

const RESERVED = new Set([
  "CON", "PRN", "AUX", "NUL",
  "COM1", "COM2", "COM3", "COM4", "COM5", "COM6", "COM7", "COM8", "COM9",
  "LPT1", "LPT2", "LPT3", "LPT4", "LPT5", "LPT6", "LPT7", "LPT8", "LPT9",
]);

/** Characters that are illegal in file names on Windows, macOS or Linux. */
const ILLEGAL = /[<>:"/\\|?*]/;
/** Unicode general category Cc, as Rust's `char::is_control`. */
const CONTROL = /\p{Cc}/u;
/** Unicode White_Space, as Rust's `char::is_whitespace`. */
const WHITESPACE = /\p{White_Space}/u;

/**
 * File stem to use for the output of the source called `name`: strips the
 * extension, replaces illegal characters, and avoids Windows reserved device
 * names.
 */
export function outputStem(name: string): string {
  const parts = name.split(/[/\\]/);
  const base = parts[parts.length - 1] ?? name;
  const dot = base.lastIndexOf(".");
  const stem = dot >= 0 ? base.slice(0, dot) : base;
  let cleaned = "";
  for (const c of stem) cleaned += ILLEGAL.test(c) || CONTROL.test(c) ? "_" : c;
  cleaned = trimDotsAndSpace(cleaned);
  if (cleaned === "") return "document";
  // Windows treats `CON`, `CON.txt` and `con.report` alike: the device name
  // is matched on the part before the first dot.
  const device = trimEndSpace(cleaned.split(".")[0] ?? cleaned);
  if (RESERVED.has(device.toUpperCase())) return `_${cleaned}`;
  return cleaned;
}

function isTrimmable(c: string): boolean {
  return c === "." || WHITESPACE.test(c);
}

function trimDotsAndSpace(s: string): string {
  const chars = [...s];
  let start = 0;
  let end = chars.length;
  while (start < end && isTrimmable(chars[start])) start++;
  while (end > start && isTrimmable(chars[end - 1])) end--;
  return chars.slice(start, end).join("");
}

function trimEndSpace(s: string): string {
  const chars = [...s];
  let end = chars.length;
  while (end > 0 && WHITESPACE.test(chars[end - 1])) end--;
  return chars.slice(0, end).join("");
}

/** File name for collision attempt `n` (0 = no suffix). */
export function candidateName(stem: string, n: number): string {
  return n === 0 ? `${stem}.md` : `${stem} (${n}).md`;
}

/** Output names for a batch, never repeating a name (case-insensitively). */
export function planNames(items: { id: string; name: string }[]): { id: string; output: string }[] {
  const used = new Set<string>();
  return items.map((item) => {
    const stem = outputStem(item.name);
    let n = 0;
    let output = candidateName(stem, n);
    while (used.has(output.toLowerCase())) output = candidateName(stem, ++n);
    used.add(output.toLowerCase());
    return { id: item.id, output };
  });
}

const pad = (n: number) => String(n).padStart(2, "0");

/** `pdf2md-YYYYMMDD-HHMMSS.zip`, in local time. */
export function archiveName(now: Date): string {
  const date = `${now.getFullYear()}${pad(now.getMonth() + 1)}${pad(now.getDate())}`;
  const time = `${pad(now.getHours())}${pad(now.getMinutes())}${pad(now.getSeconds())}`;
  return `pdf2md-${date}-${time}.zip`;
}

/** A ZIP archive holding one UTF-8 Markdown file per entry. */
export function buildZip(entries: { output: string; markdown: string }[], now: Date): Uint8Array {
  const encoder = new TextEncoder();
  const files: Zippable = {};
  for (const e of entries) files[e.output] = encoder.encode(e.markdown);
  return zipSync(files, { level: 6, mtime: now });
}

/** Save `blob` through the browser's download mechanism. */
export function triggerDownload(blob: Blob, filename: string, doc: Document = document): void {
  const url = URL.createObjectURL(blob);
  const a = doc.createElement("a");
  a.href = url;
  a.download = filename;
  a.hidden = true;
  a.rel = "noopener";
  doc.body.append(a);
  a.click();
  a.remove();
  // Revoking right away can cancel the download in some browsers.
  setTimeout(() => URL.revokeObjectURL(url), 60_000);
}
