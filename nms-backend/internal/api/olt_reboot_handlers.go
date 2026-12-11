package api

import (
	"context"
	"database/sql"
	"errors"
	"fmt"
	"net/http"
	"strings"
	"time"

	"github.com/nepalairlink/nms/internal/hsgq"
)

// oltRebootCooldown stops a second whole-OLT restart while the first is still coming back up.
const oltRebootCooldown = 10 * time.Minute

// canRebootOLT: admins may restart every OLT; a reseller only the OLTs linked to them in olt_resellers.
// Unlike canAccessOLT, operator accounts without a reseller mapping get nothing: this action drops every customer on
// the OLT, so it is never granted by default.
func canRebootOLT(u principal, linkedToReseller bool) bool {
	if u.Role == "admin" || u.OriginalRole == "admin" {
		return true
	}
	return u.OriginalRole == "reseller" && u.ID > 0 && linkedToReseller
}

// oltRebootDriver picks the restart command family from the device vendor, refusing anything unknown.
func oltRebootDriver(vendor string) (string, error) {
	if hsgq.IsVendor(vendor) {
		return "hsgq", nil
	}
	v := strings.TrimSpace(strings.ToLower(vendor))
	if v == "" || strings.Contains(v, "huawei") {
		return "huawei", nil
	}
	return "", fmt.Errorf("restart is not supported for vendor %q", vendor)
}

// rebootOLT restarts a whole OLT. Every attempt is written to the audit log, including refused ones.
// Body: {"confirm_name": "<exact OLT name>"}.
func (s *Server) rebootOLT(w http.ResponseWriter, r *http.Request) {
	oltID, ok := idParam(w, r, "id")
	if !ok {
		return
	}
	u := userFrom(r)
	target := fmt.Sprintf("olt:%d", oltID)

	var body struct {
		ConfirmName string `json:"confirm_name"`
	}
	if !decode(w, r, &body) {
		return
	}

	var name string
	var vendor sql.NullString
	err := s.db.QueryRowContext(r.Context(), `SELECT d.name, d.vendor FROM olts o JOIN devices d ON d.id=o.device_id WHERE o.device_id=?`, oltID).
		Scan(&name, &vendor)
	if errors.Is(err, sql.ErrNoRows) {
		fail(w, 404, "OLT not found")
		return
	}
	if err != nil {
		s.dbError(w, err)
		return
	}
	who := fmt.Sprintf("name:%q role:%s ip:%s", name, u.OriginalRole, r.RemoteAddr)
	refuse := func(code int, reason string) {
		s.audit(r, "olt.reboot_denied", target, who+" reason:"+reason)
		fail(w, code, reason)
	}

	linked := false
	if u.OriginalRole == "reseller" && u.ID > 0 {
		var one int
		linked = s.db.QueryRowContext(r.Context(), `SELECT 1 FROM olt_resellers WHERE olt_id=? AND reseller_id=?`, oltID, u.ID).Scan(&one) == nil
	}
	if !canRebootOLT(u, linked) {
		refuse(403, "you do not have access to restart this OLT")
		return
	}
	if strings.TrimSpace(body.ConfirmName) != name {
		refuse(400, "type the OLT name exactly to confirm the restart")
		return
	}
	driver, derr := oltRebootDriver(vendor.String)
	if derr != nil {
		refuse(400, derr.Error())
		return
	}
	if ok, wait := s.oltRebootCD.Allow(oltID, time.Now()); !ok {
		refuse(429, fmt.Sprintf("this OLT was restarted moments ago; try again in %d minutes", int(wait.Minutes())+1))
		return
	}

	// A provisioning job or a save holds this lock while it talks to the OLT; never restart under it.
	ctx, cancel := context.WithTimeout(context.WithoutCancel(r.Context()), 110*time.Second)
	defer cancel()
	conn, err := s.db.Conn(ctx)
	if err != nil {
		s.oltRebootCD.Forget(oltID)
		s.dbError(w, err)
		return
	}
	defer conn.Close()
	lockName := fmt.Sprintf("nms_olt_lock_%d", oltID)
	var got sql.NullInt64
	if err := conn.QueryRowContext(ctx, "SELECT GET_LOCK(?, 0)", lockName).Scan(&got); err != nil || got.Int64 != 1 {
		s.oltRebootCD.Forget(oltID)
		refuse(409, "a provisioning job is running on this OLT; try again when it finishes")
		return
	}
	defer conn.ExecContext(context.Background(), "SELECT RELEASE_LOCK(?)", lockName)

	s.audit(r, "olt.reboot_requested", target, who+" driver:"+driver)
	if driver == "hsgq" {
		if s.hsgq == nil {
			err = errors.New("HSGQ driver is not enabled")
		} else {
			err = s.hsgq.RebootOLT(ctx, oltID)
		}
	} else {
		_, err = s.olts.RebootOLT(ctx, oltID)
	}
	if err != nil {
		s.oltRebootCD.Forget(oltID)
		s.audit(r, "olt.reboot_failed", target, who+" err:"+err.Error())
		fail(w, 502, "restart failed: "+err.Error())
		return
	}
	saved := " config saved first"
	if driver == "hsgq" {
		saved = ""
	}
	s.audit(r, "olt.reboot", target, who+" driver:"+driver+saved)
	writeJSON(w, 200, map[string]any{"ok": true, "message": "Restart command accepted. " + name + " will be offline for about 5 minutes while it boots."})
}

// oltRebootImpact tells the confirm dialog who a restart would disconnect: the whole OLT, every reseller's ONTs,
// because a restart drops them all. Same access rule as the restart itself.
func (s *Server) oltRebootImpact(w http.ResponseWriter, r *http.Request) {
	oltID, ok := idParam(w, r, "id")
	if !ok {
		return
	}
	u := userFrom(r)
	linked := false
	if u.OriginalRole == "reseller" && u.ID > 0 {
		var one int
		linked = s.db.QueryRowContext(r.Context(), `SELECT 1 FROM olt_resellers WHERE olt_id=? AND reseller_id=?`, oltID, u.ID).Scan(&one) == nil
	}
	if !canRebootOLT(u, linked) {
		fail(w, 403, "you do not have access to restart this OLT")
		return
	}
	var onts, ontsOnline, customers, customersOnline int64
	err := s.db.QueryRowContext(r.Context(), `
		SELECT COUNT(*), COALESCE(SUM(oi.run_state='online'),0),
		       (SELECT COUNT(DISTINCT pc.id) FROM ont_inventory i JOIN pppoe_customers pc ON pc.onu_serial_number=i.serial_number WHERE i.olt_id=?),
		       (SELECT COUNT(DISTINCT pc.id) FROM ont_inventory i JOIN pppoe_customers pc ON pc.onu_serial_number=i.serial_number
		          JOIN radacct ra ON ra.username=pc.username AND ra.acctstoptime IS NULL WHERE i.olt_id=?)
		FROM ont_inventory oi WHERE oi.olt_id=?`, oltID, oltID, oltID).Scan(&onts, &ontsOnline, &customers, &customersOnline)
	if err != nil {
		s.dbError(w, err)
		return
	}
	writeJSON(w, 200, map[string]any{"onts": onts, "onts_online": ontsOnline, "customers": customers, "customers_online": customersOnline})
}
