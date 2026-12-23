<?php

namespace App\Http\Controllers\Api;

use App\Http\Controllers\Controller;
use App\Models\InternetPlan;
use Illuminate\Http\JsonResponse;
use Illuminate\Http\Request;

class PlanController extends Controller
{
    /** List plans — all roles. */
    public function index(Request $request): JsonResponse
    {
        if (! $request->user()->tokenCan('plans.read')) {
            return $this->fail("This API token does not have the 'plans.read' ability.", 403);
        }

        $query = InternetPlan::query()->with(['creator:id,name,username,role,gb_balance', 'nasDevice:id,name'])->orderBy('name');
        if ($request->boolean('active_only')) {
            $query->where('status', 'active');
        }
        if ($request->filled('type')) {
            $query->where('type', $request->input('type'));
        }
        if ($request->filled('status')) {
            $query->where('status', $request->input('status'));
        }

        $actor = $request->user();
        if ($actor && !$actor->isTopTier()) {
            // Packages still awaiting (or refused) Super Admin approval are not for sale.
            $query->whereNotIn('status', ['pending', 'rejected']);
            if ($actor->isReseller()) {
                // A scoped third-party integration token (e.g. Trekkers Inn's) is bound to
                // exactly one reseller account — it must never reach into that reseller's own
                // downline sellers' individually-created plans, same restriction as
                // VoucherController::scopedQuery. The reseller's own SPA session (['*']) still
                // sees its whole downline's plans, unchanged.
                $includeDownline = $this->isFullAccessToken($actor);
                $query->where(function ($q) use ($actor, $includeDownline) {
                    $q->whereNull('created_by')
                      ->orWhere('created_by', $actor->id)
                      ->orWhereIn('created_by', function ($sub) {
                          $sub->select('id')->from('users')->whereIn('role', ['admin', 'super_admin']);
                      });
                    if ($includeDownline) {
                        $q->orWhereIn('created_by', function ($sub) use ($actor) {
                            $sub->select('id')->from('users')->where('parent_id', $actor->id);
                        });
                    }
                });
            } else if ($actor->isSeller()) {
                $query->where('type', '!=', 'pppoe')
                      ->where('package_type', '!=', 'wallet')
                      ->where(function ($q) use ($actor) {
                          $q->whereNull('created_by')
                            ->orWhere('created_by', $actor->id)
                            ->orWhere('created_by', $actor->parent_id)
                            ->orWhereIn('created_by', function ($sub) {
                                $sub->select('id')->from('users')->whereIn('role', ['admin', 'super_admin']);
                            });
                      });
            }
        }

        $plans = $query->get();

        if ($request->boolean('with_stock')) {
            $voucherQuery = \App\Models\Voucher::query()
                ->whereNull('void_reason')
                ->where('status', 'ready');

            if ($actor && ! $actor->isTopTier()) {
                if ($actor->isReseller()) {
                    $voucherQuery->where('reseller_id', $actor->id);
                    if (! $this->isFullAccessToken($actor)) {
                        $voucherQuery->where('owner_id', $actor->id);
                    }
                } elseif ($actor->isSeller()) {
                    $voucherQuery->where('seller_id', $actor->id);
                }
            }

            $stockCounts = $voucherQuery
                ->selectRaw('plan_id, COUNT(*) as aggregate')
                ->groupBy('plan_id')
                ->pluck('aggregate', 'plan_id')
                ->all();

            foreach ($plans as $plan) {
                $plan->ready_voucher_count = (int) ($stockCounts[$plan->id] ?? 0);
            }
        }

        return $this->ok($plans);
    }

    public function show(Request $request, InternetPlan $plan): JsonResponse
    {
        if (! $request->user()->tokenCan('plans.read')) {
            return $this->fail("This API token does not have the 'plans.read' ability.", 403);
        }

        return $this->ok($plan);
    }

