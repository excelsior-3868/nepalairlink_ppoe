//go:build integration

package olt

import (
	"context"
	"database/sql"
	"strings"
	"testing"
	"time"

	"github.com/nepalairlink/nms/internal/alerts"
	"github.com/nepalairlink/nms/internal/testdb"
)

// scriptedOLT answers display commands from a map keyed by command prefix.
type scriptedOLT struct {
	out map[string]string
	log []string
}

func (s *scriptedOLT) Run(_ context.Context, c Cmd) (string, error) {
	s.log = append(s.log, c.String())
	for k, v := range s.out {
		if strings.HasPrefix(c.String(), k) {
			return v, nil
		}
	}
	return "", nil
}
func (s *scriptedOLT) Close() error { return nil }

type scriptedDialer struct{ o *scriptedOLT }

func (d scriptedDialer) Dial(context.Context, int64) (Executor, error) { return d.o, nil }

func portTable(state string) string {
	return "  -----------------------------------------------------------------------------\n" +
		"  F/S/P   ONT         SN         Control     Run      Config   Match    Protect\n" +
		"          ID                     flag        state    state    state    side\n" +
		"  -----------------------------------------------------------------------------\n" +
		"  0/ 1/1   43  485754431C675FA0  active      " + state + "   normal   match    no\n" +
		"  -----------------------------------------------------------------------------\n"
}

func healthSetup(t *testing.T) (*sql.DB, int64, context.Context) {
	pool := testdb.Open(t)
	ctx := context.Background()
	for _, q := range []string{`DELETE FROM provisioning_job_steps`, `DELETE FROM provisioning_jobs`, `DELETE FROM service_templates`, `DELETE FROM devices`} {
		if _, err := pool.ExecContext(ctx, q); err != nil {
			t.Fatal(err)
		}
	}
	dev := mustInsert(t, pool, ctx, `INSERT INTO devices(name,ip,role,poll_method,sys_descr,status,enabled) VALUES('olt-h','10.9.9.2','olt','tcp','','up',1)`)
	mustInsert(t, pool, ctx, `INSERT INTO olts(device_id,ssh_host_key,pon_ports) VALUES(?,'key','0/1/1')`, dev)
	return pool, dev, ctx
}

type healthRow struct {
	id                    int64
	runState              string
	rx, oltRx, temp, volt sql.NullFloat64
	onlineSince           sql.NullTime
	onlineSecs            sql.NullInt64
	distance              sql.NullInt64
	cause                 sql.NullString
	downSecsAgo           sql.NullInt64
}

func readHealth(t *testing.T, db *sql.DB, ctx context.Context) healthRow {
	t.Helper()
	var h healthRow
	err := db.QueryRowContext(ctx, `SELECT id, run_state, rx_power_dbm, olt_rx_power_dbm, temperature_c, voltage_v, online_since,
		TIMESTAMPDIFF(SECOND, online_since, NOW()), distance_m, last_down_cause, TIMESTAMPDIFF(SECOND, last_down_at, NOW())
		FROM ont_inventory WHERE serial_number='485754431C675FA0'`).
		Scan(&h.id, &h.runState, &h.rx, &h.oltRx, &h.temp, &h.volt, &h.onlineSince, &h.onlineSecs, &h.distance, &h.cause, &h.downSecsAgo)
	if err != nil {
		t.Fatal(err)
	}
	return h
}

func TestMonitorStoresOpticalHistoryAndUptime(t *testing.T) {
	db, _, ctx := healthSetup(t)
	o := &scriptedOLT{out: map[string]string{
		"display ont info 0 1 1 all":     portTable("online "),
		"display ont optical-info by-sn": opticalInfoOut,
	}}
	m := NewMonitor(db, scriptedDialer{o}, alerts.NewEngine(db), time.Minute)

	m.Cycle(ctx)
	h := readHealth(t, db, ctx)
	if h.rx.Float64 != -20.17 || h.oltRx.Float64 != -25.53 || h.temp.Float64 != 47 || h.volt.Float64 != 3.24 {
		t.Fatalf("readings not stored: %+v", h)
	}
	if h.onlineSince.Valid {
		t.Fatal("first sight of an online ONT must not guess an uptime")
	}
	var n int
	db.QueryRowContext(ctx, `SELECT COUNT(*) FROM ont_optical_samples WHERE ont_inventory_id=?`, h.id).Scan(&n)
	if n != 1 {
		t.Fatalf("samples = %d", n)
	}

	// goes offline: uptime cleared, no optical read, last figures kept
	o.out["display ont info 0 1 1 all"] = portTable("offline")
	m.Cycle(ctx)
	h = readHealth(t, db, ctx)
	if h.runState != "offline" || h.onlineSince.Valid || h.rx.Float64 != -20.17 {
		t.Fatalf("offline: %+v", h)
	}

	// comes back: uptime starts now
	o.out["display ont info 0 1 1 all"] = portTable("online ")
	m.Cycle(ctx)
	h = readHealth(t, db, ctx)
	if !h.onlineSince.Valid || h.onlineSecs.Int64 < 0 || h.onlineSecs.Int64 > 5 {
		t.Fatalf("back online: %+v", h)
	}

	// samples older than the retention are pruned on the next cycle
	db.ExecContext(ctx, `INSERT INTO ont_optical_samples (ont_inventory_id, sampled_at, rx_dbm) VALUES (?, NOW() - INTERVAL 31 DAY, -20)`, h.id)
	m.Cycle(ctx)
	db.QueryRowContext(ctx, `SELECT COUNT(*) FROM ont_optical_samples WHERE ont_inventory_id=? AND sampled_at < NOW() - INTERVAL 30 DAY`, h.id).Scan(&n)
	if n != 0 {
		t.Fatalf("old samples kept: %d", n)
	}
}

