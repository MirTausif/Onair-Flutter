import 'dart:async';
import 'dart:convert';
import 'dart:io' show HttpClient;
import 'dart:math' as math;
import 'dart:typed_data' show Uint8List;
import 'dart:ui';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart'
    show
        Clipboard,
        ClipboardData,
        DeviceOrientation,
        SystemChrome,
        SystemUiMode,
        SystemUiOverlay;

import 'bridge.dart'
    show
        getPref,
        nativeHiddenPage,
        nativeHttpBytes,
        photoAutoRotate,
        savePhotoBytes,
        setPref;
import 'icons.dart';
import 'theme.dart' show LiquidGlass;
import 'voice_input.dart';

/// Ai Slop — Perchance photo generator in Onair's own interface
/// (Ruposh layout 2026-12-26: dark purple glass, prompt card,
/// Art Style / Shape rows, Negative Prompt, white Generate pill).
/// Results are big, one below another (Ruposh phone verdict
/// 2026-12-26: 3-column tiles were too small). Last nav tab, no
/// 18+ gate or label: adult generation is
/// always unblocked here. Nothing adult-blocking is ever added
/// to the negative prompt (see _laneNegative for the empty
/// case, which only avoids the API's own NSFW default).
///
/// Part 3: full-screen viewer (swipe + pinch zoom), save to
/// gallery (Pictures/Onair via savePhotoBytes), copy prompt/seed,
/// prompt history (getPref/setPref, tap = reuse, cap 30).
/// Part 1: layout, controls, generating animation.
/// Part 2: Perchance engine. Each image loads the official
/// text-to-image embed (image-generation.perchance.org/embed#JSON)
/// in the app's hidden WebView — the embed itself runs the
/// Turnstile verifyUser handshake on the phone's own line, then
/// generates; the finished image is read back from the rendered
/// page. No key is stored or shipped, no content filter is sent,
/// and the user's prompt/negative go exactly as typed (style
/// suffix only, 'No Style' = fully raw; empty negative only
/// gets the non-blocking quality words in _laneNegative).
class AiSlopScreen extends StatefulWidget {
  const AiSlopScreen({super.key});
  @override
  State<AiSlopScreen> createState() => _AiSlopScreenState();
}

const _styles = <String>[
  'Casual Photo',
  'Professional Photo',
  'Cinematic',
  'Anime',
  'Painted Anime',
  'Digital Painting',
  'Concept Art',
  'Oil Painting',
  'Watercolor',
  'Pixel Art',
  'Dark Fantasy',
  'Cyberpunk',
  '1920s Photo',
  '1930s Photo',
  '1940s Photo',
  '1950s Photo',
  '1960s Photo',
  '1970s Photo',
  '1980s Photo',
  '1990s Photo',
  '2D Disney Character',
  '2D Pokemon',
  '3D Disney Character',
  '3D Emoji',
  '3D Isometric Icon',
  '3D Pokemon',
  '50s Enamel Sign',
  '50s Infomercial Anime',
  'Anime Screencap',
  'Cartoon',
  'Claymation',
  'Concept Art Icon',
  'Concept Sketch',
  'Crayon Drawing',
  'Cursed Photo',
  'Cute 3D Icon',
  'Cute Anime',
  'Cute Figurine',
  'Cute Illustration',
  'Digital Painting Icon',
  'Disney Sketch',
  'Drawn Anime',
  'Fantasy City Map',
  'Fantasy Landscape',
  'Fantasy Painting',
  'Fantasy Portrait',
  'Fantasy World Map',
  'Flat Illustration',
  'Flat Style Icon',
  'Flat Style Logo',
  'Franco-Belgian Comic',
  'Furry - Cinematic',
  'Furry - Drawn',
  'Furry - Oil',
  'Furry - Painted',
  'Game Art Icon',
  'Illustration',
  'Manga',
  'Medieval',
  'Neon Vintage Anime',
  'Nihonga Painting',
  'Oil Painting - 70s Pulp',
  'Oil Painting - Old',
  'Oil Painting - Realism',
  'Old World Map',
  'Painted Pokemon',
  'Painterly',
  'Pencil',
  'Soft Anime',
  'Studio Ghibli',
  'Tattoo Design',
  'Tintin Comic',
  'Traditional Japanese',
  'Vintage Anime',
  'Vintage Comic',
  'Vintage Pulp Art',
  'Waifu',
  'YuGiOh Art',
  'No Style',
];
const _shapes = <String>['Landscape', 'Portrait', 'Square'];
const _counts = <int>[1, 2, 3, 4, 6, 8, 9];

/// "Add ..." helpers: each one only appends its words to the
/// prompt (same as the website's drop-downs).
const _shots = <String, String>{
  'None': '',
  'Close-up': ', close-up shot',
  'Extreme close-up': ', extreme close-up',
  'Portrait': ', portrait shot',
  'Medium shot': ', medium shot',
  'Full body': ', full body shot',
  'Wide angle': ', wide angle shot',
  'Low angle': ', low angle shot',
  'Overhead view': ', overhead view',
  'Aerial view': ', aerial establishing shot',
  'Over the shoulder': ', over the shoulder shot',
};
const _colors = <String, String>{
  'None': '',
  'Vibrant': ', vibrant colors',
  'Pastel': ', pastel colors',
  'Warm earth tones': ', warm earth tones',
  'Monochromatic blues': ', monochromatic blues',
  'Black and white': ', black and white',
  'High contrast': ', high contrast',
  'Neon': ', neon colors',
  'Muted': ', muted colors',
};
const _effects = <String, String>{
  'None': '',
  'Soft glow': ', ethereal soft glow',
  'Bokeh': ', bokeh, shallow depth of field',
  'Volumetric rays': ', volumetric light rays',
  'Golden hour': ', golden hour lighting',
  'Neon glow': ', neon glow',
  'Dramatic shadows': ', dramatic shadows, moody lighting',
  'Film grain': ', film grain',
  'Motion blur': ', motion blur',
};
const _genres = <String, String>{
  'None': '',
  'Fantasy': ', fantasy',
  'Sci-fi': ', science fiction',
  'Horror': ', horror',
  'Romance': ', romantic',
  'Cyberpunk': ', cyberpunk',
  'Steampunk': ', steampunk',
  'Western': ', western',
  'Noir': ', film noir',
  'Shonen': ', shonen manga',
  'Slice of life': ', slice of life',
};

/// Style = prompt suffix only. Nothing adult-blocking is ever
/// added to the negative prompt, so 18+ words in the main
/// prompt stay in the main prompt (Ruposh 2026-12-26).
const _styleSuffix = <String, String>{
  'Casual Photo':
      ', raw candid smartphone photo, natural skin texture, visible '
          'pores, imperfect lighting, real background, shot on iPhone, '
          'no retouching, photorealistic',
  'Professional Photo':
      ', professional photography, sharp focus, detailed skin texture, '
          'studio lighting, photorealistic, high detail',
  'Cinematic':
      ', cinematic film still, dramatic lighting, shallow depth of '
          'field, rich colour grade, photorealistic',
  'Anime': ', anime style, clean line art, vibrant colours, detailed',
  'Painted Anime':
      ', painted anime style, soft brushwork, detailed background',
  'Digital Painting':
      ', digital painting, detailed, smooth shading, concept art quality',
  'Concept Art': ', concept art, detailed environment, matte painting',
  'Oil Painting':
      ', oil painting, visible brushstrokes, classical composition',
  'Watercolor': ', watercolor painting, soft washes, paper texture',
  'Pixel Art': ', pixel art, crisp pixels, retro game style',
  'Dark Fantasy':
      ', dark fantasy art, moody atmosphere, dramatic rim light',
  'Cyberpunk':
      ', cyberpunk style, neon lighting, futuristic, high detail',
  '1920s Photo':
      ', famous vintage 1920s photo, restored photograph, sepia, historical archive photo',
  '1930s Photo':
      ', vintage 1930s photo, grainy film, vignetting, retro',
  '1940s Photo':
      ', vintage 1940s photo, grainy film, vignetting, retro',
  '1950s Photo':
      ', vintage 1950s photo, film grain, vignetting, retro',
  '1960s Photo':
      ', vintage 1960s photo, film grain, vignetting, retro',
  '1970s Photo':
      ', vintage 1970s photo, film grain, vignetting, retro',
  '1980s Photo':
      ', vintage 80s color photo, film grain, vignetting, retro, slight wear and creasing',
  '1990s Photo':
      ', 90s home video look, nostalgic 90s photo, disposable camera',
  '2D Disney Character':
      ', 2D cartoon classic Disney-style character art, superb linework, character concept',
  '2D Pokemon':
      ', 2D creature concept, clean line art, beautiful colors, fakemon style',
  '3D Disney Character':
      ', 3D animated movie character portrait render, big reflective eyes, bokeh, subtle details, HDR',
  '3D Emoji':
      ', 3D emoji render, app icon, matte finish, simple design, centered, pure white background',
  '3D Isometric Icon':
      ', 3D isometric render, app icon, clean design, soft gradient background, centered, 8k render',
  '3D Pokemon':
      ', 3D render of a creature, fakemon, soft focus, soft lighting, 8k render',
  '50s Enamel Sign':
      ', 50s advert enamel sign, authentic vintage enamel sign',
  '50s Infomercial Anime':
      ', 1950s infomercial style, delicate linework, painted cel animation, soft focus',
  'Anime Screencap':
      ', anime screencap, high production value, remastered, beautiful composition and contrast',
  'Cartoon':
      ', cartoon-style art, bold linework, nice colors and composition, wholesome cute art style',
  'Claymation':
      ', claymation, clay texture, clay animation, stop-motion clay',
  'Concept Art Icon':
      ', concept art icon, digital art logo, illustration, fine details, high resolution icon',
  'Concept Sketch':
      ', black and white technical drawing, annotation details, pencil strokes, concept sketch',
  'Crayon Drawing':
      ', crayon drawing',
  'Cursed Photo':
      ', cursed photo, creepy and unsettling, no context, bad photo, weird, nightmare fuel',
  'Cute 3D Icon':
      ', cute 3D icon, cartoon 3D icon, very cute shape, stylized render, soft lighting, soft gradient background',
  'Cute Anime':
      ', adorable, cute, kawaii, moe anime character portrait, very detailed',
  'Cute Figurine':
      ', figurine, modern animated style, octane render, chibi',
  'Cute Illustration':
      ', soft cute minimalist webcomic-style illustration, gentle bold line art, flat pastel colors, plain light background',
  'Digital Painting Icon':
      ', app logo icon, digital art pictogram icon, 8k, high resolution, best quality',
  'Disney Sketch':
      ', rough pencil sketch, loose character concept art sketch, black and white, pencil texture',
  'Drawn Anime':
      ', anime-style illustration, perfect clean lines, bold linework, cel shaded, screencap look',
  'Fantasy City Map':
      ', aerial view of a city, TTRPG city map, fantasy art, beautiful fantasy map',
  'Fantasy Landscape':
      ', fantasy matte painting, detailed, superb composition, vivid fantasy art',
  'Fantasy Painting':
      ', d&d, fantasy, highly detailed, digital painting, sharp focus, fantasy art, illustration, 8k',
  'Fantasy Portrait':
      ', d&d, fantasy, highly detailed, digital painting, sharp focus, character art, illustration, 8k',
  'Fantasy World Map':
      ', beautiful fantasy world map, crisp high-resolution artistic map, topographic terrain',
  'Flat Illustration':
      ', illustration, flat, 2D, vector art, crisp lines, 4k',
  'Flat Style Icon':
      ', creative icon, flat style icon, high resolution, crisp, beautiful color choice',
  'Flat Style Logo':
      ', flat-style logo design, minimal flat design, vector logo, plain background',
  'Franco-Belgian Comic':
      ', franco-belgian color comic panel, bande dessinee, intricate, detailed',
  'Furry - Cinematic':
      ', anthro, cinematic shot, dynamic lighting, sharp focus, fine details, 8k, HDR, film still, depth of field',
  'Furry - Drawn':
      ', anthro illustration, hand-drawn, bold linework, cel shaded, 4k, fine details',
  'Furry - Oil':
      ', anthro, crisp vibrant soft painterly digital art, volumetric lighting, crisp oil painting, depth of field',
  'Furry - Painted':
      ', anthro digital art, 4k, fine details',
  'Game Art Icon':
      ', game art icon, rpg ability/spell/item icon, digital art, very detailed, sharp, high resolution',
  'Illustration':
      ', breathtaking illustration, detailed',
  'Manga':
      ', hand-drawn manga, black and white, detailed manga art',
  'Medieval':
      ', medieval illuminated manuscript art, 16th century, high-resolution scan, detailed',
  'Neon Vintage Anime':
      ', neon vintage anime style, 90s anime style, anime art, 4k, high quality',
  'Nihonga Painting':
      ', japanese nihonga painting, ancient japanese painting, intricate, detailed',
  'Oil Painting - 70s Pulp':
      ', 1970s vintage pulp art, glossy pulp art, polished, restored, exquisite lighting and composition',
  'Oil Painting - Old':
      ', old oil painting, 19th century realist painting, rural scene',
  'Oil Painting - Realism':
      ', photorealistic oil painting, fine details, very detailed',
  'Old World Map':
      ', old world map, fantasy world map, highly detailed, map illustration, 8k',
  'Painted Pokemon':
      ', painterly digital creature concept art, 8k digital painting, incredible composition',
  'Painterly':
      ', painterly digital painting, visible painterly brush strokes',
  'Pencil':
      ', black and white pencil drawing, highly detailed, textured paper, pencil texture, sketch',
  'Soft Anime':
      ', anime masterpiece with soft lighting, gentle intricate style, highly detailed, pixiv, 4k',
  'Studio Ghibli':
      ', Studio Ghibli style artwork, film still, sharp, very detailed, high resolution, anime',
  'Tattoo Design':
      ', amazing tattoo design, breathtaking tattoo design',
  'Tintin Comic':
      ', color comic panel, ligne claire, franco-belgian style, high-resolution',
  'Traditional Japanese':
      ', ukiyo-e art style, traditional japanese masterpiece',
  'Vintage Anime':
      ', 1990s anime, vintage anime, 90s anime style, anime masterpiece, 4k, high quality',
  'Vintage Comic':
      ', comic book style art, drawing, 1940s 1950s, hand-drawn, color, high resolution',
  'Vintage Pulp Art':
      ', 1970s vintage pulp art, glossy pulp art, 8k, high resolution, best quality',
  'Waifu':
      ', waifu character portrait, 1girl, very high resolution, semi-realistic anime art',
  'YuGiOh Art':
      ', trading card monster art, painterly details, centered, amazing composition',
  'No Style': '',
};

const _shapeResolution = <String, String>{
  'Landscape': '768x512',
  'Portrait': '512x768',
  'Square': '512x512',
};

