async function authorize(r) {
  const path = r.variables.request_uri.split("?")[0];
  const match = path.match(
    /^\/v2\/([a-z0-9]+(?:[._-]+[a-z0-9]+)*(?:\/[a-z0-9]+(?:[._-]+[a-z0-9]+)*)*)\/(?:blobs|manifests)\/[^/]+$/,
  );
  if (!match) {
    r.return(403);
    return;
  }
  const scope = encodeURIComponent("repository:" + match[1] + ":pull");
  const reply = await r.subrequest("/_token", {
    args: "service=ghcr.io&scope=" + scope,
  });
  if (reply.status !== 200) {
    r.return(403);
    return;
  }
  try {
    const token = JSON.parse(reply.responseText).token;
    if (typeof token !== "string" || !/^[A-Za-z0-9._~+/=-]+$/.test(token)) {
      r.return(403);
      return;
    }
    r.headersOut["X-Registry-Token"] = token;
    r.return(204);
    // eslint-disable-next-line no-unused-vars -- njs requires an explicit catch binding.
  } catch (error) {
    r.return(403);
  }
}

export default { authorize };
