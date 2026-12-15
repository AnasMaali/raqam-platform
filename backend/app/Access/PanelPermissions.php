<?php

namespace App\Access;

use App\Filament\Pages\ChangePassword;
use App\Filament\Pages\Dashboard;
use App\Filament\Pages\GeneralSettings;
use App\Filament\Pages\HomeLayoutEditor;
use App\Filament\Pages\MenuEditor;
use App\Filament\Pages\SearchStatistics;
use App\Filament\Pages\Statistics;
use App\Filament\Resources\AdCampaigns\AdCampaignResource;
use App\Filament\Resources\AdminNotifications\AdminNotificationResource;
use App\Filament\Resources\AdPlacements\AdPlacementResource;
use App\Filament\Resources\Advertisers\AdvertiserResource;
use App\Filament\Resources\AuditLogs\AuditLogResource;
use App\Filament\Resources\Authors\AuthorResource;
use App\Filament\Resources\BotEntries\BotEntryResource;
use App\Filament\Resources\BotQuestions\BotQuestionResource;
use App\Filament\Resources\BotQuickReplies\BotQuickReplyResource;
use App\Filament\Resources\Categories\CategoryResource;
use App\Filament\Resources\Characters\CharacterResource;
use App\Filament\Resources\Cities\CityResource;
use App\Filament\Resources\ContactMessages\ContactMessageResource;
use App\Filament\Resources\Currencies\CurrencyResource;
use App\Filament\Resources\EmailLogs\EmailLogResource;
use App\Filament\Resources\EmailTemplates\EmailTemplateResource;
use App\Filament\Resources\Eras\EraResource;
use App\Filament\Resources\Faqs\FaqResource;
use App\Filament\Resources\FeatureFlags\FeatureFlagResource;
use App\Filament\Resources\Guests\GuestResource;
use App\Filament\Resources\LoginAttempts\LoginAttemptResource;
use App\Filament\Resources\MediaAssets\MediaAssetResource;
use App\Filament\Resources\NewsletterIssues\NewsletterIssueResource;
use App\Filament\Resources\NotFoundPaths\NotFoundPathResource;
use App\Filament\Resources\Organizations\OrganizationResource;
use App\Filament\Resources\Pages\PageResource;
use App\Filament\Resources\Playlists\PlaylistResource;
use App\Filament\Resources\Posts\PostResource;
use App\Filament\Resources\Redirects\RedirectResource;
use App\Filament\Resources\Sections\SectionResource;
use App\Filament\Resources\Sectors\SectorResource;
use App\Filament\Resources\Services\ServiceResource;
use App\Filament\Resources\Subscribers\SubscriberResource;
use App\Filament\Resources\Synonyms\SynonymGroupResource;
use App\Filament\Resources\Tags\TagResource;
use App\Filament\Resources\Videos\VideoResource;
use Illuminate\Support\Facades\Gate;

/**
 * The permission each screen of the panel needs (decision 2.7): a resource covers all its pages and their actions, a
 * page itself. Null is a screen of whoever may enter the panel (the home, the own password, the own alerts). The admin
 * holds every permission, so in V1, with `multi_admin` off, nothing changes; once roles are in use, a role sees and
 * opens only its own screens. A screen missing here is closed to everyone, and PanelPermissionMatrixTest fails.
 */
final class PanelPermissions
{
    public const SCREENS = [
        Dashboard::class => null,
        ChangePassword::class => null,
        AdminNotificationResource::class => null,

        PostResource::class => 'posts.manage',
        PageResource::class => 'posts.manage',
        HomeLayoutEditor::class => 'posts.manage',

        MediaAssetResource::class => 'media.manage',

        CategoryResource::class => 'taxonomy.manage',
        TagResource::class => 'taxonomy.manage',
        AuthorResource::class => 'taxonomy.manage',
        GuestResource::class => 'taxonomy.manage',
        SectionResource::class => 'taxonomy.manage',
        EraResource::class => 'taxonomy.manage',
        CharacterResource::class => 'taxonomy.manage',
        OrganizationResource::class => 'taxonomy.manage',
        SectorResource::class => 'taxonomy.manage',

        VideoResource::class => 'videos.manage',
        PlaylistResource::class => 'videos.manage',

        CurrencyResource::class => 'markets.manage',
        CityResource::class => 'markets.manage',

        AdCampaignResource::class => 'ads.manage',
        AdPlacementResource::class => 'ads.manage',
        AdvertiserResource::class => 'ads.manage',

        ServiceResource::class => 'services.manage',

        ContactMessageResource::class => 'messages.manage',
        SubscriberResource::class => 'messages.manage',
        NewsletterIssueResource::class => 'messages.manage',
        BotEntryResource::class => 'messages.manage',
        BotQuestionResource::class => 'messages.manage',
        BotQuickReplyResource::class => 'messages.manage',
        FaqResource::class => 'messages.manage',

        Statistics::class => 'stats.view',
        SearchStatistics::class => 'stats.view',

        AuditLogResource::class => 'audit.view',
        LoginAttemptResource::class => 'audit.view',

        GeneralSettings::class => 'settings.manage',
        FeatureFlagResource::class => 'settings.manage',
        EmailTemplateResource::class => 'settings.manage',
        EmailLogResource::class => 'settings.manage',
        MenuEditor::class => 'settings.manage',
        RedirectResource::class => 'settings.manage',
        NotFoundPathResource::class => 'settings.manage',
        SynonymGroupResource::class => 'settings.manage',
    ];

    /** Whether the signed-in account may open this screen (a resource or a page class). */
    public static function allows(string $screen): bool
    {
        if (! array_key_exists($screen, self::SCREENS)) {
            return false;
        }
        $permission = self::SCREENS[$screen];

        return $permission === null || Gate::allows($permission);
    }
}
