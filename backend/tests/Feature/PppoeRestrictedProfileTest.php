<?php

namespace Tests\Feature;

use App\Models\InternetPlan;
use App\Models\PppoeCustomer;
use App\Models\User;
use App\Services\PppoeRadiusService;
use App\Services\Radius\CoaService;
use Illuminate\Foundation\Testing\RefreshDatabase;
use Illuminate\Support\Facades\Artisan;
use Illuminate\Support\Facades\DB;
use Tests\TestCase;

/**
 * Walled garden: which RADIUS rows each PPPoE status gets, and that every
 * path that rebuilds rows (recharge, edit, backfill) respects that policy.
 */
class PppoeRestrictedProfileTest extends TestCase
{
    use RefreshDatabase;

    private User $admin;
    private InternetPlan $plan;

    protected function setUp(): void
    {
        parent::setUp();

        // No real CoA traffic from tests.
        $coa = \Mockery::mock(CoaService::class);
        $coa->shouldReceive('disconnectUsername')->andReturn([]);
        $this->app->instance(CoaService::class, $coa);

        $this->seed();

        $this->admin = $this->makeUser('admin', ['wallet_balance' => 100000]);
        $this->plan = InternetPlan::create([
            'name' => '50M Plan',
            'type' => 'pppoe',
            'plan_type' => 'unlimited',
            'package_type' => 'wallet',
            'bandwidth' => '50M/50M',
            'validity_days' => 30,
            'selling_price' => 1500,
            'base_price' => 0,
            'status' => 'active',
            'created_by' => $this->admin->id,
        ]);
    }

    private function customer(string $username, string $status, array $attrs = []): PppoeCustomer
    {
        return PppoeCustomer::create(array_merge([
            'username' => $username,
            'password' => "{$username}-pw",
            'full_name' => ucfirst($username),
            'plan_id' => $this->plan->id,
            'owner_id' => $this->admin->id,
            'status' => $status,
            'expires_at' => $status === 'active' ? now()->addDays(10) : now()->subDays(3),
        ], $attrs));
    }

    /** @return array<string, string> attribute => value */
    private function attrs(array $rows): array
    {
        return collect($rows)->pluck('value', 'attribute')->all();
    }

    public function test_active_customer_gets_full_rows(): void
    {
        $rows = app(PppoeRadiusService::class)->rows($this->customer('alice', 'active'));

        $this->assertSame('alice-pw', $this->attrs($rows['check'])['Cleartext-Password']);
        $reply = $this->attrs($rows['reply']);
        $this->assertSame('50M/50M', $reply['Mikrotik-Rate-Limit']);
        $this->assertArrayNotHasKey('Mikrotik-Group', $reply);
        $this->assertArrayNotHasKey('Session-Timeout', $reply);
    }

    public function test_expired_customer_gets_restricted_rows_by_default(): void
    {
        $rows = app(PppoeRadiusService::class)->rows($this->customer('bob', 'expired'));

        $check = $this->attrs($rows['check']);
        $this->assertSame('bob-pw', $check['Cleartext-Password'], 'wrong passwords must still be rejected');
        $this->assertSame('1', $check['Simultaneous-Use']);

        $reply = $this->attrs($rows['reply']);
        $this->assertSame('PPPOE-EXPIRED-PROFILE', $reply['Mikrotik-Group']);
        $this->assertSame('3600', $reply['Session-Timeout']);
        $this->assertSame((string) PppoeRadiusService::ACCT_INTERIM_INTERVAL, $reply['Acct-Interim-Interval']);
        // A RADIUS rate limit would override the restricted profile's own.
        $this->assertArrayNotHasKey('Mikrotik-Rate-Limit', $reply);
    }

    public function test_profile_name_and_timeout_come_from_config(): void
    {
        config([
            'services.pppoe.restricted_profile' => 'WALLED',
            'services.pppoe.restricted_session_timeout' => 900,
        ]);

        $reply = $this->attrs(app(PppoeRadiusService::class)->rows($this->customer('carol', 'expired'))['reply']);

        $this->assertSame('WALLED', $reply['Mikrotik-Group']);
        $this->assertSame('900', $reply['Session-Timeout']);
    }

    public function test_unrestricted_non_active_statuses_get_no_rows(): void
    {
        $radius = app(PppoeRadiusService::class);

        foreach (['pending', 'suspended', 'terminated'] as $status) {
            $rows = $radius->rows($this->customer("u_{$status}", $status));
            $this->assertSame(['check' => [], 'reply' => []], $rows, "{$status} must get no rows");
        }

        config(['services.pppoe.restricted_statuses' => []]);
        $this->assertSame(['check' => [], 'reply' => []], $radius->rows($this->customer('dave', 'expired')));
    }

