// 给打包后的 PandaTv 前端打补丁（只保留「导入 JSON 文件」这一项源相关功能）：
//   1. 去掉「内置线路」这一行（本项目不内置片源）
//   2. 线路列表下加「导入 JSON 文件」按钮（不再提供订阅 / 源管理）
//   3. 暴露 routes.refresh()，导入后能立刻看到新线路
//   4. 放行内网 / Tailscale 地址（导入的线路常在内网）
//   5. 让缺少年份/类型字段的条目也能匹配
//   6. 搜索并发 12 → 16
//   7. 播放器「线路」按钮从「可用线路 > 1」改成「> 0」
//
// 注意：不放大搜索预算（保持原生 9s 总预算），否则导入的失效源会把打开剧集
// 拖到十几秒。单请求 6.5s→15s 只影响自定义线路（type 4）读取。
//
// 用法：node tools/patch-web.cjs [assetsDir]
// sync-web.ps1 会在同步完前端产物后自动调用。
const fs = require('node:fs');
const path = require('node:path');

const root = path.resolve(__dirname, '..');

function findBundle(arg) {
  if (arg && fs.existsSync(arg) && fs.statSync(arg).isFile()) return arg;
  const dir = arg ? arg : path.join(root, 'entry', 'src', 'main', 'resources', 'rawfile', 'web', 'assets');
  const candidates = fs.readdirSync(dir)
    .filter((name) => /^index-.*\.js$/.test(name))
    .map((name) => path.join(dir, name))
    .filter((file) => fs.readFileSync(file, 'utf8').includes('routeManageTitle'));
  if (!candidates.length) {
    console.error(`patch-web: ${dir} 里找不到含 routeManageTitle 的 index-*.js`);
    process.exit(1);
  }
  return candidates[0];
}

const MARK = '__pandaRoutePatch';

const handlers = [
  'const __pd=async(t,e)=>{const c=ba();if(!c.token)throw new Error("原生桥不可用");',
  'const r=await fetch(c.origin+t,{method:"POST",headers:{"Content-Type":"application/json","X-Panda-Token":c.token},body:JSON.stringify(e||{})});',
  'const x=await r.text();let d=null;try{d=JSON.parse(x)}catch{};',
  'if(!r.ok)throw new Error(d&&d.error?d.error:"HTTP "+r.status);return d},',
  '__importFile=async()=>{__setMsg("");m("正在选择文件…");',
  'try{const d=await __pd("/__panda/native/import-file",{});await n.refresh();f(void 0);T.reload();__setMsg("已导入 "+d.imported+" 个源"+(d.skipped?"，跳过 "+d.skipped+" 个":""))}',
  'catch(e){const s=String(_t(e));__setMsg(s.indexOf("已取消")>=0?"":s)}finally{m("")}};'
].join('');

const importButton = [
  'y.jsxs("div",{style:{display:"flex",flexDirection:"column",gap:"var(--sp-2)",margin:"var(--sp-3) 0"},children:[',
  'y.jsx("button",{type:"button",className:"btn btn--sm",disabled:j,onClick:__importFile,children:"导入 JSON 文件"}),',
  '__msg&&y.jsx("p",{className:"route-settings__feedback setrow__value",role:"status",children:__msg})]})'
].join('');

