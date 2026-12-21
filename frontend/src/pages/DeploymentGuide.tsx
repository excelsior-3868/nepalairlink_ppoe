import { useState, type ReactNode } from 'react'
import {
  Rocket, Server, Lock, Package, Upload, PlayCircle, Check, Copy,
  AlertTriangle, RotateCcw, Database, ListChecks, HardDrive,
} from 'lucide-react'
import { PageTitle, GlassCard } from '../components/ui'

// Static runbook for shipping Golden to the on-prem Local server as Docker
// images (no source code on the target). Mirrors deploy/ship-images.sh: keep
// the two in step when either changes.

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
    { icon: <Package size={18} />, title: 'Build', text: 'Images are built on this server from the code.' },
    { icon: <Lock size={18} />, title: 'VPN', text: 'Connect to the Local server over the VPN.' },
    { icon: <Upload size={18} />, title: 'Copy', text: 'Images and compose files go over SSH.' },
    { icon: <PlayCircle size={18} />, title: 'Run', text: 'The Local server loads the images and starts them.' },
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
          The images are built here, then copied to the Local server and started there.
          The Local server does not build anything and only ever receives:
        </p>
        <Flow />
        <ul className="grid sm:grid-cols-2 gap-x-6 gap-y-1.5 text-xs text-slate-600 dark:text-slate-400">
          <li className="flex gap-2"><HardDrive size={14} className="shrink-0 mt-0.5 text-slate-400" />Image bundle: app, nms, web, freeradius, mariadb, docker-proxy</li>
          <li className="flex gap-2"><HardDrive size={14} className="shrink-0 mt-0.5 text-slate-400" /><C>docker-compose.local.yml</C> + <C>docker-compose.nexus.yml</C></li>
          <li className="flex gap-2"><HardDrive size={14} className="shrink-0 mt-0.5 text-slate-400" /><C>docker/mariadb/initdb.local/</C> (first-boot schema)</li>
          <li className="flex gap-2"><HardDrive size={14} className="shrink-0 mt-0.5 text-slate-400" /><C>.env</C> (secrets) and <C>vpn/olt.ovpn</C>, copied once by hand</li>
        </ul>
      </GlassCard>

      <Section n={1} icon={<ListChecks size={18} />} title="Before you start">
        <ul className="list-disc pl-5 space-y-1">
          <li>The VPN to the Local server is connected, and <C>ssh user@LOCAL_IP</C> works from this server, ideally with an SSH key.</li>
          <li>The Local server has Docker and the compose plugin: <C>docker compose version</C> works.</li>
          <li>The SSH user can run <C>docker</C> without sudo (it is in the <C>docker</C> group).</li>
          <li>Both servers have the same CPU type: <C>uname -m</C> prints the same on both (normally <C>x86_64</C>).</li>
          <li>The Local server has free disk space for the bundle and images: about 3 GB.</li>
        </ul>
      </Section>

      <Section n={2} icon={<Server size={18} />} title="Point the script at the Local server (once)">
        <p>Run this on this server. <C>deploy/ship.env</C> is git-ignored, so the server details never go into the repository.</p>
        <Code>{`cd /home/airlink_golden
cp deploy/ship.env.example deploy/ship.env
nano deploy/ship.env      # set LOCAL_HOST, LOCAL_USER, LOCAL_PORT, LOCAL_DIR`}</Code>
        <Code>{`LOCAL_HOST=10.x.x.x        # Local server IP on the VPN
LOCAL_USER=deploy
LOCAL_PORT=22
LOCAL_DIR=/opt/golden`}</Code>
      </Section>

      <Section n={3} icon={<Lock size={18} />} title="Put the secrets on the Local server (once)">
        <p>
          The script never copies <C>.env</C>. Copy it yourself once, then keep it on the Local server.
          These three values must match the live server: <C>APP_KEY</C>, <C>NMS_SECRET_KEY</C> and <C>RADIUS_DOCKER_NETWORKS_SECRET</C>.
          If they don't, stored passwords won't decrypt and the app can't talk to FreeRADIUS.
        </p>
        <Code>{`ssh user@LOCAL_IP "mkdir -p /opt/golden/vpn && chmod 700 /opt/golden"
scp .env           user@LOCAL_IP:/opt/golden/.env
scp vpn/olt.ovpn   user@LOCAL_IP:/opt/golden/vpn/     # only needed for the OLT tunnel
ssh user@LOCAL_IP "chmod 600 /opt/golden/.env"`}</Code>
        <Note>
          Check the copied <C>.env</C> first. It must not have <C>APP_DEBUG=true</C>, and <C>GOLDEN_WEB_PORT</C> must be a port that is free on the Local server. The default is 80.
        </Note>
      </Section>

      <Section n={4} icon={<Rocket size={18} />} title="Ship it">
        <p>Run one command on this server, with the VPN connected:</p>
        <Code>{`cd /home/airlink_golden
deploy/ship-images.sh --dry-run     # shows every step and changes nothing
deploy/ship-images.sh               # build, copy, load, start, wait until healthy`}</Code>
        <p>The script runs six steps:</p>
        <ol className="list-decimal pl-5 space-y-1">
          <li>Checks that the Local server can be reached and has Docker.</li>
          <li>Builds the images. The tag is the current git commit, for example <C>da3cc9fe43</C>.</li>
          <li>Saves all six images to one <C>.tar.gz</C> file. The Local server needs no internet access.</li>
          <li>Copies the bundle, the compose files and <C>initdb.local</C>.</li>
          <li>Runs <C>docker load</C>, then <C>docker compose up -d --no-build</C>.</li>
          <li>Waits for the app to report healthy, then saves the tag to <C>.deployed_tag</C>.</li>
        </ol>
        <Note tone="info">
          Commit your changes before shipping. The image tag is the commit hash, so uncommitted changes would ship under a tag that doesn't match what is in git. The script warns when that happens.
        </Note>
      </Section>

      <Section n={5} icon={<Database size={18} />} title="Bring over the live data (first time only)">
        <p>
          On the first start the database is empty: the app creates the schema and a default admin.
          To copy in the live data, export it on the live server, then load it on the Local server.
        </p>
        <Code>{`# on the live server (read-only)
sudo deploy/export-golden-state.sh /root/export
scp /root/export/golden-state-*/airlink_golden.sql.gz user@LOCAL_IP:/opt/golden/`}</Code>
        <Code>{`# on the Local server
cd /opt/golden
export REGISTRY=airlink TAG=$(cat .deployed_tag)
C="docker compose -f docker-compose.local.yml -f docker-compose.nexus.yml"
$C stop app nms web
gunzip -c airlink_golden.sql.gz | docker exec -i airlink-mariadb-golden \\
  sh -c 'mariadb -uroot -p"$MARIADB_ROOT_PASSWORD" airlink_golden'
$C up -d --no-build`}</Code>
        <p>
          The NAS list (<C>clients-golden.conf</C>) is stored in a Docker volume, not in the database. Copy it from the same export
          into the <C>radius_shared</C> volume, or add the routers again under NAS / Routers.
        </p>
      </Section>

      <Section n={6} icon={<RotateCcw size={18} />} title="Updates and rollback">
        <p>To update, commit the change and run <C>deploy/ship-images.sh</C> again. The database volume is kept.</p>
        <p>
          To roll back, use the previous tag. The script prints that tag after every deploy.
          Older images stay loaded on the Local server, so the rollback needs no copy:
        </p>
        <Code>{`# on the Local server
cd /opt/golden
REGISTRY=airlink TAG=<previous-tag> docker compose \\
  -f docker-compose.local.yml -f docker-compose.nexus.yml up -d --no-build`}</Code>
        <p>Remove old images now and then to free disk space: <C>docker image prune -a</C> on the Local server.</p>
      </Section>

      <Section icon={<AlertTriangle size={18} />} title="Important">
        <ul className="list-disc pl-5 space-y-1.5">
          <li>
            <b>Jobs stay off:</b> <C>queue</C> and <C>scheduler</C> act on real routers and billing, so they don't start by default.
            Start them only at cutover, once the live server has been stopped: <C>deploy/ship-images.sh --enable-jobs</C>.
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
    </div>
  )
}
