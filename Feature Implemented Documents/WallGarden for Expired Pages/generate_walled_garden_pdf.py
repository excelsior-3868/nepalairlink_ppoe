"""Generate the Golden walled-garden implementation PDF (ReportLab)."""
import sys
from reportlab.lib.pagesizes import A4
from reportlab.lib.units import mm
from reportlab.lib import colors
from reportlab.lib.styles import getSampleStyleSheet, ParagraphStyle
from reportlab.platypus import (SimpleDocTemplate, Paragraph, Spacer, Table, TableStyle,
                                PageBreak, KeepTogether, Preformatted)
from reportlab.graphics.shapes import Drawing, Rect, String, Line, Polygon
from reportlab.pdfgen import canvas

OUT = sys.argv[1]
INK = colors.HexColor("#1f2937")
MUTED = colors.HexColor("#6b7280")
ACCENT = colors.HexColor("#1d4ed8")
ACCENT_BG = colors.HexColor("#eff6ff")
AMBER_BG = colors.HexColor("#fffbeb")
AMBER = colors.HexColor("#b45309")
GRID = colors.HexColor("#d1d5db")
HEAD_BG = colors.HexColor("#f3f4f6")

ss = getSampleStyleSheet()
H1 = ParagraphStyle("H1", parent=ss["Heading1"], fontSize=20, leading=24, textColor=INK, spaceAfter=4)
H2 = ParagraphStyle("H2", parent=ss["Heading2"], keepWithNext=1, fontSize=14, leading=18, textColor=ACCENT,
                    spaceBefore=14, spaceAfter=6)
H3 = ParagraphStyle("H3", parent=ss["Heading3"], keepWithNext=1, fontSize=11, leading=14, textColor=INK,
                    spaceBefore=8, spaceAfter=4)
BODY = ParagraphStyle("B", parent=ss["BodyText"], fontSize=9.5, leading=13.5, textColor=INK, spaceAfter=5)
SMALL = ParagraphStyle("S", parent=BODY, fontSize=8.5, leading=11.5, textColor=MUTED)
CELL = ParagraphStyle("C", parent=BODY, fontSize=8.3, leading=10.8, spaceAfter=0)
CELLB = ParagraphStyle("CB", parent=CELL, fontName="Helvetica-Bold")
BUL = ParagraphStyle("BL", parent=BODY, leftIndent=12, bulletIndent=2, spaceAfter=2)
CODE = ParagraphStyle("CODE", fontName="Courier", fontSize=7.6, leading=9.8, textColor=INK,
                      backColor=colors.HexColor("#f8fafc"), borderColor=GRID, borderWidth=0.5,
                      borderPadding=5, spaceBefore=3, spaceAfter=9)


class NumberedCanvas(canvas.Canvas):
    def __init__(self, *a, **k):
        super().__init__(*a, **k)
        self._pages = []

    def showPage(self):
        self._pages.append(dict(self.__dict__))
        self._startPage()

    def save(self):
        n = len(self._pages)
        for st in self._pages:
            self.__dict__.update(st)
            self.setFont("Helvetica", 7.5)
            self.setFillColor(MUTED)
            self.drawString(18 * mm, 10 * mm, "Golden Hub - Expired PPPoE Walled Garden - Implementation")
            self.drawRightString(A4[0] - 18 * mm, 10 * mm, f"Page {self._pageNumber} of {n}")
            self.setStrokeColor(GRID)
            self.line(18 * mm, 13 * mm, A4[0] - 18 * mm, 13 * mm)
            super().showPage()
        super().save()


def P(t, s=BODY):
    return Paragraph(t, s)


def bullets(items):
    return [Paragraph(i, BUL, bulletText="•") for i in items]


def table(rows, widths, head=True):
    data = [[P(c, CELLB if (head and r == 0) else CELL) for c in row] for r, row in enumerate(rows)]
    t = Table(data, colWidths=widths, repeatRows=1 if head else 0)
    st = [("GRID", (0, 0), (-1, -1), 0.4, GRID),
          ("VALIGN", (0, 0), (-1, -1), "TOP"),
          ("LEFTPADDING", (0, 0), (-1, -1), 4), ("RIGHTPADDING", (0, 0), (-1, -1), 4),
          ("TOPPADDING", (0, 0), (-1, -1), 3), ("BOTTOMPADDING", (0, 0), (-1, -1), 3)]
    if head:
        st.append(("BACKGROUND", (0, 0), (-1, 0), HEAD_BG))
    t.setStyle(TableStyle(st))
    return t


