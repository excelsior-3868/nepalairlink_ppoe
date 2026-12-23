<?php

use Illuminate\Database\Migrations\Migration;
use Illuminate\Support\Facades\DB;

/**
 * Three-tier model: Super Admin (Nepal Airlink) > Admin (franchise) > Reseller > Seller.
 * Adds the top role. Super Admin controls admin wallets and every Settings page.
 */
return new class extends Migration
{
    public function up(): void
    {
        DB::statement("ALTER TABLE users MODIFY role ENUM('super_admin','admin','reseller','seller') NOT NULL");
    }

    public function down(): void
    {
        DB::statement("ALTER TABLE users MODIFY role ENUM('admin','reseller','seller') NOT NULL");
    }
};
