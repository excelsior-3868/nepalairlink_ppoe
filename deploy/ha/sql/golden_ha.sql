-- Golden HA: control schema and HA users. Idempotent; apply with deploy/ha/apply-golden-ha-sql.sh,
-- which substitutes the @..._PASSWORD@ placeholders from the environment.
-- Nothing here is binlogged: golden_ha is node-local state and must never replicate
-- (the replica also filters it out with replicate_do_db=airlink_golden). No default
-- database is selected, every object is fully qualified.
SET SESSION sql_log_bin=0;

CREATE DATABASE IF NOT EXISTS golden_ha CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;

CREATE TABLE IF NOT EXISTS golden_ha.node_state (
  id           TINYINT UNSIGNED NOT NULL PRIMARY KEY DEFAULT 1,
  role         VARCHAR(16) NOT NULL,
  desired_role VARCHAR(16) NULL,
  updated_at   TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP,
  CONSTRAINT node_state_single_row CHECK (id = 1)
) ENGINE=InnoDB;
-- When desired_role was set: the Local guard honours desired_role='primary' for 10 minutes only.
ALTER TABLE golden_ha.node_state ADD COLUMN IF NOT EXISTS desired_at TIMESTAMP NULL DEFAULT NULL AFTER desired_role;

CREATE TABLE IF NOT EXISTS golden_ha.peer_requests (
  id         BIGINT UNSIGNED NOT NULL AUTO_INCREMENT PRIMARY KEY,
  action     VARCHAR(64) NOT NULL,
  payload    JSON NULL,
  created_at TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP,
  done_at    TIMESTAMP NULL DEFAULT NULL,
  result     TEXT NULL,
  KEY peer_requests_pending (done_at, id)
) ENGINE=InnoDB;

CREATE TABLE IF NOT EXISTS golden_ha.takeovers (
  id               BIGINT UNSIGNED NOT NULL AUTO_INCREMENT PRIMARY KEY,
  gtid_slave_pos   TEXT NULL,
  gtid_binlog_pos  TEXT NULL,
  reason           VARCHAR(255) NOT NULL,
  taken_over_at    TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP
) ENGINE=InnoDB;

CREATE TABLE IF NOT EXISTS golden_ha.orphans (
  id          BIGINT UNSIGNED NOT NULL AUTO_INCREMENT PRIMARY KEY,
  name        VARCHAR(190) NOT NULL,
  content     LONGTEXT NOT NULL,
  created_at  TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP,
  reviewed_by VARCHAR(190) NULL,
  reviewed_at TIMESTAMP NULL DEFAULT NULL,
  UNIQUE KEY orphans_name (name)
) ENGINE=InnoDB;

-- Replication user: used by the replica over the bridge/VPN, TLS required.
CREATE USER IF NOT EXISTS 'repl_golden'@'%' IDENTIFIED BY '@REPL_GOLDEN_PASSWORD@';
ALTER USER 'repl_golden'@'%' IDENTIFIED BY '@REPL_GOLDEN_PASSWORD@' REQUIRE SSL;
GRANT REPLICATION SLAVE ON *.* TO 'repl_golden'@'%';

-- Peer control user (ha_peer_sql): bridge addresses only.
CREATE USER IF NOT EXISTS 'ha_admin'@'172.%' IDENTIFIED BY '@HA_ADMIN_PASSWORD@';
ALTER USER 'ha_admin'@'172.%' IDENTIFIED BY '@HA_ADMIN_PASSWORD@';
GRANT SLAVE MONITOR, REPLICATION SLAVE ADMIN, READ_ONLY ADMIN, BINLOG ADMIN ON *.* TO 'ha_admin'@'172.%';
GRANT SELECT, INSERT, UPDATE ON golden_ha.* TO 'ha_admin'@'172.%';

-- Resync user: consistent dump of the whole instance.
CREATE USER IF NOT EXISTS 'resync_golden'@'%' IDENTIFIED BY '@RESYNC_GOLDEN_PASSWORD@';
ALTER USER 'resync_golden'@'%' IDENTIFIED BY '@RESYNC_GOLDEN_PASSWORD@';
GRANT SELECT, SHOW VIEW, TRIGGER, EVENT, LOCK TABLES, RELOAD, BINLOG MONITOR ON *.* TO 'resync_golden'@'%';

-- The application may read HA state and mark orphans reviewed, nothing more.
GRANT SELECT ON golden_ha.* TO 'airlink'@'%';
GRANT UPDATE (reviewed_by, reviewed_at) ON golden_ha.orphans TO 'airlink'@'%';