    /** Create — admin, reseller, and seller. */
    public function store(Request $request): JsonResponse
    {
        // 'plans.write' is deliberately NOT in IntegrationTokenAbilities::ALL — a scoped
        // integration token can never create/modify/delete plans, regardless of the
        // underlying user's role permissions. Only the SPA's own login token (['*']) can.
        if (! $request->user()->tokenCan('plans.write')) {
            return $this->fail("This API token does not have the 'plans.write' ability.", 403);
        }

        // Inline custom packages built during voucher generation are gated separately
        // from plans created on the Plans page. On the Plans page the gate depends
        // on what the actor can actually produce: only an admin-owned plan may be a
        // Wallet Package (package_type is forced to 'gb' for every non-admin owner
        // below), so a non-admin is creating a GB Package by definition and is gated
        // on create_gb_package rather than create_plan.
        $role = $request->user()->role;
        if (($request->input('type') ?? 'hotspot') === 'pppoe') {
            // A PPPoE plan is always an admin-owned Wallet package that PPPoE
            // recharges bill against, so it is gated on its own feature rather
            // than on the hotspot/GB plan features below.
            $feature = 'create_pppoe_plan';
            $permitted = $this->canManagePppoePlans($request->user());
        } elseif ($request->boolean('via_voucher')) {
            $feature = 'create_voucher_plan';
            $permitted = \App\Models\SystemPermission::isAllowed($feature, $role);
        } elseif ($request->user()->isTopTier()) {
            $feature = 'create_plan';
            $permitted = \App\Models\SystemPermission::isAllowed($feature, $role);
        } else {
            $feature = 'create_gb_package';
            // create_plan still grants it, so a deployment that already allowed
            // plan creation for this role keeps working after the split.
            $permitted = \App\Models\SystemPermission::isAllowed('create_gb_package', $role)
                || \App\Models\SystemPermission::isAllowed('create_plan', $role);
        }

        if (! $permitted) {
            return $this->fail("This action is not permitted for your role: access to '{$feature}' is restricted by system policy.", 403);
        }

        $data = $this->validateData($request);
        $data['base_price'] = $data['base_price'] ?? 0;
        $data['selling_price'] = $data['selling_price'] ?? 0;

        if (!empty($data['bandwidth_id'])) {
            $bw = \App\Models\Bandwidth::find($data['bandwidth_id']);
            if ($bw) {
                $short = fn ($u) => strtoupper($u) === 'MBPS' ? 'M' : (strtoupper($u) === 'KBPS' ? 'K' : $u);
                $data['bandwidth'] = "{$bw->rate_down}{$short($bw->rate_down_unit)}/{$bw->rate_up}{$short($bw->rate_up_unit)}";
            }
        }

        $creatorId = $request->user()->id;
        if ($request->filled('owner_id')) {
            $request->validate([
                'owner_id' => ['integer', 'exists:users,id']
            ]);
            $ownerId = (int)$request->input('owner_id');
            if ($request->user()->isTopTier()) {
                $creatorId = $ownerId;
            } elseif ($request->user()->isReseller()) {
                $isSelf = $ownerId === $request->user()->id;
                $isDownline = \App\Models\User::where('id', $ownerId)->where('parent_id', $request->user()->id)->exists();
                if ($isSelf || $isDownline) {
                    $creatorId = $ownerId;
                } else {
                    return $this->fail('You do not have permission to create a plan for this owner.', 403);
                }
            } else {
                if ($ownerId !== $request->user()->id) {
                    return $this->fail('You do not have permission to create a plan for this owner.', 403);
                }
            }
        }
        $data['created_by'] = $creatorId;
        $ownerObj = \App\Models\User::find($creatorId);
        $isOwnerAdmin = $ownerObj && in_array($ownerObj->role, ['admin', 'super_admin'], true);

        // An Admin's new package needs Super Admin approval; the Super Admin's own do not.
        if ($request->user()->isFranchiseAdmin()) {
            $data['status'] = 'pending';
        }

        if (($data['type'] ?? 'hotspot') === 'pppoe') {
            $data['package_type'] = 'wallet';
        } elseif ($request->filled('package_type') && in_array($request->input('package_type'), ['wallet', 'gb'])) {
            $data['package_type'] = ($isOwnerAdmin && $request->input('package_type') === 'wallet') ? 'wallet' : 'gb';
        } else {
            $data['package_type'] = ($isOwnerAdmin && !$request->boolean('via_voucher')) ? 'wallet' : 'gb';
        }

        // A GB package's NAS restriction must be one of its delegated owner's own
        // devices — admin-owned Wallet packages may pin to any device.
        if (!empty($data['nas_device_id']) && !$isOwnerAdmin) {
            $nas = \App\Models\NasDevice::find($data['nas_device_id']);
            if (!$nas || $nas->owner_id !== $creatorId) {
                throw \Illuminate\Validation\ValidationException::withMessages([
                    'nas_device_id' => 'You can only restrict a plan to a NAS device you own.'
                ]);
            }
        }

        return $this->created(InternetPlan::create($data), 'Plan created.');
    }

