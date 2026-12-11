package olt

import (
	"context"
	"errors"
	"fmt"
	"io"
	"strings"
	"time"
)

// RebootONT restarts one ONT on a Huawei OLT: interface gpon <f>/<s>, ont reset <port> <ont>, quit.
// Every command is built from range-checked integers before the OLT is dialled.
func (s *Service) RebootONT(ctx context.Context, oltID int64, frame, slot, port, ontID int) error {
	iface, err := InterfaceGpon(frame, slot)
	if err != nil {
		return err
	}
	reset, err := OntReset(port, ontID)
	if err != nil {
		return err
	}
	ex, err := s.dialer.Dial(ctx, oltID)
	if err != nil {
		return fmt.Errorf("cannot connect to OLT: %w", err)
	}
	defer ex.Close()
	for _, c := range []Cmd{iface, reset} {
		out, err := ex.Run(ctx, c)
		if err != nil {
			return fmt.Errorf("%s: %w", c.String(), err)
		}
		if msg := OutputError(out); msg != "" {
			return fmt.Errorf("%s: %s", c.String(), msg)
		}
	}
	_, _ = ex.Run(ctx, Quit())
	return nil
}

// RebootSystem restarts the whole Huawei OLT. It runs in privilege mode and the OLT asks
// "Are you sure to reboot system? (y/n)", which confirm pre-approves. Only the OLT restart endpoint builds it.
func RebootSystem() Cmd { return Cmd{text: "reboot system", write: true, confirm: true} }

// VendorRebootCmd is the whole-OLT restart line for another vendor's driver (HSGQ: `reboot` in config mode).
// Only that exact constant is accepted, so the confirm pre-approval cannot reach any other command.
func VendorRebootCmd(text string) (Cmd, error) {
	if text != "reboot" {
		return Cmd{}, fmt.Errorf("%q is not an OLT restart command", text)
	}
	return Cmd{text: text, write: true, confirm: true}, nil
}

// RebootOutcome interprets the result of a whole-OLT restart command. The OLT drops the session as it goes down,
// so a closed connection (io.EOF) after the command means it was accepted; a CLI error, a refused confirmation or
// a timeout (the OLT stayed connected and said nothing) means it was not.
func RebootOutcome(err error) error {
	if err == nil || errors.Is(err, io.EOF) {
		return nil
	}
	return err
}

// RebootOLT saves the running configuration and restarts the whole Huawei OLT. The session starts in config mode
// (save works there); `quit` returns to privilege mode, where `reboot system` lives. If the save fails the OLT is
// not restarted, because unsaved configuration would be lost.
func (s *Service) RebootOLT(ctx context.Context, oltID int64) (saveOut string, err error) {
	ex, err := s.dialer.Dial(ctx, oltID)
	if err != nil {
		return "", fmt.Errorf("cannot connect to OLT: %w", err)
	}
	defer ex.Close()

	for attempt := 0; attempt < 5; attempt++ {
		if attempt > 0 {
			select {
			case <-ctx.Done():
				return "", ctx.Err()
			case <-time.After(3 * time.Second):
			}
		}
		saveOut, err = ex.Run(ctx, Save())
		if err == nil || !strings.Contains(strings.ToLower(err.Error()), "system is busy") {
			break
		}
	}
	if err != nil {
		return saveOut, fmt.Errorf("save failed, the OLT was NOT restarted: %w", err)
	}
	if _, err := ex.Run(ctx, Quit()); err != nil {
		return saveOut, fmt.Errorf("leaving config mode: %w", err)
	}
	_, err = ex.Run(ctx, RebootSystem())
	if err = RebootOutcome(err); err != nil {
		return saveOut, fmt.Errorf("reboot system: %w", err)
	}
	return saveOut, nil
}
