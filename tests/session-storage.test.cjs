const test=require('node:test'),assert=require('node:assert/strict'),fs=require('node:fs'),vm=require('node:vm');
// The login lives in localStorage: shared by tabs, kept across browser restarts, and older per-tab logins move over.
const store=init=>{const m=new Map(Object.entries(init||{}));return {m,getItem:k=>m.has(k)?m.get(k):null,setItem:(k,v)=>m.set(k,String(v)),removeItem:k=>m.delete(k)};};
function load({local,tab,fetch}={}){const listeners={};const ctx={window:{ARTSY_CONFIG:{supabaseUrl:'https://test.supabase.co',supabaseAnonKey:'public-key'}},localStorage:local,sessionStorage:tab,fetch,AbortSignal,URLSearchParams,history:{replaceState(){}},location:{hash:'',origin:'https://example.test',pathname:'/'},addEventListener:(t,f)=>{listeners[t]=f;}};vm.runInNewContext(fs.readFileSync('api.js','utf8'),ctx);return {backend:ctx.window.backend,listeners};}
const ok=body=>async()=>({ok:true,status:200,json:async()=>body,text:async()=>JSON.stringify(body)});
const S=t=>JSON.stringify({access_token:'a'+t,refresh_token:'r'+t});

test('a login is saved in localStorage, so new tabs and restarts keep it',async()=>{
 const local=store(),tab=store();const {backend}=load({local,tab,fetch:ok({access_token:'a1',refresh_token:'r1'})});
 await backend.login('x@example.test','pw');
 assert.equal(local.m.get('artsy-session'),S(1));assert.equal(tab.m.has('artsy-session'),false);
 const other=load({local,tab:store()}).backend;assert.equal(other.session.access_token,'a1');
});
test('an older login in sessionStorage moves to localStorage',async()=>{
 const local=store(),tab=store({'artsy-session':S(0)});const {backend}=load({local,tab,fetch:ok({access_token:'a1',refresh_token:'r1'})});
 assert.equal(backend.session.access_token,'a0');await backend.initialize();
 assert.equal(local.m.get('artsy-session'),S(1));assert.equal(tab.m.has('artsy-session'),false);
});
test('log out clears the login everywhere; other tabs follow',async()=>{
 const local=store({'artsy-session':S(1)}),tab=store({'artsy-session':S(0)});const a=load({local,tab,fetch:ok({})}),b=load({local,tab:store()});
 await a.backend.logout();assert.equal(local.m.has('artsy-session'),false);assert.equal(tab.m.has('artsy-session'),false);
 b.listeners.storage({key:'artsy-session',newValue:null});assert.equal(b.backend.session,null);
 b.listeners.storage({key:'artsy-session',newValue:S(2)});assert.equal(b.backend.session.access_token,'a2');
});
test('a failed refresh keeps a newer login another tab saved meanwhile',async()=>{
 const local=store({'artsy-session':S(1)});const {backend}=load({local,tab:store(),fetch:async()=>{local.m.set('artsy-session',S(2));return {ok:false,status:400,json:async()=>({}),text:async()=>'{}'};}});
 await backend.initialize();assert.equal(backend.session.access_token,'a2');assert.equal(local.m.get('artsy-session'),S(2));
});
test('a failed refresh of the latest login logs out',async()=>{
 const local=store({'artsy-session':S(1)});const {backend}=load({local,tab:store(),fetch:async()=>({ok:false,status:400,json:async()=>({}),text:async()=>'{}'})});
 await backend.initialize();assert.equal(backend.session,null);assert.equal(local.m.has('artsy-session'),false);
});