    public function update(Request $request, InternetPlan $plan): JsonResponse
    {
        if (! $request->user()->tokenCan('plans.write')) {
            return $this->fail("This API token does not have the 'plans.write' ability.", 403);
        }

        // PPPoE plans are gated on create_pppoe_plan in both directions: a role
        // without it can neither touch an existing PPPoE plan nor convert one of
        // its own hotspot plans into a PPPoE plan.
        //
        // This runs *ahead* of the ownership clause below on purpose. PPPoE
        // plans are always package_type = 'wallet', which that clause refuses to
        // any non-admin — so a role granted create_pppoe_plan could create a
        // PPPoE plan and then never edit it.
        $touchesPppoe = $plan->type === 'pppoe' || $request->input('type') === 'pppoe';

        if ($touchesPppoe) {
            if (! $this->canManagePppoePlans($request->user())) {
                return $this->fail("This action is not permitted for your role: access to 'create_pppoe_plan' is restricted by system policy.", 403);
            }
        } elseif (! \App\Models\SystemPermission::isAllowed('create_plan', $request->user()->role)) {
            // The route gate is `create_plan OR create_pppoe_plan`, so a
            // PPPoE-only grant now reaches this method. Re-assert create_plan
            // here or it would reach hotspot plans through the widened route.
            return $this->fail("This action is not permitted for your role: access to 'create_plan' is restricted by system policy.", 403);
        }

        $isPppoeCreator = $plan->type === 'pppoe' && $plan->created_by === $request->user()->id;
        if (!$request->user()->isTopTier() && !$isPppoeCreator && ($plan->package_type === 'wallet' || $plan->created_by !== $request->user()->id)) {
            return $this->fail('You do not have permission to modify this plan.', 403);
        }

        $data = $this->validateData($request, $plan);
        $data['base_price'] = $data['base_price'] ?? 0;
        $data['selling_price'] = $data['selling_price'] ?? 0;

        if (!empty($data['bandwidth_id'])) {
            $bw = \App\Models\Bandwidth::find($data['bandwidth_id']);
            if ($bw) {
                $short = fn ($u) => strtoupper($u) === 'MBPS' ? 'M' : (strtoupper($u) === 'KBPS' ? 'K' : $u);
                $data['bandwidth'] = "{$bw->rate_down}{$short($bw->rate_down_unit)}/{$bw->rate_up}{$short($bw->rate_up_unit)}";
            }
        }

        $creatorId = $plan->created_by;
        if ($request->filled('owner_id')) {
            $request->validate([
                'owner_id' => ['integer', 'exists:users,id']
            ]);
            $ownerId = (int)$request->input('owner_id');
            if ($request->user()->isTopTier()) {
                $creatorId = $ownerId;
            } elseif ($request->user()->isReseller()) {
                $isSelf = $ownerId === $request->user()->id;
                $isDownline = \App\Models\User::where('id', $ownerId)->where('parent_id', $request->user()->id)->exists();
                if ($isSelf || $isDownline) {
                    $creatorId = $ownerId;
                } else {
                    return $this->fail('You do not have permission to assign this plan to this owner.', 403);
                }
            } else {
                if ($ownerId !== $request->user()->id) {
                    return $this->fail('You do not have permission to assign this plan to this owner.', 403);
                }
            }
        }
        $data['created_by'] = $creatorId;

        if (($data['type'] ?? $plan->type) === 'pppoe') {
            $data['package_type'] = 'wallet';
        } elseif ($request->filled('package_type') && in_array($request->input('package_type'), ['wallet', 'gb'])) {
            $data['package_type'] = ($request->user()->isTopTier() && $request->input('package_type') === 'wallet') ? 'wallet' : 'gb';
        }

        // A GB package's NAS restriction must be one of its delegated owner's own
        // devices — admin-owned Wallet packages may pin to any device.
        $ownerObj = \App\Models\User::find($creatorId);
        $isOwnerAdmin = $ownerObj && in_array($ownerObj->role, ['admin', 'super_admin'], true);
        if (!empty($data['nas_device_id']) && !$isOwnerAdmin) {
            $nas = \App\Models\NasDevice::find($data['nas_device_id']);
            if (!$nas || $nas->owner_id !== $creatorId) {
                throw \Illuminate\Validation\ValidationException::withMessages([
                    'nas_device_id' => 'You can only restrict a plan to a NAS device you own.'
                ]);
            }
        }

        if ($request->user()->isFranchiseAdmin()) {
            // Admins cannot activate/deactivate: status belongs to the Super Admin.
            unset($data['status']);
            $priceOrSpeedChanged = (float) $plan->base_price !== (float) $data['base_price']
                || (float) $plan->selling_price !== (float) $data['selling_price']
                || (($data['bandwidth_id'] ?? null) != $plan->bandwidth_id)
                || (($data['bandwidth'] ?? null) != $plan->bandwidth);
            if ($plan->status === 'rejected' || ($plan->status === 'active' && $priceOrSpeedChanged)) {
                // Edit-and-resubmit after a rejection, or a price/speed change on a live package.
                $data['status'] = 'pending';
                $data['rejection_reason'] = null;
            }
        }

        $plan->update($data);

        return $this->ok($plan, 'Plan updated.');
    }

