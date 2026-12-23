<?php

namespace App\Http\Controllers\Api;

use App\Http\Controllers\Controller;
use App\Services\ClientsConfService;
use App\Services\Radius\OnlineSession;
use Illuminate\Http\JsonResponse;
use Illuminate\Http\Request;
use Illuminate\Support\Facades\DB;
use Exception;

class RadiusController extends Controller
{
    public function __construct(
        private ClientsConfService $clientsConf,
        private \App\Services\Radius\CoaService $coa,
    ) {}

    /** 1 when the session is in the walled garden (see OnlineSession::walledGardenSql()). */
    private function walledGardenSql(): string
    {
        return 'CASE WHEN '.OnlineSession::walledGardenSql().' THEN 1 ELSE 0 END';
    }

    /**
     * 1 when the owning account is not 'active' and the session is not a
     * walled-garden one: either the suspend/expire -> radcheck-delete -> CoA
     * pipeline hasn't caught up yet, or its disconnect failed/was skipped.
     * NULL status (no matching account row) is left unflagged.
     */
    private function staleSql(): string
    {
        $status = 'CASE WHEN pc.id IS NOT NULL THEN pc.status ELSE vouchers.status END';

        return "CASE WHEN ({$status}) IS NULL THEN 0
                WHEN ({$status}) = 'active' THEN 0
                WHEN ({$this->walledGardenSql()}) = 1 THEN 0
                ELSE 1 END";
    }

    /**
     * Role-scoped, searched live-session query shared by both onlineUsers() modes.
     *
     * $deferLifetime leaves the lifetime-usage subquery out of the SELECT. That
     * subquery re-reads a username's whole radacct history for EVERY live row,
     * which is invisible at a few hundred sessions and the dominant cost at
     * ten thousand. The paginated mode computes it for the visible page only.
     *
     * $walled: false = online sessions only (walled garden excluded), true =
     * walled-garden sessions only, null = both.
     */
    private function onlineSessionsQuery(Request $request, bool $deferLifetime, ?bool $walled = false): \Illuminate\Database\Query\Builder
    {
        $user = $request->user();

        $totalBytesSql = $deferLifetime
            ? 'COALESCE(radacct.acctinputoctets, 0) + COALESCE(radacct.acctoutputoctets, 0)'
            : 'GREATEST(
                    COALESCE((SELECT SUM(COALESCE(r.acctinputoctets, 0) + COALESCE(r.acctoutputoctets, 0)) FROM radacct r WHERE r.username = radacct.username), 0)
                    + COALESCE((SELECT u.input_octets + u.output_octets FROM radacct_usage_rollup u WHERE u.username = radacct.username), 0),
                    COALESCE(radacct.acctinputoctets, 0) + COALESCE(radacct.acctoutputoctets, 0),
                    COALESCE(vouchers.daily_used_bytes, 0)
                )';

        // Both products write to the same radacct table, so one live-session
        // feed covers them. A username belongs to exactly one of them (the
        // unique index on pppoe_customers.username plus the collision check in
        // PppoeCustomerService/VoucherService guarantee it), so the two LEFT
        // JOINs are mutually exclusive and every COALESCE below picks whichever
        // side matched. connection_type tells the UI which badge to show.
        $base = match ($walled) {
            false => OnlineSession::scopeOnline(DB::table('radacct')),
            true => OnlineSession::scopeWalledGarden(DB::table('radacct')),
            null => OnlineSession::scopeLive(DB::table('radacct')),
        };
        $query = $base
            ->leftJoin('vouchers', 'vouchers.username', '=', 'radacct.username')
            ->leftJoin('internet_plans as p', 'p.id', '=', 'vouchers.plan_id')
            ->leftJoin('users as reseller', 'reseller.id', '=', 'vouchers.reseller_id')
            ->leftJoin('users as seller', 'seller.id', '=', 'vouchers.seller_id')
            ->leftJoin('pppoe_customers as pc', 'pc.username', '=', 'radacct.username')
            ->leftJoin('internet_plans as pp', 'pp.id', '=', 'pc.plan_id')
            ->leftJoin('users as pppoe_reseller', 'pppoe_reseller.id', '=', 'pc.reseller_id')
            ->leftJoin('ont_inventory as oi', 'oi.serial_number', '=', 'pc.onu_serial_number')
            // The OLT the ONT is registered on (devices.id is unique, so this cannot fan a session out into several rows).
            ->leftJoin('devices as olt_dev', 'olt_dev.id', '=', 'oi.olt_id')
            ->select(
                'radacct.radacctid',
                'vouchers.id as voucher_id',
                'vouchers.code as voucher_code',
                'radacct.username',
                'pc.id as pppoe_customer_id',
                'pc.onu_serial_number as cpe_serial_number',
                'oi.rx_power_dbm as ont_rx_power',
                'oi.run_state as ont_run_state',
                'oi.last_seen_at as ont_optical_updated_at',
                'oi.id as ont_inventory_id',
                'oi.olt_id as ont_olt_id',
                'olt_dev.name as ont_olt_name',
                'olt_dev.vendor as ont_olt_vendor',
                'oi.description as ont_name',
                'oi.frame as ont_frame',
                'oi.slot as ont_slot',
                'oi.pon_port as ont_pon_port',
                'oi.ont_id as ont_ont_id',
                DB::raw("CASE WHEN pc.id IS NOT NULL THEN 'pppoe' ELSE 'hotspot' END as connection_type"),
                DB::raw('CASE WHEN pc.id IS NOT NULL THEN pc.full_name ELSE vouchers.customer_username END as customer_username'),
                DB::raw('CASE WHEN pc.id IS NOT NULL THEN COALESCE(pc.contract_price, pp.selling_price) ELSE vouchers.price END as price'),
                DB::raw('CASE WHEN pc.id IS NOT NULL THEN pc.status ELSE vouchers.status END as voucher_status'),
                // Walled-garden sessions (expired PPPoE accounts let in on the
                // restricted profile to see the payment page) are intended, so
                // they are reported separately and not as stale.
                DB::raw($this->walledGardenSql().' as is_walled_garden'),
                DB::raw($this->staleSql().' as is_stale_session'),
                DB::raw('COALESCE(radacct.acctstarttime, CASE WHEN pc.id IS NOT NULL THEN pc.activated_at ELSE vouchers.activated_at END) as start_time'),
                DB::raw('CASE WHEN pc.id IS NOT NULL THEN pc.expires_at ELSE vouchers.expires_at END as expires_at'),
                DB::raw('COALESCE(p.name, pp.name) as plan_name'),
                DB::raw('COALESCE(p.package_type, pp.package_type) as package_type'),
                DB::raw('COALESCE(radacct.framedipaddress, CASE WHEN pc.id IS NOT NULL THEN pc.nas_ip ELSE vouchers.nas_ip END, "Dynamic") as ip_address'),
                DB::raw('COALESCE(radacct.callingstationid, CASE WHEN pc.id IS NOT NULL THEN pc.mac_address ELSE vouchers.mac_address END, "Active") as mac_address'),
                DB::raw('COALESCE(radacct.nasipaddress, CASE WHEN pc.id IS NOT NULL THEN pc.nas_ip ELSE vouchers.nas_ip END) as nas_ip'),
                // Friendly router name for the address the session came in on.
                // A correlated subquery rather than a join because nas_devices
                // does not enforce a unique nasname, and a duplicate registration
                // would otherwise fan one session out into several rows.
                DB::raw('(SELECT COALESCE(NULLIF(nd.name, ""), nd.shortname)
                    FROM nas_devices nd
                    WHERE nd.nasname = COALESCE(radacct.nasipaddress, CASE WHEN pc.id IS NOT NULL THEN pc.nas_ip ELSE vouchers.nas_ip END)
                    ORDER BY nd.id LIMIT 1) as nas_name'),
                DB::raw('CAST(GREATEST(0, TIMESTAMPDIFF(SECOND, COALESCE(radacct.acctstarttime, CASE WHEN pc.id IS NOT NULL THEN pc.activated_at ELSE vouchers.activated_at END, NOW()), NOW())) AS UNSIGNED) as session_time'),
                DB::raw('COALESCE(radacct.acctinputoctets, 0) as input_bytes'),
                DB::raw('COALESCE(radacct.acctoutputoctets, 0) as output_bytes'),
                DB::raw($totalBytesSql.' as total_bytes'),
                DB::raw('CASE WHEN pc.id IS NOT NULL THEN pppoe_reseller.username ELSE reseller.username END as reseller_username'),
                DB::raw('CASE WHEN pc.id IS NOT NULL THEN pppoe_reseller.name ELSE reseller.name END as reseller_name'),
                'seller.username as seller_username',
                'seller.name as seller_name'
            );