def code(text):
    return Preformatted(text, CODE)


def callout(text, bg=ACCENT_BG, border=ACCENT):
    t = Table([[P(text, BODY)]], colWidths=[174 * mm])
    t.setStyle(TableStyle([("BACKGROUND", (0, 0), (-1, -1), bg),
                           ("LINEBEFORE", (0, 0), (0, -1), 2.5, border),
                           ("LEFTPADDING", (0, 0), (-1, -1), 8), ("TOPPADDING", (0, 0), (-1, -1), 6),
                           ("BOTTOMPADDING", (0, 0), (-1, -1), 4)]))
    return t


# ---------------------------------------------------------------- flow diagram
def flow_diagram():
    W, H = 174 * mm, 262
    d = Drawing(W, H)
    bw, bh = 150, 58

    def box(x, y, title, sub, hi=False, warn=False):
        fill = ACCENT_BG if hi else (AMBER_BG if warn else colors.white)
        stroke = ACCENT if hi else (AMBER if warn else colors.HexColor("#9ca3af"))
        d.add(Rect(x, y, bw, bh, rx=6, ry=6, fillColor=fill, strokeColor=stroke, strokeWidth=1.1))
        d.add(String(x + bw / 2, y + bh - 15, title, fontName="Helvetica-Bold", fontSize=8.3,
                     fillColor=INK, textAnchor="middle"))
        for i, line in enumerate(sub):
            d.add(String(x + bw / 2, y + bh - 29 - i * 9.5, line, fontName="Helvetica", fontSize=7,
                         fillColor=MUTED, textAnchor="middle"))

    def arrow(x1, y1, x2, y2):
        d.add(Line(x1, y1, x2, y2, strokeColor=colors.HexColor("#6b7280"), strokeWidth=1))
        import math
        a = math.atan2(y2 - y1, x2 - x1)
        s = 5
        p = [x2, y2, x2 - s * math.cos(a - 0.45), y2 - s * math.sin(a - 0.45),
             x2 - s * math.cos(a + 0.45), y2 - s * math.sin(a + 0.45)]
        d.add(Polygon(p, fillColor=colors.HexColor("#6b7280"), strokeColor=None))

    c1, c2, c3 = 8, 8 + bw + 30, 8 + 2 * (bw + 30)
    r1, r2, r3 = H - 80, H - 80 - 88, H - 80 - 176
    d.add(String(8, H - 10, "Expired subscriber: from expiry to the notice page and back",
                 fontName="Helvetica-Bold", fontSize=9.5, fillColor=INK))
    # row 1
    box(c1, r1, "1. Package expires", ["expires_at passes", "pppoe:sync-status (every 5 min)"], warn=True)
    box(c2, r1, "2. Billing app", ["status = expired", "RADIUS rows -> restricted", "CoA disconnect"])
    box(c3, r1, "3. Router redials", ["FreeRADIUS accepts login", "Mikrotik-Group =", "PPPOE-EXPIRED-PROFILE"])
    arrow(c1 + bw, r1 + bh / 2, c2, r1 + bh / 2)
    arrow(c2 + bw, r1 + bh / 2, c3, r1 + bh / 2)
    # row 2 (right to left)
    box(c3, r2, "4. Restricted session", ["IP from 10.100.32.0/21", "DNS -> router, 1 h timeout", "everything else dropped"])
    box(c2, r2, "5. Any HTTP request", ["NAT: tcp/80 -> web proxy :8080", "proxy redirects to", "golden-disabled.../expired"])
    box(c1, r2, "6. Notice page", ["nginx -> Laravel portal", "identifies customer by IP", "shows dues + badges"], hi=True)
    arrow(c3 + bw / 2, r1, c3 + bw / 2, r2 + bh)
    arrow(c3, r2 + bh / 2, c2 + bw, r2 + bh / 2)
    arrow(c2, r2 + bh / 2, c1 + bw, r2 + bh / 2)
    # row 3
    box(c1, r3, "7. Customer pays", ["recharge in billing app", "status = active"])
    box(c2, r3, "8. Billing app", ["full RADIUS rows + speed", "CoA disconnect"])
    box(c3, r3, "9. Back online", ["paying pool 10.100.0.0/19", "normal profile and speed"], hi=True)
    arrow(c1 + bw / 2, r2, c1 + bw / 2, r3 + bh)
    arrow(c1 + bw, r3 + bh / 2, c2, r3 + bh / 2)
    arrow(c2 + bw, r3 + bh / 2, c3, r3 + bh / 2)
    return d