    /** Super Admin: accept a pending package. */
    public function approve(Request $request, InternetPlan $plan): JsonResponse
    {
        if ($plan->status !== 'pending') {
            return $this->fail('Only a pending package can be approved.', 422);
        }
        $plan->update(['status' => 'active', 'rejection_reason' => null, 'reviewed_by' => $request->user()->id, 'reviewed_at' => now()]);

        return $this->ok($plan->fresh(), 'Package approved.');
    }

    /** Super Admin: reject a pending package with a reason; the Admin can edit and resubmit it. */
    public function reject(Request $request, InternetPlan $plan): JsonResponse
    {
        if ($plan->status !== 'pending') {
            return $this->fail('Only a pending package can be rejected.', 422);
        }
        $data = $request->validate(['reason' => ['required', 'string', 'min:3', 'max:500']]);
        $plan->update(['status' => 'rejected', 'rejection_reason' => $data['reason'], 'reviewed_by' => $request->user()->id, 'reviewed_at' => now()]);

        return $this->ok($plan->fresh(), 'Package rejected.');
    }

    /** Super Admin: stop new sales and renewals on a live package (existing users keep it until expiry). */
    public function deactivate(Request $request, InternetPlan $plan): JsonResponse
    {
        if ($plan->status !== 'active') {
            return $this->fail('Only an active package can be deactivated.', 422);
        }
        $plan->update(['status' => 'disabled', 'reviewed_by' => $request->user()->id, 'reviewed_at' => now()]);

        return $this->ok($plan->fresh(), 'Package deactivated.');
    }

