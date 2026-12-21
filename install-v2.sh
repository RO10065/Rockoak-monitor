#!/usr/bin/env bash
set -euo pipefail
DIR=/opt/speedtest-monitor
if [ "$(id -u)" -ne 0 ]; then echo 'Run with sudo'; exit 1; fi
if [ ! -f "$DIR/monitor.db" ]; then echo 'V1 database missing. Install V1 first.'; exit 1; fi
if [ ! -e /sys/class/net/enx00051b5187e0 ]; then echo 'Expected NIC missing'; exit 1; fi
cat > /tmp/monitor_v2.py <<'V2PY'
#!/usr/bin/env python3
"""Local OpenSpeedTest host-network monitor, standard library only."""
import datetime as dt
import http.server
import json
import os
import sqlite3
import subprocess
import threading
import time
from pathlib import Path
from urllib.parse import urlsplit, parse_qs

BASE = Path('/opt/speedtest-monitor')
DB = BASE / 'monitor.db'
NIC = 'enx00051b5187e0'
BIND = '10.102.0.2'
PORT = 3100
UTC = dt.timezone.utc
lock = threading.Lock()
latest = {'updated': None, 'clients': 0, 'connections': 0, 'tx_mbps': 0, 'rx_mbps': 0, 'error': None}

def utcnow():
    return dt.datetime.now(UTC)

def connect():
    c = sqlite3.connect(DB, timeout=10)
    c.execute('PRAGMA busy_timeout=10000')
    c.execute('PRAGMA journal_mode=WAL')
    return c

