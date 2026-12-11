package api

import "testing"

func TestCanRebootOLT(t *testing.T) {
	cases := []struct {
		u      principal
		linked bool
		want   bool
	}{
		{principal{ID: 1, Role: "admin", OriginalRole: "admin"}, false, true},
		{principal{ID: 5, Role: "operator", OriginalRole: "reseller"}, true, true},
		{principal{ID: 5, Role: "operator", OriginalRole: "reseller"}, false, false},
		{principal{ID: 0, Role: "operator", OriginalRole: "reseller"}, true, false},
		{principal{ID: 9, Role: "operator", OriginalRole: "operator"}, true, false}, // legacy NMS operator: never
		{principal{ID: 9, Role: "viewer", OriginalRole: "staff"}, true, false},
	}
	for i, c := range cases {
		if got := canRebootOLT(c.u, c.linked); got != c.want {
			t.Errorf("case %d: %+v linked=%v got %v", i, c.u, c.linked, got)
		}
	}
}

func TestOLTRebootDriver(t *testing.T) {
	for v, want := range map[string]string{"Huawei": "huawei", "": "huawei", "HSGQ": "hsgq"} {
		if got, err := oltRebootDriver(v); err != nil || got != want {
			t.Errorf("%q: %q %v", v, got, err)
		}
	}
	if _, err := oltRebootDriver("ZTE"); err == nil {
		t.Error("ZTE accepted")
	}
}
