import { useState, type ReactNode } from 'react'
import {
  Rocket, Server, Lock, Package, Upload, PlayCircle, Check, Copy,
  AlertTriangle, RotateCcw, Database, ListChecks, HardDrive, ShieldCheck, Network,
} from 'lucide-react'
import { PageTitle, GlassCard } from '../components/ui'

// Static runbook for shipping Golden to the on-prem Local server as Docker
// images (no source code on the target). Mirrors deploy/build-push.sh and
// deploy/sync-local-compose.sh: keep them in step when either changes.

function Code({ children }: { children: string }) {
  const [copied, setCopied] = useState(false)
  const copy = () => {
    navigator.clipboard?.writeText(children).then(() => {
      setCopied(true)
      setTimeout(() => setCopied(false), 1500)
    }).catch(() => {})
  }
  return (
    <div className="relative group">
      <pre className="rounded-xl bg-slate-900 text-slate-100 dark:bg-slate-950 border border-slate-800 p-4 pr-12 text-xs leading-relaxed overflow-x-auto font-mono whitespace-pre">
        {children}
      </pre>
      <button
        type="button"
        onClick={copy}
        title="Copy"
        aria-label="Copy command"
        className="absolute top-2 right-2 p-1.5 rounded-lg bg-slate-800 text-slate-300 hover:text-white hover:bg-slate-700 transition-all duration-200 cursor-pointer focus-visible:ring-2 focus-visible:ring-sky-400"
      >
        {copied ? <Check size={14} className="text-emerald-400" /> : <Copy size={14} />}
      </button>
    </div>
  )
}

function Section({ n, icon, title, children }: { n?: number; icon: ReactNode; title: string; children: ReactNode }) {
  return (
    <GlassCard className="space-y-3">
      <div className="flex items-center gap-3">
        <div className="w-9 h-9 rounded-xl bg-sky-50 dark:bg-sky-500/10 text-sky-600 dark:text-sky-400 flex items-center justify-center shrink-0">
          {icon}
        </div>
        <h3 className="text-base font-semibold text-slate-900 dark:text-white">
          {n !== undefined && <span className="text-slate-400 dark:text-slate-500 mr-1.5">{n}.</span>}
          {title}
        </h3>
      </div>
      <div className="space-y-3 text-sm text-slate-600 dark:text-slate-300 leading-relaxed">{children}</div>
    </GlassCard>
  )
}

const C = ({ children }: { children: ReactNode }) => (
  <code className="px-1.5 py-0.5 rounded bg-slate-100 dark:bg-slate-800 text-slate-800 dark:text-slate-200 text-[0.8em] font-mono">{children}</code>
)

function Flow() {
  const steps = [
    { icon: <Package size={18} />, title: 'Build', text: 'Images are built on this server and tagged with a version such as v1.2.0.' },
    { icon: <Upload size={18} />, title: 'Push', text: 'They go to the registry on this server (127.0.0.1:5000).' },
    { icon: <Lock size={18} />, title: 'Version', text: 'Set IMAGE_VERSION in the Local server\'s .env.' },
    { icon: <PlayCircle size={18} />, title: 'Run', text: 'docker compose up -d pulls that version through the tunnel and starts.' },
  ]
  return (
    <div className="grid grid-cols-1 sm:grid-cols-2 lg:grid-cols-4 gap-3">
      {steps.map((s, i) => (
        <div key={s.title} className="rounded-xl border border-slate-200 dark:border-slate-700 p-4 bg-white/60 dark:bg-slate-800/40">
          <div className="flex items-center gap-2 text-sky-600 dark:text-sky-400 font-semibold text-sm">
            {s.icon}<span>{i + 1}. {s.title}</span>
          </div>
          <p className="mt-1.5 text-xs text-slate-600 dark:text-slate-400">{s.text}</p>
        </div>
      ))}
    </div>
  )
}

