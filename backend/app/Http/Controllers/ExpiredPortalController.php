<?php

namespace App\Http\Controllers;

use App\Models\BrandingSetting;
use App\Models\PppoeCustomer;
use App\Services\Portal\ExpiredCustomerResolver;
use Illuminate\Http\Request;
use Illuminate\Http\Response;

/**
 * "Account disabled" captive portal for walled-garden PPPoE subscribers.
 *
 * Public and unauthenticated by design: it is shown inside the OS captive
 * portal window of a subscriber who has no internet. Subscriber details are
 * shown only when ExpiredCustomerResolver can prove who is asking; otherwise
 * a generic notice. Never cached: the NAS web proxy sits in front of it and
 * every subscriber must get their own page.
 */
class ExpiredPortalController extends Controller
{
    public function __invoke(Request $request, ExpiredCustomerResolver $resolver): Response
    {
        $customer = $resolver->resolve($request);
        $branding = BrandingSetting::find(1);

        // One page for everyone. Account details only for an identified
        // subscriber who still owes: one who has already paid (and is just
        // waiting to reconnect) or one we cannot identify sees the message alone.
        if ($customer && $customer->status === 'active') {
            $customer = null;
        }

        return response()
            ->view('portal.expired', [
                'customer' => $customer,
                'due' => $customer ? $this->due($customer) : null,
                'company' => config('services.portal.company_name') ?: ($branding?->property_name ?: 'Airlink'),
            ])
            ->header('Cache-Control', 'no-store, no-cache, must-revalidate, private')
            ->header('Pragma', 'no-cache')
            ->header('X-Robots-Tag', 'noindex, nofollow');
    }

    /** Same price the recharge screen charges: per-customer contract price, else the plan's. */
    private function due(PppoeCustomer $customer): ?float
    {
        if ($customer->contract_price !== null) {
            return (float) $customer->contract_price;
        }

        return $customer->plan ? (float) $customer->plan->selling_price : null;
    }
}
