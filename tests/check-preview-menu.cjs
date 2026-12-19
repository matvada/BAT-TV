// Run with Playwright available and CHROMIUM_PATH set to a local Chromium binary.
const {chromium}=require('playwright');
const path=require('path');
(async()=>{
 const browser=await chromium.launch({executablePath:process.env.CHROMIUM_PATH,args:['--no-sandbox','--disable-gpu','--disable-dev-shm-usage']});
 for(const platform of ['iPhone/COURTSIDE/BATWeb','Android/app/src/main/assets'])for(const [width,height] of [[852,393],[1536,709],[1024,768]]){
  const page=await browser.newPage({viewport:{width,height},hasTouch:true});
  await page.goto('file://'+path.resolve(__dirname,'..',platform,'index.html'));
  await page.evaluate(()=>{receive({type:'role',role:'camera'});document.body.classList.add('cameraActive');toggleCameraControls(true)});
  const w=Math.min(width,height*16/9),h=w*9/16;
  const x=(width-w)/2+w*.9435,y=(height-h)/2+h*.03+w*.0265;
  const hit=await page.evaluate(({x,y})=>{const e=document.getElementById('showCameraControls'),r=e.getBoundingClientRect();return Math.abs((r.left+r.right)/2-x)<1&&Math.abs((r.top+r.bottom)/2-y)<1&&r.width>=60&&document.elementFromPoint(x,y)===e},{x,y});
  if(!hit)throw Error(platform+': menu is not aligned to the aspect-fit logo');
  await page.touchscreen.tap(x,y);
  if(await page.evaluate(()=>document.body.classList.contains('cameraClean')))throw Error('Menu did not open');
  await page.evaluate(()=>{cameraTab('live');receive({type:'destination',platform:'youtube',url:'rtmps://a.rtmps.youtube.com/live2',key:'test-key'});window.Native={dispatch:s=>(window.sent||(window.sent=[])).push(JSON.parse(s))};});
  const close=page.locator('.drawerHeader button');
  // The drawer slides in over 200ms. Measure after the transition, not during it.
  await page.waitForFunction(()=>{const d=document.getElementById('cameraControls');return !d.getAnimations().some(a=>a.playState==='running')});
  const cr=await close.boundingBox();if(!cr||cr.x<0||cr.y<0||cr.x+cr.width>width||cr.y+cr.height>height)throw Error('Close outside viewport '+platform+' '+width+'x'+height+' '+JSON.stringify(cr));
  if(!await close.evaluate(e=>{const r=e.getBoundingClientRect();return e.contains(document.elementFromPoint(r.x+r.width/2,r.y+r.height/2))}))throw Error('Close not reachable');
  await page.locator('#youtubeEventDetails summary').click();
  await page.locator('#ytCreate').click();if(await page.evaluate(()=>!!window.sent?.length))throw Error('Empty event submitted');
  await page.locator('#ytTitle').fill('Partita test');await page.locator('#ytKids').selectOption('no');await page.locator('#ytCreate').click();
  if(await page.evaluate(()=>window.sent[0]?.type!=='youtubeCreateEvent'||window.sent[0]?.privacy!=='unlisted'||window.sent[0]?.kids!==false))throw Error('Event request invalid');
  await page.evaluate(()=>{receive({type:'youtubeEvent',busy:true,message:'Creazione'});});
  if(!await page.locator('#ytCreate').isDisabled()||!await page.locator('#cameraLiveStart').isDisabled())throw Error('Duplicate event possible');
  await page.evaluate(()=>{receive({type:'youtubeEvent',busy:false,link:'https://www.youtube.com/watch?v=test',message:'Creato'});window.sent=[];});
  if(!await page.locator('#youtubeEventResult').isVisible())throw Error('Event link missing');
  await page.locator('#youtubeEventDetails summary').click();
  await page.locator('#cameraLiveStart').click();
  if(await page.evaluate(()=>!!window.sent?.length))throw Error('YouTube start without confirmation');
  await page.locator('#youtubeAuto').check();await page.locator('#cameraLiveStart').click();
  const sent=await page.evaluate(()=>window.sent);if(sent[0]?.type!=='destination'||!sent[0].youtubeAuto||sent[1]?.action!=='liveStart')throw Error('YouTube start sequence invalid');
  await page.locator('#cameraLiveStop').click();if(await page.evaluate(()=>window.sent.at(-1).action)!=='liveStop')throw Error('YouTube stop not sent');
  await page.evaluate(()=>{receive({type:'youtubeAuto',confirmed:false});receive({type:'destination',platform:'facebook',url:'rtmps://example.com/live',key:'test'});window.sent=[];});
  if(await page.locator('#youtubeSetup').isVisible())throw Error('YouTube setup visible for Facebook');
  await page.locator('#cameraLiveStart').click();if(await page.evaluate(()=>window.sent[0]?.action)!=='liveStart')throw Error('Facebook flow changed');
  console.log('PASS '+platform+' '+width+'x'+height);await page.close();
 }
 await browser.close();
})().catch(e=>{console.error(e);process.exit(1)});
