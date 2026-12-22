<?php

namespace App\Services;

/** Reads the files the HA host agent writes (state, status, history) and writes switch requests. */
class HaStateService
{
    public const NOT_INSTALLED = 'HA agent not installed on this server';

    public function dir(): string
    {
        return rtrim((string) config('services.golden_ha.dir'), '/');
    }

    /** @return array{state: ?array, status: ?array, history: list<string>, message?: string} */
    public function snapshot(): array
    {
        $state = $this->readJson('ha-state.json');
        $status = $this->readJson('ha-status.json');
        $history = $this->tail('ha-history.log', 50);

        $out = ['state' => $state, 'status' => $status, 'history' => $history];
        if ($state === null) {
            $out['message'] = self::NOT_INSTALLED;
        }

        return $out;
    }

    public function isRunning(): bool
    {
        return ($this->readJson('ha-status.json')['state'] ?? null) === 'running';
    }

    /** Atomic: temp file in the same directory, then rename() (which also triggers the path unit). */
    public function writeRequest(array $request): void
    {
        $dir = $this->dir();
        $tmp = tempnam($dir, '.ha-request.');
        if ($tmp === false) {
            throw new \RuntimeException('cannot create request file');
        }
        try {
            if (file_put_contents($tmp, json_encode($request, JSON_UNESCAPED_SLASHES)."\n") === false) {
                throw new \RuntimeException('cannot write request file');
            }
            chmod($tmp, 0644);
            if (! rename($tmp, $dir.'/ha-request.json')) {
                throw new \RuntimeException('cannot move request file into place');
            }
        } finally {
            if (file_exists($tmp)) {
                @unlink($tmp);
            }
        }
    }

    private function readJson(string $file): ?array
    {
        $raw = @file_get_contents($this->dir().'/'.$file);
        if ($raw === false) {
            return null;
        }
        $data = json_decode($raw, true);

        return is_array($data) ? $data : null;
    }

    /** @return list<string> */
    private function tail(string $file, int $n): array
    {
        $lines = @file($this->dir().'/'.$file, FILE_IGNORE_NEW_LINES | FILE_SKIP_EMPTY_LINES);

        return $lines === false ? [] : array_slice($lines, -$n);
    }
}
