#!/usr/bin/env bash
set -euo pipefail
DIR=/opt/speedtest-monitor
if [ "$(id -u)" -ne 0 ]; then echo 'Run with sudo'; exit 1; fi
if [ ! -f "$DIR/index.html" ]; then echo 'Version 2 dashboard not found'; exit 1; fi
cp -a "$DIR/index.html" "$DIR/index.html.backup.$(date +%Y%m%d%H%M%S)"
python3 - <<'PY'
from pathlib import Path
p=Path('/opt/speedtest-monitor/index.html')
s=p.read_text()
a=s.find('function draw(id,rows,kind){')
b=s.find('\nasync function fetchHistory',a)
if a<0 or b<0:
    raise SystemExit('Expected V2.1 chart code not found; no changes made')
replacement=r'''function draw(id,rows,kind,period='live'){
 const canvas=document.getElementById(id),rect=canvas.getBoundingClientRect(),ratio=window.devicePixelRatio||1;
 const w=Math.max(300,rect.width),h=Math.max(120,rect.height);
 canvas.width=Math.round(w*ratio);canvas.height=Math.round(h*ratio);
 const c=canvas.getContext('2d');c.scale(ratio,ratio);
 const left=52,right=12,top=16,bottom=32,plotW=w-left-right,plotH=h-top-bottom;
 const periods={live:3600000,daily:86400000,weekly:604800000,monthly:2592000000,yearly:31536000000};
 const intervals={live:60000,daily:60000,weekly:300000,monthly:3600000,yearly:86400000};
 const duration=periods[period]||periods.live;
 const end=Date.now(),start=end-duration;
 const observed=kind==='bw'?Math.max(0,...rows.map(r=>Math.max(r.tx_max,r.rx_max))):Math.max(0,...rows.map(r=>r.clients_max));
 const max=kind==='bw'?Math.max(100,Math.ceil(observed*1.1/100)*100):Math.max(2,observed);
 const text=getComputedStyle(document.body).color;
 c.font='11px system-ui';c.fillStyle=text;c.strokeStyle='#526781';c.lineWidth=1;
 const steps=kind==='bw'?4:Math.min(5,max);
 for(let i=0;i<=steps;i++){
  const v=kind==='bw'?max*(steps-i)/steps:max-i;
  const yy=top+plotH*i/steps;
  c.globalAlpha=.4;c.beginPath();c.moveTo(left,yy);c.lineTo(w-right,yy);c.stroke();c.globalAlpha=1;
  c.fillText(String(Math.round(v)),4,yy+4);
 }
 const x=t=>left+Math.max(0,Math.min(1,(t-start)/duration))*plotW;
 const y=v=>top+plotH-Math.max(0,v)/max*plotH;
 const label=t=>{const d=new Date(t);if(period==='live'||period==='daily')return d.toLocaleTimeString(undefined,{hour:'numeric',minute:'2-digit'});if(period==='weekly')return d.toLocaleDateString(undefined,{weekday:'short',month:'numeric',day:'numeric'});if(period==='monthly')return d.toLocaleDateString(undefined,{month:'short',day:'numeric'});return d.toLocaleDateString(undefined,{month:'short',year:'2-digit'})};
 const ticks=period==='yearly'?4:period==='monthly'?5:period==='weekly'?7:4;
 for(let i=0;i<=ticks;i++){
  const t=start+duration*i/ticks,xx=x(t);
  c.strokeStyle='#526781';c.globalAlpha=.28;c.beginPath();c.moveTo(xx,top);c.lineTo(xx,top+plotH);c.stroke();c.globalAlpha=1;
  c.fillStyle=text;c.textAlign=i===0?'left':i===ticks?'right':'center';c.fillText(label(t),xx,h-7);
 }
 c.textAlign='left';
 if(!rows.length){c.fillText('No measurements yet',left+20,top+plotH/2);return}
 const visible=rows.filter(r=>r.time>=start-intervals[period]&&r.time<=end+intervals[period]);
 function line(key,color,dashed){
  c.strokeStyle=color;c.lineWidth=dashed?1.7:2.2;c.setLineDash(dashed?[6,4]:[]);c.beginPath();let last=null;
  visible.forEach(r=>{
   const t=Math.max(start,Math.min(end,r.time));
   if(last===null||r.time-last>intervals[period]*1.8)c.moveTo(x(t),y(r[key]));
   else c.lineTo(x(t),y(r[key]));
   last=r.time;
  });c.stroke();c.setLineDash([]);
 }
 if(kind==='bw'){
  line('tx_avg','#60a5fa',false);line('tx_max','#60a5fa',true);
  line('rx_avg','#4ade80',false);line('rx_max','#4ade80',true);
  if(max>=2500){c.strokeStyle='#fb923c';c.setLineDash([4,5]);c.beginPath();c.moveTo(left,y(2500));c.lineTo(w-right,y(2500));c.stroke();c.setLineDash([])}
 }else line('clients_max','#fbbf24',false);
}'''
s=s[:a]+replacement+s[b:]
s=s.replace("draw('livebw',rows,'bw');draw('liveclients',rows,'clients');", "draw('livebw',rows,'bw','live');draw('liveclients',rows,'clients','live');")
s=s.replace("draw(period+'bw',rows,'bw');draw(period+'clients',rows,'clients');", "draw(period+'bw',rows,'bw',period);draw(period+'clients',rows,'clients',period);")
s=s.replace('OpenSpeedTest Monitor <span class="muted">V2.1</span>','OpenSpeedTest Monitor <span class="muted">V2.2</span>')
s=s.replace('<title>OpenSpeedTest Monitor V2.1</title>','<title>OpenSpeedTest Monitor V2.2</title>')
p.write_text(s)
PY
printf 'Version 2.2 installed. Refresh http://10.102.0.2:3100 with Ctrl+F5.\n'
