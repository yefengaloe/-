import { exec, moduleInfo, toast } from './kernelsu.js';
const $=id=>document.getElementById(id);
let busy=false,moduleDir='';
const groups=[
{title:'GPU',icon:'◈',items:[['gpu_pwrlevel','KGSL 最大性能等级','0'],['gpu_maxfreq','GPU 频率上限','900 MHz'],['gpu_idle','GPU 空闲计时器','60']]},
{title:'CPU',icon:'⌁',items:[['uclamp_min','Top-app uclamp.min','10'],['uclamp_latency','Top-app latency_sensitive','1'],['cpu7_max','CPU7 频率上限','2995 MHz'],['thermal_cpu7','温控 CPU7 target','2995 MHz']]},
{title:'DDR / LLCC',icon:'▦',items:[['ddr_max','DDR BWMON 上限','硬件最高 OPP'],['llcc_max','LLCC BWMON 上限','硬件最高 OPP']]},
{title:'VM',icon:'◫',items:[['swappiness','Swappiness','80'],['page_cluster','Page cluster','0']]},
{title:'图形与系统属性',icon:'◇',items:[['hwui_renderer','HWUI Renderer','SkiaGL'],['renderengine','SurfaceFlinger RenderEngine','SkiaVK'],['blobcache','EGL Blob Cache 多文件','true'],['blobcache_limit','EGL Blob Cache 上限','128 MiB'],['swappiness_start','启动阶段 Swappiness 属性','80'],['swappiness_launcher','Launcher Swappiness 属性','80']]}
];
const labels={};groups.forEach(g=>g.items.forEach(i=>labels[i[0]]=i[1]));
function render(){
 let html='';
 groups.forEach(g=>{html+='<section class="group"><div class="group-head"><span class="group-icon">'+g.icon+'</span><h2>'+g.title+'</h2></div><div class="items">';
 g.items.forEach(i=>{html+='<article class="item"><div class="item-copy"><div class="item-name">'+i[1]+'</div><div class="item-meta">目标值：'+i[2]+'<span class="actual" id="actual-'+i[0]+'">读取中</span></div></div><label class="switch"><input type="checkbox" id="sw-'+i[0]+'" data-key="'+i[0]+'"><span></span></label></article>';});
 html+='</div></section>';});
 $('groups').innerHTML=html;
 document.querySelectorAll('.switch input').forEach(el=>el.addEventListener('change',()=>toggle(el.dataset.key,el.checked)));
}
async function command(args){if(!moduleDir)throw new Error('无法读取模块目录');const r=await exec('/system/bin/sh '+moduleDir+'/tune_ctl.sh '+args);if(r.errno!==0)throw new Error((r.stderr||r.stdout||'执行失败').trim());return r.stdout.trim();}
async function refresh(){
 try{
  const out=await command('status');
  if(out==='INIT_REQUIRED'){
   $('master').disabled=true;
   document.querySelectorAll('.switch input').forEach(x=>{x.disabled=true;});
   $('master').checked=false;$('master').indeterminate=false;
   $('master-state').textContent='等待首次启动初始化';
   $('apply-state').textContent='请先重启设备，完成原值快照后再操作';
   return;
  }
  let on=0,total=0,matched=0;$('master').disabled=busy;
  out.split('\n').forEach(line=>{
   const p=line.split('|');
   if(p[0]==='SUMMARY'){on=+p[1];total=+p[2];return;}
   if(p.length<5)return;
   const key=p[0],enabled=p[1],available=p[2],actual=p[3],target=p[4],sw=$('sw-'+key),meta=$('actual-'+key);
   if(enabled==='1'&&available==='1'&&actual===target)matched++;
   if(sw){sw.checked=enabled==='1';sw.dataset.unavailable=available!=='1'?'1':'0';sw.disabled=busy||sw.dataset.unavailable==='1';}
   if(meta)meta.textContent='当前：'+actual+(available!=='1'?' · 不可用':(enabled==='1'&&actual!==target?' · 未匹配目标':''));
  });
  $('master').checked=on===total;$('master').indeterminate=on>0&&on<total;
  $('master-state').textContent=on+'/'+total+' 项开关启用 · '+matched+' 项目标匹配';$('apply-state').textContent='状态已从设备读取';
 }catch(e){$('apply-state').textContent=e.message;toast(e.message);}
}
function setBusy(v){$('master').disabled=v;document.querySelectorAll('.switch input').forEach(x=>{x.disabled=v||x.dataset.unavailable==='1';});}
async function toggle(key,on){if(busy)return;busy=true;setBusy(true);try{await command('toggle '+key+' '+(on?1:0));$('apply-state').textContent='设置已写入并完成回读';}catch(e){toast((labels[key]||key)+'：'+e.message);}await refresh();busy=false;setBusy(false);}
async function all(on){if(busy)return;busy=true;setBusy(true);try{await command('all '+(on?1:0));$('apply-state').textContent=on?'已请求启用全部项目':'已请求恢复全部原值';}catch(e){toast(e.message);}await refresh();busy=false;setBusy(false);}
async function detect(){$('detect-output').textContent='正在读取当前渲染状态…';$('detect-panel').classList.add('open');try{$('detect-output').textContent=await command('detect');}catch(e){$('detect-output').textContent=e.message;}}
async function init(){render();try{const info=JSON.parse(moduleInfo());moduleDir=info.moduleDir;$('module-version').textContent=info.version||'v6.4.0';$('master').addEventListener('change',()=>all($('master').checked));$('detect').addEventListener('click',detect);$('refresh').addEventListener('click',refresh);await refresh();}catch(e){$('apply-state').textContent='KernelSU WebUI API 不可用：'+e.message;}}
init();
