// Fight a real wave in each vehicle with the simulator's own controllers: drive, aim,
// fire every weapon, get out, get back in, pause. Prints what each input did.
// Usage: node tools/xr_play.mjs <xrsim-repo> <Godot-user-dir> <out-dir> [jeep,heli,...]
// Launch scenes/xr_audit.tscn first, as for xr_tour.mjs.
import {readFileSync,writeFileSync,mkdirSync} from 'node:fs';
import {resolve,join} from 'node:path';
import {pathToFileURL} from 'node:url';
const [repo,user,out,which='jeep,boat,plane,biplane,heli,tank']=process.argv.slice(2);
if(!repo||!user||!out) throw Error('usage: xr_play.mjs <xrsim-repo> <godot-user-dir> <out-dir> [vehicles]');
const sim=await import(pathToFileURL(join(resolve(repo),'dist/backends/metaxrsimInput.js')));
mkdirSync(out,{recursive:true});
const sleep=ms=>new Promise(r=>setTimeout(r,ms));
const readOnce=()=>{try{return JSON.parse(readFileSync(join(user,'xr_audit.json'),'utf8'))}catch{return null}};
async function read(){for(let i=0;i<100;i++){const s=readOnce();if(s)return s;await sleep(40);}throw Error('no readback');}
let id=Date.now()%1000000;
async function run(cmd){id+=1;writeFileSync(join(user,'xr_command.json'),JSON.stringify({id,...cmd}));
  for(let i=0;i<200;i++){if(readOnce()?.command===id)return;await sleep(150);}throw Error('not accepted '+JSON.stringify(cmd));}
const shot=async n=>writeFileSync(join(out,n+'.png'),await sim.metaxrsimCapture('left'));
const dist=(a,b)=>Math.hypot(a[0]-b[0],a[1]-b[1],a[2]-b[2]);
const report=[];
const note=(v,step,data)=>{const row={v,step,...data};report.push(row);console.log(JSON.stringify(row));};
async function neutral(){for(const h of ['left','right']){await sim.metaxrsimSetAnalog(h,'trigger',0);await sim.metaxrsimSetAnalog(h,'squeeze',0);
  await sim.metaxrsimControllerSet(h,[h==='left'?-.3:.3,-.35,-.25],[0,0,0,1],{baseSpace:'view',poseType:'grip'});}}
for(const v of which.split(',')){
  await neutral();await run({menu:true});await sleep(400);
  await run({vehicle:v,level:v==='boat'?'beach':'outdoor'});await sleep(6500);
  let a=await read();
  if(v==='tank'){await sim.metaxrsimPressButton('left','x-button',.2);await sleep(3000);}
  await run({lineup:true});await sleep(700);await shot(v+'-1-lineup');
  a=await read();await sim.metaxrsimSetAnalog('right','trigger',1);
  if(v==='heli')await sim.metaxrsimSetAxis('left',[0,1],3);else await sleep(3000);
  await sim.metaxrsimSetAnalog('right','trigger',0);let b=await read();
  note(v,'throttle',{moved:+dist(a.at,b.at).toFixed(1),hp:b.hp});
  a=await read();await sim.metaxrsimSetAxis('right',[.6,0],1.5);b=await read();note(v,'right stick',{moved:+dist(a.at,b.at).toFixed(1)});
  a=await read();await sim.metaxrsimPressButton('right','squeeze',.3);await sleep(250);await shot(v+'-2-fire');b=await read();
  note(v,'grip fires',{score:[a.score,b.score],tank:b.tank&&[a.tank.ammo,b.tank.ammo]});
  await sim.metaxrsimPressButton('right','a-button',1.2);await sim.metaxrsimPressButton('right','b-button',.2);await sleep(600);
  await run({wave:5});await sleep(900);await shot(v+'-3-wave');b=await read();
  note(v,'wave 5',{notice:b.notice,enemies:b.enemies,fps:b.fps,draws:b.draws,cpu_ms:+b.cpu_ms.toFixed(2)});
  let low=100,worst=999;for(let i=0;i<60;i++){await sleep(250);const s=readOnce();if(s){low=Math.min(low,s.hp);worst=Math.min(worst,s.fps);}}
  await shot(v+'-4-fight');b=await read();note(v,'15 s under fire',{lowest_hp:+low.toFixed(0),lowest_fps:worst,alive:b.alive,state:b.state,draws:b.draws});
  if(b.state===1&&b.alive){
    await sim.metaxrsimPressButton('left','trigger',1.4);await sleep(1200);await shot(v+'-5-out');b=await read();note(v,'hold left trigger',{on_foot:b.on_foot,eye:b.eye});
    await sleep(500);await sim.metaxrsimPressButton('left','trigger',1.4);await sleep(1200);b=await read();note(v,'climb back in',{on_foot:b.on_foot});
  }
}
await neutral();await run({menu:true});
writeFileSync(join(out,'play.json'),JSON.stringify(report,null,2));
setTimeout(()=>process.exit(0),200);