        // radacct is shared with other tenants on the same FreeRADIUS, so only
        // count sessions whose username is a customer or voucher of THIS tenant.
        // Otherwise the badge/list also shows (and counts) other tenants' users.
        $query->where(function ($q) {
            $q->whereNotNull('pc.id')->orWhereNotNull('vouchers.id');
        });

        if ($user) {
            if ($user->role === 'reseller') {
                // A reseller can only see online users for vouchers and PPPoE sold directly by reseller.
                // Vouchers generated by downline sellers have seller_id set and are excluded here.
                $query->where(function ($q) use ($user) {
                    $q->where(function ($vq) use ($user) {
                        $vq->where(function ($ownerQ) use ($user) {
                            $ownerQ->where('vouchers.reseller_id', $user->id)
                                   ->orWhere('vouchers.owner_id', $user->id);
                        })
                        ->whereNull('vouchers.seller_id');
                    })
                    ->orWhere('pc.reseller_id', $user->id)
                    ->orWhere('pc.owner_id', $user->id);
                });
            } elseif ($user->role === 'seller') {
                // Sellers can only see online users of vouchers generated/owned by the seller itself.
                $query->where(function ($q) use ($user) {
                    $q->where('vouchers.seller_id', $user->id)
                      ->orWhere('vouchers.owner_id', $user->id);
                });
            }
        }

        if (($search = trim((string) $request->query('search', ''))) !== '') {
            // Identifiers (username, voucher code, MAC, IP, serial, phone) are
            // matched from the start so their indexes can be used. Names stay
            // substring matches: "Sharma" has to find "Ram Sharma", and those
            // columns are small tables joined from already-live rows.
            $escaped = addcslashes($search, '\\%_');
            $prefix = "{$escaped}%";
            $contains = "%{$escaped}%";
            $query->where(function ($q) use ($prefix, $contains) {
                $q->where('vouchers.code', 'like', $prefix)
                  ->orWhere('radacct.username', 'like', $prefix)
                  ->orWhere('vouchers.customer_username', 'like', $contains)
                  ->orWhere('radacct.callingstationid', 'like', $prefix)
                  ->orWhere('radacct.framedipaddress', 'like', $prefix)
                  ->orWhere('radacct.nasipaddress', 'like', $prefix)
                  ->orWhere('p.name', 'like', $contains)
                  ->orWhere('pc.full_name', 'like', $contains)
                  ->orWhere('pc.phone', 'like', $prefix)
                  ->orWhere('pc.onu_serial_number', 'like', $prefix)
                  // The OLT the customer's ONT is registered on.
                  ->orWhere('olt_dev.name', 'like', $contains)
                  ->orWhere('pp.name', 'like', $contains)
                  // Let operators search by router name, not just its IP.
                  ->orWhereIn('radacct.nasipaddress', function ($sub) use ($contains) {
                      $sub->select('nasname')->from('nas_devices')
                          ->where('name', 'like', $contains)
                          ->orWhere('shortname', 'like', $contains);
                  });
            });
        }

