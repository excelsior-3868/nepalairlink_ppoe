package olt

import (
	"context"
	"database/sql"
	"fmt"
	"strings"
	"time"
)

// OpticalRetention is how long ont_optical_samples keeps a reading.
const OpticalRetention = 30 * 24 * time.Hour

type execer interface {
	ExecContext(ctx context.Context, query string, args ...any) (sql.Result, error)
}

// RecordOptical stores a transceiver reading on the ONT row and appends it to the signal history.
// A reading with no values is ignored, so an offline ONT keeps its last known figures.
func RecordOptical(ctx context.Context, db execer, ontRowID int64, o OpticalInfo) error {
	if o.Empty() {
		return nil
	}
	if _, err := db.ExecContext(ctx, `
		UPDATE ont_inventory SET
		  rx_power_dbm=COALESCE(?, rx_power_dbm), olt_rx_power_dbm=?, tx_power_dbm=?,
		  temperature_c=?, voltage_v=?, bias_ma=?, optical_at=NOW()
		WHERE id=?`,
		o.RxDBm, o.OLTRxDBm, o.TxDBm, o.TempC, o.VoltageV, o.BiasMA, ontRowID); err != nil {
		return fmt.Errorf("store optical reading: %w", err)
	}
	// Two readings in the same second (monitor and a manual reload) keep the later one.
	_, err := db.ExecContext(ctx, `
		INSERT INTO ont_optical_samples (ont_inventory_id, sampled_at, rx_dbm, olt_rx_dbm, tx_dbm, temperature_c, voltage_v)
		VALUES (?, NOW(), ?, ?, ?, ?, ?)
		ON DUPLICATE KEY UPDATE rx_dbm=VALUES(rx_dbm), olt_rx_dbm=VALUES(olt_rx_dbm), tx_dbm=VALUES(tx_dbm),
		  temperature_c=VALUES(temperature_c), voltage_v=VALUES(voltage_v)`,
		ontRowID, o.RxDBm, o.OLTRxDBm, o.TxDBm, o.TempC, o.VoltageV)
	if err != nil {
		return fmt.Errorf("store optical sample: %w", err)
	}
	return nil
}

// RecordDetail stores the health fields of `display ont info`. Times are kept as offsets from the database
// clock (NOW() minus the elapsed seconds), so a wrong OLT clock or time zone cannot produce a negative uptime.
func RecordDetail(ctx context.Context, db execer, ontRowID int64, d ONTDetail, now time.Time) error {
	online := strings.EqualFold(d.RunState, "online")
	var onlineSecs, downSecsAgo *int64
	if online && d.OnlineSeconds != nil && *d.OnlineSeconds >= 0 {
		onlineSecs = d.OnlineSeconds
	}
	if d.LastDownAt != nil {
		ago := int64(now.Sub(*d.LastDownAt).Seconds())
		if ago < 0 {
			ago = 0 // OLT clock ahead of ours: treat as "just now", never in the future
		}
		downSecsAgo = &ago
	}
	var cause any
	if d.LastDownCause != "" {
		c := d.LastDownCause
		if len(c) > 64 {
			c = c[:64]
		}
		cause = c
	}
	runState := strings.ToLower(d.RunState)
	_, err := db.ExecContext(ctx, `
		UPDATE ont_inventory SET
		  distance_m=?,
		  online_since=CASE WHEN ? IS NULL THEN NULL ELSE NOW() - INTERVAL ? SECOND END,
		  last_down_cause=?,
		  last_down_at=CASE WHEN ? IS NULL THEN NULL ELSE NOW() - INTERVAL ? SECOND END,
		  run_state=IF(?='', run_state, ?),
		  info_at=NOW()
		WHERE id=?`,
		d.DistanceM, onlineSecs, onlineSecs, cause, downSecsAgo, downSecsAgo, runState, runState, ontRowID)
	if err != nil {
		return fmt.Errorf("store ONT info: %w", err)
	}
	return nil
}

// PruneOpticalSamples deletes readings older than OpticalRetention, a bounded batch per call.
func PruneOpticalSamples(ctx context.Context, db execer) error {
	_, err := db.ExecContext(ctx, `DELETE FROM ont_optical_samples WHERE sampled_at < NOW() - INTERVAL ? SECOND LIMIT 50000`,
		int64(OpticalRetention.Seconds()))
	return err
}

// ReadONTHealth reads one Huawei ONT's `display ont info` and its optical readout. optical-info exists only inside
// `interface gpon F/S` on this firmware, so it needs a config-mode session (as the ONT restart does): the session
// enters the board's interface, runs the display and quits it. Nothing is configured; every command is built from
// range-checked integers.
func (s *Service) ReadONTHealth(ctx context.Context, oltID int64, frame, slot, port, ontID int) (OpticalInfo, ONTDetail, error) {
	info, err := DisplayONTInfo(frame, slot, port, ontID)
	if err != nil {
		return OpticalInfo{}, ONTDetail{}, err
	}
	iface, err := InterfaceGpon(frame, slot)
	if err != nil {
		return OpticalInfo{}, ONTDetail{}, err
	}
	optical, err := DisplayONTOpticalIface(port, ontID)
	if err != nil {
		return OpticalInfo{}, ONTDetail{}, err
	}
	ex, err := s.dialer.Dial(ctx, oltID)
	if err != nil {
		return OpticalInfo{}, ONTDetail{}, fmt.Errorf("cannot connect to OLT: %w", err)
	}
	defer ex.Close()

	infoOut, err := ex.Run(ctx, info)
	if err != nil {
		return OpticalInfo{}, ONTDetail{}, fmt.Errorf("%s: %w", info.String(), err)
	}
	detail := ParseONTDetail(infoOut)
	if !detail.Found {
		if msg := OutputError(infoOut); msg != "" {
			return OpticalInfo{}, ONTDetail{}, fmt.Errorf("%s: %s", info.String(), msg)
		}
		return OpticalInfo{}, ONTDetail{}, fmt.Errorf("the OLT does not list ONT %d/%d/%d id %d", frame, slot, port, ontID)
	}
	if !strings.EqualFold(detail.RunState, "online") {
		return OpticalInfo{}, detail, nil // an offline ONT has no optical readings
	}
	if out, err := ex.Run(ctx, iface); err != nil {
		return OpticalInfo{}, detail, fmt.Errorf("%s: %w", iface.String(), err)
	} else if msg := OutputError(out); msg != "" {
		return OpticalInfo{}, detail, fmt.Errorf("%s: %s", iface.String(), msg)
	}
	optOut, err := ex.Run(ctx, optical)
	_, _ = ex.Run(ctx, Quit())
	if err != nil && !isCLI(err) {
		return OpticalInfo{}, detail, fmt.Errorf("%s: %w", optical.String(), err)
	}
	return ParseOpticalInfo(optOut), detail, nil
}
