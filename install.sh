#!/usr/bin/env bash
set -euo pipefail
DIR=/opt/speedtest-monitor
NIC=enx00051b5187e0
IP=10.102.0.2
if [ "$(id -u)" -ne 0 ]; then echo 'Run with sudo'; exit 1; fi
if [ ! -e "/sys/class/net/$NIC" ]; then echo "Network interface $NIC not found"; exit 1; fi
if ! ip -4 addr show dev "$NIC" | grep -q "$IP/"; then echo "IP $IP not found on $NIC"; exit 1; fi
if ss -Hlt '( sport = :3100 )' | grep -q .; then echo 'Port 3100 already in use'; exit 1; fi
mkdir -p "$DIR"
cat > "$DIR/monitor.py" <<'PY'
import datetime
import http.server
import json
import sqlite3
import subprocess
import threading
import time
from urllib.parse import urlsplit

NIC = 'enx00051b5187e0'
DB = '/opt/speedtest-monitor/monitor.db'
state = {'clients': 0, 'connections': 0, 'tx_mbps': 0, 'rx_mbps': 0, 'updated': 'starting'}

def counter(direction):
    with open('/sys/class/net/' + NIC + '/statistics/' + direction + '_bytes') as f:
        return int(f.read())

def collect():
    db = sqlite3.connect(DB)
    db.execute('PRAGMA journal_mode=WAL')
    db.execute('CREATE TABLE IF NOT EXISTS samples(ts TEXT, clients INT, connections INT, tx REAL, rx REAL)')
    db.commit()
    old_rx, old_tx = counter('rx'), counter('tx')
    old_time = time.monotonic()
    cleanup = 0
    while True:
        time.sleep(1)
        now = time.monotonic()
        rx, tx = counter('rx'), counter('tx')
        p = subprocess.run(['ss', '-Htn', 'state', 'established', '( sport = :3000 or sport = :3001 )'], capture_output=True, text=True, timeout=5)
        if p.returncode:
            continue
        peers = set()
        connections = 0
        for line in p.stdout.splitlines():
            fields = line.split()
            if len(fields) >= 5:
                peers.add(fields[4].rsplit(':', 1)[0].strip('[]'))
                connections += 1
        elapsed = max(.001, now - old_time)
        row = (datetime.datetime.now(datetime.timezone.utc).isoformat(), len(peers), connections, round(max(0, tx-old_tx)*8/elapsed/1e6, 2), round(max(0, rx-old_rx)*8/elapsed/1e6, 2))
        db.execute('INSERT INTO samples VALUES (?,?,?,?,?)', row)
        db.commit()
        state.update(zip(('updated', 'clients', 'connections', 'tx_mbps', 'rx_mbps'), row))
        if now-cleanup > 3600:
            cutoff = (datetime.datetime.now(datetime.timezone.utc)-datetime.timedelta(days=7)).isoformat()
            db.execute('DELETE FROM samples WHERE ts < ?', (cutoff,))
            db.commit()
            cleanup = now
        old_rx, old_tx, old_time = rx, tx, now

PAGE = """<!doctype html><html lang="en"><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>OpenSpeedTest Monitor</title><style>body{background:#101827;color:white;font:16px system-ui;padding:20px}main{max-width:900px;margin:auto}.grid{display:grid;grid-template-columns:repeat(auto-fit,minmax(160px,1fr));gap:12px}.card{background:#233047;border-radius:12px;padding:20px}.value{font-size:32px;font-weight:bold}canvas{width:100%;height:260px;background:#233047}p{color:#bdcbdc}</style><main><h1>OpenSpeedTest Monitor</h1><p>Local monitoring, updated every 3 seconds</p><div class="grid"><div class="card">Connected client IPs<div class="value" id="clients">...</div></div><div class="card">TCP connections<div class="value" id="connections">...</div></div><div class="card">Server transmit Mbps<div class="value" id="tx_mbps">...</div></div><div class="card">Server receive Mbps<div class="value" id="rx_mbps">...</div></div></div><h2>Last 24 hours</h2><canvas id="chart" width="900" height="260"></canvas><p>Blue: server transmit. Green: server receive. Total interface traffic, not individual test results. Connected IPs are not confirmed active tests. Raw samples retained for seven days. Access restricted by your network, not by a login.</p><p id="updated" aria-live="polite"></p></main><script>async function tick(){try{let s=await(await fetch('/api/status')).json();for(let k of ['clients','connections','tx_mbps','rx_mbps'])document.getElementById(k).textContent=s[k];document.getElementById('updated').textContent='Last sample: '+s.updated;let rows=await(await fetch('/api/history')).json(),c=document.getElementById('chart'),x=c.getContext('2d');x.clearRect(0,0,900,260);if(!rows.length)return;let max=Math.max(100,...rows.map(r=>Math.max(r[2],r[3])));for(let [idx,color] of [[2,'#60a5fa'],[3,'#4ade80']]){x.beginPath();x.strokeStyle=color;x.lineWidth=2;rows.forEach((r,i)=>{let xx=rows.length===1?450:i*899/(rows.length-1),yy=240-r[idx]/max*220;if(i)x.lineTo(xx,yy);else x.moveTo(xx,yy)});x.stroke()}x.fillStyle='white';x.font='16px sans-serif';x.fillText(max.toFixed(0)+' Mbps',10,20)}catch(e){document.getElementById('updated').textContent='Error: '+e.message}}tick();setInterval(tick,3000)</script></html>"""

class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        path = urlsplit(self.path).path
        if path == '/api/status':
            data = json.dumps(state).encode()
            content_type = 'application/json'
        elif path == '/api/history':
            db = sqlite3.connect(DB)
            cutoff = (datetime.datetime.now(datetime.timezone.utc)-datetime.timedelta(hours=24)).isoformat()
            rows = db.execute("SELECT substr(ts,1,16), max(clients), round(avg(tx),1), round(avg(rx),1) FROM samples WHERE ts >= ? GROUP BY substr(ts,1,16) ORDER BY 1 DESC LIMIT 1440", (cutoff,)).fetchall()
            db.close()
            data = json.dumps(rows[::-1]).encode()
            content_type = 'application/json'
        elif path == '/':
            data = PAGE.encode()
            content_type = 'text/html; charset=utf-8'
        else:
            self.send_error(404)
            return
        self.send_response(200)
        self.send_header('Content-Type', content_type)
        self.send_header('Cache-Control', 'no-store')
        self.send_header('Content-Length', str(len(data)))
        self.end_headers()
        self.wfile.write(data)

if __name__ == '__main__':
    threading.Thread(target=collect, daemon=True).start()
    http.server.ThreadingHTTPServer(('10.102.0.2', 3100), Handler).serve_forever()
PY
python3 -m py_compile "$DIR/monitor.py"
cat > /etc/systemd/system/speedtest-monitor.service <<'UNIT'
[Unit]
Description=Private OpenSpeedTest connection and bandwidth monitor
After=network-online.target
Wants=network-online.target
[Service]
Type=simple
ExecStart=/usr/bin/python3 /opt/speedtest-monitor/monitor.py
Restart=on-failure
RestartSec=5
NoNewPrivileges=true
ProtectSystem=strict
ReadWritePaths=/opt/speedtest-monitor
[Install]
WantedBy=multi-user.target
UNIT
systemctl daemon-reload
systemctl enable --now speedtest-monitor.service
echo 'Dashboard: http://10.102.0.2:3100'
systemctl --no-pager --full status speedtest-monitor.service | head -n 12
