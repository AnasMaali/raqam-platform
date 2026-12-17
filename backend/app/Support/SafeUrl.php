<?php

namespace App\Support;

/**
 * Addresses an admin may type where visitors will be sent (menu links, redirects): a path on this site, or a web
 * address. Never a script, never "//host" or "/\host" (which browsers treat as another site), and no space, backslash
 * or control character anywhere: a browser drops a tab or a line break ("/<TAB>/host" is "//host") and reads a
 * backslash as a slash. The database refuses the same in a redirect's target (redirects_to_path_check).
 */
final class SafeUrl
{
    public const PATTERN = '~^(/(?![/\\\\])[^\s\\\\\p{Cc}]*|https?://[^\s/\\\\\p{Cc}][^\s\\\\\p{Cc}]*)$~u';

    public static function isSafe(?string $url): bool
    {
        return $url !== null && strlen($url) <= 500 && preg_match(self::PATTERN, $url) === 1;
    }

    /** A path of this site (starts with a single slash). */
    public static function isPath(?string $url): bool
    {
        return self::isSafe($url) && str_starts_with((string) $url, '/');
    }
}