# ---------------------------------------------------------------- content
story = []
story += [P("Expired PPPoE Walled Garden", H1),
          P("Golden Hub (Golden tenant of Airlink Billing 3.0) - implementation record", SMALL),
          P("Implemented and verified 8 December 2026 - router: Golden NAS (MikroTik CCR2116-12G-4S+, "
            "RouterOS 7.19.6) - billing/portal server 169.58.174.21", SMALL),
          Spacer(1, 6)]

story.append(callout(
    "<b>Result.</b> A Golden PPPoE subscriber whose package expires is no longer rejected at login. "
    "They connect into a restricted profile, every web request they make is redirected to "
    "<b>http://golden-disabled.nepalairlink.com/expired</b>, and that page shows the agreed notice with their "
    "own amount due, package, customer ID and service name. Paying subscribers are not affected. "
    "When the customer recharges, they are disconnected once and reconnect with full service."))

# 1 concept
story.append(P("1. Concept", H2))
story.append(P("A <i>walled garden</i> lets a user connect but only reach an approved set of destinations. "
               "Before this work, an expired subscriber's login was simply rejected: the router kept "
               "retrying (about twice a minute per subscriber) and the customer saw only \"no internet\", "
               "with no reason and no next step. ISPs such as Vianet instead accept the login into a "
               "restricted network and show an \"account disabled\" page. This implementation does the same "
               "for Golden Hub."))
story.append(P("It is built from three parts that must all be in place:", BODY))
story.append(table([
    ["Part", "Where", "What it does"],
    ["1. Billing and RADIUS", "Laravel billing app (Golden) + shared FreeRADIUS",
     "Expired subscribers keep their password check but are put in the restricted MikroTik profile "
     "instead of being rejected."],
    ["2. Walled garden", "Golden MikroTik router",
     "Restricted subscribers get an address from a separate pool; firewall allows only DNS and the portal; "
     "all HTTP is redirected to the notice page."],
    ["3. Notice page", "Host nginx + Laravel portal route",
     "Identifies which subscriber is asking (by their IP) and shows their details and dues."],
], [36 * mm, 50 * mm, 88 * mm]))
story.append(Spacer(1, 4))
story.append(P("Scope: Golden tenant only. Mera and Annapurna share the FreeRADIUS server but are not changed "
               "in behaviour (see 4.3).", SMALL))

# 2 IP plan
story.append(P("2. IP ranges and addresses", H2))
story.append(table([
    ["Range / address", "Name on router", "Used for"],
    ["10.100.0.0/19<br/>(10.100.0.0 - 10.100.31.255)", "PPPOE-POOL 10.100.0.200 - 10.100.31.200",
     "Paying subscribers, normal internet. About 870 sessions."],
    ["10.100.32.0/21<br/>(10.100.32.0 - 10.100.39.255)", "PPPOE-EXPIRED 10.100.32.2 - 10.100.39.254",
     "Expired subscribers, walled garden only. 2,045 usable addresses."],
    ["10.100.0.1", "PPPoE GW (vlan100-PPPoE)",
     "Gateway and DNS server for both pools (local-address of the PPP profiles)."],
    ["182.93.80.178", "SUBISU uplink (vlanSUBISU934)", "Router public address; NAS IP seen by RADIUS and nginx."],
    ["111.119.46.2", "NDS uplink (vlanNDS3718)", "Second router public address; also a trusted portal peer."],
    ["169.58.174.21", "PORTAL_WHITELIST", "Billing server: FreeRADIUS, Golden billing app and the notice page."],
    ["golden-disabled.nepalairlink.com", "-",
     "Portal hostname. Cloudflare DNS record must stay <b>DNS only (grey cloud)</b>: proxied mode forces "
     "HTTPS, which the walled garden cannot serve."],
], [46 * mm, 50 * mm, 78 * mm]))
story.append(Spacer(1, 3))
story.append(P("The expired pool sits directly after the paying /19, so one rule can tell the two groups apart "
               "by source address. Expired subscribers also never fall inside rules written for 10.100.0.0/19.",
               SMALL))

