<?php

namespace Tests\Feature;

use App\Models\SystemPermission;
use App\Models\User;
use App\Services\Totp;
use Illuminate\Foundation\Testing\RefreshDatabase;
use Illuminate\Support\Facades\DB;
use Illuminate\Support\Facades\RateLimiter;
use Tests\TestCase;

class HighAvailabilityTest extends TestCase
{
    use RefreshDatabase;

    private string $dir;
    private string $secret;

    protected function setUp(): void
    {
        parent::setUp();
        $this->dir = sys_get_temp_dir().'/ha-api-test-'.bin2hex(random_bytes(4));
        mkdir($this->dir);
        mkdir($this->dir.'/requests');
        config(['services.golden_ha.dir' => $this->dir]);

        // golden_ha lives only on the VPS; tests use an in-memory stand-in.
        config(['database.connections.golden_ha' => ['driver' => 'sqlite', 'database' => ':memory:', 'prefix' => '']]);
        DB::purge('golden_ha');
        DB::connection('golden_ha')->statement('CREATE TABLE orphans (name TEXT PRIMARY KEY, content TEXT, reviewed_by TEXT NULL, reviewed_at TEXT NULL)');
        DB::connection('golden_ha')->table('orphans')->insert(['name' => 'orphaned-20261221-0305.sql', 'content' => "INSERT INTO t VALUES (1);\n"]);

        RateLimiter::clear('ha-request');
        $this->seed();
        $this->secret = Totp::generateSecret();
    }

    protected function tearDown(): void
    {
        foreach (array_merge(glob($this->dir.'/*') ?: [], glob($this->dir.'/requests/{,.}*', GLOB_BRACE) ?: []) as $f) {
            if (is_file($f)) {
                @unlink($f);
            }
        }
        @rmdir($this->dir.'/requests');
        @rmdir($this->dir);
        parent::tearDown();
    }

    private function admin(): User
    {
        $u = $this->makeUser('admin');
        $u->forceFill(['totp_secret' => $this->secret, 'totp_confirmed_at' => now()])->save();

        return $u;
    }

    private function code(): string
    {
        return Totp::codeAt($this->secret, intdiv(time(), 30));
    }

    private function body(array $over = []): array
    {
        return array_merge(['action' => 'switch_to_local', 'confirm' => 'SWITCH TO LOCAL', 'code' => $this->code()], $over);
    }

    public function test_non_admin_forbidden(): void
    {
        $reseller = $this->makeUser('reseller');
        $this->actingAs($reseller, 'sanctum')->getJson('/api/ha/state')->assertStatus(403);
        $this->actingAs($reseller, 'sanctum')->postJson('/api/ha/requests', $this->body())->assertStatus(403);
        $this->actingAs($reseller, 'sanctum')->getJson('/api/ha/orphans/orphaned-20261221-0305.sql')->assertStatus(403);
    }

    public function test_admin_without_permission_forbidden(): void
    {
        SystemPermission::where('feature', 'manage_high_availability')->update(['admin' => 0]);
        SystemPermission::flushCache();
        $this->actingAs($this->admin(), 'sanctum')->getJson('/api/ha/state')->assertStatus(403);
    }

    public function test_state_reports_missing_agent(): void
    {
        $this->actingAs($this->admin(), 'sanctum')->getJson('/api/ha/state')
            ->assertOk()
            ->assertJsonPath('data.state', null)
            ->assertJsonPath('data.message', 'HA agent not installed on this server');
    }

    public function test_state_returns_files_and_last_50_history_lines(): void
    {
        file_put_contents($this->dir.'/ha-state.json', json_encode(['site' => 'vps']));
        file_put_contents($this->dir.'/ha-status.json', json_encode(['state' => 'done']));
        file_put_contents($this->dir.'/ha-history.log', implode("\n", range(1, 80))."\n");
        $r = $this->actingAs($this->admin(), 'sanctum')->getJson('/api/ha/state')->assertOk();
        $r->assertJsonPath('data.state.site', 'vps')->assertJsonPath('data.status.state', 'done');
        $this->assertCount(50, $r->json('data.history'));
        $this->assertSame('80', end($r->json()['data']['history']));
    }

