<?php

namespace Tests\Feature;

use App\Models\BrandingSetting;
use App\Models\InternetPlan;
use App\Models\PppoeCustomer;
use App\Models\User;
use Illuminate\Foundation\Testing\RefreshDatabase;
use Illuminate\Support\Facades\DB;
use Tests\TestCase;

class ExpiredPortalTest extends TestCase
{
    use RefreshDatabase;

    private const URL = '/api/portal/expired';
    private const SECRET = 'test-portal-secret';
    private const NAS = '182.93.80.178';

    private PppoeCustomer $customer;

    protected function setUp(): void
    {
        parent::setUp();
        $this->seed();

        config([
            'services.portal.secret' => self::SECRET,
            'services.portal.trusted_peers' => [self::NAS],
            'services.portal.client_cidrs' => ['10.100.32.0/21'],
        ]);

        // id is not fillable, and auto-increment survives the per-test
        // rollback: force row 1, the one the app reads.
        BrandingSetting::query()->delete();
        (new BrandingSetting)->forceFill([
            'id' => 1,
            'property_name' => 'Golden Net',
            'primary_color' => '#123456',
            'support_phone' => '+9779800000000',
        ])->save();

        $admin = $this->makeUser('admin');
        $reseller = $this->makeUser('reseller', ['parent_id' => $admin->id, 'name' => 'Halesi Agent', 'phone' => '9811111111']);
        $plan = InternetPlan::create([
            'name' => 'Fiber 50M',
            'type' => 'pppoe',
            'plan_type' => 'unlimited',
            'package_type' => 'wallet',
            'bandwidth' => '50M/50M',
            'validity_days' => 30,
            'selling_price' => 1499.99,
            'status' => 'active',
            'created_by' => $admin->id,
        ]);

        $this->customer = PppoeCustomer::create([
            'username' => 'shekhar109134',
            'password' => 'pw',
            'full_name' => 'Shekhar Test',
            'customer_code' => '109134',
            'plan_id' => $plan->id,
            'owner_id' => $reseller->id,
            'reseller_id' => $reseller->id,
            'status' => 'expired',
            'expires_at' => now()->subDays(2),
        ]);

        $this->openSession('shekhar109134', '10.100.32.15');
    }

    private function openSession(string $username, string $ip): void
    {
        DB::table('radacct')->insert([
            'acctsessionid' => uniqid('s', true),
            'acctuniqueid' => uniqid('u', true),
            'username' => $username,
            'nasipaddress' => self::NAS,
            'acctstarttime' => now()->subMinutes(3),
            'acctupdatetime' => now()->subMinute(),
            'acctinterval' => 300,
            'framedipaddress' => $ip,
        ]);
    }

    private function viaPortal(string $xff, array $override = []): \Illuminate\Testing\TestResponse
    {
        return $this->get(self::URL, array_merge([
            'X-Portal-Secret' => self::SECRET,
            'X-Portal-Peer' => self::NAS,
            'X-Portal-XFF' => $xff,
        ], $override));
    }

    public function test_identified_expired_customer_sees_their_details(): void
    {
        $res = $this->viaPortal('10.100.32.15')->assertOk();

        $res->assertSee('Dear Valued Customer,')
            ->assertSee('temporarily suspended because of an unpaid balance')
            ->assertSee('Please clear your dues')
            ->assertSee('109134')
            ->assertSee('shekhar109134')
            ->assertSee('Fiber 50M')
            ->assertSee('NRs. 1,499.99')
            ->assertSee('Golden Net');

        // No contact numbers or reseller names on the page.
        $res->assertDontSee('Halesi Agent')
            ->assertDontSee('9811111111')
            ->assertDontSee('+9779800000000')
            ->assertDontSee('tel:', false);

        $this->assertStringContainsString('no-store', $res->headers->get('Cache-Control'));
    }

    public function test_contract_price_overrides_plan_price(): void
    {
        $this->customer->update(['contract_price' => 999]);

        $this->viaPortal('10.100.32.15')->assertSee('NRs. 999.00');
    }

