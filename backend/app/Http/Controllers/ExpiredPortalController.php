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

        $state = match (true) {
            $customer === null => 'unknown',
            $customer->status === 'active' => 'restored',
            default => 'disabled',
        };

        $reseller = $customer?->reseller;

        return response()
            ->view('portal.expired', [
                'state' => $state,
                'customer' => $customer,
                'due' => $customer ? $this->due($customer) : null,
                'company' => $branding?->property_name ?: 'Airlink',
                'color' => $this->safeColor($branding?->primary_color),
                'logo' => $this->inlineLogo($branding?->logo_url),
                'supportPhone' => $branding?->support_phone,
                'resellerName' => $reseller?->name,
                'resellerPhone' => $reseller?->phone,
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

    /**
     * Only an inline raster logo: the subscriber cannot fetch anything from
     * another host, and an SVG data URI could carry script.
     */
    private function inlineLogo(?string $logo): ?string
    {
        return ($logo && preg_match('#^data:image/(png|jpe?g|gif|webp);base64,[A-Za-z0-9+/=]+$#', $logo)) ? $logo : null;
    }

    /** The colour is admin-editable free text and lands in a <style> block. */
    private function safeColor(?string $color): string
    {
        return ($color && preg_match('/^#[0-9a-fA-F]{3,8}$/', $color)) ? $color : '#c62828';
    }
}