const replacements = [
  ['children:[k(null,Z.customRouteBuiltIn,b.builtInEnabled),b.routes.map(',
    `children:[b.routes.map(`],
  ['b.routes.map(I=>k(I.id,I.name,I.enabled))]}),M]})',
    `b.routes.map(I=>k(I.id,I.name,I.enabled))]}),M,${importButton}]})`],
  ['[v,g]=w.useState(""),p=w.useRef(null)',
    '[v,g]=w.useState(""),[__msg,__setMsg]=w.useState(""),p=w.useRef(null)'],
  ['return y.jsxs(a2,{open:s,onOpenChange:',
    `${handlers}return y.jsxs(a2,{open:s,onOpenChange:`],
  ['load(){return this.saved?',
    'async refresh(){this.saved=void 0,this.loading=void 0;return this.snapshot(await this.load())}load(){return this.saved?'],
  ['routes:{get:()=>r.get(),config:',
    'routes:{get:()=>r.get(),refresh:()=>r.refresh(),config:'],
  // 前端 Zt() 会拒绝内网/私有 IP（100.64/10、192.168/16、10/8、127/8 等），
  // 导致内网线路整份 custom-routes.json 校验失败。
  // 内网放行交给原生代理的 publicOnly + 信任列表处理，这里只保留协议/凭据校验。
  ['[c,f]=l?o.split(".").map(Number):[],h=l&&(c===0||c===10||c===127||c>=224||c===100&&f>=64&&f<128||c===169&&f===254||c===172&&f>=16&&f<32||c===192&&f===168||c===198&&(f===18||f===19))',
    '[c,f]=l?o.split(".").map(Number):[],h=!1'],
  // 自定义线路（type 4）单请求通常比聚合 API 慢，只放宽单个请求的超时；
  // 搜索总预算保持原生 9s，避免失效源把打开剧集拖长。
  ['timeoutMs:6500,publicOnly:!0', 'timeoutMs:15000,publicOnly:!0'],
  // 聚合源的 type_name 经常标错（比如把电视剧标成“纪录片”），自定义条目的搜索命中
  // 也经常没有 vod_year / type_name。标题已经严格匹配，这里不再用类型/年份拒掉。
  // 这两段在原产物里紧挨着（`...||!l&&!o?void 0:{}`），合成一条补丁，回滚才能精确还原。
  ['l&&l!==n.type&&(!!!(n.year&&o&&n.year===o)||!((T={doc:["variety","tv","movie"],variety:["doc"]}[n.type])!=null&&T.includes(l)))||!l&&!o?void 0:{}',
    '!1||!1?void 0:{}'],
  // 搜索并发从 12 提到 16：源多时一轮跑完，减少超时/波动。
  ['b3(s,12,', 'b3(s,16,']
];

// 品牌补丁：可重复执行，打过了就跳过。
const brandReplacements = [
  ['E_={name:"Panda",version:', 'E_={name:"Scorpio",version:'],
  ['y.jsx("button",{className:"btn btn--sm",disabled:c||h||v,onClick:()=>{_()},children:c?Z.updateChecking:ne.settings.checkUpdate})',
    'null']
];

const PLAYER_MARK = '__pandaPlayerPatch';

function patchFile(file, entries, mark) {
  let text = fs.readFileSync(file, 'utf8');
  if (text.includes(mark)) {
    return 0;
  }
  let applied = 0;
  for (const [from, to, all] of entries) {
    const count = text.split(from).length - 1;
    if (count === 0) {
      console.error(`patch-web: ${path.basename(file)} 找不到片段（0 处）: ${from.slice(0, 60)}`);
      process.exit(1);
    }
    if (!all && count !== 1) {
      console.error(`patch-web: ${path.basename(file)} 匹配数量异常（${count} 处）: ${from.slice(0, 60)}`);
      process.exit(1);
    }
    text = all ? text.split(from).join(to) : text.replace(from, to);
    applied += count;
  }
  text += `\n/* ${mark} */\n`;
  fs.writeFileSync(file, text, 'utf8');
  console.log(`patch-web: ${path.basename(file)} 打补丁 ${applied} 处`);
  return applied;
}

function patchOptional(file, entries) {
  let text = fs.readFileSync(file, 'utf8');
  let applied = 0;
  for (const [from, to] of entries) {
    if (!text.includes(from)) {
      continue;
    }
    text = text.replace(from, to);
    applied++;
  }
  if (applied > 0) {
    fs.writeFileSync(file, text, 'utf8');
    console.log(`patch-web: ${path.basename(file)} 品牌补丁 ${applied} 处`);
  }
}

// 顶层错误边界（OD）原本一报错就把整个 App 换成「云朵 + 斜线」错误页。
// 打开剧集时偶发一次 React 渲染错误，界面就会闪一下那张错误页。
// 这里改成：记录错误堆栈 → 静默重试（最多 3 次，间隔 400ms）→ 仍失败才显示错误页。
const BOUNDARY_MARK = '__pandaBoundaryPatch';
const BOUNDARY_ENTRIES = [
  ['componentDidCatch(s,r){}', [
    'componentDidCatch(s,r){try{console.log("[boundary]",String(s&&s.stack||s),"|",String(r&&r.componentStack||""))}catch(e){}',
    'var __bt=Date.now();if(!this.__bAt||__bt-this.__bAt>2e4){this.__bN=0}this.__bAt=__bt;',
    'if(this.__bT)return;',
    'if((this.__bN||0)>=3){this.setState({__retry:1});return}',
    'this.__bN=(this.__bN||0)+1;',
    'this.__bT=setTimeout(()=>{this.__bT=null;this.setState({error:null})},400)}'
  ].join('')],
  ['render(){return this.state.error?y.jsx("main",{className:"page",children:y.jsx(At,{error:this.state.error,retry:()=>location.reload()})}):this.props.children}',
    'render(){if(!this.state.error)return this.props.children;' +
    'return (this.__bN||0)>=3?y.jsx("main",{className:"page",children:y.jsx(At,{error:this.state.error,retry:()=>location.reload()})}):' +
    'y.jsx("div",{style:{position:"fixed",inset:0,background:"#000"}})}']
];

