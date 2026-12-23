<?php

use Illuminate\Database\Migrations\Migration;
use Illuminate\Support\Facades\Schema;

/** An Admin's delete is a request: the Super Admin approves (deletes) or rejects it with a reason. */
return new class extends Migration
{
    public function up(): void
    {
        Schema::table('internet_plans', function ($table) {
            $table->timestamp('delete_requested_at')->nullable();
            $table->unsignedBigInteger('delete_requested_by')->nullable();
            $table->text('delete_rejection_reason')->nullable();
        });
    }

    public function down(): void
    {
        Schema::table('internet_plans', function ($table) {
            $table->dropColumn(['delete_requested_at', 'delete_requested_by', 'delete_rejection_reason']);
        });
    }
};
