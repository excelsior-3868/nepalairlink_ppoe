<?php

use Illuminate\Database\Migrations\Migration;
use Illuminate\Support\Facades\DB;
use Illuminate\Support\Facades\Schema;

/**
 * Package approval: an Admin's new package starts 'pending' and only the Super Admin can
 * make it 'active'. 'disabled' doubles as "deactivated by Super Admin". Existing plans stay as they are.
 */
return new class extends Migration
{
    public function up(): void
    {
        DB::statement("ALTER TABLE internet_plans MODIFY status ENUM('active','disabled','pending','rejected') NOT NULL DEFAULT 'active'");
        Schema::table('internet_plans', function ($table) {
            $table->text('rejection_reason')->nullable()->after('status');
            $table->unsignedBigInteger('reviewed_by')->nullable()->after('rejection_reason');
            $table->timestamp('reviewed_at')->nullable()->after('reviewed_by');
        });
    }

    public function down(): void
    {
        DB::table('internet_plans')->whereIn('status', ['pending', 'rejected'])->update(['status' => 'disabled']);
        Schema::table('internet_plans', function ($table) {
            $table->dropColumn(['rejection_reason', 'reviewed_by', 'reviewed_at']);
        });
        DB::statement("ALTER TABLE internet_plans MODIFY status ENUM('active','disabled') NOT NULL DEFAULT 'active'");
    }
};
