package olt

import (
	"context"
	"errors"
	"fmt"
	"io"
	"strings"
	"testing"
)

type oltRebootExec struct {
	ran  []string
	errs map[string]error
}

func (f *oltRebootExec) Run(_ context.Context, c Cmd) (string, error) {
	f.ran = append(f.ran, c.String())
	return "", f.errs[c.String()]
}
func (f *oltRebootExec) Close() error { return nil }

type oltRebootDialer struct{ ex *oltRebootExec }

func (d oltRebootDialer) Dial(context.Context, int64) (Executor, error) { return d.ex, nil }

func TestRebootOLTSavesThenReboots(t *testing.T) {
	ex := &oltRebootExec{errs: map[string]error{"reboot system": io.EOF}} // the OLT drops the session as it goes down
	s := &Service{dialer: oltRebootDialer{ex}}
	if _, err := s.RebootOLT(context.Background(), 1); err != nil {
		t.Fatalf("RebootOLT: %v", err)
	}
	if got := strings.Join(ex.ran, "|"); got != "save|quit|reboot system" {
		t.Fatalf("commands = %q", got)
	}
}

func TestRebootOLTStopsWhenSaveFails(t *testing.T) {
	ex := &oltRebootExec{errs: map[string]error{"save": &CLIError{Cmd: "save", Msg: "Failure: flash error"}}}
	s := &Service{dialer: oltRebootDialer{ex}}
	if _, err := s.RebootOLT(context.Background(), 1); err == nil || !strings.Contains(err.Error(), "NOT restarted") {
		t.Fatalf("err = %v", err)
	}
	for _, c := range ex.ran {
		if strings.HasPrefix(c, "reboot") {
			t.Fatalf("rebooted after a failed save: %v", ex.ran)
		}
	}
}

func TestRebootOutcome(t *testing.T) {
	if RebootOutcome(nil) != nil || RebootOutcome(io.EOF) != nil || RebootOutcome(fmt.Errorf("x: %w", io.EOF)) != nil {
		t.Fatal("accepted restart reported as failure")
	}
	for _, e := range []error{ErrNeedsConfirmation, errors.New("timeout waiting for CLI prompt"), &CLIError{Cmd: "reboot", Msg: "% Unknown command"}} {
		if RebootOutcome(e) == nil {
			t.Errorf("%v reported as success", e)
		}
	}
}

func TestVendorRebootCmdOnlyReboot(t *testing.T) {
	if c, err := VendorRebootCmd("reboot"); err != nil || c.String() != "reboot" || !c.confirm {
		t.Fatalf("reboot: %v %v", c, err)
	}
	for _, bad := range []string{"", "reboot now", "ont reset 1 all", "erase startup", "save"} {
		if _, err := VendorRebootCmd(bad); err == nil {
			t.Errorf("%q accepted", bad)
		}
	}
}

func TestYesNoPrompt(t *testing.T) {
	for _, p := range []string{
		"Are you sure to reboot system? (y/n)[n]:",
		"Confirm reboot? [Y/N]:",
		"reboot the system? (yes/no) ",
		"  It will take several minutes to save configuration file, please wait...(y/n)[n]: ",
	} {
		if !yesNoRe.MatchString(p) {
			t.Errorf("not matched: %q", p)
		}
	}
	for _, p := range []string{"OLT-1(config)#", "display board 0\nslot 1 normal", "y/n"} {
		if yesNoRe.MatchString(p) {
			t.Errorf("matched: %q", p)
		}
	}
	if !yesWordRe.MatchString("(yes/no)") || yesWordRe.MatchString("(y/n)") {
		t.Error("yesWordRe")
	}
}
