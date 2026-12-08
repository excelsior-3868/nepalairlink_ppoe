<?php

namespace App\Console\Commands;

use App\Models\PppoeCustomer;
use App\Services\PppoeCustomerService;
use App\Services\Radius\CoaService;
use Illuminate\Console\Command;

/**
 * Synchronizes PPPoE subscriber statuses based on expiry dates.
 * Runs on a schedule (see routes/console.php).
 *
 * Any active subscriber past expires_at is transitioned to 'expired' and
 * their radcheck/radreply rows are rebuilt for the new status. FreeRADIUS has
 * no status gate of its own — the rows are the gate — so PppoeRadiusService
 * decides what an expired subscriber gets: by default a restricted
 * (walled-garden) MikroTik profile; if 'expired' is removed from
 * services.pppoe.restricted_statuses, no rows at all (login rejected).
 * Full rows come back on the next recharge, which sets status=active and
 * calls rebuildRadiusRows().
 * A CoA Disconnect-Request is issued so live sessions reconnect under the
 * new rows immediately.
 */
class SyncPppoeStatus extends Command
{
    protected $signature = 'pppoe:sync-status';

    protected $description = 'Update PPPoE subscriber statuses from expiry dates and disconnect expired sessions';

    public function __construct(
        private readonly CoaService $coa,
        private readonly PppoeCustomerService $customers,
    ) {
        parent::__construct();
    }

    public function handle(): int
    {
        $expiredCustomers = PppoeCustomer::where('status', 'active')
            ->whereNotNull('expires_at')
            ->where('expires_at', '<', now())
            ->get();

        $count = $expiredCustomers->count();

        if ($count === 0) {
            $this->info('PPPoE status sync complete: 0 subscribers expired.');
            return self::SUCCESS;
        }

        foreach ($expiredCustomers as $customer) {
            $customer->update(['status' => 'expired']);
            $this->customers->rebuildRadiusRows($customer);

            try {
                $this->coa->disconnectUsername($customer->username);
            } catch (\Throwable $e) {
                // Ignore CoA failures on sweep
            }
        }

        $this->info("PPPoE status sync complete: {$count} subscriber(s) transitioned to expired.");

        return self::SUCCESS;
    }
}
