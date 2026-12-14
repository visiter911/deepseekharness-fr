
const fs=require('node:fs');
const src=fs.readFileSync('<DSH_SRC>/packages/client/ui-primitives/src/icons/artwork.ts','utf8');
const glyphs=['goal-outline','edit-outline','trash-outline','play-outline','pause-outline','close-outline','check-outline'];
const out={};
for(const n of glyphs){
  const re=new RegExp("'"+n+"': \\{ size: (\\d+), svg: strokeWidth => `([\\s\\S]*?)` \\}");
  const m=src.match(re);
  if(!m) continue;
  const svg=m[2];
  const vb=(svg.match(/viewBox="([^"]+)"/)||[])[1]||'0 0 16 16';
  const paths=[...svg.matchAll(/<path([^>]*)>/g)].map(p=>{
    const attrs=p[1];
    const d=(attrs.match(/ d="([^"]+)"/)||[])[1];
    const fill=(attrs.match(/ fill="([^"]+)"/)||[])[1]||null;
    const stroke=(attrs.match(/ stroke="([^"]+)"/)||[])[1]||null;
    const ve=/vector-effect="non-scaling-stroke"/.test(attrs);
    return {d,fill,stroke,nonScaling:ve};
  }).filter(p=>p.d);
  out[n]={size:Number(m[1]),viewBox:vb,strokeWidth:1.3,paths};
}
fs.writeFileSync('<REPO_ROOT>/dsh-flutter/assets/plugin/icons.json', JSON.stringify(out,null,1));
console.log(Object.keys(out).join(','), JSON.stringify(out['check-outline']).slice(0,300));