func TestReadAndRecordONTHealth(t *testing.T) {
	db, dev, ctx := healthSetup(t)
	id := mustInsert(t, db, ctx, `INSERT INTO ont_inventory (serial_number, olt_id, frame, slot, pon_port, ont_id, run_state)
		VALUES ('485754431C675FA0', ?, 0, 1, 1, 43, 'online')`, dev)
	o := &scriptedOLT{out: map[string]string{
		"display ont info 0 1 1 43":         ontInfoOut,
		"display ont optical-info 1 43":    opticalInfoOut, // inside interface gpon 0/1
	}}
	svc := NewService(db, scriptedDialer{o}, false)
	opt, detail, err := svc.ReadONTHealth(ctx, dev, 0, 1, 1, 43)
	if err != nil {
		t.Fatal(err)
	}
	if got, want := strings.Join(o.log, " | "), "display ont info 0 1 1 43 | interface gpon 0/1 | display ont optical-info 1 43 | quit"; got != want {
		t.Fatalf("commands:\n got %s\nwant %s", got, want)
	}
	if opt.OLTRxDBm == nil || *opt.OLTRxDBm != -25.53 {
		t.Fatalf("optical %+v", opt)
	}
	if err := RecordOptical(ctx, db, id, opt); err != nil {
		t.Fatal(err)
	}
	// "now" is 1h after the OLT's last down time
	now := detail.LastDownAt.Add(time.Hour)
	if err := RecordDetail(ctx, db, id, detail, now); err != nil {
		t.Fatal(err)
	}
	h := readHealth(t, db, ctx)
	want := int64(2*86400 + 4*3600 + 33*60 + 52)
	if h.onlineSecs.Int64 < want || h.onlineSecs.Int64 > want+5 {
		t.Fatalf("uptime %d want ~%d", h.onlineSecs.Int64, want)
	}
	if h.distance.Int64 != 3323 || h.cause.String != "dying-gasp" {
		t.Fatalf("%+v", h)
	}
	if h.downSecsAgo.Int64 < 3600 || h.downSecsAgo.Int64 > 3605 {
		t.Fatalf("down ago %d", h.downSecsAgo.Int64)
	}

	// an OLT clock ahead of ours must never put the last down time in the future
	if err := RecordDetail(ctx, db, id, detail, detail.LastDownAt.Add(-time.Hour)); err != nil {
		t.Fatal(err)
	}
	if h = readHealth(t, db, ctx); h.downSecsAgo.Int64 < 0 {
		t.Fatalf("future down time: %d", h.downSecsAgo.Int64)
	}

	// offline ONT: no optical command, uptime cleared
	o.out["display ont info 0 1 1 43"] = strings.Replace(ontInfoOut, "Run state               : online", "Run state               : offline", 1)
	o.log = nil
	opt, detail, err = svc.ReadONTHealth(ctx, dev, 0, 1, 1, 43)
	if len(o.log) != 1 {
		t.Fatalf("offline ONT must not enter the interface: %v", o.log)
	}
	if err != nil || !opt.Empty() {
		t.Fatalf("offline read: %v %+v", err, opt)
	}
	if err := RecordDetail(ctx, db, id, detail, time.Now()); err != nil {
		t.Fatal(err)
	}
	if h = readHealth(t, db, ctx); h.onlineSince.Valid || h.runState != "offline" {
		t.Fatalf("offline record: %+v", h)
	}
}