# 3 flow
story.append(PageBreak())
story.append(P("3. Process flow", H2))
story.append(flow_diagram())
story.append(Spacer(1, 4))
steps = [
    "<b>Expiry.</b> The scheduler runs <font face='Courier'>pppoe:sync-status</font> every 5 minutes. A subscriber "
    "whose <font face='Courier'>expires_at</font> has passed is set to <font face='Courier'>status = expired</font>.",
    "<b>RADIUS rows.</b> The billing app rebuilds the subscriber's radcheck/radreply rows in restricted form "
    "(section 4.1) and sends a CoA Disconnect-Request so the live session drops.",
    "<b>Login.</b> The router dials again. FreeRADIUS checks the password, sees the restricted row and accepts "
    "the login with <font face='Courier'>Mikrotik-Group = PPPOE-EXPIRED-PROFILE</font> and no speed limit attribute.",
    "<b>Restricted session.</b> The profile gives an address from 10.100.32.0/21 and DNS 10.100.0.1. "
    "The session ends after 1 hour (Session-Timeout) and redials, as a safety net if a CoA is ever lost.",
    "<b>Redirect.</b> Any HTTP request (port 80) is NAT-redirected to the router's web proxy on port 8080. "
    "The proxy answers phone and PC connectivity checks and all other sites with a redirect to the portal. "
    "HTTPS and QUIC are refused immediately, so devices fall back to the captive-portal check.",
    "<b>Notice page.</b> The proxy fetches the portal page from the billing server and adds the subscriber's IP "
    "in X-Forwarded-For. The portal finds the live session with that IP and shows that subscriber's details.",
    "<b>Recharge.</b> When the customer pays and is recharged in the billing app, status returns to "
    "active, full RADIUS rows (including Mikrotik-Rate-Limit) are written, and a CoA disconnect is sent.",
    "<b>Back online.</b> The router redials, the subscriber gets an address in 10.100.0.0/19 with their "
    "normal profile and speed.",
]
for i, s in enumerate(steps, 1):
    story.append(Paragraph(s, BUL, bulletText=f"{i}."))

# 4 part 1
story.append(PageBreak())
story.append(P("4. Part 1 - Billing app and FreeRADIUS", H2))
story.append(P("4.1 RADIUS rows by subscriber status", H3))
story.append(P("FreeRADIUS reads only radcheck/radreply rows, so the billing app decides access by what it "
               "writes there. The policy lives in <font face='Courier'>PppoeRadiusService</font>.", BODY))
story.append(table([
    ["Status", "radcheck", "radreply", "Result"],
    ["active", "Cleartext-Password, Simultaneous-Use := 1",
     "Acct-Interim-Interval, Mikrotik-Group (plan profile), Mikrotik-Rate-Limit, ...",
     "Normal service, paying pool"],
    ["expired (restricted)", "Cleartext-Password, Simultaneous-Use := 1",
     "Acct-Interim-Interval := 300<br/>Mikrotik-Group := PPPOE-EXPIRED-PROFILE<br/>Session-Timeout := 3600",
     "Walled garden. No Mikrotik-Rate-Limit, because a RADIUS rate limit would override the profile."],
    ["pending, terminated", "none", "none", "Rejected (never provisioned / closed)"],
    ["other (e.g. suspended)", "none", "none", "Rejected, as before"],
], [30 * mm, 40 * mm, 62 * mm, 42 * mm]))

story.append(P("4.2 Configuration (Golden app environment)", H3))
story.append(table([
    ["Setting (config/services.php)", "Env variable", "Value"],
    ["pppoe.restricted_statuses", "PPPOE_RESTRICTED_STATUSES", "expired"],
    ["pppoe.restricted_profile", "PPPOE_RESTRICTED_PROFILE", "PPPOE-EXPIRED-PROFILE"],
    ["pppoe.restricted_session_timeout", "PPPOE_RESTRICTED_SESSION_TIMEOUT", "3600 seconds (1 hour)"],
], [56 * mm, 72 * mm, 46 * mm]))
story.append(Spacer(1, 4))
story.append(P("Code changes:", BODY))
story += bullets([
    "<font face='Courier'>SyncPppoeStatus</font> (pppoe:sync-status): on expiry sets status, calls "
    "<font face='Courier'>rebuildRadiusRows()</font>, then sends the CoA disconnect.",
    "<font face='Courier'>PppoeCustomerService::suspend()</font> now rebuilds rows instead of deleting them "
    "(suspended is not a restricted status, so the result is still \"no rows\").",
    "<font face='Courier'>PppoeRechargeService</font>: recharge sets active, rebuilds full rows and sends a CoA "
    "disconnect if the subscriber was expired or suspended (existing behaviour, unchanged).",
    "New command <font face='Courier'>pppoe:rebuild-restricted {--dry-run}</font>: rewrites rows for every "
    "subscriber in a restricted status. Sends no CoA. Used once as the backfill.",
])

