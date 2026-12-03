// A watch grant authorizes voice turns through its paired device. It cannot sign in to Auth.
import type { Config } from './handler.ts';
import { store } from './connections.ts';

const utf8 = new TextEncoder();
const uuid = /^[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}$/i;
const reply = (body: unknown, status = 200) => Response.json(body, {status, headers: {'Cache-Control':'no-store'}});
const signatureKey = (config: Config) => crypto.subtle.importKey('raw', utf8.encode(config.serviceKey),
  {name:'HMAC',hash:'SHA-256'}, false, ['sign','verify']);

export async function issueWatchGrant(config: Config, user: string, device: string, fetcher: typeof fetch) {
  await store(config, user, device, 'list', {}, fetcher);
  const expires = Math.floor(Date.now()/1000) + 90 * 86400;
  const claims = ['wrist1',user,device,expires].join('.');
  const signature = new Uint8Array(await crypto.subtle.sign('HMAC',await signatureKey(config),utf8.encode(claims)));
  return {grant: claims + '.' + btoa(String.fromCharCode(...signature)), expires};
}

export async function watchRequest(req: Request, config: Config, fetcher: typeof fetch = fetch) {
  const token = req.headers.get('authorization')?.match(/^Watch (.{1,256})$/)?.[1] ?? '';
  const [version,user,device,expires,mac,...rest] = token.split('.');
  if (version !== 'wrist1' || rest.length || !uuid.test(user) || !uuid.test(device) ||
      !/^\d{10}$/.test(expires) || +expires <= Date.now()/1000 || !/^[A-Za-z0-9+/]{43}=$/.test(mac ?? '')) return reply({},401);
  const claims = token.slice(0, token.lastIndexOf('.'));
  if (!await crypto.subtle.verify('HMAC',await signatureKey(config),Uint8Array.from(atob(mac),c=>c.charCodeAt(0)),utf8.encode(claims))) return reply({},401);
  if (req.method !== 'POST') return reply({},405);
  try {
    // Bound chunked bodies as well as requests with Content-Length.
    const reader = req.body?.getReader();
    if (!reader) return reply({},400);
    const chunks: Uint8Array[] = [];
    let size = 0;
    while (true) {
      const {value,done} = await reader.read();
      if (done) break;
      if ((size += value.length) > 60000) { await reader.cancel(); return reply({},413); }
      chunks.push(value);
    }
    const input = JSON.parse(await new Blob(chunks.map(c=>new Uint8Array(c).buffer)).text());
    if (!input || typeof input !== 'object' || Array.isArray(input) ||
        (input.args !== undefined && (!input.args || typeof input.args !== 'object' || Array.isArray(input.args)))) return reply({},400);
    const {action,args = {}} = input;
    if (['start','audio','end'].includes(action)) {
      if (!uuid.test(args.session)) return reply({},400);
      if (action === 'start') await store(config,user,device,'list',{},fetcher);
      const res = await fetcher('http://watch-asr:8080/', {method:'POST',headers:{'Content-Type':'application/json'},
        body:JSON.stringify({action,device,session:args.session,pcm:args.pcm,seq:args.seq}),signal:AbortSignal.timeout(8000)});
      return reply(await res.json(),res.status);
    }
    // Project the existing relay onto only what a live voice turn can read or do.
    let params: Record<string,unknown> = {};
    if (action === 'submit' && typeof args.text === 'string' && args.text.trim() && args.text.length <= 16000 && uuid.test(args.client_message_id)) {
      params = {text:args.text,mode:'talk',speech:true,client_message_id:args.client_message_id};
      for (const k of ['voice','model']) if (typeof args[k] === 'string' && args[k].length <= 128) params[k] = args[k];
    } else if (action === 'cancel' && uuid.test(args.turn_id)) params = {turn_id:args.turn_id};
    else if (action === 'events' && Number.isSafeInteger(args.after) && args.after >= 0 && uuid.test(args.turn_id)) params = {after:args.after};
    else if (action !== 'bootstrap') return reply({},400);
    const res = await fetcher(config.url+'/rest/v1/rpc/assistant_client',{method:'POST',headers:{'Content-Type':'application/json',
      apikey:config.serviceKey,authorization:'Bearer '+config.serviceKey},body:JSON.stringify({p_user:user,p_device:device,p_action:action,p_args:params}),
      signal:AbortSignal.timeout(15000)});
    const body = await res.json();
    if (!res.ok) {
      const code = body.message;
      return reply({error:['device_denied','account_denied','conversation_busy','speech_unavailable','model_unavailable'].includes(code)?code:'request_failed'},
        ['device_denied','account_denied'].includes(code)?403:code==='conversation_busy'?409:400);
    }
    if (action === 'bootstrap') return reply({cursor:body.cursor,host:{online:body.host?.online},capabilities:{speech:body.capabilities?.speech}});
    if (action === 'events') {
      const rows = body.events ?? [];
      return reply({cursor:rows.at(-1)?.cursor ?? args.after,has_more:body.has_more,events:rows.filter((e:any)=>
        e.turn_id===args.turn_id && ['speech','speech_end','end','error'].includes(e.payload?.type))});
    }
    return reply({turn_id:body.turn_id,status:body.status});
  } catch (e) {
    if (e instanceof SyntaxError) return reply({},400);
    if (e instanceof Error && ['device_denied','account_denied'].includes(e.message)) return reply({},403);
    return reply({},503);
  }
}
