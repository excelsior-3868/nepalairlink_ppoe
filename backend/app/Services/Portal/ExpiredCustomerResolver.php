<?php

namespace App\Services\Portal;

use App\Models\PppoeCustomer;
use App\Services\Radius\OnlineSession;
use Illuminate\Http\Request;
use Illuminate\Support\Facades\DB;
use Symfony\Component\HttpFoundation\IpUtils;

/**
 * Works out which PPPoE subscriber is looking at the "account disabled" page.
 *
 * Request path: subscriber (10.100.32.x) -> NAS web proxy -> host nginx
 * (portal vhost) -> web container -> Laravel. The NAS proxy runs with
 * anonymous=no, so it appends the subscriber's address to X-Forwarded-For.
 * The host nginx vhost passes on, in headers Laravel cannot otherwise see:
 *   X-Portal-Secret  shared secret, proving the request came through that vhost
 *   X-Portal-Peer    the TCP peer it saw (should be the NAS)
 *   X-Portal-XFF     the X-Forwarded-For it received
 *
 * Every check fails closed to "unknown subscriber" (generic page):
 *  - secret missing or wrong      -> not via the portal vhost
 *  - peer not a trusted NAS       -> X-Forwarded-For could be anything
 *  - only the LAST XFF entry is used: the NAS appends it, anything before it
 *    is whatever the client sent
 *  - address outside the restricted ranges -> not a walled-garden session
 *  - no live radacct session on that address
 */
class ExpiredCustomerResolver
{
    public function clientAddress(Request $request): ?string
    {
        $secret = (string) config('services.portal.secret', '');
        if ($secret === '' || ! hash_equals($secret, (string) $request->header('X-Portal-Secret', ''))) {
            return null;
        }

        $peer = trim((string) $request->header('X-Portal-Peer', ''));
        $trusted = (array) config('services.portal.trusted_peers', []);
        if ($peer === '' || $trusted === [] || ! IpUtils::checkIp($peer, $trusted)) {
            return null;
        }

        $chain = array_map('trim', explode(',', (string) $request->header('X-Portal-XFF', '')));
        $client = end($chain) ?: '';
        if (! filter_var($client, FILTER_VALIDATE_IP, FILTER_FLAG_IPV4)) {
            return null;
        }

        $ranges = (array) config('services.portal.client_cidrs', []);
        if ($ranges === [] || ! IpUtils::checkIp($client, $ranges)) {
            return null;
        }

        return $client;
    }

    public function resolve(Request $request): ?PppoeCustomer
    {
        $ip = $this->clientAddress($request);
        if ($ip === null) {
            return null;
        }

        $session = OnlineSession::scopeLive(DB::table('radacct'))
            ->where('framedipaddress', $ip)
            ->orderByDesc('acctstarttime')
            ->first(['username']);

        if (! $session) {
            return null;
        }

        return PppoeCustomer::with(['plan', 'reseller'])
            ->where('username', $session->username)
            ->first();
    }
}
