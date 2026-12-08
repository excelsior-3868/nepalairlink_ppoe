<?php

return [

    /*
    |--------------------------------------------------------------------------
    | Third Party Services
    |--------------------------------------------------------------------------
    |
    | This file is for storing the credentials for third party services such
    | as Mailgun, Postmark, AWS and more. This file provides the de facto
    | location for this type of information, allowing packages to have
    | a conventional file to locate the various service credentials.
    |
    */

    'postmark' => [
        'key' => env('POSTMARK_API_KEY'),
    ],

    'resend' => [
        'key' => env('RESEND_API_KEY'),
    ],

    'ses' => [
        'key' => env('AWS_ACCESS_KEY_ID'),
        'secret' => env('AWS_SECRET_ACCESS_KEY'),
        'region' => env('AWS_DEFAULT_REGION', 'us-east-1'),
    ],

    'slack' => [
        'notifications' => [
            'bot_user_oauth_token' => env('SLACK_BOT_USER_OAUTH_TOKEN'),
            'channel' => env('SLACK_BOT_USER_DEFAULT_CHANNEL'),
        ],
    ],

    // Google reCAPTCHA v3 on the login form. Both keys unset = disabled.
    'recaptcha' => [
        'site_key' => env('RECAPTCHA_SITE_KEY'),
        'secret_key' => env('RECAPTCHA_SECRET_KEY'),
        'min_score' => (float) env('RECAPTCHA_MIN_SCORE', 0.5),
    ],

    // Name shown in the authenticator app next to the account (otpauth issuer).
    'totp' => [
        'issuer' => env('TOTP_ISSUER', 'Airlink'),
    ],

    'pppoe' => [
        'username_prefix' => env('PPPOE_USERNAME_PREFIX', 'KHPPOE'),

        // Walled garden: subscribers in these statuses keep their credentials
        // but authenticate into a restricted MikroTik PPP profile (expired pool,
        // portal-only firewall) instead of being rejected. The profile must
        // exist on every NAS before this is enabled — see PppoeRadiusService.
        'restricted_statuses' => array_values(array_filter(array_map(
            'trim',
            explode(',', (string) env('PPPOE_RESTRICTED_STATUSES', 'expired'))
        ))),
        'restricted_profile' => env('PPPOE_RESTRICTED_PROFILE', 'PPPOE-EXPIRED-PROFILE'),
        // Forces periodic re-auth so a customer who recharged still lands back
        // in the normal pool even if the post-recharge CoA disconnect is lost.
        'restricted_session_timeout' => (int) env('PPPOE_RESTRICTED_SESSION_TIMEOUT', 3600),
    ],

];
