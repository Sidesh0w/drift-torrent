import urllib.request,json,hashlib,tarfile,pathlib
root=pathlib.Path('work/deps'); root.mkdir(exist_ok=True)
for name in ['libtorrent-rasterbar','boost','openssl@4']:
 d=json.load(urllib.request.urlopen('https://formulae.brew.sh/api/formula/'+name+'.json'))
 files=d['bottle']['stable']['files']
 f=next((files[x] for x in ['arm64_tahoe','arm64_golden_gate','arm64_sequoia'] if x in files))
 token=json.load(urllib.request.urlopen('https://ghcr.io/token?service=ghcr.io&scope=repository:homebrew/core/'+name.replace('@','/')+':pull'))['token']
 req=urllib.request.Request(f['url'],headers={'Authorization':'Bearer '+token})
 data=urllib.request.urlopen(req).read()
 assert hashlib.sha256(data).hexdigest()==f['sha256']
 archive=root/(name+'.tar.gz'); archive.write_bytes(data)
 with tarfile.open(archive) as t: t.extractall(root,filter='data')
 print(name,len(data),flush=True)
