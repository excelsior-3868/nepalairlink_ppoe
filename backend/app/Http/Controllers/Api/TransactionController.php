<?php

namespace App\Http\Controllers\Api;

use App\Http\Controllers\Controller;
use App\Models\User;
use Illuminate\Http\JsonResponse;
use Illuminate\Http\Request;
use Illuminate\Support\Facades\DB;

class TransactionController extends Controller
{
    /**
     * Unified transaction feed across wallet, GB, PPPoE new-subscriber/recharge and payment ledgers.
     *
     * Visibility follows the user hierarchy: admin sees everything, a reseller
     * sees itself + its own sellers, and a seller sees only its own rows.
     */
    public function index(Request $request): JsonResponse
    {
        $actor = $request->user();
        $userId = $request->input('user_id');
        $isAdmin = $actor->isAdmin();
        $scopeIds = null;

        if ($userId) {
            $userId = (int) $userId;
            if (!$isAdmin) {
                $visibleIds = User::query()->visibleTo($actor)->pluck('id')->all();
                if (! in_array($userId, $visibleIds)) {
                    return $this->fail('Unauthorized access to user transaction history.', 403);
                }
            }
            $scopeIds = [$userId];
        } else {
            if (!$isAdmin) {
                $scopeIds = User::query()->visibleTo($actor)->pluck('id')->all();
            }
        }

        $source = $request->input('source'); // wallet | gb | new_subscriber | recharge | payment | null (all, excluding wallet)

        $parts = [];

        if ($source === 'wallet') {
            $q = DB::table('wallet_transactions')
                ->selectRaw("'wallet' as source, id as source_id, type as txn_type, amount, 'rs' as unit, balance_after, user_id as account_id, from_user_id, to_user_id, reference, note, NULL as status, created_at");
            if ($scopeIds !== null) {
                $q->whereIn('user_id', $scopeIds);
            }
            $parts[] = $q;
        }

        if ((! $source && ! $request->boolean('exclude_gb')) || $source === 'gb') {
            $q = DB::table('gb_transactions')
                ->selectRaw("'gb' as source, id as source_id, type as txn_type, gb_amount as amount, 'gb' as unit, balance_after, user_id as account_id, from_user_id, to_user_id, reference, note, NULL as status, created_at");
            if ($scopeIds !== null) {
                $q->whereIn('user_id', $scopeIds);
            }
            $parts[] = $q;
        }

        // PPPoE money-in: what each new subscriber was registered for, and every
        // recharge. Admin sees all; a reseller sees subscribers it owns or is
        // assigned (same rule as the PPPoE sales summary); a seller has none.
        $pppoeScope = function ($q) use ($actor, $userId, $isAdmin) {
            if ($userId) {
                $q->where(fn ($w) => $w->where('pc.reseller_id', $userId)->orWhere('pc.owner_id', $userId));
            } elseif ($actor->isReseller()) {
                $q->where(fn ($w) => $w->where('pc.reseller_id', $actor->id)->orWhere('pc.owner_id', $actor->id));
            } elseif (! $isAdmin) {
                $q->whereRaw('1 = 0');
            }

            return $q;
        };

        if (! $source || $source === 'new_subscriber') {
            $parts[] = $pppoeScope(
                DB::table('pppoe_customers as pc')
                    ->join('internet_plans as p', 'p.id', '=', 'pc.plan_id')
                    ->selectRaw("'new_subscriber' as source, pc.id as source_id, 'registration' as txn_type, COALESCE(pc.contract_price, p.selling_price, 0) as amount, 'rs' as unit, NULL as balance_after, COALESCE(pc.reseller_id, pc.owner_id) as account_id, NULL as from_user_id, NULL as to_user_id, pc.username as reference, CONCAT_WS(' · ', pc.full_name, p.name) as note, NULL as status, pc.created_at as created_at")
            );
        }

        if (! $source || $source === 'recharge') {
            $parts[] = $pppoeScope(
                DB::table('pppoe_recharges as pr')
                    ->join('pppoe_customers as pc', 'pc.id', '=', 'pr.customer_id')
                    ->join('internet_plans as p', 'p.id', '=', 'pr.plan_id')
                    ->selectRaw("'recharge' as source, pr.id as source_id, 'recharge' as txn_type, pr.price as amount, 'rs' as unit, NULL as balance_after, COALESCE(pr.collected_by, pr.reseller_id, pr.owner_id) as account_id, NULL as from_user_id, NULL as to_user_id, pc.username as reference, CONCAT_WS(' · ', pc.full_name, p.name) as note, NULL as status, pr.created_at as created_at")
            );
        }

        if ($source === 'payment') {
            $q = DB::table('payments')
                ->selectRaw("'payment' as source, id as source_id, 'payment' as txn_type, amount, 'rs' as unit, NULL as balance_after, sender_id as account_id, sender_id as from_user_id, receiver_id as to_user_id, NULL as reference, note, NULL as status, payment_date as created_at");
            if ($scopeIds !== null) {
                $q->where(fn ($sub) => $sub->whereIn('sender_id', $scopeIds)->orWhereIn('receiver_id', $scopeIds));
            }
            $parts[] = $q;
        }

        if (empty($parts)) {
            return $this->fail('Invalid transaction source filter.', 422);
        }

        $union = array_shift($parts);
        foreach ($parts as $part) {
            $union->unionAll($part);
        }

        $paginated = DB::query()
            ->fromSub($union, 't')
            ->when($request->query('from_date'), fn ($q, $d) => $q->whereDate('created_at', '>=', $d))
            ->when($request->query('to_date'), fn ($q, $d) => $q->whereDate('created_at', '<=', $d))
            ->orderByDesc('created_at')
            ->orderByDesc('source_id')
            ->paginate($request->integer('per_page', 20));

        // Resolve usernames for the accounts referenced on this page.
        $rows = collect($paginated->items());
        $ids = $rows->flatMap(fn ($r) => [$r->account_id, $r->from_user_id, $r->to_user_id])
            ->filter()
            ->unique()
            ->values();
        $names = User::whereIn('id', $ids)->pluck('username', 'id');

        $paginated->setCollection($rows->map(fn ($r) => [
            'id' => $r->source . '-' . $r->source_id,
            'source' => $r->source,
            'type' => $r->txn_type,
            'amount' => (float) $r->amount,
            'unit' => $r->unit,
            'balance_after' => $r->balance_after !== null ? (float) $r->balance_after : null,
            'account' => $names[$r->account_id] ?? null,
            'from' => $r->from_user_id ? ($names[$r->from_user_id] ?? null) : null,
            'to' => $r->to_user_id ? ($names[$r->to_user_id] ?? null) : null,
            'reference' => $r->reference,
            'note' => $r->note,
            'status' => $r->status,
            'created_at' => $r->created_at,
        ]));

        return $this->ok($paginated);
    }
}
