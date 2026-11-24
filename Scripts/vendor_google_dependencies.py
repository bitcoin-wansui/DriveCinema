#!/usr/bin/env python3
"""Vendor the exact resolved Google SDK sources for an offline Xcode Cloud graph.
Usage: python3 Scripts/vendor_google_dependencies.py <SourcePackages/checkouts>
Only package paths and upstream test targets change; runtime sources stay intact.
"""
from pathlib import Path
import json,re,shutil,sys
root=Path(__file__).resolve().parents[1]
checkouts=Path(sys.argv[1])
pins=json.loads((root/'Vendor/Google/provenance.json').read_text())
provenance=[]
for pin in pins:
 name=pin['location'].rstrip('/').split('/')[-1].removesuffix('.git')
 source=checkouts/name
 target=root/'Vendor/Google'/name
 if target.exists(): raise SystemExit(f'Already exists: {target}')
 shutil.copytree(source,target,ignore=shutil.ignore_patterns('.git','.build','.swiftpm'))
 provenance.append(dict(name=name,**pin))
# Find balanced Swift call expressions in package manifests.
def calls(text, marker):
 start=0
 while True:
  pos=text.find(marker,start)
  if pos<0:return
  cursor=pos+len(marker); depth=1
  while depth:
   if text[cursor]=='(':depth+=1
   if text[cursor]==')':depth-=1
   cursor+=1
  yield pos,cursor
  start=cursor
for manifest in (root/'Vendor/Google').glob('*/Package*.swift'):
 text=manifest.read_text()
 if manifest.parent.name=='GoogleSignIn-iOS':
  for a,b in reversed(list(calls(text,'.testTarget('))):
   if text[b:b+1]==',':b+=1
   text=text[:a]+text[b:]
 for a,b in reversed(list(calls(text,'.package('))):
  expression=text[a:b]
  url=re.search(r'url:\s*"([^"]+)"',expression)
  if not url:continue
  name=url.group(1).rstrip('/').split('/')[-1].removesuffix('.git')
  if name=='ocmock':
   if text[b:b+1]==',':b+=1
   text=text[:a]+text[b:];continue
  alias=re.search(r'name:\s*"([^"]+)"',expression)
  replacement='.package('+(f'name: "{alias.group(1)}", ' if alias else '')+f'path: "../{name}")'
  if not (manifest.parent.parent/name).is_dir():raise SystemExit(f'Missing {name}')
  text=text[:a]+replacement+text[b:]
 manifest.chmod(0o644)
 manifest.write_text(text)
(root/'Vendor/Google/provenance.json').write_text(json.dumps(provenance,indent=2)+'\n')
