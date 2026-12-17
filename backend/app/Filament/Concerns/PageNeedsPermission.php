<?php

namespace App\Filament\Concerns;

use App\Access\PanelPermissions;

/**
 * A page of the panel: it opens, answers its calls and shows in the menu only for whoever holds the permission
 * App\Access\PanelPermissions names for it.
 */
trait PageNeedsPermission
{
    /** Before the page's own mount reads or writes anything, and again on every call it gets afterwards. */
    public function bootPageNeedsPermission(): void
    {
        abort_unless(PanelPermissions::allows(static::class), 403);
    }

    public static function canAccess(): bool
    {
        return PanelPermissions::allows(static::class) && parent::canAccess();
    }
}