    public function test_only_the_last_forwarded_for_entry_is_used(): void
    {
        // A client-supplied XFF in front of the NAS's own entry is ignored...
        $this->viaPortal('10.100.32.15, 10.100.32.99')->assertDontSee('shekhar109134');
        // ...and the NAS-appended last entry is what counts.
        $this->viaPortal('1.2.3.4, 10.100.32.15')->assertSee('shekhar109134');
    }

    public function test_generic_page_without_the_portal_secret(): void
    {
        $this->viaPortal('10.100.32.15', ['X-Portal-Secret' => 'wrong'])
            ->assertOk()->assertSee('Dear Valued Customer,')->assertDontSee('shekhar109134');

        $this->get(self::URL, ['X-Portal-Peer' => self::NAS, 'X-Portal-XFF' => '10.100.32.15'])
            ->assertOk()->assertDontSee('shekhar109134');
    }

    public function test_generic_page_when_secret_is_not_configured(): void
    {
        config(['services.portal.secret' => '']);

        $this->viaPortal('10.100.32.15', ['X-Portal-Secret' => ''])->assertDontSee('shekhar109134');
    }

    public function test_generic_page_from_an_untrusted_peer(): void
    {
        $this->viaPortal('10.100.32.15', ['X-Portal-Peer' => '8.8.8.8'])
            ->assertOk()->assertDontSee('shekhar109134');
    }

    public function test_generic_page_for_address_outside_restricted_range(): void
    {
        $this->openSession('paying_user', '10.100.5.5');

        $this->viaPortal('10.100.5.5')->assertOk()->assertDontSee('paying_user');
    }

    public function test_generic_page_when_no_live_session_has_the_address(): void
    {
        $this->viaPortal('10.100.33.1')->assertOk()
            ->assertSee('Please clear your dues')->assertDontSee('Amount due');
    }

    public function test_stale_session_on_the_same_address_is_ignored(): void
    {
        DB::table('radacct')->where('username', 'shekhar109134')->update([
            'acctupdatetime' => now()->subDays(2),
            'acctstarttime' => now()->subDays(3),
        ]);

        $this->viaPortal('10.100.32.15')->assertDontSee('shekhar109134');
    }

    public function test_customer_who_already_paid_sees_no_amount_due(): void
    {
        $this->customer->update(['status' => 'active', 'expires_at' => now()->addDays(30)]);

        $this->viaPortal('10.100.32.15')
            ->assertOk()
            ->assertSee('Dear Valued Customer,')
            ->assertDontSee('Amount due')
            ->assertDontSee('shekhar109134');
    }

    public function test_portal_company_name_overrides_branding(): void
    {
        config(['services.portal.company_name' => 'Golden Hub']);

        $this->viaPortal('10.100.32.15')->assertSee('Golden Hub')->assertDontSee('Golden Net');
    }

    public function test_logo_is_hidden_unless_enabled(): void
    {
        BrandingSetting::where('id', 1)->update(['logo_url' => 'data:image/png;base64,iVBORw0KGgo=']);

        $this->viaPortal('10.100.32.15')->assertDontSee('<img', false);
    }

    public function test_only_an_inline_raster_logo_is_embedded(): void
    {
        config(['services.portal.show_logo' => true]);
        $png = 'data:image/png;base64,iVBORw0KGgo=';
        BrandingSetting::where('id', 1)->update(['logo_url' => $png]);
        $this->viaPortal('10.100.32.15')->assertSee('src="'.$png.'"', false);

        // An SVG data URI can carry script; an external URL cannot load in the walled garden.
        foreach (['data:image/svg+xml;base64,PHN2Zz4=', '/storage/branding/logo.png'] as $logo) {
            BrandingSetting::where('id', 1)->update(['logo_url' => $logo]);
            $this->viaPortal('10.100.32.15')->assertDontSee('<img', false);
        }
    }

    public function test_admin_controlled_colour_cannot_inject_css(): void
    {
        BrandingSetting::where('id', 1)->update(['primary_color' => 'red;}</style><script>alert(1)</script>']);

        $this->viaPortal('10.100.32.15')
            ->assertSee('Golden Net')   // proves the branding row was read
            ->assertDontSee('<script>alert(1)</script>', false)
            ->assertSee('--brand: #c62828', false);
    }
}
