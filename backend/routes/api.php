<?php

use App\Http\Controllers\Api\AuthController;
use App\Http\Controllers\Api\DashboardController;
use App\Http\Controllers\Api\GbController;
use App\Http\Controllers\Api\NasController;
use App\Http\Controllers\Api\PlanController;
use App\Http\Controllers\Api\BandwidthController;
use App\Http\Controllers\Api\ReportController;
use App\Http\Controllers\Api\UserController;
use App\Http\Controllers\Api\VoucherController;
use App\Http\Controllers\Api\VoucherTransferController;
use App\Http\Controllers\Api\WalletController;
use App\Http\Controllers\Api\BatchController;
use App\Http\Controllers\Api\LoginLogController;
use App\Http\Controllers\Api\RadiusController;
use App\Http\Controllers\Api\PermissionController;
use App\Http\Controllers\Api\VoucherTemplateController;
use App\Http\Controllers\Api\BillingController;
use App\Http\Controllers\Api\TransactionController;
use App\Http\Controllers\Api\SeasonController;
use App\Http\Controllers\Api\AccountController;
use App\Http\Controllers\Api\HighAvailabilityController;
use App\Http\Controllers\Api\IntegrationTokenController;
use App\Http\Controllers\Api\PaymentMethodController;
use App\Http\Controllers\Api\PppoeCustomerController;
use App\Http\Controllers\Api\PppoeRechargeController;
use App\Http\Controllers\Api\BrandingSettingController;
use App\Http\Controllers\Api\MonitoringController;
use App\Http\Controllers\Api\SecurityController;
use Illuminate\Support\Facades\Route;

// --- Public ---
Route::get('/auth/recaptcha-config', [AuthController::class, 'recaptchaConfig']);
Route::post('/login', [AuthController::class, 'login'])->middleware('throttle:login');
Route::post('/login/2fa/setup', [AuthController::class, 'twoFactorSetup'])->middleware('throttle:login');
Route::post('/login/2fa/verify', [AuthController::class, 'twoFactorVerify'])->middleware('throttle:login');
Route::get('/settings/branding', [BrandingSettingController::class, 'show']);

// "Account disabled" captive portal for walled-garden PPPoE subscribers.
// Served to them as http://<portal-host>/expired by the host nginx portal vhost
// (deploy/portal/). No throttle: every subscriber arrives from the NAS's one IP.
Route::get('/portal/expired', \App\Http\Controllers\ExpiredPortalController::class);

