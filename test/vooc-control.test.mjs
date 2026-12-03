import test from 'node:test';
import assert from 'node:assert/strict';
import {mkdtempSync,mkdirSync,writeFileSync,readFileSync,existsSync,rmSync,renameSync,chmodSync,statSync} from 'node:fs';
import {tmpdir} from 'node:os';
import {join} from 'node:path';
import {spawn,spawnSync} from 'node:child_process';

const boot='12345678-1234-1234-1234-123456789012';
const library=readFileSync(new URL('../charge-test.sh',import.meta.url),'utf8');
const control=readFileSync(new URL('../vooc-control.sh',import.meta.url),'utf8');
const pause=ms=>new Promise(resolve=>setTimeout(resolve,ms));
async function until(check,label) {
  for(let i=0;i<100;i++){if(check())return;await pause(40);}
  assert.fail('等待超时：'+label);
}
function fixture(t,{factor=100}={}) {
  const base=mkdtempSync(join(tmpdir(),'opv-vooc-'));
  const data=join(base,'data'),node=join(base,'VOOC_CURR'),sys=join(base,'sys'),children=[];
  for(const d of [data,node,...['ufcs','vooc','pps'].map(p=>join(sys,p))])mkdirSync(d,{recursive:true});
  const put=(path,value)=>writeFileSync(path,String(value));
  const kernelPut=(file,value)=>{
    const path=join(base,file), mode=statSync(path).mode&0o777;
    put(path+'.next',value);chmodSync(path+'.next',mode);renameSync(path+'.next',path);
  };
  put(join(base,'boot'),boot);put(join(base,'uptime'),'100.000 1');
  for(const [key,value] of Object.entries({voltage:4300000,current:-6000,temp:340,soc:50,status:'Charging',model:'oplus battery',mmi:1,usb:1,bcc:0}))put(join(base,key),value);
  for(const proto of ['ufcs','vooc','pps']){put(join(sys,proto,'item_id'),0);put(join(sys,proto,'data'),proto==='vooc'?1:0);}
  put(join(node,'force_active'),0);put(join(node,'force_val'),7777);
  const votes=(ma=11000,en=1,other=11000)=>put(join(node,'status'),
    `VOOC_CURR: DEF_VOTER: en=1 v=11000\nVOOC_CURR: BCC_VOTER: en=${en} v=${ma}\nVOOC_CURR: OTHER_VOTER: en=1 v=${other}\nVOOC_CURR: effective=TEST type=Min v=${Math.min(11000,en?ma:11000,other)}\n`);
  votes();
  const coolVote=ma=>{
    if(existsSync(join(base,'cool-down')))kernelPut('cool-down',ma);
    else put(join(base,'cool-down'),ma);
    put(join(base,'cool-status'),`COOL_DOWN: USER_VOTER: en=${ma?1:0} v=${ma}\nCOOL_DOWN: USB_VOTER: en=1 v=15\n`);
  };
  coolVote(7);
  put(join(base,'normal-cool-down'),9);
  for(const [name,mode] of [['bcc',0o644],['cool-down',0o664],['normal-cool-down',0o666],['current',0o666]])chmodSync(join(base,name),mode);
  put(join(data,'auto-control.fake-temp-enabled'),'off');put(join(data,'auto-control.handoff.bypass-enabled'),'off');
  put(join(base,'factor'),factor);put(join(base,'other'),11000);
  const replacements=[
    ['/data/adb/oplus-votable',data],['/proc/oplus-votable/VOOC_CURR',node],['/sys/class/oplus_mms/',sys+'/'],
    ['/proc/sys/kernel/random/boot_id',join(base,'boot')],['/proc/uptime',join(base,'uptime')],
    ['/sys/class/power_supply/battery/voltage_now',join(base,'voltage')],['/sys/class/power_supply/battery/current_now',join(base,'current')],
    ['/sys/class/power_supply/battery/temp',join(base,'temp')],['/sys/class/power_supply/battery/capacity',join(base,'soc')],
    ['/sys/class/power_supply/battery/status',join(base,'status')],['/sys/class/power_supply/battery/model_name',join(base,'model')],
    ['/sys/class/power_supply/usb/online',join(base,'usb')],['/sys/devices/virtual/oplus_chg/battery/mmi_charging_enable',join(base,'mmi')],
    ['/sys/class/oplus_chg/battery/bcc_current',join(base,'bcc')],['/sys/class/oplus_chg/battery/cool_down',join(base,'cool-down')],
    ['/sys/class/oplus_chg/battery/normal_cool_down',join(base,'normal-cool-down')],['/proc/oplus-votable/COOL_DOWN/status',join(base,'cool-status')],
  ];
  const adapt=code=>replacements.reduce((value,[a,b])=>value.split(a).join(b),code);
  put(join(base,'charge-test.sh'),adapt(library));
  const kernel=join(base,'kernel.sh');
  put(kernel,`#!/bin/sh
base='${base}'
printf '%s\\n' "$1" >> "$base/writes"
if [ -f "$base/fail-next" ]; then rm "$base/fail-next"; exit 1; fi
factor="$(cat "$base/factor")"; ma=$(($1 * factor)); en=1; [ "$ma" != 0 ] || en=0
other="$(cat "$base/other")"; effective="$ma"
[ "$en" = 1 ] || effective=11000
[ "$effective" -le "$other" ] || effective="$other"
printf '%s' "$1" > "$base/bcc"
printf 'VOOC_CURR: DEF_VOTER: en=1 v=11000\\nVOOC_CURR: BCC_VOTER: en=%s v=%s\\nVOOC_CURR: OTHER_VOTER: en=1 v=%s\\nVOOC_CURR: effective=TEST type=Min v=%s\\n' "$en" "$ma" "$other" "$effective" > "$base/VOOC_CURR/status.tmp"
mv "$base/VOOC_CURR/status.tmp" "$base/VOOC_CURR/status"
if [ -f "$base/override-after-write" ]; then
  override="$(cat "$base/override-after-write")"
  rm -f "$base/override-after-write"
  effective="$override"; [ "$effective" -le "$other" ] || effective="$other"
  cat > "$base/VOOC_CURR/status.tmp" <<EOF
VOOC_CURR: DEF_VOTER: en=1 v=11000
VOOC_CURR: BCC_VOTER: en=1 v=$override
VOOC_CURR: OTHER_VOTER: en=1 v=$other
VOOC_CURR: effective=TEST type=Min v=$effective
EOF
  mv "$base/VOOC_CURR/status.tmp" "$base/VOOC_CURR/status"
fi
`);
  const shell=join(base,'vooc-control.sh');
  const tick=join(base,'tick');
  put(shell,adapt(control)
    .replace('apply_bcc_raw() { printf \'%s\' "$1" > "$BCC" 2>/dev/null; }',`apply_bcc_raw() { sh '${kernel}' "$1"; }`)
    .replace('stat -c %a "$1"',`stat ${process.platform==='darwin'?'-f %Lp':'-c %a'} "$1"`)
    .replace('write_node_value() { printf \'%s\' "$2" 2>/dev/null > "$1"; }',`write_node_value() {
      printf '%s' "$2" > "$1" || return 1
      if [ "$1" = "$COOL" ]; then
        en=0; [ "$2" = 0 ] || en=1
        printf 'COOL_DOWN: USER_VOTER: en=%s v=%s\\nCOOL_DOWN: USB_VOTER: en=1 v=15\\n' "$en" "$2" > "$COOL_VOTE"
      fi
    }`)
    .replace('    sleep 0.2\n  done',`    printf '%s' "$loop_started" > '${tick}'\n    sleep 0.2\n  done`));
  const cmd=(...args)=>spawnSync('sh',[shell,...args],{encoding:'utf8',timeout:6000});
  const status=()=>Object.fromEntries(cmd('--status').stdout.trim().split(';').map(v=>v.split('=')));
  const live=key=>{try{return new RegExp('^'+key+'=(.*)$','m').exec(readFileSync(join(data,'vooc-cv.live'),'utf8'))?.[1];}catch{return undefined;}};
  const read=key=>readFileSync(join(base,key),'utf8').trim();
  const mode=key=>statSync(join(base,key)).mode&0o777;
  const clock=ms=>{put(join(base,'uptime.tmp'),(ms/1000).toFixed(3)+' 1');renameSync(join(base,'uptime.tmp'),join(base,'uptime'));};
  const advance=async (...times)=>{
    for(const ms of times){clock(ms);await until(()=>existsSync(tick)&&read('tick')===String(ms),'完成控制周期 '+ms);}
  };
  const start=()=>{
    put(join(data,'auto-control.vooc.lock-enabled'),'on');
    const child=spawn('sh',[shell,'--control-run'],{stdio:'ignore'});children.push(child);return child;
  };
  t.after(async()=>{
    for(const child of children)if(child.exitCode===null&&child.signalCode===null)child.kill('SIGTERM');
    for(let i=0;i<50&&children.some(c=>c.exitCode===null&&c.signalCode===null);i++)await pause(20);
    for(const child of children)if(child.exitCode===null&&child.signalCode===null)child.kill('SIGKILL');
    await Promise.all(children.map(c=>c.exitCode!==null||c.signalCode!==null?undefined:new Promise(r=>c.once('exit',r))));
    rmSync(base,{recursive:true,force:true});
  });
  return {base,data,node,sys,put,kernelPut,votes,coolVote,cmd,status,live,read,mode,clock,advance,start};
}

