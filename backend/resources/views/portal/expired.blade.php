<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta name="robots" content="noindex, nofollow">
<title>Service suspended | {{ $company }}</title>
{{-- Self-contained on purpose: the subscriber cannot reach any other host, so no external fonts, scripts or images. --}}
<style>
  :root { --brand: {{ $color }}; --ink: #0f172a; --body: #334155; --muted: #64748b; --line: #e2e8f0; }
  * { box-sizing: border-box; margin: 0; padding: 0; }
  body { font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, "Helvetica Neue", Arial, sans-serif; background: #f1f5f9; color: var(--body); line-height: 1.6; -webkit-font-smoothing: antialiased; }
  .top { background: #fff; border-bottom: 1px solid var(--line); }
  .top div { max-width: 560px; margin: 0 auto; padding: 16px 20px; display: flex; align-items: center; justify-content: space-between; gap: 12px; }
  .brand { display: flex; align-items: center; gap: 10px; color: var(--brand); font-weight: 700; font-size: 18px; letter-spacing: -.01em; }
  .brand img { height: 28px; width: 28px; object-fit: contain; }
  .tag { color: var(--muted); font-size: 13px; }
  .card { max-width: 560px; margin: 24px auto; background: #fff; border: 1px solid var(--line); border-radius: 12px; padding: 32px 28px; box-shadow: 0 1px 2px rgba(15, 23, 42, .04); }
  .greet { color: var(--ink); font-size: 18px; font-weight: 600; margin-bottom: 16px; }
  .card > p { font-size: 16px; }
  .card > p + p { margin-top: 12px; }
  dl { margin-top: 28px; border-top: 1px solid var(--line); }
  dl div { display: flex; justify-content: space-between; gap: 16px; padding: 12px 0; border-bottom: 1px solid var(--line); font-size: 15px; }
  dt { color: var(--muted); }
  dd { color: var(--ink); font-weight: 600; text-align: right; }
  dl .due dd { font-size: 17px; font-weight: 700; }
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
  <p class="greet">Dear Valued Customer,</p>
  <p>Your internet service has been temporarily suspended because of an unpaid balance on your account.</p>
  <p>Please clear your dues and your connection will be restored right away.</p>

  @if ($customer)
    <dl>
      <div><dt>Customer ID</dt><dd>{{ $customer->customer_code ?: $customer->id }}</dd></div>
      <div><dt>Service name</dt><dd>{{ $customer->username }}</dd></div>
      @if ($customer->plan)
        <div><dt>Package</dt><dd>{{ $customer->plan->name }}</dd></div>
      @endif
      @if ($due !== null)
        <div class="due"><dt>Amount due</dt><dd>NRs. {{ number_format($due, 2) }}</dd></div>
      @endif
    </dl>
  @endif
</main>

<footer>&copy; {{ date('Y') }} {{ $company }}</footer>
</body>
</html>