    /** Super Admin: put a deactivated package back on sale. */
    public function reactivate(Request $request, InternetPlan $plan): JsonResponse
    {
        if ($plan->status !== 'disabled') {
            return $this->fail('Only a deactivated package can be reactivated.', 422);
        }
        $plan->update(['status' => 'active', 'reviewed_by' => $request->user()->id, 'reviewed_at' => now()]);

        return $this->ok($plan->fresh(), 'Package reactivated.');
    }

    public function destroy(InternetPlan $plan): JsonResponse
    {
        if (! request()->user()->tokenCan('plans.write')) {
            return $this->fail("This API token does not have the 'plans.write' ability.", 403);
        }

        // Mirrors update(): the PPPoE feature ahead of the wallet-ownership
        // clause, and create_plan re-asserted for everything else because the
        // route gate accepts either feature.
        if ($plan->type === 'pppoe') {
            if (! $this->canManagePppoePlans(request()->user())) {
                return $this->fail("This action is not permitted for your role: access to 'create_pppoe_plan' is restricted by system policy.", 403);
            }
        } elseif (! \App\Models\SystemPermission::isAllowed('create_plan', request()->user()->role)) {
            return $this->fail("This action is not permitted for your role: access to 'create_plan' is restricted by system policy.", 403);
        }

        $isPppoeCreator = $plan->type === 'pppoe' && $plan->created_by === request()->user()->id;
        if (!request()->user()->isTopTier() && !$isPppoeCreator && ($plan->package_type === 'wallet' || $plan->created_by !== request()->user()->id)) {
            return $this->fail('You do not have permission to delete this plan.', 403);
        }

        if ($plan->vouchers()->exists()) {
            return $this->fail('Cannot delete a plan that already has vouchers.', 422);
        }

        if ($plan->pppoeCustomers()->exists()) {
            return $this->fail('Cannot delete a plan that already has PPPoE subscribers.', 422);
        }

        // An Admin's delete is only a request; the Super Admin decides.
        if (request()->user()->isFranchiseAdmin()) {
            if ($plan->delete_requested_at) {
                return $this->fail('A deletion request for this package is already awaiting Super Admin approval.', 422);
            }
            $plan->update([
                'delete_requested_at' => now(),
                'delete_requested_by' => request()->user()->id,
                'delete_rejection_reason' => null,
            ]);

            return $this->ok($plan->fresh(), 'Deletion request sent for Super Admin approval.');
        }

        $plan->delete();

        return $this->ok(null, 'Plan deleted.');
    }

    /** Super Admin: approve an Admin's deletion request (re-checks the plan is still unused). */
    public function approveDelete(Request $request, InternetPlan $plan): JsonResponse
    {
        if (! $plan->delete_requested_at) {
            return $this->fail('There is no deletion request for this package.', 422);
        }
        if ($plan->vouchers()->exists()) {
            return $this->fail('Cannot delete a plan that already has vouchers.', 422);
        }
        if ($plan->pppoeCustomers()->exists()) {
            return $this->fail('Cannot delete a plan that already has PPPoE subscribers.', 422);
        }
        $plan->delete();

        return $this->ok(null, 'Package deleted.');
    }

    /** Super Admin: refuse a deletion request, with a reason the Admin can read. */
    public function rejectDelete(Request $request, InternetPlan $plan): JsonResponse
    {
        if (! $plan->delete_requested_at) {
            return $this->fail('There is no deletion request for this package.', 422);
        }
        $data = $request->validate(['reason' => ['required', 'string', 'min:3', 'max:500']]);
        $plan->update([
            'delete_requested_at' => null,
            'delete_requested_by' => null,
            'delete_rejection_reason' => $data['reason'],
        ]);

        return $this->ok($plan->fresh(), 'Deletion request rejected.');
    }

    /**
     * May this user author PPPoE plans?
     *
     * The seller tier is refused before the matrix is consulted. There is no
     * PPPoE concept for sellers anywhere in the app — no menu, no subscriber
     * list, no recharge — so a seller tick on this row is a misconfiguration
     * rather than a decision, and PermissionController strips it on save. This
     * check is the backstop for a row edited directly in the database.
     */
    private function canManagePppoePlans(?\App\Models\User $user): bool
    {
        if (! $user || $user->isSeller()) {
            return false;
        }

        return \App\Models\SystemPermission::isAllowed('create_pppoe_plan', $user->role);
    }