    public function test_pending_and_terminated_are_never_restricted_even_if_configured(): void
    {
        config(['services.pppoe.restricted_statuses' => ['expired', 'suspended', 'pending', 'terminated', 'active']]);
        $radius = app(PppoeRadiusService::class);

        $this->assertTrue($radius->isRestricted('suspended'));
        $this->assertFalse($radius->isRestricted('pending'));
        $this->assertFalse($radius->isRestricted('terminated'));
        $this->assertFalse($radius->isRestricted('active'));

        $this->assertSame([], $radius->rows($this->customer('erin', 'terminated'))['check']);
        $this->assertSame(
            '50M/50M',
            $this->attrs($radius->rows($this->customer('frank', 'active'))['reply'])['Mikrotik-Rate-Limit'],
        );
    }

    public function test_suspend_uses_restricted_profile_when_configured(): void
    {
        config(['services.pppoe.restricted_statuses' => ['expired', 'suspended']]);
        $customer = $this->customer('gina', 'active');

        $this->actingAs($this->admin, 'sanctum')
            ->patchJson("/api/pppoe/customers/{$customer->id}/suspend")
            ->assertOk();

        $this->assertDatabaseHas('radcheck', ['username' => 'gina', 'attribute' => 'Cleartext-Password']);
        $this->assertDatabaseHas('radreply', ['username' => 'gina', 'attribute' => 'Mikrotik-Group']);
        $this->assertDatabaseMissing('radreply', ['username' => 'gina', 'attribute' => 'Mikrotik-Rate-Limit']);
    }

    public function test_recharging_an_expired_customer_restores_full_rows(): void
    {
        $customer = $this->customer('hari', 'expired');
        $this->app->make(\App\Services\PppoeCustomerService::class)->rebuildRadiusRows($customer);
        $this->assertDatabaseHas('radreply', ['username' => 'hari', 'attribute' => 'Mikrotik-Group']);

        $this->actingAs($this->admin, 'sanctum')
            ->postJson("/api/pppoe/customers/{$customer->id}/recharge", [
                'plan_id' => $this->plan->id,
                'periods' => 1,
                'payment_method' => 'wallet',
            ])
            ->assertStatus(201);

        $this->assertSame('active', $customer->fresh()->status);
        $this->assertDatabaseHas('radreply', [
            'username' => 'hari', 'attribute' => 'Mikrotik-Rate-Limit', 'value' => '50M/50M',
        ]);
        $this->assertDatabaseMissing('radreply', ['username' => 'hari', 'attribute' => 'Mikrotik-Group']);
        $this->assertDatabaseMissing('radreply', ['username' => 'hari', 'attribute' => 'Session-Timeout']);
    }

    public function test_editing_an_expired_customer_does_not_grant_full_access(): void
    {
        // Regression: update() rebuilds rows for any non-pending/terminated
        // customer, which used to hand expired and suspended customers full
        // access whenever an admin edited their profile.
        $customer = $this->customer('ishan', 'expired');

        $this->actingAs($this->admin, 'sanctum')
            ->putJson("/api/pppoe/customers/{$customer->id}", ['full_name' => 'Ishan Renamed'])
            ->assertOk();

        $this->assertDatabaseHas('radreply', ['username' => 'ishan', 'attribute' => 'Mikrotik-Group']);
        $this->assertDatabaseMissing('radreply', ['username' => 'ishan', 'attribute' => 'Mikrotik-Rate-Limit']);
    }

    public function test_backfill_command_rebuilds_only_restricted_customers(): void
    {
        $this->customer('jaya', 'expired');
        $this->customer('kiran', 'suspended');
        $this->customer('laxmi', 'terminated');
        $this->customer('manoj', 'active');

        Artisan::call('pppoe:rebuild-restricted', ['--dry-run' => true]);
        $this->assertStringContainsString('1 subscriber(s)', Artisan::output());
        $this->assertSame(0, DB::table('radcheck')->count(), 'dry run must not write');

        Artisan::call('pppoe:rebuild-restricted');

        $this->assertDatabaseHas('radreply', ['username' => 'jaya', 'attribute' => 'Mikrotik-Group']);
        foreach (['kiran', 'laxmi', 'manoj'] as $untouched) {
            $this->assertDatabaseMissing('radcheck', ['username' => $untouched]);
        }
    }
}
