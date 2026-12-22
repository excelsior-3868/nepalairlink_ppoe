<?php

use Illuminate\Database\Migrations\Migration;
use Illuminate\Support\Facades\DB;

return new class extends Migration
{
    public function up(): void
    {
        DB::table('system_permissions')->insertOrIgnore([
            'feature' => 'manage_high_availability',
            'display_name' => 'High Availability',
            'category' => 'Settings',
            'description' => 'View High Availability status, switch the primary server and review orphaned writes',
            'admin' => 1,
            'reseller' => 0,
            'seller' => 0,
            'created_at' => now(),
            'updated_at' => now(),
        ]);
    }

    public function down(): void
    {
        DB::table('system_permissions')->where('feature', 'manage_high_availability')->delete();
    }
};
