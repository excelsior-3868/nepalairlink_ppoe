-- Airlink v3.0 — MariaDB init for the GLOBAL tenant (runs once, first boot).
--
-- Deliberately does NOT load any legacy dump, and creates no legacy schema. Mera's init mounts
-- nalrd_backup.sql and ETLs the v2.0 data in; Global is a brand new
-- system and starts with an empty database. Its schema is created entirely
-- by `php artisan migrate` on first app boot (see docker/backend/
-- prod-entrypoint.sh), and `db:seed` adds only the default admin user and
-- the system permission matrix.
--
-- The entrypoint (MARIADB_DATABASE/MARIADB_USER) has already created the
-- `airlink_global` schema and the `airlink` user with full rights on it.

-- The shared FreeRADIUS connects as this same user from the sql_global
-- module instance (read radcheck/radreply, write radacct/radpostauth) — all
-- inside `airlink_global`, already granted by the entrypoint.
FLUSH PRIVILEGES;
