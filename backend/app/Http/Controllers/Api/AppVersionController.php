<?php

namespace App\Http\Controllers\Api;

use App\Http\Controllers\Controller;
use Illuminate\Http\JsonResponse;

/** The version of the running image (Settings -> Branding). Any logged-in user may read it. */
class AppVersionController extends Controller
{
    public function __invoke(): JsonResponse
    {
        return response()->json([
            'version' => (string) (config('app.version') ?: 'dev'),
            'commit' => (string) (config('app.commit') ?: ''),
        ]);
    }
}
