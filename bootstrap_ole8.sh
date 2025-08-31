#!/data/data/com.termux/files/usr/bin/bash
set -Eeuo pipefail

# OLE • Optimized Lovable Engine (v0.8)
# Features: JSON config + Python helper • Termux-hardened Postgres • Next.js + Prisma scaffold
# Chat Builder • Jobs • Events • Worker • CLI (olectl) • Auto GitHub push if GITHUB_PAT is set

log(){ printf "\n\033[1;96m[OLE]\033[0m %s\n" "$*"; }
warn(){ printf "\n\033[1;33m[WARN]\033[0m %s\n" "$*"; }
err(){ printf "\n\033[1;31m[ERROR]\033[0m %s\n" "$*" >&2; }
die(){ err "$1"; exit 1; }
require_termux(){ [ -n "${PREFIX:-}" ] || die "Run inside Termux."; }
trim(){ tr -d '[:space:]'; }

PROJECT_NAME="ole"
APP_PORT="${PORT:-3000}"
PGDATA_DIR="$HOME/.pgdata_ole"
CONFIG_DIR="$HOME/.ole"
CONFIG="$CONFIG_DIR/ole.config.json"
mkdir -p "$CONFIG_DIR"

# install deps
require_termux
pkg update -y >/dev/null
pkg install -y git nodejs-lts postgresql openssl jq ripgrep curl coreutils python >/dev/null
corepack enable >/dev/null 2>&1 || true
corepack prepare pnpm@latest --activate >/dev/null

# python helper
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

# postgres bootstrap
PGPORT_ACTUAL="${PGPORT:-5432}"
mkdir -p "$PGDATA_DIR"
if [ ! -f "$PGDATA_DIR/PG_VERSION" ]; then
  log "Init Postgres cluster"
  initdb -D "$PGDATA_DIR" >/dev/null
fi
pg_ctl -D "$PGDATA_DIR" -l "$PGDATA_DIR/logfile" -o "-p $PGPORT_ACTUAL" start >/dev/null || true
sleep 3

# prisma schema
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

# api routes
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
export async function POST(req: Request){
  const { projectId, role, content } = await req.json() as { projectId?: string, role?: string, content?: string }
  if(!projectId || !content) return NextResponse.json({ error:"projectId and content required" }, { status:400 })
  const prompt = await prisma.artifact.create({ data:{ projectId, type:"PROMPT", path:`chat/${Date.now()}-user.json`, meta:{ role: role||"user", content } }})
  const response = await prisma.artifact.create({ data:{ projectId, type:"RESPONSE", path:`chat/${Date.now()}-assistant.json`, meta:{ role:"assistant", content:`OLE received: "${content}"` }}})
  return NextResponse.json({ ok:true, prompt, response })
}
TS

# ui
mkdir -p src/components src/app/projects src/app/projects/[id]
cat > src/components/ChatPanel.tsx <<'TSX'
"use client"
import { useEffect, useRef, useState } from "react"
type Msg = { role:string; content:string }
export function ChatPanel({ projectId }: { projectId:string }){
  const [msgs,setMsgs]=useState<Msg[]>([]); const [input,setInput]=useState(""); const ref=useRef<HTMLDivElement>(null)
  async function load(){ const r=await fetch(`/api/chat?projectId=${projectId}`); if(r.ok){ const j=await r.json(); setMsgs(j.messages||[]); queueMicrotask(()=>ref.current?.scrollTo(0,1e9)) } }
  useEffect(()=>{ load() },[projectId])
  async function send(){ const text=input.trim(); if(!text) return; setInput(""); setMsgs(m=>[...m,{role:"user",content:text}]);
    const r=await fetch("/api/chat",{method:"POST",headers:{"Content-Type":"application/json"},body:JSON.stringify({projectId,role:"user",content:text})})
    if(r.ok){ const j=await r.json(); setMsgs(m=>[...m,{role:"assistant",content:j.response?.meta?.content??"(no reply)"}]); queueMicrotask(()=>ref.current?.scrollTo(0,1e9)) } }
  return (<div className="space-y-3"><div ref={ref} className="border rounded-xl p-4 h-80 overflow-y-auto bg-white shadow">{msgs.map((m,i)=><div key={i}><b>{m.role}:</b> {m.content}</div>)}</div><div className="flex gap-2"><input value={input} onChange={e=>setInput(e.target.value)} placeholder="Type…" className="flex-1 border rounded-xl px-3 py-2"/><button onClick={send} className="px-4 py-2 bg-black text-white rounded-xl">Send</button></div></div>)}
