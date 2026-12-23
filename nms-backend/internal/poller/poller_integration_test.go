//go:build integration

package poller

import (
	"context"
	"net"
	"testing"

	"github.com/nepalairlink/nms/internal/alerts"
	"github.com/nepalairlink/nms/internal/testdb"
)

// An OLT whose SNMP does not answer but whose management port does is reachable,
// so it must not be marked down. With both silent it is down after two polls.
func TestSNMPFailureFallsBackToTCP(t *testing.T) {
	db := testdb.Open(t)
	ctx := context.Background()

	l, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer l.Close()
	go func() {
		for {
			c, err := l.Accept()
			if err != nil {
				return
			}
			c.Close()
		}
	}()

	if _, err := db.ExecContext(ctx, `DELETE FROM devices WHERE name='snmp-fallback'`); err != nil {
		t.Fatal(err)
	}
	r, err := db.ExecContext(ctx, `INSERT INTO devices(name,ip,role,poll_method,snmp_port,tcp_port,sys_descr)
		VALUES('snmp-fallback','127.0.0.1','olt','snmp',1,?,'')`, l.Addr().(*net.TCPAddr).Port)
	if err != nil {
		t.Fatal(err)
	}
	id, _ := r.LastInsertId()

	p := New(db, alerts.NewEngine(db), "central", 0, 1)
	d := deviceRow{ID: id, Name: "snmp-fallback", IP: "127.0.0.1", Role: "olt", Method: "snmp", SNMPVersion: "2c",
		SNMPPort: 1, TCPPort: l.Addr().(*net.TCPAddr).Port}
	poll3 := func() (status string, failures, openAlerts int) {
		t.Helper()
		for i := 0; i < 3; i++ {
			p.pollOne(ctx, d)
		}
		if err := db.QueryRowContext(ctx, `SELECT status, consecutive_failures FROM devices WHERE id=?`, id).Scan(&status, &failures); err != nil {
			t.Fatal(err)
		}
		if err := db.QueryRowContext(ctx, `SELECT COUNT(*) FROM alerts WHERE device_id=? AND state<>'resolved'`, id).Scan(&openAlerts); err != nil {
			t.Fatal(err)
		}
		return
	}

	if status, failures, open := poll3(); status != "up" || failures != 0 || open != 0 {
		t.Fatalf("SNMP silent, TCP open: status=%s failures=%d alerts=%d, want up/0/0", status, failures, open)
	}
	l.Close()
	if status, _, open := poll3(); status != "down" || open != 1 {
		t.Fatalf("both silent: status=%s alerts=%d, want down/1", status, open)
	}
}

// Huawei OLTs number their ports above 2^31 (0/0/0 is 4194304000 or higher), which a signed INT cannot hold.
func TestHuaweiInterfaceIndexIsStored(t *testing.T) {
	db := testdb.Open(t)
	ctx := context.Background()

	if _, err := db.ExecContext(ctx, `DELETE FROM devices WHERE name='huawei-ifindex'`); err != nil {
		t.Fatal(err)
	}
	r, err := db.ExecContext(ctx, `INSERT INTO devices(name,ip,role,poll_method,sys_descr) VALUES('huawei-ifindex','127.0.0.2','olt','snmp','')`)
	if err != nil {
		t.Fatal(err)
	}
	id, _ := r.LastInsertId()

	p := New(db, alerts.NewEngine(db), "central", 0, 1)
	d := deviceRow{ID: id, Name: "huawei-ifindex", Role: "olt"}
	const idx = 4294967295 // the largest index SNMP can carry
	for i := 0; i < 2; i++ {
		if err := p.recordInterfaces(ctx, d, []ifSample{{Index: idx, Name: "gpon0/0/0", OperStatus: "up"}, {Index: 1, Name: "meth0", OperStatus: "up"}}); err != nil {
			t.Fatal(err)
		}
	}
	var n int
	var top int64
	if err := db.QueryRowContext(ctx, `SELECT COUNT(*), MAX(if_index) FROM interfaces WHERE device_id=?`, id).Scan(&n, &top); err != nil {
		t.Fatal(err)
	}
	if n != 2 || top != idx {
		t.Fatalf("rows=%d max if_index=%d, want 2 and %d", n, top, int64(idx))
	}
}