/// The example image in the perchance-ai-api docs. It must
/// never seat as a result — not via the JS poll, not via a
/// postMessage, and not via the Dart HTML parse (must-fix
/// 2026-12-26: the exclusion existed only in JS, so the Dart
/// parser could seat it and block the fallback lane).
const _exampleUploadHash = 'c31bbf6118cf25d3577330b0b363b889';

/// Negative sent to a generation lane. A typed negative goes
/// exactly as typed. An empty one must NOT go empty: the API
/// lane may then apply its own default negative ("NSFW,
/// nudity"), which silently clothes/filters an 18+ prompt and
/// seats that filtered image, so the unblocked embed lane
/// never runs. A plain quality negative is non-empty, blocks
/// nothing adult, and keeps 18+ unblocked (must-fix
/// 2026-12-26). The user's own field/history stay empty.
String _laneNegative(String negative) =>
    negative.isEmpty ? 'blurry, low quality' : negative;

/// Injected into the Perchance embed from load start (native
/// initJs, re-injected every poll):
/// 1. The embed's Content Safety setting lives in its own
///    localStorage as okayToShowNsfwUntil (website: change
///    settings -> Disable filter permanently + over-18 tick +
///    save). Setting it to a far-future time is exactly that
///    saved state, so 18+ images are never blocked by the PG-13
///    filter. It persists in the app WebView profile.
/// 2. A capture hook: when the generated <img> is in the page
///    (data:/blob:/https src, whichever the embed uses), it is
///    drawn to a canvas and its JPEG data URL is put in the DOM
///    as #slopOut, where the existing HTML parse reads it. This
///    does not depend on the embed exposing a data URL itself.
/// 3. #slopReady marks that injection ran (warm-up load).
/// 4. The plugin handshake: the embed posts readyForData to its
///    parent and waits for originNotify, then posts finished
///    {dataUrl} back. Loaded top-level there is no parent, so
///    this answers readyForData itself and captures finished.
///    Capture only takes data:/blob: images (or an https image
///    whose alt carries seed=, the finished marker) — a plain
///    https placeholder/example image must never be seated as
///    the result and block the real one (Retry on his phone).
///    Messages are only honoured from a perchance.org origin,
///    so another frame cannot seat its image in this tile.
const _embedInitJs = r'''
(function(){try{localStorage.okayToShowNsfwUntil='9999999999999';}catch(e){}
try{if(document.body&&!document.getElementById('slopReady')){var m=document.createElement('div');m.id='slopReady';m.textContent='slopReady';m.style.display='none';document.body.appendChild(m);}}catch(e){}
try{if(window.__slopCap)return;window.__slopCap=1;
function setOut(v){try{if(v&&v.indexOf('slopError:')!==0)v='slopDone:'+v;var d=document.getElementById('slopOut');if(!d){d=document.createElement('div');d.id='slopOut';d.style.display='none';document.body.appendChild(d);}if(v&&v.length>d.textContent.length)d.textContent=v;}catch(e){}}
function adCode(cb){if(window.__adCode){cb(window.__adCode);return;}try{fetch('https://perchance.org/api/getAccessCodeForAdPoweredStuff?__cacheBust='+Math.random(),{credentials:'include'}).then(function(r){return r.text();}).then(function(t){t=(t||'').trim();cb(/^[0-9a-f]{64}$/i.test(t)?t:'');}).catch(function(){cb('');});}catch(e){cb('');}}
var fid='';try{fid=JSON.parse(decodeURIComponent(location.hash.slice(1))).iframeId||'';}catch(e){}
var seen={},lastReq='',teSeq=0,progSeq=0,seq=0,doneF=0,tk2=0;
window.addEventListener('message',function(e){try{var d=e.data||{};
seq++;seen[d.type||typeof d]=(seen[d.type||typeof d]||0)+1;
if(d.type==='textEncoderRequest')lastReq=JSON.stringify(d).slice(0,300);
if(!/^https:\/\/([a-z0-9-]+\.)*perchance\.org$/.test(e.origin||''))return;
if(d.type==='finished')doneF=1;
else if(d.type==='textEncoderRequest'){if(!teSeq){teSeq=seq;setTimeout(function(){try{if(doneF||progSeq>teSeq)return;var tx=(document.body?document.body.innerText:'')||'';if(/generating|queue|waiting|%/.test(tx))return;setOut('slopError:textEncoder');}catch(e){}},4000);}}
else if(d.type&&d.type!=='readyForData')progSeq=seq;
if(d.type==='readyForData'&&fid)window.postMessage({type:'originNotify',frameId:fid},location.origin);
if(d.type==='finished'&&typeof d.dataUrl==='string'&&d.dataUrl.indexOf('data:image/')===0)setOut(d.dataUrl);
if(d.type==='plsGibAccessCodeForAdPoweredStuff')adCode(function(c){if(c)window.postMessage({type:'okayYouMayHaveCodeForAdPoweredStuff\u2661',code:c},location.origin);});
}catch(err){}});
setInterval(function(){try{tk2++;
var best=null,area=0,imgs=document.images;
for(var i=0;i<imgs.length;i++){var im=imgs[i],src=im.src||'';
var ok=src.indexOf('data:image/')===0||src.indexOf('blob:')===0||((im.alt||'').indexOf('seed=')>=0&&src.indexOf('https://')===0);
if(ok&&im.complete&&im.naturalWidth>=400){var a=im.naturalWidth*im.naturalHeight;if(a>area){area=a;best=im;}}}
if(best){var bs=best.src;
if(bs.indexOf('data:image/')===0||bs.indexOf('https://')===0){setOut(bs);return;}
fetch(bs).then(function(r){return r.blob();}).then(function(b){var fr=new FileReader();fr.onload=function(){setOut(fr.result);};fr.readAsDataURL(b);}).catch(function(){});
return;}
if(tk2%2)return;
var t=(document.body?document.body.innerText:'')||'';
if(t.indexOf('safety settings have blocked')>=0){setOut('slopError:blocked');return;}
var links=document.links||[];
for(var j=0;j<links.length;j++){if((links[j].href||'').indexOf('downloadTemporaryImage')>=0){setOut(links[j].href);return;}}
}catch(e){}},350);}catch(e){}})()
''';

/// API page injection. MUST stay under 4000 characters: the
/// native hiddenPage job cuts initJs at 4000 (take(4000) in
/// MainActivity.kt), and a cut script is a syntax error that
/// silently disables capture and the diag. Raw string, so no
/// Dart escapes; "__ID__" is replaced with this tile's id.
const _apiInitJsTpl = r'''
try{localStorage.okayToShowNsfwUntil='9999999999999';}catch(e){}
try{if(!document.getElementById('slopReady'))document.body.insertAdjacentHTML('beforeend','<div id=slopReady style=display:none>slopReady</div>');}catch(e){}
(function(){try{if(window.__sa)return;window.__sa=1;
var ID="__ID__",EX='c31bbf6118cf25d3577330b0b363b889',seen={},last='',ini={},tk=0,DG=/DIAG\[[\s\S]*?\]DIAG/g,AD="__AD__",NP=__NP__,progAt=0,t0=Date.now(),doneF=0;
function out(v){doneF=1;try{if(v&&v.indexOf('slopError:')!==0)v='slopDone:'+v;var d=document.getElementById('slopOut');if(!d){d=document.createElement('div');d.id='slopOut';d.style.display='none';document.body.appendChild(d);}if(v&&v.length>d.textContent.length)d.textContent=v;}catch(e){}}
function seat(u){if(typeof u==='string'&&u&&u.indexOf(EX)<0&&/^(https:\/\/|data:image\/)/.test(u))out(u);}
function pick(x,n){var r={ok:undefined,id:'',url:''};try{
if(typeof x==='string'){x=x.trim();var c=x.charAt(0);if(c==='{'||c==='[')try{return pick(JSON.parse(x),n+1);}catch(e){}
if(x.indexOf('https://')===0||x.indexOf('data:image/')===0)r.url=x;return r;}
if(!x||typeof x!=='object'||n>5)return r;
r.ok=x.ok;r.id=x.id;
var K=['url','imageUrl','src','image','dataUrl'];
for(var i=0;i<K.length;i++){var v=x[K[i]];if(typeof v==='string'&&(v.indexOf('https://')===0||v.indexOf('data:image/')===0)){r.url=v;break;}}
for(var k in x){var q=x[k];if((q&&typeof q==='object')||(typeof q==='string'&&/^\s*[\[{]/.test(q))){var m=pick(q,n+1);if(r.ok===undefined&&m.ok!==undefined)r.ok=m.ok;if(!r.id&&m.id)r.id=m.id;if(!r.url&&m.url)r.url=m.url;}}
}catch(e){}return r;}
window.addEventListener('message',function(e){try{var d=e.data,t=(d&&(d.type||d.api))||typeof d;seen[t]=(seen[t]||0)+1;
if(!/^https:\/\/([a-z0-9-]+\.)*perchance\.org$/.test(e.origin||''))return;
if(d&&d.type&&d.type!=='outputIframeBooted')progAt=Date.now();
if(d&&d.type==='plsGibAccessCodeForAdPoweredStuff'&&AD&&e.source)e.source.postMessage({type:'okayYouMayHaveCodeForAdPoweredStuff♡',code:AD},e.origin);
var o=d;if(typeof d==='string'){try{o=JSON.parse(d);}catch(x){o=null;}}
if(o&&typeof o==='object'){var g=pick(o,0);if((o.api==='perchance-image-api'||g.id===ID)&&(!g.id||g.id===ID)){if(g.ok===false)out('slopError:api');else seat(g.url);}}
last=(JSON.stringify(d)||'').slice(0,200);
}catch(err){}});
function scanText(tx){try{
if(tx.indexOf('safety settings have blocked')>=0){out('slopError:blocked');return 1;}
var at=tx.indexOf(ID);if(at<0)return 0;var w=tx.slice(Math.max(0,at-800),at+1200);
if(/"ok"\s*:\s*false/.test(w)){out('slopError:api');return 1;}
if(!/"ok"\s*:\s*true/.test(w))return 0;
var u=w.match(/https:\/\/[^\s"'<>\\]+/g)||[];
for(var i=0;i<u.length;i++)if(u[i].indexOf(EX)<0&&/uploads\.dev|\.(jpe?g|png|webp)/i.test(u[i])){out(u[i]);return 1;}
}catch(e){}return 0;}
function scanDoc(doc){try{var im=doc.images||[];
for(var i=0;i<im.length;i++){var s=im[i].src||'';if(!s||s.indexOf(EX)>=0)continue;
if(tk<=3){ini[s]=1;continue;}
if(!im[i].complete||im[i].naturalWidth<400)continue;
if(s.indexOf('data:image/')===0||((im[i].alt||'').indexOf('seed=')>=0&&s.indexOf('https://')===0)||(s.indexOf('uploads.dev/')>=0&&!ini[s])){out(s);return 1;}}
}catch(e){}return 0;}
setInterval(function(){try{tk++;
if(NP&&!doneF&&!progAt&&Date.now()-t0>NP*1000){out('slopError:noprogress');return;}
if(scanDoc(document))return;
if(tk%2)return;
var tx=((document.body?document.body.innerText:'')||'').replace(DG,' '),al=tx;
if(tk%8===0){try{al=(tx+' '+document.body.textContent).replace(DG,' ');}catch(e){}
var dg=document.getElementById('slopDiag');if(!dg){document.body.insertAdjacentHTML('beforeend','<div id=slopDiag style=display:none></div>');dg=document.getElementById('slopDiag');}
dg.textContent='DIAG[msgs='+JSON.stringify(seen)+' last='+last.slice(0,200)+']DIAG';}
scanText(al);
}catch(e){}},350);}catch(e){}})()
''';

/// Debug probe inside the parent page: what the embed iframe shows
/// and which messages it sent. Written into the page body as
/// DIAG[...]DIAG so a failed tile can show why (Ruposh 2026-12-26).
const _parentDiagJs = r'''
var seen={},lastReq='';window.addEventListener('message',function(e){try{var t=(e.data&&e.data.type)||typeof e.data;seen[t]=(seen[t]||0)+1;if(t==='textEncoderRequest')lastReq=JSON.stringify(e.data).slice(0,300);}catch(x){}});
setInterval(function(){try{var s='';try{var w=iframe.contentWindow;var dc=w.document;s='href='+String(w.location.href).slice(0,50)+' title='+(dc.title||'')+' text='+((dc.body&&dc.body.innerText)||'').split('\n').join(' ').slice(0,240);}catch(e){s='iframe unreadable: '+e;}
var d=document.getElementById('slopDiag');if(!d){d=document.createElement('div');d.id='slopDiag';document.body.appendChild(d);}d.style.cssText='display:block;color:#fff;font:10px monospace';
d.textContent='DIAG[msgs='+JSON.stringify(seen)+' req='+lastReq+' | '+s+']DIAG';}catch(e){}},1500);
''';

/// Per-tile diagnostic bucket. All tiles generate in
/// parallel now, so diag text must never be shared state:
/// one tile's failure text in another tile's Retry box
/// would send Ruposh chasing the wrong lane.
class _SlopDiag {
  String acc = '';
  String fetch = '';
  bool apiTooLong = false;
}

class _SlopTile {
  Uint8List? bytes;
  bool failed = false;
  bool active = false;
  int? seed;
  String diag = '';
}

class _SlopHistory {
  _SlopHistory(this.prompt, this.negative, this.style, this.shape,
      this.count, this.at);
  final String prompt, negative, style, shape;
  final int count, at;
  Map<String, Object?> toJson() => {
        'p': prompt, 'n': negative, 's': style, 'h': shape,
        'c': count, 't': at,
      };
  static _SlopHistory? fromJson(Object? j) {
    if (j is! Map) return null;
    final prompt = '${j['p'] ?? ''}'.trim();
    if (prompt.isEmpty) return null;
    return _SlopHistory(
      prompt,
      '${j['n'] ?? ''}',
      _styles.contains(j['s']) ? '${j['s']}' : 'Cinematic',
      _shapes.contains(j['h']) ? '${j['h']}' : 'Landscape',
      _counts.contains(j['c']) ? j['c'] as int : 6,
      j['t'] is int ? j['t'] as int : 0,
    );
  }
}

