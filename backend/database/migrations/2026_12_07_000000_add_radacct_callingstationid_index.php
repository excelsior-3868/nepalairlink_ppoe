<?php

use Illuminate\Database\Migrations\Migration;
use Illuminate\Support\Facades\DB;

/**
 * Index radacct.callingstationid.
 *
 * correlate_cpe_serials.py (cron, every 5 minutes) resolves each learned ONT
 * MAC to a PPPoE user with
 *   SELECT username FROM radacct WHERE callingstationid = ? ORDER BY radacctid DESC LIMIT 1
 * once per ONT. With no index on the column every lookup scanned the whole
 * table, so one run cost hundreds of millions of row reads and held
 * mariadb at 120-150% CPU.
 *
 * InnoDB secondary indexes carry the primary key, so (callingstationid) alone
 * serves the ORDER BY radacctid DESC LIMIT 1 as well.
 *
 * INPLACE/NONE so it can be applied to a live server without blocking
 * accounting writes.
 */
return new class extends Migration
{
    public function up(): void
    {
        if ($this->indexExists()) {
            return;
        }

        DB::statement(
            'ALTER TABLE radacct
             ADD INDEX radacct_callingstationid_index (callingstationid),
             ALGORITHM=INPLACE, LOCK=NONE'
        );
    }

    public function down(): void
    {
        if (! $this->indexExists()) {
            return;
        }

        DB::statement('ALTER TABLE radacct DROP INDEX radacct_callingstationid_index');
    }

    private function indexExists(): bool
    {
        return count(DB::select("SHOW INDEX FROM radacct WHERE Key_name = 'radacct_callingstationid_index'")) > 0;
    }
};