TSX
cat > src/app/projects/page.tsx <<'TSX'
import Link from "next/link"
import { prisma } from "@/lib/prisma"
export default async function Projects(){
  const projects = await prisma.project.findMany({ orderBy:{ createdAt:"desc" } })
  return (<main className="max-w-3xl mx-auto space-y-6 p-6"><h1 className="text-2xl font-bold">Projects</h1><ul className="space-y-2">{projects.map(p=><li key={p.id} className="border rounded p-3 bg-white"><Link href={`/projects/${p.id}`}>{p.name}</Link></li>)}</ul></main>)
}
TSX
cat > src/app/projects/[id]/page.tsx <<'TSX'
import { prisma } from "@/lib/prisma"
import { ChatPanel } from "@/components/ChatPanel"
export default async function ProjectView({ params }:{ params:{ id:string }}) {
  const p = await prisma.project.findUnique({ where:{ id: params.id }})
  if(!p) return <main className="p-6">Not found.</main>
  return (<main className="p-6"><h1 className="text-2xl font-bold">{p.name}</h1><ChatPanel projectId={p.id}/></main>)
}
TSX

# worker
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

# cli
mkdir -p "$HOME/bin"
cat > "$HOME/bin/olectl" <<'SH'
#!/data/data/com.termux/files/usr/bin/bash
set -Eeuo pipefail
ROOT="$HOME/ole"; APP="$ROOT/apps/web"; PORT=3000
log(){ printf "\033[1;96m[olectl]\033[0m %s\n" "$*"; }
case "${1:-}" in
  start)  (cd "$APP" && NEXT_TELEMETRY_DISABLED=1 PORT="$PORT" nohup pnpm dev >/tmp/ole.web.log 2>&1 & echo $! > $ROOT/ole.web.pid)
          (cd "$APP" && nohup pnpm worker >/tmp/ole.worker.log 2>&1 & echo $! > $ROOT/ole.worker.pid)
          log "started on :$PORT" ;;
  stop)   kill $(cat $ROOT/ole.web.pid 2>/dev/null) 2>/dev/null || true
          kill $(cat $ROOT/ole.worker.pid 2>/dev/null) 2>/dev/null || true
          log "stopped" ;;
  logs)   tail -n ${2:-60} /tmp/ole.web.log || true; echo "---"; tail -n ${2:-60} /tmp/ole.worker.log || true ;;
  push)   file="${2:-bootstrap_ole8.sh}"
          [ -z "${GITHUB_PAT:-}" ] && { echo "Set GITHUB_PAT first"; exit 2; }
          user="adzry"; repo="ole-bootstrap"
          content=$(base64 -w 0 "$file")
          curl -s -X PUT -H "Authorization: token $GITHUB_PAT" -H "Content-Type: application/json" \
            -d "{\"message\":\"update $file\",\"content\":\"$content\"}" \
            "https://api.github.com/repos/$user/$repo/contents/$file" >/dev/null \
            && log "pushed $file to $user/$repo" ;;
  *) echo "olectl {start|stop|logs|push}";;
esac
SH
chmod +x "$HOME/bin/olectl"
grep -q 'export PATH="$HOME/bin' ~/.bashrc || echo 'export PATH="$HOME/bin:$PATH"' >> ~/.bashrc

# auto push
if [ -n "${GITHUB_PAT:-}" ]; then
  log "Pushing bootstrap_ole8.sh to GitHub…"
  content=$(base64 -w 0 "$HOME/bootstrap_ole8.sh" 2>/dev/null || base64 -w 0 ./bootstrap_ole8.sh)
  curl -s -X PUT -H "Authorization: token ${GITHUB_PAT}" -H "Content-Type: application/json" \
      -d "{\"message\":\"bootstrap_ole8 publish $(date -u +%FT%TZ)\",\"content\":\"$content\"}" \
      "https://api.github.com/repos/adzry/ole-bootstrap/contents/bootstrap_ole8.sh" >/dev/null \
      && log "📤 Published bootstrap_ole8.sh to GitHub"
else
  warn "Auto-push skipped (set GITHUB_PAT to enable)"
fi

log "✅ OLE v0.8 ready. Use 'olectl start|stop|logs|push'."
