<?php

namespace Tests\Feature;

use Illuminate\Foundation\Testing\RefreshDatabase;
use Tests\TestCase;

class AppVersionTest extends TestCase
{
    use RefreshDatabase;

    public function test_logged_in_user_gets_the_image_version_and_commit(): void
    {
        config(['app.version' => 'v1.2.3', 'app.commit' => 'abc1234def']);

        foreach (['admin', 'reseller', 'seller'] as $role) {
            $this->actingAs($this->makeUser($role), 'sanctum')
                ->getJson('/api/app-version')
                ->assertOk()
                ->assertExactJson(['version' => 'v1.2.3', 'commit' => 'abc1234def']);
        }
    }

    public function test_version_defaults_to_dev_when_the_image_carries_none(): void
    {
        config(['app.version' => null, 'app.commit' => null]);

        $this->actingAs($this->makeUser('admin'), 'sanctum')
            ->getJson('/api/app-version')
            ->assertOk()
            ->assertExactJson(['version' => 'dev', 'commit' => '']);
    }

    public function test_version_is_not_public(): void
    {
        $this->getJson('/api/app-version')->assertUnauthorized();
    }
}
