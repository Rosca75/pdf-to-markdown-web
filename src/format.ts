/** Human-readable formatting helpers (pure). */

const UNITS = ["KB", "MB", "GB"];

/**
 * File size for tooltips, for example `2.3 MB`. Values are computed in base
 * 1024 and labelled KB/MB/GB as most user interfaces do.
 */
export function formatBytes(n: number): string {
  if (!Number.isFinite(n) || n < 1024) return `${Math.max(0, Math.round(n || 0))} B`;
  let value = n;
  let unit = "B";
  for (const u of UNITS) {
    if (value < 1024) break;
    value /= 1024;
    unit = u;
  }
  return `${value.toFixed(1)} ${unit}`;
}
