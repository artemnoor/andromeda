/** Explicit, tab-scoped recovery for a rejected correction. Never store the
 * card itself, credentials, command IDs, history, or any response payload. */
export type Edit = { base: string; note?: string; locator?: string };

const key = (id: string) => "andromeda:conflict:v1:" + id;

export function readConflict(id: string): Edit | undefined {
  try {
    const raw = sessionStorage.getItem(key(id));
    if (!raw) return;
    const value = JSON.parse(raw);
    if (!value || typeof value !== "object" || Array.isArray(value)) return;
    const { base, note, locator } = value;
    if (typeof base !== "string" || !base.trim() || base.length > 64 ||
        (note === undefined && locator === undefined) ||
        (note !== undefined && (typeof note !== "string" || note.length > 500)) ||
        (locator !== undefined && (typeof locator !== "string" || locator.length > 240))) return;
    return { base, ...(note !== undefined && { note }), ...(locator !== undefined && { locator }) };
  } catch {
    // Storage can be disabled or contain a draft from a different client.
    return undefined;
  }
}

export function saveConflict(id: string, { base, locator, note }: Edit): boolean {
  try {
    sessionStorage.setItem(key(id), JSON.stringify({ base, locator, note }));
    return true;
  } catch {
    return false;
  }
}

export function deleteConflict(id: string): boolean {
  try {
    sessionStorage.removeItem(key(id));
    return true;
  } catch {
    return false;
  }
}
