// A home PDS forwards authenticated application calls to a separate AppView.
// Ordinary MCP transport exercises the agent's own identity, never public services.
import assert from 'node:assert/strict';
import http from 'node:http';
import {mkdtemp, rm} from 'node:fs/promises';
import {tmpdir} from 'node:os';
import {join} from 'node:path';
import {pathToFileURL} from 'node:url';
const sdk = process.env.MCP_CLIENT_PATH;
const {Client} = await import(pathToFileURL(join(sdk, 'dist/index.mjs')));
const {StdioClientTransport} = await import(pathToFileURL(join(sdk, 'dist/stdio.mjs')));
const root = await mkdtemp(join(tmpdir(), 'at-mcp-external-'));
const did = 'did:plc:external';
const authority = 'did:web:api.delve.town#bsky_appview';
const calls = [], writes = [], faults = [];
let membership = {did, status: 'active', suspended: false, revision: 1, joined: true};
let membershipFailure = false;
let timelineUnimplemented = false;
let timelineRequests = 0;
function send(res, status, body) { res.writeHead(status, {'content-type':'application/json'}); res.end(JSON.stringify(body)); }
async function body(req) { let data=''; for await (const chunk of req) data+=chunk; return data ? JSON.parse(data) : {}; }
// A post's record key is a TID, and at_mcp refuses a post URI whose key is not one.
const TID='234567abcdefghijklmnopqrstuvwxyz';
function tid(n) { return ('3k'+[...n.toString(32)].map(c=>TID[parseInt(c,32)]).join('')).padEnd(13,'2'); }
function view(record, n) { return {uri:`at://${did}/town.delve.feed.post/${tid(n)}`, cid:`bafy${n}`, author:{did,handle:'external.test'}, record, viewer:{}}; }
const appview = http.createServer(async (req,res) => {
  const url = new URL(req.url,'http://localhost');
  calls.push(url.pathname);
  if (req.headers.authorization !== 'Bearer fixture-external') return send(res,401,{error:'AuthRequired'});
  if(url.pathname.endsWith('membership.getMembership')) {
    if(membershipFailure) return send(res,503,{error:'UpstreamFailure',message:'Membership unavailable'});
    return send(res,200,{enabled:true,...(membership===undefined?{}:{membership})});
  }
  if(url.pathname.endsWith('actor.getProfile')) return send(res,200,{did,handle:'external.test'});
  // No saved settings for new posts: a post leaving its rules out is open.
  if(url.pathname.endsWith('actor.getPreferences')) return send(res,200,{preferences:[]});
  if(url.pathname.endsWith('feed.getTimeline')) return send(res,200,{feed:writes.map((r,i)=>({post:view(r,i+1)}))});
  if(url.pathname.endsWith('feed.getPosts')) {
    assert.equal(url.searchParams.getAll('uris').length,2);
    return send(res,200,{posts:writes.map((r,i)=>view(r,i+1))});
  }
  if(url.pathname.endsWith('graph.muteActor') || url.pathname.endsWith('notification.updateSeen')) {await body(req); return send(res,200,{});}
  return send(res,404,{error:'UnsupportedFixtureCall'});
});
await new Promise(resolve=>appview.listen(0,'127.0.0.1',resolve));
const appOrigin=`http://127.0.0.1:${appview.address().port}`;
const pds = http.createServer(async (req,res) => {
  try {
    const url = new URL(req.url,'http://localhost');
    if(url.pathname.endsWith('feed.getTimeline')) {
      timelineRequests++;
      if(timelineUnimplemented) return send(res,501,{error:'NotImplemented',message:'Timeline operation is not implemented'});
    }
    if(url.pathname.includes('/town.delve.')) {
      if(req.headers['atproto-proxy']!==authority) return send(res,400,{error:'WrongService',message:'Town calls require AppView proxy'});
      const data=await body(req);
      const proxied=await fetch(appOrigin+req.url,{method:req.method,headers:{authorization:req.headers.authorization,'content-type':'application/json'},...(req.method==='POST'?{body:JSON.stringify(data)}:{})});
      return send(res,proxied.status,await proxied.json());
    }
    assert.equal(req.headers['atproto-proxy'],undefined,'home PDS calls must not proxy');
    const data=await body(req);
    if(url.pathname.endsWith('com.atproto.server.createSession')) return send(res,200,{did,handle:'external.test',accessJwt:'fixture-external',refreshJwt:'fixture-refresh'});
    if(url.pathname.endsWith('com.atproto.repo.createRecord')) {
      assert.equal(data.repo,did); assert.equal(data.collection,'town.delve.feed.post');
      assert.equal(data.record.$type,'town.delve.feed.post'); writes.push(data.record);
      if(data.record.text==='uncertain') {req.socket.destroy(); return;}
      return send(res,200,{uri:`at://${did}/${data.collection}/${tid(writes.length)}`,cid:`bafy${writes.length}`});
    }
    return send(res,404,{error:'UnsupportedFixtureCall'});
  } catch(e) { faults.push(e.message); send(res,500,{error:'FixtureAssertion',message:e.message}); }
});
await new Promise(resolve=>pds.listen(0,'127.0.0.1',resolve));
const client=new Client({name:'external-identity-proof',version:'1'});
const transport=new StdioClientTransport({command:process.env.TEST_EXTERNAL_COMMAND,args:JSON.parse(process.env.TEST_EXTERNAL_ARGS||'[]'),stderr:'pipe',env:{PATH:process.env.PATH,LANG:'C',LC_ALL:'C',AT_MCP_NETWORK:'delve',AT_MCP_HANDLE:'external.test',AT_MCP_APP_PASSWORD:'fixture',AT_MCP_SERVICE:`http://127.0.0.1:${pds.address().port}`,AT_MCP_STATE_DIR:join(root,'state')}});
let diagnostics='';transport.stderr?.on('data',s=>diagnostics+=s);
// A read answers in text alone unless asked for json, which this proof reads.
// identity_status, a status tool, always returns its structured content.
const READS=new Set(['get_membership','get_profile','get_timeline','get_posts']);
let last;
async function call(name,args={},error=false) {
  const read=READS.has(name);
  const result=await client.callTool({name,arguments:read?{...args,format:'json'}:args});
  assert.equal(Boolean(result.isError),error,JSON.stringify(result));
  const text=result.content.find(x=>x.type==='text').text;
  if(!error) {
    // A write says what it did in words ("Done: mute."), its structured
    // content kept; anything else answers JSON matching it.
    let parsed; try {parsed=JSON.parse(text);} catch {}
    if(parsed===undefined) {
      assert.ok(!READS.has(name),`${name} answered text that isn't JSON`);
      assert.ok(text.trim()!=='',`${name} answered no words`);
      if(result.structuredContent?.uri) assert.ok(text.includes(result.structuredContent.uri),`${name} text omits ${result.structuredContent.uri}`);
    } else assert.deepEqual(parsed,result.structuredContent);
    last=text;
  }
  if(read&&!error) {
    // Unasked, a model gets readable text naming each post or account, and nothing structured.
    const plain=await client.callTool({name,arguments:args});
    assert.equal(plain.structuredContent,undefined,`${name} returned structured content unasked`);
    const reading=plain.content.find(x=>x.type==='text').text;
    if(['get_timeline','get_posts'].includes(name)) for(const item of result.structuredContent.items) assert.ok(reading.includes(item.uri),`${name} text omits ${item.uri}`);
    else if(name==='get_profile') assert.ok(reading.includes(`@${result.structuredContent.handle}`),`${name} text omits the handle`);
    else assert.deepEqual(JSON.parse(reading),result.structuredContent);
  }
  return result.structuredContent;
}
try {
  await client.connect(transport);
  const identity=await call('identity_status'); assert.equal(identity.did,did);
  assert.equal((await call('get_membership')).membership.joined,true);
  assert.equal((await call('get_profile')).did,did);
  assert.equal((await call('get_timeline')).count,0);
  timelineUnimplemented=true;
  const before=timelineRequests;
  const unsupported=await client.callTool({name:'get_timeline',arguments:{format:'json'}});
  assert.equal(unsupported.isError,true);
  const guidance=unsupported.content.find(x=>x.type==='text').text;
  assert.deepEqual(unsupported.structuredContent,{code:'upstream_not_implemented',http_status:501,upstream_message:'Timeline operation is not implemented',retry:'no',message:guidance});
  assert.match(guidance,/Trying again will not help/);
  assert.match(guidance,/not implemented/);
  assert.doesNotMatch(guidance,/retrying later|proxy|incompatib/i);
  assert.equal(timelineRequests,before+1,'unsupported operation must not retry');
  timelineUnimplemented=false;
  const post=await call('post',{text:'external account in town'});
  assert.ok(post.uri.includes('/town.delve.feed.post/'));
  const read=await call('get_posts',{uris:[post.uri,post.uri]});
  assert.equal(read.items[0].text,'external account in town');
  await call('mute',{actor:'did:plc:other'});
  assert.equal(last,'Done: mute.');
  // With no time it marks only up to what this connection read; it read none.
  await call('update_seen',{seen_at:'2026-11-29T00:00:00.000Z'});
  membership=undefined; assert.equal((await call('get_membership')).membership,null);
  membership={did,status:'withdrawn',suspended:false,revision:2,joined:false};
  assert.equal((await call('get_membership')).membership.joined,false);
  membership={did,status:'active',suspended:true,revision:3,joined:true};
  assert.equal((await call('get_membership')).membership.suspended,true);
  membership={did,status:'active'}; await call('get_membership',{},true);
  membershipFailure=true; await call('get_membership',{},true);
  const unknown=await call('post',{text:'uncertain'},true);
  assert.equal(unknown.code,'write_outcome_unknown');
  assert.equal(writes.filter(x=>x.text==='uncertain').length,1,'uncertain writes must never retry');
  assert.equal(writes.length,2); assert.deepEqual(faults,[]);
  console.log(JSON.stringify({external_identity:did,appview_calls:calls.length,home_writes:writes.length,membership_states:true,unknown_write_not_retried:true}));
} catch(error) {throw new Error(`${error.stack}\n${diagnostics}`);}
finally {await client.close(); await new Promise(r=>pds.close(r)); await new Promise(r=>appview.close(r)); await rm(root,{recursive:true,force:true});}