    private function vpsState(array $over = []): void
    {
        file_put_contents($this->dir.'/ha-state.json', json_encode(array_merge(
            ['site' => 'vps', 'role' => 'primary', 'frozen' => false, 'frozen_at' => null], $over)));
    }

    private function freezeBody(string $action = 'freeze', ?string $confirm = null): array
    {
        return $this->body(['action' => $action, 'confirm' => $confirm ?? ($action === 'freeze' ? 'FREEZE VPS' : 'UNFREEZE VPS')]);
    }

    public function test_freeze_request_written_with_phrase(): void
    {
        $this->vpsState();
        $this->actingAs($this->admin(), 'sanctum')->postJson('/api/ha/requests', $this->freezeBody())->assertStatus(202);
        $j = json_decode(file_get_contents($this->dir.'/requests/ha-request.json'), true);
        $this->assertSame('freeze', $j['action']);
        $this->assertStringNotContainsString('FREEZE VPS', json_encode($j));
    }

    public function test_unfreeze_request_written_when_frozen(): void
    {
        $this->vpsState(['frozen' => true, 'frozen_at' => '2026-12-22T01:00:00Z']);
        $this->actingAs($this->admin(), 'sanctum')->postJson('/api/ha/requests', $this->freezeBody('unfreeze'))->assertStatus(202);
        $this->assertSame('unfreeze', json_decode(file_get_contents($this->dir.'/requests/ha-request.json'), true)['action']);
    }

    public function test_freeze_wrong_phrase_422(): void
    {
        $this->vpsState();
        $this->actingAs($this->admin(), 'sanctum')->postJson('/api/ha/requests', $this->freezeBody('freeze', 'UNFREEZE VPS'))->assertStatus(422);
        $this->actingAs($this->admin(), 'sanctum')->postJson('/api/ha/requests', $this->freezeBody('freeze', 'freeze vps'))->assertStatus(422);
        $this->assertFileDoesNotExist($this->dir.'/requests/ha-request.json');
    }

    public function test_freeze_refused_on_local_422(): void
    {
        $this->vpsState(['site' => 'local']);
        $this->actingAs($this->admin(), 'sanctum')->postJson('/api/ha/requests', $this->freezeBody())->assertStatus(422);
        $this->assertFileDoesNotExist($this->dir.'/requests/ha-request.json');
    }

    public function test_freeze_refused_when_already_frozen_422(): void
    {
        $this->vpsState(['frozen' => true]);
        $this->actingAs($this->admin(), 'sanctum')->postJson('/api/ha/requests', $this->freezeBody())->assertStatus(422);
        $this->assertFileDoesNotExist($this->dir.'/requests/ha-request.json');
    }

    public function test_unfreeze_refused_when_not_frozen_422(): void
    {
        $this->vpsState();
        $this->actingAs($this->admin(), 'sanctum')->postJson('/api/ha/requests', $this->freezeBody('unfreeze'))->assertStatus(422);
        $this->assertFileDoesNotExist($this->dir.'/requests/ha-request.json');
    }

    public function test_freeze_refused_without_agent_state_422(): void
    {
        $this->actingAs($this->admin(), 'sanctum')->postJson('/api/ha/requests', $this->freezeBody())->assertStatus(422);
    }

    public function test_freeze_conflict_while_running(): void
    {
        $this->vpsState();
        file_put_contents($this->dir.'/ha-status.json', json_encode(['state' => 'running', 'updated_at' => now()->format('Y-m-d\TH:i:sO')]));
        $this->actingAs($this->admin(), 'sanctum')->postJson('/api/ha/requests', $this->freezeBody())->assertStatus(409);
    }

    public function test_state_includes_frozen(): void
    {
        $this->vpsState(['frozen' => true, 'frozen_at' => '2026-12-22T01:00:00Z']);
        $this->actingAs($this->admin(), 'sanctum')->getJson('/api/ha/state')->assertOk()
            ->assertJsonPath('data.state.frozen', true)
            ->assertJsonPath('data.state.frozen_at', '2026-12-22T01:00:00Z');
    }

