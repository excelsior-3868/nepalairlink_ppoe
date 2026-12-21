package api

import (
	"context"
	"database/sql"
	"errors"
	"fmt"
	"net/http"
	"time"

	"github.com/nepalairlink/nms/internal/hsgq"
	"github.com/nepalairlink/nms/internal/olt"
)

// ontRefreshCD limits how often one ONT's "Reload info" may open a session to its OLT.
var ontRefreshCD = newCooldown(10 * time.Second)

// ontRef is what the single-ONT endpoints need to know about the ONT row before answering.
type ontRef struct {
	serial                string
	frame, slot, pon, ont int
	vendor                string
}

// loadONTRef finds the ONT on the OLT and checks the caller may see it: the OLT must be theirs, and a reseller
// only sees ONTs assigned to them or to one of their customers (the same rule as the ONT list).
func (s *Server) loadONTRef(w http.ResponseWriter, r *http.Request) (oltID, ontRowID int64, ref ontRef, ok bool) {
	oltID, ok = idParam(w, r, "id")
	if !ok {
		return
	}
	ontRowID, ok = idParam(w, r, "ontId")
	if !ok {
		return
	}
	ok = false
	if !s.canAccessOLT(r.Context(), r, oltID) {
		fail(w, 403, "access denied to this OLT")
		return
	}
	var vendor sql.NullString
	var ontReseller, customerReseller sql.NullInt64
	err := s.db.QueryRowContext(r.Context(), `
		SELECT oi.serial_number, oi.frame, oi.slot, oi.pon_port, oi.ont_id, oi.reseller_id, dv.vendor,
		       (SELECT pc.reseller_id FROM pppoe_customers pc WHERE pc.onu_serial_number=oi.serial_number LIMIT 1)
		FROM ont_inventory oi JOIN devices dv ON dv.id=oi.olt_id WHERE oi.olt_id=? AND oi.id=?`, oltID, ontRowID).
		Scan(&ref.serial, &ref.frame, &ref.slot, &ref.pon, &ref.ont, &ontReseller, &vendor, &customerReseller)
	if errors.Is(err, sql.ErrNoRows) {
		fail(w, 404, "ONT not found on this OLT")
		return
	}
	if err != nil {
		s.dbError(w, err)
		return
	}
	if u := userFrom(r); u.OriginalRole == "reseller" && !ontOwnedBy(u, ontReseller, customerReseller) {
		fail(w, 403, "you do not have access to this ONT")
		return
	}
	ref.vendor = vendor.String
	return oltID, ontRowID, ref, true
}

// ontHealth answers one ONT's page: identity, latest readings and health, its customer and WAN IP.
// Every age is computed by the database against its own clock, so the page never shows a negative time.
func (s *Server) ontHealth(w http.ResponseWriter, r *http.Request) {
	oltID, ontRowID, _, ok := s.loadONTRef(w, r)
	if !ok {
		return
	}
	s.writeONTHealth(w, r.Context(), oltID, ontRowID)
}

func (s *Server) writeONTHealth(w http.ResponseWriter, ctx context.Context, oltID, ontRowID int64) {
	rows, err := s.queryJSON(ctx, `
		SELECT oi.id, oi.olt_id, dv.name AS olt_name, COALESCE(dv.vendor, '') AS vendor,
		       oi.serial_number, oi.frame, oi.slot, oi.pon_port, oi.ont_id, oi.description,
		       oi.run_state, oi.config_state, oi.match_state,
		       oi.rx_power_dbm, oi.olt_rx_power_dbm, oi.tx_power_dbm, oi.temperature_c, oi.voltage_v, oi.bias_ma,
		       oi.distance_m, oi.last_down_cause,
		       CASE WHEN oi.run_state='online' AND oi.online_since <= NOW()
		            THEN TIMESTAMPDIFF(SECOND, oi.online_since, NOW()) END AS online_seconds,
		       GREATEST(0, TIMESTAMPDIFF(SECOND, oi.last_down_at, NOW())) AS last_down_ago_s,
		       GREATEST(0, TIMESTAMPDIFF(SECOND, oi.optical_at, NOW())) AS optical_age_s,
		       GREATEST(0, TIMESTAMPDIFF(SECOND, oi.info_at, NOW())) AS info_age_s,
		       GREATEST(0, TIMESTAMPDIFF(SECOND, oi.last_seen_at, NOW())) AS last_seen_age_s,
		       pc.username AS customer_username, pc.full_name AS customer_name,
		       (SELECT ra.framedipaddress FROM radacct ra WHERE ra.username=pc.username AND ra.acctstoptime IS NULL
		        ORDER BY ra.acctstarttime DESC LIMIT 1) AS wan_ip
		FROM ont_inventory oi
		JOIN devices dv ON dv.id=oi.olt_id
		LEFT JOIN pppoe_customers pc ON pc.id=(SELECT MIN(p2.id) FROM pppoe_customers p2 WHERE p2.onu_serial_number=oi.serial_number)
		WHERE oi.olt_id=? AND oi.id=?`, oltID, ontRowID)
	if err != nil {
		s.dbError(w, err)
		return
	}
	if len(rows) == 0 {
		fail(w, 404, "ONT not found on this OLT")
		return
	}
	writeJSON(w, 200, rows[0])
}

