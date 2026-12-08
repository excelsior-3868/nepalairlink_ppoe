<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta name="robots" content="noindex, nofollow">
<title>{{ $state === 'restored' ? 'Service active' : 'Service suspended' }} | {{ $company }}</title>
{{-- Self-contained on purpose: the subscriber cannot reach any other host, so no external fonts, scripts or images. --}}
<style>
  :root { --brand: {{ $color }}; --ink: #0f172a; --body: #334155; --muted: #64748b; --line: #e2e8f0; --soft: #f8fafc; }
  * { box-sizing: border-box; margin: 0; padding: 0; }
  body { font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, "Helvetica Neue", Arial, sans-serif; background: #f1f5f9; color: var(--body); line-height: 1.55; -webkit-font-smoothing: antialiased; }
  .top { background: #fff; border-bottom: 1px solid var(--line); }
  .top div { max-width: 560px; margin: 0 auto; padding: 16px 20px; display: flex; align-items: center; justify-content: space-between; gap: 12px; }
  .brand { display: flex; align-items: center; gap: 10px; color: var(--brand); font-weight: 700; font-size: 18px; letter-spacing: -.01em; }
  .brand img { height: 28px; width: 28px; object-fit: contain; }
  .tag { color: var(--muted); font-size: 13px; }
  .card { max-width: 560px; margin: 24px auto; background: #fff; border: 1px solid var(--line); border-radius: 12px; padding: 28px 24px; box-shadow: 0 1px 2px rgba(15, 23, 42, .04); }
  .chip { display: inline-flex; align-items: center; gap: 8px; font-size: 13px; font-weight: 600; padding: 4px 12px; border-radius: 999px; background: #fef2f2; color: #b91c1c; }
  .chip::before { content: ""; width: 8px; height: 8px; border-radius: 50%; background: currentColor; }
  .chip.ok { background: #f0fdf4; color: #15803d; }
  h1 { color: var(--ink); font-size: 24px; line-height: 1.3; letter-spacing: -.01em; margin: 16px 0 8px; }
  .lead { font-size: 16px; }
  .due { margin-top: 24px; background: var(--soft); border: 1px solid var(--line); border-radius: 10px; padding: 18px 20px; }
  .label { font-size: 12px; font-weight: 600; letter-spacing: .06em; text-transform: uppercase; color: var(--muted); }
  .amount { color: var(--ink); font-size: 30px; font-weight: 700; letter-spacing: -.02em; margin: 2px 0; }
  .sub { font-size: 14px; }
  h2 { margin: 28px 0 4px; }
  dl div { display: flex; justify-content: space-between; gap: 16px; padding: 12px 0; border-top: 1px solid var(--line); font-size: 15px; }
  dt { color: var(--muted); }
  dd { color: var(--ink); font-weight: 600; text-align: right; }
  .note { margin-top: 24px; padding: 14px 16px; border-radius: 10px; background: #eff6ff; color: #1e3a8a; font-size: 14px; }
  footer { text-align: center; color: var(--muted); font-size: 13px; padding: 4px 20px 32px; }
  @media (max-width: 600px) { .card { margin: 16px 12px; padding: 24px 20px; } }
</style>
</head>
<body>
<header class="top"><div>
  <span class="brand">@if ($logo)<img src="{{ $logo }}" alt="">@endif{{ $company }}</span>
  <span class="tag">Customer notice</span>
</div></header>

<main class="card">
@if ($state === 'restored')
  <span class="chip ok">Service active</span>
  <h1>Your payment has been received</h1>
  <p class="lead">Hello {{ $customer->full_name }}, your package is active until
    <strong>{{ $customer->expires_at?->format('d M Y') }}</strong>.</p>
  <p class="note">Your connection is being restored. If this page keeps appearing,
    restart your router: switch it off for 10 seconds, then on again.</p>
@elseif ($state === 'disabled')
  <span class="chip">Service suspended</span>
  <h1>Your internet service has been suspended</h1>
  <p class="lead">Hello {{ $customer->full_name }},
    @if ($customer->status === 'expired' && $customer->expires_at)
      your package expired on <strong>{{ $customer->expires_at->format('d M Y') }}</strong>.
    @else
      your service is currently suspended.
    @endif
    Please renew your package to restore your connection.</p>

  @if ($due !== null)
    <div class="due">
      <p class="label">Amount due</p>
      <p class="amount">NRs. {{ number_format($due, 2) }}</p>
      @if ($customer->plan)
        <p class="sub">{{ $customer->plan->name }}@if ($customer->plan->validity_days) &middot; {{ $customer->plan->validity_days }} days @endif</p>
      @endif
    </div>
  @endif

  <h2 class="label">Account details</h2>
  <dl>
    <div><dt>Customer ID</dt><dd>{{ $customer->customer_code ?: $customer->id }}</dd></div>
    <div><dt>Service name</dt><dd>{{ $customer->username }}</dd></div>
    @if ($customer->plan)
      <div><dt>Package</dt><dd>{{ $customer->plan->name }}</dd></div>
    @endif
    @if ($customer->expires_at)
      <div><dt>Expired on</dt><dd>{{ $customer->expires_at->format('d M Y, h:i A') }}</dd></div>
    @endif
  </dl>

  <p class="note">Your connection is restored automatically within a few minutes of renewal.</p>
@else
  <span class="chip">Service unavailable</span>
  <h1>Your internet service is currently unavailable</h1>
  <p class="lead">This usually means your package has expired. Please renew your package to restore your connection.</p>
  <p class="note">Keep your customer ID or service name ready when you renew.</p>
@endif
</main>

<footer>&copy; {{ date('Y') }} {{ $company }}</footer>
</body>
</html>