class _AiSlopScreenState extends State<AiSlopScreen>
    with SingleTickerProviderStateMixin {
  final _prompt = TextEditingController();
  final _negative = TextEditingController();
  String _style = 'Cinematic';
  String _shape = 'Landscape';
  int _count = 6;
  bool _negativeOpen = false;
  String _shot = 'None';
  String _color = 'None';
  String _effect = 'None';
  String _genre = 'None';
  double _guidance = 7;
  final _seedCtl = TextEditingController();
  int? _fixedSeed;
  double _lastGuidance = 7;
  bool _generating = false;
  List<_SlopTile> _tiles = const [];
  int _genSeq = 0;
  String _lastPrompt = '';
  String _lastNegative = '';
  String _lastResolution = '768x512';
  String _lastShape = 'Landscape';
  String _lastRawPrompt = '';
  int _current = 0;
  static bool _embedWarmed = false;
  static Future<void>? _warmFuture;
  static Future<String>? _adFuture;
  static final HttpClient _imgClient = HttpClient()
    ..connectionTimeout = const Duration(seconds: 15);
  static String _adCode = '';
  static int _adCodeAt = 0;

  /// Perchance's own page only hands the embed its access code
  /// (getAccessCodeForAdPoweredStuff) when an ad is showing, so a
  /// bare parent never gets one and the embed waits forever. The
  /// code is fetched here the way a browser does (WebView, same
  /// origin, no CORS) and handed to the embed, cached ~8 min
  /// (valid ~10).
  Future<String> _getAdCode() {
    final now = DateTime.now().millisecondsSinceEpoch;
    if (_adCode.isNotEmpty && now - _adCodeAt < 8 * 60 * 1000) {
      return Future.value(_adCode);
    }
    // Parallel tiles share one access-code fetch instead
    // of stampeding it. Prefetched on prompt tap / warm /
    // Generate so it never queues behind generation tiles.
    return _adFuture ??= _fetchAdCode().whenComplete(() {
      _adFuture = null;
    });
  }

  Future<String> _fetchAdCode() async {
    final bust = DateTime.now().millisecondsSinceEpoch;
    final html = await nativeHiddenPage(
        'https://perchance.org/api/getAccessCodeForAdPoweredStuff'
        '?__cacheBust=$bust',
        waitFor: 'slopReady',
        timeoutSec: 15,
        // Priority marker: native queue runs this ahead of
        // queued generation/warm jobs when a slot frees;
        // queueSec keeps it alive while slots are busy.
        queueSec: 60,
        initJs: '/*slopPrio*/$_embedInitJs');
    final m = html == null
        ? null
        : RegExp(r'(?<![0-9a-fA-F])[0-9a-fA-F]{64}(?![0-9a-fA-F])')
            .firstMatch(html);
    if (m != null) {
      _adCode = m.group(0)!;
      // Stamp at completion, not fetch start: the 8-min
      // cache window is measured from when the code
      // actually arrived (valid ~10 min).
      _adCodeAt = DateTime.now().millisecondsSinceEpoch;
      return _adCode;
    }
    // Never hand out an expired code on fetch failure:
    // a stale code only stalls the embed handshake.
    return '';
  }

  /// Fresh cached ad code for a lane starting right now,
  /// or '' (lane proceeds unblocked; its own fetch /
  /// Perchance runtime may still answer). Kicks a
  /// prefetch for the next attempt/tile. Never blocks
  /// generation on the ad fetch.
  String _cachedAdCode() {
    final now = DateTime.now().millisecondsSinceEpoch;
    if (_adCode.isNotEmpty && now - _adCodeAt < 8 * 60 * 1000) {
      return _adCode;
    }
    _kickAd();
    return '';
  }

  void _kickAd() {
    _getAdCode().then((_) {}, onError: (Object _) {});
  }

  void _kickWarm() {
    _warmEmbed().then((_) {}, onError: (Object _) {});
  }

  /// _generating clears only when every tile settled, so
  /// a Retry running past the batch end keeps the header
  /// honest and the last tile (batch or retry) unlocks it.
  void _settleGenerating(int seq) {
    if (!mounted || seq != _genSeq) return;
    if (_generating &&
        _tiles.every((t) => t.bytes != null || t.failed)) {
      setState(() => _generating = false);
    }
    _syncWave();
  }
  List<_SlopHistory> _history = const [];
  bool _savingAll = false;
  // NOT repeating from birth: an always-ticking controller
  // schedules a frame every vsync (120Hz on Ruposh's phone)
  // even with nothing generating, and the painter it drove
  // starved the very WebViews doing the generation.
  // _syncWave runs it only while a tile is generating.
  late final AnimationController _wave = AnimationController(
      vsync: this, duration: const Duration(milliseconds: 3600));

  void _syncWave() {
    final busy = _generating || _tiles.any((t) => t.active);
    if (busy && !_wave.isAnimating) {
      _wave.repeat();
    } else if (!busy && _wave.isAnimating) {
      _wave.stop();
    }
  }

  @override
  void initState() {
    super.initState();
    _loadHistory();
  }

  Future<void> _loadHistory() async {
    try {
      final raw = await getPref('aiSlopHistory');
      if (raw == null || raw.isEmpty || !mounted) return;
      final list = jsonDecode(raw);
      if (list is! List) return;
      final loaded = <_SlopHistory>[];
      for (final j in list) {
        final h = _SlopHistory.fromJson(j);
        if (h != null) loaded.add(h);
        if (loaded.length >= 30) break;
      }
      setState(() => _history = loaded);
    } catch (_) {}
  }

  void _persistHistory() {
    setState(() {});
    setPref('aiSlopHistory',
        jsonEncode([for (final h in _history) h.toJson()]));
  }

  void _remember(String prompt, String negative) {
    final entry = _SlopHistory(prompt, negative, _style, _shape,
        _count, DateTime.now().millisecondsSinceEpoch);
    _history = [
      entry,
      for (final h in _history)
        if (!(h.prompt == prompt &&
            h.negative == negative &&
            h.style == _style &&
            h.shape == _shape))
          h,
    ].take(30).toList();
    _persistHistory();
  }

  void _reuse(_SlopHistory h) {
    setState(() {
      _prompt.text = h.prompt;
      _negative.text = h.negative;
      _negativeOpen = h.negative.isNotEmpty;
      _style = h.style;
      _shape = h.shape;
      _count = h.count;
    });
    _kickWarm();
    _kickAd();
  }

  @override
  void dispose() {
    _genSeq++;
    _wave.dispose();
    _prompt.dispose();
    _negative.dispose();
    _seedCtl.dispose();
    super.dispose();
  }

  void _generate() {
    // Not locked while a batch runs: a stuck tile must
    // never freeze Generate for minutes. A new tap bumps
    // _genSeq, discarding the old batch's results (its
    // native jobs end at their caps / queue expiry).
    if (_prompt.text.trim().isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
          content: Text('Describe what you want to see first')));
      return;
    }
    final prompt = _prompt.text.trim();
    final negative = _negative.text.trim();
    // The embed payload rides in the URL hash; the native hidden
    // page refuses URLs over 8192 chars, which would fail every
    // tile silently. Say so instead.
    if (prompt.length + negative.length > 4000) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
          content: Text('Prompt too long — ektu chhoto koro')));
      return;
    }
    final styled = prompt +
        (_shots[_shot] ?? '') +
        (_colors[_color] ?? '') +
        (_effects[_effect] ?? '') +
        (_genres[_genre] ?? '') +
        (_styleSuffix[_style] ?? '');
    _fixedSeed = int.tryParse(_seedCtl.text.trim());
    _lastGuidance = _guidance;
    final resolution = _shapeResolution[_shape] ?? '768x512';
    _lastRawPrompt = prompt;
    _remember(prompt, negative);
    _lastPrompt = styled;
    _lastNegative = negative;
    _lastResolution = resolution;
    _lastShape = _shape;
    final seq = ++_genSeq;
    setState(() {
      _generating = true;
      _current = 0;
      _tiles = [for (var i = 0; i < _count; i++) _SlopTile()];
    });
    _syncWave();
    _kickWarm();
    _kickAd();
    _runGenerate(seq, styled, negative, resolution);
  }

  /// ALL tiles in parallel (Ruposh 2026-12-27: still slow).
  /// Native runs 4 Ai Slop pages at once (MainActivity
  /// hpPump: slop jobs may take a 4th slot, other callers
  /// keep the old 3), queueing the rest — page load, verify
  /// and Perchance's own queue overlap instead of stacking
  /// tile after tile. queueSec tells the Dart bridge how
  /// long this tile may legitimately wait for a native
  /// slot (waves of 4) so a queued tile is not timed out
  /// by Dart while native is still going to run it.
  /// Warm-up is NOT awaited here any more: it starts on
  /// prompt tap (while typing), and awaiting it put two
  /// page loads in front of tile 1 whenever it had not
  /// finished — each tile lane injects the safety setting
  /// itself, so a late warm-up is not fatal.
  Future<void> _runGenerate(int seq, String prompt, String negative,
      String resolution) async {
    await Future.wait([
      for (var i = 0; i < _tiles.length; i++)
        _genOne(seq, i, prompt, negative, resolution,
            queueSec: (i ~/ 4) * 50 + 15),
    ]);
    if (!mounted || seq != _genSeq) return;
    _settleGenerating(seq);
    final ok = _tiles.where((t) => t.bytes != null).length;
    if (ok == 0) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
          content: Text(
              'Generate হলো না — VPN off / line check করে আবার try করো')));
    }
  }

  /// First generate per app session: load the embed once so the
  /// injected safety setting (filter disabled permanently) is
  /// saved in the WebView profile before the first real image,
  /// exactly like saving it on the website. Later tiles also
  /// inject it, so a failed warm-up is not fatal.
  Future<void> _warmEmbed() async {
    if (_embedWarmed) return;
    // Shared in-flight warm-up: prompt-focus warm and a fast
    // Generate tap join the same loads, never double them.
    await (_warmFuture ??= _doWarm());
    // A failed warm-up retries on the next generate instead
    // of leaving 18+ filtered all session (must-fix
    // 2026-12-26); only success is remembered.
    if (!_embedWarmed) _warmFuture = null;
  }

  Future<void> _doWarm() async {
    // Both loads in parallel. The embed load seats the
    // safety setting on the embed's OWN origin
    // (image-generation.perchance.org); the second load
    // warms the ACTUAL A1 lane page (perchance-ai-api:
    // Cloudflare clearance + runtime assets), not the
    // homepage. slopWarm marker = lowest native queue
    // priority, so warm jobs never take a slot ahead of
    // queued generation; images are blocked natively for
    // waitFor slopReady jobs. Ad code prefetches here too.
    _kickAd();
    final results = await Future.wait([
      nativeHiddenPage('https://image-generation.perchance.org/embed',
          waitFor: 'slopReady',
          timeoutSec: 12,
          queueSec: 45,
          initJs: '/*slopWarm*/$_embedInitJs'),
      nativeHiddenPage('https://perchance.org/perchance-ai-api',
          waitFor: 'slopReady',
          timeoutSec: 12,
          queueSec: 45,
          initJs: '/*slopWarm*/${_apiInitJs('warm0', '', 0)}'),
    ]);
    // Honest warm: native returns page text at timeout
    // even when slopReady never appeared.
    if (results[0]?.contains('slopReady') ?? false) {
      _embedWarmed = true;
    }
  }

  Future<void> _genOne(int seq, int index, String prompt,
      String negative, String resolution,
      {int queueSec = 0}) async {
    // Attempt 1 is Perchance's official Image API page
    // (perchance.org/perchance-ai-api) loaded top-level.
    // Phone diag 2026-12-26 proved the
    // bare embed now posts a textEncoderRequest to its parent
    // and dies ("this page didn't answer in time") when nobody
    // answers — that answer comes from Perchance's own page
    // runtime, which the API page carries and our fake parent
    // does not. Inside the API page the full website hierarchy
    // (runtime -> sandbox -> embed) runs, so textEncoder, the
    // ad code and Turnstile are all handled by Perchance
    // itself, and the result comes back as a permanent
    // uploads.dev URL / postMessage.
    // Attempt 2 is the previous embed-in-our-parent lane, kept
    // as fallback (it is the lane with the 18+ safety setting
    // seated in the embed's own localStorage).
    final diag = _SlopDiag();
    if (mounted && seq == _genSeq) {
      setState(() => _tiles[index].active = true);
      _syncWave();
    }
    // Speed3 failure path: A1 (proven lane) retries with a
    // fresh id/seed instead of one 80s hang + 70s dead A2.
    // A1 cap 45s/attempt, JS no-progress abort 28s (42s on
    // the last A1, for a slow-but-working queue), A2 only
    // as last resort capped 20s with 4s textEncoder
    // fail-fast. Overall tile deadline (wave-aware: later
    // waves legitimately queue for a native slot first) —
    // a tile can never spin forever; Retry stays usable.
    final wave = queueSec <= 0
        ? 0
        : ((queueSec - 15) ~/ 50).clamp(0, 3);
    final deadline =
        DateTime.now().add(Duration(seconds: 100 + wave * 55));
    final maxA1 = wave == 0 ? 3 : 2;
    for (var attempt = 0; attempt <= maxA1; attempt++) {
      final remaining =
          deadline.difference(DateTime.now()).inSeconds;
      if (remaining < 12) break;
      final isA2 = attempt == maxA1;
      var cap = isA2 ? 20 : 45;
      if (cap > remaining) cap = remaining;
      final noProg = attempt < maxA1 - 1 ? 28 : 42;
      final seed = _fixedSeed != null
          ? (_fixedSeed! + index).abs() % 2000000000
          : math.Random().nextInt(1000000000);
      Uint8List? bytes;
      try {
        final lane = isA2
            ? _perchanceImage(prompt, negative, resolution,
                seed, diag, queueSec, cap)
            : _perchanceApiImage(prompt, negative, resolution,
                seed, diag, queueSec, cap, noProg);
        bytes = await lane.timeout(Duration(seconds: remaining),
            onTimeout: () => null);
      } catch (e) {
        // One tile throwing must not wedge the parallel
        // batch or leave _generating stuck on.
        diag.acc += 'lane error: $e\n';
      }
      // Prompt too long for the A1 URL: retrying A1 would
      // fail instantly every time — go straight to A2.
      if (bytes == null && diag.apiTooLong && !isA2) {
        attempt = maxA1 - 1;
        continue;
      }
      if (!mounted || seq != _genSeq) return;
      if (bytes != null) {
        // (wave stops via _syncWave after the setState)
        setState(() {
          _tiles[index].bytes = bytes;
          _tiles[index].failed = false;
          _tiles[index].active = false;
          _tiles[index].seed = seed;
          _current = _tiles
              .where((t) => t.bytes != null || t.failed)
              .length
              .clamp(0, _tiles.length - 1);
        });
        _settleGenerating(seq);
        return;
      }
    }
    if (!mounted || seq != _genSeq) return;
    setState(() {
      _tiles[index].failed = true;
      _tiles[index].active = false;
      _tiles[index].diag = diag.acc;
      _current = _tiles
          .where((t) => t.bytes != null || t.failed)
          .length
          .clamp(0, _tiles.length - 1);
    });
    _settleGenerating(seq);
  }

  /// Official Image API lane: perchance.org/perchance-ai-api
  /// with prompt/negativePrompt/resolution/guidanceScale/seed/
  /// format=json/id, loaded top-level like a browser visit.
  /// The API page's own runtime answers the embed's
  /// textEncoderRequest / ad-code / Turnstile steps that our
  /// fake parent cannot, and shows the result as JSON with a
  /// permanent uploads.dev URL.
  Future<Uint8List?> _perchanceApiImage(
      String prompt,
      String negative,
      String resolution,
      int seed,
      _SlopDiag diag,
      int queueSec,
      int timeoutSec,
      int noProgSec) async {
    final id = 'slop${math.Random().nextInt(1 << 30)}';
    final guidance = _lastGuidance == _lastGuidance.roundToDouble()
        ? '${_lastGuidance.toInt()}'
        : '$_lastGuidance';
    final url = Uri.https('perchance.org', '/perchance-ai-api', {
      'prompt': prompt,
      'negativePrompt': _laneNegative(negative),
      'resolution': resolution,
      'guidanceScale': guidance,
      'seed': '$seed',
      'format': 'json',
      'id': id,
    }).toString();
    if (url.length > 7500) {
      diag.acc += 'A1(api): prompt too long for API lane\n';
      diag.apiTooLong = true;
      return null;
    }
    // Top-level, NOT iframed in a fake parent (fix4, phone
    // diag 2026-12-26: A1 msgs={} — the API iframe inside
    // our loadDataWithBaseURL parent sent the parent no
    // message at all and never generated; A2's bare embed
    // dies on textEncoderRequest, which only Perchance's
    // own page runtime answers). Visiting the API URL
    // top-level is the plain browser visit the docs show:
    // the page's own runtime -> sandbox -> embed hierarchy
    // runs for real, answers textEncoder/ad-code/Turnstile
    // itself, and shows the result JSON (ok/id/url) in the
    // page, where _apiInitJs seats it. No framing, no
    // spoofed origin, no parent handshake to fake.
    final html = await nativeHiddenPage(url,
        waitFor: 'slopDone:',
        timeoutSec: timeoutSec,
        queueSec: queueSec,
        // Prefetched ad code injected so the ad-powered
        // gate can be answered even when no ad renders in
        // the hidden page (empty = runtime's own flow).
        initJs: _apiInitJs(id, _cachedAdCode(), noProgSec));
    if (html == null) {
      diag.acc += 'A1(api): no page returned\n';
      return null;
    }
    final img = await _imageFromEmbedHtml(html, tileId: id, diag: diag);
    if (img == null) {
      final m = RegExp(r'DIAG\[(.*?)\]DIAG', dotAll: true).firstMatch(html);
      var t = m != null ? m.group(1)! : html;
      t = t.replaceAll(RegExp(r'\s+'), ' ').trim();
      if (t.length > 700) t = t.substring(0, 700);
      diag.acc += 'A1(api): $t\n';
      if (diag.fetch.isNotEmpty) diag.acc += '$diag.fetch\n';
    }
    return img;
  }

  /// Injected into the top-level API page. Three result
  /// channels, because the top document's innerText alone is
  /// unproven: the generator output lives in a cross-origin
  /// sandbox iframe, so its JSON may never reach the top
  /// page text (verify 2026-12-26, must-fix 3).
  ///  1. postMessage: the official API channel. A result
  ///     message ({result:{id,ok,url}} or flat {id,ok,url},
  ///     object or JSON string) seats only from a
  ///     perchance.org origin AND with this tile's exact
  ///     random id — another frame/tile can never seat here.
  ///  2. Page/iframe text: this tile's own id + "ok":true +
  ///     uploads.dev URL in one bounded window (top innerText
  ///     and textContent, plus any same-origin readable
  ///     iframe; cross-origin sandbox throws and is skipped).
  ///     Docs/example content carries a null id and the
  ///     example hash, so it can never seat.
  ///  3. Image capture: a finished <img> (data:/blob:, or
  ///     https with the seed= alt marker, or a NEW
  ///     uploads.dev image that was not in the first-ticks
  ///     docs snapshot) or a downloadTemporaryImage link, in
  ///     the top document or a readable iframe.
  /// Seats slopDone:<url>, slopError: on ok:false / blocked,
  /// and keeps a visible #slopDiag (href/title/text + message
  /// types seen) so a failed tile shows why, not silence.
  /// The diag text is stripped before scanning, so a rejected
  /// message copied into the diag can never seat via channel 2.
  String _apiInitJs(String id, String ad, int noProgSec) {
    final idJson = jsonEncode(id).replaceAll('<', r'\u003c');
    // Ad code is validated 64-hex before caching; anything
    // else injects empty rather than breaking the script.
    final safeAd =
        RegExp(r'^[0-9a-fA-F]{64}$').hasMatch(ad) ? ad : '';
    return _apiInitJsTpl
        .replaceFirst('"__ID__"', idJson)
        .replaceFirst('__AD__', safeAd)
        .replaceFirst('__NP__', '$noProgSec');
  }

  Future<Uint8List?> _perchanceImage(
      String prompt,
      String negative,
      String resolution,
      int seed,
      _SlopDiag diag,
      int queueSec,
      int timeoutSec) async {
    final rnd = math.Random();
    final iframeId = 'slop${rnd.nextInt(1 << 30)}';
    final payload = <String, Object?>{
      'saveChannel': 'ai-photo-generator',
      'saveTitle': prompt.length > 80 ? prompt.substring(0, 80) : prompt,
      'saveDescription': '',
      'prompt': prompt,
      'negativePrompt': _laneNegative(negative),
      'seed': seed,
      'resolution': resolution,
      'guidanceScale': _lastGuidance,
      'defaultGuidanceScale': 7,
      'requestId': '${rnd.nextDouble()}',
      'iframeId': iframeId,
      'hideGalleryButtons': true,
    };
    final url = 'https://image-generation.perchance.org/embed#'
        '${Uri.encodeComponent(jsonEncode(payload))}';
    // waitFor is the slopDone: marker our capture hook prefixes
    // to a seated result (data URL or https URL alike), never a
    // bare 'data:image' string the embed's own script text can
    // contain. An https result now ends the job at once instead
    // of waiting out the whole timeout.
    // Last resort only, capped by the tile deadline
    // (<=20s) with a 4s textEncoder fail-fast in the
    // parent/embed JS: the old 70s burn on a structurally
    // dead lane is gone. Ad code from the prefetch cache;
    // never block this lane queueing behind an ad fetch
    // (parent/embed fetch fallback remains).
    final ad = _cachedAdCode();
    final initJs = ad.isEmpty
        ? _embedInitJs
        : 'window.__adCode=${jsonEncode(ad)};$_embedInitJs';
    final html = await nativeHiddenPage(url,
        waitFor: 'slopDone:',
        timeoutSec: timeoutSec,
        queueSec: queueSec,
        initJs: initJs,
        html: _parentHtml(payload, ad),
        baseUrl: 'https://image-generation.perchance.org/');
    final tag = 'A2(embed,ad:${ad.isEmpty ? 'none' : 'ok'})';
    if (html == null) {
      diag.acc += '$tag: no page returned\n';
      return null;
    }
    final img = await _imageFromEmbedHtml(html, tileId: iframeId, diag: diag);
    if (img == null) {
      final m = RegExp(r'DIAG\[(.*?)\]DIAG', dotAll: true).firstMatch(html);
      var t = m != null ? m.group(1)! : html;
      t = t.replaceAll(RegExp(r'\s+'), ' ').trim();
      if (t.length > 700) t = t.substring(0, 700);
      diag.acc += '$tag: $t\n';
      if (diag.fetch.isNotEmpty) diag.acc += '$diag.fetch\n';
    }
    return img;
  }

  /// Parent page for the embed iframe, served (native
  /// loadDataWithBaseURL) from the embed's own origin so the
  /// parent can set the embed's safety setting in the shared
  /// localStorage before the iframe is created, answer its
  /// readyForData with originNotify like the plugin does, and
  /// receive the finished {dataUrl} message. Same-origin also
  /// lets it read the iframe DOM as a fallback (finished img /
  /// download link / blocked text) if the message never comes.
  String _parentHtml(Map<String, Object?> payload, String adCode) {
    final adJson = jsonEncode(adCode).replaceAll('<', r'\u003c');
    final json = jsonEncode(payload)
        .replaceAll('<', r'\u003c')
        .replaceAll('\u2028', r'\u2028')
        .replaceAll('\u2029', r'\u2029');
    return '<!doctype html><html><head><meta name="viewport" '
        'content="width=device-width,initial-scale=1"></head>'
        '<body style="margin:0;background:#111"><script>'
        "try{localStorage.okayToShowNsfwUntil='9999999999999';}catch(e){}"
        'var payload=$json;var fid=payload.iframeId;'
        'function setOut(v){try{if(v&&v.indexOf("slopError:")!==0)'
        'v="slopDone:"+v;var d=document.getElementById("slopOut");'
        'if(!d){d=document.createElement("div");d.id="slopOut";'
        'd.style.display="none";document.body.appendChild(d);}'
        'if(v&&v.length>d.textContent.length)d.textContent=v;}catch(e){}}'
        'var AD=$adJson;var teSeq=0,progSeq=0,seq=0,doneF=0;'
        'function adCode(cb){if(AD){cb(AD);return;}try{fetch("https://perchance.org/api/getAccessCodeForAdPoweredStuff?__cacheBust="+Math.random(),'
        '{credentials:"include"}).then(function(r){return r.text();}).then(function(t){t=(t||"").trim();'
        'cb(/^[0-9a-f]{64}\$/i.test(t)?t:"");}).catch(function(){cb("");});}catch(e){cb("");}}'
        'var iframe=document.createElement("iframe");'
        'iframe.style.cssText="width:100vw;height:100vh;border:0;display:block";'
        'iframe.setAttribute("allow","cross-origin-isolated; autoplay; encrypted-media");'
        'window.addEventListener("message",function(e){try{'
        'if(e.origin!=="https://image-generation.perchance.org")return;'
        'var d=e.data||{};seq++;'
        'if(d.type==="finished")doneF=1;'
        'else if(d.type==="textEncoderRequest"){if(!teSeq){teSeq=seq;'
        'setTimeout(function(){try{if(doneF||progSeq>teSeq)return;'
        'var tx="";try{tx=iframe.contentWindow.document.body.innerText||"";}catch(e){}'
        'if(/generating|queue|waiting|%/.test(tx))return;'
        'setOut("slopError:textEncoder");}catch(e){}},4000);}}'
        'else if(d.type&&d.type!=="readyForData")progSeq=seq;'
        'if(d.type==="readyForData"&&iframe.contentWindow)'
        'iframe.contentWindow.postMessage({type:"originNotify",frameId:fid},e.origin);'
        'if(d.type==="finished"&&e.source===iframe.contentWindow'
        '&&typeof d.dataUrl==="string"'
        '&&d.dataUrl.indexOf("data:image/")===0)setOut(d.dataUrl);'
        // Best-effort textEncoder answer: if the request
        // carries plain text, return its UTF-8 bytes under
        // every plausible field name. If it wants a CLIP
        // embedding instead, only Perchance's runtime can
        // compute it — that is why A1 (real runtime) is the
        // main lane and this stays a fallback; the diag
        // req= payload shows the exact shape on failure.
        'if(d.type==="textEncoderRequest"&&iframe.contentWindow){'
        'var tx=d.text||d.prompt||d.input||d.value||"";'
        'if(typeof tx==="string"&&tx){try{'
        'var by=Array.from(new TextEncoder().encode(tx));'
        'iframe.contentWindow.postMessage({type:"textEncoderResponse",'
        'id:d.id,frameId:fid,bytes:by,encoded:by,result:by,text:tx},e.origin);'
        '}catch(x){}}}'
        'if(d.type==="plsGibAccessCodeForAdPoweredStuff")adCode(function(c){'
        'if(c&&iframe.contentWindow)iframe.contentWindow.postMessage('
        '{type:"okayYouMayHaveCodeForAdPoweredStuff♡",code:c},e.origin);});'
        '}catch(err){}});'
        'iframe.src="https://image-generation.perchance.org/embed#"'
        '+encodeURIComponent(JSON.stringify(payload));'
        'document.body.appendChild(iframe);'
        'var chalTicks=0;'
        'setInterval(function(){try{var w=iframe.contentWindow;if(!w)return;'
        'try{w.localStorage.okayToShowNsfwUntil="9999999999999";}catch(e){}'
        'var doc=w.document;if(!doc||!doc.body)return;'
        'if(/just a moment|checking (your )?browser/i.test(doc.title||""))'
        '{if(++chalTicks>40)setOut("slopError:challenge");return;}chalTicks=0;'
        'var imgs=doc.images,best=null,area=0;'
        'for(var i=0;i<imgs.length;i++){var im=imgs[i],src=im.src||"";'
        'var ok=src.indexOf("data:image/")===0||src.indexOf("blob:")===0'
        '||((im.alt||"").indexOf("seed=")>=0&&src.indexOf("https://")===0);'
        'if(ok&&im.complete&&im.naturalWidth>=400)'
        '{var a=im.naturalWidth*im.naturalHeight;if(a>area){area=a;best=im;}}}'
        'if(best){var bs=best.src;'
        'if(bs.indexOf("data:image/")===0||bs.indexOf("https://")===0){setOut(bs);return;}'
        'fetch(bs).then(function(r){return r.blob();})'
        '.then(function(b){var fr=new FileReader();'
        'fr.onload=function(){setOut(fr.result);};fr.readAsDataURL(b);})'
        '.catch(function(){});return;}'
        'var t=doc.body.innerText||"";'
        'if(t.indexOf("safety settings have blocked")>=0)'
        '{setOut("slopError:blocked");return;}'
        'var links=doc.links||[];'
        'for(var j=0;j<links.length;j++)'
        'if((links[j].href||"").indexOf("downloadTemporaryImage")>=0)'
        '{setOut(links[j].href);return;}'
        '}catch(e){}},700);'
        '$_parentDiagJs'
        '</script></body></html>';
  }

  /// Seated-only result parse (must-fix 3).
  ///
  /// The native Ai Slop probe does NOT return markup: it
  /// returns TEXT — #slopOut's textContent, then ' slopReady',
  /// then a body innerText snippet (docs/diag text). The old
  /// id="slopOut" regex therefore never matched, and the
  /// fallback scanned that whole body text, seating the
  /// first unmarked uploads.dev URL in the docs snippet as
  /// this tile's image (success shown, fallback lane never
  /// ran). Whole-body scanning is gone. A result seats ONLY
  /// from one of:
  ///  1. a seated #slopOut payload in markup shape, or
  ///  2. a slopDone: marker whose IMMEDIATE token is the
  ///     payload (data URL / https URL) — that token alone
  ///     is parsed, never the body text after it, or
  ///  3. a result JSON carrying this tile's own [tileId]
  ///     with "ok":true and an uploads.dev URL inside the
  ///     same bounded window around the id.
  /// An unmarked uploads.dev URL anywhere else in the body
  /// (docs example or any other docs image) never seats:
  /// null here sends the tile to the fallback lane / honest
  /// failure. The docs example hash is excluded on every
  /// path. A seated slopError: returns null at once.
  Future<Uint8List?> _imageFromEmbedHtml(String html,
      {String tileId = '', required _SlopDiag diag}) async {
    // 1. Markup shape: seated #slopOut payload alone.
    final seated =
        RegExp(r'id="slopOut"[^>]*>([^<]*)<').firstMatch(html)?.group(1)?.trim();
    if (seated != null && seated.isNotEmpty) {
      if (seated.startsWith('slopError:')) return null;
      if (seated.startsWith('slopDone:')) {
        final payload = seated.substring('slopDone:'.length).trim();
        if (payload.contains(_exampleUploadHash)) return null;
        return _imageFromPayload(payload, diag);
      }
      // Seated div with anything else is not a result.
      return null;
    }
    // 2. Text-probe shape: slopDone:<token> seated payload.
    // A quoted occurrence is script text ("slopDone:"+v),
    // never a seated result; its following token is not a
    // data/https payload either, so it is skipped twice over.
    for (final m
        in RegExp(r'(?<![\w\x22\x27])slopDone:').allMatches(html)) {
      final rest = html.substring(m.end);
      final token = RegExp(
              r'^(data:image/(?:jpeg|jpg|png|webp);base64,[A-Za-z0-9+/=]+|https://[^\s\x22\x27<>]+)')
          .firstMatch(rest)
          ?.group(1);
      if (token == null || token.isEmpty) continue;
      if (token.contains(_exampleUploadHash)) return null;
      return _imageFromPayload(token, diag);
    }
    // Seated failure in text shape: fail honest, next lane.
    if (RegExp(r'(?<![\w\x22\x27])slopError:').hasMatch(html)) {
      return null;
    }
    // 3. Own-tile-id result JSON (JS poll missed it, native
    // returned the body at the cap). The id is random per
    // tile, so docs text cannot carry it; the URL must sit
    // in the same JSON window, ok must be true, and an
    // ok:false for this id is a failure, never a seat.
    if (tileId.isNotEmpty) {
      final at = html.indexOf(tileId);
      if (at >= 0) {
        final lo = at - 600 < 0 ? 0 : at - 600;
        final hi =
            at + tileId.length + 600 > html.length
                ? html.length
                : at + tileId.length + 600;
        final window = html.substring(lo, hi);
        if (RegExp(r'"ok"\s*:\s*false').hasMatch(window)) {
          return null;
        }
        if (RegExp(r'"ok"\s*:\s*true').hasMatch(window)) {
          // Closest non-example URL to the id wins: a docs
          // URL that merely falls inside the window must not
          // beat the result URL sitting beside its own id.
          String? bestUrl;
          int bestDist = 1 << 30;
          for (final u in RegExp(
                  r'https://(?:(?:aigc|user)\.uploads\.dev/image|(?:user\.)?uploads\.dev/file)/[A-Za-z0-9._-]+')
              .allMatches(window)) {
            final url = u.group(0)!;
            if (url.contains(_exampleUploadHash)) continue;
            final int dist = (lo + u.start - at).abs();
            if (dist < bestDist) {
              bestDist = dist;
              bestUrl = url;
            }
          }
          if (bestUrl != null) return _imageFromPayload(bestUrl, diag);
        }
      }
    }
    // Unmarked body content only: docs/diag text. No seat.
    return null;
  }


  /// Bytes for a captured result URL. This must NOT go through
  /// nativeHttpBytes alone: the native httpBytes handler is
  /// Mitaku-gated (host must be mitaku.net, everything else
  /// returns null at once), so every uploads.dev result URL
  /// Perchance handed back fetched as null and the tile showed
  /// Retry even though generation had succeeded and the image
  /// URL was sitting in the diag (Ruposh phone 2026-12-26:
  /// result ok:true + user.uploads.dev URL, 0 of 1 ready).
  /// Plain Dart HttpClient first (public CDN image, browser
  /// UA + Perchance referer, redirects followed, 12 MB cap),
  /// native as fallback. Magic bytes are checked by the
  /// caller, so an HTML error page never seats as an image.
  Future<Uint8List?> _fetchImageBytes(
      String url, _SlopDiag diag, DateTime deadline) async {
    int left() => deadline.difference(DateTime.now()).inSeconds;
    final uri = Uri.tryParse(url);
    if (uri != null && uri.scheme == 'https' && left() > 0) {
      // Shared client: parallel tiles reuse warm connections
      // to the image CDN instead of a fresh TLS handshake
      // per tile. Never force-closed per fetch.
      final client = _imgClient;
      try {
        final req = await client.getUrl(uri).timeout(
            Duration(seconds: left().clamp(1, 20)));
        req.headers.set('User-Agent',
            'Mozilla/5.0 (Linux; Android 13) AppleWebKit/537.36 '
            '(KHTML, like Gecko) Chrome/124.0 Mobile Safari/537.36');
        req.headers.set('Referer', 'https://perchance.org/');
        req.headers.set('Accept',
            'image/webp,image/png,image/jpeg,image/*,*/*;q=0.8');
        final res = await req
            .close()
            .timeout(Duration(seconds: left().clamp(1, 30)));
        if (res.statusCode >= 200 && res.statusCode < 300) {
          final chunks = <int>[];
          var cut = false;
          await for (final chunk in res
              .timeout(Duration(seconds: left().clamp(1, 30)))) {
            chunks.addAll(chunk);
            if (chunks.length > 12 * 1024 * 1024) break;
            if (left() <= 0) {
              cut = true;
              break;
            }
          }
          final bytes = Uint8List.fromList(chunks);
          if (!cut && _looksImage(bytes)) return bytes;
          diag.fetch =
              'image URL captured but bytes not an image (${bytes.length}B)';
        } else {
          await res.drain<void>().catchError((Object _) {});
          diag.fetch =
              'image URL captured but fetch HTTP ${res.statusCode}';
        }
      } catch (e) {
        diag.fetch = 'image URL captured but fetch failed: $e';
      }
    }
    // Native fallback is Mitaku-gated and returns null
    // for every other host: only spend time on it there.
    if (uri != null &&
        uri.host.toLowerCase().contains('mitaku.net') &&
        left() > 0) {
      final native =
          await nativeHttpBytes(url, timeoutSec: left().clamp(1, 30));
      if (native != null && _looksImage(native)) return native;
    }
    return null;
  }

  Future<Uint8List?> _imageFromPayload(String html, _SlopDiag diag) async {
    // One overall download deadline: candidate URLs used
    // to fetch sequentially with no budget (minutes of
    // spinner after the image already existed), and the
    // same URL could be fetched again as cdn/bare/lone.
    final deadline =
        DateTime.now().add(const Duration(seconds: 15));
    final seenUrls = <String>{};
    Future<Uint8List?> fetchOnce(String u) async {
      if (!seenUrls.add(u)) return null;
      if (DateTime.now().isAfter(deadline)) return null;
      return _fetchImageBytes(u, diag, deadline);
    }
    String? best;
    for (final m in RegExp(
            r'data:image/(?:jpeg|jpg|png|webp);base64,([A-Za-z0-9+/=]+)')
        .allMatches(html)) {
      final b64 = m.group(1)!;
      if (best == null || b64.length > best.length) best = b64;
    }
    if (best != null && best.length > 8000) {
      try {
        final bytes = base64Decode(best);
        if (_looksImage(bytes)) return bytes;
      } catch (_) {}
    }
    // Every URL candidate skips the docs example image; a
    // first match that is the example must not seat, and must
    // not hide a real candidate after it either.
    var tries = 0;
    for (final dl in RegExp(
            r'https://image-generation\.perchance\.org/api/downloadTemporaryImage[^"'
            r"'\s<>]*")
        .allMatches(html)) {
      if (dl.group(0)!.contains(_exampleUploadHash)) continue;
      if (++tries > 2) break;
      final bytes =
          await fetchOnce(dl.group(0)!.replaceAll('&amp;', '&'));
      // An expired temporary link answers an HTML error page;
      // seating that as the image would show a broken tile that
      // still counts as ready and saves as a fake .jpg.
      if (bytes != null && _looksImage(bytes)) return bytes;
    }
    tries = 0;
    for (final cdn in RegExp(
            r'https://(?:(?:aigc|user)\.uploads\.dev/image|(?:user\.)?uploads\.dev/file)/[A-Za-z0-9._-]+')
        .allMatches(html)) {
      if (cdn.group(0)!.contains(_exampleUploadHash)) continue;
      if (++tries > 4) break;
      final bytes = await fetchOnce(cdn.group(0)!);
      if (bytes != null && _looksImage(bytes)) return bytes;
    }
    // Capture may seat a finished https image URL alone in
    // #slopOut (seed= alt marker). Fetch it, magic-byte checked.
    tries = 0;
    for (final bare in RegExp(
            r'https://[^\s"<>]+\.(?:jpg|jpeg|png|webp)(?:\?[^\s"<>]*)?')
        .allMatches(html)) {
      if (bare.group(0)!.contains(_exampleUploadHash)) continue;
      if (++tries > 4) break;
      final bytes =
          await fetchOnce(bare.group(0)!.replaceAll('&amp;', '&'));
      if (bytes != null && _looksImage(bytes)) return bytes;
    }
    // Result URL of any shape (no known host / no extension),
    // e.g. the API result message carries a plain https URL.
    // Only a lone URL payload is fetched, magic-byte checked.
    final lone = html.trim();
    if (lone.startsWith('https://') &&
        !RegExp(r'\s').hasMatch(lone) &&
        !lone.contains(_exampleUploadHash)) {
      final bytes =
          await fetchOnce(lone.replaceAll('&amp;', '&'));
      if (bytes != null && _looksImage(bytes)) return bytes;
    }
    return null;
  }

  static bool _looksImage(Uint8List b) =>
      b.length > 12 &&
      ((b[0] == 0xFF && b[1] == 0xD8) || // jpeg
          (b[0] == 0x89 && b[1] == 0x50 && b[2] == 0x4E && b[3] == 0x47) ||
          (b[0] == 0x52 && b[1] == 0x49 && b[2] == 0x46 && b[3] == 0x46 &&
              b[8] == 0x57 && b[9] == 0x45 && b[10] == 0x42 && b[11] == 0x50));

  static String _extOf(Uint8List b) {
    if (b.length > 8 &&
        b[0] == 0x89 && b[1] == 0x50 && b[2] == 0x4E && b[3] == 0x47) {
      return 'png';
    }
    if (b.length > 12 &&
        b[0] == 0x52 && b[1] == 0x49 && b[2] == 0x46 && b[3] == 0x46 &&
        b[8] == 0x57 && b[9] == 0x45 && b[10] == 0x42 && b[11] == 0x50) {
      return 'webp';
    }
    return 'jpg';
  }

  static Future<bool> saveOne(Uint8List bytes, int index) =>
      savePhotoBytes(bytes,
          'ai-slop-${DateTime.now().millisecondsSinceEpoch}-${index + 1}',
          _extOf(bytes));

  void _toast(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(msg)));
  }

  Future<void> _saveAll() async {
    if (_savingAll) return;
    final ready = [for (final t in _tiles) if (t.bytes != null) t];
    if (ready.isEmpty) return;
    setState(() => _savingAll = true);
    var ok = 0;
    for (var i = 0; i < ready.length; i++) {
      if (await saveOne(ready[i].bytes!, i)) ok++;
    }
    if (!mounted) return;
    setState(() => _savingAll = false);
    _toast(ok == ready.length
        ? '$ok images saved to Pictures/Onair'
        : '$ok of ${ready.length} saved');
  }

  void _openViewer(int tileIndex) {
    final ready = [for (final t in _tiles) if (t.bytes != null) t];
    final start = ready.indexOf(_tiles[tileIndex]);
    if (start < 0) return;
    Navigator.of(context).push(MaterialPageRoute<void>(
      builder: (_) => _SlopViewer(
        images: [for (final t in ready) t.bytes!],
        seeds: [for (final t in ready) t.seed],
        initial: start,
        prompt: _lastRawPrompt,
        onSave: saveOne,
      ),
    ));
  }

  Future<void> _pick(String title, List<String> options,
      String current, ValueChanged<String> onPick) async {
    final picked = await showModalBottomSheet<String>(
      context: context,
      backgroundColor: const Color(0xFF14101F),
      shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(24))),
      builder: (sheet) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          padding: const EdgeInsets.symmetric(vertical: 12),
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 4, 20, 10),
              child: Text(title,
                  style: const TextStyle(
                      color: Colors.white,
                      fontSize: 17,
                      fontWeight: FontWeight.w700)),
            ),
            for (final o in options)
              ListTile(
                title: Text(o,
                    style: TextStyle(
                        color: o == current
                            ? const Color(0xFFB79CFF)
                            : Colors.white70)),
                trailing: o == current
                    ? const Icon(Icons.check, color: Color(0xFFB79CFF))
                    : null,
                onTap: () => Navigator.pop(sheet, o),
              ),
          ],
        ),
      ),
    );
    if (picked != null && mounted) setState(() => onPick(picked));
  }

  @override
  Widget build(BuildContext context) {
    final pad = MediaQuery.paddingOf(context);
    return DecoratedBox(
      decoration: const BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [Color(0xFF0B0714), Color(0xFF050308)],
        ),
      ),
      child: ListView(
        // Shell clips content at the status bar; the page itself
        // must clear it or the title is cut (phone verdict).
        padding: EdgeInsets.fromLTRB(18, pad.top + 14, 18, 24 + pad.bottom),
        children: [
          Row(children: [
            NavIcon(aiSlopIcon(),
                color: const Color(0xFF9D6BFF), filled: true),
            const SizedBox(width: 10),
            const Text('Ai Slop',
                style: TextStyle(
                    color: Color(0xFFCDBBFF),
                    fontSize: 30,
                    fontWeight: FontWeight.w800)),
          ]),
          const SizedBox(height: 4),
          const Text('Create unlimited slops for free',
              style: TextStyle(color: Colors.white70, fontSize: 15)),
          const SizedBox(height: 20),
          _glass(
            child: Row(children: [
              const Icon(Icons.auto_fix_high,
                  color: Colors.white54, size: 22),
              const SizedBox(width: 12),
              Expanded(
                child: TextField(
                  controller: _prompt,
                  // Warm Perchance while the prompt is being
                  // typed, not after Generate is tapped: the
                  // two warm-up loads used to sit in front of
                  // tile 1 every session. Focus (not initState)
                  // because the shell IndexedStack builds this
                  // tab at app start — no warm-up cost for
                  // sessions that never open Ai Slop.
                  onTap: _warmEmbed,
                  minLines: 1,
                  maxLines: 3,
                  style: const TextStyle(color: Colors.white),
                  decoration: const InputDecoration(
                    hintText: 'Describe what you want to see...',
                    hintStyle: TextStyle(color: Colors.white38),
                    border: InputBorder.none,
                    enabledBorder: InputBorder.none,
                    focusedBorder: InputBorder.none,
                  ),
                ),
              ),
              VoiceMicButton(controller: _prompt),
              Material(
                color: Colors.white,
                shape: const CircleBorder(),
                child: IconButton(
                  onPressed: _generate,
                  icon: const Icon(Icons.arrow_forward,
                      color: Colors.black, size: 20),
                ),
              ),
            ]),
          ),
          const SizedBox(height: 12),
          _row(Icons.palette_outlined, 'Art Style', _style,
              () => _pick('Art Style', _styles, _style, (v) => _style = v)),
          const SizedBox(height: 12),
          _row(Icons.crop_landscape, 'Shape', _shape,
              () => _pick('Shape', _shapes, _shape, (v) => _shape = v)),
          const SizedBox(height: 12),
          _row(Icons.grid_view_rounded, 'How many', '$_count images',
              () => _pick('How many',
                  [for (final n in _counts) '$n images'], '$_count images',
                  (v) => _count = int.parse(v.split(' ').first))),
          const SizedBox(height: 12),
          _row(Icons.camera_alt_outlined, 'Add shot', _shot,
              () => _pick('Add shot', _shots.keys.toList(), _shot,
                  (v) => _shot = v)),
          const SizedBox(height: 12),
          _row(Icons.color_lens_outlined, 'Add color', _color,
              () => _pick('Add color', _colors.keys.toList(), _color,
                  (v) => _color = v)),
          const SizedBox(height: 12),
          _row(Icons.flare, 'Add effect', _effect,
              () => _pick('Add effect', _effects.keys.toList(), _effect,
                  (v) => _effect = v)),
          const SizedBox(height: 12),
          _row(Icons.theater_comedy_outlined, 'Add genre', _genre,
              () => _pick('Add genre', _genres.keys.toList(), _genre,
                  (v) => _genre = v)),
          const SizedBox(height: 12),
          _glass(
            child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(children: [
                    const Icon(Icons.tune,
                        color: Colors.white70, size: 22),
                    const SizedBox(width: 12),
                    const Expanded(
                        child: Text('Guidance Scale',
                            style: TextStyle(
                                color: Colors.white,
                                fontWeight: FontWeight.w600))),
                    Text(_guidance.toStringAsFixed(1),
                        style: const TextStyle(color: Colors.white54)),
                  ]),
                  Slider(
                    value: _guidance,
                    min: 1,
                    max: 30,
                    divisions: 58,
                    onChanged: (v) => setState(() => _guidance = v),
                  ),
                ]),
          ),
          const SizedBox(height: 12),
          _glass(
            child: Row(children: [
              const Icon(Icons.casino_outlined,
                  color: Colors.white70, size: 22),
              const SizedBox(width: 12),
              Expanded(
                child: TextField(
                  controller: _seedCtl,
                  keyboardType: TextInputType.number,
                  style: const TextStyle(color: Colors.white),
                  decoration: const InputDecoration(
                    hintText: 'Seed (optional, empty = random)',
                    hintStyle: TextStyle(color: Colors.white38),
                    border: InputBorder.none,
                    enabledBorder: InputBorder.none,
                    focusedBorder: InputBorder.none,
                  ),
                ),
              ),
            ]),
          ),
          const SizedBox(height: 12),
          _glass(
            child: Column(children: [
              InkWell(
                onTap: () =>
                    setState(() => _negativeOpen = !_negativeOpen),
                child: Row(children: [
                  const Icon(Icons.block,
                      color: Color(0xFFFF5A6E), size: 20),
                  const SizedBox(width: 10),
                  const Text('Negative Prompt (Optional)',
                      style: TextStyle(
                          color: Colors.white,
                          fontWeight: FontWeight.w600)),
                  const SizedBox(width: 6),
                  const Icon(Icons.info_outline,
                      color: Colors.white38, size: 16),
                  const Spacer(),
                  Icon(
                      _negativeOpen
                          ? Icons.keyboard_arrow_up
                          : Icons.keyboard_arrow_down,
                      color: Colors.white54),
                ]),
              ),
              if (_negativeOpen)
                TextField(
                  controller: _negative,
                  minLines: 1,
                  maxLines: 3,
                  style: const TextStyle(color: Colors.white),
                  decoration: InputDecoration(
                    hintText: "What you don't want in the image...",
                    hintStyle: const TextStyle(color: Colors.white38),
                    border: InputBorder.none,
                    enabledBorder: InputBorder.none,
                    focusedBorder: InputBorder.none,
                    suffixIcon: VoiceMicButton(controller: _negative),
                  ),
                ),
            ]),
          ),
          const SizedBox(height: 18),
          Material(
            color: Colors.white,
            borderRadius: BorderRadius.circular(999),
            child: InkWell(
              borderRadius: BorderRadius.circular(999),
              onTap: _generate,
              child: const Padding(
                padding: EdgeInsets.symmetric(vertical: 16),
                child: Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Icon(Icons.auto_awesome, color: Colors.black),
                      SizedBox(width: 8),
                      Text('Generate',
                          style: TextStyle(
                              color: Colors.black,
                              fontSize: 17,
                              fontWeight: FontWeight.w800)),
                    ]),
              ),
            ),
          ),
          if (_tiles.isNotEmpty) ...[
            const SizedBox(height: 22),
            Row(children: [
              SizedBox(
                width: 30,
                height: 30,
                child: _generating
                    ? CircularProgressIndicator(
                        strokeWidth: 3,
                        color: const Color(0xFF9D6BFF),
                        backgroundColor: const Color(0xFF9D6BFF)
                            .withValues(alpha: .18),
                      )
                    : const Icon(Icons.check_circle,
                        color: Color(0xFF9D6BFF), size: 28),
              ),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                          _generating
                              ? 'Generating image ${_current + 1} '
                                  'of ${_tiles.length}...'
                              : '${_tiles.where((t) => t.bytes != null).length}'
                                  ' of ${_tiles.length} ready',
                          style: const TextStyle(
                              color: Colors.white,
                              fontWeight: FontWeight.w700)),
                      Text(
                          _generating
                              ? 'Images arrive one by one, big size'
                              : 'Tap a failed image to retry it',
                          style: const TextStyle(
                              color: Colors.white54, fontSize: 12)),
                    ]),
              ),
            ]),
            const SizedBox(height: 16),
            // Big images, one below another, in the chosen shape.
            for (var i = 0; i < _tiles.length; i++) ...[
              AspectRatio(aspectRatio: _tileAspect, child: _tile(i)),
              const SizedBox(height: 14),
            ],
            if (_tiles.any((t) => t.bytes != null)) ...[
              const SizedBox(height: 14),
              OutlinedButton.icon(
                onPressed: _savingAll ? null : _saveAll,
                icon: const Icon(Icons.download,
                    color: Color(0xFFB79CFF), size: 18),
                label: Text(_savingAll ? 'Saving...' : 'Save all',
                    style: const TextStyle(color: Color(0xFFCDBBFF))),
                style: OutlinedButton.styleFrom(
                  side: const BorderSide(color: Color(0xFF4A2E8F)),
                  shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(999)),
                  padding: const EdgeInsets.symmetric(vertical: 12),
                ),
              ),
            ],
          ],
          if (_history.isNotEmpty) ...[
            const SizedBox(height: 26),
            Row(children: [
              const Text('History',
                  style: TextStyle(
                      color: Colors.white,
                      fontSize: 16,
                      fontWeight: FontWeight.w700)),
              const Spacer(),
              TextButton(
                onPressed: () {
                  _history = const [];
                  _persistHistory();
                },
                child: const Text('Clear',
                    style: TextStyle(color: Colors.white54)),
              ),
            ]),
            for (final h in _history)
              Padding(
                padding: const EdgeInsets.only(bottom: 10),
                child: _glass(
                  child: InkWell(
                    onTap: () => _reuse(h),
                    child: Row(children: [
                      const Icon(Icons.history,
                          color: Color(0xFFB79CFF), size: 20),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Column(
                            crossAxisAlignment:
                                CrossAxisAlignment.start,
                            children: [
                              Text(h.prompt,
                                  maxLines: 2,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(
                                      color: Colors.white)),
                              Text(
                                  '${h.style} · ${h.shape} · '
                                  '${h.count} images',
                                  style: const TextStyle(
                                      color: Colors.white54,
                                      fontSize: 12)),
                            ]),
                      ),
                      IconButton(
                        icon: const Icon(Icons.close,
                            color: Colors.white38, size: 18),
                        onPressed: () {
                          _history = [
                            for (final x in _history)
                              if (!identical(x, h)) x,
                          ];
                          _persistHistory();
                        },
                      ),
                    ]),
                  ),
                ),
              ),
          ],
        ],
      ),
    );
  }

  double get _tileAspect => switch (_lastShape) {
        'Portrait' => 512 / 768,
        'Square' => 1,
        _ => 768 / 512,
      };

  Widget _tile(int i) {
    final t = _tiles[i];
    if (t.bytes != null) {
      return ClipRRect(
        borderRadius: BorderRadius.circular(20),
        child: GestureDetector(
          onTap: () => _openViewer(i),
          child: Image.memory(t.bytes!, fit: BoxFit.cover),
        ),
      );
    }
    if (t.failed) {
      return Material(
        color: const Color(0xFF171126),
        borderRadius: BorderRadius.circular(20),
        child: InkWell(
          borderRadius: BorderRadius.circular(20),
          onTap: () {
            // Retry works even while other tiles still
            // run: one stuck tile locks nothing.
            setState(() {
              t.failed = false;
              _current = i;
            });
            _genOne(_genSeq, i, _lastPrompt, _lastNegative,
                _lastResolution,
                queueSec: 30);
          },
          child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                const Icon(Icons.refresh,
                    color: Color(0xFFB79CFF), size: 34),
                const SizedBox(height: 6),
                const Text('Retry',
                    style: TextStyle(color: Colors.white54, fontSize: 14)),
                // Diag stays internal (t.diag) — never
                // user-facing debug text under Retry.
              ]),
        ),
      );
    }
    // Only the first 4 unfinished tiles run the wave (the
    // native slot count); queued tiles show the same net
    // still and dimmer instead of 9 painters at once.
    var ahead = 0;
    for (var j = 0; j < i; j++) {
      if (_tiles[j].bytes == null && !_tiles[j].failed) ahead++;
    }
    return _DotWaveTile(
        wave: _wave, index: i, active: t.active && ahead < 4);
  }

  Widget _glass({required Widget child}) => Container(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(22),
          color: const Color(0xFF171126).withValues(alpha: .88),
          border: Border.all(
              color: const Color(0xFF9D6BFF).withValues(alpha: .22)),
        ),
        child: child,
      );

  Widget _row(IconData icon, String title, String value, VoidCallback tap) =>
      _glass(
        child: InkWell(
          onTap: tap,
          child: Row(children: [
            Icon(icon, color: Colors.white70, size: 24),
            const SizedBox(width: 14),
            Expanded(
              child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(title,
                        style: const TextStyle(
                            color: Colors.white,
                            fontWeight: FontWeight.w600)),
                    Text(value,
                        style: const TextStyle(color: Colors.white54)),
                  ]),
            ),
            const Icon(Icons.chevron_right, color: Colors.white54),
          ]),
        ),
      );
}