// opticalRanges maps a chart range to its length and bucket size (about 300 points each; the monitor reads
// every 5 minutes, so 6h and 24h are the raw readings).
var opticalRanges = map[string]struct{ span, bucket time.Duration }{
	"6h":  {6 * time.Hour, 5 * time.Minute},
	"24h": {24 * time.Hour, 5 * time.Minute},
	"7d":  {7 * 24 * time.Hour, 30 * time.Minute},
	"30d": {30 * 24 * time.Hour, 2 * time.Hour},
}

// ontOptical answers the signal chart: averaged points per bucket (epoch seconds) and the range's lowest and
// highest raw readings.
func (s *Server) ontOptical(w http.ResponseWriter, r *http.Request) {
	_, ontRowID, _, ok := s.loadONTRef(w, r)
	if !ok {
		return
	}
	key := r.URL.Query().Get("range")
	if key == "" {
		key = "24h"
	}
	rg, found := opticalRanges[key]
	if !found {
		fail(w, 400, "range must be one of 6h, 24h, 7d, 30d")
		return
	}
	span, bucket := int64(rg.span.Seconds()), int64(rg.bucket.Seconds())
	points, err := s.queryJSON(r.Context(), `
		SELECT CAST(FLOOR(UNIX_TIMESTAMP(sampled_at)/?)*? AS SIGNED) AS t,
		       ROUND(AVG(rx_dbm), 2) AS rx, ROUND(AVG(olt_rx_dbm), 2) AS olt_rx,
		       ROUND(AVG(temperature_c), 1) AS temperature_c, ROUND(AVG(voltage_v), 3) AS voltage_v
		FROM ont_optical_samples
		WHERE ont_inventory_id=? AND sampled_at >= NOW() - INTERVAL ? SECOND
		GROUP BY 1 ORDER BY 1`, bucket, bucket, ontRowID, span)
	if err != nil {
		s.dbError(w, err)
		return
	}
	summary, err := s.queryJSON(r.Context(), `
		SELECT MIN(rx_dbm) AS rx_min, MAX(rx_dbm) AS rx_max, MIN(olt_rx_dbm) AS olt_rx_min, MAX(olt_rx_dbm) AS olt_rx_max,
		       COUNT(*) AS samples
		FROM ont_optical_samples WHERE ont_inventory_id=? AND sampled_at >= NOW() - INTERVAL ? SECOND`, ontRowID, span)
	if err != nil {
		s.dbError(w, err)
		return
	}
	writeJSON(w, 200, map[string]any{
		"range": key, "bucket_s": bucket, "now": time.Now().Unix(), "span_s": span,
		"points": points, "summary": summary[0],
	})
}

// refreshONTHealth reads the ONT's optical readout and `display ont info` from the OLT now (read-only session),
// stores them and answers the updated page data.
func (s *Server) refreshONTHealth(w http.ResponseWriter, r *http.Request) {
	oltID, ontRowID, ref, ok := s.loadONTRef(w, r)
	if !ok {
		return
	}
	if hsgq.IsVendor(ref.vendor) {
		fail(w, 400, "reloading ONT details is not available for HSGQ OLTs yet")
		return
	}
	if ok, wait := ontRefreshCD.Allow(ontRowID, time.Now()); !ok {
		fail(w, 429, fmt.Sprintf("this ONT was read moments ago; try again in %d seconds", int(wait.Seconds())+1))
		return
	}
	ctx, cancel := context.WithTimeout(context.WithoutCancel(r.Context()), 45*time.Second)
	defer cancel()
	opt, detail, err := s.olts.ReadONTHealth(ctx, oltID, ref.frame, ref.slot, ref.pon, ref.ont)
	if err != nil {
		fail(w, 502, "could not read the ONT from the OLT: "+err.Error())
		return
	}
	if err := olt.RecordOptical(ctx, s.db, ontRowID, opt); err != nil {
		s.dbError(w, err)
		return
	}
	if err := olt.RecordDetail(ctx, s.db, ontRowID, detail, time.Now()); err != nil {
		s.dbError(w, err)
		return
	}
	s.writeONTHealth(w, ctx, oltID, ontRowID)
}
