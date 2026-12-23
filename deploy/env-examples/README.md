# Per-server tenant settings

One repo runs on several servers. Server and tenant names are not in the code: each server's `.env`
supplies them. Examples (no secrets): `allinone.stack.env.example`, `allinone.radius.env.example`,
`golden.env.example`.

| Setting | Allinone server | Golden server | Used by |
|---|---|---|---|
| `TENANT_DB_HOST` | `allinone-mariadb` | `golden-mariadb` | compose (apps, NMS), FreeRADIUS SQL module |
| `RADIUS_VIRTUAL_SERVER` | `allinone` | `golden` | compose, FreeRADIUS virtual server, HA scripts, deploy scripts |
| `RADIUS_CLIENTS_CONF_NAME` | `clients-allinone.conf` | `clients-golden.conf` | compose (app writes it), FreeRADIUS, export/install scripts |
| `RADIUS_SHARED_VOLUME` / `RADIUS_LOGS_VOLUME` | `allinonehost_radius_*` | `goldenhost_radius_*` | compose (external volumes) |

`RADIUS_CLIENTS_FILE` is **not** a tenant setting: `deploy/lib` uses it for the path of a clients file to import.

FreeRADIUS also needs `TENANT_DB_NAME`, `TENANT_DB_USER`, `TENANT_DB_PASS`, and (first run only) `TENANT_DOCKER_SUBNET`
and `TENANT_DOCKER_SECRET`. Several tenants on one FreeRADIUS: `RADIUS_TENANTS=a,b` with `TENANT_A_*`, `TENANT_B_*`
(see `docker/freeradius/render-tenants.sh`; per-tenant names are `TENANT_<ID>_DB_HOST`, `_DB_NAME`, `_DB_USER`, `_DB_PASS`, `_CLIENTS_CONF_NAME`). A missing required setting stops startup and names the variable.

Names that stay fixed on purpose: database names (`airlink_golden`...), the `gol_` client prefix, existing volume names,
and the compose service key `allinone-mariadb` (a service key cannot come from `.env`; see the Golden migration note
in the go-live plan: Golden's existing container is keyed `golden-mariadb`).