    private function validateData(Request $request, ?InternetPlan $plan = null): array
    {
        $ignoreId = $plan?->id;
        $user = $request->user();
        if ($user && !$user->isTopTier()) {
            if (!\App\Models\SystemPermission::isAllowed('customize_plan_bandwidth', $user->role)) {
                // If updating, verify they didn't change it. If creating, force defaults/null.
                if ($ignoreId) {
                    $original = $plan ?? InternetPlan::find($ignoreId);
                    if ($original && ($request->has('bandwidth_id') && $request->input('bandwidth_id') != $original->bandwidth_id)) {
                        throw \Illuminate\Validation\ValidationException::withMessages([
                            'bandwidth' => 'You do not have permission to customize bandwidth speed limits.'
                        ]);
                    }
                } else {
                    $request->merge(['bandwidth_id' => null, 'bandwidth' => null]);
                }
            }

            if (!\App\Models\SystemPermission::isAllowed('customize_plan_data_limit', $user->role)) {
                if ($ignoreId) {
                    $original = $plan ?? InternetPlan::find($ignoreId);
                    if ($original && ($request->has('data_gb') && $request->input('data_gb') != $original->data_gb)) {
                        throw \Illuminate\Validation\ValidationException::withMessages([
                            'data_gb' => 'You do not have permission to customize data/volume limits.'
                        ]);
                    }
                } else {
                    $request->merge(['data_gb' => null]);
                }
            }

            if (!\App\Models\SystemPermission::isAllowed('customize_plan_validity', $user->role)) {
                if ($ignoreId) {
                    $original = $plan ?? InternetPlan::find($ignoreId);
                    if ($original && ($request->has('validity_days') && $request->input('validity_days') != $original->validity_days)) {
                        throw \Illuminate\Validation\ValidationException::withMessages([
                            'validity_days' => 'You do not have permission to customize validity duration.'
                        ]);
                    }
                } else {
                    $request->merge(['validity_days' => 30]);
                }
            }
        }

        $type = $request->input('type') ?? $plan?->type ?? 'hotspot';
        $isPppoe = $type === 'pppoe';
        $isHotspot = $type === 'hotspot';

        $rules = [
            'name' => [$ignoreId ? 'sometimes' : 'required', 'string', 'max:255'],
            'type' => ['nullable', 'in:hotspot,pppoe'],
            'plan_type' => ['required', $isPppoe ? 'in:unlimited' : 'in:data,time,unlimited,daily_data'],
            'bandwidth_id' => ['nullable', 'exists:bandwidths,id'],
            'bandwidth' => ['nullable', 'string', 'max:255'],
            'nas_device_id' => ['nullable', 'exists:nas_devices,id'],
            'mac_bind' => ['nullable', 'boolean'],
            'enforce_physical_mac' => ['nullable', 'boolean'],
            'data_gb' => ['nullable', 'numeric', 'min:0'],
            'daily_data_gb' => ['nullable', 'numeric', 'min:0'],
            'time_limit' => ['nullable', 'integer', 'min:0'],
            'validity_days' => ['required', 'integer', $isPppoe ? 'min:1' : 'min:0'],
            'simultaneous_use' => ['nullable', 'integer', 'min:1', 'max:10'],
            'base_price' => ['nullable', 'numeric', 'min:0'],
            'selling_price' => [$isHotspot ? 'nullable' : 'required', 'numeric', 'min:0'],
            'api_nas' => ['nullable', 'string', 'max:255'],
            'package_type' => ['nullable', 'in:wallet,gb'],
            'status' => ['nullable', 'in:active,disabled'],
        ];

        $validated = $request->validate($rules);
        if ($isPppoe) {
            unset($validated['time_limit'], $validated['daily_data_gb'], $validated['data_gb']);
        }

        return $validated;
    }
}
