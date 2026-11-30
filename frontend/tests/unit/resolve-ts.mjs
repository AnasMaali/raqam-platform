// The site's sources import each other without an extension (Next.js resolves them); for node --test, a relative import
// with no extension is tried as a .ts file, and one of Next.js's entry points as its .js file.
import { registerHooks } from "node:module";

registerHooks({
  resolve(specifier, context, nextResolve) {
    if (/^\.\.?\//.test(specifier) && !/\.[cm]?[jt]sx?$/.test(specifier)) {
      try {
        return nextResolve(`${specifier}.ts`, context);
      } catch {
        // not a .ts file: resolve it as written
      }
    }
    // Next.js's own entry points (next/cache, next/server) have no exports map: Node finds them only by their file.
    if (/^next\/[a-z-]+$/.test(specifier)) {
      try {
        return nextResolve(`${specifier}.js`, context);
      } catch {
        // not one of them: resolve it as written
      }
    }
    return nextResolve(specifier, context);
  },
});
