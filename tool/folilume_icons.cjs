// Run with Node and sharp installed in the tool environment. No app dependency.
const sharp = require('sharp');
const fs = require('node:fs');
const path = require('node:path');
process.chdir(path.join(__dirname, '..'));
const res = 'android/app/src/main/res';
const mac = 'macos/Runner/Assets.xcassets';
const glyph = 'M350 975V530C350 454 398 398 474 380L941 272Q951 270 948 281L899 405Q891 428 867 434C646 500 465 553 362 627L896 539Q906 537 902 548L852 656Q843 677 820 683L564 749V910Q564 915 559 917L357 980Q350 982 350 975Z';
function write(file, data) {
  fs.mkdirSync(path.dirname(file), {recursive:true});
  fs.writeFileSync(file, data);
}
function ico(images) {
  const table = Buffer.alloc(6+16*images.length);
  table.writeUInt16LE(1,2);
  table.writeUInt16LE(images.length,4);
  let offset = table.length;
  images.forEach(({size, data}, i) => {
    const pos = 6+i*16;
    table[pos] = table[pos+1] = size%256;
    table.writeUInt16LE(1,pos+4);
    table.writeUInt16LE(32,pos+6);
    table.writeUInt32LE(data.length,pos+8);
    table.writeUInt32LE(offset,pos+12);
    offset += data.length;
  });
  return Buffer.concat([table,...images.map(i=>i.data)]);
}
async function generate(dark) {
  const fg = dark ? '#ffffff' : '#000000';
  const bg = dark ? '#000000' : '#ffffff';
  const mode = dark ? 'dark' : 'light';
  const night = dark ? '-night' : '';
  const mark = '<path fill="'+fg+'" d="'+glyph+'"/>';
  const svg = (tile=true, macInset=false) => '<svg xmlns="http://www.w3.org/2000/svg" width="1024" height="1024" viewBox="'+(macInset ? '-13 -13 1280 1280':'102 102 1050 1050')+'">'+(tile ? '<rect x="102" y="102" width="1050" height="1050" rx="250" fill="'+bg+'"/>':'')+mark+'</svg>\n';
  const png = (size,inset=false) => sharp(Buffer.from(svg(true,inset))).resize(size,size).png().toBuffer();
  write('assets/brand/folilume-'+mode+'.svg',svg());
  write('assets/brand/mark-'+mode+'.svg',svg(false));
  write('assets/brand/folilume-'+mode+'.png',await png(256));
  const icons = [];
  for(const size of [16,20,24,32,40,48,64,96,128,256]) icons.push({size,data:await png(size)});
  write('windows/runner/resources/app_icon'+(dark?'_dark':'')+'.ico',ico(icons));
  for(const size of [16,32,64,128,256,512,1024]) {
    const data=await png(size,true);
    if(!dark) write(mac+'/AppIcon.appiconset/app_icon_'+size+'.png',data);
    else if(size>=512) write(mac+'/FolilumeDark.imageset/dark_'+size+'.png',data);
  }
  for(const [density,size] of Object.entries({mdpi:48,hdpi:72,xhdpi:96,xxhdpi:144,xxxhdpi:192}))
    write(res+'/mipmap'+night+'-'+density+'/ic_launcher.png',await png(size));
  write(res+'/values'+night+'/brand.xml','<resources>\n    <color name="folilume_paper">'+bg+'</color>\n    <color name="folilume_ink">'+fg+'</color>\n</resources>\n');
}
async function main() {
  await generate(false);
  await generate(true);
  write(mac+'/FolilumeDark.imageset/Contents.json', JSON.stringify({
    images:[1,2].map(n=>({idiom:'mac',scale:n+'x',filename:'dark_'+512*n+'.png'})),
    info:{author:'xcode',version:1}
  },null,2)+'\n');
  // 72dp visible tile inside the launcher's 108dp adaptive canvas.
  write(res+'/drawable/folilume_foreground.xml',
    '<vector xmlns:android="http://schemas.android.com/apk/res/android"\n    android:width="108dp" android:height="108dp"\n    android:viewportWidth="1575" android:viewportHeight="1575">\n    <group android:translateX="160.5" android:translateY="160.5">\n        <path android:fillColor="@color/folilume_ink" android:pathData="'+glyph+'"/>\n    </group>\n</vector>\n');
  for (const api of [26,33]) write(res+'/mipmap-anydpi-v'+api+'/ic_launcher.xml',
    '<adaptive-icon xmlns:android="http://schemas.android.com/apk/res/android">\n    <background android:drawable="@color/folilume_paper"/>\n    <foreground android:drawable="@drawable/folilume_foreground"/>\n'+(api===33?'    <monochrome android:drawable="@drawable/folilume_foreground"/>\n':'')+'</adaptive-icon>\n');
}
main().catch(err=>{console.error(err);process.exitCode=1;});
