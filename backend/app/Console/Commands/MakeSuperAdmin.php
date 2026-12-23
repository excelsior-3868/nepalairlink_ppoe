<?php

namespace App\Console\Commands;

use App\Models\User;
use Illuminate\Console\Command;
use Illuminate\Support\Facades\Hash;

class MakeSuperAdmin extends Command
{
    protected $signature = 'user:make-super-admin {username : Existing username to promote, or a new one to create} {--name= : Display name when creating}';

    protected $description = 'Promote a user to Super Admin, or create one (prompts for a password).';

    public function handle(): int
    {
        $username = (string) $this->argument('username');
        $user = User::where('username', $username)->first();

        if ($user) {
            if (! $this->confirm("Promote existing user '{$username}' (currently {$user->role}) to super_admin?")) {
                return self::FAILURE;
            }
            $user->forceFill(['role' => 'super_admin', 'parent_id' => null])->save();
            $this->info("'{$username}' is now a Super Admin.");

            return self::SUCCESS;
        }

        $password = $this->secret('Password for the new Super Admin (min 10 chars)');
        if (strlen((string) $password) < 10) {
            $this->error('Password too short.');

            return self::FAILURE;
        }

        User::create([
            'name' => $this->option('name') ?: $username,
            'username' => $username,
            'password' => Hash::make($password),
            'role' => 'super_admin',
            'status' => 'active',
        ]);
        $this->info("Super Admin '{$username}' created.");

        return self::SUCCESS;
    }
}