    public function test_non_admin_cannot_freeze(): void
    {
        $this->vpsState();
        $u = $this->makeUser('reseller');
        $this->actingAs($u, 'sanctum')->postJson('/api/ha/requests', $this->freezeBody())->assertStatus(403);
        $this->assertFileDoesNotExist($this->dir.'/requests/ha-request.json');
    }

    public function test_request_rejects_wrong_confirm_text(): void
    {
        $this->actingAs($this->admin(), 'sanctum')
            ->postJson('/api/ha/requests', $this->body(['confirm' => 'TAKE OVER']))->assertStatus(422);
        $this->actingAs($this->admin(), 'sanctum')
            ->postJson('/api/ha/requests', $this->body(['confirm' => 'switch to local']))->assertStatus(422);
        $this->assertFileDoesNotExist($this->dir.'/requests/ha-request.json');
    }

    public function test_request_rejects_bad_totp(): void
    {
        $this->actingAs($this->admin(), 'sanctum')
            ->postJson('/api/ha/requests', $this->body(['code' => 'abcdef']))->assertStatus(422);
        $this->assertFileDoesNotExist($this->dir.'/requests/ha-request.json');
    }

    public function test_request_rejects_user_without_totp_secret(): void
    {
        $u = $this->makeUser('admin');
        $this->actingAs($u, 'sanctum')->postJson('/api/ha/requests', $this->body())->assertStatus(422);
    }

    public function test_request_rejects_reused_totp_step(): void
    {
        $admin = $this->admin();
        $admin->forceFill(['totp_last_step' => intdiv(time(), 30)])->save();
        $this->actingAs($admin, 'sanctum')->postJson('/api/ha/requests', $this->body())->assertStatus(422);
        $this->assertFileDoesNotExist($this->dir.'/requests/ha-request.json');
    }

    public function test_request_conflict_while_running(): void
    {
        file_put_contents($this->dir.'/ha-status.json', json_encode(['state' => 'running', 'updated_at' => now()->subMinutes(5)->format('Y-m-d\TH:i:sO')]));
        $admin = $this->admin();
        $this->actingAs($admin, 'sanctum')->postJson('/api/ha/requests', $this->body())->assertStatus(409);
        $this->assertFileDoesNotExist($this->dir.'/requests/ha-request.json');
        $this->assertNull($admin->fresh()->totp_last_step);
    }

    public function test_stale_running_status_does_not_block_and_is_flagged(): void
    {
        $admin = $this->admin();
        foreach ([now()->subMinutes(31)->format('Y-m-d\TH:i:sO'), 'garbage'] as $i => $at) {
            file_put_contents($this->dir.'/ha-status.json', json_encode(['state' => 'running', 'updated_at' => $at]));
            $this->actingAs($admin, 'sanctum')->getJson('/api/ha/state')->assertOk()->assertJsonPath('data.status.stale', true);
        }
        file_put_contents($this->dir.'/ha-status.json', json_encode(['state' => 'running', 'updated_at' => now()->subMinutes(5)->format('Y-m-d\TH:i:sO')]));
        $this->actingAs($admin, 'sanctum')->getJson('/api/ha/state')->assertOk()->assertJsonMissingPath('data.status.stale');

        file_put_contents($this->dir.'/ha-status.json', json_encode(['state' => 'running', 'updated_at' => now()->subMinutes(31)->format('Y-m-d\TH:i:sO')]));
        $this->actingAs($admin, 'sanctum')->postJson('/api/ha/requests', $this->body())->assertStatus(202);
        $this->assertFileExists($this->dir.'/requests/ha-request.json');
    }

    public function test_request_never_writes_outside_requests_dir(): void
    {
        $this->actingAs($this->admin(), 'sanctum')->postJson('/api/ha/requests', $this->body())->assertStatus(202);
        $this->assertFileDoesNotExist($this->dir.'/ha-request.json');
        $this->assertSame([], glob($this->dir.'/.ha-request.*') ?: []);
    }