/// Full-screen viewer, same system as the app photo gallery
/// (_PhotoViewer in adult.dart, Ruposh 2026-12-26): big image,
/// slide/swipe to the next generated image, pinch zoom +
/// double-tap zoom (swipe locks while zoomed), auto-rotate,
/// bottom glass pill n/total + download + close. Just the
/// Google Lens option is removed, as he asked; Save / Copy
/// prompt / Copy seed stay in the pill instead. No fake Share
/// button (no share plugin in the app).
class _SlopViewer extends StatefulWidget {
  const _SlopViewer({
    required this.images,
    required this.seeds,
    required this.initial,
    required this.prompt,
    required this.onSave,
  });
  final List<Uint8List> images;
  final List<int?> seeds;
  final int initial;
  final String prompt;
  final Future<bool> Function(Uint8List, int) onSave;
  @override
  State<_SlopViewer> createState() => _SlopViewerState();
}

class _SlopViewerState extends State<_SlopViewer>
    with TickerProviderStateMixin {
  late final PageController _pages =
      PageController(initialPage: widget.initial);
  late int _page = widget.initial;
  bool _saving = false;
  // Gallery zoom: one transform for the settled page; PageView
  // swipe locks while zoomed so pan does not fight page turns.
  final TransformationController _zoom = TransformationController();
  late final AnimationController _zoomAnim = AnimationController(
      vsync: this, duration: const Duration(milliseconds: 220));
  Animation<Matrix4>? _zoomTween;
  bool _zoomed = false;
  Offset _doubleTapAt = Offset.zero;
  // Immersive bars (Ruposh 2026-12-27): 0 = all bars shown,
  // 1 = bottom bar slid out after 5s on one pic (top status
  // stays), 2 = tap hid every bar (phone + app). Tap again
  // brings all bars back; swiping pics never brings them back.
  int _barState = 0;
  Timer? _barTimer;
  // Rolling mode, same as the photo gallery (shared
  // galleryRolling pref): pics roll one below another,
  // double-tap zooms the whole roll, never one pic.
  bool _rolling = false;
  bool _rollZoomed = false;
  // Strip pinch, same as the photo gallery: two fingers
  // zoom the whole strip in AND out (0.35x-2.5x) so zoomed
  // out the previous/next 2-3 pics show together. Listener
  // based, never steals one-finger roll/tap; while a pic
  // itself is zoomed the pinch belongs to that pic.
  double _rollScale = 1;
  double _rollPanX = 0;
  bool _rollPinching = false;
  final Map<int, Offset> _rollPointers = <int, Offset>{};
  double _pinchStartDist = 0;
  double _pinchStartScale = 1;
  double _pinchStartOffset = 0;
  double _pinchStartPanX = 0;
  Offset _pinchStartFocal = Offset.zero;
  int _rollDownPointer = -1;
  Offset _rollDownPos = Offset.zero;
  int _rollDownMs = 0;
  // Fast tap (Ruposh 2026-12-27): edge tap used to wait out
  // the double-tap recogniser (~300ms) before moving. Taps
  // are now timed by hand on pointer-up: edge = prev/next
  // immediately, middle double-tap = zoom, middle single =
  // bars after the double-tap window.
  Timer? _tapTimer;
  int _lastTapMs = 0;
  // Optimistic edge target (recheck C6): _page only moves
  // on page-settle / roll-centre crossing, so a second fast
  // edge tap inside the 180ms animation repeated the same
  // target and stalled. Edge taps step from the last
  // target while it is fresh; settle/manual scroll after
  // the window falls back to the real _page.
  int? _edgeTarget;
  int _edgeAtMs = 0;
  int get _edgeBase {
    final int? t = _edgeTarget;
    if (t != null &&
        DateTime.now().millisecondsSinceEpoch - _edgeAtMs < 700) {
      return t;
    }
    return _page;
  }
  Offset _lastTapPos = Offset.zero;
  int _pageDownPointer = -1;
  Offset _pageDownPos = Offset.zero;
  int _pageDownMs = 0;
  bool _pageDownValid = false;
  // Whole-roll double-tap zoom animation (not per-pic).
  late final AnimationController _rollAnim = AnimationController(
      vsync: this, duration: const Duration(milliseconds: 220));
  Animation<double>? _rollScaleTween;
  double _rollAnimStartScale = 1;
  double _rollAnimStartOffset = 0;
  double _rollAnimStartPan = 0;
  double _rollAnimTargetPan = 0;
  Offset _rollAnimFocal = Offset.zero;
  final ScrollController _rollScroll = ScrollController();
  late final List<GlobalKey> _rollKeys = <GlobalKey>[
    for (int i = 0; i < widget.images.length; i++) GlobalKey()
  ];

  void _applyBarState() {
    switch (_barState) {
      case 1:
        SystemChrome.setEnabledSystemUIMode(SystemUiMode.manual,
            overlays: const <SystemUiOverlay>[SystemUiOverlay.top]);
      case 2:
        SystemChrome.setEnabledSystemUIMode(
            SystemUiMode.immersiveSticky);
      default:
        SystemChrome.setEnabledSystemUIMode(SystemUiMode.manual,
            overlays: SystemUiOverlay.values);
    }
  }

  void _armBarTimer() {
    _barTimer?.cancel();
    _tapTimer?.cancel();
    // NEVER dispose _rollAnim here: arming runs on open and on
    // every tap/scroll, and a disposed controller made roll
    // toggle, double-tap zoom and edge tap all throw/no-op.
    // It is disposed once, in dispose() below.
    if (_barState != 0) return;
    _barTimer = Timer(const Duration(seconds: 5), () {
      if (!mounted || _barState != 0) return;
      setState(() => _barState = 1);
      _applyBarState();
    });
  }

  void _tapBars() {
    _barTimer?.cancel();
    setState(() => _barState = _barState == 0 ? 2 : 0);
    _applyBarState();
    _armBarTimer();
  }

  // Whole-roll double-tap (Ruposh 2026-12-27): zoom the
  // ENTIRE strip, never one pic. Zoomed out/in -> back to
  // exact screen fit (1x full width); at fit -> zoom the
  // whole roll in to 2x around the tapped point.
  void _animateRollScale(double target, Offset focal) {
    _rollAnimStartScale = _rollScale;
    _rollAnimStartOffset =
        _rollScroll.hasClients ? _rollScroll.offset : 0;
    _rollAnimStartPan = _rollPanX;
    _rollAnimFocal = focal;
    final double w = MediaQuery.of(context).size.width;
    _rollAnimTargetPan = target <= 1
        ? 0
        : _clampRollPan(
            _rollPanX + (w / 2 - focal.dx) * (target / _rollScale - 1),
            target);
    _rollScaleTween = Tween<double>(begin: _rollScale, end: target)
        .animate(
            CurvedAnimation(parent: _rollAnim, curve: Curves.easeOut));
    _rollAnim.forward(from: 0);
  }

  void _rollDoubleTap(Offset at) {
    _armBarTimer();
    if (_rollScale < 0.98 || _rollScale > 1.02) {
      _animateRollScale(1, at);
    } else {
      _animateRollScale(2, at);
    }
  }

  void _goEdge(int target) {
    _rollAnim.stop();
    _tapTimer?.cancel();
    _lastTapMs = 0;
    if (widget.images.isEmpty) return;
    _edgeTarget = target.clamp(0, widget.images.length - 1);
    if (target < 0 || target >= widget.images.length) return;
    _armBarTimer();
    if (_rolling) {
      _scrollRollTo(target, animate: true);
    } else {
      _pages.animateToPage(target,
          duration: const Duration(milliseconds: 180),
          curve: Curves.easeOut);
    }
  }

  // Hand-timed tap: edge acts on pointer-up with NO
  // double-tap wait; middle waits one window so a second
  // tap can become the zoom double-tap instead of bars.
  void _handleTap(Offset pos) {
    final double w = MediaQuery.of(context).size.width;
    final bool zoomedPage =
        !_rolling && _zoom.value.getMaxScaleOnAxis() > 1.05;
    if (!zoomedPage && pos.dx < w * 0.18) {
      _edgeTarget = _edgeBase - 1;
      _edgeAtMs = DateTime.now().millisecondsSinceEpoch;
      _goEdge(_edgeTarget!);
      return;
    }
    if (!zoomedPage && pos.dx > w * 0.82) {
      _edgeTarget = _edgeBase + 1;
      _edgeAtMs = DateTime.now().millisecondsSinceEpoch;
      _goEdge(_edgeTarget!);
      return;
    }
    final int now = DateTime.now().millisecondsSinceEpoch;
    if (now - _lastTapMs < 320 &&
        (pos - _lastTapPos).distance < 64) {
      _tapTimer?.cancel();
      _lastTapMs = 0;
      if (_rolling) {
        _rollDoubleTap(pos);
      } else {
        _doubleTapAt = pos;
        _doubleTapZoom();
      }
      return;
    }
    _lastTapMs = now;
    _lastTapPos = pos;
    _tapTimer?.cancel();
    _tapTimer = Timer(const Duration(milliseconds: 320), () {
      _lastTapMs = 0;
      if (mounted) _tapBars();
    });
  }

  void _pagePointerDown(PointerDownEvent e) {
    if (_pageDownValid) {
      _pageDownValid = false; // second finger: pinch, not tap
      return;
    }
    _pageDownValid = true;
    _pageDownPointer = e.pointer;
    _pageDownPos = e.position;
    _pageDownMs = DateTime.now().millisecondsSinceEpoch;
  }

  void _pagePointerUp(PointerEvent e) {
    if (!_pageDownValid || e.pointer != _pageDownPointer) return;
    _pageDownValid = false;
    if (DateTime.now().millisecondsSinceEpoch - _pageDownMs < 350 &&
        (e.position - _pageDownPos).distance < 24) {
      _handleTap(e.position);
    }
  }

  void _scrollRollTo(int i, {bool animate = false, int tries = 0}) {
    if (i < 0 || i >= _rollKeys.length) return;
    final c = _rollKeys[i].currentContext;
    if (c == null) {
      if (!_rollScroll.hasClients || tries >= 8) return;
      final est = i *
          (MediaQuery.of(context).size.width * 1.2 * _rollScale);
      _rollScroll.jumpTo(
          est.clamp(0, _rollScroll.position.maxScrollExtent));
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _rolling) _scrollRollTo(i, tries: tries + 1);
      });
      return;
    }
    Scrollable.ensureVisible(c,
        alignment: 0,
        duration:
            animate ? const Duration(milliseconds: 180) : Duration.zero,
        curve: Curves.easeOut);
  }

  void _onRollScroll() {
    if (!_rolling || _rollZoomed || _rollPinching || !mounted) return;
    final centre = MediaQuery.of(context).size.height / 2;
    var best = _page;
    var bestDist = double.infinity;
    for (int i = 0; i < _rollKeys.length; i++) {
      final c = _rollKeys[i].currentContext;
      if (c == null) continue;
      final ro = c.findRenderObject();
      if (ro is! RenderBox || !ro.hasSize) continue;
      final mid = ro.localToGlobal(Offset.zero).dy + ro.size.height / 2;
      final dist = (mid - centre).abs();
      if (dist < bestDist) {
        bestDist = dist;
        best = i;
      }
    }
    if (best != _page) {
      setState(() => _page = best);
      _armBarTimer();
      _preloadNeighbours();
    }
  }


  double _clampRollPan(double pan, double scale) {
    if (scale <= 1) return 0;
    final double maxPan =
        (scale - 1) * MediaQuery.of(context).size.width / 2;
    return pan.clamp(-maxPan, maxPan).toDouble();
  }

  void _applyRollScale(double scale, double panX) {
    final double startScale = _pinchStartScale;
    if (startScale <= 0) return;
    setState(() {
      _rollScale = scale;
      _rollPanX = _clampRollPan(panX, scale);
    });
    // Keep the pic under the fingers anchored: item heights
    // scale with the strip width, so rescale the offset.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_rolling || !_rollScroll.hasClients) return;
      final double target = (_pinchStartOffset + _pinchStartFocal.dy) *
              _rollScale /
              startScale -
          _pinchStartFocal.dy;
      _rollScroll.jumpTo(
          target.clamp(0, _rollScroll.position.maxScrollExtent));
    });
  }

  void _rollPointerDown(PointerDownEvent e) {
    if (!_rolling || _rollZoomed) return;
    if (_rollPointers.isEmpty) {
      _rollDownPointer = e.pointer;
      _rollDownPos = e.position;
      _rollDownMs = DateTime.now().millisecondsSinceEpoch;
    }
    _rollPointers[e.pointer] = e.position;
    if (_rollPointers.length == 2) {
      final List<Offset> pts = _rollPointers.values.toList();
      _pinchStartDist = (pts[0] - pts[1]).distance;
      _pinchStartScale = _rollScale;
      _pinchStartPanX = _rollPanX;
      _pinchStartFocal = (pts[0] + pts[1]) / 2;
      _pinchStartOffset =
          _rollScroll.hasClients ? _rollScroll.offset : 0;
      _barTimer?.cancel();
      setState(() => _rollPinching = true);
    }
  }

  void _rollPointerMove(PointerMoveEvent e) {
    if (!_rollPointers.containsKey(e.pointer)) return;
    _rollPointers[e.pointer] = e.position;
    if (!_rollPinching || _rollPointers.length != 2) return;
    final List<Offset> pts = _rollPointers.values.toList();
    final double dist = (pts[0] - pts[1]).distance;
    if (dist <= 0 || _pinchStartDist <= 0) return;
    final Offset focal = (pts[0] + pts[1]) / 2;
    final double scale = (_pinchStartScale * dist / _pinchStartDist)
        .clamp(0.35, 2.5)
        .toDouble();
    _applyRollScale(
        scale, _pinchStartPanX + focal.dx - _pinchStartFocal.dx);
  }

  void _rollPointerUp(PointerEvent e) {
    // Any quick single-pointer tap (inside the strip or on
    // the black beside a zoomed-out strip) goes through the
    // hand-timed tap: edge immediate, middle double = zoom.
    if (!_rollPinching &&
        e.pointer == _rollDownPointer &&
        _rollPointers.length == 1 &&
        DateTime.now().millisecondsSinceEpoch - _rollDownMs < 350 &&
        (e.position - _rollDownPos).distance < 24) {
      _handleTap(e.position);
    }
    _rollPointers.remove(e.pointer);
    if (!_rollPinching || _rollPointers.length >= 2) return;
    setState(() => _rollPinching = false);
    // Near 1x snaps back to exact full width.
    if (_rollScale > 0.92 && _rollScale < 1.08 && _rollScale != 1) {
      _pinchStartScale = _rollScale;
      _pinchStartOffset =
          _rollScroll.hasClients ? _rollScroll.offset : 0;
      _pinchStartFocal =
          Offset(0, MediaQuery.of(context).size.height / 2);
      _applyRollScale(1, 0);
    } else if (_rollScale <= 1 && _rollPanX != 0) {
      setState(() => _rollPanX = 0);
    }
    _armBarTimer();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _onRollScroll();
    });
  }

  void _toggleRolling() {
    _zoomAnim.stop();
    _tapTimer?.cancel();
    _lastTapMs = 0;
    _edgeTarget = null;
    _rollAnim.stop();
    _armBarTimer();
    _zoom.value = Matrix4.identity();
    setState(() {
      _rolling = !_rolling;
      _zoomed = false;
      _rollZoomed = false;
      _rollScale = 1;
      _rollPanX = 0;
      _rollPinching = false;
      _rollPointers.clear();
    });
    setPref('galleryRolling', _rolling ? '1' : '0');
    _toast(_rolling ? 'Rolling mode' : 'Page mode');
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      if (_rolling) {
        _scrollRollTo(_page);
        _preloadNeighbours();
      } else if (_pages.hasClients) {
        _pages.jumpToPage(_page);
      }
    });
  }

  // Bytes are already in memory; decode neighbours ahead so
  // the slide shows the full pic at once, no decode hitch.
  void _preloadNeighbours() {
    for (final j in [_page + 1, _page + 2, _page - 1]) {
      if (j < 0 || j >= widget.images.length) continue;
      precacheImage(MemoryImage(widget.images[j]), context)
          .catchError((Object _) {});
    }
  }

  @override
  void initState() {
    super.initState();
    // Auto-rotate like the gallery: phone horizontal =
    // landscape photo, vertical = portrait. Restored on close.
    SystemChrome.setPreferredOrientations(DeviceOrientation.values);
    photoAutoRotate(true);
    _rollAnim.addListener(() {
      final Animation<double>? t = _rollScaleTween;
      if (t == null || !_rolling) return;
      final double scale = t.value;
      setState(() {
        _rollScale = scale;
        _rollPanX = _clampRollPan(
            _rollAnimStartPan +
                (_rollAnimTargetPan - _rollAnimStartPan) *
                    _rollAnim.value,
            scale);
      });
      if (_rollScroll.hasClients && _rollAnimStartScale > 0) {
        final double target =
            (_rollAnimStartOffset + _rollAnimFocal.dy) * scale /
                    _rollAnimStartScale -
                _rollAnimFocal.dy;
        _rollScroll.jumpTo(
            target.clamp(0, _rollScroll.position.maxScrollExtent));
      }
    });
    _zoomAnim.addListener(() {
      final t = _zoomTween;
      if (t != null) _zoom.value = t.value;
    });
    _armBarTimer();
    _rollScroll.addListener(_onRollScroll);
    getPref('galleryRolling').then((v) {
      if (!mounted || v != '1' || _rolling) return;
      setState(() => _rolling = true);
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _rolling) _scrollRollTo(_page);
      });
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _preloadNeighbours();
    });
  }

  @override
  void dispose() {
    _barTimer?.cancel();
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.manual,
        overlays: SystemUiOverlay.values);
    photoAutoRotate(false);
    SystemChrome.setPreferredOrientations(
        const <DeviceOrientation>[DeviceOrientation.portraitUp]);
    _tapTimer?.cancel();
    _rollAnim.dispose();
    _zoomAnim.dispose();
    _zoom.dispose();
    _pages.dispose();
    _rollScroll.dispose();
    super.dispose();
  }

  void _toast(String msg) => ScaffoldMessenger.of(context)
      .showSnackBar(SnackBar(content: Text(msg)));

  Future<void> _save() async {
    _armBarTimer();
    if (_saving) return;
    setState(() => _saving = true);
    final ok = await widget.onSave(widget.images[_page], _page);
    if (!mounted) return;
    setState(() => _saving = false);
    _toast(ok ? 'Saved to Pictures/Onair' : 'Save হলো না');
  }

  void _animateZoom(Matrix4 target) {
    _zoomTween = Matrix4Tween(begin: _zoom.value, end: target)
        .animate(CurvedAnimation(parent: _zoomAnim, curve: Curves.easeOut));
    _zoomAnim.forward(from: 0);
  }

  void _doubleTapZoom() {
    _armBarTimer();
    if (_zoom.value.getMaxScaleOnAxis() > 1.05) {
      _animateZoom(Matrix4.identity());
      setState(() => _zoomed = false);
    } else {
      final at = _doubleTapAt;
      _animateZoom(Matrix4.identity()
        ..translateByDouble(at.dx, at.dy, 0, 1)
        ..scaleByDouble(2.5, 2.5, 1, 1)
        ..translateByDouble(-at.dx, -at.dy, 0, 1));
      setState(() => _zoomed = true);
    }
  }

  @override
  Widget build(BuildContext context) {
    final seed = widget.seeds[_page];
    return Scaffold(
      backgroundColor: Colors.black,
      body: SafeArea(
        child: Stack(
          fit: StackFit.expand,
          children: [
            if (_rolling)
              Listener(
                behavior: HitTestBehavior.translucent,
                onPointerDown: _rollPointerDown,
                onPointerMove: _rollPointerMove,
                onPointerUp: _rollPointerUp,
                onPointerCancel: _rollPointerUp,
                child: ClipRect(
                  child: Transform.translate(
                    offset: Offset(_rollPanX, 0),
                    child: OverflowBox(
                      alignment: Alignment.topCenter,
                      minWidth: 0,
                      maxWidth: double.infinity,
                      child: SizedBox(
                        width: MediaQuery.of(context).size.width *
                            _rollScale,
                        height: MediaQuery.of(context).size.height,
                        child: ListView.builder(
                controller: _rollScroll,
                cacheExtent: 2400,
                physics: (_rollZoomed || _rollPinching)
                    ? const NeverScrollableScrollPhysics()
                    : const ClampingScrollPhysics(),
                padding: const EdgeInsets.only(bottom: 90),
                itemCount: widget.images.length,
                // No gap between roll pics, no per-pic zoom:
                // double-tap zooms the whole roll.
                itemBuilder: (_, i) => Padding(
                  key: _rollKeys[i],
                  padding: EdgeInsets.zero,
                  child: Image.memory(widget.images[i],
                      width: double.infinity, fit: BoxFit.fitWidth),
                ),
                        ),
                      ),
                    ),
                  ),
                ),
              )
            else
            Listener(
              behavior: HitTestBehavior.translucent,
              onPointerDown: _pagePointerDown,
              onPointerUp: _pagePointerUp,
              onPointerCancel: _pagePointerUp,
              child: PageView.builder(
              controller: _pages,
              allowImplicitScrolling: true,
              physics: _zoomed
                  ? const NeverScrollableScrollPhysics()
                  : const PageScrollPhysics(),
              itemCount: widget.images.length,
              onPageChanged: (i) {
                _zoom.value = Matrix4.identity();
                if (i == _edgeTarget) _edgeTarget = null;
                setState(() {
                  _page = i;
                  _zoomed = false;
                });
                _armBarTimer();
                _preloadNeighbours();
              },
              itemBuilder: (_, i) => InteractiveViewer(
                  transformationController: _zoom,
                  minScale: 1,
                  maxScale: 5,
                  panEnabled: true,
                  scaleEnabled: true,
                  onInteractionStart: (_) => _barTimer?.cancel(),
                  onInteractionUpdate: (_) {
                    final z = _zoom.value.getMaxScaleOnAxis() > 1.05;
                    if (z != _zoomed && mounted) {
                      setState(() => _zoomed = z);
                    }
                  },
                  onInteractionEnd: (_) {
                    _armBarTimer();
                    if (_zoom.value.getMaxScaleOnAxis() <= 1.05) {
                      _animateZoom(Matrix4.identity());
                      if (_zoomed && mounted) {
                        setState(() => _zoomed = false);
                      }
                    }
                  },
                  child: Center(
                      child: Image.memory(widget.images[i],
                          fit: BoxFit.contain)),
                ),
              ),
            ),
            if (widget.prompt.isNotEmpty || seed != null)
              AnimatedPositioned(
                duration: const Duration(milliseconds: 350),
                curve: Curves.easeInOut,
                left: 18,
                right: 18,
                bottom: _barState == 0 ? 86 : -60,
                child: AnimatedOpacity(
                  opacity: _barState == 0 ? 1 : 0,
                  duration: const Duration(milliseconds: 250),
                  child: Text(
                  [
                    if (widget.prompt.isNotEmpty) widget.prompt,
                    if (seed != null) 'Seed $seed',
                  ].join('  ·  '),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    color: Colors.white70,
                    fontSize: 12,
                    shadows: [Shadow(color: Colors.black, blurRadius: 8)],
                  ),
                  ),
                ),
              ),
            // Bottom pill like the photo gallery (no Lens):
            // n/total, download/save, copy prompt, copy seed, X.
            AnimatedPositioned(
              duration: const Duration(milliseconds: 350),
              curve: Curves.easeInOut,
              left: 0,
              right: 0,
              bottom: _barState == 0 ? 18 : -110,
              child: IgnorePointer(
                ignoring: _barState != 0,
                child: Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 430),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 26),
                    child: ClipRRect(
                      borderRadius: BorderRadius.circular(24),
                      child: LiquidGlass(radius: 24, sigma: 8,
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 12, vertical: 2),
                          decoration: BoxDecoration(
                            gradient: LinearGradient(
                              begin: Alignment.topLeft,
                              end: Alignment.bottomRight,
                              colors: [
                                Colors.white.withValues(alpha: 0.10),
                                const Color(0xFF9D6BFF)
                                    .withValues(alpha: 0.14),
                              ],
                            ),
                            borderRadius: BorderRadius.circular(24),
                            border: Border.all(
                                color:
                                    Colors.white.withValues(alpha: 0.30)),
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Text('${_page + 1} / ${widget.images.length}',
                                  style: const TextStyle(
                                      color: Colors.white,
                                      fontSize: 13,
                                      fontWeight: FontWeight.w600)),
                              const SizedBox(width: 10),
                              IconButton(
                                tooltip: 'Save',
                                visualDensity: VisualDensity.compact,
                                padding: const EdgeInsets.all(6),
                                constraints: const BoxConstraints(
                                    minWidth: 36, minHeight: 36),
                                icon: _saving
                                    ? const SizedBox(
                                        width: 18,
                                        height: 18,
                                        child: CircularProgressIndicator(
                                            strokeWidth: 2,
                                            color: Colors.white))
                                    : const Icon(Icons.download_rounded,
                                        color: Colors.white, size: 20),
                                onPressed: _saving ? null : _save,
                              ),
                              if (widget.prompt.isNotEmpty)
                                IconButton(
                                  tooltip: 'Copy prompt',
                                  visualDensity: VisualDensity.compact,
                                  padding: const EdgeInsets.all(6),
                                  constraints: const BoxConstraints(
                                      minWidth: 36, minHeight: 36),
                                  icon: const Icon(Icons.content_copy,
                                      color: Colors.white, size: 19),
                                  onPressed: () async {
                                    _armBarTimer();
                                    await Clipboard.setData(ClipboardData(
                                        text: widget.prompt));
                                    if (mounted) _toast('Prompt copied');
                                  },
                                ),
                              if (seed != null)
                                IconButton(
                                  tooltip: 'Copy seed',
                                  visualDensity: VisualDensity.compact,
                                  padding: const EdgeInsets.all(6),
                                  constraints: const BoxConstraints(
                                      minWidth: 36, minHeight: 36),
                                  icon: const Icon(Icons.tag,
                                      color: Colors.white, size: 19),
                                  onPressed: () async {
                                    _armBarTimer();
                                    await Clipboard.setData(
                                        ClipboardData(text: '$seed'));
                                    if (mounted) _toast('Seed copied');
                                  },
                                ),
                              IconButton(
                                tooltip: _rolling
                                    ? 'Page mode'
                                    : 'Rolling mode',
                                visualDensity: VisualDensity.compact,
                                padding: const EdgeInsets.all(6),
                                constraints: const BoxConstraints(
                                    minWidth: 36, minHeight: 36),
                                icon: Icon(
                                    _rolling
                                        ? Icons.view_carousel_rounded
                                        : Icons.view_day_rounded,
                                    color: _rolling
                                        ? const Color(0xFFB79CFF)
                                        : Colors.white,
                                    size: 20),
                                onPressed: widget.images.isEmpty
                                    ? null
                                    : _toggleRolling,
                              ),
                              IconButton(
                                tooltip: 'Close',
                                visualDensity: VisualDensity.compact,
                                padding: const EdgeInsets.all(6),
                                constraints: const BoxConstraints(
                                    minWidth: 36, minHeight: 36),
                                icon: const Icon(Icons.close_rounded,
                                    color: Colors.white, size: 20),
                                onPressed: () =>
                                    Navigator.of(context).maybePop(),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Generating tile: a random net of small balls joined by
/// thin lines, rippling in an irregular wave (Ruposh
/// 2026-12-27: random net wave, and the animation must not
/// lag the app / generation). Lag fixes vs the old tile:
///  - NO BackdropFilter: a blur readback per tile per frame
///    was the single most expensive thing on screen.
///  - At most 26x18 dots (was width/10 x height/10, ~1500
///    on a big tile), hashes/positions/net path precomputed
///    once per size+index and cached, 2 sine waves per dot
///    (was 3 hashes + 3 sines + Color.lerp per dot).
///  - Repaint quantized to 90 steps per 3.6s loop (~25fps,
///    was every 120Hz vsync), RepaintBoundary per tile.
///  - Only the first 4 unfinished tiles animate (see
///    _tile); waiting tiles paint the net once, still.
///  - The controller itself only ticks while generating
///    (_syncWave), never at idle.
class _DotWaveTile extends StatelessWidget {
  const _DotWaveTile(
      {required this.wave, required this.index, required this.active});
  final Animation<double> wave;
  final int index;
  final bool active;

  @override
  Widget build(BuildContext context) => ClipRRect(
        borderRadius: BorderRadius.circular(20),
        child: Stack(fit: StackFit.expand, children: [
          RepaintBoundary(
            child: active
                ? AnimatedBuilder(
                    animation: wave,
                    builder: (_, __) => CustomPaint(
                      // Quantized time: shouldRepaint sees the
                      // same value between steps, so the net
                      // repaints ~25x/s, not 120x/s.
                      painter: _DotWavePainter(
                          (wave.value * 90).floor() / 90, index, true),
                      size: Size.infinite,
                    ),
                  )
                : CustomPaint(
                    painter: _DotWavePainter(
                        (index * .37) % 1, index, false),
                    size: Size.infinite,
                  ),
          ),
          Center(
            child: Container(
              padding:
                  const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(999),
                color: Colors.black.withValues(alpha: .45),
                border: Border.all(
                    color: const Color(0xFF9D6BFF).withValues(alpha: .5)),
              ),
              child: Text(active ? 'Generating...' : 'Waiting...',
                  style: const TextStyle(
                      color: Color(0xFFE6DCFF),
                      fontSize: 14,
                      fontWeight: FontWeight.w700)),
            ),
          ),
        ]),
      );
}

/// Precomputed net geometry for one tile size+index: jittered
/// dot positions, per-dot random phases, and the joining
/// lines as ONE cached path (one drawPath per repaint).
class _NetField {
  _NetField(this.pts, this.phase, this.sizeMix, this.net);
  final List<Offset> pts;
  final List<double> phase;
  final List<double> sizeMix;
  final Path net;
}

class _DotWavePainter extends CustomPainter {
  _DotWavePainter(this.t, this.index, this.active);
  final double t;
  final int index;
  final bool active;

  static final Map<String, _NetField> _cache = {};

  _NetField _field(Size size) {
    final key = '${size.width.round()}x${size.height.round()}x$index';
    final hit = _cache[key];
    if (hit != null) return hit;
    if (_cache.length > 24) _cache.clear();
    final cols = (size.width / 15).round().clamp(14, 26);
    final rows = (size.height / 15).round().clamp(10, 18);
    final dx = size.width / cols, dy = size.height / rows;
    double hash(int x, int y, int k) {
      var h = (x * 374761393 + y * 668265263 + index * 974634211 +
              k * 2246822519) &
          0x7fffffff;
      h = (h ^ (h >> 13)) * 1274126177 & 0x7fffffff;
      return (h % 10000) / 10000.0;
    }

    final pts = <Offset>[];
    final phase = <double>[];
    final sizeMix = <double>[];
    for (var y = 0; y < rows; y++) {
      for (var x = 0; x < cols; x++) {
        final h1 = hash(x, y, 1), h2 = hash(x, y, 2);
        pts.add(Offset(dx * (x + .5 + (h2 - .5) * .55),
            dy * (y + .5 + (h1 - .5) * .55)));
        // Random per-dot phase + a loose diagonal drift, so
        // the ripple reads elomelo, never one neat sweep.
        phase.add(h1 * 6.28 + x * .16 + y * .07);
        sizeMix.add(.7 + .55 * h2);
      }
    }
    final net = Path();
    for (var y = 0; y < rows; y++) {
      for (var x = 0; x < cols; x++) {
        final i = y * cols + x;
        if (x + 1 < cols) {
          net.moveTo(pts[i].dx, pts[i].dy);
          net.lineTo(pts[i + 1].dx, pts[i + 1].dy);
        }
        if (y + 1 < rows) {
          net.moveTo(pts[i].dx, pts[i].dy);
          net.lineTo(pts[i + cols].dx, pts[i + cols].dy);
        }
      }
    }
    final field = _NetField(pts, phase, sizeMix, net);
    _cache[key] = field;
    return field;
  }

  @override
  void paint(Canvas canvas, Size size) {
    canvas.drawRect(
        Offset.zero & size, Paint()..color = const Color(0xFF120B24));
    final f = _field(size);
    final dim = active ? 1.0 : .45;
    canvas.drawPath(
        f.net,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = .7
          ..color =
              const Color(0xFF9D6BFF).withValues(alpha: .16 * dim));
    // Seamless loop: whole cycles per controller loop.
    const tau = math.pi * 2;
    final paint = Paint();
    for (var i = 0; i < f.pts.length; i++) {
      final w1 = math.sin(t * tau - f.phase[i]);
      final w2 = math.sin(t * 2 * tau + f.phase[i] * 1.7);
      final raw = (.5 + .34 * w1 + .16 * w2).clamp(0.0, 1.0).toDouble();
      final s = raw * raw * (3 - 2 * raw);
      paint.color = Color.lerp(
              const Color(0xFF6D3DF5), const Color(0xFFF0E8FF), s)!
          .withValues(alpha: (.25 + .75 * s) * dim);
      canvas.drawCircle(
          f.pts[i], (0.5 + 1.35 * s) * f.sizeMix[i], paint);
    }
  }

  @override
  bool shouldRepaint(_DotWavePainter old) =>
      old.t != t || old.index != index || old.active != active;
}