story.append(P("4.3 FreeRADIUS policy change (shared server)", H3))
story.append(P("The shared FreeRADIUS container <font face='Courier'>airlink-prod-freeradius</font> serves Mera, "
               "Annapurna and Golden. Its <font face='Courier'>authorize</font> section has a PPPoE status gate "
               "that rejected every subscriber with <font face='Courier'>status = 'expired'</font> before the "
               "RADIUS rows were read. It was changed to accept the login only when the restricted row exists:",
               BODY))
story.append(code(
    'case "expired" {\n'
    '    if ("%{sql: SELECT 1 FROM radreply WHERE username = \'%{User-Name}\'\n'
    '            AND attribute = \'Mikrotik-Group\' AND value = \'PPPOE-EXPIRED-PROFILE\' LIMIT 1}" == "1") {\n'
    '        update request {\n'
    '            &Module-Failure-Message += "Restricted: PPPoE subscription expired, walled-garden profile"\n'
    '        }\n'
    '    }\n'
    '    else {\n'
    '        ... reject with "Your subscription has expired. Please recharge to continue." (unchanged)\n'
    '    }\n'
    '}'))
story.append(P("Mera and Annapurna never write that row, so for them the gate behaves exactly as before. "
               "The file is <font face='Courier'>docker/freeradius/sites-enabled/default</font>; the "
               "<font face='Courier'>golden</font> and <font face='Courier'>annapurna</font> virtual servers are "
               "generated from it at image build time. The container is built from the Mera repository "
               "(<font face='Courier'>/home/airlink_mera</font>, docker-compose.mera.yml), so the change is "
               "committed in both repositories.", BODY))

# 5 part 2
story.append(PageBreak())
story.append(P("5. Part 2 - MikroTik router configuration", H2))
story.append(P("All walled-garden rules match the expired source range 10.100.32.0/21, so paying subscribers "
               "never hit them. Exports taken before and after the portal change are kept in "
               "<font face='Courier'>deploy/portal/backups/</font> (not in git).", BODY))
story.append(P("5.1 Pool, profile and DNS", H3))
story.append(code(
    '/ip pool add name=PPPOE-EXPIRED ranges=10.100.32.2-10.100.39.254 comment="PPPoE-Expired"\n'
    '/ppp profile add name=PPPOE-EXPIRED-PROFILE local-address=10.100.0.1 remote-address=PPPOE-EXPIRED \\\n'
    '    dns-server=10.100.0.1 only-one=yes use-encryption=no\n'
    '/ip dns static add name=expired.notice address=10.100.0.1 comment="Expired PPPoE portal hostname"\n'
    '/ip firewall address-list add list=PORTAL_WHITELIST address=169.58.174.21 \\\n'
    '    comment="Billing / Expired Renewal Portal"'))
story.append(P("The router's DNS (allow-remote-requests=yes, upstream 8.8.8.8) resolves names for expired "
               "subscribers, so phones and browsers can look up their connectivity-check host and be redirected.",
               SMALL))

story.append(P("5.2 NAT", H3))
story.append(table([
    ["Chain", "Match", "Action", "Purpose"],
    ["dstnat", "src 10.100.32.0/21, tcp dst-port 53 / udp 53", "redirect to router",
     "Force DNS to the router (UDP and TCP rules)"],
    ["dstnat", "src 10.100.32.0/21, tcp dst-port 80", "redirect to-ports 8080",
     "All HTTP goes to the web proxy, including requests for the portal itself"],
    ["srcnat", "src 10.100.32.0/21, dst PORTAL_WHITELIST, out SUBISU / NDS", "masquerade",
     "Return path to the portal server over either uplink"],
], [16 * mm, 62 * mm, 32 * mm, 64 * mm]))

