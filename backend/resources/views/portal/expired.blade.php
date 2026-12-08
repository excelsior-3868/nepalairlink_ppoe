<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta name="robots" content="noindex, nofollow">
<title>{{ $state === 'restored' ? 'Account active' : 'Internet disabled' }} | {{ $company }}</title>
{{-- Self-contained on purpose: the subscriber cannot reach any other host, so no external fonts, scripts or images. --}}
<style>
  :root { --brand: {{ $color }}; --alert: #c62828; --ok: #2e7d32; --ink: #1f2933; --muted: #616e7c; --line: #e4e7eb; }
  * { box-sizing: border-box; margin: 0; padding: 0; }
  body { font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, Arial, sans-serif; color: var(--ink); background: #f5f7fa; line-height: 1.5; }
  header { background: var(--brand); color: #fff; padding: 12px 20px; font-weight: 600; font-size: 17px; display: flex; align-items: center; gap: 12px; }
  header img { height: 36px; width: 36px; object-fit: contain; background: #fff; border-radius: 6px; padding: 2px; }
  .banner { background: var(--alert); color: #fff; text-align: center; padding: 22px 16px; font-size: 24px; font-weight: 700; letter-spacing: .3px; }
  .banner.ok { background: var(--ok); }
  main { max-width: 640px; margin: 0 auto; padding: 24px 20px 40px; }
  p { margin-bottom: 12px; }
  h2 { font-size: 17px; margin: 24px 0 10px; }
  table { width: 100%; border-collapse: collapse; background: #fff; border: 1px solid var(--line); border-radius: 8px; overflow: hidden; }
  th, td { text-align: left; padding: 11px 14px; border-bottom: 1px solid var(--line); font-size: 15px; vertical-align: top; }
  tr:last-child th, tr:last-child td { border-bottom: 0; }
  th { width: 42%; color: var(--muted); font-weight: 500; }
  td.due { font-weight: 700; color: var(--alert); }
  .box { background: #fff; border: 1px solid var(--line); border-left: 4px solid var(--brand); border-radius: 8px; padding: 14px 16px; margin-top: 20px; }
  .box p:last-child { margin-bottom: 0; }
  a.tel { color: var(--brand); font-weight: 700; text-decoration: none; }
  footer { text-align: center; color: var(--muted); font-size: 13px; margin-top: 28px; }
</style>
</head>
<body>
<header>@if ($logo)<img src="{{ $logo }}" alt="">@endif<span>{{ $company }}</span></header>

@if ($state === 'restored')
  <div class="banner ok">Your account is active</div>
  <main>
    <p>Dear {{ $customer->full_name }},</p>
    <p>Your payment has been received and your package is active until
      <strong>{{ $customer->expires_at?->format('d M Y') }}</strong>.</p>
    <p>Your connection is being restored. If this page keeps appearing,
      please <strong>restart your router</strong> (switch it off for 10 seconds, then on again).</p>
  </main>
@elseif ($state === 'disabled')
  <div class="banner">ACCOUNT DISABLED</div>
  <main>
    <p><strong>Dear {{ $customer->full_name }},</strong></p>
    <p>You are seeing this page because your internet has been
      <strong>disabled</strong>{{ $customer->status === 'expired' ? ' as your package has expired' : '' }}.</p>

    <h2>Your account details</h2>
    <table>
      <tr><th>Customer ID</th><td>{{ $customer->customer_code ?: $customer->id }}</td></tr>
      <tr><th>Service name</th><td>{{ $customer->username }}</td></tr>
      @if ($customer->plan)
        <tr><th>Internet package</th><td>{{ $customer->plan->name }}@if ($customer->plan->validity_days) ({{ $customer->plan->validity_days }} days)@endif</td></tr>
      @endif
      @if ($customer->expires_at)
        <tr><th>Expired on</th><td>{{ $customer->expires_at->format('d M Y, h:i A') }}</td></tr>
      @endif
      @if ($due !== null)
        <tr><th>Amount due</th><td class="due">NRs. {{ number_format($due, 2) }}</td></tr>
      @endif
    </table>

    <div class="box">
      <p><strong>To reactivate your internet, please renew your package.</strong></p>
      @if ($resellerName || $resellerPhone)
        <p>Contact your service provider{{ $resellerName ? ': '.$resellerName : '' }}
          @if ($resellerPhone) &mdash; <a class="tel" href="tel:{{ $resellerPhone }}">{{ $resellerPhone }}</a>@endif
        </p>
      @endif
      @if ($supportPhone)
        <p>Customer support: <a class="tel" href="tel:{{ $supportPhone }}">{{ $supportPhone }}</a></p>
      @endif
      <p>Your internet is restored automatically within a few minutes of renewal.</p>
    </div>
  </main>
@else
  <div class="banner">INTERNET DISABLED</div>
  <main>
    <p><strong>Dear Customer,</strong></p>
    <p>Your internet is currently disabled, most likely because your package has expired.</p>
    <div class="box">
      <p><strong>To reactivate your internet, please renew your package.</strong></p>
      @if ($supportPhone)
        <p>Customer support: <a class="tel" href="tel:{{ $supportPhone }}">{{ $supportPhone }}</a></p>
      @endif
      <p>Please keep your customer ID or service name ready when you call.</p>
    </div>
  </main>
@endif

<footer>&copy; {{ date('Y') }} {{ $company }}</footer>
</body>
</html>
