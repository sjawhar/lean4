#!/usr/bin/env python3
"""Transfer build inputs and evidence without exposing credentials."""
import argparse
import hashlib
import http.client
import json
import pathlib
import urllib.parse
import urllib.request

p = argparse.ArgumentParser()
p.add_argument('operation', choices=['upload', 'download'])
p.add_argument('object')
p.add_argument('file')
p.add_argument('--generation')
a = p.parse_args()
req = urllib.request.Request('http://metadata.google.internal/computeMetadata/v1/instance/service-accounts/default/token', headers={'Metadata-Flavor': 'Google'})
with urllib.request.urlopen(req, timeout=30) as response:
    token = json.load(response)['access_token']
path = pathlib.Path(a.file)
obj = urllib.parse.quote(a.object, safe='')
headers = {'Authorization': 'Bearer ' + token}
if a.operation == 'upload':
    headers.update({'Content-Type': 'application/octet-stream', 'Content-Length': str(path.stat().st_size)})
    conn = http.client.HTTPSConnection('storage.googleapis.com', timeout=180)
    conn.putrequest('POST', '/upload/storage/v1/b/theorem-build-io/o?uploadType=media&ifGenerationMatch=0&name=' + obj)
    for key, value in headers.items():
        conn.putheader(key, value)
    conn.endheaders()
    digest = hashlib.sha256()
    with path.open('rb') as stream:
        while chunk := stream.read(4 * 1024 * 1024):
            conn.send(chunk)
            digest.update(chunk)
    response = conn.getresponse()
    body = response.read()
    if response.status not in (200, 201):
        raise SystemExit(f'upload failed: HTTP {response.status}: {body.decode()}')
    record = json.loads(body)
    print(json.dumps({'object': record['name'], 'generation': record['generation'], 'size': record['size'], 'sha256': digest.hexdigest()}))
else:
    url = 'https://storage.googleapis.com/storage/v1/b/theorem-build-io/o/' + obj + '?alt=media'
    if a.generation:
        url += '&generation=' + a.generation
    with urllib.request.urlopen(urllib.request.Request(url, headers=headers), timeout=180) as response, path.open('wb') as stream:
        digest = hashlib.sha256()
        while chunk := response.read(4 * 1024 * 1024):
            stream.write(chunk)
            digest.update(chunk)
    print(json.dumps({'file': str(path), 'size': path.stat().st_size, 'sha256': digest.hexdigest()}))
