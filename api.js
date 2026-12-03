'use strict';
window.backend = (()=>{
 const config=window.ARTSY_CONFIG||{}; const ready=!!(config.supabaseUrl&&config.supabaseAnonKey);
 // The login is kept in localStorage, so it is shared by every tab and survives a browser restart (Log out clears it).
 // Older logins in this tab's sessionStorage are picked up once and moved; sessionStorage is used only if localStorage is blocked.
 const SESSION_KEY='artsy-session',store=name=>{try{return globalThis[name]||null;}catch{return null;}};
 let session=null;for(const name of ['localStorage','sessionStorage']){try{const v=store(name)?.getItem(SESSION_KEY);if(v){session=JSON.parse(v);break;}}catch{}}
 const persist=s=>{session=s;const v=s?JSON.stringify(s):null;let kept=false;try{const l=store('localStorage');if(l){v?l.setItem(SESSION_KEY,v):l.removeItem(SESSION_KEY);kept=!!v;}}catch{}try{const t=store('sessionStorage');if(t){v&&!kept?t.setItem(SESSION_KEY,v):t.removeItem(SESSION_KEY);}}catch{}};
 // Another tab signed in, refreshed the token or logged out: follow it, so no tab keeps a stale refresh token.
 try{globalThis.addEventListener?.('storage',e=>{if(e.key===SESSION_KEY){try{session=JSON.parse(e.newValue||'null');}catch{session=null;}}});}catch{}
 async function request(path,{method='GET',body,auth=true,headers={}}={}){
  if(!ready)throw Error('NOT_CONFIGURED');
  const res=await fetch(config.supabaseUrl+path,{method,headers:{apikey:config.supabaseAnonKey,'Content-Type':'application/json',...(auth&&session?{Authorization:'Bearer '+session.access_token}:{}),...headers},body:body===undefined?undefined:JSON.stringify(body)});
  const text=await res.text();let data;try{data=text?JSON.parse(text):null;}catch{data=null;}
  if(!res.ok){const e=Error('REQUEST_FAILED');e.status=res.status;e.code=typeof data?.error_code==='string'?data.error_code:typeof data?.code==='string'?data.code:'';e.detail=typeof data?.message==='string'?data.message:'';throw e;}return data;
 }
 return {ready,get session(){return session;},
 async initialize(){if(!ready)return; const p=new URLSearchParams(location.hash.slice(1));if(p.has('access_token')&&p.has('refresh_token')){persist({access_token:p.get('access_token'),refresh_token:p.get('refresh_token')});history.replaceState(null,'',location.pathname+location.search+'#account');}
 if(session){const used=session.refresh_token;try{const refreshed=await request('/auth/v1/token?grant_type=refresh_token',{method:'POST',body:{refresh_token:used},auth:false});persist(refreshed);}catch{/* another tab may have refreshed the shared login meanwhile: keep its token, log out only if ours was the latest */let now=null;try{now=JSON.parse(store('localStorage')?.getItem(SESSION_KEY)||'null');}catch{}if(now?.refresh_token&&now.refresh_token!==used)session=now;else persist(null);}}},
 async login(email,password){persist(await request('/auth/v1/token?grant_type=password',{method:'POST',body:{email,password},auth:false}));},
 async signup(email,password){const result=await request('/auth/v1/signup?redirect_to='+encodeURIComponent(location.origin+location.pathname),{method:'POST',auth:false,body:{email,password}});if(result?.access_token)persist(result);return result;},
 reset:email=>request('/auth/v1/recover?redirect_to='+encodeURIComponent(location.origin+location.pathname),{method:'POST',auth:false,body:{email}}),
 async logout(){try{await request('/auth/v1/logout',{method:'POST'});}finally{persist(null);}},
 user:()=>request('/auth/v1/user'),
 profile:data=>request('/auth/v1/user',{method:'PUT',body:{data:{...(data.profile_kind?{profile_kind:data.profile_kind}:{}),display_name:data.display_name,avatar_image:data.avatar_image,...(data.taste_cards?{taste_cards:data.taste_cards}:{})}}}),
 password:password=>request('/auth/v1/user',{method:'PUT',body:{password}}),
 socialRows:(table,query='')=>request('/rest/v1/'+table+'?select=*'+query),
 socialSave:(table,row,conflict)=>request('/rest/v1/'+table+(conflict?'?on_conflict='+conflict:''),{method:'POST',body:row,headers:{Prefer:conflict?'resolution=merge-duplicates,return=representation':'return=representation'}}),
 rpc:(name,body={})=>request('/rest/v1/rpc/'+name,{method:'POST',body}),
 changes:(query='')=>request('/rest/v1/changes?select=*,outdated_paths'+query),
 posts:()=>request('/rest/v1/rpc/public_catalog',{method:'POST',body:{}}),
 importedState:()=>request('/rest/v1/rpc/imported_story_state',{method:'POST',body:{},auth:false}),
 drafts:()=>request('/rest/v1/posts?select=*&order=created_at.desc'),
 save:post=>request('/rest/v1/posts'+(post.id?'?id=eq.'+encodeURIComponent(post.id):''),{method:post.id?'PATCH':'POST',body:{title:post.title,summary:post.summary,body:post.body,language:post.language,images:post.images||[],author:post.author||'',source:post.source||'',links:post.links||[],translations:post.translations||{},rich_body:post.rich_body||'',image_meta:post.image_meta||{},design:post.design||{},...(!post.id&&post.source_id?{source_id:post.source_id}:{})},headers:{Prefer:'return=representation'}}),
 async uploadSubmission(file){if(!session)throw Error('loginRequired');if(file.size>10485760)throw Error('imageTooLarge');if(!['image/jpeg','image/png','image/webp'].includes(file.type))throw Error('imageFormat');const u=await request('/auth/v1/user');const path=u.id+'/'+crypto.randomUUID()+'.'+file.type.split('/')[1];const r=await fetch(config.supabaseUrl+'/storage/v1/object/submission-images/'+path,{method:'POST',headers:{apikey:config.supabaseAnonKey,Authorization:'Bearer '+session.access_token,'Content-Type':file.type},body:file,signal:AbortSignal.timeout(45000)});if(!r.ok)throw Error('imageUploadFailed');return config.supabaseUrl+'/storage/v1/object/public/submission-images/'+path;},
 async uploadAvatar(file){
 if(!ready||!session)throw Error('NOT_CONFIGURED');
 if(file.type!=='image/jpeg'||file.size>2097152)throw Error('avatarInvalid');
 const current=await request('/auth/v1/user');
 const path=current.id+'/'+crypto.randomUUID()+'.jpg';
 const res=await fetch(config.supabaseUrl+'/storage/v1/object/avatars/'+path,{method:'POST',signal:AbortSignal.timeout(45000),headers:{apikey:config.supabaseAnonKey,Authorization:'Bearer '+session.access_token,'Content-Type':'image/jpeg'},body:file});
 if(!res.ok)throw Error('REQUEST_FAILED');return config.supabaseUrl+'/storage/v1/object/public/avatars/'+path;
 },
 async upload(file){
 if(!ready||!session)throw Error('NOT_CONFIGURED');
 if(file.size>10485760)throw Error('imageTooLarge');if(!['image/jpeg','image/png','image/webp'].includes(file.type))throw Error('imageFormat');
 const path=crypto.randomUUID()+'.'+({'image/jpeg':'jpg','image/png':'png','image/webp':'webp'}[file.type]);
 const res=await fetch(config.supabaseUrl+'/storage/v1/object/post-images/'+path,{method:'POST',signal:AbortSignal.timeout(45000),headers:{apikey:config.supabaseAnonKey,Authorization:'Bearer '+session.access_token,'Content-Type':file.type},body:file});
 if(!res.ok)throw Error('REQUEST_FAILED');return config.supabaseUrl+'/storage/v1/object/public/post-images/'+path;
 },
 deliver:()=>request('/functions/v1/deliver',{method:'POST',body:{}}),
 deliveries:()=>request('/rest/v1/deliveries?select=status&limit=10000'),
 };
})();