function Note({ tone = 'warn', children }: { tone?: 'warn' | 'info'; children: ReactNode }) {
  const cls = tone === 'warn'
    ? 'border-amber-300 bg-amber-50 text-amber-900 dark:border-amber-500/40 dark:bg-amber-500/10 dark:text-amber-200'
    : 'border-sky-200 bg-sky-50 text-sky-900 dark:border-sky-500/40 dark:bg-sky-500/10 dark:text-sky-200'
  return (
    <div className={`flex gap-2.5 rounded-xl border p-3 text-xs leading-relaxed ${cls}`}>
      <AlertTriangle size={16} className="shrink-0 mt-0.5" />
      <div>{children}</div>
    </div>
  )
}

export default function DeploymentGuide() {
  return (
    <div className="space-y-6 animate-in fade-in duration-500">
      <PageTitle
        title="Deployment Guide"
        subtitle="Deploy Golden to the Local server as Docker images. No source code goes on the Local server."
        icon={<Rocket size={20} className="text-sky-500" />}
      />

      <GlassCard className="space-y-4">
        <p className="text-sm text-slate-600 dark:text-slate-300">
          The images are built here, tagged with a version (<C>v1.2.0</C>) and pushed to a private registry on this server.
          The Local server pulls them through the <C>golden-link</C> tunnel (its <C>127.0.0.1:5001</C> is this server's registry),
          so only the layers it doesn't already have are sent. The Local server never builds anything, needs no internet, and only ever receives:
        </p>
        <Flow />
        <ul className="grid sm:grid-cols-2 gap-x-6 gap-y-1.5 text-xs text-slate-600 dark:text-slate-400">
          <li className="flex gap-2"><HardDrive size={14} className="shrink-0 mt-0.5 text-slate-400" />Image layers: app, nms, web, freeradius, jobs (mariadb and docker-proxy are already there and stay)</li>
          <li className="flex gap-2"><HardDrive size={14} className="shrink-0 mt-0.5 text-slate-400" /><C>docker-compose.yml</C> + <C>docker-compose.override.yml</C> (renamed from <C>.local</C> / <C>.nexus</C>, so plain <C>docker compose</C> works there)</li>
          <li className="flex gap-2"><HardDrive size={14} className="shrink-0 mt-0.5 text-slate-400" /><C>docker/mariadb/initdb.local/</C> (first-boot schema)</li>
          <li className="flex gap-2"><HardDrive size={14} className="shrink-0 mt-0.5 text-slate-400" /><C>.env</C> (secrets) and <C>vpn/olt.ovpn</C>, copied once by hand</li>
        </ul>
      </GlassCard>

      <Section n={1} icon={<ListChecks size={18} />} title="Before you start">
        <ul className="list-disc pl-5 space-y-1">
          <li>The VPN to the Local server is up. On this server it runs as <C>openvpn-client@goldenhub</C> and starts at boot.</li>
          <li><C>ssh golden-local</C> logs in without a password (key <C>~/.ssh/golden_local</C>).</li>
          <li>The Local server has Docker and the compose plugin: <C>docker compose version</C> works.</li>
          <li>The SSH user can run <C>docker</C> without sudo (it is in the <C>docker</C> group).</li>
          <li>Both servers have the same CPU type: <C>uname -m</C> prints the same on both (normally <C>x86_64</C>).</li>
          <li>The Local server has free disk space: about 5 GB for the registry and the running images.</li>
        </ul>
      </Section>

      <Section n={2} icon={<Server size={18} />} title="Point the compose sync at the Local server (once)">
        <p>Run this on this server. <C>deploy/local.env</C> is git-ignored, so the server details never go into the repository.</p>
        <Code>{`cd /home/airlink_golden
cp deploy/local.env.example deploy/local.env
nano deploy/local.env      # set LOCAL_HOST, LOCAL_USER, LOCAL_PORT, LOCAL_DIR`}</Code>
        <Code>{`LOCAL_HOST=172.16.17.17
LOCAL_USER=golden
LOCAL_PORT=22
LOCAL_DIR=/data/golden_billing`}</Code>
        <p className="flex gap-2">
          <Network size={14} className="shrink-0 mt-0.5 text-slate-400" />
          <span>
            <b>Deploying from the VPS (high availability):</b> the Local server connects out to the VPS through a reverse SSH tunnel,
            so the VPN is not needed. Use these values instead:
          </span>
        </p>
        <Code>{`LOCAL_HOST=127.0.0.1
LOCAL_PORT=2223`}</Code>
        <p>The tunnel service <C>golden-link</C> must be running on the Local server: it also carries the image pulls.</p>
        <p>In the Local server's <C>.env</C>, name the registry and the version to run:</p>
        <Code>{`REGISTRY=127.0.0.1:5001     # this server's registry, through golden-link
IMAGE_VERSION=v1.2.0`}</Code>
      </Section>

      <Section n={3} icon={<Lock size={18} />} title="Put the secrets on the Local server (once)">
        <p>
          The script never copies <C>.env</C>. Copy it yourself once, then keep it on the Local server.
          These three values must match the live server: <C>APP_KEY</C>, <C>NMS_SECRET_KEY</C> and <C>RADIUS_DOCKER_NETWORKS_SECRET</C>.
          If they don't, stored passwords won't decrypt and the app can't talk to FreeRADIUS.
        </p>
        <Code>{`ssh golden-local "mkdir -p /data/golden_billing/vpn && chmod 700 /data/golden_billing"
scp .env           golden-local:/data/golden_billing/.env
scp vpn/olt.ovpn   golden-local:/data/golden_billing/vpn/     # only needed for the OLT tunnel
ssh golden-local "chmod 600 /data/golden_billing/.env"`}</Code>
        <Note>
          Check the copied <C>.env</C> first. It must not have <C>APP_DEBUG=true</C>, and <C>GOLDEN_WEB_PORT</C> must be a port that is free on the Local server. The default is 80.
        </Note>
      </Section>

      <Section n={4} icon={<Rocket size={18} />} title="Build, push and start a version">
        <p>On this server, with the change committed and tested, build and push a new version:</p>
        <Code>{`cd /home/airlink_golden
./build-push.sh --dry-run    # asks the version, shows every step, changes nothing
./build-push.sh              # asks: first v1.0.1, then 1) Patch 2) Minor (feature) 3) Major; tags, builds, pushes`}</Code>
        <p>Scripts can skip the questions with <C>--version v1.2.0</C>.</p>
        <ol className="list-decimal pl-5 space-y-1">
          <li>Refuses uncommitted changes. Asks the version: the first is v1.0.1; after that choose Patch (bug fix), Minor (new feature) or Major, and it works out the next number.</li>
          <li>Tags the commit in git (<C>v1.2.0</C>), so every version can be traced to its code.</li>
          <li>Starts the registry container <C>golden-registry</C> here if needed, on <C>127.0.0.1:5000</C> only (data in <C>/var/lib/golden-registry</C>).</li>
          <li>Builds the images with the version baked in (shown on <b>Settings → Branding</b>) and pushes them, then copies the compose files to the Local server.</li>
        </ol>
        <p>
          Its last step copies the compose files and the database config to the Local server (files only, nothing is started there).
          If the Local server can't be reached, the images are still pushed; run <C>deploy/sync-local-compose.sh</C> later.
        </p>
        <p>Then on the Local server, set the version and start it. Compose pulls the images it doesn't have yet:</p>
        <Code>{`cd /data/golden_billing
sed -i 's/^IMAGE_VERSION=.*/IMAGE_VERSION=v1.2.0/' .env
docker compose pull app nms web freeradius
docker compose up -d --no-deps app nms web freeradius    # before the migration
# after the migration (HA installed): let the role guard start it
sudo /opt/golden-ha/deploy/ha/deploy-up.sh --jobs --expect-dir /data/golden_billing`}</Code>
        <Note tone="info">
          The first pull is slow because every layer has to cross the link once. If it is interrupted, run it again: layers that already arrived are not sent again.
        </Note>
      </Section>

      <Section n={5} icon={<Database size={18} />} title="Bring over the live data (first time only)">
        <p>
          On the first start the database is empty: the app creates the schema and a default admin.
          To copy in the live data, export it on the live server, then load it on the Local server.
        </p>
        <Code>{`# on the live server (read-only)
sudo deploy/export-golden-state.sh /root/export
scp /root/export/golden-state-*/airlink_golden.sql.gz golden-local:/data/golden_billing/`}</Code>
        <Code>{`# on the Local server
cd /data/golden_billing
docker compose stop app nms web
gunzip -c airlink_golden.sql.gz | docker exec -i airlink-mariadb-golden \\
  sh -c 'mariadb -uroot -p"$MARIADB_ROOT_PASSWORD" airlink_golden'
docker compose up -d --no-build --pull never`}</Code>
        <p>
          The NAS list (the clients file named by <C>RADIUS_CLIENTS_CONF_NAME</C>, e.g. <C>clients-golden.conf</C>) is stored in a Docker volume, not in the database. Copy it from the same export
          into the <C>radius_shared</C> volume, or add the routers again under NAS / Routers.
        </p>
      </Section>

      <Section n={6} icon={<RotateCcw size={18} />} title="Updates and rollback">
        <p>To update, build and push a new version, then change <C>IMAGE_VERSION</C> on the Local server and start it again. The database volume is kept.</p>
        <p>To see what is running on the Local server:</p>
        <Code>{`cd /data/golden_billing
grep IMAGE_VERSION .env    # version that is live (also on Settings -> Branding)
docker compose ps
docker compose logs -f app`}</Code>
        <p>
          To roll back, set <C>IMAGE_VERSION</C> back to the previous version and start again. Its images are usually still on the
          Local server, so a rollback sends nothing over the link. <C>git tag -l 'v*'</C> lists the versions.
        </p>
        <p>Remove unused images now and then to free disk space: <C>docker image prune</C> on the Local server.</p>
      </Section>

      <Section icon={<AlertTriangle size={18} />} title="Important">
        <ul className="list-disc pl-5 space-y-1.5">
          <li>
            <b>Jobs stay off:</b> <C>queue</C> and <C>scheduler</C> act on real routers and billing, so they don't start by default.
            Start them only at cutover, once the live server has been stopped: <C>docker compose --profile jobs up -d</C> (or <C>deploy-up.sh --jobs</C>).
          </li>
          <li>
            <b>One VPN session per certificate:</b> while the live server is up, don't start the NMS OLT tunnel on the Local server
            with the same <C>olt.ovpn</C>, or it will drop the live server's tunnel.
          </li>
          <li>
            <b>RADIUS:</b> point the routers at the Local server's IP (ports 1812 and 1813, same secrets), or add it as a secondary RADIUS server during the move.
          </li>
          <li>
            <b>Host cron scripts:</b> <C>correlate_cpe_serials.py</C> and <C>sync_ont_optical.py</C> run on the host from the source tree,
            so they are not in the images. Copy those two files over if the Local server should run them.
          </li>
          <li>
            <b>Firewall:</b> open 80 (or your <C>GOLDEN_WEB_PORT</C>), 1812/udp and 1813/udp on the Local server. Never open 3306.
          </li>
        </ul>
      </Section>

      <Section icon={<ShieldCheck size={18} />} title="High availability">
        <p>
          Golden can run on the Local server with the VPS as automatic secondary. The migration steps, the checks for each step and the failure
          drills are in <C>deploy/ha/RUNBOOK.md</C>. Server roles, replication lag, takeovers and the switch-back controls are on
          <b> Settings → High Availability</b>.
          On migration day the first step is <b>Freeze VPS</b> on that page (it stops the Golden jobs and makes the VPS staff UI read-only).
        </p>
        <p>
          Before deploying a new version to a server that is part of the HA pair, follow the gate at the top of the runbook:
          the HA database setup and the role guard must be installed there first, because a new database starts read-only until the role guard allows writes.
        </p>
      </Section>
    </div>
  )
}
