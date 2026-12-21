-- Migration 013: ONT health for the single-ONT page.
-- Latest transceiver readings and `display ont info` health fields live on the ONT row; every optical reading
-- is also kept in ont_optical_samples (one per monitor poll, pruned after 30 days) for the signal chart.

ALTER TABLE ont_inventory
    ADD COLUMN olt_rx_power_dbm DOUBLE NULL AFTER rx_power_dbm,
    ADD COLUMN tx_power_dbm     DOUBLE NULL AFTER olt_rx_power_dbm,
    ADD COLUMN temperature_c    DOUBLE NULL AFTER tx_power_dbm,
    ADD COLUMN voltage_v        DOUBLE NULL AFTER temperature_c,
    ADD COLUMN bias_ma          DOUBLE NULL AFTER voltage_v,
    ADD COLUMN optical_at       DATETIME NULL AFTER bias_ma,
    ADD COLUMN distance_m       INT NULL AFTER optical_at,
    ADD COLUMN online_since     DATETIME NULL AFTER distance_m,
    ADD COLUMN last_down_cause  VARCHAR(64) NULL AFTER online_since,
    ADD COLUMN last_down_at     DATETIME NULL AFTER last_down_cause,
    ADD COLUMN info_at          DATETIME NULL AFTER last_down_at;

CREATE TABLE IF NOT EXISTS ont_optical_samples (
    ont_inventory_id BIGINT UNSIGNED NOT NULL,
    sampled_at       DATETIME NOT NULL,
    rx_dbm           DOUBLE NULL,
    olt_rx_dbm       DOUBLE NULL,
    tx_dbm           DOUBLE NULL,
    temperature_c    DOUBLE NULL,
    voltage_v        DOUBLE NULL,
    PRIMARY KEY (ont_inventory_id, sampled_at),
    INDEX ont_optical_samples_time_idx (sampled_at),
    FOREIGN KEY (ont_inventory_id) REFERENCES ont_inventory(id) ON DELETE CASCADE
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;
