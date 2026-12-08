<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta name="robots" content="noindex, nofollow">
<title>Account notice | {{ $company }}</title>
{{-- Self-contained on purpose: the subscriber cannot reach any other host, so no external fonts, scripts or images. --}}
<style>
  :root { --brand: {{ $color }}; --ink: #0f172a; --body: #334155; --muted: #64748b; --line: #e2e8f0; --warn: #b45309; }
  * { box-sizing: border-box; margin: 0; padding: 0; }
  body { font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, "Helvetica Neue", Arial, sans-serif; background: #eef2f6; color: var(--body); line-height: 1.65; -webkit-font-smoothing: antialiased; }
  .band { background-color: var(--brand); background-image: radial-gradient(rgba(255, 255, 255, .07) 1px, transparent 1px); background-size: 18px 18px; height: 176px; }
  .band div { max-width: 600px; margin: 0 auto; padding: 22px 20px; display: flex; align-items: center; justify-content: space-between; gap: 12px; }
  .brand { display: flex; align-items: center; gap: 10px; color: #fff; font-weight: 700; font-size: 19px; letter-spacing: -.01em; }
  .brand img { height: 28px; width: 28px; object-fit: contain; background: #fff; border-radius: 6px; padding: 2px; }
  .tag { color: rgba(255, 255, 255, .75); font-size: 13px; }
  .card { position: relative; max-width: 560px; margin: -100px auto 24px; background: #fff; border-radius: 16px; padding: 36px 32px; box-shadow: 0 12px 32px rgba(15, 23, 42, .10), 0 1px 3px rgba(15, 23, 42, .06); }
  .head { display: flex; align-items: center; gap: 14px; margin-bottom: 22px; }
  .icon { flex: none; width: 48px; height: 48px; border-radius: 50%; background: #fffbeb; border: 1px solid #fde68a; display: grid; place-items: center; color: var(--warn); }
  .over { font-size: 12px; font-weight: 700; letter-spacing: .08em; text-transform: uppercase; color: var(--warn); }
  .greet { color: var(--ink); font-size: 22px; font-weight: 700; letter-spacing: -.01em; line-height: 1.3; }
  .msg p { font-size: 16px; }
  .msg p + p { margin-top: 10px; }
  .due { margin-top: 26px; border-radius: 12px; background: #f5f8fc; border: 1px solid #dbe4f0; padding: 18px 20px; }
  .label { font-size: 12px; font-weight: 600; letter-spacing: .06em; text-transform: uppercase; color: var(--muted); }
  .amount { color: var(--ink); font-size: 30px; font-weight: 800; letter-spacing: -.02em; line-height: 1.25; margin: 4px 0 2px; }
  .pkg { font-size: 14px; color: var(--body); }
  .facts { margin-top: 12px; display: grid; grid-template-columns: repeat(2, minmax(0, 1fr)); gap: 12px; }
  .facts div { border: 1px solid var(--line); border-radius: 12px; padding: 12px 14px; }
  .facts dd { color: var(--ink); font-size: 15px; font-weight: 600; margin-top: 2px; overflow-wrap: anywhere; }
  footer { text-align: center; color: var(--muted); font-size: 13px; padding: 8px 20px 32px; }
  @media (max-width: 600px) { .card { margin: -100px 12px 20px; padding: 28px 20px; } .greet { font-size: 20px; } }
</style>
</head>
<body>
<header class="band"><div>
  <span class="brand">@if ($logo)<img src="{{ $logo }}" alt="">@endif{{ $company }}</span>
  <span class="tag">Customer notice</span>
</div></header>

<main class="card">
  <div class="head">
    <span class="icon" aria-hidden="true">
      <svg width="22" height="22" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><circle cx="12" cy="12" r="9"/><line x1="12" y1="7.5" x2="12" y2="12.5"/><line x1="12" y1="16.5" x2="12" y2="16.5"/></svg>
    </span>
    <div>
      <p class="over">Account notice</p>
      <p class="greet">Dear Valued Customer,</p>
    </div>
  </div>

  <div class="msg">
    <p>Your internet service has been temporarily suspended because of an unpaid balance on your account.</p>
    <p>Please clear your dues and your connection will be restored right away.</p>
  </div>

  @if ($customer)
    @if ($due !== null)
      <div class="due">
        <p class="label">Amount due</p>
        <p class="amount">NRs. {{ number_format($due, 2) }}</p>
        @if ($customer->plan)<p class="pkg">{{ $customer->plan->name }}</p>@endif
      </div>
    @endif
    <dl class="facts">
      <div><dt class="label">Customer ID</dt><dd>{{ $customer->customer_code ?: $customer->id }}</dd></div>
      <div><dt class="label">Service name</dt><dd>{{ $customer->username }}</dd></div>
    </dl>
  @endif
</main>

<footer>&copy; {{ date('Y') }} {{ $company }}</footer>
</body>
</html>