test('新开关默认关闭，不接受旧档位参数和设置命令',async t=>{
  const f=fixture(t);
  for(const old of ['bcc-enabled','bcc-ui-enabled','force-test-enabled','cv-enabled'])f.put(join(f.data,'auto-control.vooc.'+old),'on');
  f.put(join(f.data,'auto-control.vooc.force-test-vote-max'),3000);
  f.put(join(f.data,'auto-control.vooc.force-test-limit-mv'),3900);
  f.put(join(f.data,'auto-control.vooc.cv-tuning'),'500 50 50 500 0 3800 3800 1500 4560 3800 3500 1');
  assert.equal(f.cmd('--ensure').status,0);
  assert.equal(f.status().VOOC_ENABLED,'NO');
  assert.equal(f.status().VOOC_SUPPORTED,'YES');
  assert.equal(existsSync(join(f.base,'writes')),false);
  assert.equal(f.cmd('--tuning-set',5000).status,2);
  assert.equal(f.cmd('--protocol-set','off').status,2);
  f.start();
  await until(()=>f.live('STATE')==='RUNNING','接管');
  assert.equal(f.live('PHASE'),'RISE');
  assert.equal(f.live('TARGET'),'9100','忽略旧电压、投票上限和涓流配置');
});

for(const factor of [50,100]) test('VOOC 升流、恒压、涓流、判满交接与再充，换算 ×'+factor,async t=>{
  const f=fixture(t,{factor});
  f.put(join(f.base,'other'),6000);
  f.votes(11000,1,6000);
  f.start();
  await until(()=>f.live('PHASE')==='RISE','升流接管');
  assert.equal(f.live('TARGET'),'9100');
  assert.equal(f.status().VOOC_EFFECTIVE_MA,'6000');
  f.put(join(f.base,'voltage'),4502000);
  f.clock(102000);
  await until(()=>f.live('PHASE')==='CV'&&f.live('TARGET')==='5000','进入恒压并限制电流');
  await f.advance(104000);
  assert.equal(f.live('TARGET'),'4900');
  f.put(join(f.base,'voltage'),4499000);
  await f.advance(106000);
  assert.equal(f.live('TARGET'),'4900','恒压死区内保持');
  f.put(join(f.base,'voltage'),4505000);
  f.put(join(f.base,'soc'),98);
  await f.advance(108000);
  assert.equal(f.live('PHASE'),'TC');
  await f.advance(110000);
  const trickleTarget=factor===50?'4850':'4800';
  assert.equal(f.live('TARGET'),trickleTarget);
  await f.advance(112000);
  assert.equal(f.live('TARGET'),'4800','半步保留精度，避免反复取整');
  f.kernelPut('current',-380);
  f.clock(114000);
  await until(()=>f.live('PHASE')==='FULL','满足涓流判满');
  assert.equal(f.live('STATE'),'SYSTEM');
  assert.equal(f.status().VOOC_ACTIVE,'NO');
  assert.equal(f.status().VOOC_EFFECTIVE_MA,'6000');
  assert.equal(f.read('writes').split('\n').at(-1),String(11000/factor));
  const writes=f.read('writes');
  f.clock(116000);
  await pause(600);
  assert.equal(f.read('writes'),writes,'满电不反复争夺投票');
  f.put(join(f.base,'current'),-1800);
  f.put(join(f.base,'voltage'),4380000);
  f.clock(118000);
  await until(()=>f.live('PHASE')==='TC'&&f.live('STATE')==='RUNNING','电压回落重新进入涓流');
  assert.equal(f.live('TARGET'),'1000');
  assert.equal(f.read('VOOC_CURR/force_active'),'0');
  assert.equal(f.read('VOOC_CURR/force_val'),'7777');
  assert.equal(f.cmd('--disable').status,0);
});