story.append(P("5.3 Firewall filter", H3))
story.append(table([
    ["Chain", "Match", "Action", "Purpose"],
    ["input", "src 10.100.32.0/21, tcp 8080", "accept", "Reach the web proxy"],
    ["input", "src 10.100.32.0/21, udp/tcp 53", "accept", "Reach router DNS"],
    ["forward", "src 10.100.0.0/19, dst 169.58.174.21 tcp 80", "reject (tcp-reset)",
     "Paying subscribers do not open the notice page directly. Placed first."],
    ["forward", "src 10.100.32.0/21, dst PORTAL_WHITELIST (and return)", "accept", "Portal traffic"],
    ["forward", "src 10.100.32.0/21, tcp 443", "reject (tcp-reset)", "HTTPS fails fast"],
    ["forward", "src 10.100.32.0/21, udp 443", "reject (icmp port unreachable)", "QUIC fails fast"],
    ["forward", "src 10.100.32.0/21", "drop", "Block everything else"],
], [16 * mm, 66 * mm, 36 * mm, 56 * mm]))

story.append(P("5.4 Web proxy", H3))
story.append(P("<font face='Courier'>/ip proxy</font>: enabled, port 8080, <b>anonymous=no</b> (so the proxy adds "
               "X-Forwarded-For with the subscriber's IP, which the portal uses to identify them), no disk cache.",
               BODY))
story.append(table([
    ["#", "dst-host", "Action"],
    ["0", "golden-disabled.nepalairlink.com", "allow (the portal itself)"],
    ["1", "expired.notice", "redirect to golden-disabled.nepalairlink.com/expired"],
    ["2", "captive.apple.com (iOS/macOS)", "redirect to the portal"],
    ["3-5", "connectivitycheck.gstatic.com, connectivitycheck.android.com, clients3.google.com", "redirect to the portal"],
    ["6-7", "www.msftconnecttest.com, www.msftncsi.com (Windows)", "redirect to the portal"],
    ["8", "any other host", "redirect to the portal"],
], [12 * mm, 98 * mm, 64 * mm]))
story.append(Spacer(1, 3))
story.append(P("Because the connectivity-check hosts are redirected, phones and laptops show their "
               "\"sign in to network\" prompt, which opens the notice page.", SMALL))

# 6 part 3
story.append(PageBreak())
story.append(P("6. Part 3 - Notice page (portal)", H2))
story.append(P("6.1 Request path", H3))
story.append(P("Browser -> router web proxy (adds X-Forwarded-For) -> "
               "<b>golden-disabled.nepalairlink.com:80</b> (host nginx on 169.58.174.21) -> Golden app container "
               "<font face='Courier'>127.0.0.1:8092/api/portal/expired</font> -> "
               "<font face='Courier'>ExpiredPortalController</font>.", BODY))
story.append(P("6.2 Host nginx", H3))
story.append(P("File <font face='Courier'>deploy/portal/golden-disabled.nepalairlink.com.conf</font>, installed at "
               "<font face='Courier'>/etc/nginx/sites-enabled/golden-disabled.nepalairlink.com</font>. The shared "
               "secret is kept in <font face='Courier'>/etc/nginx/airlink-portal-golden.secret</font> (not in git).",
               BODY))
story.append(code(
    "server {\n"
    "    listen 80;  listen [::]:80;\n"
    "    server_name golden-disabled.nepalairlink.com;\n"
    "    include /etc/nginx/airlink-portal-golden.secret;          # sets $portal_secret\n"
    "    access_log /var/log/nginx/golden-disabled.access.log;\n"
    "    location = /expired {\n"
    "        proxy_pass http://127.0.0.1:8092/api/portal/expired;\n"
    "        proxy_set_header Host golden.nepalairlink.com;\n"
    "        proxy_set_header X-Portal-Secret $portal_secret;\n"
    "        proxy_set_header X-Portal-Peer   $remote_addr;\n"
    "        proxy_set_header X-Portal-XFF    $http_x_forwarded_for;\n"
    "        proxy_hide_header Set-Cookie;\n"
    "        proxy_read_timeout 15s;\n"
    "    }\n"
    "    location / { return 302 http://golden-disabled.nepalairlink.com/expired; }\n"
    "}"))
