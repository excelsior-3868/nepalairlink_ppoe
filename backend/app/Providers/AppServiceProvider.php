<?php

namespace App\Providers;

use Illuminate\Cache\RateLimiting\Limit;
use Illuminate\Http\Request;
use Illuminate\Support\Facades\RateLimiter;
use Illuminate\Support\ServiceProvider;

class AppServiceProvider extends ServiceProvider
{
    /**
     * Register any application services.
     */
    public function register(): void
    {
        //
    }

    /**
     * Bootstrap any application services.
     */
    public function boot(): void
    {
        // Brute-force protection: a burst limit per username+IP and a wider one per IP.
        RateLimiter::for('login', fn (Request $request) => [
            Limit::perMinute(5)->by(strtolower((string) $request->input('username')) . '|' . $request->ip()),
            Limit::perMinute(20)->by($request->ip()),
        ]);

        // Switch requests: 5/min per user so a TOTP code cannot be brute-forced.
        RateLimiter::for('ha-request', fn (Request $request) => Limit::perMinute(5)->by('ha|'.($request->user()?->id ?? $request->ip())));
    }
}
