#!/usr/bin/env bash
# Hermetic loopback TLS registry/CDN test. No fake CLIs or cloud resources.
set -euo pipefail
root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
work="$root/tests/.benchmark-meter-unit-$$"
(
	umask 077
	mkdir -- "$work"
)
trap 'rm -rf -- "$work"' EXIT
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj '/CN=127.0.0.1' \
	-addext 'subjectAltName=IP:127.0.0.1' -keyout "$work/key" -out "$work/cert" \
	>"$work/openssl.log" 2>&1
node - "$root" "$work" <<'NODE'
'use strict';
const assert = require('node:assert/strict');
const https = require('node:https');
const fs = require('node:fs');
const {spawn,execFileSync} = require('node:child_process');
const {createHash} = require('node:crypto');
const {analyze} = require(`${process.argv[2]}/platform/benchmark/analyze.js`);
const work = process.argv[3];
const cert = fs.readFileSync(`${work}/cert`);
const key = fs.readFileSync(`${work}/key`);
const hash = body => `sha256:${createHash('sha256').update(body).digest('hex')}`;
const json = value => Buffer.from(JSON.stringify(value));
const layer1 = Buffer.from('real-layer-one');
const layer2 = Buffer.from('other-architecture-layer');
const config1 = json({architecture:'amd64'});
const config2 = json({architecture:'arm64'});
const manifestType = 'application/vnd.oci.image.manifest.v1+json';
const indexType = 'application/vnd.oci.image.index.v1+json';
const descriptor = (digest, mediaType) => ({digest, mediaType, size:999999999});
const makeManifest = (config, layer) => json({schemaVersion:2, mediaType:manifestType,
  config:descriptor(hash(config),'application/vnd.oci.image.config.v1+json'),
  layers:[descriptor(hash(layer),'application/vnd.oci.image.layer.v1.tar+gzip')]});
const manifest1 = makeManifest(config1, layer1);
const manifest2 = makeManifest(config2, layer2);
const index = json({schemaVersion:2, mediaType:indexType,
  manifests:[descriptor(hash(manifest1),manifestType),descriptor(hash(manifest2),manifestType)]});
const blobs = new Map([[hash(layer1),layer1],[hash(layer2),layer2],
  [hash(config1),config1],[hash(config2),config2],[hash(index),index]]);