// 主包如果被下载了第二份（入口 URL 和 chunk 里的 import 不一致），会在同一个 #root
// 上再自举一次。正常情况下这里只会执行一次，出现 duplicate 日志就是模块被加载了两份。
const BOOT_MARK = '__pandaBootPatch';
const BOOT_ENTRIES = [['Q3();export{',
  'try{window.__pandaBoot=(window.__pandaBoot||0)+1;' +
  'window.__pandaBoot>1&&console.log("[boot] duplicate index module copies="+window.__pandaBoot)}catch(e){}Q3();export{']];

// 播放器在独立 chunk 里：「线路」按钮原本只在线路 > 1 时显示，改成 > 0。
const PLAYER_ENTRIES = [['le.list.length>1', 'le.list.length>0', true]];

function main() {
  const bundle = findBundle(process.argv[2]);
  patchFile(bundle, replacements, MARK);
  patchOptional(bundle, brandReplacements);

  if (!fs.readFileSync(bundle, 'utf8').includes(BOUNDARY_MARK)) {
    patchFile(bundle, BOUNDARY_ENTRIES, BOUNDARY_MARK);
  }

  if (!fs.readFileSync(bundle, 'utf8').includes(BOOT_MARK)) {
    patchFile(bundle, BOOT_ENTRIES, BOOT_MARK);
  }

  const assetsDir = path.dirname(bundle);
  const playerFile = fs.readdirSync(assetsDir).find((name) => /^Player-.*\.js$/.test(name));
  if (playerFile) {
    patchFile(path.join(assetsDir, playerFile), PLAYER_ENTRIES, PLAYER_MARK);
  }
  else {
    console.warn('patch-web: 没找到 Player-*.js，跳过「线路」按钮补丁');
  }

// 顶栏和「关于」用的 logo：替换成 Scorpio 图标（exports/branding/logo-mark.svg）。
// 注意：logo 文件名带内容哈希，WebView 会按 immutable 长期缓存；所以这里复制成固定名字，
// 并把 bundle 里的引用改过去，保证换了图之后立即生效。
  const brandingLogo = path.join(root, 'exports', 'branding', 'logo-mark.svg');
  if (fs.existsSync(brandingLogo)) {
    const logoName = 'logo-mark-scorpio.svg';
    const logos = fs.readdirSync(assetsDir).filter((name) => /^logo-mark-.*\.svg$/.test(name));
    fs.copyFileSync(brandingLogo, path.join(assetsDir, logoName));
    const bundleText = fs.readFileSync(bundle, 'utf8');
    let replaced = 0;
    for (const name of logos) {
      if (name === logoName) {
        continue;
      }
      const from = `new URL("${name}",import.meta.url)`;
      if (bundleText.includes(from)) {
        fs.writeFileSync(bundle, bundleText.split(from).join(`new URL("${logoName}",import.meta.url)`), 'utf8');
        replaced++;
      }
    }
    console.log(`patch-web: logo -> ${logoName}（引用替换 ${replaced} 处）`);
  }

// index.html 的 <title>，并去掉入口资源上的 ?v=（原因见下）。
  const htmlPath = path.join(path.dirname(assetsDir), 'index.html');
  if (fs.existsSync(htmlPath)) {
    let html = fs.readFileSync(htmlPath, 'utf8');
    html = html.replace(/<title>[^<]*<\/title>/, '<title>Scorpio</title>');
    html = html.replace(/(\.\/assets\/[^"'?]+\.(?:js|css))(?:\?v=[^"']*)?/g, '$1');
    fs.writeFileSync(htmlPath, html, 'utf8');
    console.log('patch-web: 更新 index.html（标题，去掉入口查询串）');
  }
}

// revert-source-patches.cjs 从这里取同一份片段表反向执行，保证打补丁 / 回滚对称。
module.exports = {
  MARK,
  replacements,
  brandReplacements,
  BOUNDARY_MARK,
  BOUNDARY_ENTRIES,
  BOOT_MARK,
  BOOT_ENTRIES,
  PLAYER_MARK,
  PLAYER_ENTRIES
};

if (require.main === module) {
  main();
}

