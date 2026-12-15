/*
 * Where the site may send a visitor with a redirect: the platform's answers name the target (a post's address, a move
 * made in the panel), and the site never takes it on trust. A browser, and Next.js's own URL parsing, read "/\host" as
 * "//host" and drop a tab or a line break anywhere ("/<TAB>/host" is "//host" too): another site. So a backslash or a
 * control character anywhere makes a target unusable, as does a second slash at its start.
 */

const unsafe = /[\\\p{Cc}]/u;

/** A path of this site (one slash, then anything that cannot turn into another host), or null. */
export function sitePath(target: unknown): string | null {
  if (typeof target !== "string" || unsafe.test(target)) return null;

  return target.startsWith("/") && !target.startsWith("//") ? target : null;
}

/** A path of this site, or a web address (a move made by hand may send a visitor elsewhere), or null. */
export function redirectTarget(target: unknown): string | null {
  if (typeof target !== "string" || unsafe.test(target)) return null;

  return sitePath(target) ?? (/^https?:\/\/[^/]/.test(target) ? target : null);
}