const manifests = new Map([[hash(manifest1),manifest1],[hash(manifest2),manifest2]]);
let cdnPort, child;
let registryRequests = 0, cdnRequests = 0, redirectTarget;
let leakedAuth = false, leakedClientCert = false;
let holdNext = false;
let releaseHeld;
const cdn = https.createServer({key,cert,ca:cert,requestCert:true,rejectUnauthorized:false}, (req,res) => {
  cdnRequests++;
  if (req.headers.authorization) leakedAuth = true;
  if (req.socket.getPeerCertificate().raw) leakedClientCert = true;
  const body = blobs.get(req.url.split('?')[0].split('/').pop());
  if (!body) return res.writeHead(404).end();
  if (holdNext) {
    holdNext = false;
    releaseHeld = () => res.writeHead(200, {'content-length':String(body.length)}).end(body);
    return;
  }
  if (req.headers.range === 'bytes=0-3') {
    res.writeHead(206, {'content-range':`bytes 0-3/${body.length}`,'content-length':'4'});
    return res.end(body.subarray(0,4));
  }
  res.writeHead(200, {'content-length':String(body.length)}).end(body);
});
const registry = https.createServer({key,cert,ca:cert,requestCert:true,rejectUnauthorized:true}, (req,res) => {
  registryRequests++;
  if (redirectTarget) return res.writeHead(307,{location:redirectTarget}).end();
  const path = req.url.split('?')[0];
  const digest = path.split('/').pop();
  let body = manifests.get(digest);
  if (path.includes('/manifests/')) {
    if (digest === `sha256:${'0'.repeat(64)}`) body = manifest1;
    if (!body) return res.writeHead(404).end();
    return res.writeHead(200, {'content-type':manifestType,
      'docker-content-digest':hash(body),'content-length':String(body.length)}).end(body);
  }
  body = blobs.get(digest);
  if (!body) return res.writeHead(404).end();
  if (digest === hash(layer1) || digest === hash(layer2))
    return res.writeHead(307,{location:`https://127.0.0.1:${cdnPort}/payload/${digest}?signature=secret`}).end();
  return res.writeHead(200, {'content-type':'application/octet-stream',
    'content-length':String(body.length)}).end(body);
});
const listen = server => new Promise(resolve => server.listen(0,'127.0.0.1',() => resolve(server.address().port)));
const close = server => new Promise(resolve => server.close(resolve));
const events = [];
const pause = ms => new Promise(resolve => setTimeout(resolve,ms));
function get(port,path,headers={}) {
  return new Promise((resolve,reject) => {
    const request = https.get({host:'127.0.0.1',port,path,ca:cert,
      headers:{authorization:'Bearer test-secret',...headers}}, res => {
      const chunks=[];
      res.on('data', c => chunks.push(c));
      res.on('end', () => resolve({status:res.statusCode,body:Buffer.concat(chunks)}));
    });
    request.on('error',reject);
  });
}
(async () => {
  try {
    cdnPort = await listen(cdn);
    const registryPort = await listen(registry);
    child = spawn(process.execPath,[`${process.argv[2]}/platform/benchmark/meter.js`],{
      env:{...process.env,METER_BIND:'127.0.0.1',METER_LISTEN_PORT:'0',
        METER_UPSTREAM:`https://127.0.0.1:${registryPort}`, METER_UPSTREAM_CA:`${work}/cert`,
        METER_UPSTREAM_CLIENT_CERT:`${work}/cert`,METER_UPSTREAM_CLIENT_KEY:`${work}/key`,
        METER_TLS_KEY:`${work}/key`,METER_TLS_CERT:`${work}/cert`,
        METER_REDIRECT_HOSTS:`127.0.0.1:${cdnPort}`,NODE_EXTRA_CA_CERTS:`${work}/cert`},
      stdio:['ignore','pipe','pipe']});
    let text='';
    child.stdout.on('data', data => {
      text += data.toString();
      while (text.includes('\n')) {
        const i=text.indexOf('\n'); events.push(JSON.parse(text.slice(0,i))); text=text.slice(i+1);
      }
    });
    for (let i=0;i<100 && !events.some(e=>e.event==='ready');i++) await pause(20);
    const port=events.find(e=>e.event==='ready')?.port;
    assert.ok(port,'meter did not start');
    const url=`https://127.0.0.1:${port}`;
    const barriers=JSON.parse(execFileSync(process.execPath,
      [`${process.argv[2]}/platform/benchmark/barrier.js`,url,url,`${work}/cert`],
      {encoding:'utf8'}));
    assert.match(barriers.peer,/^[a-f0-9]{32}$/);
    assert.match(barriers.origin,/^[a-f0-9]{32}$/);
    assert.notEqual(barriers.peer,barriers.origin);
    await pause(20);
    assert.ok(events.some(e => e.event==='barrier' && e.marker===barriers.peer));
    assert.ok(events.some(e => e.event==='barrier' && e.marker===barriers.origin));
    const base='/v2/test/image';
    for (const [path,headers] of [
      [`${base}/blobs/${hash(index)}`,{}],
      [`${base}/manifests/${hash(manifest1)}`,{}],
      [`${base}/manifests/${hash(manifest2)}`,{}],
      [`${base}/blobs/${hash(config1)}`,{}],
      [`${base}/blobs/${hash(config2)}`,{}],
      [`${base}/blobs/${hash(layer1)}`,{}],
      [`${base}/blobs/${hash(layer1)}`,{range:'bytes=0-3'}],
      [`${base}/blobs/${hash(layer2)}`,{}]
    ]) assert.ok([200,206].includes((await get(port,path,headers)).status));
    for (let i=0;i<100 && events.filter(e=>e.path && !e.event).length<8;i++) await pause(20);
    const recorded=events.filter(e=>e.path && !e.event);
    const result=analyze(hash(index),{origin:recorded,peer:[]});
    assert.equal(result.upstream_layer_bytes,layer1.length+4+layer2.length);
    assert.equal(result.peer_layer_bytes,0);
    assert.equal(recorded.filter(e=>e.blob && e.redirects>0).length,3);
    assert.equal(leakedAuth,false,'authorization reached redirected CDN');
    assert.equal(leakedClientCert,false,'client certificate reached redirected CDN');
    assert.ok(!JSON.stringify(recorded).includes('test-secret'));
    assert.ok(!JSON.stringify(recorded).includes('signature=secret'));
    holdNext=true;
    const pending=get(port,`${base}/blobs/${hash(layer2)}`);
    for (let i=0;i<100 && !releaseHeld;i++) await pause(20);
    assert.ok(releaseHeld,'slow blob was not requested');
    let barrierDone=false;
    const barrier=get(port,'/__benchmark/barrier',{'x-benchmark-marker':'a'.repeat(32)})
      .then(result=>{barrierDone=true; return result;});
    await pause(100);
    assert.equal(barrierDone,false,'barrier returned while blob was in flight');
    releaseHeld();
    assert.equal((await pending).status,200);
    assert.equal((await barrier).status,200);
    for (let i=0;i<100 && !events.some(e=>e.event==='barrier');i++) await pause(20);
    assert.equal(events.at(-1).event,'barrier');
    assert.equal(events.at(-1).active,0);
    releaseHeld=null;
    holdNext=true;
    const abortReq=https.get({host:'127.0.0.1',port,ca:cert,
      path:`${base}/blobs/${hash(layer2)}`});
    abortReq.on('error',()=>{});
    for (let i=0;i<100 && !releaseHeld;i++) await pause(20);
    assert.ok(releaseHeld,'abort test did not reach upstream');
    const abortedID=events.filter(e=>e.event==='start').at(-1).id;
    abortReq.destroy();
    try {
      for (let i=0;i<150 && !events.some(e=>e.id===abortedID && !e.event);i++) await pause(20);
      assert.equal(events.find(e=>e.id===abortedID && !e.event)?.complete,false,
        'aborted request did not settle as incomplete');
    } finally { releaseHeld(); }
    const wrong=`${base}/manifests/sha256:${'0'.repeat(64)}`;
    assert.equal((await get(port,wrong)).status,200);
    for (let i=0;i<100 && !events.some(e=>e.path===wrong && !e.event);i++) await pause(20);
    assert.equal(events.find(e=>e.path===wrong && !e.event).manifest_valid,false);
    assert.throws(()=>analyze(hash(index),{origin:events.filter(e=>e.path && !e.event && e.id!==abortedID),peer:[]}),/manifest/);
    const registryBefore = registryRequests, cdnBefore = cdnRequests;
    for (const path of [
      `https://127.0.0.1:${cdnPort}/v2/probe`,
      `//127.0.0.1:${cdnPort}/v2/probe`,
      `https://user@127.0.0.1:${cdnPort}/v2/probe`,
      '/v2/%2e%2e/private',
      '/v2/../../private',
    ]) assert.equal((await get(port,path)).status,400,`SSRF request was accepted: ${path}`);
    assert.equal(registryRequests,registryBefore,'rejected URL reached the registry');
    assert.equal(cdnRequests,cdnBefore,'rejected URL reached another origin');
    const rejectedRedirects = [
      `https://localhost:${cdnPort}/payload/${hash(layer1)}`,
      `http://127.0.0.1:${cdnPort}/payload/${hash(layer1)}`,
      `https://user:password@127.0.0.1:${cdnPort}/payload/${hash(layer1)}`,
      `https://127.0.0.1:${port}/payload/${hash(layer1)}`,
    ];
    for (const [i,target] of rejectedRedirects.entries()) {
      redirectTarget = target;
      const path = `${base}/blobs/sha256:${String(i+1).repeat(64)}`;
      assert.equal((await get(port,path)).status,502,'unsafe redirect was accepted');
      for (let n=0;n<100 && !events.some(e=>e.path===path && e.error==='redirect_rejected');n++) await pause(20);
      assert.ok(events.some(e=>e.path===path && e.error==='redirect_rejected'),
        'redirect must be rejected by policy, not a connection failure');
    }
    assert.equal(cdnRequests,cdnBefore,'rejected redirect reached another origin');
    redirectTarget = undefined;
    console.log('PASS: SSRF origin, normalized traversal, redirect host, scheme and credentials guards');
    console.log('PASS: loopback TLS OCI graph, redirected body bytes, retries, and digest validation');
  } finally {
    if (child) child.kill('SIGTERM');
    await close(registry); await close(cdn);
  }
})().catch(err=>{console.error(err.message); process.exitCode=1;});
NODE