test('较高温度交回系统，降温后恢复 VOOC 节点锁定',async t=>{
  const f=fixture(t);
  f.start();
  await until(()=>f.live('TARGET')==='9100','接管');
  f.put(join(f.base,'temp'),440);
  await f.advance(101000);
  assert.equal(f.live('TARGET'),'7300');
  f.put(join(f.base,'temp'),460);
  f.clock(102000);
  await until(()=>f.live('REASON')==='THERMAL_HANDOFF','达安全温度交回系统');
  assert.equal(f.status().VOOC_EFFECTIVE_MA,'11000');
  assert.equal(f.mode('cool-down'),0o664);
  f.put(join(f.base,'temp'),450);
  f.clock(103000);
  await pause(600);
  assert.equal(f.live('REASON'),'THERMAL_HANDOFF');
  f.put(join(f.base,'temp'),440);
  f.clock(104000);
  await until(()=>f.live('STATE')==='RUNNING','降温后恢复');
  assert.equal(f.mode('cool-down'),0o400);
});

test('系统改写 BCC 时保留新值，绝不重申',async t=>{
  const f=fixture(t);
  f.start();
  await until(()=>f.live('STATE')==='RUNNING','接管');
  const writes=f.read('writes');
  f.votes(2000);
  await until(()=>f.live('REASON')==='EXTERNAL_BCC_CHANGED','检测外部改写');
  await until(()=>f.status().VOOC_ENABLED==='NO','退出');
  assert.equal(f.read('writes'),writes);
  assert.equal(f.status().VOOC_EFFECTIVE_MA,'2000');
});

