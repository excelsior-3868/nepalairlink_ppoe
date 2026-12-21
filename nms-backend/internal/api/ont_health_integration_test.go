//go:build integration

package api

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"testing"

	"github.com/go-chi/chi/v5"
	"github.com/nepalairlink/nms/internal/testdb"
)

func ontReq(t *testing.T, h http.HandlerFunc, url string, p principal, params map[string]string) (int, map[string]any) {
	t.Helper()
	req := httptest.NewRequest("GET", url, nil)
	rc := chi.NewRouteContext()
	for k, v := range params {
		rc.URLParams.Add(k, v)
	}
	ctx := context.WithValue(req.Context(), chi.RouteCtxKey, rc)
	ctx = context.WithValue(ctx, userKey, p)
	rec := httptest.NewRecorder()
	h(rec, req.WithContext(ctx))
	var body map[string]any
	_ = json.Unmarshal(rec.Body.Bytes(), &body)
	return rec.Code, body
}

func TestONTHealthEndpoints(t *testing.T) {
	db := testdb.Open(t)
	ctx := context.Background()
	exec := func(q string, args ...any) int64 {
		t.Helper()
		res, err := db.ExecContext(ctx, q, args...)
		if err != nil {
			t.Fatal(err)
		}
		id, _ := res.LastInsertId()
		return id
	}
	// tables the NMS shares with the billing app; the test schema does not create them
	exec(`CREATE TABLE IF NOT EXISTS pppoe_customers (id BIGINT AUTO_INCREMENT PRIMARY KEY, username VARCHAR(64) NOT NULL UNIQUE,
		full_name VARCHAR(255) NULL, onu_serial_number VARCHAR(64) NULL, reseller_id BIGINT UNSIGNED NULL)`)
	exec(`CREATE TABLE IF NOT EXISTS radacct (radacctid BIGINT AUTO_INCREMENT PRIMARY KEY, username VARCHAR(64), framedipaddress VARCHAR(45),
		acctstarttime DATETIME NULL, acctstoptime DATETIME NULL)`)
	for _, q := range []string{`DELETE FROM provisioning_job_steps`, `DELETE FROM provisioning_jobs`, `DELETE FROM devices`} {
		exec(q)
	}
	exec(`DELETE FROM pppoe_customers WHERE username='phr_test'`)
	exec(`DELETE FROM radacct WHERE username='phr_test'`)
	dev := exec(`INSERT INTO devices(name,ip,role,poll_method,sys_descr,vendor) VALUES('olt-api','10.9.9.3','olt','tcp','','Huawei')`)
	exec(`INSERT INTO olts(device_id,ssh_host_key,pon_ports) VALUES(?,'','')`, dev)
	ont := exec(`INSERT INTO ont_inventory (serial_number, olt_id, frame, slot, pon_port, ont_id, run_state, rx_power_dbm, olt_rx_power_dbm,
		online_since, distance_m, info_at) VALUES ('48575443AA000001', ?, 0, 1, 1, 88, 'online', -20.17, -25.53, NOW() - INTERVAL 3600 SECOND, 3323, NOW())`, dev)
	exec(`INSERT INTO pppoe_customers (username, full_name, onu_serial_number) VALUES ('phr_test','Test','48575443AA000001')`)
	exec(`INSERT INTO radacct (username, framedipaddress, acctstarttime) VALUES ('phr_test','172.16.2.166', NOW())`)
	exec(`INSERT INTO ont_optical_samples (ont_inventory_id, sampled_at, rx_dbm, olt_rx_dbm) VALUES
		(?, NOW() - INTERVAL 10 MINUTE, -20.2, -25.5), (?, NOW() - INTERVAL 2 HOUR, -19.7, -25.7), (?, NOW() - INTERVAL 3 DAY, -22, -27)`, ont, ont, ont)

	s := &Server{db: db}
	admin := principal{ID: 1, Role: "admin", OriginalRole: "admin"}
	params := map[string]string{"id": itoa(dev), "ontId": itoa(ont)}

	code, body := ontReq(t, s.ontHealth, "/x", admin, params)
	if code != 200 {
		t.Fatalf("%d %v", code, body)
	}
	if body["wan_ip"] != "172.16.2.166" || body["customer_username"] != "phr_test" {
		t.Fatalf("customer/wan: %v", body)
	}
	if up, _ := body["online_seconds"].(float64); up < 3600 || up > 3610 {
		t.Fatalf("online_seconds %v", body["online_seconds"])
	}

	// an online_since in the future (clock skew) is hidden, never negative
	exec(`UPDATE ont_inventory SET online_since=NOW() + INTERVAL 1 DAY WHERE id=?`, ont)
	if _, body = ontReq(t, s.ontHealth, "/x", admin, params); body["online_seconds"] != nil {
		t.Fatalf("future uptime shown: %v", body["online_seconds"])
	}

	code, body = ontReq(t, s.ontOptical, "/x?range=24h", admin, params)
	if code != 200 {
		t.Fatalf("%d %v", code, body)
	}
	pts := body["points"].([]any)
	if len(pts) != 2 {
		t.Fatalf("24h points = %d", len(pts))
	}
	if _, isNum := pts[0].(map[string]any)["t"].(float64); !isNum {
		t.Fatalf("point time must be a number: %#v", pts[0])
	}
	sum := body["summary"].(map[string]any)
	if sum["rx_min"].(float64) != -20.2 || sum["rx_max"].(float64) != -19.7 {
		t.Fatalf("summary %v", sum)
	}
	if _, body = ontReq(t, s.ontOptical, "/x?range=7d", admin, params); len(body["points"].([]any)) != 3 {
		t.Fatalf("7d points: %v", body["points"])
	}
	if code, _ = ontReq(t, s.ontOptical, "/x?range=1y", admin, params); code != 400 {
		t.Fatalf("bad range accepted: %d", code)
	}

	// a reseller who owns neither the OLT nor the ONT is refused
	other := principal{ID: 999, Role: "operator", OriginalRole: "reseller"}
	if code, _ = ontReq(t, s.ontHealth, "/x", other, params); code != 403 {
		t.Fatalf("reseller got %d", code)
	}
	// a wrong OLT id does not find the ONT
	if code, _ = ontReq(t, s.ontHealth, "/x", admin, map[string]string{"id": itoa(dev + 1000), "ontId": itoa(ont)}); code != 404 {
		t.Fatalf("wrong OLT got %d", code)
	}
}

func itoa(n int64) string { b, _ := json.Marshal(n); return string(b) }
