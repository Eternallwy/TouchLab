#!/usr/bin/env python3
"""Compare TouchLab SurfaceFlinger samples during a Mac test bar, offline only.

python3 tools/android/frame_report.py trial5 trial7 --label '旧版' --label '新版' --html report.html
"""
from argparse import ArgumentParser
from bisect import bisect_left
from itertools import pairwise
from html import escape
from pathlib import Path
from statistics import median
import json
import math

NS = 1_000_000_000


def quantiles(numbers):
    values = sorted(numbers)
    return [values[math.ceil(len(values)*q)-1] for q in (.5, .95, .99, 1)]


def summarize(folder, label):
    if not folder.is_dir():
        raise ValueError(f'找不到目录 {folder}')
    lines = (folder/'active/autobar.log').read_text().strip().splitlines()
    if not lines or not lines[0].startswith('draw ') or not lines[-1].startswith('end '):
        raise ValueError(f'{folder.name} 缺少完整的测试条起止时间')
    start, end = (float(row.split()[1]) for row in (lines[0], lines[-1]))
    if not 0 < end-start < 3600:
        raise ValueError('测试条时间范围异常')
    # Like motionstats.py, only use a poll when the previous poll also
    # began inside the animation. This discards the buffered leading frames.
    files = sorted(folder.glob('present-*.txt'))
    if not files:
        raise ValueError(f'{folder.name} 没有视频图层时间戳文件')
    samples = [json.loads(line) for line in files[-1].read_text().splitlines()
               if line.rstrip().endswith('}')]
    batches = [q for p,q in pairwise(samples) if p['begin'] >= start and q['end'] <= end]
    if len(batches) < 2:
        raise ValueError(f'{folder.name} 有效采样批次不足')
    rows = sorted({p:(p,r) for b in batches for d,p,r in b['values']
                   if 0 < r <= p < 2**63-1}.values())
    if len(rows) < 2:
        raise ValueError(f'{folder.name} 有效视频帧不足')
    first = rows[0][0]
    duration = rows[-1][0]-first
    if duration > (end-start+2)*NS:
        raise ValueError(f'{folder.name} 呈现时间戳跨度异常')
    relative = [p-first for p,_ in rows]
    # Keep presentation and ready clocks on the same Android device.
    # Never subtract a Mac monotonic timestamp from a Redmi timestamp.
    gaps = [((p-first)/NS, (p-prev)/1e6, (dr-old)/1e6, (p-dr)/1e6)
            for (prev,old),(p,dr) in pairwise(rows)]
    cadence = [g[1] for g in gaps]
    arrival = [g[2] for g in gaps]
    # Time from video-layer readiness to presentation is per frame, so
    # include the first sample even though it has no preceding interval.
    display = [(p-r)/1e6 for p,r in rows]
    hist = [0]*7
    for gap in cadence:
        bucket = (0 if gap < 10 else 1 if gap < 15 else 2 if gap <= 18
                  else 3 if gap <= 33.4 else 4 if gap <= 50 else 5 if gap <= 100 else 6)
        hist[bucket] += 1
    bins = []
    for second in range(duration//NS):
        lo = bisect_left(relative, second*NS)
        hi = bisect_left(relative, (second+1)*NS)
        # Gap belongs to the second in which the later frame appears.
        in_window = gaps[max(0,lo-1):max(0,hi-1)]
        worst = max(in_window, key=lambda g:g[1], default=None)
        bins.append([hi-lo, worst, sum(15 <= g[1] <= 18 for g in in_window), len(in_window)])
    largest = max(gaps,key=lambda g:g[1])
    per = [b[0] for b in bins]
    poll = max(y['begin']-x['begin'] for x,y in pairwise(batches))
    warnings = []
    if poll > 1.6 or any(len(rec['values'])>=120 for rec in batches):
        warnings.append('采样间隔较长或接近系统历史记录容量，可能漏帧。')
    if end-start < 40:
        warnings.append('测试条提前结束，请结合有效时长比较。')
    if duration/NS < end-start-3:
        warnings.append('采样未覆盖大部分测试时段，请核对视频图层。')
    return dict(name=label or ('旧版基线' if folder.name=='baseline' else folder.name),
                total=end-start, span=duration/NS, n=len(rows), fps=len(gaps)*NS/duration,
                p=quantiles(cadence), r=quantiles(arrival), d=quantiles(display),
                full=sum(n>=60 for n in per), exact=per.count(60),
                regular=100*hist[2]/len(gaps), over50=hist[5]+hist[6],
                counts=hist, worst=largest, poll=poll, bins=bins, warnings=warnings,
                per=[min(per),median(per),max(per)] if per else [],
                long=sum(v>100 for v in cadence), rxlong=sum(v>100 for v in arrival))


def show(m):
    print(f"{m['name']}  测试条 {m['total']:.2f} s · 有效 {m['span']:.3f} s · {m['n']} 帧 · "
          f"平均 {m['fps']:.2f} fps · 最长轮询间隔 {m['poll']:.3f} s")
    if m['per']:
        print(f"  {len(m['bins'])} 个完整秒，最低 / 中位 / 最高帧数", *m['per'])
        print(f"  达到 60 帧以上（含） {m['full']} 秒，恰好 60 帧 {m['exact']} 秒")
    print(f"  15–18 ms 占 {m['regular']:.2f}% · 极短 <10 ms {m['counts'][0]} 次 · >50 ms {m['over50']} 次")
    for title,values in [('呈现间隔',m['p']),('画面就绪时间戳间隔',m['r']),('就绪到呈现',m['d'])]:
        print(f'  {title} P50 / P95 / P99 / 最大 (ms)', *(f'{n:.3f}' for n in values))
    t,g,r,d=m['worst']
    print(f"  >100 ms 呈现 {m['long']} 次，就绪 {m['rxlong']} 次。最长呈现间隔 "
          f"{t-g/1000:.3f}–{t:.3f} s，就绪间隔 {r:.2f} ms，后帧就绪到呈现 {d:.2f} ms")
    for w in m['warnings']:
        print('  提示', w)


PAGE = """<!doctype html>
<html lang="zh-CN"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Redmi 实测 · 触界画面流畅度</title>
<style>
*{box-sizing:border-box}body{margin:0;background:#f3f6f6;color:#152c32;font:15px/1.55 -apple-system,BlinkMacSystemFont,"PingFang SC","Microsoft YaHei",sans-serif;font-variant-numeric:tabular-nums}
main{max-width:1140px;margin:auto;padding:38px 32px 52px}h1,h2,p{margin:0}
h1{font-size:clamp(26px,4vw,36px);line-height:1.3;letter-spacing:-.03em;margin:5px 0 8px}h2{font-size:19px;line-height:1.4;letter-spacing:-.02em}
small,.small,footer{font-size:13px;line-height:1.6;color:#52686e}
.brand{font-weight:700;font-size:13px;color:#056959;letter-spacing:.09em}button{font:inherit;cursor:pointer;color:inherit}
button:focus-visible,input:focus-visible,svg:focus-visible{outline:3px solid #3871b6;outline-offset:3px}
#runs{display:grid;grid-template-columns:repeat(auto-fit,minmax(min(285px,100%),1fr));gap:12px;margin:22px 0 16px}
.run,.box{background:white;border:1px solid #dbe6e6;border-radius:15px}
.run{text-align:left;padding:15px 18px;min-width:0}
.run[aria-pressed=true]{border-color:var(--accent);box-shadow:0 0 0 1px var(--accent)}
.run:hover,.action:hover{background:#f9fbfb}
.rname,.legend,.head,.slider,.chartLabel{display:flex;gap:10px;align-items:center}
.rname{font-weight:700;color:var(--accent);overflow-wrap:anywhere}
.dot{border-radius:50%;display:inline-block;width:10px;height:10px;background:var(--accent);flex:none}
.metrics{display:grid;grid-template-columns:repeat(3,1fr);margin:12px 0;gap:6px}
.metrics b{font-size:24px;font-weight:650;line-height:1.1}b span{font-size:12px}
.metrics small{display:block;white-space:nowrap;font-size:12px}
.box{padding:22px;margin-bottom:16px;min-width:0}.head,.chartLabel{justify-content:space-between;flex-wrap:wrap}
.legend{flex-wrap:wrap;font-size:13px;margin:15px 0 4px;gap:6px 20px}
.legend span{display:inline-flex;gap:6px;align-items:center;overflow-wrap:anywhere;min-width:0}
.action{background:#f4f8f8;font-size:13px;border:1px solid #d4dfdf;border-radius:9px;padding:6px 11px;font-weight:550}
svg{width:100%;height:210px;display:block;cursor:crosshair;touch-action:pan-y}
.slider{margin:2px 0 12px}.slider input{margin:0;min-width:0;flex:auto;accent-color:var(--accent)}
.slider label{min-width:80px;font-size:13px}
#focus{padding:13px 15px;background:#f2f6f7;border-radius:10px;overflow-wrap:anywhere}
#focus strong{font-size:16px}#focus p{margin-top:3px}
.grid{display:grid;grid-template-columns:1.2fr 1fr;gap:16px}
#dist{margin-top:14px}.bin{display:grid;grid-template-columns:104px minmax(16px,1fr) 54px 57px;align-items:center;gap:8px;font-size:13px;margin-top:11px}
.bin>span:nth-last-child(-n+2){text-align:right}
.track{height:10px;border-radius:3px;background:#ecf0f2;overflow:hidden}.track i{display:block;height:100%;background:var(--accent)}
dl{margin:10px 0 0}dl div{display:flex;flex-wrap:wrap;justify-content:space-between;gap:3px 8px;margin-top:6px;font-size:14px}dt{color:#465d64}dd{margin:0;font-weight:600}
.foot{margin-top:10px}footer p+p{margin-top:6px}#warn{color:#98471d}
@media(max-width:760px){main{padding:23px 14px 32px}.grid{display:block}.box,.run{padding:15px}.box{margin-bottom:12px}#runs{gap:10px;margin:17px 0 12px}.metrics{margin:10px 0}.metrics b{font-size:22px}.bin{grid-template-columns:90px minmax(12px,1fr) 43px 53px;gap:6px}.legend{gap:5px 12px}svg{height:185px}}
#runs{grid-template-columns:repeat(2,minmax(0,1fr))}
#summary{margin:17px 0 0;padding:14px 18px;background:#dff1eb;border-left:4px solid #07735a;border-radius:0 10px 10px 0;font-size:15px;line-height:1.65}
#summary:empty{display:none}
.bin{grid-template-columns:119px minmax(0,1fr) 44px 60px}
.bin.good{font-weight:650;color:#00654b}
.bin.good .track i{background:#007d5e}
.bin.slow .track i{background:#b74d22}
.bin.short .track i{background:#8594aa}
.actions{display:flex;gap:8px;flex-wrap:wrap}
.action:disabled{cursor:auto;opacity:.5}
.metrics b{font-size:23px}
.metrics .good b{color:#00654b}
.meta{border-top:1px solid #e7eeed;padding-top:7px;display:flex;justify-content:space-between;gap:2px 8px;flex-wrap:wrap}
@media(max-width:720px){#runs{grid-template-columns:1fr}.run{padding:11px 14px}.metrics{margin:7px 0 9px}.metrics b{font-size:20px}.metrics small{font-size:11px}.meta{font-size:12px}#summary{padding:12px 14px;font-size:14px}.bin{grid-template-columns:103px minmax(0,1fr) 37px 51px;gap:5px;font-size:12px}.actions button{font-size:12px;padding:6px 8px}}
@media(max-width:360px){.metrics b{font-size:18px}.run{padding:10px}.metrics small{font-size:10px}.metrics{gap:3px}.action{white-space:normal}}
</style></head><body><main>
<header><p class="brand">触界　 /　 REDMI 实机测量</p><h1>画面流畅度对比</h1>
<p class="small">__DETAIL__</p>
<p id="summary"></p></header>
<nav id="runs" aria-label="选择测量轮次"></nav>
<section class="box">
<div class="head"><h2>每秒实际呈现的帧数</h2><div class="actions"><button class="action" id="sixty">查看满 60 帧的一秒</button><button class="action" id="jump">定位最长间隔</button></div></div>
<p class="small">选上方轮次查看详情。点击折线图或拖动滑块，查看同一秒的表现。</p>
<div class="legend" id="legend"></div>
<svg id="chart" role="img" aria-label="各轮逐秒帧数对比折线图，虚线为每秒 60 帧目标"></svg>
<div class="slider"><label for="sec" id="secText">第 1 秒</label><input id="sec" type="range" min="0" step="1" value="0"></div>
<div id="focus" aria-live="polite"></div>
</section>
<div class="grid">
<section class="box"><h2>相邻帧的呈现间隔</h2><p id="subtitle" class="small"></p><div id="dist"></div>
<p class="small foot">本图将 15 至 18 毫秒（含两端）作为接近 60 帧均匀呈现的参考范围。间隔很短后再停顿，即使一秒内帧数足够，动作仍可能显得忽快忽慢。</p></section>
<section class="box"><h2>本轮统计</h2><dl id="stats"></dl><p class="small foot" id="warn"></p></section>
</div>
<footer>
<p>以 Redmi 视频图层实际呈现时间为准。只取测试条运行期间完整覆盖的采样批次，移除重复或无效时间戳。平均帧率等于相邻间隔数除以首尾有效帧的时间差。</p>
<p>各轮从首帧独立对齐，折线只显示完整秒。每秒呈现至少 60 帧即计入达标秒数。间隔按后一帧呈现的秒数归类，图外的末尾不足一秒仍参与全轮统计。P95 表示至少 95% 的间隔不超过该值。</p>
<p>就绪到呈现按每一帧的视频图层就绪与实际呈现时间之差统计，不含网络传输、Mac 处理或视频解码，无法表示从触摸到画面变化的总耗时。不同轮次的无线负载可能变化，连续移动测试条也不能代替实际拖动。</p>
</footer>
</main>
<script>
const runs=__RECORDS__, $=id=>document.getElementById(id), escape=s=>String(s).replaceAll('&','&amp;').replaceAll('<','&lt;').replaceAll('>','&gt;');
const colors=['#355fb1','#007866','#a84c1c','#8548a7','#23657f','#a33158'];
const fmt=(n,d=1)=>n.toFixed(d),col=i=>colors[i%colors.length],dot=i=>'<i class="dot" style="--accent:'+col(i)+'"></i>';
const largest=Math.max(1,...runs.map(x=>x.bins.length));
const levels=runs.flatMap(x=>x.bins.map(y=>y[0])),yMax=Math.max(65,5*Math.ceil((Math.max(...levels)+2)/5)),yMin=Math.max(0,5*Math.floor((Math.min(...levels,55)-2)/5));
const version=runs[runs.length-1].name.split(' · ')[0];
const latest=runs.filter(m=>m.name.split(' · ')[0]===version);
if(latest.length===2){
 const total=f=>latest.reduce((a,m)=>a+f(m),0),intervals=total(m=>m.n-1);
 $('summary').innerHTML=escape(version)+' 两轮合计平均 <b>'+fmt(intervals/total(m=>m.span))+' fps</b>。在 '+total(m=>m.bins.length)+' 个完整秒里，<b>'+total(m=>m.full)+' 秒</b>达到或超过 60 帧。均匀的 60 帧应每隔约 16.7 毫秒更新一次，实测有 <b>'+fmt(100*total(m=>m.counts[2])/intervals)+'%</b> 的间隔落在 15–18 毫秒，另有 <b>'+total(m=>m.over50)+' 次</b>超过 50 毫秒。';
}
let idx=runs.length-1,s=0,C=$('chart'),xAt;
$('runs').innerHTML=runs.map((m,i)=>'<button class="run" style="--accent:'+col(i)+'"><div class="rname">'+dot(i)+escape(m.name)+'</div><div class="metrics">'+
 [[fmt(m.fps),' fps','平均帧率'],[fmt(m.regular),'%','间隔 15–18 ms'],[m.full+'/'+m.bins.length,' 秒','至少 60 帧']].map(([v,u,c],j)=>'<div class="'+(j===1?'good':'')+'"><b>'+v+'<span>'+u+'</span></b><small>'+c+'</small></div>').join('')+
 '</div><div class="small meta"><span>超过 50 ms <b>'+m.over50+' 次</b></span><span>间隔 P95 '+fmt(m.p[1])+' ms</span><span>最长 '+fmt(m.p[3])+' ms</span></div>'+
 '<div class="small meta"><span>图层就绪到呈现</span><span>中位 '+fmt(m.d[0])+' ms · P95 '+fmt(m.d[1])+' ms</span></div></button>').join('');
$('legend').innerHTML=runs.map((m,i)=>'<span>'+dot(i)+escape(m.name)+'</span>').join('')+'<span>┄ 目标 60</span>';
function draw(){
 const w=C.clientWidth,h=C.clientHeight,pad=30,last=w-15,base=h-26,dx=(last-pad)/largest,
 x=k=>pad+(k+.5)*dx, y=v=>base-(v-yMin)*(base-8)/(yMax-yMin);
 xAt=px=>Math.max(0,Math.min(largest-1,Math.floor((px-pad)/dx)));
 let out='';
 for(let n=yMin;n<=yMax;n+=yMax-yMin>35?10:5){
  out+='<path d="M'+pad+' '+y(n)+' H'+last+'" stroke="'+(n===60?'#72868b':'#e3ebeb')+'" '+(n===60?'stroke-dasharray="4 4"':'')+'/>';
  out+='<text x="21" y="'+(y(n)+4)+'" font-size="11" fill="#5a7075" text-anchor="end">'+n+'</text>';
 }
 const tick=Math.max(1,Math.ceil(largest/Math.max(2,Math.floor((last-pad)/55))));
 for(let k=0;k<largest;k++)if(k===0||(k+1)%tick===0&&k>=tick/2)
   out+='<text x="'+x(k)+'" y="'+(base+18)+'" font-size="11" text-anchor="middle" fill="#51696f">'+(k+1)+'s</text>';
 if(s<largest)out+='<path d="M'+x(s)+' 5 V'+base+'" stroke="#8e9fa1" stroke-dasharray="3 2"/>';
 for(let i of [...runs.keys()].sort((a,b)=>(a===idx)-(b===idx))){
   const b=runs[i].bins;
   out+='<polyline points="'+b.map(([v],k)=>x(k)+','+y(v)).join(' ')+'" fill="none" stroke="'+col(i)+'" stroke-width="'+(i===idx?2.6:1.8)+'" opacity="'+(i===idx?1:.6)+'" stroke-linejoin="round"/>';
   if(b[s])out+='<circle cx="'+x(s)+'" cy="'+y(b[s][0])+'" r="'+(i===idx?4.5:3.4)+'" fill="'+col(i)+'" stroke="white" stroke-width="1.5"/>';
 }
 C.innerHTML=out;
}
function detail(second){
 const m=runs[idx],count=m.bins.length;
 s=Math.min(second,count);const tail=s===count,b=m.bins[s],g=tail?m.worst:b[1];
 $('sec').value=Math.max(0,Math.min(s,count-1));
 $('secText').textContent=tail?'末尾片段':'第 '+(s+1)+' 秒';
 let html='<strong>'+escape(m.name)+' · '+(tail?'末尾不足 1 秒':s+'–'+(s+1)+' 秒 · '+b[0]+' 帧')+'</strong>';
 if(!tail&&b[3])html+='<p>'+b[3]+' 个间隔中，'+b[2]+' 个接近 16.7 毫秒（15–18 毫秒）。</p>';
 if(g)html+='<p>最长间隔 <b>'+fmt(g[1])+' ms</b>，发生在 '+fmt(g[0]-g[1]/1000,3)+'–'+fmt(g[0],3)+' 秒。</p><p class="small">这两帧的就绪时间相隔 '+fmt(g[2])+' ms，后一帧就绪到呈现耗时 '+fmt(g[3])+' ms。</p>';
 else html+='<p>这一秒内没有可统计的相邻帧。</p>';
 if(!tail&&runs.length>1)html+='<p class="small">'+runs.map(a=>escape(a.name)+' '+(a.bins[s]?a.bins[s][0]+' 帧':'未覆盖')).join('　')+'</p>';
 $('focus').innerHTML=html;
 draw();
}
function select(index){
 idx=index;const m=runs[idx];
 document.documentElement.style.setProperty('--accent',col(idx));
 document.querySelectorAll('.run').forEach((b,j)=>b.setAttribute('aria-pressed',String(idx===j)));
 $('subtitle').textContent=m.name+' · '+(m.n-1)+' 个间隔';
 $('sec').max=Math.max(0,m.bins.length-1);$('sec').disabled=m.bins.length<2;
 $('sixty').disabled=m.full===0;
 $('dist').innerHTML=['极短 < 10 ms','10 至 < 15 ms','15–18 ms','> 18 至 33.4 ms','> 33.4 至 50 ms','> 50 至 100 ms','> 100 ms'].map((label,i)=>{
  const v=m.counts[i],p=100*v/(m.n-1);
  return '<div class="bin '+(i===2?'good':i>=5?'slow':i===0?'short':'')+'"><span>'+label+'</span><div class="track"><i style="width:'+p+'%;min-width:'+(v?2:0)+'px"></i></div><span>'+v+'</span><span>'+fmt(p,2)+'%</span></div>';
 }).join('');
 $('stats').innerHTML=[
 ['测试条运行时间',fmt(m.total,2)+' 秒'],
 ['有效覆盖时间',fmt(m.span,2)+' 秒'],
 ['至少 60 帧的完整秒',m.full+' / '+m.bins.length+' 秒'],
 ['恰好 60 帧的完整秒',m.exact+' / '+m.bins.length+' 秒'],
 ['逐秒帧数 · 低 / 中位 / 高',m.per.length?m.per.join(' / '):'不足一秒'],
 ['呈现间隔 · P50',fmt(m.p[0])+' ms'],
 ['呈现间隔 · P95',fmt(m.p[1])+' ms'],
 ['呈现间隔 · P99',fmt(m.p[2])+' ms'],
 ['间隔超过 50 ms',m.over50+' 次'],
 ['间隔超过 100 ms',m.long+' 次'],
 ['就绪到呈现 · 中位数',fmt(m.d[0])+' ms'],
 ['就绪到呈现 · P95',fmt(m.d[1])+' ms']].map(([k,v])=>'<div><dt>'+k+'</dt><dd>'+v+'</dd></div>').join('');
 $('warn').textContent=m.warnings.join(' ');
 detail(Math.floor(m.worst[0]));
}
document.querySelectorAll('.run').forEach((b,i)=>b.onclick=()=>select(i));
$('sec').oninput=e=>detail(Number(e.target.value));$('jump').onclick=()=>select(idx);
$('sixty').onclick=()=>{
 const choices=runs[idx].bins.map(([frames,gap],i)=>[frames,gap,i]).filter(([n,g])=>n>=60&&g);
 if(choices.length)detail(choices.sort((a,b)=>b[1][1]-a[1][1])[0][2]);
};
C.onclick=e=>detail(Math.min(xAt(e.clientX-C.getBoundingClientRect().left),Math.max(0,runs[idx].bins.length-1)));
window.addEventListener('resize',draw);
select(idx);
</script></body></html>"""


def main():
    parser=ArgumentParser(description='匹配 Mac 测试条和 Redmi 视频图层时间戳，输出可离线查看的对照图。')
    parser.add_argument('folders',nargs='+',type=Path,help='包含 active/autobar.log 和 present-*.txt 的目录')
    parser.add_argument('--label',action='append',help='逐个设置显示名称，顺序与输入目录相同')
    parser.add_argument('--detail',default='Mac 内屏运动测试条 · Redmi 视频图层实际呈现 · 目标 60 帧/秒',help='图表副标题')
    parser.add_argument('--html',type=Path,help='输出自包含的交互式 HTML')
    args=parser.parse_args()
    labels=args.label or [None]*len(args.folders)
    if len(args.folders)!=len(labels):
        parser.error('请为每个目录指定一个 --label 或全部省略')
    try:
        runs=[summarize(f,l) for f,l in zip(args.folders,labels)]
        for run in runs:
            show(run)
        if args.html:
            records=json.dumps(runs,ensure_ascii=False,separators=(',',':')).replace('<',r'\u003c')
            header, body = PAGE.split('__RECORDS__')
            page = header.replace('__DETAIL__',escape(args.detail)) + records + body
            args.html.write_text(page,encoding='utf-8')
            print('已输出',args.html)
    except (KeyError,ValueError,IndexError,OSError) as err:
        parser.error(str(err))


if __name__=='__main__':
    main()