test('间断暂停由 MMI 执行，恢复后再次充电',async t=>{
  const f=fixture(t);
  f.put(join(f.data,'auto-control.pulse-enabled'),'on');
  f.put(join(f.data,'auto-control.pulse-charge-s'),1);
  f.put(join(f.data,'auto-control.pulse-pause-ms'),1000);
  f.start();
  await until(()=>f.live('STATE')==='RUNNING','充电');
  f.clock(101000);
  await until(()=>f.live('REASON')==='PULSE_PAUSED','停止');
  assert.equal(f.read('mmi'),'0');
  f.clock(102000);
  await until(()=>f.read('mmi')==='1','恢复');
  assert.equal(f.cmd('--disable').status,0);
});

test('接管时清零两项降温并锁定四个节点，关闭后恢复值和原权限',async t=>{
  const f=fixture(t);
  f.start();
  await until(()=>f.live('STATE')==='RUNNING','锁定');
  assert.equal(f.status().VOOC_NODE_LOCK,'FULL');
  assert.equal(f.read('cool-down'),'0');
  assert.equal(f.read('normal-cool-down'),'0');
  for(const file of ['bcc','cool-down','normal-cool-down'])assert.equal(f.mode(file),0o400);
  assert.equal(f.mode('current'),0o444);
  assert.equal(f.cmd('--disable').status,0);
  assert.equal(f.status().VOOC_EFFECTIVE_MA,'11000');
  assert.equal(f.read('cool-down'),'7');
  assert.equal(f.read('normal-cool-down'),'9');
  assert.equal(f.mode('bcc'),0o644);
  assert.equal(f.mode('cool-down'),0o664);
  assert.equal(f.mode('normal-cool-down'),0o666);
  assert.equal(f.mode('current'),0o666);
  assert.equal(existsSync(join(f.data,'vooc-node-lock.lease')),false);
});

