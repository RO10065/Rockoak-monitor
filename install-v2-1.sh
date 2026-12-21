#!/usr/bin/env bash
set -euo pipefail
DIR=/opt/speedtest-monitor
if [ "$(id -u)" -ne 0 ]; then echo 'Run with sudo'; exit 1; fi
if [ ! -f "$DIR/index.html" ]; then echo 'Version 2 dashboard missing'; exit 1; fi
cp -a "$DIR/index.html" "$DIR/index.html.backup.$(date +%Y%m%d%H%M%S)"
python3 - <<'PY'
from pathlib import Path
p=Path('/opt/speedtest-monitor/index.html')
s=p.read_text()
start=s.find('function draw(id,rows,kind){')
end=s.find('\nasync function fetchHistory',start)
if start<0 or end<0: raise SystemExit('Expected V2 chart code not found. No changes made.')
new='''function draw(id,rows,kind){
 const canvas=document.getElementById(id),rect=canvas.getBoundingClientRect(),ratio=window.devicePixelRatio||1;
 const w=Math.max(300,rect.width),h=Math.max(120,rect.height);
 canvas.width=Math.round(w*ratio);canvas.height=Math.round(h*ratio);
 const c=canvas.getContext('2d');c.scale(ratio,ratio);
 const left=52,right=12,top=16,bottom=28,plotW=w-left-right,plotH=h-top-bottom;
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
 if(!rows.length){c.fillText('Collecting history...',left+20,top+plotH/2);return}
 const minT=rows[0].time,maxT=rows[rows.length-1].time;
 const x=r=>left+(maxT===minT?.5:(r.time-minT)/(maxT-minT))*plotW;
 const y=v=>top+plotH-Math.max(0,v)/max*plotH;
 function line(key,color,dashed){
  c.strokeStyle=color;c.lineWidth=dashed?1.7:2.2;c.setLineDash(dashed?[6,4]:[]);
  c.beginPath();rows.forEach((r,i)=>{if(i)c.lineTo(x(r),y(r[key]));else c.moveTo(x(r),y(r[key]))});c.stroke();c.setLineDash([]);
 }
 if(kind==='bw'){
  line('tx_avg','#60a5fa',false);line('tx_max','#60a5fa',true);
  line('rx_avg','#4ade80',false);line('rx_max','#4ade80',true);
  if(max>=2500){c.strokeStyle='#fb923c';c.setLineDash([4,5]);c.beginPath();c.moveTo(left,y(2500));c.lineTo(w-right,y(2500));c.stroke();c.setLineDash([])}
 }else line('clients_max','#fbbf24',false);
 c.fillStyle=text;c.fillText(new Date(minT).toLocaleString(undefined,{month:'numeric',day:'numeric',hour:'numeric',minute:'2-digit'}),left,h-5);
 c.textAlign='right';c.fillText(new Date(maxT).toLocaleString(undefined,{month:'numeric',day:'numeric',hour:'numeric',minute:'2-digit'}),w-right,h-5);c.textAlign='left';
}'''
s=s[:start]+new+s[end:]
s=s.replace('OpenSpeedTest Monitor <span class="muted">V2</span>','OpenSpeedTest Monitor <span class="muted">V2.1</span>')
s=s.replace('<title>OpenSpeedTest Monitor V2</title>','<title>OpenSpeedTest Monitor V2.1</title>')
s=s.replace('Blue TX · Green RX · Orange 2500 Mbps capacity','Blue TX / Green RX: solid average, dashed peak · Orange 2500 Mbps capacity when visible')
s=s.replace('Average throughput lines with peak values in each interval. Data accumulates from installation; the yearly chart will fill over time.','Solid lines are averages; dashed lines are interval peaks. Client graphs show maximum concurrent IPs.')
p.write_text(s)
PY
echo 'Version 2.1 dashboard installed. Refresh http://10.102.0.2:3100 with Ctrl+F5.'