    public function test_request_writes_file_with_nonce_and_user(): void
    {
        $admin = $this->admin();
        $code = $this->code();
        $this->actingAs($admin, 'sanctum')
            ->postJson('/api/ha/requests', $this->body(['action' => 'take_over', 'confirm' => 'TAKE OVER', 'code' => $code]))
            ->assertStatus(202);
        $raw = file_get_contents($this->dir.'/requests/ha-request.json');
        $j = json_decode($raw, true);
        $this->assertSame(['action', 'nonce', 'requested_at', 'requested_by'], $this->sortedKeys($j));
        $this->assertSame('take_over', $j['action']);
        $this->assertSame($admin->username, $j['requested_by']);
        $this->assertMatchesRegularExpression('/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/', $j['nonce']);
        $this->assertMatchesRegularExpression('/^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(\.\d+)?(Z|\+00:00)$/', $j['requested_at']);
        $this->assertStringNotContainsString($code, $raw);
        $this->assertStringNotContainsString('TAKE OVER', $raw);
        $this->assertSame([], glob($this->dir.'/requests/.ha-request.*') ?: []);
        $this->assertNotNull($admin->fresh()->totp_last_step);
    }

    public function test_request_is_rate_limited(): void
    {
        $admin = $this->admin();
        for ($i = 0; $i < 5; $i++) {
            $this->actingAs($admin, 'sanctum')->postJson('/api/ha/requests', $this->body(['code' => 'abcdef']))->assertStatus(422);
        }
        $this->actingAs($admin, 'sanctum')->postJson('/api/ha/requests', $this->body(['code' => 'abcdef']))->assertStatus(429);
    }

    public function test_orphan_name_must_match_pattern(): void
    {
        $a = $this->admin();
        $this->actingAs($a, 'sanctum')->getJson('/api/ha/orphans/..%2F..%2Fetc%2Fpasswd')->assertStatus(404);
        $this->actingAs($a, 'sanctum')->getJson('/api/ha/orphans/orphaned-1.sql')->assertStatus(404);
        $this->actingAs($a, 'sanctum')->postJson('/api/ha/orphans/orphaned-1.sql/review')->assertStatus(404);
        $this->actingAs($a, 'sanctum')->get('/api/ha/orphans/orphaned-20261221-0305.sql')
            ->assertOk()->assertHeader('Content-Type', 'text/plain; charset=UTF-8');
        $this->actingAs($a, 'sanctum')->getJson('/api/ha/orphans/orphaned-20261221-9999.sql')->assertStatus(404);
    }

    public function test_orphan_review_once(): void
    {
        $a = $this->admin();
        $this->actingAs($a, 'sanctum')->postJson('/api/ha/orphans/orphaned-20261221-0305.sql/review')->assertOk();
        $row = DB::connection('golden_ha')->table('orphans')->first();
        $this->assertSame($a->username, $row->reviewed_by);
        $this->assertNotNull($row->reviewed_at);
        $this->actingAs($a, 'sanctum')->postJson('/api/ha/orphans/orphaned-20261221-0305.sql/review')->assertStatus(409);
    }

    public function test_orphans_404_when_golden_ha_unavailable(): void
    {
        config(['database.connections.golden_ha' => ['driver' => 'mysql', 'host' => '127.0.0.1', 'port' => '1', 'database' => 'golden_ha', 'username' => 'x', 'password' => 'x']]);
        DB::purge('golden_ha');
        $a = $this->admin();
        $this->actingAs($a, 'sanctum')->getJson('/api/ha/orphans/orphaned-20261221-0305.sql')->assertStatus(404);
        $this->actingAs($a, 'sanctum')->postJson('/api/ha/orphans/orphaned-20261221-0305.sql/review')->assertStatus(404);
    }

    private function sortedKeys(array $a): array
    {
        $k = array_keys($a);
        sort($k);

        return $k;
    }
}