story.append(P("6.3 Laravel portal", H3))
story += bullets([
    "Route: <font face='Courier'>GET /api/portal/expired</font> (public), "
    "<font face='Courier'>ExpiredPortalController</font> (invokable).",
    "<font face='Courier'>ExpiredCustomerResolver</font> identifies the subscriber (checks in section 7), then "
    "finds the live radacct session with that framed IP and loads the PPPoE customer and plan.",
    "Amount due = the subscriber's contract price, or the plan's selling price when there is none.",
    "If the subscriber is active (paid), or cannot be identified, the page shows the message only.",
    "Responses carry <font face='Courier'>Cache-Control: no-store</font>, "
    "<font face='Courier'>Pragma: no-cache</font> and <font face='Courier'>X-Robots-Tag: noindex</font>; "
    "the page is self-contained (no external CSS, fonts or images), since the walled garden blocks them.",
])
story.append(table([
    ["Env variable (Golden app)", "Value"],
    ["PORTAL_SECRET", "shared with nginx; stored in .env only"],
    ["PORTAL_TRUSTED_PEERS", "182.93.80.178, 111.119.46.2"],
    ["PORTAL_CLIENT_CIDRS", "10.100.32.0/21"],
    ["PORTAL_COMPANY_NAME", "Golden Hub"],
], [60 * mm, 114 * mm]))
story.append(P("6.4 Page content (agreed design)", H3))
story.append(callout(
    "<b>Dear Valued Customer,</b><br/>Your internet service has been temporarily suspended because of an "
    "unpaid balance on your account. Please clear your dues and your connection will be restored right away."
    "<br/><br/><b>Amount due</b> NRs. x &nbsp;&nbsp; | &nbsp; Badges: <b>Package</b> - <b>Customer ID</b> - "
    "<b>Service name</b><br/><font size='8'>&copy; 2026 Golden Hub</font>", AMBER_BG, AMBER))
story.append(Spacer(1, 4))
story.append(P("One page only. White card with an amber notice icon beside the greeting, an amount-due panel, "
               "and blue badges for the details. No logo, header band, contact numbers or staff names.", SMALL))

# 7 security
story.append(P("7. Security model", H2))
story.append(P("The page shows personal billing details, so it must only show them to the subscriber "
               "themselves. A request is trusted only if <b>all</b> of these hold:", BODY))
for i, s in enumerate([
    "The <font face='Courier'>X-Portal-Secret</font> header matches PORTAL_SECRET (only host nginx knows it).",
    "The connecting peer (<font face='Courier'>X-Portal-Peer</font>, set by nginx from the TCP source) is a "
    "trusted router address: 182.93.80.178 or 111.119.46.2.",
    "The <b>last</b> X-Forwarded-For entry is used: it is the one the router's proxy added. Earlier entries "
    "can be forged by the client.",
    "That IP is inside the restricted range 10.100.32.0/21.",
    "There is a live RADIUS accounting session with that framed IP (stale sessions are ignored).",
], 1):
    story.append(Paragraph(s, BUL, bulletText=f"{i}."))
story.append(P("If any check fails, the page shows the generic message with no details. Paying subscribers "
               "are blocked from opening the portal directly by the router (section 5.3). These rules are "
               "covered by automated tests (<font face='Courier'>ExpiredPortalTest</font>, 11 tests).", BODY))

# 8 timeline
story.append(P("8. What was implemented", H2))
story.append(table([
    ["Date", "Change", "Where"],
    ["5 Dec 2026", "Walled garden built on the router: expired pool and profile, DNS, NAT, firewall, web proxy "
     "with a static notice page.", "Golden router"],
    ["8 Dec 2026", "Part 1: expired subscribers get restricted RADIUS rows instead of none; "
     "pppoe:rebuild-restricted command; tests (commit 8a12201).", "Golden billing app, queue, scheduler"],
    ["8 Dec 2026", "Portal page, resolver and security checks; design iterated with the business to the "
     "final single page (commits 0d6df34 - 7df2a3c).", "Golden billing app"],
    ["8 Dec 2026", "Host nginx vhost, portal secret, .env settings; Cloudflare record set to DNS only.",
     "Server 169.58.174.21, Cloudflare"],
    ["8 Dec 2026", "Router pointed at the portal: HTTP NAT now includes the portal, proxy allow + redirects to "
     "/expired, paying-subscriber reject rule. Active sessions unchanged (867).", "Golden router"],
    ["8 Dec 2026", "FreeRADIUS gate fix (section 4.3), config-checked offline, then rebuilt and restarted the "
     "shared container (commit 0f4fc79 Golden, 74f18f8 Mera).", "Shared FreeRADIUS"],
    ["8 Dec 2026", "Backfill: rows rebuilt for all 29 expired subscribers.", "Golden billing DB"],
    ["8 Dec 2026", "Merged to main and pushed to GitHub (both repositories).", "Git"],
], [22 * mm, 112 * mm, 40 * mm]))

