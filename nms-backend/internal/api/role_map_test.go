package api

import "testing"

func TestNmsRoleFor(t *testing.T) {
	for role, want := range map[string]string{
		"super_admin": "admin", "admin": "admin", "reseller": "operator", "seller": "viewer", "": "viewer",
	} {
		if got := nmsRoleFor(role); got != want {
			t.Errorf("nmsRoleFor(%q) = %q, want %q", role, got, want)
		}
	}
}
