<?php

namespace App\Filament\Concerns;

use App\Access\PanelPermissions;
use Illuminate\Auth\Access\Response;
use Illuminate\Database\Eloquent\Model;

/**
 * A resource of the panel: its list, its record pages, their actions and its place in the menu and the quick search are
 * for whoever holds the permission App\Access\PanelPermissions names for it. Every authorization of a resource passes
 * here (seeing the list, opening, creating, editing, deleting a record), and each record page asks it before it fills.
 */
trait ResourceNeedsPermission
{
    public static function getAuthorizationResponse(string $action, ?Model $record = null): Response
    {
        return PanelPermissions::allows(static::class) ? parent::getAuthorizationResponse($action, $record) : Response::deny();
    }
}
