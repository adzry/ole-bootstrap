#!/data/data/com.termux/files/usr/bin/bash
set -Eeuo pipefail

# OLE v0.10 — hardened bootstrap with GitHub + Gist sync in olectl
# Features:
# - Kills stale Postgres + ensures PATH
# - Next.js + Prisma + Postgres + Chat Builder + Worker
# - CLI `olectl` baked with GitHub+Gist auto-sync
# - Auto-push bootstrap_ole10.sh if GITHUB_PAT is set
# - Always syncs remotely as bootstrap_ole.sh
# - Self-overwrites locally as bootstrap_ole.sh

log(){ printf "\n\033[1;96m[OLE]\033[0m %s\n" "$*"; }
warn(){ printf "\n\033[1;33m[WARN]\033[0m %s\n" "$*"; }
err(){ printf "\n\033[1;31m[ERROR]\033[0m %s\n" "$*" >&2; }
die(){ err "$1"; exit 1; }

PROJECT_NAME="ole"
APP_PORT="${PORT:-3000}"
PGDATA_DIR="$HOME/.pgdata_ole"
CONFIG_DIR="$HOME/.ole"
CONFIG="$CONFIG_DIR/ole.config.json"
mkdir -p "$CONFIG_DIR"

# ── install deps
pkg update -y >/dev/null
pkg install -y git nodejs-lts postgresql openssl jq ripgrep curl coreutils python >/dev/null
corepack enable >/dev/null 2>&1 || true
corepack prepare pnpm@latest --activate >/dev/null

# ── ensure PATH includes ~/bin
mkdir -p "$HOME/bin"
grep -q 'export PATH="$HOME/bin' ~/.bashrc || echo 'export PATH="$HOME/bin:$PATH"' >> ~/.bashrc
export PATH="$HOME/bin:$PATH"

# ── kill stale Postgres
if pgrep -f postgres >/dev/null 2>&1; then
  warn "Killing stale Postgres"
  pkill -f postgres || true
fi
rm -f "$PGDATA_DIR/postmaster.pid" >/dev/null 2>&1 || true

# ── init Postgres
mkdir -p "$PGDATA_DIR"
if [ ! -f "$PGDATA_DIR/PG_VERSION" ]; then
  log "Init Postgres cluster"
  initdb -D "$PGDATA_DIR" >/dev/null
fi
PGPORT_ACTUAL="${PGPORT:-5432}"
log "Starting Postgres on port $PGPORT_ACTUAL"
pg_ctl -D "$PGDATA_DIR" -l "$PGDATA_DIR/logfile" -o "-p $PGPORT_ACTUAL" start >/dev/null || die "Postgres failed"
sleep 3

# ── JSON helper
cat > "$CONFIG_DIR/ole_json.py" <<'PY'
import json,sys,os
path=os.path.expanduser("~/.ole/ole.config.json")
if not os.path.exists(path): open(path,"w").write(json.dumps({"repo":{"user":"adzry","name":"ole-bootstrap"}},indent=2))
cfg=json.load(open(path))
if len(sys.argv)>1:
  k,v=sys.argv[1],(sys.argv[2] if len(sys.argv)>2 else None)
  if v is None: print(cfg.get(k,"")); sys.exit(0)
  cfg[k]=v; json.dump(cfg,open(path,"w"),indent=2)
else: print(json.dumps(cfg))
PY

# ── Prisma schema
mkdir -p prisma
cat > prisma/schema.prisma <<'PRISMA'
datasource db { provider = "postgresql" url = env("DATABASE_URL") }
generator client { provider = "prisma-client-js" }
model User { id String @id @default(cuid()) email String @unique name String? role String projects Project[] jobs Job[] }
model Project { id String @id @default(cuid()) name String slug String @unique owner User @relation(fields: [ownerId], references: [id]) ownerId String artifacts Artifact[] jobs Job[] events Event[] createdAt DateTime @default(now()) }
model Artifact { id String @id @default(cuid()) project Project @relation(fields: [projectId], references: [id]) projectId String type String path String meta Json createdAt DateTime @default(now()) }
model Job { id String @id @default(cuid()) project Project @relation(fields: [projectId], references: [id]) projectId String type String status String @default("PENDING") parameters Json result Json? createdBy User? @relation(fields: [userId], references: [id]) userId String? events Event[] createdAt DateTime @default(now()) updatedAt DateTime @updatedAt }
model Event { id String @id @default(cuid()) job Job? @relation(fields: [jobId], references: [id]) jobId String? project Project @relation(fields: [projectId], references: [id]) projectId String type String message String metadata Json? createdAt DateTime @default(now()) }
PRISMA

# ── minimal API routes
mkdir -p src/app/api/healthz src/app/api/projects src/app/api/chat
cat > src/app/api/healthz/route.ts <<'TS'
import { NextResponse } from "next/server"
export function GET(){ return NextResponse.json({ ok: true }) }
TS

cat > src/app/api/projects/route.ts <<'TS'
import { prisma } from "@/lib/prisma"
import { NextResponse } from "next/server"
export async function POST(){
  const owner = await prisma.user.upsert({ where:{email:"demo@ole.local"}, update:{}, create:{ email:"demo@ole.local", name:"Owner", role:"OWNER"} })
  const slug = "proj-" + Math.random().toString(36).slice(2,8)
  const p = await prisma.project.create({ data:{ name:"New Project", slug, ownerId: owner.id }})
  return NextResponse.json({ id:p.id, slug:p.slug })
}
TS