test('无法取得 normal_cool_down 原值时跳过，拔线恢复其它节点',async t=>{
  const f=fixture(t);
  f.put(join(f.base,'normal-cool-down'),'unsupported');
  f.start();
  await until(()=>f.live('STATE')==='RUNNING','部分锁定');
  assert.equal(f.status().VOOC_NODE_LOCK,'PARTIAL');
  assert.equal(f.mode('normal-cool-down'),0o666);
  assert.equal(f.read('normal-cool-down'),'unsupported');
  f.put(join(f.base,'usb'),0);
  f.clock(101000);
  await until(()=>f.live('STATE')==='WAITING','拔线');
  assert.equal(f.mode('cool-down'),0o664);
  assert.equal(f.read('cool-down'),'7');
});

test('控制进程崩溃后恢复权限，系统已改写的降温投票保留',async t=>{
  const f=fixture(t),child=f.start();
  await until(()=>f.live('STATE')==='RUNNING','锁定');
  f.coolVote(8);
  child.kill('SIGKILL');
  await new Promise(resolve=>child.once('exit',resolve));
  assert.equal(f.cmd('--recover').status,0);
  assert.equal(f.mode('cool-down'),0o664);
  assert.equal(f.read('cool-down'),'8');
  assert.equal(f.read('normal-cool-down'),'9');
  assert.equal(f.mode('current'),0o666);
  assert.equal(f.status().VOOC_EFFECTIVE_MA,'11000');
});

test('旧 BCC 租约在迁移时可以恢复，切到 UFCS 时延后写回',t=>{
  const f=fixture(t);
  f.votes(3000);
  f.put(join(f.data,'vooc-bcc.lease'),boot+' 100 9999999 3000 vooc 1 11000 100 0\n');
  f.put(join(f.sys,'vooc/data'),0);
  f.put(join(f.sys,'ufcs/data'),1);
  assert.notEqual(f.cmd('--recover').status,0);
  assert.equal(existsSync(join(f.base,'writes')),false);
  f.put(join(f.base,'usb'),0);
  assert.equal(f.cmd('--ensure').status,0);
  assert.equal(f.status().VOOC_EFFECTIVE_MA,'11000');
  assert.equal(f.status().VOOC_ENABLED,'NO','恢复旧租约不会启用新控制');
});

test('传感器异常、未确认 VOOC 或 force 冲突时不申请 BCC',async t=>{
  for(const [file,value,reason] of [
    ['temp','invalid','SENSOR_ERROR'],['current','invalid','WAITING_CHARGING'],
    ['usb',0,'WAITING_VOOC'],['VOOC_CURR/force_active',1,'FORCE_CONFLICT']
  ]) {
    const f=fixture(t);
    f.put(join(f.base,file),value);
    f.start();
    await until(()=>f.live('REASON')===reason,reason);
    assert.equal(existsSync(join(f.base,'writes')),false);
    assert.equal(f.cmd('--disable').status,0);
  }
});
