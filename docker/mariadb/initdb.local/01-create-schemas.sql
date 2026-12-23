-- Airlink v3.0 — MariaDB first-boot init for the standalone GOLDEN stack.
-- Runs once, on an empty data volume. The real data is restored afterwards
-- by deploy/install.sh; `php artisan migrate` brings the schema up to date.

CREATE DATABASE IF NOT EXISTS `airlink_golden_legacy`
  CHARACTER SET utf8mb4 COLLATE utf8mb4_general_ci;
GRANT SELECT ON `airlink_golden_legacy`.* TO 'airlink'@'%';

-- The stock FreeRADIUS `sql` module (default virtual server) is hardwired to
-- host `mariadb`, database `airlink_mera`, and FreeRADIUS refuses to start if
-- it cannot connect. This stack has no Mera tenant; an empty schema satisfies
-- the connection. Golden traffic is routed to airlink_golden by
-- `virtual_server = allinone` on every client.
CREATE DATABASE IF NOT EXISTS `airlink_mera`
  CHARACTER SET utf8mb4 COLLATE utf8mb4_general_ci;
GRANT ALL PRIVILEGES ON `airlink_mera`.* TO 'airlink'@'%';
FLUSH PRIVILEGES;
