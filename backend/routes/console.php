<?php

use Illuminate\Foundation\Inspiring;
use Illuminate\Support\Facades\Artisan;
use Illuminate\Support\Facades\Schedule;

Artisan::command('inspire', function () {
    $this->comment(Inspiring::quote());
})->purpose('Display an inspiring quote');

// Drive voucher lifecycle (active/expired) every 5 minutes.
Schedule::command('vouchers:sync-status')->everyFiveMinutes()->withoutOverlapping();

// Drive PPPoE subscriber lifecycle (active/expired) every 5 minutes.
Schedule::command('pppoe:sync-status')->everyFiveMinutes()->withoutOverlapping();

// Settle GB Package vouchers activated (first login) outside an explicit sale.
Schedule::command('vouchers:settle-gb')->everyFiveMinutes()->withoutOverlapping();

// Close radacct sessions the NAS abandoned without an Accounting-Stop. Left to
// accumulate they inflate the online-user count and, because FreeRADIUS counts
// them in simul_count_query, one stale row blocks that voucher's next login.
Schedule::command('radius:close-stale-sessions')->everyFiveMinutes()->withoutOverlapping();

// Move closed PPPoE accounting rows older than 90 days into radacct_archive
// (lifetime totals are kept in radacct_usage_rollup) and trim the login log, so
// the hot radacct table stays small. Off-peak, in bounded batches. Voucher
// history is never touched: its quota is summed from radacct on every login.
Schedule::command('radius:prune-accounting --apply')->dailyAt('03:30')->withoutOverlapping();

// NMS metrics (written by the Go poller into the same database) only ever grow: drop rows older
// than 90 days in bounded batches, after the 03:30 accounting prune.
Schedule::command('nms:prune-metrics --apply')->dailyAt('03:45')->withoutOverlapping();
