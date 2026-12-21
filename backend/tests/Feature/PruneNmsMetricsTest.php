<?php

namespace Tests\Feature;

use Illuminate\Support\Facades\Artisan;
use Illuminate\Support\Facades\DB;
use Tests\TestCase;

class PruneNmsMetricsTest extends TestCase
{
    protected function setUp(): void
    {
        parent::setUp();
        // The table belongs to the Go NMS (nms-backend/migrations/001_init.sql), not to Laravel,
        // so there is no Laravel migration: create the relevant columns here (no FKs needed).
        DB::statement('DROP TABLE IF EXISTS metrics');
        DB::statement('CREATE TABLE metrics (
            id BIGINT UNSIGNED AUTO_INCREMENT PRIMARY KEY,
            ts DATETIME(6) NOT NULL DEFAULT CURRENT_TIMESTAMP(6),
            device_id BIGINT UNSIGNED NOT NULL,
            interface_id BIGINT UNSIGNED NULL,
            name VARCHAR(64) NOT NULL,
            value DOUBLE NOT NULL,
            INDEX metrics_lookup_idx (device_id, name, ts)
        ) ENGINE=InnoDB');
    }

    protected function tearDown(): void
    {
        DB::statement('DROP TABLE IF EXISTS metrics');
        parent::tearDown();
    }

    private function row(string $name, $ts): void
    {
        DB::table('metrics')->insert(['ts' => $ts, 'device_id' => 1, 'name' => $name, 'value' => 1.5]);
    }

    public function test_dry_run_deletes_nothing(): void
    {
        $this->row('old', now()->subDays(200));
        $this->row('new', now()->subDays(1));

        $this->assertSame(0, Artisan::call('nms:prune-metrics'));

        $this->assertSame(2, DB::table('metrics')->count());
        $this->assertStringContainsString('DRY RUN', Artisan::output());
    }

    public function test_apply_deletes_only_rows_older_than_days(): void
    {
        $this->row('old1', now()->subDays(200));
        $this->row('old2', now()->subDays(91));
        $this->row('edge', now()->subDays(89));
        $this->row('new', now()->subHour());

        Artisan::call('nms:prune-metrics', ['--apply' => true]);

        $this->assertEqualsCanonicalizing(['edge', 'new'], DB::table('metrics')->pluck('name')->all());
    }

    public function test_apply_honours_days_option_and_deletes_across_batches(): void
    {
        for ($i = 0; $i < 7; $i++) {
            $this->row("old{$i}", now()->subDays(40));
        }
        $this->row('new', now()->subDays(10));

        Artisan::call('nms:prune-metrics', ['--apply' => true, '--days' => 30, '--batch' => 100]);
        $this->assertSame(['new'], DB::table('metrics')->pluck('name')->all());
    }
}