cat > src/app/api/chat/route.ts <<'TS'
import { prisma } from "@/lib/prisma"
import { NextResponse } from "next/server"
export async function GET(req: Request){
  const { searchParams } = new URL(req.url)
  const projectId = searchParams.get("projectId")
  if(!projectId) return NextResponse.json({ error: "projectId required" }, { status:400 })
  const artifacts = await prisma.artifact.findMany({ where: { projectId, OR:[{type:"PROMPT"},{type:"RESPONSE"}] }, orderBy:{ createdAt:"asc" } })
  const messages = artifacts.map(a => ({ role:(a.meta as any)?.role ?? "system", content:(a.meta as any)?.content ?? "" }))
  return NextResponse.json({ messages })
}
TS

# ── Worker
mkdir -p scripts
cat > scripts/worker.ts <<'TS'
import { PrismaClient } from "@prisma/client"
const db = new PrismaClient()
async function sleep(ms:number){ return new Promise(r=>setTimeout(r,ms)) }
async function cycle(){
  try{
    const job = await db.job.findFirst({ where:{ status:"PENDING" }, orderBy:{ createdAt:"asc" } })
    if(job){
      await db.event.create({ data:{ projectId: job.projectId, jobId: job.id, type:"JOB_STATUS_CHANGE", message:"Job started" }})
      await db.job.update({ where:{ id: job.id }, data:{ status:"RUNNING" }})
      await sleep(2000)
      await db.job.update({ where:{ id: job.id }, data:{ status:"COMPLETED", result:{ ok:true }}})
      await db.event.create({ data:{ projectId: job.projectId, jobId: job.id, type:"JOB_COMPLETED", message:"Job completed" }})
    }
  }catch(e){ console.error("[worker]", e) }
  setTimeout(cycle, 1000)
}
cycle()
TS

# ── CLI olectl with GitHub+Gist sync
cat > "$HOME/bin/olectl" <<'SH'
#!/data/data/com.termux/files/usr/bin/bash
set -Eeuo pipefail
ROOT="$HOME/ole"; APP="$ROOT/apps/web"; PORT=3000
GIST_ID="8157831219184942e46fc9a99b2959c1"   # gist ID for bootstrap_ole.sh
log(){ printf "\033[1;96m[olectl]\033[0m %s\n" "$*"; }
case "${1:-}" in
  start)  (cd "$APP" && NEXT_TELEMETRY_DISABLED=1 PORT="$PORT" nohup pnpm dev >/tmp/ole.web.log 2>&1 & echo $! > $ROOT/ole.web.pid)
          (cd "$APP" && nohup pnpm worker >/tmp/ole.worker.log 2>&1 & echo $! > $ROOT/ole.worker.pid)
          log "started on :$PORT" ;;
  stop)   kill $(cat $ROOT/ole.web.pid 2>/dev/null) 2>/dev/null || true
          kill $(cat $ROOT/ole.worker.pid 2>/dev/null) 2>/dev/null || true
          log "stopped" ;;
  logs)   tail -n ${2:-60} /tmp/ole.web.log || true; echo "---"; tail -n ${2:-60} /tmp/ole.worker.log || true ;;
  push)   file="bootstrap_ole.sh"   # 👈 always sync as bootstrap_ole.sh
          [ -z "${GITHUB_PAT:-}" ] && { echo "Set GITHUB_PAT first"; exit 2; }
          user="adzry"; repo="ole-bootstrap"
          content=$(base64 -w 0 "$file")
          # GitHub repo sync
          curl -s -X PUT -H "Authorization: token $GITHUB_PAT" -H "Content-Type: application/json" \
            -d "{\"message\":\"update $file\",\"content\":\"$content\"}" \
            "https://api.github.com/repos/$user/$repo/contents/$file" >/dev/null \
            && log "pushed $file to $user/$repo"
          # Gist sync
          curl -s -X PATCH -H "Authorization: token $GITHUB_PAT" \
            -d "{\"files\":{\"$file\":{\"content\":$(jq -Rs . < $file)}}}" \
            "https://api.github.com/gists/$GIST_ID" >/dev/null \
            && log "synced $file to gist $GIST_ID" ;;
  *) echo "olectl {start|stop|logs|push}";;
esac
SH
chmod +x "$HOME/bin/olectl"

# ── auto-push bootstrap
if [ -n "${GITHUB_PAT:-}" ]; then
  log "Pushing bootstrap_ole.sh to GitHub…"
  content=$(base64 -w 0 "$HOME/bootstrap_ole10.sh" 2>/dev/null || base64 -w 0 ./bootstrap_ole10.sh)
  curl -s -X PUT -H "Authorization: token ${GITHUB_PAT}" -H "Content-Type: application/json" \
      -d "{\"message\":\"bootstrap_ole10 publish $(date -u +%FT%TZ)\",\"content\":\"$content\"}" \
      "https://api.github.com/repos/adzry/ole-bootstrap/contents/bootstrap_ole.sh" >/dev/null \
      && log "📤 Published bootstrap_ole.sh to GitHub"
else
  warn "Auto-push skipped (set GITHUB_PAT to enable)"
fi

# ── self-overwrite for local consistency
cp -f "$HOME/bootstrap_ole10.sh" "$HOME/bootstrap_ole.sh"
log "Local copy synced: bootstrap_ole10.sh → bootstrap_ole.sh"

log "✅ OLE v0.10 ready. Use 'olectl start|stop|logs|push'."
