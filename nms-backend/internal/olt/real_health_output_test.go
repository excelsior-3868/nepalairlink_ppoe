package olt

import "testing"

// Captured from the Udaypur MA5683T on 2026-12-20 with read-only commands. optical-info only exists inside
// `interface gpon F/S` there; config and enable mode answer "% Unknown command".

const realONTInfoHealth = `
display ont info 0 2 0 3
  -----------------------------------------------------------------------------
  F/S/P                   : 0/2/0
  ONT-ID                  : 3
  Control flag            : active
  Run state               : online
  Config state            : normal
  Match state             : match
  DBA type                : SR
  ONT distance(m)         : 5107
  ONT battery state       : holding state
  Memory occupation       : -
  CPU occupation          : -
  Temperature             : -
  Authentic type          : SN-auth
  SN                      : 44463144A6B568D9 (DF1D-A6B568D9)
  Management mode         : OMCI
  Software work mode      : normal
  Isolation state         : normal
  ONT IP 0 address/mask   : -
  Description             : ONT_NO_DESCRIPTION
  Last down cause         : dying-gasp
  Last up time            : 2026-12-17 14:13:24+05:45
  Last down time          : 2026-12-17 14:12:29+05:45
  Last dying gasp time    : 2026-12-17 14:12:29+05:45
  ONT online duration     : 2 day(s), 23 hour(s), 21 minute(s), 39 second(s) 
  Type C support          : Not support
  Interoperability-mode   : ITU-T
  -----------------------------------------------------------------------------
  VoIP configure method   : Default
`

const realOpticalIface = `
display ont optical-info 0 3
  -----------------------------------------------------------------------------
  ONU NNI port ID                        : -
  Module type                            : -
  Module sub-type                        : -
  Used type                              : -
  Encapsulation Type                     : -
  Optical power precision(dBm)           : -
  Vendor name                            : -
  Vendor rev                             : -
  Vendor PN                              : -
  Vendor SN                              : -
  Date Code                              : -
  Rx optical power(dBm)                  : -18.09
  Rx power current warning threshold(dBm): [-,-]
  Rx power current alarm threshold(dBm)  : [-,-]
  Tx optical power(dBm)                  : 1.80
  Tx power current warning threshold(dBm): [-,-]
  Tx power current alarm threshold(dBm)  : [-192.0,-192.0]
  Laser bias current(mA)                 : 10
  Tx bias current warning threshold(mA)  : [-,-]
  Tx bias current alarm threshold(mA)    : [-,-]
  Temperature(C)                         : 23
  Temperature warning threshold(C)       : [-,-]
  Temperature alarm threshold(C)         : [-,-]
  Voltage(V)                             : 3.280
  Supply voltage warning threshold(V)    : [-,-]
  Supply voltage alarm threshold(V)      : [-,-]
  OLT Rx ONT optical power(dBm)          : -26.58
  CATV Rx optical power(dBm)             : -68.33
  CATV Rx power alarm threshold(dBm)     : [-,-]
  -----------------------------------------------------------------------------

Udaypur-Network-Huawei-OLT(config-if-gpon-0/2)#
`

func TestRealONTHealthOutput(t *testing.T) {
	d := ParseONTDetail(realONTInfoHealth)
	if !d.Found || d.RunState != "online" || d.DistanceM == nil || *d.DistanceM != 5107 {
		t.Fatalf("%+v", d)
	}
	if d.OnlineSeconds == nil || *d.OnlineSeconds != 2*86400+23*3600+21*60+39 {
		t.Fatalf("online %v", d.OnlineSeconds)
	}
	if d.LastDownCause != "dying-gasp" || d.LastDownAt == nil || d.LastDownAt.UTC().Format("2006-01-02 15:04") != "2026-12-17 08:27" {
		t.Fatalf("down %q %v", d.LastDownCause, d.LastDownAt)
	}
	o := ParseOpticalInfo(realOpticalIface)
	for name, got := range map[string]*float64{"rx": o.RxDBm, "tx": o.TxDBm, "olt": o.OLTRxDBm, "temp": o.TempC, "volt": o.VoltageV, "bias": o.BiasMA} {
		if got == nil {
			t.Fatalf("%s missing: %+v", name, o)
		}
	}
	if *o.RxDBm != -18.09 || *o.OLTRxDBm != -26.58 || *o.VoltageV != 3.28 || *o.TempC != 23 || *o.BiasMA != 10 {
		t.Fatalf("%+v", o)
	}
}
