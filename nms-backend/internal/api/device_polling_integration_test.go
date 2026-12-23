//go:build integration

package api

import (
	"context"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	"github.com/go-chi/chi/v5"

	"github.com/nepalairlink/nms/internal/testdb"
)

// The Edit window switches an OLT between TCP and SNMP polling with these fields.
func TestUpdateDevicePolling(t *testing.T) {
	db := testdb.Open(t)
	ctx := context.Background()
	if _, err := db.ExecContext(ctx, `DELETE FROM devices WHERE name='poll-edit'`); err != nil {
		t.Fatal(err)
	}
	r, err := db.ExecContext(ctx, `INSERT INTO devices(name,ip,role,poll_method,tcp_port,credential_ref,sys_descr) VALUES('poll-edit','10.9.9.8','olt','tcp',23,'default','')`)
	if err != nil {
		t.Fatal(err)
	}
	id, _ := r.LastInsertId()
	s := &Server{db: db}

	req := httptest.NewRequest(http.MethodPatch, "/x", strings.NewReader(`{"poll_method":"snmp","credential_ref":"olt1"}`))
	rc := chi.NewRouteContext()
	rc.URLParams.Add("id", itoa(id))
	req = req.WithContext(context.WithValue(context.WithValue(req.Context(), chi.RouteCtxKey, rc), userKey, principal{ID: 1, Role: "admin", OriginalRole: "admin"}))
	w := httptest.NewRecorder()
	s.updateDevice(w, req)
	if w.Code != 200 {
		t.Fatalf("%d %s", w.Code, w.Body)
	}
	var method, version, ref string
	var port int
	if err := db.QueryRowContext(ctx, `SELECT poll_method,snmp_version,credential_ref,tcp_port FROM devices WHERE id=?`, id).Scan(&method, &version, &ref, &port); err != nil {
		t.Fatal(err)
	}
	if method != "snmp" || version != "2c" || ref != "olt1" || port != 23 {
		t.Fatalf("got %s/%s/%s/%d", method, version, ref, port)
	}
}
