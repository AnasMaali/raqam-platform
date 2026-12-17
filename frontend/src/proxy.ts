import { NextResponse, type NextRequest } from "next/server";

import { recall, remember, type Verdict } from "@/lib/address-memory";
import { redirectTarget, sitePath } from "@/lib/redirect-target";

/*
 * An article's status before its page streams. A streamed page has already answered 200 when it finds out that the
 * post is unknown, removed or at another address (Next.js docs, loading.js: Status codes), so this asks the platform
 * first, with a HEAD request (no body). The platform names the post's address in X-Raqam-Path. The check answers:
 *   an old slug, no slug, or another section's prefix   301 to the current address
 *   an unknown or removed post, a malformed address      404 (a rewritten page keeps its own status, so the
 *                                                        platform's 410 is a 404 here: decisions log, review of #60)
 *   a current address                                    the page, as usual
 *
 * Each answer is kept in this server's memory, so a widely read article costs the platform one request a minute, not
 * one per visit: a page or a move for 60 s, a missing post for 30 s, at most 5000 addresses (the oldest go first);
 * the platform's webhook forgets them all (src/lib/address-memory.ts), so a renamed post moves at once. A 429 or 5xx from the platform is never kept and the page decides alone, as it does when the platform does not answer
 * in time. Client navigations (RSC requests) are left to the page, which handles all of these itself.
 *
 * The list pages (a category, a tag, a writer, a guest; 12 items a page) are checked the same way: an unknown one, a
 * tag no live item carries and a page past the last answer 404, and /page/1 moves to the list's own address. So are
 * the section pages and /news: a hidden section, an unknown filter value and a page past the last answer 404.
 *
 * A currency's page and a city's page too: an unknown or hidden currency or city answers 404, and a currency code in
 * another case moves to its lower-case address (/currencies/USD to /currencies/usd).
 */

const article = /^\/(news|podcast|success-stories|made-in-nablus|history|initiatives|round-table|awareness)\/([1-9]\d{0,9})(?:\/([^/]+))?\/?$/;

// Pages of their own under a section's prefix (not posts) that need no check, left to their routes. The characters'
// pages (/awareness/characters/{slug}) are checked like the others (characterPage below).
const subRoutes = new Set<string>([]);

const list = /^\/(category|tag|author|guest)\/([^/]+)(?:\/page\/([^/]+))?\/?$/;
const sectionList = /^\/(news|podcast|success-stories|made-in-nablus|history|initiatives|round-table|awareness)(?:\/page\/([^/]+))?\/?$/;
// The filters a section page reads (5.9); anything else in the query is ignored, here as on the page.
const sectionFilters = ["season", "sector", "era", "initiative_status", "character"];
const currencyPage = /^\/currencies\/([^/]+)\/?$/;
const cityPage = /^\/weather\/([^/]+)\/?$/;
const servicePage = /^\/services\/([^/]+)\/?$/;
const videoLibrary = /^\/video(?:\/page\/([^/]+))?\/?$/;
const videoPage = /^\/video\/([1-9]\d{0,17})\/?$/;
const playlistPage = /^\/video\/playlists\/([^/]+)\/?$/;
const characterPage = /^\/awareness\/characters\/([^/]+)\/?$/;
const onePart = /^\/([^/.]+)\/?$/;

/**
 * The site's own pages of one part, each with its route: never a page from the panel. A new one must be added here
 * (tests/e2e/proxy-routes.spec.ts fails until it is).
 */
export const ownPages = new Set(["currencies", "weather", "services", "contact", "search", "newsletter", "team", "faq", "advertise", "sitemap"]);
// (/video is checked as a list: its filter and its pages, below.)

/** The site's own pages of more than one part that are no section's, list's or article's: left to their routes. */
export const ownPaths = new Set(["/newsletter/unsubscribe"]);

/**
 * The not-found page's own route: reached only through the check's rewrite, with its 404. A visit to its address is a
 * 404 too: like any address of two parts the check does not know.
 */