// --- Authenticated ---
Route::middleware('auth:sanctum')->group(function () {
    Route::get('/me', [AuthController::class, 'me']);
    Route::get('/app-version', \App\Http\Controllers\Api\AppVersionController::class);
    Route::post('/logout', [AuthController::class, 'logout']);
    Route::post('/change-password', [AuthController::class, 'changePassword']);
    Route::get('/dashboard', [DashboardController::class, 'index'])->middleware('permission:dashboard');

    // Plans — read for all, writes gated by permission.
    Route::get('/plans', [PlanController::class, 'index']);
    Route::get('/plans/{plan}', [PlanController::class, 'show']);
    // Permission checked inside store(): create_plan (Plans page) vs create_voucher_plan (voucher inline).
    Route::post('/plans', [PlanController::class, 'store']);
    // OR gate: a PPPoE-only grant (create_pppoe_plan) must not be blocked here by
    // a permission about wallet packages. Which one actually applies depends on the
    // plan's type, so the real decision is made in update()/destroy() — this only
    // turns away callers holding neither.
    Route::middleware('role:super_admin')->prefix('plans/{plan}')->group(function () {
        Route::post('/approve', [PlanController::class, 'approve']);
        Route::post('/reject', [PlanController::class, 'reject']);
        Route::post('/deactivate', [PlanController::class, 'deactivate']);
        Route::post('/reactivate', [PlanController::class, 'reactivate']);
        Route::post('/approve-delete', [PlanController::class, 'approveDelete']);
        Route::post('/reject-delete', [PlanController::class, 'rejectDelete']);
    });
    Route::put('/plans/{plan}', [PlanController::class, 'update'])->middleware('permission:create_plan,create_pppoe_plan');
    Route::delete('/plans/{plan}', [PlanController::class, 'destroy'])->middleware('permission:create_plan,create_pppoe_plan');

    // Bandwidths — read for all, writes gated by permission.
    Route::get('/bandwidths', [BandwidthController::class, 'index']);
    Route::get('/bandwidths/{bandwidth}', [BandwidthController::class, 'show']);
    Route::post('/bandwidths', [BandwidthController::class, 'store'])->middleware('permission:create_plan');
    Route::put('/bandwidths/{bandwidth}', [BandwidthController::class, 'update'])->middleware('permission:create_plan');
    Route::delete('/bandwidths/{bandwidth}', [BandwidthController::class, 'destroy'])->middleware('permission:create_plan');

    // Batches
    Route::get('/batches', [BatchController::class, 'index']);

    // Users / hierarchy.
    Route::get('/resellers/overview-stats', [UserController::class, 'resellerOverviewStats'])->middleware('role:admin');
    Route::get('/resellers/{user}/snapshot', [UserController::class, 'resellerSnapshot'])->middleware('role:admin');
    Route::get('/users', [UserController::class, 'index']);
    Route::get('/users/{user}', [UserController::class, 'show']);
    Route::put('/users/{user}', [UserController::class, 'update']);
    Route::patch('/users/{user}/status', [UserController::class, 'setStatus'])->middleware('role:super_admin,admin,reseller');
    Route::post('/admins', [UserController::class, 'storeAdmin'])->middleware('role:super_admin');
    Route::post('/resellers', [UserController::class, 'storeReseller'])->middleware('permission:create_reseller');
    Route::post('/sellers', [UserController::class, 'storeSeller'])->middleware(['hotspot', 'permission:create_seller']);

    // Wallet — load/transfer admin+reseller; refund admin-only.
    Route::get('/wallet/transactions', [WalletController::class, 'transactions']);
    Route::post('/wallet/load', [WalletController::class, 'load'])->middleware('permission:wallet_load');
    Route::post('/wallet/refund', [WalletController::class, 'refund'])->middleware('role:admin');

    // GB allocation — admin+reseller.
    Route::get('/gb/transactions', [GbController::class, 'transactions'])->middleware('hotspot');
    Route::post('/gb/allocate', [GbController::class, 'allocate'])->middleware(['hotspot', 'permission:allocate_gb']);

    // Unified transaction feed (wallet + GB + invoices + payments), role-scoped.
    Route::get('/transactions', [TransactionController::class, 'index']);

    // Billing & Invoices
    Route::get('/billing/invoices', [BillingController::class, 'invoices']);
    Route::get('/billing/payments', [BillingController::class, 'payments']);
    Route::post('/billing/payments/collect', [BillingController::class, 'collect'])->middleware(['hotspot', 'permission:wallet_load']);
    Route::post('/billing/commission/collect', [BillingController::class, 'collectCommission'])->middleware(['hotspot', 'permission:wallet_load']);

    // Accounts Module (Sales Ledger, Financial Dashboard, COA & Expenses)
    Route::get('/accounts/financial-dashboard', [AccountController::class, 'financialDashboard']);
    Route::get('/accounts/renewals', [AccountController::class, 'renewals']);
    // Chart of Accounts is the system-wide GL master list — admin only. Resellers
    // and sellers read their own role-scoped figures off the financial dashboard.
    Route::middleware('role:super_admin')->group(function () {
        Route::get('/accounts/chart-of-accounts', [AccountController::class, 'chartOfAccountsIndex']);
        Route::post('/accounts/chart-of-accounts', [AccountController::class, 'chartOfAccountsStore']);
        Route::put('/accounts/chart-of-accounts/{account}', [AccountController::class, 'chartOfAccountsUpdate']);
        Route::delete('/accounts/chart-of-accounts/{account}', [AccountController::class, 'chartOfAccountsDestroy']);
    });

    Route::get('/accounts/sales-ledger', [AccountController::class, 'salesLedger'])->middleware('hotspot');
    Route::get('/accounts/commission-report', [AccountController::class, 'commissionReport'])->middleware('hotspot');
    Route::get('/accounts/expenses', [AccountController::class, 'expensesIndex']);
    Route::post('/accounts/expenses', [AccountController::class, 'expenseStore']);
    Route::put('/accounts/expenses/{expense}', [AccountController::class, 'expenseUpdate']);
    Route::delete('/accounts/expenses/{expense}', [AccountController::class, 'expenseDestroy']);

    Route::get('/accounts/parties', [AccountController::class, 'partiesIndex']);
    Route::post('/accounts/parties', [AccountController::class, 'partyStore']);
    Route::put('/accounts/parties/{party}', [AccountController::class, 'partyUpdate']);
    Route::delete('/accounts/parties/{party}', [AccountController::class, 'partyDestroy']);


    // Payment Methods
    Route::get('/payment-methods', [PaymentMethodController::class, 'index']);
    Route::get('/admin/payment-methods', [PaymentMethodController::class, 'adminIndex'])->middleware('role:super_admin');
    Route::post('/admin/payment-methods', [PaymentMethodController::class, 'store'])->middleware('role:super_admin');
    Route::put('/admin/payment-methods/{id}', [PaymentMethodController::class, 'update'])->middleware('role:super_admin');
    Route::delete('/admin/payment-methods/{id}', [PaymentMethodController::class, 'destroy'])->middleware('role:super_admin');


    Route::get('/parties', [AccountController::class, 'partiesIndex']);
    Route::post('/parties', [AccountController::class, 'partyStore']);
    Route::put('/parties/{party}', [AccountController::class, 'partyUpdate']);
    Route::delete('/parties/{party}', [AccountController::class, 'partyDestroy']);

    // Hotspot (vouchers) — rejected when the system is set to PPPoE only.
    Route::middleware('hotspot')->group(function () {
        // Vouchers — generate, list/show scoped, export; lifecycle.
        Route::get('/vouchers', [VoucherController::class, 'index']);
        Route::get('/vouchers/export', [VoucherController::class, 'exportCsv']);
        Route::get('/vouchers/export-xlsx', [VoucherController::class, 'exportXlsx']);
        Route::get('/vouchers/print', [VoucherController::class, 'printSheet']);
        Route::get('/vouchers/next-serial', [VoucherController::class, 'nextSerial']);
        Route::post('/vouchers/generate', [VoucherController::class, 'generate'])->middleware('permission:generate_voucher');
        Route::post('/vouchers/redeem', [VoucherController::class, 'redeem']);

        // Voucher distribution — Reseller hands off already-generated "ready" stock to a
        // Seller. Reseller-only to create (not relevant for an Admin account, which only
        // views the resulting history below); the role: gate is deliberate belt-and-braces
        // on top of permission:, matching the PPPoE routes' pattern.
        Route::get('/vouchers/transfers', [VoucherTransferController::class, 'index']);
        Route::post('/vouchers/transfers', [VoucherTransferController::class, 'store'])->middleware(['role:reseller', 'permission:transfer_voucher']);
        Route::post('/vouchers/{voucher}/sell', [VoucherController::class, 'sell']);
        Route::get('/vouchers/{voucher}', [VoucherController::class, 'show']);
        Route::get('/vouchers/{voucher}/card', [VoucherController::class, 'card']);
        Route::get('/vouchers/{voucher}/usage', [VoucherController::class, 'usage']);
        Route::delete('/vouchers/{voucher}', [VoucherController::class, 'destroy'])->middleware('permission:delete_voucher');
        Route::patch('/vouchers/{voucher}/disable', [VoucherController::class, 'disable']);
        Route::patch('/vouchers/{voucher}/enable', [VoucherController::class, 'enable']);
        Route::patch('/vouchers/{voucher}/reset-mac', [VoucherController::class, 'resetMac']);
        Route::patch('/vouchers/{voucher}/update-mac', [VoucherController::class, 'updateMac']);
        Route::patch('/vouchers/{voucher}/mac', [VoucherController::class, 'updateMac']);
        Route::patch('/vouchers/{voucher}/change-password', [VoucherController::class, 'changePassword']);
    });

    // PPPoE subscribers — admin + reseller only. The role: gate is deliberate
    // belt-and-braces on top of permission:, so a well-meaning flip of a
    // system_permissions row can never hand PPPoE to the seller tier.
    Route::middleware('role:admin,reseller')->group(function () {
        Route::get   ('/pppoe/customers',                        [PppoeCustomerController::class, 'index'])       ->middleware('permission:view_pppoe');
        Route::get   ('/pppoe/customers/summary',                [PppoeCustomerController::class, 'summary'])     ->middleware('permission:view_pppoe');
        Route::get   ('/pppoe/customers/export',                 [PppoeCustomerController::class, 'exportCsv'])   ->middleware('permission:view_pppoe');
        Route::get   ('/pppoe/sessions',                         [PppoeCustomerController::class, 'liveSessions']) ->middleware('permission:view_pppoe');
        Route::get   ('/pppoe/recharges',                        [PppoeRechargeController::class, 'index'])       ->middleware('permission:view_pppoe');
        Route::get   ('/reports/pppoe-sales-summary',            [ReportController::class, 'pppoeSalesSummary'])  ->middleware('permission:view_pppoe');
        Route::get   ('/reports/pppoe-commission-summary',       [ReportController::class, 'pppoeCommissionSummary'])->middleware('permission:view_pppoe');
        Route::get   ('/pppoe/customers/check-username',         [PppoeCustomerController::class, 'checkUsername'])->middleware('permission:view_pppoe,create_pppoe_customer');
        Route::get   ('/pppoe/customers/next-credentials',        [PppoeCustomerController::class, 'nextCredentials'])->middleware('permission:view_pppoe,create_pppoe_customer');
        Route::post  ('/pppoe/customers',                        [PppoeCustomerController::class, 'store'])       ->middleware('permission:create_pppoe_customer');
        Route::get   ('/pppoe/customers/{customer}',             [PppoeCustomerController::class, 'show'])        ->middleware('permission:view_pppoe');
        Route::get   ('/pppoe/customers/{customer}/sessions',    [PppoeCustomerController::class, 'sessions'])    ->middleware('permission:view_pppoe');
        Route::get   ('/pppoe/customers/{customer}/usage',       [PppoeCustomerController::class, 'usage'])       ->middleware('permission:view_pppoe');
        Route::put   ('/pppoe/customers/{customer}',             [PppoeCustomerController::class, 'update'])      ->middleware('permission:create_pppoe_customer');
        Route::patch ('/pppoe/customers/{customer}/plan',        [PppoeCustomerController::class, 'changePlan'])  ->middleware('permission:create_pppoe_customer');
        Route::get   ('/pppoe/customers/{customer}/change-package-preview', [PppoeCustomerController::class, 'previewChangePackage'])->middleware('permission:view_pppoe,create_pppoe_customer');
        Route::post  ('/pppoe/customers/{customer}/change-package', [PppoeCustomerController::class, 'changePackage'])->middleware('permission:create_pppoe_customer,recharge_pppoe_customer');
        Route::patch ('/pppoe/customers/{customer}/suspend',     [PppoeCustomerController::class, 'suspend'])     ->middleware('permission:suspend_pppoe_customer');
        Route::patch ('/pppoe/customers/{customer}/resume',      [PppoeCustomerController::class, 'resume'])      ->middleware('permission:suspend_pppoe_customer');
        Route::post  ('/pppoe/customers/{customer}/disconnect',  [PppoeCustomerController::class, 'disconnect'])  ->middleware('permission:suspend_pppoe_customer');
        Route::post  ('/pppoe/customers/{customer}/recharge',    [PppoeRechargeController::class, 'store'])       ->middleware('permission:recharge_pppoe_customer');
        Route::delete('/pppoe/customers/{customer}',             [PppoeCustomerController::class, 'destroy'])     ->middleware('permission:delete_pppoe_customer');
    });

    // Reports — used-voucher package summary (scoped); drill-down via /vouchers.
    Route::get('/reports/package-summary', [ReportController::class, 'packageSummary'])->middleware('permission:reports');
    Route::get('/reports/reseller-summary', [ReportController::class, 'resellerSummary'])->middleware('permission:reports');

    // System Permissions Configuration Matrix
    Route::get('/permissions', [PermissionController::class, 'index']);
    Route::post('/permissions', [PermissionController::class, 'update'])->middleware('role:super_admin');

    // Voucher card design template — read, save, and reset.
    Route::middleware('hotspot')->group(function () {
        Route::get('/voucher-template', [VoucherTemplateController::class, 'index']);
        // Designing the card is a Settings task: Super Admin only (reading stays open for printing).
        Route::post('/voucher-template', [VoucherTemplateController::class, 'save'])->middleware('role:super_admin');
        Route::delete('/voucher-template', [VoucherTemplateController::class, 'reset'])->middleware('role:super_admin');
    });

    // Branding Settings — update.
    Route::post('/settings/branding', [BrandingSettingController::class, 'update'])->middleware('role:super_admin');

    // NAS / router management (admin only). List is readable by all authed users.
    Route::get('/nas', [NasController::class, 'index']);

    // Voucher Diagnostics & Online Users — readable by all authenticated roles.
    Route::get('/radius/server-log', [RadiusController::class, 'serverLog']);
    Route::get('/radius/diagnose/{code}', [RadiusController::class, 'diagnoseVoucher']);
    Route::get('/radius/online-users', [RadiusController::class, 'onlineUsers']);
    Route::get('/radius/session-usage', [RadiusController::class, 'sessionUsage']);
    Route::post('/radius/disconnect-user', [RadiusController::class, 'disconnectUser']);

    // Seasons lookup readable by all authenticated roles
    Route::get('/seasons', [SeasonController::class, 'index']);

    // Integration API tokens — named, ability-scoped Sanctum tokens a user issues for a
    // third-party app (e.g. a PMS selling vouchers through their reseller/seller account).
    // Scoped to the caller's own tokens only (no route-model binding across users).
    Route::get('/api-tokens/abilities', [IntegrationTokenController::class, 'abilities'])->middleware('role:super_admin');
    Route::middleware(['role:super_admin', 'permission:manage_api_tokens'])->group(function () {
        Route::get('/api-tokens', [IntegrationTokenController::class, 'index']);
        Route::post('/api-tokens', [IntegrationTokenController::class, 'store']);
        Route::delete('/api-tokens/{id}', [IntegrationTokenController::class, 'destroy']);
    });

    Route::middleware(['role:super_admin', 'permission:manage_high_availability'])->prefix('ha')->group(function () {
        Route::get('/state', [HighAvailabilityController::class, 'state']);
        Route::post('/requests', [HighAvailabilityController::class, 'request'])->middleware('throttle:ha-request');
        Route::get('/orphans/{name}', [HighAvailabilityController::class, 'orphan']);
        Route::post('/orphans/{name}/review', [HighAvailabilityController::class, 'review']);
    });

    // Settings area — Super Admin only (Nepal Airlink tier).
    Route::middleware('role:super_admin')->group(function () {
        Route::get('/admin/security/totp', [SecurityController::class, 'totp']);
        Route::put('/admin/security/totp', [SecurityController::class, 'updateTotp']);
        Route::post('/admin/security/totp/reset/{user}', [SecurityController::class, 'resetUserTotp']);
        Route::get('/admin/system-loads', [UserController::class, 'systemLoadHistory']);
        Route::post('/admin/system-load', [UserController::class, 'systemLoad']);
        Route::post('/nas', [NasController::class, 'store']);
        Route::put('/nas/{nas}', [NasController::class, 'update']);
        Route::delete('/nas/{nas}', [NasController::class, 'destroy']);
        Route::get('/login-logs', [LoginLogController::class, 'index']);
    });

    // RADIUS diagnostics: the NAS page (Super Admin) and the RADIUS logs page (Admin) both use these.
    Route::middleware('role:admin,super_admin')->group(function () {
        Route::get('/radius/status', [RadiusController::class, 'status']);
        Route::get('/radius/auth-logs', [RadiusController::class, 'authLogs']);
        Route::get('/radius/clients-config', [RadiusController::class, 'clientsConfig']);
        Route::post('/radius/test-auth', [RadiusController::class, 'testAuth']);
        Route::post('/radius/restart', [RadiusController::class, 'restart']);
    });

    Route::middleware('role:admin')->group(function () {
        Route::post('/admin/impersonate/{user}', [AuthController::class, 'impersonate']);
        Route::patch('/users/{user}/gb-rate', [UserController::class, 'updateGbRate']);

    });

    // System & Network Monitoring — Super Admin only.
    Route::middleware('role:super_admin')->group(function () {
        Route::get('/admin/monitoring/overview', [MonitoringController::class, 'overview']);
        Route::get('/admin/monitoring/nas-status', [MonitoringController::class, 'nasStatus']);
        Route::post('/admin/monitoring/quick-action', [MonitoringController::class, 'quickAction']);
    });

    // Seasons management — Settings area, Super Admin only.
    Route::put('/seasons/{season}', [SeasonController::class, 'update'])->middleware('role:super_admin');
});
