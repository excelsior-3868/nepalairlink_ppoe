<?php

namespace App\Console\Commands;

use App\Models\PppoeCustomer;
use App\Services\PppoeCustomerService;
use App\Services\PppoeRadiusService;
use Illuminate\Console\Command;

/**
 * One-off backfill for the walled-garden rollout.
 *
 * Before restricted profiles existed, expired subscribers had their
 * radcheck/radreply rows deleted. This rebuilds the rows of every subscriber
 * whose status is in services.pppoe.restricted_statuses so they authenticate
 * into the restricted MikroTik profile on their next login attempt.
 *
 * Run it only once the restricted profile and its firewall rules exist on
 * every NAS: a NAS without them would give these subscribers normal access.
 * No CoA is sent — these subscribers have no sessions while their login is
 * being rejected, and their CPEs retry on their own.
 */
class RebuildRestrictedPppoeRows extends Command
{
    protected $signature = 'pppoe:rebuild-restricted {--dry-run : Only report how many subscribers would be rebuilt}';

    protected $description = 'Rebuild RADIUS rows for subscribers in restricted (walled-garden) statuses';

    public function handle(PppoeRadiusService $radius, PppoeCustomerService $customers): int
    {
        $statuses = array_values(array_filter(
            (array) config('services.pppoe.restricted_statuses', []),
            fn ($s) => $radius->isRestricted((string) $s),
        ));

        if ($statuses === []) {
            $this->warn('No restricted statuses configured (services.pppoe.restricted_statuses); nothing to do.');

            return self::SUCCESS;
        }

        $query = PppoeCustomer::with('plan')->whereIn('status', $statuses);
        $total = (clone $query)->count();

        if ($this->option('dry-run')) {
            $this->info("Dry run: {$total} subscriber(s) in [".implode(', ', $statuses).'] would be rebuilt.');

            return self::SUCCESS;
        }

        $done = 0;
        $query->orderBy('id')->chunkById(500, function ($chunk) use ($customers, &$done) {
            foreach ($chunk as $customer) {
                $customers->rebuildRadiusRows($customer);
                $done++;
            }
        });

        $this->info("Rebuilt RADIUS rows for {$done} restricted subscriber(s) in [".implode(', ', $statuses).'].');

        return self::SUCCESS;
    }
}