export const notFoundPage = "/errors/not-found";

/**
 * The site's own files at the root (Next.js's metadata routes and the like). Any other one-part address with an
 * extension would reach the panel pages' route and answer 200 with a page: it is a 404 here.
 */
export const ownFiles = new Set(["icon.svg", "robots.txt", "sitemap.xml", "llms.txt"]);

// Words the platform never gives a page from the panel (StaticPages::RESERVED, less the site's own pages above).
const reserved = new Set([
  "report", "opinion", "infographic", "category", "tag", "author", "guest", "video", "videos", "currency",
  "newsletter", "preview", "storage", "private-media", "livewire", "up", "rss", "feed", "login", "logout",
  "bookings", "account",
]);
const listEntities = { category: "categories", tag: "tags", author: "authors", guest: "guests" } as const;
const perPage = 12;

export const config = {
  matcher: [
    // The image optimiser: only its picture's address is checked (badPictureAddress below).
    "/_next/image",
    "/(news|podcast|success-stories|made-in-nablus|history|initiatives|round-table|awareness)/:id/:slug*",
    "/(category|tag|author|guest)/:slug/:rest*",
    "/(news|podcast|success-stories|made-in-nablus|history|initiatives|round-table|awareness)",
    "/currencies/:code",
    "/weather/:slug",
    "/services/:slug",
    // An address of one part: a page from the panel (/about), a file of the site's own (/icon.svg), or nothing. The
    // site's own pages are left to their routes. Every one is checked: a bare folder's name (/brand) is no page, and a
    // word that only starts like one (/labour, /ogre) is a page's address like any other (a lookahead here once let
    // both through unchecked, and an unknown one answered 200).
    "/([^/]+)",
    // Any other address of two or three parts would reach the article's route and stream a 200 before it finds
    // nothing: the check answers 404 first. The site's own folders and files are left alone.
    "/((?!_next/|api/|feeds/|sitemaps/|lab/|brand/|og/)[^/]+/[^/]+(?:/[^/]+)?)",
  ],
};

const decoded = (path: string) => {
  try {
    return decodeURI(path);
  } catch {
    return path;
  }
};

/** One request to the platform, with the site token; null when it does not answer in time. */
function platform(path: string, method: "HEAD" | "GET") {
  const base = (process.env.API_BASE_URL ?? "").replace(/\/+$/, "");
  if (!base) return Promise.resolve(null);
  const headers = new Headers({ Accept: "application/json" });
  const token = process.env.API_SITE_TOKEN?.trim();
  if (token) headers.set("X-Raqam-Site-Token", token);

  return fetch(`${base}${path}`, { method, headers, redirect: "manual", cache: "no-store", signal: AbortSignal.timeout(2500) }).catch(() => null);
}

/** What the platform says about one address, or null when it cannot say now (no answer, 429, 5xx). */
async function ask(id: string, slug: string | undefined): Promise<Verdict | null> {
  // "-" is never a slug: the platform then answers with a move to the current address.
  const answer = await platform(`/posts/${id}/${slug ?? "-"}`, "HEAD");
  if (!answer) return null;
  if (answer.status === 404 || answer.status === 410) return { kind: "missing" };

  // The post's address (percent-encoded), on the post and on the move from an old slug. The caller compares it with
  // the address asked for. Only a path of this site is followed (lib/redirect-target.ts).
  const header = answer.headers.get("x-raqam-path");
  const path = sitePath(header);
  if ((answer.status === 200 || answer.status === 301) && path) return { kind: "moved", to: path };
  // A post, or a move, whose address is no path of this site is never shown or followed: nothing is at this address.
  if ((answer.status === 200 && header !== null) || answer.status === 301) return { kind: "missing" };
  // A platform without the header: the post is there, and the page checks its prefix (and its address).
  if (answer.status === 200) return { kind: "page" };

  return null;
}

