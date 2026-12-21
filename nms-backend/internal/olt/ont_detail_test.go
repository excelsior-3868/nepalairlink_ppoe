package olt

import (
	"testing"
	"time"
)

// Layout of `display ont optical-info <f> <s> <p> <ont>` on MA5600T/MA5683T (V800R015/R018).
const opticalInfoOut = `display ont optical-info 0 1 1 43
  -----------------------------------------------------------------------------
  ONU NNI port ID                        : 0
  Module type                            : GPON
  Module sub-type                        : CLASS B+
  Used type                              : ONU
  Encapsulation Type                     : BOSA ON BOARD
  Optical power precision(dBm)           : 3.0
  Vendor name                            : HUAWEI
  Rx optical power(dBm)                  : -20.17
  Rx power current warning threshold(dBm): [-,-]
  Rx power current alarm threshold(dBm)  : [-29.0,-7.0]
  Tx optical power(dBm)                  : 2.25
  Tx power current warning threshold(dBm): [-,-]
  Tx power current alarm threshold(dBm)  : [0.0,5.0]
  Laser bias current(mA)                 : 14
  Tx bias current warning threshold(mA)  : [-,-]
  Tx bias current alarm threshold(mA)    : [0.000,90.000]
  Temperature(C)                         : 47
  Temperature warning threshold(C)       : [-,-]
  Temperature alarm threshold(C)         : [-10,85]
  Voltage(V)                             : 3.240
  Supply voltage warning threshold(V)    : [-,-]
  Supply voltage alarm threshold(V)      : [3.000,3.600]
  OLT Rx ONT optical power(dBm)          : -25.53, out of range[-28.00, -8.00]
  CATV Rx optical power(dBm)             : -
  CATV Rx power alarm threshold(dBm)     : [-,-]
  -----------------------------------------------------------------------------
`

func TestParseOpticalInfo(t *testing.T) {
	o := ParseOpticalInfo(opticalInfoOut)
	check := func(name string, got *float64, want float64) {
		t.Helper()
		if got == nil || *got != want {
			t.Fatalf("%s = %v, want %v", name, got, want)
		}
	}
	check("rx", o.RxDBm, -20.17)
	check("tx", o.TxDBm, 2.25)
	check("olt rx", o.OLTRxDBm, -25.53)
	check("temp", o.TempC, 47)
	check("voltage", o.VoltageV, 3.24)
	check("bias", o.BiasMA, 14)
	if o.Empty() {
		t.Fatal("not empty")
	}
}

func TestParseOpticalInfoMissingValues(t *testing.T) {
	o := ParseOpticalInfo("  Rx optical power(dBm)   : -\n  OLT Rx ONT optical power(dBm) : -\n  Temperature(C) : 40\n")
	if o.RxDBm != nil || o.OLTRxDBm != nil {
		t.Fatalf("dash must be nil: %+v", o)
	}
	if o.TempC == nil || *o.TempC != 40 {
		t.Fatalf("temp %+v", o.TempC)
	}
	if !ParseOpticalInfo("  Failure: The ONT is not online\n").Empty() {
		t.Fatal("failure output must be empty")
	}
}

// The rest of `display ont info <f> <s> <p> <ont>` (the head is in real_output_test.go).
const ontInfoOut = `  F/S/P                   : 0/1/1
  ONT-ID                  : 43
  Run state               : online
  ONT distance(m)         : 3323
  ONT last distance(m)    : 3300
  ONT battery state       : not support
  Temperature             : 47(C)
  Last down cause         : dying-gasp
  Last up time            : 2026-12-18 09:47:09+05:45
  Last down time          : 2026-12-18 09:45:53+05:45
  Last dying gasp time    : 2026-12-18 09:45:53+05:45
  ONT online duration     : 2 day(s), 4 hour(s), 33 minute(s), 52 second(s)
  Type C support          : Not support
`

func TestParseONTDetailHealth(t *testing.T) {
	d := ParseONTDetail(ontInfoOut)
	if d.DistanceM == nil || *d.DistanceM != 3323 {
		t.Fatalf("distance %v", d.DistanceM)
	}
	want := int64(2*86400 + 4*3600 + 33*60 + 52)
	if d.OnlineSeconds == nil || *d.OnlineSeconds != want {
		t.Fatalf("online %v want %d", d.OnlineSeconds, want)
	}
	if d.LastDownCause != "dying-gasp" {
		t.Fatalf("cause %q", d.LastDownCause)
	}
	wantDown := time.Date(2026, 12, 18, 9, 45, 53, 0, time.FixedZone("", 5*3600+45*60))
	if d.LastDownAt == nil || !d.LastDownAt.Equal(wantDown) {
		t.Fatalf("down at %v", d.LastDownAt)
	}
}

func TestParseONTDetailOfflineAndDST(t *testing.T) {
	d := ParseONTDetail(`  Run state               : offline
  ONT distance(m)         : -
  Last down cause         : LOS
  Last down time          : 2026-03-29 03:10:00+02:00 DST
  ONT online duration     : -
`)
	if d.DistanceM != nil || d.OnlineSeconds != nil {
		t.Fatalf("dash values must be nil: %+v", d)
	}
	if d.LastDownCause != "LOS" || d.LastDownAt == nil {
		t.Fatalf("%+v", d)
	}
	if d.LastDownAt.UTC().Hour() != 1 {
		t.Fatalf("DST time %v", d.LastDownAt.UTC())
	}
}

func TestParseOnlineDurationShort(t *testing.T) {
	d := ParseONTDetail("  ONT online duration     : 0 day(s), 0 hour(s), 5 minute(s), 1 second(s)\n")
	if d.OnlineSeconds == nil || *d.OnlineSeconds != 301 {
		t.Fatalf("%v", d.OnlineSeconds)
	}
}

func TestParseOLTTimeNeedsOffset(t *testing.T) {
	if parseOLTTime("2026-12-18 09:45:53") != nil {
		t.Fatal("a time without an offset must not be guessed as UTC")
	}
	if parseOLTTime("-") != nil {
		t.Fatal("dash")
	}
}
