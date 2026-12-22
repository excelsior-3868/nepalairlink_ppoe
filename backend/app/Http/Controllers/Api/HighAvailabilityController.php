<?php

namespace App\Http\Controllers\Api;

use App\Http\Controllers\Controller;
use App\Models\User;
use App\Services\HaStateService;
use App\Services\Totp;
use Illuminate\Http\JsonResponse;
use Illuminate\Http\Request;
use Illuminate\Http\Response;
use Illuminate\Support\Facades\DB;
use Illuminate\Support\Facades\Log;
use Illuminate\Support\Str;

/** Settings -> High Availability: state, switch requests (confirm text + TOTP), orphan review. */
class HighAvailabilityController extends Controller
{
    private const CONFIRM = [
        'switch_to_local' => 'SWITCH TO LOCAL',
        'take_over' => 'TAKE OVER',
        'freeze' => 'FREEZE VPS',
        'unfreeze' => 'UNFREEZE VPS',
    ];
    private const ORPHAN_NAME = '/^orphaned-\d{8}-\d{4}\.sql$/D';

    public function __construct(private HaStateService $ha) {}

    public function state(): JsonResponse
    {
        return $this->ok($this->ha->snapshot());
    }

    public function request(Request $request): JsonResponse
    {
        $data = $request->validate([
            'action' => ['required', 'in:switch_to_local,take_over,freeze,unfreeze'],
            'confirm' => ['required', 'string'],
            'code' => ['required', 'string', 'max:32'],
        ]);
        if ($data['confirm'] !== self::CONFIRM[$data['action']]) {
            return $this->fail('Confirmation text does not match.', 422);
        }

        if (in_array($data['action'], ['freeze', 'unfreeze'], true)) {
            $state = $this->ha->snapshot()['state'] ?? null;
            if (($state['site'] ?? null) !== 'vps') {
                return $this->fail('Freeze is only available on the VPS.', 422);
            }
            $frozen = ($state['frozen'] ?? false) === true;
            if ($data['action'] === 'freeze' && $frozen) {
                return $this->fail('The VPS is already frozen.', 422);
            }
            if ($data['action'] === 'unfreeze' && ! $frozen) {
                return $this->fail('The VPS is not frozen.', 422);
            }
        }

        $user = $request->user();
        $step = Totp::verify($user->totp_secret ?? '', $data['code']);
        if ($step === null || ($user->totp_last_step !== null && $step <= $user->totp_last_step)) {
            return $this->fail('Invalid authentication code.', 422);
        }

        if ($this->ha->isRunning()) {
            return $this->fail('A switch is already running.', 409);
        }

        // Consume the step atomically so two parallel requests cannot share one code.
        $claimed = User::whereKey($user->id)
            ->where(fn ($q) => $q->whereNull('totp_last_step')->orWhere('totp_last_step', '<', $step))
            ->update(['totp_last_step' => $step]);
        if ($claimed === 0) {
            return $this->fail('Invalid authentication code.', 422);
        }

        $this->ha->writeRequest([
            'action' => $data['action'],
            'requested_by' => $user->username,
            'requested_at' => now()->utc()->format('Y-m-d\TH:i:s\Z'),
            'nonce' => (string) Str::uuid(),
        ]);
        Log::info('ha.request', ['user' => $user->username, 'action' => $data['action']]);

        return $this->ok(null, [
            'freeze' => 'Freeze requested.',
            'unfreeze' => 'Unfreeze requested.',
        ][$data['action']] ?? 'Switch requested.', 202);
    }

    public function orphan(string $name): Response
    {
        $row = $this->orphanRow($name);
        if (! $row) {
            abort(404);
        }

        return response((string) $row->content, 200, [
            'Content-Type' => 'text/plain; charset=UTF-8',
            'Content-Disposition' => 'attachment; filename="'.$name.'"',
        ]);
    }

    public function review(Request $request, string $name): JsonResponse
    {
        $row = $this->orphanRow($name);
        if (! $row) {
            abort(404);
        }
        $updated = DB::connection('golden_ha')->table('orphans')
            ->where('name', $name)->whereNull('reviewed_by')
            ->update(['reviewed_by' => $request->user()->username, 'reviewed_at' => now()->utc()->format('Y-m-d H:i:s')]);
        if ($updated === 0) {
            return $this->fail('Already reviewed.', 409);
        }
        Log::info('ha.orphan_review', ['user' => $request->user()->username, 'name' => $name]);

        return $this->ok(null, 'Marked as reviewed.');
    }

    /** Name is validated before any DB access; an unreachable golden_ha (the Local server) is a 404. */
    private function orphanRow(string $name): ?object
    {
        if (! preg_match(self::ORPHAN_NAME, $name)) {
            abort(404);
        }
        try {
            return DB::connection('golden_ha')->table('orphans')->where('name', $name)->first();
        } catch (\Throwable) {
            return null;
        }
    }
}