/** Whether a list and its page exist: the list itself (HEAD), then, past the first page, one item of that page. */
async function askList(kind: keyof typeof listEntities, slug: string, page: number): Promise<Verdict | null> {
  const entity = await platform(`/${listEntities[kind]}/${slug}`, "HEAD");
  if (!entity) return null;
  if (entity.status === 404) return { kind: "missing" };
  if (entity.status !== 200) return null;
  if (page === 1) return { kind: "page" };

  // The page asked for: a page past the last has no items. (The platform's pages are 12 items, as the site's.)
  const items = await platform(`/posts?${kind}=${slug}&per_page=${perPage}&page=${page}`, "GET");
  if (!items || items.status !== 200) return null;
  const body = (await items.json().catch(() => null)) as { data?: unknown[] } | null;
  if (!Array.isArray(body?.data)) return null;

  return body.data.length > 0 ? { kind: "page" } : { kind: "missing" };
}

async function checkList(request: NextRequest, pathname: string) {
  const match = list.exec(pathname);
  if (!match) return missing(request);
  const [, kind, slug, rawPage] = match as unknown as [string, keyof typeof listEntities, string, string | undefined];
  // /page/1 is the list's own address.
  if (rawPage === "1") return NextResponse.redirect(new URL(`/${kind}/${slug}`, request.url), { status: 301 });
  if (rawPage !== undefined && !/^[1-9]\d{0,4}$/.test(rawPage)) return missing(request);

  let verdict = recall(pathname);
  if (!verdict) {
    const answer = await askList(kind, slug, rawPage ? Number(rawPage) : 1);
    if (!answer) return NextResponse.next();
    verdict = answer;
    remember(pathname, verdict);
  }

  return verdict.kind === "missing" ? missing(request) : NextResponse.next();
}

/**
 * Whether a section page exists: the section is visible, its filter values are ones it offers, and past the first page,
 * the page has an item (one item asked for, per_page=1).
 */
async function askSection(slug: string, page: number, filters: [string, string][]): Promise<Verdict | null> {
  if (slug !== "news") {
    const section = await platform(`/sections/${slug}`, filters.length ? "GET" : "HEAD");
    if (!section) return null;
    if (section.status === 404) return { kind: "missing" };
    if (section.status !== 200) return null;
    if (filters.length) {
      const body = (await section.json().catch(() => null)) as { data?: { filters?: { param: string; options: { value: string }[] }[] } } | null;
      const offered = body?.data?.filters;
      if (!offered) return null;
      const known = filters.every(([param, value]) => offered.some((f) => f.param === param && f.options.some((o) => o.value === value)));
      if (!known) return { kind: "missing" };
    }
  } else if (filters.length) return { kind: "missing" };
  if (page === 1) return { kind: "page" };

  const query = new URLSearchParams(slug === "news" ? { kind: "news,report,opinion,infographic" } : { section: slug });
  for (const [param, value] of filters) query.set(param, value);
  query.set("per_page", "1");
  query.set("page", String((page - 1) * perPage + 1));
  const items = await platform(`/posts?${query}`, "GET");
  if (!items || items.status !== 200) return null;
  const body = (await items.json().catch(() => null)) as { data?: unknown[] } | null;
  if (!Array.isArray(body?.data)) return null;

  return body.data.length > 0 ? { kind: "page" } : { kind: "missing" };
}

async function checkSection(request: NextRequest, match: RegExpExecArray) {
  const [, slug, rawPage] = match;
  const filters = sectionFilters.flatMap((param) => (request.nextUrl.searchParams.has(param) ? [[param, request.nextUrl.searchParams.get(param)!] as [string, string]] : []));
  const search = new URLSearchParams(filters).toString();
  // /page/1 is the section's own address, with its filters.
  if (rawPage === "1") return NextResponse.redirect(new URL(`/${slug}${search ? `?${search}` : ""}`, request.url), { status: 301 });
  if (rawPage !== undefined && !/^[1-9]\d{0,4}$/.test(rawPage)) return missing(request);

  const key = `${request.nextUrl.pathname}?${search}`;
  let verdict = recall(key);
  if (!verdict) {
    const answer = await askSection(slug, rawPage ? Number(rawPage) : 1, filters);
    if (!answer) return NextResponse.next();
    verdict = answer;
    remember(key, verdict);
  }

  return verdict.kind === "missing" ? missing(request) : NextResponse.next();
}

