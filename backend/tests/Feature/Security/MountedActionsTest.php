<?php

use App\Content\PostSaver;
use App\Filament\Resources\MediaAssets\Pages\EditMediaAsset;
use App\Filament\Resources\MediaAssets\Pages\ListMediaAssets;
use App\Filament\Resources\Posts\Pages\EditPost;
use App\Media\MediaTrash;
use App\Media\MediaUploader;
use App\Models\MediaAsset;
use App\Models\Post;
use App\Models\User;
use Filament\Actions\Testing\TestAction;
use Filament\Facades\Filament;
use Illuminate\Foundation\Testing\RefreshDatabase;
use Illuminate\Support\Facades\Storage;
use Livewire\Livewire;

/*
 * Filament's advisory GHSA-qvqf-qc49-v7f8 ("Mounted action authorization can be bypassed", fixed in 4.17.1): an action
 * could still run when its own context no longer allowed it: hidden for its record, inside a hidden part of a form,
 * owned by a hidden table column, under a disabled or unauthorized parent action, or confirmed after its record
 * changed. The panel has no column actions, no per-action authorization and no nested actions; these tests hold the
 * rule on the paths it does have, sent the way a forged request sends them (Livewire's own calls, past the testing
 * helpers that check visibility first). They pass on 4.15.2 as well: on these paths Filament already refused, and
 * MediaTrash refuses on its own too. They guard the rule from now on; they do not show that the panel was exposed.
 */

uses(RefreshDatabase::class);

beforeEach(function () {
    Filament::setCurrentPanel('admin');
    Storage::fake('media_local_public');
    Storage::fake('media_local_private');
    $this->actingAs(User::factory()->staff()->create());
});

function mountedActionAsset(): MediaAsset
{
    return app(MediaUploader::class)->store(uploadFile(imageBytes(300, 200)), 'p.jpg', ['alt_text' => 'وصف'], null)->asset;
}

function expectMediaKept(MediaAsset $asset): void
{
    $fresh = MediaAsset::withTrashed()->find($asset->id);
    expect($fresh)->not->toBeNull()
        ->and(Storage::disk('media_local_public')->exists($asset->path))->toBeTrue();
}

test('deleting for good, called directly from the list on a file that is not in the trash, does not run', function () {
    $asset = mountedActionAsset();

    // What a forged request sends: Livewire's own method calls, past the testing helpers that check visibility first.
    Livewire::test(ListMediaAssets::class)
        ->call('mountAction', 'purge', [], ['table' => true, 'recordKey' => (string) $asset->id])
        ->call('callMountedAction');

    expectMediaKept($asset);
    expect($asset->fresh()->trashed())->toBeFalse();
});

test('deleting for good, called directly on the edit screen of a file that is not in the trash, does not run', function () {
    $asset = mountedActionAsset();

    Livewire::test(EditMediaAsset::class, ['record' => $asset->id])->call('mountAction', 'purge')->call('callMountedAction');

    expectMediaKept($asset);
});

test('a confirmation opened while the file was in the trash, confirmed after it was restored, does not delete it', function () {
    $asset = mountedActionAsset();
    app(MediaTrash::class)->trash($asset);

    $list = Livewire::test(ListMediaAssets::class)->filterTable('trashed', true)
        ->mountAction(TestAction::make('purge')->table(MediaAsset::onlyTrashed()->find($asset->id)));
    // Meanwhile, another admin restores it.
    app(MediaTrash::class)->restore(MediaAsset::onlyTrashed()->find($asset->id));

    $list->callMountedAction();

    expectMediaKept($asset);
    expect($asset->fresh()->trashed())->toBeFalse();
});

test('the same on the edit screen: opened while in the trash, confirmed after the restore, nothing is deleted', function () {
    $asset = mountedActionAsset();
    app(MediaTrash::class)->trash($asset);

    $edit = Livewire::test(EditMediaAsset::class, ['record' => $asset->id])->mountAction('purge');
    app(MediaTrash::class)->restore(MediaAsset::onlyTrashed()->find($asset->id));

    $edit->callMountedAction();

    expectMediaKept($asset);
});

test('and while it stays in the trash, the same confirmation does delete it (the action itself works)', function () {
    $asset = mountedActionAsset();
    app(MediaTrash::class)->trash($asset);

    Livewire::test(ListMediaAssets::class)->filterTable('trashed', true)
        ->mountAction(TestAction::make('purge')->table(MediaAsset::onlyTrashed()->find($asset->id)))
        ->callMountedAction();

    expect(MediaAsset::withTrashed()->find($asset->id))->toBeNull()
        ->and(Storage::disk('media_local_public')->exists($asset->path))->toBeFalse();
});

// ---- an action inside a part of the form that is hidden ------------------------------------------------------
// The guests of an item are asked only for a podcast episode or a round table; on any other item their section is
// hidden. The list's own "add" action, sent directly for a news item, must change nothing.

function mountedActionPost(string $kind): Post
{
    ensurePostKinds();

    return app(PostSaver::class)->create($kind, 'مادة', auth()->id());
}

test('adding a guest, sent directly for a news item whose guests section is hidden, adds nothing', function () {
    $page = Livewire::test(EditPost::class, ['record' => mountedActionPost('news')->id]);
    $before = $page->get('data.guests');

    $page->call('mountAction', 'add', [], ['schemaComponent' => 'form.guests'])->call('callMountedAction');

    expect($page->get('data.guests'))->toBe($before);
});

test('on an episode, where the section is shown, the same action adds a guest row (the action itself works)', function () {
    $page = Livewire::test(EditPost::class, ['record' => mountedActionPost('episode')->id]);
    $before = count($page->get('data.guests') ?? []);

    $page->call('mountAction', 'add', [], ['schemaComponent' => 'form.guests'])->call('callMountedAction');

    expect(count($page->get('data.guests') ?? []))->toBe($before + 1);
});