story.append(P("8.1 Verification results (8 Dec 2026)", H3))
story.append(table([
    ["Check", "Result"],
    ["Expired subscriber login", "Accepted after the FreeRADIUS fix; test subscriber got 10.100.39.253"],
    ["All expired subscribers", "29 of 29 have the restricted row and no rate-limit row; all retrying "
     "subscribers accepted"],
    ["Paying subscribers", "No active subscriber has a restricted row; router sessions 867 before, 871 after"],
    ["Router redirect", "DNS and HTTP NAT counters rising; proxy redirected Android connectivity checks (3) "
     "and other HTTP (19); a customer device reached the portal"],
    ["Portal output", "For 10.100.39.253: Golden Hub notice, Amount due NRs. 1,100.00, badges 50 Mbps Monthly, "
     "Customer ID 535, service name"],
    ["Automated tests", "PppoeRestrictedProfileTest (9), ExpiredPortalTest (11), PppoeSyncStatusTest pass"],
], [44 * mm, 130 * mm]))

# 9 operations
story.append(P("9. Operations", H2))
story.append(P("9.1 Checks", H3))
story.append(code(
    "# Router: who is in the walled garden\n"
    "/ppp active print where address in 10.100.32.0/21\n"
    "/ip firewall nat print stats where src-address=10.100.32.0/21\n"
    "/ip proxy access print\n\n"
    "# Server: portal hits from the router\n"
    "tail -f /var/log/nginx/golden-disabled.access.log\n\n"
    "# Billing: rebuild rows for restricted statuses (dry run first)\n"
    "docker exec airlink-backend-golden php artisan pppoe:rebuild-restricted --dry-run\n"
    "docker exec airlink-backend-golden php artisan pppoe:rebuild-restricted"))
story.append(P("9.2 Troubleshooting", H3))
story.append(table([
    ["Symptom", "Likely cause / check"],
    ["Expired subscriber still rejected", "Restricted radreply row missing (run the rebuild command), or an "
     "open radacct row from a different MAC blocks Simultaneous-Use. A rebuilt FreeRADIUS image without the "
     "4.3 change also causes this."],
    ["Page shows message but no details", "Subscriber not identified: check the nginx log shows peer "
     "182.93.80.178/111.119.46.2, proxy anonymous=no, IP in 10.100.32.0/21, live radacct session."],
    ["Page does not open, browser shows HTTPS error", "Cloudflare record switched to proxied (orange). "
     "It must be DNS only."],
    ["Paid customer still restricted", "Recharge sends a CoA disconnect; if lost, the 1 hour Session-Timeout "
     "reconnects them. Disconnect manually from the billing app if needed."],
    ["Customer app gets error 405", "The route accepts GET only; some apps (e.g. imo) send POST after the "
     "redirect. Browsers and connectivity checks are fine."],
], [52 * mm, 122 * mm]))
story.append(P("9.3 Rollback", H3))
story += bullets([
    "<b>Fastest full rollback - FreeRADIUS:</b> revert commit 74f18f8 in the Mera repository and rebuild the "
    "freeradius service. Every expired subscriber is rejected again, whatever rows they have (a few seconds of "
    "login/accounting interruption for all tenants; live sessions stay up).",
    "<b>Billing:</b> set <font face='Courier'>PPPOE_RESTRICTED_STATUSES</font> to empty so newly expired "
    "subscribers get no rows. Rows already written stay until each subscriber is recharged or rebuilt.",
    "<b>Router:</b> restore the NAT <font face='Courier'>!PORTAL_WHITELIST</font> condition, set the proxy rules "
    "back to the static notice (expired.notice / deny), remove the two \"Portal\" rules. Before/after exports "
    "are in deploy/portal/backups/.",
    "<b>Portal:</b> remove the nginx vhost and reload nginx.",
])

story.append(P("10. Open items", H2))
story += bullets([
    "Optionally accept POST on the portal route for apps that re-send POST after the redirect.",
    "Router management access: input rule 4 accepts all traffic from LOCAL NETS, which includes the "
    "paying range 10.100.0.0/19, and TRUSTED PUBLIC includes whole ISP ranges. Reviewed 8 Dec 2026; "
    "left unchanged for now by decision.",
    "Change the router admin password, which was shared during setup.",
])

doc = SimpleDocTemplate(OUT, pagesize=A4, leftMargin=18 * mm, rightMargin=18 * mm,
                        topMargin=16 * mm, bottomMargin=18 * mm,
                        title="Golden Hub - Expired PPPoE Walled Garden - Implementation",
                        author="Nepal Airlink")
doc.build(story, canvasmaker=NumberedCanvas)
print("wrote", OUT)