/**
 * The video library (/video, /video/page/{n}, ?section=): a page past the last, or a section with no videos, is a 404;
 * /page/1 moves to the library's own address. Only the section filter is read.
 */
async function checkVideoLibrary(request: NextRequest, match: RegExpExecArray) {
  const rawPage = match[1];
  const section = request.nextUrl.searchParams.get("section");
  const search = section ? `?${new URLSearchParams({ section })}` : "";
  if (rawPage === "1") return NextResponse.redirect(new URL(`/video${search}`, request.url), { status: 301 });
  if ((rawPage !== undefined && !/^[1-9]\d{0,4}$/.test(rawPage)) || (section !== null && !/^[a-z0-9-]{1,60}$/.test(section))) return missing(request);
  if (!rawPage && !section) return NextResponse.next();

  const key = `${request.nextUrl.pathname}${search}`;
  let verdict = recall(key);
  if (!verdict) {
    const query = new URLSearchParams({ page: rawPage ?? "1" });
    if (section) query.set("section", section);
    const answer = await platform(`/videos?${query}`, "GET");
    if (!answer || answer.status !== 200) return NextResponse.next();
    const body = (await answer.json().catch(() => null)) as { data?: unknown[] } | null;
    if (!Array.isArray(body?.data)) return NextResponse.next();
    verdict = body.data.length > 0 ? { kind: "page" } : { kind: "missing" };
    remember(key, verdict);
  }

  return verdict.kind === "missing" ? missing(request) : NextResponse.next();
}

/** Whether a currency's or a city's page exists: the platform's own address for it answers 200 or 404 (HEAD). */
async function askPlatform(path: string): Promise<Verdict | null> {
  const answer = await platform(path, "HEAD");
  if (!answer) return null;
  if (answer.status === 404) return { kind: "missing" };

  return answer.status === 200 ? { kind: "page" } : null;
}

async function checkPage(request: NextRequest, key: string, path: string) {
  let verdict = recall(key);
  if (!verdict) {
    const answer = await askPlatform(path);
    if (!answer) return NextResponse.next();
    verdict = answer;
    remember(key, verdict);
  }

  return verdict.kind === "missing" ? missing(request) : NextResponse.next();
}

function checkCurrency(request: NextRequest, code: string) {
  if (!/^[A-Za-z]{3}$/.test(code)) return missing(request);
  if (code !== code.toLowerCase()) return NextResponse.redirect(new URL(`/currencies/${code.toLowerCase()}`, request.url), { status: 301 });

  return checkPage(request, `/currencies/${code}`, `/currencies/${code}/history?days=7`);
}

// The platform's other weather addresses, never a city's.
const notCities = new Set(["widget", "cities"]);

function checkCity(request: NextRequest, slug: string) {
  if (notCities.has(slug)) return missing(request);
  // The address keeps the slug percent-encoded, as the platform's address takes it.
  const segment = encodeURIComponent(decoded(slug));

  return checkPage(request, `/weather/${segment}`, `/weather/${segment}`);
}

/**
 * The site's own folders: never a page, never checked. The matcher's last entry leaves the same folders out (a matcher
 * must be written out as a literal, so it cannot read this list; tests/e2e/proxy-routes.spec.ts keeps them in step).
 */
export const leftAlone = ["_next", "api", "feeds", "sitemaps", "lab", "brand", "og"] as const;

/** What an address is, as this check reads it, before asking the platform anything. */
export type RouteKind = "left-alone" | "indexnow" | "video-library" | "video" | "playlist" | "character" | "currency" | "city" | "service" | "page" | "list" | "section" | "article" | "sub-route" | "not-a-page";

