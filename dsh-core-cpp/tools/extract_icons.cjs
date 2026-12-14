
const fs=require('node:fs');
const src=fs.readFileSync('<DSH_SRC>/packages/client/ui-primitives/src/icons/artwork.ts','utf8');
const names=['goal-outline','edit-outline','trash-outline','play-outline','pause-outline','close-outline'];
for(const n of names){
  const re=new RegExp("'"+n+"': \\{ size: (\\d+), svg: strokeWidth => `([\\s\\S]*?)` \\}");
  const m=src.match(re);
  if(!m){console.log(n,'MISS');continue;}
  const svg=m[2];
  const paths=[...svg.matchAll(/<path[^>]*d="([^"]+)"([^>]*)>/g)].map(p=>({d:p[1],attrs:p[2]}));
  const circles=[...svg.matchAll(/<circle[^>]*>/g)].map(c=>c[0]);
  const cmds=new Set();
  for(const p of paths){ for(const c of p.d.match(/[A-Za-z]/g)||[]) cmds.add(c); }
  console.log('===',n,'size',m[1],'paths',paths.length,'circles',circles.length,'cmds',[...cmds].join(''));
  for(const p of paths) console.log('  D:',p.d,'| attr:',p.attrs.replace(/stroke="currentColor"/g,'').trim());
  for(const c of circles) console.log('  CIRCLE:',c);
}