def setup(c):
    c.execute('CREATE TABLE IF NOT EXISTS samples(ts TEXT, clients INTEGER, connections INTEGER, tx REAL, rx REAL)')
    c.execute('CREATE INDEX IF NOT EXISTS idx_samples_ts ON samples(ts)')
    c.execute('''CREATE TABLE IF NOT EXISTS rollups(
        resolution TEXT NOT NULL, bucket INTEGER NOT NULL,
        samples INTEGER NOT NULL, clients_sum REAL NOT NULL, clients_max INTEGER NOT NULL,
        tx_sum REAL NOT NULL, tx_max REAL NOT NULL,
        rx_sum REAL NOT NULL, rx_max REAL NOT NULL,
        PRIMARY KEY(resolution,bucket))''')
    c.commit()
    # Backfill v1 samples once, without deleting them.
    if c.execute('SELECT count(*) FROM rollups').fetchone()[0] == 0:
        for stamp, clients, tx, rx in c.execute('SELECT ts,clients,tx,rx FROM samples'):
            try:
                epoch = int(dt.datetime.fromisoformat(stamp).timestamp())
                for res, width in [('minute',60),('hour',3600),('day',86400)]:
                    rollup(c,res,epoch//width*width,int(clients),float(tx),float(rx))
            except (ValueError,TypeError):
                continue
        c.commit()

def count_bytes(direction):
    return int((Path('/sys/class/net') / NIC / 'statistics' / (direction + '_bytes')).read_text())

def connections():
    p = subprocess.run(['ss','-Htn','state','established','( sport = :3000 or sport = :3001 )'],
                       capture_output=True, text=True, timeout=5, check=True)
    peers = set()
    count = 0
    for line in p.stdout.splitlines():
        fields = line.split()
        if len(fields) >= 4:
            peers.add(fields[3].rsplit(':',1)[0].strip('[]'))
            count += 1
    return len(peers), count

def rollup(c, resolution, bucket, clients, tx, rx):
    c.execute('''INSERT INTO rollups VALUES (?,?,?,?,?,?,?,?,?)
        ON CONFLICT(resolution,bucket) DO UPDATE SET
        samples=samples+1, clients_sum=clients_sum+excluded.clients_sum,
        clients_max=max(clients_max,excluded.clients_max),
        tx_sum=tx_sum+excluded.tx_sum,tx_max=max(tx_max,excluded.tx_max),
        rx_sum=rx_sum+excluded.rx_sum,rx_max=max(rx_max,excluded.rx_max)''',
        (resolution,bucket,1,clients,clients,tx,tx,rx,rx))

def cleanup(c, now):
    # Preserve original v1 history: migrate older raw rows into rollups before deleting.
    # Aggregate into minute/hour/day buckets, using existing sample values.
    cutoff = (now - dt.timedelta(hours=48)).isoformat()
    rows = c.execute('SELECT ts,clients,tx,rx FROM samples WHERE ts < ?', (cutoff,)).fetchall()
    for stamp, clients, tx, rx in rows:
        try:
            t = int(dt.datetime.fromisoformat(stamp).timestamp())
            for res, width in [('minute',60),('hour',3600),('day',86400)]:
                rollup(c,res,t//width*width,int(clients),float(tx),float(rx))
        except (ValueError,TypeError):
            pass
    c.execute('DELETE FROM samples WHERE ts < ?', (cutoff,))
    limits = [('minute',30*86400),('hour',365*86400)]
    for res, age in limits:
        c.execute('DELETE FROM rollups WHERE resolution=? AND bucket<?',(res,int(now.timestamp())-age))
    c.commit()

def collect():
    c = connect()
    setup(c)
    prev_rx, prev_tx = count_bytes('rx'),count_bytes('tx')
    prev_time = time.monotonic()
    last_cleanup = 0
    while True:
        time.sleep(1)
        try:
            now_mono = time.monotonic()
            rx,tx = count_bytes('rx'),count_bytes('tx')
            clients, count = connections()
            elapsed = max(.001,now_mono-prev_time)
            tx_mbps = round(max(0,tx-prev_tx)*8/elapsed/1e6,2)
            rx_mbps = round(max(0,rx-prev_rx)*8/elapsed/1e6,2)
            now = utcnow()
            c.execute('INSERT INTO samples VALUES (?,?,?,?,?)',(now.isoformat(),clients,count,tx_mbps,rx_mbps))
            epoch = int(now.timestamp())
            for res,width in [('minute',60),('hour',3600),('day',86400)]:
                rollup(c,res,epoch//width*width,clients,tx_mbps,rx_mbps)
            c.commit()
            with lock:
                latest.update(updated=now.isoformat(),clients=clients,connections=count,
                              tx_mbps=tx_mbps,rx_mbps=rx_mbps,error=None)
            prev_rx,prev_tx,prev_time=rx,tx,now_mono
            if now_mono-last_cleanup > 3600:
                # Only remove old raw rows: already rolled up on ingestion.
                c.execute('DELETE FROM samples WHERE ts < ?',((now-dt.timedelta(hours=48)).isoformat(),))
                for res,age in [('minute',30*86400),('hour',365*86400)]:
                    c.execute('DELETE FROM rollups WHERE resolution=? AND bucket<?',(res,epoch-age))
                c.commit()
                last_cleanup=now_mono
        except Exception as exc:
            with lock: latest['error']=str(exc)[:180]

def health():
    result = {'ethernet_mbps':None,'usb_mbps':None,'cpu_percent':None,'container':'unknown'}
    try:
        p=subprocess.run(['ethtool',NIC],capture_output=True,text=True,timeout=3)
        for line in p.stdout.splitlines():
            if line.strip().startswith('Speed:'):
                result['ethernet_mbps']=int(line.split(':',1)[1].strip().replace('Mb/s',''))
    except Exception: pass
    try:
        p=subprocess.run(['lsusb','-t'],capture_output=True,text=True,timeout=3)
        for line in p.stdout.splitlines():
            if 'Driver=r8152' in line:
                result['usb_mbps']=int(line.rsplit(',',1)[1].strip().replace('M',''))
    except Exception: pass
    try:
        p=subprocess.run(['docker','inspect','-f','{{.State.Running}}','openspeedtest'],capture_output=True,text=True,timeout=3)
        result['container']='running' if p.stdout.strip()=='true' else 'stopped'
    except Exception: pass
    try:
        a,b,c=os.getloadavg()
        result['load_1m']=round(a,2)
        # CPU load average is not a CPU percentage; label accordingly.
    except Exception: pass
    return result

PERIODS = {'live':(3600,'minute',60),'daily':(86400,'minute',60),
           'weekly':(7*86400,'minute',300),'monthly':(30*86400,'hour',3600),
           'yearly':(365*86400,'day',86400)}

def history(period):
    duration,res,width=PERIODS[period]
    cutoff=int(time.time())-duration
    c=sqlite3.connect(DB,timeout=10)
    if period=='weekly':
        # 5-minute buckets from minute-level summaries, preserving maxima.
        rows=c.execute('''SELECT (bucket/300)*300, sum(samples),sum(clients_sum),max(clients_max),
                         sum(tx_sum),max(tx_max),sum(rx_sum),max(rx_max)
                         FROM rollups WHERE resolution='minute' AND bucket>=?
                         GROUP BY (bucket/300)*300 ORDER BY 1''',(cutoff,)).fetchall()
    else:
        rows=c.execute('''SELECT bucket,samples,clients_sum,clients_max,tx_sum,tx_max,rx_sum,rx_max
                          FROM rollups WHERE resolution=? AND bucket>=? ORDER BY bucket''',(res,cutoff)).fetchall()
    c.close()
    return [{'time':r[0]*1000,'clients_avg':round(r[2]/r[1],2),'clients_max':r[3],
             'tx_avg':round(r[4]/r[1],2),'tx_max':round(r[5],2),
             'rx_avg':round(r[6]/r[1],2),'rx_max':round(r[7],2)} for r in rows if r[1]]

class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        parsed=urlsplit(self.path)
        try:
            if parsed.path=='/':
                data=(BASE/'index.html').read_bytes(); typ='text/html; charset=utf-8'
            elif parsed.path=='/api/live':
                with lock: info=dict(latest)
                info['health']=health()
                data=json.dumps(info).encode();typ='application/json'
            elif parsed.path=='/api/history':
                period=parse_qs(parsed.query).get('period',['live'])[0]
                if period not in PERIODS: self.send_error(400,'Invalid period');return
                data=json.dumps(history(period)).encode();typ='application/json'
            else: self.send_error(404);return
            self.send_response(200)
            self.send_header('Content-Type',typ)
            self.send_header('Cache-Control','no-store')
            self.send_header('Content-Length',str(len(data)))
            self.end_headers();self.wfile.write(data)
        except Exception as exc:
            self.send_error(500,str(exc)[:100])
    def log_message(self,*args): pass

if __name__=='__main__':
    BASE.mkdir(parents=True,exist_ok=True)
    c=connect();setup(c);c.close()
    threading.Thread(target=collect,daemon=True).start()
    http.server.ThreadingHTTPServer((BIND,PORT),Handler).serve_forever()
V2PY
cat > /tmp/index_v2.html <<'V2HTML'
<!doctype html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>OpenSpeedTest Monitor V2</title><style>
:root{color-scheme:dark;font-family:system-ui,Arial,sans-serif;background:#0d1524;color:#edf4ff}*{box-sizing:border-box}body{margin:0;padding:14px}main{max-width:1500px;margin:auto}header{display:flex;justify-content:space-between;align-items:center;gap:12px}h1{font-size:1.4rem;margin:0}h2{font-size:1.1rem;margin:0 0 10px}.muted{color:#b6c5d8;font-size:.82rem}.pill{padding:7px 12px;border-radius:20px;background:#163b32;color:#8ef3c4;font-size:.85rem}.metrics{display:grid;grid-template-columns:repeat(5,minmax(0,1fr));gap:9px;margin:12px 0}.card,.panel{background:#1a2940;border:1px solid #30425b;border-radius:12px;padding:12px;min-width:0}.label{color:#b6c5d8;font-size:.8rem}.number{font-size:clamp(1.2rem,2.4vw,2rem);font-weight:750;margin-top:5px}.charts{display:grid;grid-template-columns:1fr 1fr;gap:10px}.chart{width:100%;height:190px;display:block}.health{display:flex;gap:18px;flex-wrap:wrap;padding:9px 12px;margin-top:10px;background:#1a2940;border-radius:10px;font-size:.83rem}.good{color:#81edb2}.bad{color:#ffb0a8}.history{margin-top:28px}.history .charts{margin-bottom:18px}.history .chart{height:220px}.sub{font-size:.78rem;color:#b6c5d8;margin-top:4px}.legend{font-size:.78rem;color:#b6c5d8}button{border:1px solid #536b89;background:#233c5a;color:white;border-radius:8px;padding:7px 12px;cursor:pointer}button:focus-visible{outline:3px solid #93c5fd}@media(max-width:800px){.metrics{grid-template-columns:repeat(2,minmax(0,1fr))}.charts{grid-template-columns:1fr}.chart{height:170px}.health{gap:8px}body{padding:10px}}@media(prefers-color-scheme:light){:root{color-scheme:light;background:#eef3f9;color:#17283e}.card,.panel,.health{background:white;border-color:#cbd5e1}.label,.muted,.sub,.legend{color:#475569}button{color:#17283e;background:#e2e8f0}}
</style></head><body><main><header><div><h1>OpenSpeedTest Monitor <span class="muted">V2</span></h1><div class="muted">Headend1 · 10.102.0.2 · local only</div></div><span class="pill" id="status">Connecting</span></header><section class="metrics"><div class="card"><div class="label">Connected client IPs</div><div class="number" id="clients">...</div></div><div class="card"><div class="label">TCP connections</div><div class="number" id="connections">...</div></div><div class="card"><div class="label">Download TX</div><div class="number" id="tx">...</div><div class="sub">Mbps</div></div><div class="card"><div class="label">Upload RX</div><div class="number" id="rx">...</div><div class="sub">Mbps</div></div><div class="card"><div class="label">Link utilization</div><div class="number" id="util">...</div><div class="sub">Higher of TX / RX, 2.5 GbE</div></div></section><section class="charts"><div class="panel"><h2>Last 60 minutes · bandwidth</h2><canvas class="chart" id="livebw" aria-label="Live bandwidth history"></canvas><div class="legend">Blue TX · Green RX · Orange 2500 Mbps capacity</div></div><div class="panel"><h2>Last 60 minutes · concurrent clients</h2><canvas class="chart" id="liveclients" aria-label="Live connected client history"></canvas><div class="legend" id="livepeak">Peak connected IPs: ...</div></div></section><div class="health"><span>Container: <b id="container">...</b></span><span>Ethernet: <b id="ethernet">...</b></span><span>USB: <b id="usb">...</b></span><span>CPU load (1m): <b id="load">...</b></span><span>Last sample: <b id="updated">...</b></span></div><p class="muted">Connected IPs are a proxy for simultaneous tests, not confirmed test sessions. Throughput includes all traffic on the server NIC.</p><section class="history"><h2>Historical MRTG-style charts</h2><p class="muted">Average throughput lines with peak values in each interval. Data accumulates from installation; the yearly chart will fill over time.</p><div id="historical"></div></section></main><script>
const ranges=[['daily','Daily · 24 hours'],['weekly','Weekly · 7 days'],['monthly','Monthly · 30 days'],['yearly','Yearly · 365 days']];
const hist=document.getElementById('historical');for(const [id,label] of ranges){const section=document.createElement('section');section.innerHTML=`<h2>${label}</h2><div class="charts"><div class="panel"><div class="label">TX / RX bandwidth (Mbps)</div><canvas class="chart" id="${id}bw"></canvas><div class="sub" id="${id}bwpeak"></div></div><div class="panel"><div class="label">Concurrent client IPs</div><canvas class="chart" id="${id}clients"></canvas><div class="sub" id="${id}clientpeak"></div></div></div>`;hist.append(section)}
function draw(id,rows,kind){const canvas=document.getElementById(id),rect=canvas.getBoundingClientRect(),ratio=window.devicePixelRatio||1;canvas.width=Math.max(300,Math.round(rect.width*ratio));canvas.height=Math.round(rect.height*ratio);const c=canvas.getContext('2d');c.scale(ratio,ratio);const w=canvas.width/ratio,h=canvas.height/ratio;const left=48,right=12,top=16,bottom=28;const plotW=w-left-right,plotH=h-top-bottom;const values=kind==='bw'?rows.flatMap(r=>[r.tx_avg,r.rx_avg]):rows.map(r=>r.clients_avg);const max=kind==='bw'?Math.max(2500,...values,1):Math.max(1,...rows.map(r=>r.clients_max));const text=getComputedStyle(document.body).color;c.font='11px system-ui';c.fillStyle=text;c.strokeStyle='#526781';c.lineWidth=1;for(let i=0;i<=4;i++){const y=top+plotH*i/4;c.globalAlpha=.4;c.beginPath();c.moveTo(left,y);c.lineTo(w-right,y);c.stroke();c.globalAlpha=1;c.fillText(String(Math.round(max*(1-i/4))),3,y+4)}if(!rows.length){c.fillText('Collecting history...',left+20,top+plotH/2);return}const minT=rows[0].time,maxT=rows[rows.length-1].time;function x(r){return left+(maxT===minT?.5:(r.time-minT)/(maxT-minT))*plotW}function y(v){return top+plotH-Math.max(0,v)/max*plotH}function line(key,color){c.strokeStyle=color;c.lineWidth=2;c.beginPath();rows.forEach((r,i)=>{if(i)c.lineTo(x(r),y(r[key]));else c.moveTo(x(r),y(r[key]))});c.stroke()}if(kind==='bw'){line('tx_avg','#60a5fa');line('rx_avg','#4ade80');c.strokeStyle='#fb923c';c.setLineDash([5,5]);c.beginPath();c.moveTo(left,y(2500));c.lineTo(w-right,y(2500));c.stroke();c.setLineDash([])}else line('clients_avg','#fbbf24');c.fillStyle=text;c.fillText(new Date(minT).toLocaleDateString(),left,h-5);c.textAlign='right';c.fillText(new Date(maxT).toLocaleDateString(),w-right,h-5);c.textAlign='left'}
async function fetchHistory(period){const response=await fetch('/api/history?period='+period,{cache:'no-store'});if(!response.ok)throw Error('History HTTP '+response.status);return response.json()}
async function updateLive(){try{const response=await fetch('/api/live',{cache:'no-store'});if(!response.ok)throw Error('Live HTTP '+response.status);const s=await response.json();for(const [id,val] of Object.entries({clients:s.clients,connections:s.connections,tx:s.tx_mbps,rx:s.rx_mbps,util:(Math.max(s.tx_mbps,s.rx_mbps)/2500*100).toFixed(1)+'%',container:s.health.container,ethernet:(s.health.ethernet_mbps??'?')+' Mbps',usb:(s.health.usb_mbps??'?')+'M',load:s.health.load_1m??'?',updated:s.updated?new Date(s.updated).toLocaleTimeString():'...'}))document.getElementById(id).textContent=val;const status=document.getElementById('status');status.textContent=s.error?'Collector error':s.updated?'Recording':'Starting';status.className='pill '+(s.error?'bad':'good');const rows=await fetchHistory('live');draw('livebw',rows,'bw');draw('liveclients',rows,'clients');document.getElementById('livepeak').textContent='Peak connected IPs: '+Math.max(0,...rows.map(r=>r.clients_max))}catch(e){document.getElementById('status').textContent=e.message}}
async function updateHistory(){for(const [period] of ranges){try{const rows=await fetchHistory(period);draw(period+'bw',rows,'bw');draw(period+'clients',rows,'clients');document.getElementById(period+'bwpeak').textContent='Peak TX '+Math.max(0,...rows.map(r=>r.tx_max)).toFixed(1)+' Mbps · Peak RX '+Math.max(0,...rows.map(r=>r.rx_max)).toFixed(1)+' Mbps';document.getElementById(period+'clientpeak').textContent='Peak connected IPs: '+Math.max(0,...rows.map(r=>r.clients_max))}catch(e){document.getElementById(period+'bwpeak').textContent='Unavailable: '+e.message}}}
updateLive();updateHistory();setInterval(updateLive,3000);setInterval(updateHistory,60000);window.addEventListener('resize',()=>{updateLive();updateHistory()});
</script></body></html>

V2HTML
cd "$DIR"
cp -a monitor.py "monitor.py.backup.$(date +%Y%m%d%H%M%S)" 2>/dev/null || true
cp -a index.html "index.html.backup.$(date +%Y%m%d%H%M%S)" 2>/dev/null || true
systemctl stop speedtest-monitor
cp -a monitor.db "monitor.db.backup.$(date +%Y%m%d%H%M%S)"
cp /tmp/monitor_v2.py "$DIR/monitor.py"
cp /tmp/index_v2.html "$DIR/index.html"
python3 -m py_compile "$DIR/monitor.py"
systemctl start speedtest-monitor
systemctl --no-pager status speedtest-monitor | head -n 12
echo 'Open http://10.102.0.2:3100'