/**
 * The IndexNow key file (/{INDEXNOW_KEY}.txt): search engines read it to trust the platform's IndexNow pings. Its
 * name comes from the environment only; without a key there is no such file.
 */
export function indexNowFile(): string | null {
  const key = process.env.INDEXNOW_KEY?.trim() ?? "";

  return /^[A-Za-z0-9-]{8,128}$/.test(key) ? `${key}.txt` : null;
}

export function routeOf(pathname: string): RouteKind {
  const parts = pathname.split("/").filter(Boolean);
  if (parts.length === 1 && parts[0] === indexNowFile()) return "indexnow";
  if (ownPaths.has(`/${parts.join("/")}`)) return "left-alone";
  // A file (it has an extension) is never a page. Deeper ones are the site's only in its own folders (public/brand,
  // the build's files, the sitemaps); anywhere else one reached a page's route, which streamed a 200 before it found
  // nothing (QA-8: /storage/logs/laravel.log, /vendor/autoload.php). At the root only the site's own files are known.
  if (/\.[A-Za-z0-9]+$/.test(pathname)) {
    const ours = parts.length > 1 ? (leftAlone as readonly string[]).includes(parts[0]) : ownFiles.has(parts[0]);

    return ours ? "left-alone" : "not-a-page";
  }
  if ((leftAlone as readonly string[]).includes(parts[0])) {
    // The folders' contents are theirs; the bare name is no page, but for the lab's own index (development only).
    return parts.length > 1 || parts[0] === "lab" ? "left-alone" : "not-a-page";
  }
  if (currencyPage.test(pathname)) return "currency";
  if (cityPage.test(pathname)) return "city";
  if (servicePage.test(pathname)) return "service";
  if (videoLibrary.test(pathname)) return "video-library";
  if (videoPage.test(pathname)) return "video";
  if (playlistPage.test(pathname)) return "playlist";
  if (characterPage.test(pathname)) return "character";
  if (/^\/(category|tag|author|guest)\//.test(pathname)) return "list";
  if (sectionList.test(pathname)) return "section";
  if (article.test(pathname)) return "article";
  if (subRoutes.has(parts[1])) return "sub-route";
  if (parts.length === 1) {
    if (ownPages.has(parts[0])) return "left-alone";
    return reserved.has(parts[0]) || !onePart.test(pathname) ? "not-a-page" : "page";
  }
  if (parts.length === 0) return "left-alone";

  return "not-a-page";
}

/**
 * The image optimiser fetches a local picture from this server. A backslash or a control character in its address
 * makes one a URL parser reads differently ("/\\host/x.png" is "//host/x.png"): the optimiser then got a redirect from
 * the site and answered a raw 500 (QA-11, finding 13). Refused with 400 before it runs; anything else is its own.
 */
export function badPictureAddress(url: string | null): boolean {
  return url !== null && /[\\\u0000-\u001f\u007f-\u009f]/.test(url);
}

export async function proxy(request: NextRequest) {
  if (request.nextUrl.pathname === "/_next/image") {
    return badPictureAddress(request.nextUrl.searchParams.get("url"))
      ? new NextResponse("Bad picture address", { status: 400, headers: { "Content-Type": "text/plain; charset=utf-8", "Cache-Control": "no-store" } })
      : NextResponse.next();
  }
  // A mail program's one-click unsubscribe (RFC 8058) posts to the link in the newsletter itself; the page cannot take
  // a POST, its route can.
  if (request.method === "POST" && request.nextUrl.pathname === "/newsletter/unsubscribe") {
    return NextResponse.rewrite(new URL(`/api/newsletter/one-click${request.nextUrl.search}`, request.url));
  }
  if ((request.method !== "GET" && request.method !== "HEAD") || request.headers.has("rsc")) return NextResponse.next();
  const pathname = request.nextUrl.pathname;
  switch (routeOf(pathname)) {
    case "left-alone":
    case "sub-route":
      return NextResponse.next();
    case "indexnow":
      return NextResponse.rewrite(new URL("/api/indexnow", request.url));
    case "currency":
      return checkCurrency(request, currencyPage.exec(pathname)![1]);
    case "city":
      return checkCity(request, cityPage.exec(pathname)![1]);
    case "service": {
      const segment = encodeURIComponent(decoded(servicePage.exec(pathname)![1]));
      return checkPage(request, `/services/${segment}`, `/services/${segment}`);
    }
    case "video-library":
      return checkVideoLibrary(request, videoLibrary.exec(pathname)!);
    case "video":
      return checkPage(request, pathname, `/videos/${videoPage.exec(pathname)![1]}`);
    case "playlist": {
      const segment = encodeURIComponent(decoded(playlistPage.exec(pathname)![1]));
      return checkPage(request, `/video/playlists/${segment}`, `/playlists/${segment}`);
    }
    case "character": {
      const segment = encodeURIComponent(decoded(characterPage.exec(pathname)![1]));
      return checkPage(request, `/awareness/characters/${segment}`, `/characters/${segment}`);
    }
    case "page": {
      const segment = encodeURIComponent(decoded(onePart.exec(pathname)![1]));
      return checkPage(request, `/${segment}`, `/pages/${segment}`);
    }
    case "list":
      return checkList(request, pathname);
    case "section":
      return checkSection(request, sectionList.exec(pathname)!);
    case "not-a-page":
      return missing(request);
  }
  const match = article.exec(pathname)!;

  let verdict = recall(pathname);
  if (!verdict) {
    const answer = await ask(match[2], match[3]);
    if (!answer) return NextResponse.next();
    // A post's own address is the page; any other address of it is a move.
    verdict = answer.kind === "moved" && decoded(answer.to) === decoded(pathname) ? { kind: "page" } : answer;
    remember(pathname, verdict);
  }

  if (verdict.kind === "missing") return missing(request);
  if (verdict.kind === "moved") {
    return NextResponse.redirect(new URL(verdict.to, request.url), { status: 301, headers: { "Cache-Control": "public, max-age=300" } });
  }

  return NextResponse.next();
}

/**
 * What the platform knows of an address it has nothing at (/redirects/lookup, decision 23): a move made by hand or
 * left by a renamed page or service (301 or 302), gone for good (410: a 404 here, as for posts), or nothing (404).
 */
async function lookup(pathname: string): Promise<Verdict | null> {
  const path = decoded(pathname).slice(0, 500);
  const answer = await platform(`/redirects/lookup?path=${encodeURIComponent(path)}`, "GET");
  if (!answer) return null;
  if (answer.status === 404 || answer.status === 410) return { kind: "missing" };
  if (answer.status !== 301 && answer.status !== 302) return null;
  const body = (await answer.json().catch(() => null)) as { to?: unknown } | null;
  // A path of this site, or a web address (lib/redirect-target.ts): anything else is not followed.
  const to = redirectTarget(typeof body?.to === "string" ? body.to : answer.headers.get("location"));

  return to ? { kind: "moved", to, status: answer.status } : null;
}

/** An address with nothing at it: a known move (redirect), or the not-found page. The answer is kept like the others. */
async function missing(request: NextRequest) {
  const key = `lookup:${request.nextUrl.pathname}`;
  let verdict = recall(key);
  if (!verdict) {
    const answer = await lookup(request.nextUrl.pathname);
    if (!answer) return notFound(request);
    verdict = answer;
    remember(key, verdict);
  }
  if (verdict.kind === "moved") return NextResponse.redirect(new URL(verdict.to, request.url), { status: verdict.status ?? 301 });

  return notFound(request);
}

/** The site's own not-found page, with its frame and the font's Link header, answering 404 (app/errors/not-found/page.tsx). */
function notFound(request: NextRequest) {
  return NextResponse.rewrite(new URL(notFoundPage, request.url), { status: 404 });
}
