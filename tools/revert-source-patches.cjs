// 把前端产物里的「源管理 / 订阅导入」补丁回滚成 PandaTv 原生逻辑。
//
// 背景：patch-web.cjs 之前给 dist-mobile 加了线路/源管理 UI，并把订阅源的
// 搜索预算从 9s 提到 25s、单请求 6.5s 提到 15s，导致打开剧集要等十几秒，
// 甚至因为源超时被判成「无资源」。现在只保留品牌相关补丁，其余全部还原。
//
// 用法：node tools/revert-source-patches.cjs [assetsDir]
// 可重复执行：找不到补丁片段时只打印提示，不会破坏文件。
const fs = require('node:fs');
const path = require('node:path');
const patches = require('./patch-web.cjs');

const root = path.resolve(__dirname, '..');
const assetsDir = process.argv[2]
  ? path.resolve(process.argv[2])
  : path.join(root, 'entry', 'src', 'main', 'resources', 'rawfile', 'web', 'assets');

const handlers = [
  'const __pd=async(t,e)=>{const c=ba();if(!c.token)throw new Error("原生桥不可用");',
  'const r=await fetch(c.origin+t,{method:"POST",headers:{"Content-Type":"application/json","X-Panda-Token":c.token},body:JSON.stringify(e||{})});',
  'const x=await r.text();let d=null;try{d=JSON.parse(x)}catch{};',
  'if(!r.ok)throw new Error(d&&d.error?d.error:"HTTP "+r.status);return d},',
  '__ok=d=>"已导入 "+d.imported+" 个源"+(d.skipped?"，跳过 "+d.skipped+" 个":""),',
  '__importSub=async()=>{const u=__sub.trim();if(!u)return;__setMsg("");m("正在导入订阅…");',
  'try{const d=await __pd("/__panda/native/import-subscription",{url:u});await n.refresh();f(void 0);T.reload();__setSub("");__setMsg(__ok(d))}',
  'catch(e){__setMsg(String(_t(e)))}finally{m("")}},',
  '__importFile=async()=>{__setMsg("");m("正在选择文件…");',
  'try{const d=await __pd("/__panda/native/import-file",{});await n.refresh();f(void 0);T.reload();__setMsg(__ok(d))}',
  'catch(e){const s=String(_t(e));__setMsg(s.indexOf("已取消")>=0?"":s)}finally{m("")}};'
].join('');

const sourcePanel = [
  'M,',
  'y.jsx("div",{style:{display:"flex",margin:"var(--sp-3) 0"},children:',
  'y.jsx("button",{type:"button",className:"btn btn--sm",disabled:j,onClick:__importFile,children:"导入 JSON 文件"})}),',
  'y.jsxs("div",{className:"route-settings__form",style:{paddingTop:"var(--sp-4)",borderTop:"1px solid var(--c-line)"},children:[',
  'y.jsx("h3",{style:{fontSize:"var(--fs-14)",color:"var(--c-text-3)",margin:0},children:"源管理"}),',
  'y.jsx("label",{children:["订阅地址",y.jsx("input",{className:"route-settings__input",type:"text",inputMode:"url",',
  'placeholder:"http://192.168.1.10:7023/api/tvbox/...",value:__sub,onChange:I=>__setSub(I.target.value),disabled:j})]}),',
  'y.jsx("div",{className:"route-settings__actions",children:',
  'y.jsx("button",{type:"button",className:"btn btn--sm btn--primary",disabled:j||!__sub.trim(),onClick:__importSub,children:"确认"})}),',
  '__msg&&y.jsx("p",{className:"route-settings__feedback setrow__value",role:"status",children:__msg})]})'
].join('');

// [patched, original] —— 顺序与 patch-web.cjs 相反。
const invert = ([from, to, all]) => [to, from, all];

const reverts = [
  ['routeManageTitle:"线路和源管理"', 'routeManageTitle:"线路管理"'],
  ['children:[b.routes.map(', 'children:[k(null,Z.customRouteBuiltIn,b.builtInEnabled),b.routes.map('],
  ['children:[y.jsx("h3",{style:{fontSize:"var(--fs-14)",color:"var(--c-text-3)",margin:"var(--sp-3) 0 var(--sp-1)"},children:"线路管理"}),T.loading&&y.jsx(Vs,{})',
    'children:[T.loading&&y.jsx(Vs,{})'],
  ['b.routes.map(I=>k(I.id,I.name,I.enabled))]}),' + sourcePanel + ']})',
    'b.routes.map(I=>k(I.id,I.name,I.enabled))]}),M]})'],
  ['[v,g]=w.useState(""),[__sub,__setSub]=w.useState(""),[__msg,__setMsg]=w.useState(""),p=w.useRef(null)',
    '[v,g]=w.useState(""),p=w.useRef(null)'],
  [handlers + 'return y.jsxs(a2,{open:s,onOpenChange:', 'return y.jsxs(a2,{open:s,onOpenChange:'],
  // 旧版「搜索预算放大」补丁的残留（老产物里可能有）。
  ['const m=setTimeout(h,25e3);', 'const m=setTimeout(h,9e3);'],
  // 当前补丁：直接从 patch-web.cjs 的片段表反向生成，避免两边写歪。
  ...patches.replacements.map(invert),
  ...patches.BOUNDARY_ENTRIES.map(invert),
  ...patches.BOOT_ENTRIES.map(invert),
  [`\n/* ${patches.MARK} */\n`, ''],
  [`\n/* ${patches.BOUNDARY_MARK} */\n`, ''],
  [`\n/* ${patches.BOOT_MARK} */\n`, '']
];

function revert(file, entries) {
  let text = fs.readFileSync(file, 'utf8');
  let applied = 0;
  for (const [from, to] of entries) {
    const count = text.split(from).length - 1;
    if (count === 0) {
      continue;
    }
    if (count !== 1) {
      console.error(`revert-source-patches: ${path.basename(file)} 片段出现 ${count} 次，跳过: ${from.slice(0, 60)}`);
      process.exitCode = 1;
      continue;
    }
    text = text.replace(from, to);
    applied++;
  }
  if (applied > 0) {
    fs.writeFileSync(file, text, 'utf8');
    console.log(`revert-source-patches: ${path.basename(file)} 还原 ${applied} 处`);
  } else {
    console.log(`revert-source-patches: ${path.basename(file)} 已是原生逻辑，未改动`);
  }
}

const bundle = fs.readdirSync(assetsDir)
  .filter((name) => /^index-.*\.js$/.test(name))
  .map((name) => path.join(assetsDir, name))
  .find((file) => fs.readFileSync(file, 'utf8').includes('routeManageTitle'));

if (!bundle) {
  console.error(`revert-source-patches: ${assetsDir} 里找不到含 routeManageTitle 的 index-*.js`);
  process.exit(1);
}

revert(bundle, reverts);

const playerFile = fs.readdirSync(assetsDir).find((name) => /^Player-.*\.js$/.test(name));
if (playerFile) {
  const playerPath = path.join(assetsDir, playerFile);
  const before = fs.readFileSync(playerPath, 'utf8');
  let playerText = before;
  for (const [from, to] of patches.PLAYER_ENTRIES.map(invert)) {
    playerText = playerText.split(from).join(to);
  }
  playerText = playerText.split(`\n/* ${patches.PLAYER_MARK} */\n`).join('');
  if (playerText !== before) {
    fs.writeFileSync(playerPath, playerText, 'utf8');
    console.log(`revert-source-patches: ${playerFile} 还原「线路」按钮`);
  }
}