        return $query;
    }

    /** Fetch list of active RADIUS sessions currently connected to Hotspot networks. */
    public function onlineUsers(Request $request): JsonResponse
    {
        // `per_page` opts into server-side pagination, filtering and summaries.
        // Without it the whole live list comes back, as before, for the callers
        // (header badge, usage modal) that just want everything.
        if ($request->has('per_page')) {
            return $this->onlineUsersPage($request);
        }

        $query = $this->onlineSessionsQuery($request, false);
        $resolveNasName = $this->nasNameResolver();

        $sessions = $query->orderBy('radacct.acctstarttime', 'desc')->get()->map(function ($s) use ($resolveNasName) {
            $s->session_time = (int) ($s->session_time ?? 0);
            $s->input_bytes = (int) ($s->input_bytes ?? 0);
            $s->output_bytes = (int) ($s->output_bytes ?? 0);
            $s->total_bytes = (int) ($s->total_bytes ?? 0);
            $s->is_stale_session = (bool) ($s->is_stale_session ?? false);
            $s->is_walled_garden = (bool) ($s->is_walled_garden ?? false);
            // nas_devices only holds routers an admin registered in the app;
            // hand-maintained client{} stanzas name the rest.
            $s->nas_name = $s->nas_name ?: $resolveNasName($s->nas_ip ?? null);
            return $s;
        });

        return $this->ok([
            'count' => $sessions->count(),
            'sessions' => $sessions,
        ]);
    }

    /**
     * Paginated, server-filtered live-session feed.
     *
     * Filters: type (hotspot|pppoe), nas (NAS IP), olt (OLT name, or "none").
     * The summary cards and filter dropdowns describe everything the caller may
     * see (role scope + search), not the filtered page, so they come from one
     * light query that is cached briefly instead of being rebuilt on every
     * 10-second poll from every open tab.
     */
    private function onlineUsersPage(Request $request): JsonResponse
    {
        $perPage = max(1, min(100, (int) $request->query('per_page', 25)));
        $nasExpr = 'COALESCE(radacct.nasipaddress, CASE WHEN pc.id IS NOT NULL THEN pc.nas_ip ELSE vouchers.nas_ip END)';

        // Summary and facets need both online and walled-garden sessions; the
        // list itself shows one or the other (`walled=1` for the walled garden).
        $walledMode = $request->boolean('walled');
        $scoped = $this->onlineSessionsQuery($request, true, null);

        $filtered = clone $scoped;
        $filtered->whereRaw(($walledMode ? '' : 'NOT ').OnlineSession::walledGardenSql());
        $type = $request->query('type');
        if ($type === 'pppoe') {
            $filtered->whereNotNull('pc.id');
        } elseif ($type === 'hotspot') {
            $filtered->whereNull('pc.id');
        }
        if (($nas = (string) $request->query('nas', '')) !== '' && $nas !== 'all') {
            $filtered->whereRaw("{$nasExpr} = ?", [$nas]);
        }
        if (($olt = (string) $request->query('olt', '')) !== '' && $olt !== 'all') {
            $olt === 'none'
                ? $filtered->where(fn ($q) => $q->whereNull('olt_dev.name')->orWhere('olt_dev.name', ''))
                : $filtered->where('olt_dev.name', $olt);
        }

        $page = $filtered
            ->orderBy('radacct.acctstarttime', 'desc')
            ->orderBy('radacct.radacctid', 'desc')
            ->paginate($perPage);

        $rows = collect($page->items());

        // Lifetime usage for the visible rows only: one grouped read over the
        // (username, start, in, out) covering index, instead of one per live row.
        $lifetime = $rows->isEmpty() ? collect() : DB::table('radacct')
            ->whereIn('username', $rows->pluck('username')->unique()->all())
            ->groupBy('username')
            ->selectRaw('username, SUM(COALESCE(acctinputoctets, 0) + COALESCE(acctoutputoctets, 0)) as bytes')
            ->pluck('bytes', 'username');
        foreach (DB::table('radacct_usage_rollup')->whereIn('username', $rows->pluck('username')->unique()->all())
            ->selectRaw('username, input_octets + output_octets as bytes')->pluck('bytes', 'username') as $name => $bytes) {
            $lifetime[$name] = (int) ($lifetime[$name] ?? 0) + (int) $bytes;
        }

        $resolveNasName = $this->nasNameResolver();
        $sessions = $rows->map(function ($s) use ($lifetime, $resolveNasName) {
            $s->session_time = (int) ($s->session_time ?? 0);
            $s->input_bytes = (int) ($s->input_bytes ?? 0);
            $s->output_bytes = (int) ($s->output_bytes ?? 0);
            $s->total_bytes = max(
                (int) ($lifetime[$s->username] ?? 0),
                (int) ($s->total_bytes ?? 0),
                (int) ($s->voucher_daily_used_bytes ?? 0),
            );
            unset($s->voucher_daily_used_bytes);
            $s->is_stale_session = (bool) ($s->is_stale_session ?? false);
            $s->is_walled_garden = (bool) ($s->is_walled_garden ?? false);
            $s->nas_name = $s->nas_name ?: $resolveNasName($s->nas_ip ?? null);

            return $s;
        })->values();

        $user = $request->user();
        $cacheKey = 'online-users:summary:'.md5(json_encode([
            $user?->id,
            $user?->role,
            trim((string) $request->query('search', '')),
            $walledMode,
        ]));
        $overview = \Illuminate\Support\Facades\Cache::remember(
            $cacheKey,
            now()->addSeconds(30),
            fn () => $this->onlineOverview($scoped, $nasExpr, $resolveNasName, $walledMode)
        );

        return $this->ok([
            'count' => $page->total(),
            'sessions' => $sessions,
            'pagination' => [
                'current_page' => $page->currentPage(),
                'last_page' => $page->lastPage(),
                'per_page' => $page->perPage(),
                'total' => $page->total(),
                'from' => $page->firstItem() ?? 0,
                'to' => $page->lastItem() ?? 0,
            ],
            'summary' => $overview['summary'],
            'facets' => $overview['facets'],
        ]);
    }

    /**
     * Totals and filter-dropdown counts across every live session in scope.
     * Selects a handful of narrow columns (no joins' worth of payload) so even
     * ten thousand rows is a small read.
     */
    private function onlineOverview(\Illuminate\Database\Query\Builder $scoped, string $nasExpr, callable $resolveNasName, bool $walledMode = false): array
    {
        $all = (clone $scoped)->cloneWithout(['columns'])->select(
            'radacct.username',
            DB::raw('CASE WHEN pc.id IS NOT NULL THEN 1 ELSE 0 END as is_pppoe'),
            DB::raw("{$nasExpr} as nas_ip"),
            DB::raw($this->walledGardenSql().' as is_walled_garden'),
            DB::raw($this->staleSql().' as is_stale'),
            'olt_dev.name as olt_name',
            DB::raw('COALESCE(radacct.acctinputoctets, 0) + COALESCE(radacct.acctoutputoctets, 0) as session_bytes'),
            DB::raw('COALESCE(vouchers.daily_used_bytes, 0) as daily_bytes'),
        )->get();

        // Totals and volumes cover online sessions only: walled-garden sessions
        // are connected but have no internet access, so they get their own count.
        // The NAS/OLT dropdowns follow whichever list is on screen.
        $rows = $all->where('is_walled_garden', 0)->values();
        $walledRows = $all->where('is_walled_garden', 1)->values();
        $facetRows = $walledMode ? $walledRows : $rows;

        $lifetime = [];
        foreach ($rows->pluck('username')->unique()->chunk(1000) as $chunk) {
            foreach (DB::table('radacct')
                ->whereIn('username', $chunk->all())
                ->groupBy('username')
                ->selectRaw('username, SUM(COALESCE(acctinputoctets, 0) + COALESCE(acctoutputoctets, 0)) as bytes')
                ->pluck('bytes', 'username') as $name => $bytes) {
                $lifetime[$name] = (int) $bytes;
            }
            // Sessions already archived by radius:prune-accounting still count.
            foreach (DB::table('radacct_usage_rollup')->whereIn('username', $chunk->all())
                ->selectRaw('username, input_octets + output_octets as bytes')->pluck('bytes', 'username') as $name => $bytes) {
                $lifetime[$name] = ($lifetime[$name] ?? 0) + (int) $bytes;
            }
        }

        $hotspotBytes = 0;
        $pppoeBytes = 0;
        $nas = [];
        $olts = [];
        $noOlt = 0;
        foreach ($rows as $r) {
            // Same GREATEST() the row-level total_bytes uses.
            $bytes = max($lifetime[$r->username] ?? 0, (int) $r->session_bytes, (int) $r->daily_bytes);
            $r->is_pppoe ? $pppoeBytes += $bytes : $hotspotBytes += $bytes;
        }
        foreach ($facetRows as $r) {
            if ($r->nas_ip) {
                $nas[$r->nas_ip] = ($nas[$r->nas_ip] ?? 0) + 1;
            }
            if (is_string($r->olt_name) && trim($r->olt_name) !== '') {
                $olts[trim($r->olt_name)] = ($olts[trim($r->olt_name)] ?? 0) + 1;
            } else {
                $noOlt++;
            }
        }

        $nasNames = DB::table('nas_devices')
            ->selectRaw('nasname, COALESCE(NULLIF(name, \'\'), shortname) as label')
            ->orderBy('id')->pluck('label', 'nasname');

        $nasFacet = [];
        foreach ($nas as $ip => $count) {
            $nasFacet[] = ['ip' => $ip, 'name' => $nasNames[$ip] ?? $resolveNasName($ip) ?? $ip, 'count' => $count];
        }
        usort($nasFacet, fn ($a, $b) => strcasecmp($a['name'], $b['name']));

        $oltFacet = [];
        foreach ($olts as $name => $count) {
            $oltFacet[] = ['name' => $name, 'count' => $count];
        }
        usort($oltFacet, fn ($a, $b) => strcasecmp($a['name'], $b['name']));

        return [
            'summary' => [
                'total' => $rows->count(),
                'hotspot' => $rows->where('is_pppoe', 0)->count(),
                'pppoe' => $rows->where('is_pppoe', 1)->count(),
                'stale' => $rows->where('is_stale', 1)->count(),
                'walled_garden' => $walledRows->count(),
                'unique_nas' => $rows->pluck('nas_ip')->filter()->unique()->count(),
                'unique_olt' => $rows->map(fn ($r) => is_string($r->olt_name) ? trim($r->olt_name) : '')->filter()->unique()->count(),
                'volume_bytes' => $hotspotBytes + $pppoeBytes,
                'hotspot_volume_bytes' => $hotspotBytes,
                'pppoe_volume_bytes' => $pppoeBytes,
            ],
            'facets' => [
                'nas' => $nasFacet,
                'olt' => $oltFacet,
                'olt_unassigned' => $noOlt,
            ],
        ];
    }

    /**
     * Builds an IP -> friendly router name lookup from the live clients.conf, for
     * naming the gateway a session arrived on. Exact ipaddr entries win; otherwise
     * the narrowest matching CIDR does. Broad stanzas are ignored entirely — a
     * blanket allowance like docker_net (172.16.0.0/12) names a network, not a
     * router, so labelling a session with it would be worse than showing the
     * plain IP. Returns null when nothing device-scale covers the address.
     */
    private function nasNameResolver(): callable
    {
        // A stanza covering more than ~1k addresses is a network allowance.
        $deviceScalePrefix = 22;

        $exact = [];
        $ranges = [];

        foreach ($this->clientsConf->parse() as $client) {
            $addr = $client['ipaddr'] ?? '';
            if ($addr === '') {
                continue;
            }

            if (str_contains($addr, '/')) {
                [$net, $bits] = explode('/', $addr, 2);
                $net = ip2long($net);
                $bits = max(0, min(32, (int) $bits));
                if ($net !== false && $bits >= $deviceScalePrefix) {
                    $ranges[] = ['net' => $net, 'bits' => $bits, 'name' => $client['name']];
                }
            } elseif (!isset($exact[$addr])) {
                $exact[$addr] = $client['name'];
            }
        }

        usort($ranges, fn ($a, $b) => $b['bits'] <=> $a['bits']);

        return function (?string $ip) use ($exact, $ranges): ?string {
            if (!$ip) {
                return null;
            }
            if (isset($exact[$ip])) {
                return $exact[$ip];
            }

            $long = ip2long($ip);
            if ($long === false) {
                return null;
            }

            foreach ($ranges as $range) {
                $mask = $range['bits'] === 0 ? 0 : -1 << (32 - $range['bits']);
                if (($long & $mask) === ($range['net'] & $mask)) {
                    return $range['name'];
                }
            }

            return null;
        };
    }

    /**
     * Live data usage statistics and historical chart series for a given session / subscriber.
     * Supports ranges: today, yesterday, 7d, 15d, 35d.
     */
    public function sessionUsage(Request $request): JsonResponse
    {
        $username = $request->query('username');
        if (!$username) {
            return $this->fail('Username is required.', 422);
        }

        $range = strtolower($request->query('range', 'today'));
        if (!in_array($range, ['today', 'yesterday', '7d', '15d', '35d'])) {
            $range = 'today';
        }

        $user = $request->user();

        // 1. Resolve subscriber / voucher metadata
        $pppoe = DB::table('pppoe_customers')
            ->leftJoin('internet_plans', 'internet_plans.id', '=', 'pppoe_customers.plan_id')
            ->where('pppoe_customers.username', $username)
            ->select([
                'pppoe_customers.id',
                'pppoe_customers.username',
                'pppoe_customers.full_name',
                'pppoe_customers.reseller_id',
                'pppoe_customers.owner_id',
                'pppoe_customers.mac_address',
                'pppoe_customers.nas_ip',
                'pppoe_customers.status',
                'pppoe_customers.activated_at',
                'internet_plans.name as plan_name',
            ])
            ->first();

        $voucher = null;
        if (!$pppoe) {
            $voucher = DB::table('vouchers')
                ->leftJoin('internet_plans', 'internet_plans.id', '=', 'vouchers.plan_id')
                ->where('vouchers.username', $username)
                ->orWhere('vouchers.code', $username)
                ->select([
                    'vouchers.id',
                    'vouchers.code',
                    'vouchers.username',
                    'vouchers.customer_username',
                    'vouchers.reseller_id',
                    'vouchers.seller_id',
                    'vouchers.owner_id',
                    'vouchers.mac_address',
                    'vouchers.nas_ip',
                    'vouchers.status',
                    'vouchers.activated_at',
                    'internet_plans.name as plan_name',
                ])
                ->first();
        }

        // Authorization scoping check
        if ($user && !$user->isAdmin()) {
            $authorized = false;
            if ($user->role === 'reseller') {
                if ($pppoe && ($pppoe->reseller_id == $user->id || $pppoe->owner_id == $user->id)) {
                    $authorized = true;
                } elseif ($voucher && ($voucher->reseller_id == $user->id || $voucher->owner_id == $user->id) && empty($voucher->seller_id)) {
                    $authorized = true;
                }
            } elseif ($user->role === 'seller') {
                if ($voucher && ($voucher->seller_id == $user->id || $voucher->owner_id == $user->id)) {
                    $authorized = true;
                }
            }

            if (!$authorized) {
                return $this->fail('You are not authorized to view usage for this subscriber.', 403);
            }
        }

        $radacctUsername = $pppoe ? $pppoe->username : ($voucher ? $voucher->username : $username);
        $resolveNasName = $this->nasNameResolver();

        // 2. Fetch latest active/recent session
        $liveSession = DB::table('radacct')
            ->where('username', $radacctUsername)
            ->orderBy('radacctid', 'desc')
            ->first();

        $customerName = $pppoe ? $pppoe->full_name : ($voucher ? ($voucher->customer_username ?: $voucher->code) : $username);
        $userId = $pppoe ? $pppoe->username : ($voucher ? $voucher->code : $username);
        $planName = $pppoe ? ($pppoe->plan_name ?: 'PPPoE Plan') : ($voucher ? ($voucher->plan_name ?: 'Hotspot Plan') : 'Standard');
        $loginIp = $liveSession?->framedipaddress ?: ($pppoe?->nas_ip ?: ($voucher?->nas_ip ?: 'Dynamic'));
        $startTime = $liveSession?->acctstarttime ?: ($pppoe?->activated_at ?: ($voucher?->activated_at ?: null));
        $callerId = $liveSession?->callingstationid ?: ($pppoe?->mac_address ?: ($voucher?->mac_address ?: 'Active'));
        $nasIp = $liveSession?->nasipaddress ?: null;
        $nasName = $nasIp ? ($resolveNasName($nasIp) ?: $nasIp) : 'Primary Gateway';

        // 3. Determine time boundaries and interval keys using local Nepal timezone (Asia/Kathmandu)
        $tz = 'Asia/Kathmandu';
        $nowNpt = \Illuminate\Support\Carbon::now($tz);
        $buckets = [];
        $queryStart = null;
        $queryEnd = null;

        if ($range === 'today') {
            $todayStartNpt = $nowNpt->copy()->startOfDay();
            $queryStart = $todayStartNpt->copy()->setTimezone('UTC')->toDateTimeString();
            $queryEnd = $nowNpt->copy()->setTimezone('UTC')->toDateTimeString();

            // 24 hours in local Nepal time (00:00 to 23:00)
            for ($h = 0; $h <= 23; $h++) {
                $timeSlot = $todayStartNpt->copy()->addHours($h);
                $key = $timeSlot->format('Y-m-d H:00:00');
                $label = $timeSlot->format('H:i');
                $buckets[$key] = [
                    'timestamp' => $key,
                    'label' => $label,
                    'download_bytes' => 0,
                    'upload_bytes' => 0,
                ];
            }
        } elseif ($range === 'yesterday') {
            $yesterdayStartNpt = $nowNpt->copy()->subDay()->startOfDay();
            $yesterdayEndNpt = $nowNpt->copy()->subDay()->endOfDay();
            $queryStart = $yesterdayStartNpt->copy()->setTimezone('UTC')->toDateTimeString();
            $queryEnd = $yesterdayEndNpt->copy()->setTimezone('UTC')->toDateTimeString();

            for ($h = 0; $h <= 23; $h++) {
                $timeSlot = $yesterdayStartNpt->copy()->addHours($h);
                $key = $timeSlot->format('Y-m-d H:00:00');
                $label = $timeSlot->format('H:i');
                $buckets[$key] = [
                    'timestamp' => $key,
                    'label' => $label,
                    'download_bytes' => 0,
                    'upload_bytes' => 0,
                ];
            }
        } else {
            $daysCount = match ($range) {
                '7d' => 7,
                '15d' => 15,
                '35d' => 35,
                default => 35,
            };
            $startDaysNpt = $nowNpt->copy()->subDays($daysCount - 1)->startOfDay();
            $queryStart = $startDaysNpt->copy()->setTimezone('UTC')->toDateTimeString();
            $queryEnd = $nowNpt->copy()->setTimezone('UTC')->toDateTimeString();

            for ($i = $daysCount - 1; $i >= 0; $i--) {
                $daySlot = $nowNpt->copy()->subDays($i);
                $key = $daySlot->format('Y-m-d');
                $label = $daySlot->format('d M');
                $buckets[$key] = [
                    'timestamp' => $key,
                    'label' => $label,
                    'download_bytes' => 0,
                    'upload_bytes' => 0,
                ];
            }
        }

        // 4. Query radacct rows for the user in the window (radacct stores UTC)
        $rows = DB::table('radacct')
            ->where('username', $radacctUsername)
            ->where(function ($q) use ($queryStart, $queryEnd) {
                $q->whereBetween('acctstarttime', [$queryStart, $queryEnd])
                  ->orWhere(function ($sq) use ($queryStart) {
                      $sq->where('acctstarttime', '<=', $queryStart)
                         ->where(function ($eq) use ($queryStart) {
                             $eq->whereNull('acctstoptime')
                                ->orWhere('acctstoptime', '>=', $queryStart);
                         });
                  });
            })
            ->orderBy('acctstarttime')
            ->get([
                'radacctid', 'acctstarttime', 'acctstoptime', 'acctsessiontime',
                'acctinputoctets', 'acctoutputoctets', 'nasipaddress', 'framedipaddress',
                'callingstationid', 'acctterminatecause',
            ]);

        $rangeTotalDownload = 0;
        $rangeTotalUpload = 0;

        foreach ($rows as $r) {
            $up = (int) ($r->acctinputoctets ?? 0);
            $down = (int) ($r->acctoutputoctets ?? 0);

            $rangeTotalDownload += $down;
            $rangeTotalUpload += $up;

            $startTimeCarbon = $r->acctstarttime
                ? \Illuminate\Support\Carbon::parse($r->acctstarttime, 'UTC')->setTimezone($tz)
                : null;
            if (!$startTimeCarbon) {
                continue;
            }

            if ($range === 'today' || $range === 'yesterday') {
                $bucketKey = $startTimeCarbon->format('Y-m-d H:00:00');
            } else {
                $bucketKey = $startTimeCarbon->format('Y-m-d');
            }

            if (isset($buckets[$bucketKey])) {
                $buckets[$bucketKey]['download_bytes'] += $down;
                $buckets[$bucketKey]['upload_bytes'] += $up;
            }
        }

        $bytesPerGb = 1073741824;
        $bytesPerMb = 1048576;

        $points = [];
        foreach ($buckets as $b) {
            $dBytes = $b['download_bytes'];
            $uBytes = $b['upload_bytes'];
            $tBytes = $dBytes + $uBytes;

            $points[] = [
                'timestamp' => $b['timestamp'],
                'label' => $b['label'],
                'download_bytes' => $dBytes,
                'upload_bytes' => $uBytes,
                'total_bytes' => $tBytes,
                'download_gb' => round($dBytes / $bytesPerGb, 3),
                'upload_gb' => round($uBytes / $bytesPerGb, 3),
                'total_gb' => round($tBytes / $bytesPerGb, 3),
                'download_mb' => round($dBytes / $bytesPerMb, 2),
                'upload_mb' => round($uBytes / $bytesPerMb, 2),
                'total_mb' => round($tBytes / $bytesPerMb, 2),
            ];
        }

        // 5. Fetch recent session logs (all-time, limited to 100 for the log modal)
        $sessionLogs = DB::table('radacct')
            ->where('username', $radacctUsername)
            ->orderBy('radacctid', 'desc')
            ->limit(100)
            ->get()
            ->map(function ($s) use ($resolveNasName, $bytesPerGb) {
                $down = (int) ($s->acctoutputoctets ?? 0);
                $up = (int) ($s->acctinputoctets ?? 0);
                $tot = $down + $up;
                $nasName = $s->nasipaddress ? ($resolveNasName($s->nasipaddress) ?: $s->nasipaddress) : 'Unknown';

                return [
                    'id' => $s->radacctid,
                    'start_time' => $s->acctstarttime,
                    'stop_time' => $s->acctstoptime,
                    'session_time' => (int) ($s->acctsessiontime ?? 0),
                    'download_bytes' => $down,
                    'upload_bytes' => $up,
                    'total_bytes' => $tot,
                    'download_gb' => round($down / $bytesPerGb, 3),
                    'upload_gb' => round($up / $bytesPerGb, 3),
                    'total_gb' => round($tot / $bytesPerGb, 3),
                    'ip_address' => $s->framedipaddress ?: '—',
                    'caller_id' => $s->callingstationid ?: '—',
                    'nas_ip' => $s->nasipaddress ?: '—',
                    'nas_name' => $nasName,
                    'terminate_cause' => $s->acctterminatecause ?: ($s->acctstoptime ? 'User-Request' : 'Online'),
                    'is_online' => $s->acctstoptime === null,
                ];
            });

        return $this->ok([
            'customer' => $customerName,
            'user_id' => $userId,
            'plan' => $planName,
            'login_ip' => $loginIp,
            'start_time' => $startTime,
            'caller_id' => $callerId,
            'nas_ip' => $nasIp,
            'nas_name' => $nasName,
            'is_online' => $liveSession ? ($liveSession->acctstoptime === null) : false,
            'range' => $range,
            'totals' => [
                'download_bytes' => $rangeTotalDownload,
                'upload_bytes' => $rangeTotalUpload,
                'total_bytes' => $rangeTotalDownload + $rangeTotalUpload,
                'download_gb' => round($rangeTotalDownload / $bytesPerGb, 2),
                'upload_gb' => round($rangeTotalUpload / $bytesPerGb, 2),
                'total_gb' => round(($rangeTotalDownload + $rangeTotalUpload) / $bytesPerGb, 2),
            ],
            'points' => $points,
            'sessions' => $sessionLogs,
        ]);
    }

    /** Disconnect a live session by username using CoA. */
    public function disconnectUser(Request $request): JsonResponse
    {
        $data = $request->validate([
            'username' => ['required', 'string'],
        ]);

        $user = $request->user();
        if ($user && ! $user->isAdmin()) {
            $username = $data['username'];
            $isAuthorized = false;
            if ($user->role === 'reseller') {
                $isAuthorized = DB::table('vouchers')
                    ->where('username', $username)
                    ->where(fn ($q) => $q->where('reseller_id', $user->id)->orWhere('owner_id', $user->id))
                    ->whereNull('seller_id')
                    ->exists()
                    || DB::table('pppoe_customers')
                    ->where('username', $username)
                    ->where(fn ($q) => $q->where('reseller_id', $user->id)->orWhere('owner_id', $user->id))
                    ->exists();
            } elseif ($user->role === 'seller') {
                $isAuthorized = DB::table('vouchers')
                    ->where('username', $username)
                    ->where(fn ($q) => $q->where('seller_id', $user->id)->orWhere('owner_id', $user->id))
                    ->exists();
            }

            if (! $isAuthorized) {
                return $this->fail('You are not authorized to disconnect this session.', 403);
            }
        }

        $results = $this->coa->disconnectUsername($data['username']);

        $disconnected = array_filter($results, fn ($r) => $r['status'] === 'disconnected');
        $skipped      = array_filter($results, fn ($r) => $r['status'] === 'skipped');
        $failed       = array_filter($results, fn ($r) => $r['status'] === 'failed');

        // All sessions were skipped (NAS not registered) or failed (CoA NAK/timeout)
        if (count($disconnected) === 0) {
            $firstBadResult = array_values(array_merge($skipped, $failed))[0] ?? [];
            $reason = $firstBadResult['reason'] ?? 'CoA disconnect did not succeed.';
            $status = !empty($skipped) ? 'skipped' : 'failed';

            return $this->fail(
                "Disconnect {$status} for '{$data['username']}': {$reason}",
                422,
                ['results' => $results]
            );
        }

        // Partial success — some sessions disconnected, others failed
        if (count($failed) > 0 || count($skipped) > 0) {
            return $this->ok(
                ['results' => $results],
                "Partial disconnect for '{$data['username']}': "
                    . count($disconnected) . ' disconnected, '
                    . count($failed) . ' failed, '
                    . count($skipped) . ' skipped.'
            );
        }

        // The row stays in radacct until the NAS sends its Accounting-Stop, so the
        // session can linger in this list for a few seconds after a confirmed ACK.
        return $this->ok(
            ['results' => $results],
            "Disconnected '{$data['username']}' — the router acknowledged the request. "
                . 'It clears from this list once the router reports the session stop.'
        );
    }

    /** Get FreeRADIUS server status and stats (admin only). */
    public function status(): JsonResponse
    {
        $dbConnected = false;
        try {
            DB::table('radcheck')->count();
            $dbConnected = true;
        } catch (Exception $e) {}

        $credentialsCount = DB::table('radcheck')->count();
        // Same liveness rule as the online-users list, so the status badge and
        // the list it links to can never disagree.
        $activeSessionsCount = OnlineSession::scopeOnline(DB::table('radacct'))->distinct()->count('username');

        // FreeRADIUS runs on the Docker host (systemd), not as a compose
        // service, since 2026-07-25 — reach it via the host-gateway alias.
        $host = env('RADIUS_HOST', 'host.docker.internal');
        $port = (int) env('RADIUS_PORT', 1812);

        // Send a real RADIUS Status-Server packet (code 12) and wait for a
        // response. A bare fsockopen/stream_socket_client on UDP always
        // "succeeds" immediately (UDP is connectionless), so the only reliable
        // liveness check is actually writing a packet and reading back a reply.
        //
        // The `docker_networks` client in clients.conf has
        // require_message_authenticator = yes (same as the NAS clients would
        // for RFC 5997), so a Status-Server packet with no attributes is
        // silently dropped — it must carry a signed Message-Authenticator,
        // same as radiusAuthenticate() below.
        $radiusOnline = false;
        try {
            $secret = env('RADIUS_SECRET', 'testing123');
            $fp = @stream_socket_client("udp://$host:$port", $errno, $errstr, 2);
            if ($fp) {
                stream_set_timeout($fp, 2);
                $identifier  = rand(0, 255);
                $authenticator = random_bytes(16);
                // Message-Authenticator (Type 80, length 18, 16-byte HMAC-MD5 placeholder)
                $msgAuthAttr = pack('CC', 80, 18) . str_repeat("\0", 16);
                $length = 20 + strlen($msgAuthAttr);
                // Status-Server packet: code=12
                $packet = pack('CCn', 12, $identifier, $length) . $authenticator . $msgAuthAttr;
                // Sign the whole packet with HMAC-MD5 and splice it into the
                // Message-Authenticator's value (the last 16 bytes).
                $hmac = hash_hmac('md5', $packet, $secret, true);
                $packet = substr($packet, 0, -16) . $hmac;
                fwrite($fp, $packet);
                $response = fread($fp, 256);
                fclose($fp);
                // Any valid RADIUS response (Access-Accept=2, Access-Reject=3,
                // or Status-Server Ack) means the daemon is alive.
                $radiusOnline = ($response !== false && strlen($response) >= 4);
            }
        } catch (Exception $e) {
            $radiusOnline = false;
        }

        return $this->ok([
            'database_connected' => $dbConnected,
            'radius_host' => $host,
            'radius_port' => $port,
            'radius_online' => $radiusOnline,
            'stats' => [
                'credentials' => $credentialsCount,
                'active_sessions' => $activeSessionsCount,
            ]
        ]);
    }

    /** Run a mock Access-Request to test credentials (admin only). */
    public function testAuth(Request $request): JsonResponse
    {
        $data = $request->validate([
            'username' => ['required', 'string'],
            'password' => ['required', 'string'],
            'calling_station_id' => ['nullable', 'string', 'max:64'],
            'nas_ip' => ['nullable', 'ip'],
        ]);

        $host = env('RADIUS_HOST', 'host.docker.internal');
        $port = (int) env('RADIUS_PORT', 1812);
        // Must match the `docker_networks` client's secret in clients.conf —
        // that's the client covering the Docker bridge range this request
        // actually arrives from.
        $secret = env('RADIUS_SECRET', 'testing123');

        try {
            $result = $this->radiusAuthenticate($host, $port, $secret, $data['username'], $data['password'], $data['calling_station_id'] ?? null, $data['nas_ip'] ?? null);
            if ($result['accepted']) {
                return $this->ok([
                    'status' => 'Access-Accept',
                    'message' => $result['reply_message'] ?? 'Authentication succeeded.'
                ], 'Authentication succeeded (Access-Accept).');
            } else {
                return $this->ok([
                    'status' => 'Access-Reject',
                    'message' => $result['reply_message'] ?? 'Authentication failed.'
                ], 'Authentication failed (Access-Reject).');
            }
        } catch (Exception $e) {
            return $this->fail('RADIUS authentication test failed: ' . $e->getMessage(), 500);
        }
    }

    /**
     * Real, live voucher diagnosis — no log-scraping guesswork. Checks the
     * voucher's DB record, whether FreeRADIUS actually has credentials for
     * it (radcheck/radreply), its real connection history (radacct), a
     * targeted grep of the full radius.log for this exact username (not
     * just whatever happens to be in the last N generic lines), and — when
     * safe — fires a real Access-Request at the live RADIUS server to get
     * its actual, current Reply-Message straight from the policy engine.
     *
     * "When safe": the site's post-auth policy stamps activated_at/expires_at
     * and flips status to 'used' on a voucher's FIRST successful login. A
     * live probe against a never-activated voucher would burn its validity
     * window for real, so that case is skipped and explained instead.
     */
    public function diagnoseVoucher(Request $request, string $code): JsonResponse
    {
        $code = trim($code);

        $voucher = DB::table('vouchers')
            ->leftJoin('internet_plans', 'internet_plans.id', '=', 'vouchers.plan_id')
            ->whereRaw('UPPER(vouchers.code) = ?', [strtoupper($code)])
            ->select('vouchers.*', 'internet_plans.name as plan_name')
            ->first();

        // Not a voucher — the same box is used to troubleshoot PPPoE
        // customers, whose login is their username. A PPPoE customer has the
        // same fields the diagnosis reads (status, validity window, MAC/NAS
        // binding, radcheck credentials), so it flows through unchanged.
        $isPppoe = false;
        if (!$voucher) {
            $voucher = DB::table('pppoe_customers')
                ->leftJoin('internet_plans', 'internet_plans.id', '=', 'pppoe_customers.plan_id')
                ->whereRaw('UPPER(pppoe_customers.username) = ?', [strtoupper($code)])
                ->select('pppoe_customers.*', 'internet_plans.name as plan_name', 'internet_plans.selling_price as price')
                ->first();
            if ($voucher) {
                $isPppoe = true;
                $voucher->code = $voucher->username;
            }
        }

        if (!$voucher) {
            return $this->ok([
                'code' => $code,
                'db' => ['exists' => false],
                'overall_status' => 'error',
                'summary' => 'Code does not exist as a voucher or a PPPoE customer. Please verify it.',
            ]);
        }

        $username = $voucher->username;
        $reasons = [];
        $overallStatus = 'success';

        // Ground truth: does FreeRADIUS actually have credentials for this
        // username at all? A missing radcheck row means it can never
        // authenticate regardless of what the vouchers table says.
        $radcheck = DB::table('radcheck')->where('username', $username)->get(['attribute', 'op', 'value']);
        $radreply = DB::table('radreply')->where('username', $username)->get(['attribute', 'op', 'value']);
        $hasCredentials = $radcheck->contains('attribute', 'Cleartext-Password');

        // Real connection history — has this voucher ever actually reached a NAS?
        $recentSessions = DB::table('radacct')
            ->where('username', $username)
            ->orderByDesc('acctstarttime')
            ->limit(5)
            ->get(['acctstarttime', 'acctstoptime', 'acctsessiontime', 'nasipaddress', 'framedipaddress', 'callingstationid', 'acctinputoctets', 'acctoutputoctets']);
        $isOnlineNow = OnlineSession::scopeLive(DB::table('radacct'))->where('username', $username)->exists();

        $isExpired = $voucher->expires_at && now()->greaterThan($voucher->expires_at);

        if ($voucher->status === 'disabled') {
            $overallStatus = 'error';
            $reasons[] = 'Voucher is disabled — it will not authenticate until re-enabled.';
        } elseif ($isExpired) {
            $overallStatus = 'error';
            $reasons[] = 'Voucher has expired (past its validity window).';
        }

        if (!$hasCredentials) {
            $overallStatus = 'error';
            $reasons[] = "No RADIUS credentials found for '{$username}' in radcheck — FreeRADIUS has nothing to check this login against. Regenerate credentials for this voucher.";
        }

        // Live probe — only when it can't cost the voucher its validity window.
        $liveTest = ['ran' => false, 'skipped_reason' => null, 'accepted' => null, 'reply_message' => null];
        if (!$hasCredentials) {
            $liveTest['skipped_reason'] = 'No radcheck credentials to test against.';
        } elseif (!$voucher->activated_at) {
            $liveTest['skipped_reason'] = "Voucher hasn't been activated yet — testing it live would start its validity clock for real (first successful login stamps activated_at/expires_at), consuming the customer's window before they've ever connected. Skipped to avoid that.";
        } else {
            try {
                $host = env('RADIUS_HOST', 'host.docker.internal');
                $port = (int) env('RADIUS_PORT', 1812);
                $secret = env('RADIUS_SECRET', 'testing123');
                // Probe as a real device. Default to the voucher's own bound
                // MAC/NAS so the probe answers the question that matters —
                // "does this card work for the device it is locked to?" — and
                // let ?mac= override it to simulate the customer's current
                // device. Sending nothing made every MAC-bound card fail the
                // probe and logged "device sent )".
                $probeMac = $request->query('mac') ?: $voucher->mac_address;
                $result = $this->radiusAuthenticate($host, $port, $secret, $username, $voucher->password, $probeMac, $voucher->nas_ip);

                $liveTest['ran'] = true;
                $liveTest['accepted'] = $result['accepted'];
                $liveTest['reply_message'] = $result['reply_message'];

                if ($result['accepted']) {
                    $reasons[] = 'Live test just now: RADIUS ACCEPTED this voucher'
                        . ($result['reply_message'] ? " — \"{$result['reply_message']}\"" : '') . '.';
                } else {
                    $overallStatus = 'error';
                    $msg = $result['reply_message'] ?? 'no reason given by the server';
                    $reasons[] = "Live test just now: RADIUS REJECTED this voucher — \"{$msg}\".";
                    if (($voucher->mac_bind || $voucher->nas_ip)
                        && $result['reply_message']
                        && (str_contains($result['reply_message'], 'bound to another MAC address') || str_contains($result['reply_message'], 'not valid on this hotspot'))) {
                        $reasons[] = 'Note: this voucher is locked to a specific device/NAS. The probe was sent as MAC '.($probeMac ?: 'none on record').' — if the customer is on a different device (phones rotate their Wi-Fi MAC), re-run with ?mac=<their MAC> to confirm.';
                    }
                }
            } catch (Exception $e) {
                $liveTest['skipped_reason'] = 'Could not reach the RADIUS server: ' . $e->getMessage();
                $overallStatus = $overallStatus === 'success' ? 'warning' : $overallStatus;
            }
        }

        // Targeted history — grep the WHOLE log for this exact username,
        // not just whatever happens to be in the last N generic lines.
        $logPath = '/var/log/radius/radius.log';
        if (!file_exists($logPath)) {
            $logPath = '/var/log/freeradius/radius.log';
        }
        $logMatches = [];
        if (file_exists($logPath) && is_readable($logPath)) {
            $scan = $this->scanLogFile($logPath, $username, 20);
            $logMatches = array_map(fn ($l) => $this->parseLogLine($l), array_reverse($scan['lines']));
        }

        if (!$reasons) {
            $reasons[] = 'No issues found — voucher is active, has valid RADIUS credentials'
                . ($liveTest['ran'] ? ', and the live authentication test just succeeded.' : '.');
        }

        return $this->ok([
            'code' => $voucher->code,
            'username' => $username,
            'type' => $isPppoe ? 'pppoe' : 'voucher',
            'db' => [
                'exists' => true,
                'status' => $voucher->status,
                'is_expired' => $isExpired,
                'plan_name' => $voucher->plan_name,
                'price' => $voucher->price,
                'activated_at' => $voucher->activated_at,
                'expires_at' => $voucher->expires_at,
                'mac_bind' => (bool) $voucher->mac_bind,
                'nas_ip' => $voucher->nas_ip,
            ],
            'radius_tables' => [
                'has_credentials' => $hasCredentials,
                'radcheck' => $radcheck,
                'radreply' => $radreply,
            ],
            'live_test' => $liveTest,
            'sessions' => [
                'is_online_now' => $isOnlineNow,
                'recent' => $recentSessions,
            ],
            'log_matches' => $logMatches,
            'overall_status' => $overallStatus,
            'summary' => implode(' ', $reasons),
        ]);
    }

    /**
     * Request a FreeRADIUS restart so newly added/edited NAS clients take
     * effect. FreeRADIUS now runs as a host systemd service, not a
     * container we can reach via the Docker API — instead we touch a
     * trigger file that a host-side systemd path-unit watches, which runs
     * `systemctl restart freeradius` on our behalf. The backend never gets
     * more host access than write permission on that one file (plus
     * clients.conf), via a shared group on the bind-mounted paths.
     */
    public function restart(): JsonResponse
    {
        try {
            $this->clientsConf->requestRestart();

            return $this->ok(['restarted' => true], 'FreeRADIUS restart requested.');
        } catch (Exception $e) {
            return $this->fail('Failed to request FreeRADIUS restart: ' . $e->getMessage(), 500);
        }
    }

    /**
     * @return array{accepted: bool, code: int, reply_message: ?string}
     */
    private function radiusAuthenticate(string $host, int $port, string $secret, string $username, string $password, ?string $callingStationId = null, ?string $nasIpAddress = null): array
    {
        $server = "udp://$host:$port";
        $fp = @stream_socket_client($server, $errno, $errstr, 2);
        if (!$fp) {
            throw new Exception("Could not connect to RADIUS server: $errstr ($errno)");
        }

        // Set short timeout so the API doesn't hang if FreeRADIUS is dead.
        stream_set_timeout($fp, 1, 500000);

        $identifier = rand(0, 255);
        $authenticator = random_bytes(16);

        // PAP Password encryption (RFC 2865)
        $passwordLen = strlen($password);
        $paddedPassword = str_pad($password, ceil(max($passwordLen, 1) / 16) * 16, "\0");
        
        $encryptedPassword = '';
        $lastRound = $authenticator;
        for ($i = 0; $i < strlen($paddedPassword); $i += 16) {
            $segment = substr($paddedPassword, $i, 16);
            $hash = md5($secret . $lastRound, true);
            $encryptedSegment = $segment ^ $hash;
            $encryptedPassword .= $encryptedSegment;
            $lastRound = $encryptedSegment;
        }

        // Attributes
        // User-Name (Type 1)
        $userNameAttr = pack('CC', 1, 2 + strlen($username)) . $username;
        // User-Password (Type 2)
        $userPasswordAttr = pack('CC', 2, 2 + strlen($encryptedPassword)) . $encryptedPassword;
        // Message-Authenticator (Type 80, length 18, 16 bytes HMAC-MD5 value)
        $msgAuthAttr = pack('CC', 80, 18) . str_repeat("\0", 16);

        $attrs = $userNameAttr . $userPasswordAttr;

        // Calling-Station-Id (Type 31) — the client device's MAC. Without it
        // %{Calling-Station-Id} expands to an empty string in
        // sites-enabled/default, so the mac_bind gate compares the stored MAC
        // against '' and *always* reports mac_mismatch — the log line reads
        // "device sent )" and the probe condemns a card that the customer's
        // real device would authenticate on just fine.
        if ($callingStationId !== null && $callingStationId !== '') {
            $attrs .= pack('CC', 31, 2 + strlen($callingStationId)) . $callingStationId;
        }

        // NAS-IP-Address (Type 4) — same failure, and worse: the nas_mismatch
        // gate is evaluated BEFORE the MAC one, so an absent NAS IP masks the
        // real reason behind "Voucher not valid on this hotspot."
        if ($nasIpAddress !== null && $nasIpAddress !== '') {
            $packedNasIp = @inet_pton($nasIpAddress);
            if ($packedNasIp !== false && strlen($packedNasIp) === 4) {
                $attrs .= pack('CC', 4, 6) . $packedNasIp;
            }
        }

        // Message-Authenticator MUST stay last: the HMAC below is written back
        // over the final 16 bytes of the packet.
        $attrs .= $msgAuthAttr;
        $length = 20 + strlen($attrs);

        // Access-Request Code is 1
        $packet = pack('CCn', 1, $identifier, $length) . $authenticator . $attrs;

        // Calculate HMAC-MD5 over the whole packet with the shared secret
        $hmac = hash_hmac('md5', $packet, $secret, true);

        // Replace the last 16 bytes of the packet (which is the Message-Authenticator value) with the calculated HMAC
        $packet = substr($packet, 0, -16) . $hmac;

        $sent = @fwrite($fp, $packet);
        if ($sent === false) {
            fclose($fp);
            throw new Exception('Socket send failed.');
        }

        $buf = @fread($fp, 1024);
        fclose($fp);

        if ($buf === false || strlen($buf) < 20) {
            throw new Exception('No response from RADIUS server.');
        }

        $responseHeader = unpack('CCode/CIdentifier/nLength', substr($buf, 0, 4));
        $code = $responseHeader['Code'];
        $totalLen = min($responseHeader['Length'], strlen($buf));

        // Walk the reply's attribute TLVs looking for Reply-Message (type 18)
        // — the actual, human-readable reason the site's policy set, straight
        // from sites-enabled/default (e.g. "This voucher has expired.").
        $replyMessages = [];
        $offset = 20;
        while ($offset + 2 <= $totalLen) {
            $attrType = ord($buf[$offset]);
            $attrLen = ord($buf[$offset + 1]);
            if ($attrLen < 2 || $offset + $attrLen > $totalLen) {
                break;
            }
            if ($attrType === 18) {
                $replyMessages[] = substr($buf, $offset + 2, $attrLen - 2);
            }
            $offset += $attrLen;
        }

        // Code 2 = Access-Accept, Code 3 = Access-Reject
        return [
            'accepted' => $code === 2,
            'code' => $code,
            'reply_message' => $replyMessages ? implode(' ', $replyMessages) : null,
        ];
    }

    /**
     * Case-insensitive scan of the whole log file for $search, keeping only
     * the most recent $limit matching lines (oldest-of-the-kept-set first
     * dropped) — streamed so a multi-gigabyte log never lands in memory.
     *
     * @return array{lines: array<int,string>, total_lines: int, match_count: int}
     *   lines are raw matched text, oldest to newest.
     */
    private function scanLogFile(string $path, string $search, int $limit): array
    {
        $lines = [];
        $totalLines = 0;
        $matchCount = 0;
        $handle = fopen($path, 'r');
        if ($handle === false) {
            return ['lines' => [], 'total_lines' => 0, 'match_count' => 0];
        }

        while (($line = fgets($handle)) !== false) {
            $totalLines++;
            $line = trim($line);
            if ($line === '' || stripos($line, $search) === false) {
                continue;
            }
            $matchCount++;
            $lines[] = $line;
            if (count($lines) > $limit) {
                array_shift($lines);
            }
        }
        fclose($handle);

        return ['lines' => $lines, 'total_lines' => $totalLines, 'match_count' => $matchCount];
    }

    /**
     * Parse one raw FreeRADIUS log line into a structured event.
     * Example: "Sat Jul 18 12:30:15 2026 : Auth: (12) Login OK: [ASMRWRHR] (from client localhost port 0)"
     *
     * @return array{raw:string,timestamp:?string,module:?string,id:?string,status_message:string,username:?string,client:?string,type:string}
     */
    private function parseLogLine(string $rawLine): array
    {
        $pattern = '/^([A-Za-z]{3}\s+[A-Za-z]{3}\s+\d+\s+\d{2}:\d{2}:\d{2}\s+\d{4})\s*:\s*([A-Za-z]+):\s*(?:\((\d+)\)\s+)?(.*?)(?::\s*\[(.*?)\])?\s*(\(from client.*?\))?$/';
        if (!preg_match($pattern, $rawLine, $matches)) {
            return [
                'raw' => $rawLine,
                'timestamp' => null,
                'module' => 'System',
                'id' => null,
                'status_message' => $rawLine,
                'username' => null,
                'client' => null,
                'type' => 'system',
            ];
        }

        $statusMsg = $matches[4] ?? '';
        $client = ($matches[6] ?? '') ?: null;

        $type = 'info';
        if (str_contains($statusMsg, 'Login OK') || str_contains($statusMsg, 'OK')) {
            $type = 'success';
        } elseif (str_contains($statusMsg, 'Login incorrect') || str_contains($statusMsg, 'Invalid user') || str_contains($statusMsg, 'Reject') || str_contains($statusMsg, 'mismatch') || str_contains($statusMsg, 'not found')) {
            $type = 'reject';
        }

        return [
            'raw' => $rawLine,
            'timestamp' => $matches[1] ?? null,
            'module' => $matches[2] ?? null,
            'id' => ($matches[3] ?? '') ?: null,
            'status_message' => $statusMsg,
            'username' => ($matches[5] ?? '') ?: null,
            'client' => $client ? trim(str_replace(['(from client ', ')'], '', $client)) : null,
            'type' => $type,
        ];
    }

    /** Fetch FreeRADIUS authentication logs with brute-force warnings (admin only). */
    public function authLogs(Request $request): JsonResponse
    {
        $query = DB::table('radpostauth');

        // Filter by username
        if ($request->filled('username')) {
            $query->where('username', 'like', '%' . $request->input('username') . '%');
        }

        // Filter by reply status (Access-Accept, Access-Reject)
        if ($request->filled('reply')) {
            $query->where('reply', $request->input('reply'));
        }

        // Failed attempts in last 24h
        $failed24h = DB::table('radpostauth')
            ->where('reply', 'Access-Reject')
            ->where('authdate', '>=', now()->subDay())
            ->count();

        // Brute-force warnings (usernames with > 5 failures in last 5 minutes)
        $bruteForce = DB::table('radpostauth')
            ->select('username', DB::raw('count(*) as failures'))
            ->where('reply', 'Access-Reject')
            ->where('authdate', '>=', now()->subMinutes(5))
            ->groupBy('username')
            ->having('failures', '>', 5)
            ->get();

        $logs = $query->orderBy('authdate', 'desc')->paginate(10);

        return $this->ok([
            'failed_24h' => $failed24h,
            'brute_force' => $bruteForce,
            'logs' => $logs->items(),
            'meta' => [
                'current_page' => $logs->currentPage(),
                'last_page' => $logs->lastPage(),
                'from' => $logs->firstItem(),
                'to' => $logs->lastItem(),
                'total' => $logs->total(),
            ]
        ]);
    }

    /** Retrieve the real, live clients.conf contents and parsed clients (admin only). */
    public function clientsConfig(): JsonResponse
    {
        $path = $this->clientsConf->path();
        $content = file_exists($path) ? file_get_contents($path) : '';

        // Admin-managed devices (from the NAS Devices tab) carry a
        // "{name}_{id}" block name; anything else is a hand-maintained
        // static client (localhost, docker_networks, Mikrotik test clients).
        $parsed = array_map(
            fn ($c) => $c + ['source' => preg_match('/_\d+$/', $c['name']) ? 'database' : 'config_file'],
            $this->clientsConf->parse(),
        );

        return $this->ok([
            'raw' => $content,
            'parsed' => $parsed,
        ]);
    }

    /** Fetch freeradius server log file contents. */
    public function serverLog(Request $request): JsonResponse
    {
        $path = '/var/log/radius/radius.log';
        if (!file_exists($path)) {
            $path = '/var/log/freeradius/radius.log';
        }

        if (!file_exists($path) || !is_readable($path)) {
            return $this->ok([
                'exists' => false,
                'path' => $path,
                'content' => '',
                'message' => 'FreeRADIUS log file not found or not readable.'
            ]);
        }

        $limit = $request->integer('limit', 500);
        $search = trim((string) $request->query('search', ''));
        $lines = [];
        $matchCount = 0;

        try {
            if ($search !== '') {
                // Case-insensitive scan of the whole file, equivalent to
                // `grep -i "<search>" radius.log` — streamed so a
                // multi-gigabyte log never lands in memory; only the most
                // recent $limit matches are kept.
                $scan = $this->scanLogFile($path, $search, $limit);
                $lines = $scan['lines'];
                $totalLines = $scan['total_lines'];
                $matchCount = $scan['match_count'];
            } else {
                $file = new \SplFileObject($path, 'r');
                $file->seek(PHP_INT_MAX);
                $totalLines = $file->key();

                $start = max(0, $totalLines - $limit);
                $file->seek($start);

                while (!$file->eof()) {
                    $line = $file->fgets();
                    if ($line !== false && trim($line) !== '') {
                        $lines[] = trim($line);
                    }
                }
            }
        } catch (Exception $e) {
            return $this->fail('Failed reading log file: ' . $e->getMessage(), 500);
        }

        // Parse lines into structured log events
        $parsedLogs = array_map(fn ($rawLine) => $this->parseLogLine($rawLine), array_reverse($lines));

        return $this->ok([
            'exists' => true,
            'path' => $path,
            'total_lines' => $totalLines,
            'search' => $search !== '' ? $search : null,
            'match_count' => $search !== '' ? $matchCount : null,
            'truncated' => $search !== '' && $matchCount > count($lines),
            'content' => implode("\n", $lines),
            'logs' => $parsedLogs
        ]);
    }
}
