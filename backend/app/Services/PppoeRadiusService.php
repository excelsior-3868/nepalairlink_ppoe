<?php

namespace App\Services;

use App\Models\PppoeCustomer;

/**
 * Translates a PPPoE subscriber + plan into standard FreeRADIUS rows.
 *
 * Sibling to RadiusService. Differences from the voucher policy:
 *  - Acct-Interim-Interval is 300s (voucher is 60s): long-lived sessions need
 *    periodic radacct updates so traffic and session UI stay fresh without
 *    overwhelming the DB.
 *  - Per-subscriber bandwidth / simultaneous_use overrides take precedence over plan defaults.
 *  - No volume caps (Mikrotik-Total-Limit) or Session-Timeout — PPPoE is unlimited-only
 *    and lifetime is managed via prepaid recharge (expires_at) + CoA.
 *
 * Status policy (the RADIUS rows are the only gate — FreeRADIUS knows nothing
 * about pppoe_customers.status):
 *  - active:                  full credentials + plan bandwidth.
 *  - restricted (expired by default, see services.pppoe.restricted_statuses):
 *                             credentials kept, so a correct password is still
 *                             accepted, but the reply puts the session into the
 *                             restricted MikroTik profile (walled-garden pool,
 *                             portal-only firewall). No Mikrotik-Rate-Limit: a
 *                             RADIUS rate limit overrides the profile's own.
 *  - pending / terminated / any other non-active status:
 *                             no rows at all, so the login is rejected.
 */
class PppoeRadiusService
{
    public const ACCT_INTERIM_INTERVAL = 300;

    /** Statuses that get no RADIUS rows regardless of configuration. */
    private const NEVER_PROVISIONED = ['pending', 'terminated'];

    /** Whether subscribers in $status authenticate into the restricted profile. */
    public function isRestricted(string $status): bool
    {
        return ! in_array($status, self::NEVER_PROVISIONED, true)
            && $status !== 'active'
            && in_array($status, (array) config('services.pppoe.restricted_statuses', []), true);
    }

    /** @return array{check: array<int, array{username: string, attribute: string, op: string, value: string}>, reply: array<int, array{username: string, attribute: string, op: string, value: string}>} */
    public function rows(PppoeCustomer $customer): array
    {
        $status = (string) $customer->status;
        $restricted = $this->isRestricted($status);

        if ($status !== 'active' && ! $restricted) {
            return ['check' => [], 'reply' => []];
        }

        $plan = $customer->plan;
        $username = $customer->username;

        $check = [
            [
                'username' => $username,
                'attribute' => 'Cleartext-Password',
                'op' => ':=',
                'value' => $customer->password,
            ],
            [
                'username' => $username,
                'attribute' => 'Simultaneous-Use',
                'op' => ':=',
                'value' => (string) ($customer->simultaneous_use ?: ($plan?->simultaneous_use ?: 1)),
            ],
        ];

        $reply = [
            [
                'username' => $username,
                'attribute' => 'Acct-Interim-Interval',
                'op' => ':=',
                'value' => (string) self::ACCT_INTERIM_INTERVAL,
            ],
        ];

        if ($restricted) {
            $reply[] = [
                'username' => $username,
                'attribute' => 'Mikrotik-Group',
                'op' => ':=',
                'value' => (string) config('services.pppoe.restricted_profile', 'PPPOE-EXPIRED-PROFILE'),
            ];
            $reply[] = [
                'username' => $username,
                'attribute' => 'Session-Timeout',
                'op' => ':=',
                'value' => (string) config('services.pppoe.restricted_session_timeout', 3600),
            ];

            return ['check' => $check, 'reply' => $reply];
        }

        $bandwidth = $customer->bandwidth ?: $plan?->bandwidth;
        if ($bandwidth) {
            $reply[] = [
                'username' => $username,
                'attribute' => 'Mikrotik-Rate-Limit',
                'op' => ':=',
                'value' => $bandwidth,
            ];
        }

        return ['check' => $check, 'reply' => $reply];
    }
}
