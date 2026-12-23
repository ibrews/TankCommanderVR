// Start every vehicle and battlefield under XRSim and capture the headset view.
// Usage: node tools/xr_tour.mjs <xrsim-repo> <Godot-user-dir> <out-dir> [vehicle|level|all]
// Launch scenes/xr_audit.tscn first (xrsim launch --backend metaxrsim --app ...).
import {readFileSync,writeFileSync,mkdirSync} from 'node:fs';
import {resolve,join} from 'node:path';
import {pathToFileURL} from 'node:url';
const [repo,user,out,what='all']=process.argv.slice(2);
if(!repo||!user||!out) throw Error('usage: xr_tour.mjs <xrsim-repo> <godot-user-dir> <out-dir> [vehicle|level|all]');
const {metaxrsimCapture,metaxrsimPoseSet}=await import(pathToFileURL(join(resolve(repo),'dist/backends/metaxrsimInput.js')));
mkdirSync(out,{recursive:true});
const sleep=ms=>new Promise(r=>setTimeout(r,ms));
const read=()=>{try{return JSON.parse(readFileSync(join(user,'xr_audit.json'),'utf8'))}catch{return null}};
let id=Date.now()%1000000;
async function run(cmd){
  id+=1;writeFileSync(join(user,'xr_command.json'),JSON.stringify({id,...cmd}));
  const deadline=Date.now()+30000;
  while(Date.now()<deadline){const s=read();if(s?.command===id)return s;await sleep(150);}
  throw Error('game did not accept '+JSON.stringify(cmd));
}
const VEHICLES=['tank','jeep','plane','biplane','heli','runner','boat'];
const LEVELS=['outdoor','city','town','mudpit','castle','gym','beach','island','archipelago','volcano','babyroom','moon','debug'];
const shots=[];
const only=what.includes('-')?what.split(','):null;
if(only||what!=='level')for(const v of VEHICLES)shots.push({name:'vehicle-'+v,vehicle:v,level:'outdoor'});
if(only||what!=='vehicle')for(const l of LEVELS)shots.push({name:'level-'+l,vehicle:'tank',level:l});
if(only)shots.splice(0,shots.length,...shots.filter(s=>only.includes(s.name)));
const report=[];
for(const shot of shots){
  await run({menu:true});await sleep(400);
  await run({vehicle:shot.vehicle,level:shot.level});
  await sleep(6500); // establishing shot plus seat calibration
  let s=read(); // null while the game is halfway through writing the file
  for(let i=0;!s&&i<40;i++){await sleep(50);s=read();}
  if(!s) throw Error('no readback for '+shot.name);
  writeFileSync(join(out,shot.name+'.png'),await metaxrsimCapture('left'));
  const row={name:shot.name,state:s.state,fps:s.fps,draws:s.draws,prims:s.prims,cpu_ms:+s.cpu_ms?.toFixed(2),eye:s.eye?.map(n=>+n.toFixed(2))};
  report.push(row);console.log(JSON.stringify(row));
}
writeFileSync(join(out,'tour.json'),JSON.stringify(report,null,2));
setTimeout(()=>process.exit(0),200);
