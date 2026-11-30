#!/usr/bin/env bash
# Loopback TLS tests for client roles, token handling, and Secret rotation.
set -euo pipefail
root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
work="$root/tests/.benchmark-mtls-$$"
(
	umask 077
	mkdir -- "$work"
)
trap 'rm -rf -- "$work"' EXIT
for role in server receiver cache foreign rotation; do
	openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj "/CN=$role CA" \
		-keyout "$work/$role-ca.key" -out "$work/$role-ca.crt" >/dev/null 2>&1
done
make_cert() {
	local name=$1 ca=$2 extension=$3
	openssl req -newkey rsa:2048 -nodes -subj "/CN=$name" \
		-keyout "$work/$name.key" -out "$work/$name.csr" >/dev/null 2>&1
	printf '%s\n' "$extension" >"$work/$name.ext"
	openssl x509 -req -in "$work/$name.csr" -CA "$work/$ca-ca.crt" \
		-CAkey "$work/$ca-ca.key" -set_serial "$((RANDOM + 1))" -days 1 \
		-extfile "$work/$name.ext" -out "$work/$name.crt" >/dev/null 2>&1
}
make_cert server server 'subjectAltName=IP:127.0.0.1,DNS:ghcr.io,DNS:localhost'
make_cert server-next server 'subjectAltName=IP:127.0.0.1,DNS:ghcr.io,DNS:localhost'
make_cert receiver receiver 'extendedKeyUsage=clientAuth'
make_cert receiver-next receiver 'extendedKeyUsage=clientAuth'
make_cert receiver-rotated rotation 'extendedKeyUsage=clientAuth'
make_cert wrong receiver 'extendedKeyUsage=clientAuth'
make_cert cache cache 'extendedKeyUsage=clientAuth'
make_cert foreign foreign 'extendedKeyUsage=clientAuth'
node - "$root" "$work" <<'NODE'
'use strict';
const assert = require('node:assert/strict');
const https = require('node:https');
const fs = require('node:fs');
const {spawn} = require('node:child_process');
const {X509Certificate} = require('node:crypto');
const [root,work] = process.argv.slice(2);
const read = name => fs.readFileSync(`${work}/${name}`);
const pause = ms => new Promise(resolve => setTimeout(resolve,ms));
const listen = server => new Promise(resolve => server.listen(0,'127.0.0.1',() => resolve(server.address().port)));
const close = server => new Promise(resolve => server.close(resolve));
let child, upstreamAuth, upstreamCookie;
const upstream=https.createServer({key:read('server.key'),cert:read('server.crt')},(req,res)=>{
  upstreamAuth=req.headers.authorization;
  upstreamCookie=req.headers.cookie;
  if(req.url.startsWith('/token?')) return res.writeHead(200).end('{"token":"private-token"}');
  if(req.url==='/v2/challenge') return res.writeHead(401,
    {'www-authenticate':'Bearer realm="https://ghcr.io/token",service="ghcr.io",scope="repository:demo/image:pull"'}).end();
  res.writeHead(200).end('ok');
});
const events=[];
function request(port,path,certName,headers={},servername) {
  return new Promise((resolve,reject)=>{
    const opts={host:'127.0.0.1',port,path,ca:read('server-ca.crt'),
      ...(certName ? {cert:read(`${certName}.crt`),key:read(`${certName}.key`)} : {}),
      ...(servername ? {servername} : {}),headers,agent:false};
    const req=https.get(opts,res=>{
      let body='';
      res.on('data',v=>body+=v);
      res.on('end',()=>resolve({status:res.statusCode,body,headers:res.headers,peer:res.socket?.getPeerCertificate()}));
    });
    req.on('error',reject);
  });
}
(async()=>{
  try {
    const port=await listen(upstream);
    fs.writeFileSync(`${work}/dns.js`,
      "const dns=require('node:dns');const old=dns.lookup;dns.lookup=function(h,o,c){if(h==='ghcr.io'){if(typeof o==='function'){c=o;o={}};return o.all?c(null,[{address:'127.0.0.1',family:4}]):c(null,'127.0.0.1',4)}return old.call(this,h,o,c)};\n");
    child=spawn(process.execPath,[`${root}/platform/benchmark/meter.js`],{
      env:{...process.env,NODE_OPTIONS:`--require=${work}/dns.js`,
        METER_BIND:'127.0.0.1',METER_LISTEN_PORT:'0',METER_UPSTREAM:`https://ghcr.io:${port}`,
        METER_UPSTREAM_CA:`${work}/server-ca.crt`,METER_TLS_KEY:`${work}/server.key`,
        METER_TLS_CERT:`${work}/server.crt`,METER_CLIENT_CA_FILES:`${work}/receiver-ca.crt,${work}/cache-ca.crt`,
        METER_CLIENT_IDENTITIES:`receiver=${work}/receiver.crt,cache=${work}/cache.crt`,METER_TOKEN_ENABLED:'true',
        METER_TOKEN_REALM:'https://origin-meter.fixture.svc/token'},
      stdio:['ignore','pipe','pipe']});
    let text='';
    // jscpd:ignore-start -- Independent hermetic process tests consume the same JSONL framing protocol.
    child.stdout.on('data',data=>{
      text+=data;
      while(text.includes('\n')) { const i=text.indexOf('\n');events.push(JSON.parse(text.slice(0,i)));text=text.slice(i+1); }
    });
    // jscpd:ignore-end
    for(let i=0;i<200 && !events.some(e=>e.event==='ready');i++) await pause(20);
    const meterPort=events.find(e=>e.event==='ready')?.port;
    assert.ok(meterPort,'meter did not start');
    await assert.rejects(request(meterPort,'/v2/x',null));
    await assert.rejects(request(meterPort,'/v2/x','foreign'));
    assert.equal((await request(meterPort,'/v2/x','wrong')).status,403);
    assert.equal((await request(meterPort,'/v2/x','receiver')).status,200);
    assert.equal((await request(meterPort,'/v2/x','cache')).status,200);
    const challenge = await request(meterPort,'/v2/challenge','receiver');
    assert.match(challenge.headers['www-authenticate'], /realm="https:\/\/origin-meter\.fixture\.svc\/token"/);
    const cacheChallenge = await request(meterPort,'/v2/challenge','cache');
    assert.match(cacheChallenge.headers['www-authenticate'], /realm="https:\/\/ghcr\.io\/token"/);
    const tokenPath='/token?service=ghcr.io&scope=repository%3Ademo%2Fimage%3Apull';
    const token=await request(meterPort,tokenPath,'cache',{authorization:'Bearer secret',cookie:'secret'});
    assert.equal(token.status,200); assert.equal(token.body,'{"token":"private-token"}');
    assert.equal(upstreamAuth,undefined); assert.equal(upstreamCookie,undefined);
    assert.equal((await request(meterPort,'/token?service=other&scope=repository:x/y:pull','cache')).status,400);
    assert.equal((await request(meterPort,'/token?service=ghcr.io&scope=repository:x/y:push','cache')).status,400);
    assert.equal((await request(meterPort,tokenPath+'&extra=secret','cache')).status,400);
    fs.copyFileSync(`${work}/receiver-next.crt`,`${work}/receiver.crt`);
    fs.copyFileSync(`${work}/receiver-next.key`,`${work}/receiver.key`);
    assert.equal((await request(meterPort,'/v2/x','receiver-next')).status,200);
    assert.equal((await request(meterPort,'/v2/x','wrong')).status,403);
    fs.copyFileSync(`${work}/server-next.crt`,`${work}/server.crt`);
    fs.copyFileSync(`${work}/server-next.key`,`${work}/server.key`);
    await pause(1300);
    const rotated=await request(meterPort,'/v2/x','receiver-next',{},'localhost');
    assert.equal(rotated.status,200);
    assert.equal(new X509Certificate(rotated.peer.raw).fingerprint256,
      new X509Certificate(read('server-next.crt')).fingerprint256);
    fs.copyFileSync(`${work}/rotation-ca.crt`,`${work}/receiver-ca.crt`);
    fs.copyFileSync(`${work}/receiver-rotated.crt`,`${work}/receiver.crt`);
    await pause(1300);
    assert.equal((await request(meterPort,'/v2/x','receiver-rotated',{},'localhost')).status,200);
    await assert.rejects(request(meterPort,'/v2/x','receiver-next',{},'localhost'));
    await pause(100);
    assert.ok(events.some(e=>e.event==='start' && e.client_identity==='receiver'));
    assert.ok(events.some(e=>!e.event && e.client_identity==='cache' && e.path==='/token'));
    assert.ok(!JSON.stringify(events).includes('secret'));
    assert.ok(!JSON.stringify(events).includes('private-token'));
    assert.ok(!JSON.stringify(events).includes('scope='));
    console.log('PASS: role-bound mTLS, GHCR token validation and TLS rotation');
  } finally { if(child) child.kill('SIGTERM'); await close(upstream); }
})().catch(err=>{console.error(err.message);process.exitCode=1;});
NODE
