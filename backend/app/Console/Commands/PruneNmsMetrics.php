<?php

namespace App\Console\Commands;

use Illuminate\Console\Command;
use Illuminate\Support\Facades\DB;

/**
 * Keep the NMS `metrics` table (written by the Go NMS poller, same database) from growing forever.
 *
 * One row is written per device/interface/counter on every poll, so the table only ever grows.
 * Rows older than --days are deleted in primary-key batches, so no single statement locks a
 * large range or produces a huge transaction. Without --apply this only reports.
 */
class PruneNmsMetrics extends Command
{
    protected $signature = 'nms:prune-metrics
        {--days=90 : Delete NMS metrics older than this many days}
        {--batch=5000 : Rows deleted per statement}
        {--apply : Actually delete rows (default is a dry run)}';

    protected $description = 'Delete old rows from the NMS metrics table in batches';

    public function handle(): int
    {
        $days = max(7, (int) $this->option('days'));
        $batch = max(100, min(20000, (int) $this->option('batch')));
        $cutoff = now()->subDays($days);

        $old = fn () => DB::table('metrics')->where('ts', '<', $cutoff);
        $pending = $old()->count();
        $this->line("metrics: <comment>{$pending}</comment> row(s) older than {$days} days ({$cutoff->toDateTimeString()}).");

        if (! $this->option('apply')) {
            $this->warn('DRY RUN — nothing deleted. Re-run with --apply.');

            return self::SUCCESS;
        }

        $deleted = 0;
        while (($ids = $old()->orderBy('id')->limit($batch)->pluck('id')->all()) !== []) {
            $deleted += DB::table('metrics')->whereIn('id', $ids)->delete();
        }
        $this->info("Deleted {$deleted} metrics row(s).");

        return self::SUCCESS;
    }
}
