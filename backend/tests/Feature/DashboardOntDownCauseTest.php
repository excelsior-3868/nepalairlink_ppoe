<?php

namespace Tests\Feature;

use Illuminate\Foundation\Testing\RefreshDatabase;
use Illuminate\Foundation\Testing\RefreshDatabaseState;
use Illuminate\Support\Facades\DB;
use Illuminate\Support\Facades\Schema;
use Tests\TestCase;

/**
 * The dashboard's dying-gasp card. The NMS tables belong to the Go NMS (nms-backend/migrations), so the columns the
 * dashboard reads are created here. MariaDB commits on CREATE TABLE, hence no wrapping transaction: the next test
 * class migrates afresh instead.
 */
class DashboardOntDownCauseTest extends TestCase
{
    use RefreshDatabase;

    protected $connectionsToTransact = [];

    private const TABLES = [
        'devices' => 'id BIGINT UNSIGNED PRIMARY KEY, name VARCHAR(64), enabled TINYINT DEFAULT 1, status VARCHAR(16)',
        'olts' => 'device_id BIGINT UNSIGNED PRIMARY KEY',
        'interfaces' => 'id BIGINT UNSIGNED PRIMARY KEY, device_id BIGINT UNSIGNED, name VARCHAR(64), monitored TINYINT, speed_bps BIGINT, in_bps DOUBLE, out_bps DOUBLE, util_pct DOUBLE, role VARCHAR(32)',
        'metrics' => 'id BIGINT UNSIGNED PRIMARY KEY, ts DATETIME(6), device_id BIGINT UNSIGNED, interface_id BIGINT UNSIGNED, name VARCHAR(64), value DOUBLE',
        'alerts' => 'id BIGINT UNSIGNED PRIMARY KEY, rule_id BIGINT UNSIGNED, device_id BIGINT UNSIGNED, severity VARCHAR(8), status VARCHAR(16), state VARCHAR(16), title VARCHAR(255), message TEXT, suppressed_by BIGINT UNSIGNED NULL, opened_at DATETIME, started_at DATETIME, resolved_at DATETIME, acked_at DATETIME',
        'olt_resellers' => 'olt_id BIGINT UNSIGNED, reseller_id BIGINT UNSIGNED',
        'ont_inventory' => 'id BIGINT UNSIGNED AUTO_INCREMENT PRIMARY KEY, olt_id BIGINT UNSIGNED, reseller_id BIGINT UNSIGNED NULL, run_state VARCHAR(32), rx_power_dbm DOUBLE NULL, last_down_cause VARCHAR(64) NULL',
    ];

    protected function setUp(): void
    {
        parent::setUp();
        foreach (self::TABLES as $name => $columns) {
            DB::statement("DROP TABLE IF EXISTS $name");
            DB::statement("CREATE TABLE $name ($columns) ENGINE=InnoDB CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci");
        }
        DB::table('devices')->insert(['id' => 7, 'name' => 'OLT', 'status' => 'up']);
        DB::table('olts')->insert(['device_id' => 7]);
    }

    protected function tearDown(): void
    {
        foreach (array_keys(self::TABLES) as $name) {
            Schema::dropIfExists($name);
        }
        RefreshDatabaseState::$migrated = false;
        parent::tearDown();
    }

    private function causes($user): ?array
    {
        return $this->actingAs($user, 'sanctum')->getJson('/api/dashboard')->assertOk()
            ->json('data.network_metrics.network.onts.down_causes');
    }

    public function test_counts_offline_onts_by_cause_within_the_users_scope(): void
    {
        $admin = $this->makeUser('admin');
        $reseller = $this->makeUser('reseller');
        DB::table('olt_resellers')->insert(['olt_id' => 7, 'reseller_id' => $reseller->id]);
        foreach ([
            ['offline', 'dying-gasp', $reseller->id], ['offline', 'dying-gasp', null], ['initial', 'dying-gasp', null],
            ['online', 'dying-gasp', $reseller->id], // back online: its old cause is not an outage
            ['offline', 'LOS', $reseller->id], ['online', 'LOS', null],
            ['offline', null, null], ['offline', 'Deactive', null],
        ] as [$state, $cause, $owner]) {
            DB::table('ont_inventory')->insert(['olt_id' => 7, 'run_state' => $state, 'last_down_cause' => $cause, 'reseller_id' => $owner]);
        }

        $this->assertSame(['power' => 3, 'fibre' => 1, 'unknown' => 1], $this->causes($admin));
        $this->assertSame(['power' => 1, 'fibre' => 1, 'unknown' => 0], $this->causes($reseller));

        // an NMS schema without the column hides the card instead of breaking the dashboard
        DB::statement('ALTER TABLE ont_inventory DROP COLUMN last_down_cause');
        $this->assertNull($this->causes($admin));
    }
}
